import { randomUUID } from 'crypto';
import type { Stats } from 'fs';
import { rm, stat } from 'fs/promises';
import { tmpdir } from 'os';
import { basename, join } from 'path';

import { configuration } from '@/configuration';
import type { FilesystemAccessPolicy } from '@/rpc/handlers/fileSystem/accessPolicy/filesystemAccessPolicy';
import { authorizeFilesystemPath } from '@/rpc/handlers/fileSystem/accessPolicy/filesystemPathAuthorization';
import { findKeptSentFile } from '@/session/sentFiles/keptSentFiles';

import type { DownloadTransferSource } from './downloadTransferSource';
import { buildZipArchive } from '../download/buildZipArchive';
import {
    isServerRoutedTransferOverSizeLimit,
    SESSION_RPC_FILE_TRANSFER_SIZE_LIMIT_ERROR,
} from '../policy/sessionRpcTransferPolicy';

export type WorkspaceFileDownloadSource = DownloadTransferSource;

type WorkspaceFileDownloadSourceResult =
    | Readonly<{ success: true; source: WorkspaceFileDownloadSource }>
    | Readonly<{ success: false; error: string }>;

function createTempDownloadZipPath(): string {
    return join(tmpdir(), 'happier', 'file-zips', `${randomUUID()}.zip`);
}

/** The file, or the copy kept when the agent sent it to the user if it has since deleted it. */
async function statOrKeptCopy(
    resolvedPath: string,
    requestedPath: string,
): Promise<Readonly<{ filePath: string; sourceStats: Stats }>> {
    try {
        return { filePath: resolvedPath, sourceStats: await stat(resolvedPath) };
    } catch (error) {
        if ((error as NodeJS.ErrnoException).code !== 'ENOENT') throw error;
        // Kept under the path the agent sent, which is the one the client asks for.
        const kept = await findKeptSentFile(requestedPath) ?? await findKeptSentFile(resolvedPath);
        if (!kept) throw error;
        return { filePath: kept, sourceStats: await stat(kept) };
    }
}

export async function resolveWorkspaceFileDownloadSource(input: Readonly<{
    workingDirectory: string;
    accessPolicy?: FilesystemAccessPolicy;
    path: unknown;
    asZip: unknown;
    additionalAllowedReadDirs?: readonly string[];
    sessionRpcTransferMaxBytes?: number | null;
}>): Promise<WorkspaceFileDownloadSourceResult> {
    const path = typeof input.path === 'string' ? input.path : '';
    const asZip = Boolean(input.asZip);
    if (!path) {
        return { success: false, error: 'Missing path' };
    }

    const validation = authorizeFilesystemPath({
        targetPath: path,
        defaultDirectory: input.workingDirectory,
        accessPolicy: input.accessPolicy ?? { kind: 'osUser' },
        additionalAllowedDirs: input.additionalAllowedReadDirs,
    });
    if (!validation.valid) {
        return { success: false, error: validation.error };
    }

    if (!asZip) {
        const { filePath, sourceStats } = await statOrKeptCopy(validation.resolvedPath, path);
        if (!sourceStats.isFile()) {
            return { success: false, error: 'Download is only supported for files' };
        }
        if (isServerRoutedTransferOverSizeLimit(sourceStats.size, input.sessionRpcTransferMaxBytes ?? null)) {
            return { success: false, error: SESSION_RPC_FILE_TRANSFER_SIZE_LIMIT_ERROR };
        }
        if (sourceStats.size > configuration.filesDownloadMaxFileBytes) {
            return { success: false, error: 'File exceeds download size limit' };
        }

        return {
            success: true,
            source: {
                filePath,
                deleteFileOnClose: false,
                sizeBytes: sourceStats.size,
                name: basename(validation.resolvedPath),
            },
        };
    }

    const zipPath = createTempDownloadZipPath();
    try {
        await buildZipArchive({
            sourcePath: validation.resolvedPath,
            zipPath,
            excludedTopLevelDirs: configuration.filesZipExcludedTopLevelDirs,
            maxEntryCount: configuration.filesZipMaxEntryCount,
            maxTotalBytes: configuration.filesZipMaxTotalBytes,
            maxOutputBytes: configuration.filesDownloadMaxFileBytes,
        });

        const zipStats = await stat(zipPath);
        if (isServerRoutedTransferOverSizeLimit(zipStats.size, input.sessionRpcTransferMaxBytes ?? null)) {
            await rm(zipPath, { force: true });
            return { success: false, error: SESSION_RPC_FILE_TRANSFER_SIZE_LIMIT_ERROR };
        }
        if (zipStats.size > configuration.filesDownloadMaxFileBytes) {
            await rm(zipPath, { force: true });
            return { success: false, error: 'Zip exceeds download size limit' };
        }

        return {
            success: true,
            source: {
                filePath: zipPath,
                deleteFileOnClose: true,
                sizeBytes: zipStats.size,
                name: `${basename(validation.resolvedPath)}.zip`,
            },
        };
    } catch (error) {
        await rm(zipPath, { force: true }).catch(() => undefined);
        throw error;
    }
}
