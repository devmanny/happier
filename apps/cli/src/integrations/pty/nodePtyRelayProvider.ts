import { spawn as spawnChildProcess, type ChildProcessWithoutNullStreams } from 'node:child_process';

import {
  resolveWindowsCommandInvocation,
  type CommandInvocation,
} from '@happier-dev/cli-common/process';

import { resolveCliRuntimeAssetPath } from '@/runtime/assets/resolveCliRuntimeAssetPath';
import { resolveJavaScriptRuntimeExecutable } from '@/runtime/js/resolveJavaScriptRuntimeExecutable';

import type { PtyProvider, PtySpawnParams } from './ptyProvider';
import { relayChildToPtyProcess } from './relayPtyProcess';

type NodeRelaySpawnProcess = (
  command: string,
  args: readonly string[],
  options: Readonly<{
    cwd?: string;
    env?: NodeJS.ProcessEnv;
    stdio: 'pipe';
    windowsHide: true;
    windowsVerbatimArguments?: boolean;
  }>,
) => ChildProcessWithoutNullStreams;

function normalizeArgs(args: string[] | string): string[] {
  return Array.isArray(args) ? [...args] : [String(args)];
}

function resolveArgsKind(args: string[] | string): 'array' | 'string' {
  return Array.isArray(args) ? 'array' : 'string';
}

function normalizeDimensionEnvValue(value: unknown): string | undefined {
  return typeof value === 'number' && Number.isFinite(value) && value > 1
    ? String(Math.trunc(value))
    : undefined;
}

export function buildNodePtyRelaySpawnCommand(params: Readonly<{
  nodeExecutable: string;
  relayScriptPath: string;
  file: string;
  args: string[] | string;
}>): Readonly<{ command: string; args: readonly string[] }> {
  const argsKind = resolveArgsKind(params.args);
  return {
    command: params.nodeExecutable,
    args: [params.relayScriptPath, '--args-kind', argsKind, '--', params.file, ...normalizeArgs(params.args)],
  };
}

export function createNodePtyRelayProvider(params?: Readonly<{
  env?: NodeJS.ProcessEnv;
  platform?: NodeJS.Platform;
  currentExecPath?: string | null;
  relayScriptPath?: string | null;
  resolveNodeExecutable?: () => string | null;
  spawnProcess?: NodeRelaySpawnProcess;
  resolveCommandInvocation?: typeof resolveWindowsCommandInvocation;
}>): PtyProvider | null {
  const platform = params?.platform ?? process.platform;
  if (platform !== 'win32') return null;

  const env = params?.env ?? process.env;
  const nodeExecutable =
    'resolveNodeExecutable' in (params ?? {})
      ? (params?.resolveNodeExecutable?.() ?? null)
      : resolveJavaScriptRuntimeExecutable({
        isBunRuntime: true,
        processEnv: env,
        currentExecPath: params?.currentExecPath ?? process.execPath,
      });
  if (!nodeExecutable) return null;

  const relayScriptPath =
    typeof params?.relayScriptPath === 'string' && params.relayScriptPath.trim().length > 0
      ? params.relayScriptPath
      : resolveCliRuntimeAssetPath('scripts', 'node_pty_relay.cjs');
  const spawnProcess = params?.spawnProcess ?? ((command, args, options) =>
    spawnChildProcess(command, [...args], options));
  const resolveCommandInvocation = params?.resolveCommandInvocation ?? resolveWindowsCommandInvocation;

  return {
    spawn: (spawnParams: PtySpawnParams) => {
      const relayInvocation = buildNodePtyRelaySpawnCommand({
        nodeExecutable,
        relayScriptPath,
        file: spawnParams.file,
        args: spawnParams.args,
      });
      const invocation: CommandInvocation = resolveCommandInvocation({
        command: relayInvocation.command,
        args: relayInvocation.args,
        env: spawnParams.options.env,
      });
      const relayEnv: NodeJS.ProcessEnv = {
        ...(spawnParams.options.env ?? env),
        HAPPIER_NODE_PTY_RELAY_COLS: normalizeDimensionEnvValue(spawnParams.options.cols),
        HAPPIER_NODE_PTY_RELAY_ROWS: normalizeDimensionEnvValue(spawnParams.options.rows),
      };
      const child = spawnProcess(invocation.command, invocation.args, {
        cwd: spawnParams.options.cwd,
        env: relayEnv,
        stdio: 'pipe',
        windowsHide: true,
        ...(invocation.windowsVerbatimArguments ? { windowsVerbatimArguments: true } : {}),
      });
      return relayChildToPtyProcess(child);
    },
  };
}
