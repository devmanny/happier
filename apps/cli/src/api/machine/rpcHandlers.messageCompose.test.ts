import { mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import { MessageComposeResultV1Schema } from '@happier-dev/protocol';
import { RPC_METHODS } from '@happier-dev/protocol/rpc';

import { reloadConfiguration } from '@/configuration';
import { registerMachineMessageComposeRpcHandlers } from './rpcHandlers.messageCompose';

/** Stands in for Claude Code: logs how it was started and what it was told, and answers `FAKE_ANSWER`. */
const FAKE_CLAUDE = `
const fs = require('node:fs');
const readline = require('node:readline');
const log = (entry) => fs.appendFileSync(process.env.FAKE_LOG, JSON.stringify(entry) + '\\n');
const emit = (message) => process.stdout.write(JSON.stringify(message) + '\\n');
log({ argv: process.argv.slice(2) });
if (process.env.FAKE_EXIT) process.exit(Number(process.env.FAKE_EXIT));
emit({ type: 'system', subtype: 'init', session_id: 'aada10c6-9299-4c45-abc4-91db9c0f935d' });
readline.createInterface({ input: process.stdin }).on('line', (line) => {
  const message = JSON.parse(line);
  if (message.type !== 'user') return;
  log({ said: message.message.content });
  const text = process.env.FAKE_ANSWER;
  emit({ type: 'assistant', message: { role: 'assistant', content: [{ type: 'text', text }] } });
  emit({ type: 'result', subtype: 'success', is_error: false, num_turns: 1, result: text });
}).on('close', () => process.exit(0));
`;

const PROFILE = `---
name: my-writing-style
description: The user's voice.
---

## How they write
- Starts in lowercase and never opens a question with a mark.

## Applying this profile
After showing the draft, ask how it's landing.
`;

const ENV_KEYS = ['HAPPIER_HOME_DIR', 'HAPPIER_CLAUDE_PATH', 'CLAUDE_CONFIG_DIR', 'FAKE_LOG', 'FAKE_ANSWER', 'FAKE_EXIT'] as const;

describe('daemon.message.compose', () => {
  let root = '';
  let previous: Record<string, string | undefined> = {};

  beforeEach(async () => {
    previous = Object.fromEntries(ENV_KEYS.map((key) => [key, process.env[key]]));
    root = await mkdtemp(join(tmpdir(), 'happier-message-compose-'));
    await writeFile(join(root, 'fake-claude.cjs'), FAKE_CLAUDE);
    process.env.HAPPIER_HOME_DIR = join(root, 'happier');
    process.env.HAPPIER_CLAUDE_PATH = join(root, 'fake-claude.cjs');
    process.env.CLAUDE_CONFIG_DIR = join(root, 'claude');
    process.env.FAKE_LOG = join(root, 'log.jsonl');
    process.env.FAKE_ANSWER = 'voy a llegar tarde';
    delete process.env.FAKE_EXIT;
    reloadConfiguration();
  });

  afterEach(async () => {
    for (const key of ENV_KEYS) {
      if (previous[key] === undefined) delete process.env[key];
      else process.env[key] = previous[key];
    }
    reloadConfiguration();
    await rm(root, { recursive: true, force: true });
  });

  async function compose(params: unknown) {
    const handlers = new Map<string, (raw: unknown) => Promise<unknown>>();
    registerMachineMessageComposeRpcHandlers({
      rpcHandlerManager: {
        registerHandler: (method: string, handler: (raw: unknown) => Promise<unknown>) => {
          handlers.set(method, handler);
        },
      } as never,
    });
    return MessageComposeResultV1Schema.parse(await handlers.get(RPC_METHODS.DAEMON_MESSAGE_COMPOSE)!(params));
  }

  async function launches(): Promise<Array<{ argv?: string[]; said?: string }>> {
    const log = await readFile(process.env.FAKE_LOG!, 'utf8').catch(() => '');
    return log.split('\n').filter(Boolean).map((line) => JSON.parse(line));
  }

  const valueOf = (argv: string[], flag: string) => argv[argv.indexOf(flag) + 1];

  it('writes the message in the style the user keeps on this machine', async () => {
    await mkdir(join(root, 'claude', 'skills', 'my-writing-style'), { recursive: true });
    await writeFile(join(root, 'claude', 'skills', 'my-writing-style', 'SKILL.md'), PROFILE);

    await expect(compose({ v: 1, draft: ' dile que voy tarde ' })).resolves.toEqual({ v: 1, ok: true, text: 'voy a llegar tarde' });

    const [started, told] = await launches();
    expect(told?.said).toContain('dile que voy tarde');
    const instructions = valueOf(started!.argv!, '--system-prompt')!;
    expect(instructions).toContain('never opens a question with a mark');
    // The profile's own steps (show a draft, ask about it) would end up in the message.
    expect(instructions).not.toContain('ask how it\'s landing');
    expect(instructions).not.toContain('description:');
  });

  it('writes with none of the user\'s agents\' instructions, tools or servers', async () => {
    await compose({ v: 1, draft: 'tell him yes' });
    const [started] = await launches();
    expect(started!.argv).toEqual(expect.arrayContaining(['--setting-sources=', '--tools=', '--strict-mcp-config', '--no-session-persistence']));
    expect(valueOf(started!.argv!, '--effort')).toBe('low');
  });

  it('opens a line with a capital I in English, however lowercase the style is', async () => {
    process.env.FAKE_ANSWER = "i already checked it and I'll upload it today\ni'm on my way\nit's fine";
    await expect(compose({ v: 1, draft: 'dile en inglés que ya lo revisé' })).resolves.toMatchObject({
      text: "I already checked it and I'll upload it today\nI'm on my way\nit's fine",
    });
  });

  it('changes a message already written, with what it was before at hand', async () => {
    process.env.FAKE_ANSWER = 'llego tarde';
    await expect(compose({
      v: 1, draft: 'voy a llegar tarde, no me da tiempo', change: 'no, hazlo más simple', earlier: ['este dile que voy tarde'],
    })).resolves.toEqual({ v: 1, ok: true, text: 'llego tarde' });
    const [, told] = await launches();
    const said = told!.said!;
    expect(said.indexOf('este dile que voy tarde')).toBeGreaterThanOrEqual(0);
    expect(said.indexOf('voy a llegar tarde, no me da tiempo')).toBeGreaterThan(said.indexOf('este dile que voy tarde'));
    expect(said.indexOf('no, hazlo más simple')).toBeGreaterThan(said.indexOf('voy a llegar tarde, no me da tiempo'));
  });

  it('refuses an empty draft without starting the model', async () => {
    await expect(compose({ v: 1, draft: '   ' })).resolves.toMatchObject({ ok: false, errorCode: 'invalid_parameters' });
    await expect(launches()).resolves.toEqual([]);
  });

  it('reports a model that fails or answers nothing', async () => {
    process.env.FAKE_ANSWER = '  ';
    await expect(compose({ v: 1, draft: 'tell him yes' })).resolves.toMatchObject({ ok: false, errorCode: 'compose_failed' });
    process.env.FAKE_EXIT = '1';
    await expect(compose({ v: 1, draft: 'tell him yes' })).resolves.toMatchObject({ ok: false, errorCode: 'compose_failed' });
  });
});
