import { randomBytes } from 'node:crypto';
import { mkdir, readFile, readdir, rename, rm, writeFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';

import {
  AGENT_FILE_KV_LISTING_PREFIXES,
  agentFileKvKey,
  isAgentFileKvKey,
  isAgentFilePath,
  openAgentFile,
  sealAgentFile,
  type AccountScopedCryptoMaterial,
  type AgentFile,
} from '@happier-dev/protocol';

import {
  ACCOUNT_KV_BULK_GET_MAX_KEYS,
  ACCOUNT_KV_LIST_MAX_ROWS,
  ACCOUNT_KV_MUTATE_MAX_ROWS,
  type AccountKvTransport,
} from '@/api/kv/accountKvHttpTransport';
import { logger } from '@/ui/logger';

import { LocalAgentFileTree } from './localAgentFiles';
import { mergeAgentFileText } from './mergeAgentFileText';

/** A file written this recently may still be being written; the next pass takes it. */
const SETTLE_MS = 10_000;

/**
 * More files than this gone from one side since the last pass is a lost directory (a cleanup, a
 * restored disk), not someone deleting notes: they are put back from the other side, which costs an
 * intended bulk deletion a second try instead of costing every machine its memory.
 */
const BULK_LOSS_FILES = 30;

/** Another machine writing the same rows sends a pass back to merge; what still races waits for the next one. */
const MAX_ATTEMPTS = 3;

export type AgentFileSyncResult = {
  pushed: number;
  pulled: number;
  merged: number;
  restored: number;
  /** Files both machines rewrote in the same place: the later edit stands, the other is under `kept/`. */
  conflicts: string[];
  /** Files left for a later pass. */
  deferred: number;
};

type Push = Readonly<{ path: string; key: string; file: AgentFile | null; settle: () => Promise<void> }>;

/**
 * Keeps this machine's agent files (`packages/protocol/src/agentFiles/agentFile.ts`) the same as the
 * account's rows in the relay. Every decision compares three versions of a file: this machine's, the
 * account's, and the one both last agreed on (`base/`, on this machine). One caller at a time.
 */
export class AgentFileSync {
  private readonly tree: LocalAgentFileTree;
  private readonly keys = new Map<string, string>();
  private readonly account = new Map<string, Readonly<{ version: number; file: AgentFile | null }>>();
  private readonly deletedVersions = new Map<string, number>();
  private base: Map<string, string> | null = null;
  private read = false;
  /** False when a listing came back full: a row missing from it may still exist. */
  private complete = false;

  constructor(private readonly deps: Readonly<{
    homeDir: string;
    stateDir: string;
    transport: AccountKvTransport;
    material: AccountScopedCryptoMaterial;
  }>) {
    this.tree = new LocalAgentFileTree(deps.homeDir);
  }

  /** True when the account's row is already known at this version (this machine's own write, usually). */
  knows(key: string, version: number): boolean {
    return (this.account.get(key)?.version ?? this.deletedVersions.get(key)) === version;
  }

  /** Reads the account's rows: all of them, or only `keys` once all have been read. */
  async refresh(keys?: readonly string[]): Promise<void> {
    if (keys && this.read) {
      await this.refreshRows(keys.filter(isAgentFileKvKey));
      return;
    }
    const listings = [];
    for (const prefix of AGENT_FILE_KV_LISTING_PREFIXES) listings.push(await this.deps.transport.list(prefix));
    this.account.clear();
    for (const row of listings.flat()) this.setRow(row);
    this.complete = listings.every((rows) => rows.length < ACCOUNT_KV_LIST_MAX_ROWS);
    if (!this.complete) logger.warn('[AGENT FILES] The account holds more files than its listings return; deletions made elsewhere are not applied');
    this.read = true;
  }

  async reconcile(): Promise<AgentFileSyncResult> {
    const result: AgentFileSyncResult = { pushed: 0, pulled: 0, merged: 0, restored: 0, conflicts: [], deferred: 0 };
    if (!this.read) await this.refresh();
    for (let attempt = 1; attempt <= MAX_ATTEMPTS; attempt += 1) {
      result.deferred = 0;
      if (!await this.pass(result)) break;
    }
    return result;
  }

  /** One comparison of everything; true when another machine wrote some of the same rows meanwhile. */
  private async pass(result: AgentFileSyncResult): Promise<boolean> {
    const base = await this.loadBase();
    const { files: local, foreign } = await this.tree.scan();
    const remote = new Map<string, AgentFile>();
    for (const { file } of this.account.values()) if (file) remote.set(file.path, file);

    const known = [...base.keys()].filter((path) => !foreign.has(path));
    const lostHere = known.filter((path) => !local.has(path) && remote.has(path));
    const lostThere = this.complete ? known.filter((path) => local.has(path) && !remote.has(path)) : [];
    const restore = new Set([lostHere, lostThere].filter((lost) => lost.length > BULK_LOSS_FILES).flat());
    if (restore.size > 0) {
      logger.warn('[AGENT FILES] Many files are gone from one side at once; restoring them from the other', {
        missingHere: lostHere.length, missingInAccount: lostThere.length,
      });
    }

    const pushes: Push[] = [];
    for (const path of new Set([...base.keys(), ...local.keys(), ...remote.keys()])) {
      if (foreign.has(path)) continue;
      const key = this.keyOf(path);
      const row = this.account.get(key);
      const mine = local.get(path) ?? null;
      const theirs = row?.file ?? null;
      const agreed = restore.has(path) ? null : base.get(path) ?? null;
      const mineText = mine?.content ?? null;
      const theirsText = theirs?.content ?? null;
      if (mineText === theirsText) {
        if (!row || theirs) await this.setBase(path, mineText);
        continue;
      }
      // A row this version can't open, or one a full listing may have left out, says nothing about the file.
      if (row ? !theirs : agreed !== null && !this.complete) continue;
      const age = mine ? Date.now() - mine.modifiedAt : SETTLE_MS;
      if (age >= 0 && age < SETTLE_MS) {
        result.deferred += 1;
        continue;
      }
      try {
        // Edited here only, or edited here and deleted there: an edit outlives a deletion.
        if (theirsText === agreed || (!theirs && mineText !== agreed)) {
          pushes.push({
            path, key, file: mine,
            settle: async () => {
              await this.setBase(path, mineText);
              result.pushed += 1;
              if (restore.has(path)) result.restored += 1;
            },
          });
        } else if (mineText === agreed || !mine) {
          if (!await this.writeHere(path, mine, theirs)) { result.deferred += 1; continue; }
          await this.setBase(path, theirsText);
          result.pulled += 1;
          if (restore.has(path)) result.restored += 1;
        } else if (theirs) {
          pushes.push(...await this.merge(path, key, agreed, mine, theirs, result));
        }
      } catch (error) {
        result.deferred += 1;
        logger.warn('[AGENT FILES] Could not sync a file (tried again on the next pass)', { error: error instanceof Error ? error.message : String(error) });
      }
    }
    return await this.push(pushes);
  }

  private async merge(path: string, key: string, agreed: string | null, mine: AgentFile, theirs: AgentFile, result: AgentFileSyncResult): Promise<Push[]> {
    const modifiedAt = Math.max(mine.modifiedAt, theirs.modifiedAt);
    const text = mergeAgentFileText({ path, base: agreed, local: mine.content, remote: theirs.content });
    const later = mine.modifiedAt >= theirs.modifiedAt ? mine : theirs;
    const file: AgentFile = { path, content: text ?? later.content, modifiedAt };
    const settle = async () => {
      if (text === null) await this.keep(later === mine ? theirs : mine);
      // The base moves only once both sides hold the merge; until then the next pass merges again.
      if (file.content !== mine.content && !await this.tree.replace(path, mine.content, file)) { result.deferred += 1; return; }
      if (text === null) result.conflicts.push(path);
      await this.setBase(path, file.content);
      result.merged += 1;
    };
    if (file.content !== theirs.content) return [{ path, key, file, settle }];
    await settle();
    return [];
  }

  private async push(pushes: readonly Push[]): Promise<boolean> {
    let raced = false;
    for (let at = 0; at < pushes.length; at += ACCOUNT_KV_MUTATE_MAX_ROWS) {
      const batch = pushes.slice(at, at + ACCOUNT_KV_MUTATE_MAX_ROWS);
      const written = await this.deps.transport.mutate(batch.map(({ key, file }) => ({
        key,
        value: file ? sealAgentFile({ material: this.deps.material, file, randomBytes: (length) => new Uint8Array(randomBytes(length)) }) : null,
        version: this.account.get(key)?.version ?? this.deletedVersions.get(key) ?? -1,
      })));
      if (!written.ok) {
        raced = true;
        for (const { key, version } of written.current) this.deletedVersions.set(key, version);
        await this.refreshRows(written.current.map(({ key }) => key));
        continue;
      }
      const versions = new Map(written.results.map(({ key, version }) => [key, version]));
      for (const { key, file, settle } of batch) {
        const version = versions.get(key) ?? 0;
        if (file) this.account.set(key, { version, file });
        else {
          this.account.delete(key);
          this.deletedVersions.set(key, version);
        }
        await settle();
      }
    }
    return raced;
  }

  /** Replaces this machine's copy, keeping the text of a file the account deleted. */
  private async writeHere(path: string, mine: AgentFile | null, next: AgentFile | null): Promise<boolean> {
    if (mine && !next) await this.keep(mine);
    return await this.tree.replace(path, mine?.content ?? null, next);
  }

  private async refreshRows(keys: readonly string[]): Promise<void> {
    for (let at = 0; at < keys.length; at += ACCOUNT_KV_BULK_GET_MAX_KEYS) {
      const batch = keys.slice(at, at + ACCOUNT_KV_BULK_GET_MAX_KEYS);
      const rows = await this.deps.transport.bulkGet(batch);
      for (const key of batch) this.account.delete(key);
      for (const row of rows) this.setRow(row);
    }
  }

  private setRow(row: Readonly<{ key: string; value: string; version: number }>): void {
    if (!isAgentFileKvKey(row.key)) return;
    const file = openAgentFile({ material: this.deps.material, key: row.key, ciphertext: row.value });
    this.account.set(row.key, { version: row.version, file });
    this.deletedVersions.delete(row.key);
  }

  private keyOf(path: string): string {
    const known = this.keys.get(path);
    if (known) return known;
    const key = agentFileKvKey(this.deps.material, path);
    this.keys.set(path, key);
    return key;
  }

  private async keep(file: AgentFile): Promise<void> {
    const directory = join(this.deps.stateDir, 'kept', new Date().toISOString().replace(/[:.]/g, '-'));
    const target = join(directory, ...file.path.split('/'));
    await mkdir(dirname(target), { recursive: true, mode: 0o700 });
    await writeFile(target, file.content, { mode: 0o600 });
  }

  private async loadBase(): Promise<Map<string, string>> {
    if (this.base) return this.base;
    const directory = join(this.deps.stateDir, 'base');
    await mkdir(directory, { recursive: true, mode: 0o700 });
    const base = new Map<string, string>();
    for (const name of await readdir(directory)) {
      if (!name.endsWith('.json')) continue;
      const entry = await readFile(join(directory, name), 'utf8')
        .then((text) => JSON.parse(text) as { path?: unknown; content?: unknown })
        .catch((error: unknown) => {
          // Without its base a file is compared as if never shared: at worst a conflict that keeps both texts.
          logger.warn('[AGENT FILES] Unreadable base entry', { name, error: error instanceof Error ? error.message : String(error) });
          return {} as { path?: unknown; content?: unknown };
        });
      if (typeof entry.path === 'string' && isAgentFilePath(entry.path) && typeof entry.content === 'string') base.set(entry.path, entry.content);
    }
    this.base = base;
    return base;
  }

  private async setBase(path: string, content: string | null): Promise<void> {
    const base = await this.loadBase();
    if ((base.get(path) ?? null) === content) return;
    const target = join(this.deps.stateDir, 'base', `${this.keyOf(path).split('/')[1]}.json`);
    if (content === null) {
      await rm(target, { force: true });
      base.delete(path);
      return;
    }
    await writeFile(`${target}.tmp`, JSON.stringify({ path, content }), { mode: 0o600 });
    await rename(`${target}.tmp`, target);
    base.set(path, content);
  }
}
