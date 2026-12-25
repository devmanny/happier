import { randomUUID } from 'node:crypto';
import type { Dirent, Stats } from 'node:fs';
import { chmod, lstat, mkdir, readFile, readdir, rename, rm, utimes, writeFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';

import { isAgentFilePath, type AgentFile } from '@happier-dev/protocol';

export type LocalAgentFiles = Readonly<{
  files: ReadonlyMap<string, AgentFile>;
  /** Paths this machine manages some other way (a symlink) or that hold no text: never touched. */
  foreign: ReadonlySet<string>;
}>;

function isMissing(error: unknown): boolean {
  const code = (error as NodeJS.ErrnoException | null)?.code;
  return code === 'ENOENT' || code === 'ENOTDIR';
}

/** Only "it isn't there" reads as absent: any other failure must not look like the user deleted it. */
async function orIfMissing<T>(work: Promise<T>, fallback: T): Promise<T> {
  return await work.catch((error: unknown) => {
    if (isMissing(error)) return fallback;
    throw error;
  });
}

/** The agent files under one home directory. */
export class LocalAgentFileTree {
  private readonly seen = new Map<string, { stamp: string; file: AgentFile | null }>();

  constructor(private readonly homeDir: string) {}

  /** Every agent file here. Only files whose stamp changed since the last scan are read again. */
  async scan(): Promise<LocalAgentFiles> {
    const projects = await orIfMissing(readdir(join(this.homeDir, '.claude', 'projects')), []);
    const paths = [
      '.claude/CLAUDE.md',
      '.codex/AGENTS.md',
      ...await this.walk('.agents/profile'),
      ...(await Promise.all(projects.map((project) => this.walk(`.claude/projects/${project}/memory`)))).flat(),
    ].filter(isAgentFilePath);

    const files = new Map<string, AgentFile>();
    const foreign = new Set<string>();
    for (const path of paths) {
      const stats = await orIfMissing<Stats | null>(lstat(this.resolve(path)), null);
      if (!stats) continue;
      const file = stats.isFile() ? await this.readStable(path, stats) : null;
      if (file) files.set(path, file);
      else foreign.add(path);
    }
    for (const path of this.seen.keys()) if (!files.has(path) && !foreign.has(path)) this.seen.delete(path);
    return { files, foreign };
  }

  /**
   * Makes `path` hold `next` (null deletes it) if it still holds `expected`; false when an agent
   * wrote it meanwhile. The replacement is a rename, so a reader never sees half a file.
   */
  async replace(path: string, expected: string | null, next: AgentFile | null): Promise<boolean> {
    if (!isAgentFilePath(path)) throw new Error('not an agent file path');
    const target = this.resolve(path);
    const stats = await orIfMissing<Stats | null>(lstat(target), null);
    if (stats && !stats.isFile()) return false;
    const holdsExpected = async () => (await orIfMissing<string | null>(readFile(target, 'utf8'), null)) === expected;
    if (!next) {
      if (!await holdsExpected()) return false;
      await rm(target, { force: true });
      return true;
    }
    await mkdir(dirname(target), { recursive: true });
    const temporary = join(dirname(target), `.happier-${randomUUID()}.tmp`);
    try {
      await writeFile(temporary, next.content);
      if (stats) await chmod(temporary, stats.mode);
      const modifiedAt = new Date(next.modifiedAt);
      await utimes(temporary, modifiedAt, modifiedAt);
      if (!await holdsExpected()) return false;
      await rename(temporary, target);
      return true;
    } finally {
      await rm(temporary, { force: true });
    }
  }

  private async readStable(path: string, stats: Stats): Promise<AgentFile | null> {
    const stamp = `${stats.ino}:${stats.size}:${stats.mtimeMs}:${stats.ctimeMs}`;
    const seen = this.seen.get(path);
    if (seen?.stamp === stamp) return seen.file;
    const bytes = await readFile(this.resolve(path));
    let file: AgentFile | null = null;
    try {
      file = { path, content: new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(bytes), modifiedAt: Math.round(stats.mtimeMs) };
    } catch {
      // Not text.
    }
    this.seen.set(path, { stamp, file });
    return file;
  }

  private async walk(directory: string): Promise<string[]> {
    const entries = await orIfMissing<Dirent[]>(readdir(this.resolve(directory), { withFileTypes: true }), []);
    const found = await Promise.all(entries.map(async (entry) => {
      const path = `${directory}/${entry.name}`;
      return entry.isDirectory() ? await this.walk(path) : [path];
    }));
    return found.flat();
  }

  private resolve(path: string): string {
    return join(this.homeDir, ...path.split('/'));
  }
}
