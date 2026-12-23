import { Buffer } from 'node:buffer';
import type { ChildProcessWithoutNullStreams } from 'node:child_process';
import { StringDecoder } from 'node:string_decoder';

import type { Disposable, PtyExitEvent, PtyProcess } from './ptyProvider';

// One frame per line on a relay's stdin, so a resize keeps its place among what is typed.
// `scripts/node_pty_relay.cjs` and the Python relay's source read the same two frames.
const relayWriteFramePrefix = '\u001eHAPPIER_PTY_WRITE ';
const relayResizeFramePrefix = '\u001eHAPPIER_PTY_RESIZE ';
const relayKillFallbackMs = 2_000;
// A terminal's size is four unsigned shorts (`struct winsize`).
const relayMaxDimension = 0xffff;

function encodeRelayWriteFrame(data: string): string {
  return `${relayWriteFramePrefix}${Buffer.from(data, 'utf8').toString('base64')}\n`;
}

function encodeRelayResizeFrame(cols: number, rows: number): string {
  const size = [cols, rows].map((value) => Math.trunc(value));
  if (!size.every((value) => value > 1 && value <= relayMaxDimension)) {
    throw new Error('terminal_resize_invalid_size');
  }
  return `${relayResizeFramePrefix}${size[0]} ${size[1]}\n`;
}

function isRelayInputClosed(child: ChildProcessWithoutNullStreams, relayInputClosed: boolean): boolean {
  const stdin = child.stdin;
  return relayInputClosed ||
    stdin.destroyed === true ||
    stdin.writableEnded === true;
}

function assertRelayInputWritable(child: ChildProcessWithoutNullStreams, relayInputClosed: boolean): void {
  if (isRelayInputClosed(child, relayInputClosed)) {
    throw new Error('terminal_pty_input_closed');
  }
}

/** A relay process as the PTY it runs: its stdin takes frames, its output is the terminal's. */
export function relayChildToPtyProcess(child: ChildProcessWithoutNullStreams): PtyProcess {
  const exitListeners = new Set<(event: PtyExitEvent) => void>();
  let completedExit: PtyExitEvent | null = null;
  let relayInputClosed = false;
  let killFallbackTimer: ReturnType<typeof setTimeout> | null = null;

  const emitExit = (event: PtyExitEvent) => {
    if (completedExit) return;
    completedExit = event;
    if (killFallbackTimer) {
      clearTimeout(killFallbackTimer);
      killFallbackTimer = null;
    }
    for (const listener of exitListeners) {
      listener(event);
    }
  };

  const killRelayProcess = (signal?: string) => {
    if (typeof signal === 'string' && signal.length > 0) {
      child.kill(signal as NodeJS.Signals);
      return;
    }
    child.kill();
  };

  const requestRelayTermination = (signal?: string) => {
    relayInputClosed = true;
    if (child.stdin.destroyed === true || child.stdin.writableEnded === true) {
      killRelayProcess(signal);
      return;
    }
    try {
      child.stdin.end();
    } catch {
      killRelayProcess(signal);
      return;
    }
    if (!killFallbackTimer) {
      killFallbackTimer = setTimeout(() => {
        if (!completedExit) {
          child.kill('SIGKILL');
        }
      }, relayKillFallbackMs);
      killFallbackTimer.unref?.();
    }
  };

  child.once('error', () => {
    emitExit({ exitCode: -1 });
  });
  child.stdin.on('error', () => {
    relayInputClosed = true;
  });
  child.once('exit', () => {
    relayInputClosed = true;
  });
  child.once('close', (exitCode: number | null, signal: NodeJS.Signals | null) => {
    const numericSignal = typeof signal === 'string' ? null : signal;
    emitExit({
      exitCode: typeof exitCode === 'number' ? exitCode : -1,
      ...(typeof numericSignal === 'number' ? { signal: numericSignal } : {}),
    } satisfies PtyExitEvent);
  });

  return {
    write: (data) => {
      assertRelayInputWritable(child, relayInputClosed);
      child.stdin.write(encodeRelayWriteFrame(data));
    },
    resize: (cols, rows) => {
      assertRelayInputWritable(child, relayInputClosed);
      child.stdin.write(encodeRelayResizeFrame(cols, rows));
    },
    kill: requestRelayTermination,
    onData: (listener) => {
      const stdoutDecoder = new StringDecoder('utf8');
      const stderrDecoder = new StringDecoder('utf8');
      const onStdout = (chunk: string | Buffer) => {
        const decoded = typeof chunk === 'string' ? chunk : stdoutDecoder.write(chunk);
        if (decoded) listener(decoded);
      };
      const onStderr = (chunk: string | Buffer) => {
        const decoded = typeof chunk === 'string' ? chunk : stderrDecoder.write(chunk);
        if (decoded) listener(decoded);
      };
      const onStdoutEnd = () => {
        const decoded = stdoutDecoder.end();
        if (decoded) listener(decoded);
      };
      const onStderrEnd = () => {
        const decoded = stderrDecoder.end();
        if (decoded) listener(decoded);
      };
      child.stdout.on('data', onStdout);
      child.stderr.on('data', onStderr);
      child.stdout.on('end', onStdoutEnd);
      child.stderr.on('end', onStderrEnd);
      return {
        dispose: () => {
          child.stdout.off('data', onStdout);
          child.stderr.off('data', onStderr);
          child.stdout.off('end', onStdoutEnd);
          child.stderr.off('end', onStderrEnd);
        },
      } satisfies Disposable;
    },
    onExit: (listener) => {
      if (completedExit) {
        listener(completedExit);
        return { dispose: () => {} } satisfies Disposable;
      }
      exitListeners.add(listener);
      return {
        dispose: () => {
          exitListeners.delete(listener);
        },
      } satisfies Disposable;
    },
  };
}
