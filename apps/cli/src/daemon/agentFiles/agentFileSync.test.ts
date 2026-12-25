import { mkdir, mkdtemp, readFile, readdir, rm, symlink, utimes, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';

import { agentFileKvKey, type AccountScopedCryptoMaterial } from '@happier-dev/protocol';
import { afterEach, beforeEach, describe, expect, it } from 'vitest';

import type { AccountKvTransport } from '@/api/kv/accountKvHttpTransport';
import { createInMemoryAccountKv } from '@/api/kv/inMemoryAccountKv.testkit';

import { AgentFileSync } from './agentFileSync';

const material: AccountScopedCryptoMaterial = { type: 'dataKey', machineKey: new Uint8Array(32).fill(5) };
const memory = (name: string) => `.claude/projects/-Users-ana/memory/${name}`;

/** The in-memory relay, counting written rows and able to let another machine in just before a write. */
function createRelay() {
  const { rows, transport } = createInMemoryAccountKv();
  const relay = {
    ...transport,
    rows,
    writes: 0,
    beforeMutate: null as (() => Promise<void>) | null,
    mutate: async (mutations: Parameters<AccountKvTransport['mutate']>[0]) => {
      const hook = relay.beforeMutate;
      relay.beforeMutate = null;
      await hook?.();
      const result = await transport.mutate(mutations);
      if (result.ok) relay.writes += mutations.length;
      return result;
    },
  };
  return relay;
}

let root: string;
let relay: ReturnType<typeof createRelay>;

class Machine {
  readonly home: string;
  readonly state: string;
  sync: AgentFileSync;

  constructor(name: string) {
    this.home = join(root, name);
    this.state = join(root, `${name}-state`);
    this.sync = this.restart();
  }

  restart(): AgentFileSync {
    this.sync = new AgentFileSync({ homeDir: this.home, stateDir: this.state, transport: relay, material });
    return this.sync;
  }

  /** Written `ago` ms ago: a file still being written waits for a later pass. */
  async write(path: string, content: string | Buffer, ago = 60_000): Promise<void> {
    const file = join(this.home, path);
    await mkdir(dirname(file), { recursive: true });
    await writeFile(file, content);
    const at = new Date(Date.now() - ago);
    await utimes(file, at, at);
  }

  read = async (path: string) => await readFile(join(this.home, path), 'utf8').catch(() => null);
  remove = async (path: string) => await rm(join(this.home, path), { recursive: true });
  /** What a (re)connect does: read the account's files again, then reconcile. */
  pass = async () => {
    await this.sync.refresh();
    return await this.sync.reconcile();
  };
  kept = async () => (await readdir(join(this.state, 'kept'), { recursive: true, withFileTypes: true }).catch(() => []))
    .filter((entry) => entry.isFile()).map((entry) => join(entry.parentPath, entry.name));
}

beforeEach(async () => {
  root = await mkdtemp(join(tmpdir(), 'agent-files-'));
  relay = createRelay();
});
afterEach(async () => { await rm(root, { recursive: true, force: true }); });

async function twoMachinesWith(files: Record<string, string>): Promise<[Machine, Machine]> {
  const [a, b] = [new Machine('a'), new Machine('b')];
  for (const [path, content] of Object.entries(files)) await a.write(path, content);
  await a.pass();
  await b.pass();
  return [a, b];
}

describe('AgentFileSync', () => {
  it('gives a new machine the account\'s files, and nothing that is not one', async () => {
    const a = new Machine('a');
    await a.write(memory('note.md'), 'note');
    await a.write('.claude/CLAUDE.md', 'rules');
    await a.write('.claude/projects/-Users-ana/session.jsonl', 'transcript');
    await a.write('.claude/.credentials.json', 'secret');
    await a.pass();
    const b = new Machine('b');
    await b.pass();
    expect(await b.read(memory('note.md'))).toBe('note');
    expect(await b.read('.claude/CLAUDE.md')).toBe('rules');
    expect(relay.rows.size).toBe(2);
  });

  it('settles: a pass with nothing new writes nothing, also after a restart', async () => {
    const [a, b] = await twoMachinesWith({ [memory('note.md')]: 'note' });
    const writes = relay.writes;
    await a.pass();
    b.restart();
    await b.pass();
    await a.pass();
    expect(relay.writes).toBe(writes);
  });

  it('carries edits and deletions both ways, keeping a copy of what it deletes', async () => {
    const [a, b] = await twoMachinesWith({ [memory('one.md')]: 'one', [memory('two.md')]: 'two' });
    await b.write(memory('one.md'), 'one, edited on b');
    await b.remove(memory('two.md'));
    await b.pass();
    await a.pass();
    expect(await a.read(memory('one.md'))).toBe('one, edited on b');
    expect(await a.read(memory('two.md'))).toBeNull();
    const kept = await a.kept();
    expect(kept).toHaveLength(1);
    expect(await readFile(kept[0]!, 'utf8')).toBe('two');
    await a.write(memory('two.md'), 'two, again');
    await a.pass();
    await b.pass();
    expect(await b.read(memory('two.md'))).toBe('two, again');
  });

  it('merges edits made on both machines before either synced', async () => {
    const [a, b] = await twoMachinesWith({ [memory('note.md')]: 'one\ntwo\nthree\nfour\n' });
    await a.write(memory('note.md'), 'ONE\ntwo\nthree\nfour\n');
    await b.write(memory('note.md'), 'one\ntwo\nthree\nFOUR\n');
    await a.pass();
    await b.pass();
    await a.pass();
    expect(await a.read(memory('note.md'))).toBe('ONE\ntwo\nthree\nFOUR\n');
    expect(await b.read(memory('note.md'))).toBe('ONE\ntwo\nthree\nFOUR\n');
  });

  it('settles a conflict on the later edit everywhere, and keeps the other one', async () => {
    const [a, b] = await twoMachinesWith({ [memory('note.md')]: 'one\n' });
    await a.write(memory('note.md'), 'from a, later\n', 60_000);
    await b.write(memory('note.md'), 'from b, earlier\n', 600_000);
    await a.pass();
    const result = await b.pass();
    await a.pass();
    expect([await a.read(memory('note.md')), await b.read(memory('note.md'))]).toEqual(['from a, later\n', 'from a, later\n']);
    expect(result.conflicts).toEqual([memory('note.md')]);
    expect(await readFile((await b.kept())[0]!, 'utf8')).toBe('from b, earlier\n');
  });

  it('keeps an edit over a deletion made on the other machine', async () => {
    const [a, b] = await twoMachinesWith({ [memory('note.md')]: 'one' });
    await a.remove(memory('note.md'));
    await b.write(memory('note.md'), 'edited');
    await a.pass();
    await b.pass();
    await a.pass();
    expect([await a.read(memory('note.md')), await b.read(memory('note.md'))]).toEqual(['edited', 'edited']);
  });

  it('merges a write that lands between reading the account and writing to it', async () => {
    const [a, b] = await twoMachinesWith({ [memory('MEMORY.md')]: '- one\n' });
    await a.write(memory('MEMORY.md'), '- one\n- from a\n');
    await b.write(memory('MEMORY.md'), '- one\n- from b\n');
    relay.beforeMutate = async () => { await b.pass(); };
    await a.pass();
    await b.pass();
    expect(await a.read(memory('MEMORY.md'))).toBe(await b.read(memory('MEMORY.md')));
    expect(await a.read(memory('MEMORY.md'))).toContain('from a');
    expect(await a.read(memory('MEMORY.md'))).toContain('from b');
  });

  it('applies one changed row without reading the whole account again', async () => {
    const [a, b] = await twoMachinesWith({ [memory('one.md')]: 'one', [memory('two.md')]: 'two' });
    await a.write(memory('one.md'), 'edited');
    await a.remove(memory('two.md'));
    await a.pass();
    relay.list = async () => { throw new Error('listed'); };
    await b.sync.refresh([agentFileKvKey(material, memory('one.md')), agentFileKvKey(material, memory('two.md')), 'task/other']);
    await b.sync.reconcile();
    expect([await b.read(memory('one.md')), await b.read(memory('two.md'))]).toEqual(['edited', null]);
  });

  it('restores files that vanished in bulk instead of deleting them everywhere', async () => {
    const files = Object.fromEntries(Array.from({ length: 60 }, (_, i) => [memory(`${i}.md`), `note ${i}`]));
    const [a, b] = await twoMachinesWith(files);
    await b.remove('.claude/projects');
    const result = await b.pass();
    await a.pass();
    expect(result.restored).toBe(60);
    expect(await b.read(memory('7.md'))).toBe('note 7');
    expect(await a.read(memory('7.md'))).toBe('note 7');
  });

  it('deletes nothing when a listing came back full, since rows may be missing from it', async () => {
    const [, b] = await twoMachinesWith({ [memory('note.md')]: 'note' });
    const filler = Array.from({ length: 1000 }, (_, i) => ({ key: `agentfile/${i}`, value: 'x', version: 0 }));
    relay.list = async () => filler;
    await b.pass();
    expect(await b.read(memory('note.md'))).toBe('note');
  });

  it('waits for a file that is still being written, and leaves links and binary files alone', async () => {
    const [a, b] = await twoMachinesWith({ [memory('note.md')]: 'one' });
    await a.write(memory('note.md'), 'half writ', 0);
    await a.write('.agents/profile/photo.png', Buffer.from([0x89, 0x50, 0xff, 0x00]));
    await mkdir(join(a.home, '.codex'), { recursive: true });
    await symlink(join(a.home, '.claude/CLAUDE.md'), join(a.home, '.codex/AGENTS.md'));
    await a.pass();
    await b.pass();
    expect(await b.read(memory('note.md'))).toBe('one');
    expect(relay.rows.size).toBe(1);
  });

  it('syncs more files than one relay write takes', async () => {
    const files = Object.fromEntries(Array.from({ length: 230 }, (_, i) => [memory(`${i}.md`), `note ${i}`]));
    const [, b] = await twoMachinesWith(files);
    expect(await b.read(memory('229.md'))).toBe('note 229');
  });
});
