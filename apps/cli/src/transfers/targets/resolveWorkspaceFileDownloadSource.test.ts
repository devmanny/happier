import { afterEach, describe, expect, it } from 'vitest';
import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';

import { configuration } from '@/configuration';
import { keepSentFiles } from '@/session/sentFiles/keptSentFiles';

import { SESSION_RPC_FILE_TRANSFER_SIZE_LIMIT_ERROR } from '../policy/sessionRpcTransferPolicy';
import { resolveWorkspaceFileDownloadSource } from './resolveWorkspaceFileDownloadSource';

const createdPaths = new Set<string>();

function createWorkspace(): string {
    const workspace = mkdtempSync(join(tmpdir(), 'happier-transfer-download-source-'));
    createdPaths.add(workspace);
    return workspace;
}

afterEach(() => {
    for (const path of createdPaths) {
        rmSync(path, { recursive: true, force: true });
    }
    createdPaths.clear();
});

describe('resolveWorkspaceFileDownloadSource', () => {
    it('allows absolute download sources outside the default directory by default', async () => {
        const workspace = createWorkspace();
        const outside = createWorkspace();
        writeFileSync(join(outside, 'hello.txt'), 'hello\n', 'utf8');

        await expect(
            resolveWorkspaceFileDownloadSource({
                workingDirectory: workspace,
                path: join(outside, 'hello.txt'),
                asZip: false,
            }),
        ).resolves.toMatchObject({
            success: true,
            source: {
                filePath: join(outside, 'hello.txt'),
            },
        });
    });

    it('returns a direct file source for non-zip downloads', async () => {
        const workspace = createWorkspace();
        writeFileSync(join(workspace, 'hello.txt'), 'hello\n', 'utf8');

        await expect(
            resolveWorkspaceFileDownloadSource({
                workingDirectory: workspace,
                path: 'hello.txt',
                asZip: false,
            }),
        ).resolves.toMatchObject({
            success: true,
            source: {
                deleteFileOnClose: false,
                sizeBytes: 6,
                name: 'hello.txt',
            },
        });
        const result = await resolveWorkspaceFileDownloadSource({
            workingDirectory: workspace,
            path: 'hello.txt',
            asZip: false,
        });
        expect(result.success).toBe(true);
        if (result.success) {
            expect(result.source.filePath.endsWith('/hello.txt')).toBe(true);
            expect(result.source.filePath).toContain('happier-transfer-download-source-');
        }
    });

    it('rejects directory downloads unless zip mode is requested', async () => {
        const workspace = createWorkspace();
        mkdirSync(join(workspace, 'folder'), { recursive: true });

        await expect(
            resolveWorkspaceFileDownloadSource({
                workingDirectory: workspace,
                path: 'folder',
                asZip: false,
            }),
        ).resolves.toEqual({
            success: false,
            error: 'Download is only supported for files',
        });
    });

    it('rejects absolute download sources outside configured restricted roots', async () => {
        const workspace = createWorkspace();
        const outside = createWorkspace();
        writeFileSync(join(outside, 'hello.txt'), 'hello\n', 'utf8');

        const result = await resolveWorkspaceFileDownloadSource({
            workingDirectory: workspace,
            path: join(outside, 'hello.txt'),
            asZip: false,
            accessPolicy: { kind: 'restrictedRoots', roots: [workspace] },
        });

        expect(result).toMatchObject({ success: false });
        expect(String((result as { error?: string }).error ?? '')).toContain('outside the allowed directories');
    });

    it('builds a temporary zip source for directory downloads', async () => {
        const workspace = createWorkspace();
        mkdirSync(join(workspace, 'folder'), { recursive: true });
        writeFileSync(join(workspace, 'folder', 'hello.txt'), 'hello\n', 'utf8');

        const result = await resolveWorkspaceFileDownloadSource({
            workingDirectory: workspace,
            path: 'folder',
            asZip: true,
        });

        expect(result.success).toBe(true);
        if (!result.success) {
            return;
        }

        expect(result.source.deleteFileOnClose).toBe(true);
        expect(result.source.name).toBe('folder.zip');
        expect(result.source.sizeBytes).toBeGreaterThan(0);
        expect(existsSync(result.source.filePath)).toBe(true);
        createdPaths.add(result.source.filePath);
    });

    it('fails closed when the selected session-routed size limit is exceeded', async () => {
        const workspace = createWorkspace();
        writeFileSync(join(workspace, 'hello.txt'), 'hello\n', 'utf8');

        await expect(
            resolveWorkspaceFileDownloadSource({
                workingDirectory: workspace,
                path: 'hello.txt',
                asZip: false,
                sessionRpcTransferMaxBytes: 4,
            }),
        ).resolves.toEqual({
            success: false,
            error: SESSION_RPC_FILE_TRANSFER_SIZE_LIMIT_ERROR,
        });
    });

    it('serves the copy kept when it was sent once the agent has deleted the file', async () => {
        const workspace = createWorkspace();
        const home = createWorkspace();
        const video = join(workspace, 'proposals.mp4');
        writeFileSync(video, 'video', 'utf8');
        const restoreHome = configuration.happyHomeDir;
        Object.assign(configuration, { happyHomeDir: home });
        try {
            await keepSentFiles({
                type: 'user',
                message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: 'toolu_1' }] },
                toolUseResult: { attachments: [{ path: video, size: 5, file_uuid: 'uuid-1' }] },
            });
            rmSync(video);

            const resolved = await resolveWorkspaceFileDownloadSource({ workingDirectory: workspace, path: video, asZip: false });

            expect(resolved).toMatchObject({ success: true, source: { deleteFileOnClose: false, sizeBytes: 5, name: 'proposals.mp4' } });
        } finally {
            Object.assign(configuration, { happyHomeDir: restoreHome });
        }
    });

    it('still fails for a missing file that was never sent', async () => {
        const workspace = createWorkspace();

        await expect(
            resolveWorkspaceFileDownloadSource({ workingDirectory: workspace, path: join(workspace, 'gone.mp4'), asZip: false }),
        ).rejects.toMatchObject({ code: 'ENOENT' });
    });
});
