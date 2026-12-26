import { createHash, randomUUID } from 'node:crypto';
import { mkdir, readdir, rename, rm, rmdir, stat, utimes } from 'node:fs/promises';
import { basename, join } from 'node:path';

import { configuration } from '@/configuration';
import { adoptSessionMediaSourceFile } from '@/session/sessionMedia/adoptSessionMediaSourceFile';
import { logger } from '@/ui/logger';

/**
 * Copies of the files an agent sent the user with Claude Code's `SendUserFile`.
 *
 * A send only carries the file's path, and a client asks for a video or a document when the user
 * opens it. By then the agent may have deleted or replaced it (a rendered draft, usually), and the
 * user is left with a file that never opens. The copy is taken when the send finishes; on APFS and
 * other copy-on-write filesystems it takes no space while the original is unchanged.
 *
 * Layout: `<home>/sent-files/<hash of the path>/<tool call>/<name>`, newest call first when read.
 */
type Options = Readonly<{ root?: string }>;

/** As long as Claude Code keeps the conversation itself by default (`cleanupPeriodDays`). */
const KEPT_FOR_MS = 30 * 24 * 60 * 60 * 1000;

function sentFilesRoot(options: Options): string {
    return options.root ?? join(configuration.happyHomeDir, 'sent-files');
}

function pathKey(path: string): string {
    return createHash('sha256').update(path).digest('hex').slice(0, 32);
}

function readRecord(value: unknown): Record<string, unknown> | null {
    return value && typeof value === 'object' && !Array.isArray(value) ? value as Record<string, unknown> : null;
}

/** The files of a finished `SendUserFile`, told from other results by the id Claude gives each one. */
function readFinishedSend(message: unknown): Readonly<{ toolUseId: string; paths: string[] }> | null {
    const record = readRecord(message);
    if (record?.type !== 'user') return null;
    const attachments = readRecord(record.toolUseResult)?.attachments;
    const content = readRecord(record.message)?.content;
    if (!Array.isArray(attachments) || !Array.isArray(content)) return null;
    const toolUseId = content.map(readRecord).find((block) => block?.type === 'tool_result')?.tool_use_id;
    if (typeof toolUseId !== 'string' || !/^[\w-]+$/.test(toolUseId)) return null;
    const paths = attachments.map(readRecord).flatMap((file) => (
        typeof file?.path === 'string' && file.path && typeof file.file_uuid === 'string' ? [file.path] : []
    ));
    return paths.length > 0 ? { toolUseId, paths } : null;
}

/** Keeps what a finished `SendUserFile` sent; any other message is ignored. Never throws. */
export async function keepSentFiles(message: unknown, options: Options = {}): Promise<void> {
    const send = readFinishedSend(message);
    if (!send) return;
    const root = sentFilesRoot(options);
    for (const path of send.paths) {
        try {
            await keepSentFile(root, send.toolUseId, path);
        } catch (error) {
            logger.debug('[sent-files] Could not keep a sent file:', error);
        }
    }
    await removeOldSends(root).catch((error) => logger.debug('[sent-files] Could not remove old copies:', error));
}

async function keepSentFile(root: string, toolUseId: string, path: string): Promise<void> {
    const source = await stat(path);
    // Past the download limit no client could ask for the copy either.
    if (!source.isFile() || source.size > configuration.filesDownloadMaxFileBytes) return;
    const sends = join(root, pathKey(path));
    const kept = join(sends, toolUseId);
    // The transcript can be read again (a resumed session): the copy is of when it was sent.
    if (await stat(kept).catch(() => null)) return;
    const partial = join(sends, `.${toolUseId}-${randomUUID()}`);
    try {
        await mkdir(partial, { recursive: true, mode: 0o700 });
        await adoptSessionMediaSourceFile({ sourcePath: path, destinationPath: join(partial, basename(path)) });
        const now = new Date();
        await utimes(partial, now, now);
        await rename(partial, kept);
    } catch (error) {
        await rm(partial, { recursive: true, force: true });
        throw error;
    }
}

/** The copy kept from the latest time `path` was sent, or null when it never was (or is too old). */
export async function findKeptSentFile(path: string, options: Options = {}): Promise<string | null> {
    const sends = join(sentFilesRoot(options), pathKey(path));
    const [latest] = await readSends(sends);
    if (!latest) return null;
    const kept = join(latest.directory, basename(path));
    return (await stat(kept).catch(() => null))?.isFile() ? kept : null;
}

async function readSends(directory: string): Promise<ReadonlyArray<Readonly<{ directory: string; sentAtMs: number }>>> {
    const names = await readdir(directory).catch(() => [] as string[]);
    const sends = await Promise.all(names.filter((name) => !name.startsWith('.')).map(async (name) => {
        const send = join(directory, name);
        const stats = await stat(send).catch(() => null);
        return stats?.isDirectory() ? [{ directory: send, sentAtMs: stats.mtimeMs }] : [];
    }));
    return sends.flat().sort((a, b) => b.sentAtMs - a.sentAtMs);
}

async function removeOldSends(root: string): Promise<void> {
    const oldest = Date.now() - KEPT_FOR_MS;
    for (const name of await readdir(root).catch(() => [] as string[])) {
        const sends = join(root, name);
        const expired = (await readSends(sends)).filter((send) => send.sentAtMs < oldest);
        if (expired.length === 0) continue;
        for (const send of expired) await rm(send.directory, { recursive: true, force: true });
        // Only when nothing is left: another session may be keeping the same path right now.
        await rmdir(sends).catch(() => undefined);
    }
}
