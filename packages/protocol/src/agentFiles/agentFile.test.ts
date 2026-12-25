import { describe, expect, it } from 'vitest';

import { accountKvChangeFamily } from '../changes.js';
import type { AccountScopedCryptoMaterial } from '../crypto/accountScopedCipher.js';
import {
  AGENT_FILE_KV_LISTING_PREFIXES,
  agentFileKvKey,
  isAgentFileKvKey,
  isAgentFilePath,
  openAgentFile,
  sealAgentFile,
} from './agentFile.js';

const material: AccountScopedCryptoMaterial = { type: 'dataKey', machineKey: new Uint8Array(32).fill(7) };
const otherAccount: AccountScopedCryptoMaterial = { type: 'dataKey', machineKey: new Uint8Array(32).fill(8) };
const randomBytes = (length: number) => new Uint8Array(length).fill(3);
const path = '.claude/projects/-Users-ana-Projects-secret-client/memory/MEMORY.md';

describe('agent file paths', () => {
  it.each([
    path,
    '.claude/projects/-Users-ana/memory/nested/topic.md',
    '.claude/CLAUDE.md',
    '.codex/AGENTS.md',
    '.agents/profile/how-ana-approves.md',
  ])('syncs %s', (candidate) => expect(isAgentFilePath(candidate)).toBe(true));

  it.each([
    '.claude/projects/-Users-ana/6d0f.jsonl',
    '.claude/projects/-Users-ana/memory/notes.txt',
    '.claude/settings.json',
    '.claude/.credentials.json',
    '.codex/auth.json',
    '.ssh/config',
    '/etc/hosts',
    '.claude/projects/-Users-ana/memory/../../../../.ssh/config.md',
    '.agents/profile/../../.zshrc',
    '.agents/profile//x.md',
    '.agents/profile/.DS_Store',
    '.agents/profile/a\\..\\b.md',
    '.agents/profile/a\u0000.md',
  ])('never syncs %s', (candidate) => expect(isAgentFilePath(candidate)).toBe(false));
});

describe('agent file records', () => {
  const file = { path, content: '- [Client](client.md)\n', modifiedAt: 1_798_000_000_000 };

  it('opens what it sealed, under a key every machine of the account derives', () => {
    const key = agentFileKvKey(material, path);
    const sealed = sealAgentFile({ material, file, randomBytes });
    expect(agentFileKvKey({ ...material }, path)).toBe(key);
    expect(openAgentFile({ material, key, ciphertext: sealed })).toEqual(file);
  });

  it('gives the relay neither the path nor the content', () => {
    const key = agentFileKvKey(material, path);
    expect(isAgentFileKvKey(key)).toBe(true);
    expect(key).not.toMatch(/client|MEMORY|claude/i);
    expect(agentFileKvKey(otherAccount, path)).not.toBe(key);
  });

  it('refuses a record stored under another file\'s key, or whose path may not be synced', () => {
    const sealed = sealAgentFile({ material, file, randomBytes });
    expect(openAgentFile({ material, key: agentFileKvKey(material, '.claude/CLAUDE.md'), ciphertext: sealed })).toBeNull();
    expect(openAgentFile({ material: otherAccount, key: agentFileKvKey(material, path), ciphertext: sealed })).toBeNull();
    expect(() => sealAgentFile({ material, file: { ...file, path: '.ssh/config' }, randomBytes })).toThrow();
  });

  it('spreads files over listings, so no single listing has to hold them all', () => {
    const keys = Array.from({ length: 400 }, (_, i) => agentFileKvKey(material, `.agents/profile/${i}.md`));
    const counts = AGENT_FILE_KV_LISTING_PREFIXES.map((prefix) => keys.filter((key) => key.startsWith(prefix)).length);
    expect(counts.reduce((sum, count) => sum + count, 0)).toBe(keys.length);
    expect(Math.max(...counts)).toBeLessThan(keys.length / 4);
  });

  it('has its own change family, so a file write does not hide another record\'s change', () => {
    expect(accountKvChangeFamily(agentFileKvKey(material, path))).toBe('agentfile');
  });
});
