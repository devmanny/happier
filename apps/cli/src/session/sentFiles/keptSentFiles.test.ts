import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, utimesSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterEach, beforeEach, describe, expect, it } from 'vitest';

import { findKeptSentFile, keepSentFiles } from './keptSentFiles';

let root: string;
let project: string;

beforeEach(() => {
    const base = mkdtempSync(join(tmpdir(), 'happier-kept-sent-files-'));
    root = join(base, 'home', 'sent-files');
    project = join(base, 'project');
    mkdirSync(project, { recursive: true });
});

afterEach(() => {
    rmSync(join(project, '..'), { recursive: true, force: true });
});

/** Claude Code 2.1.326's transcript record for a finished `SendUserFile` (25 Dec 2026). */
function sent(toolUseId: string, ...paths: string[]): unknown {
    return {
        type: 'user',
        uuid: `record-${toolUseId}`,
        message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: toolUseId, content: `${paths.length} files delivered to user.` }] },
        toolUseResult: {
            caption: 'The five proposals',
            display: 'render',
            attachments: paths.map((path) => ({
                path, size: 5, isImage: false, media_type: 'video/mp4', pathValidated: true, file_uuid: `uuid-${toolUseId}`,
            })),
        },
    };
}

describe('files the agent sent the user', () => {
    it('are still there after the agent deletes them', async () => {
        const video = join(project, 'proposals.mp4');
        writeFileSync(video, 'video');
        await keepSentFiles(sent('toolu_1', video), { root });
        rmSync(video);

        const kept = await findKeptSentFile(video, { root });

        expect(kept && readFileSync(kept, 'utf8')).toBe('video');
    });

    it('keep what was sent when the agent writes the same file again', async () => {
        const video = join(project, 'proposals.mp4');
        writeFileSync(video, 'first');
        await keepSentFiles(sent('toolu_1', video), { root });
        writeFileSync(video, 'half-written');

        const kept = await findKeptSentFile(video, { root });

        expect(kept && readFileSync(kept, 'utf8')).toBe('first');
    });

    it('give the latest send of a path sent more than once', async () => {
        const video = join(project, 'proposals.mp4');
        writeFileSync(video, 'first');
        await keepSentFiles(sent('toolu_1', video), { root });
        const [entry] = readdirSync(root);
        utimesSync(join(root, entry!, 'toolu_1'), new Date(Date.now() - 60_000), new Date(Date.now() - 60_000));
        writeFileSync(video, 'second');
        await keepSentFiles(sent('toolu_2', video), { root });

        const kept = await findKeptSentFile(video, { root });

        expect(kept && readFileSync(kept, 'utf8')).toBe('second');
    });

    it('are not replaced when the same record is read again later', async () => {
        const video = join(project, 'proposals.mp4');
        writeFileSync(video, 'sent');
        await keepSentFiles(sent('toolu_1', video), { root });
        writeFileSync(video, 'changed since');
        await keepSentFiles(sent('toolu_1', video), { root });

        const kept = await findKeptSentFile(video, { root });

        expect(kept && readFileSync(kept, 'utf8')).toBe('sent');
    });

    it('keep every file of a send, and one already gone does not lose the others', async () => {
        const one = join(project, 'one.mp4');
        const two = join(project, 'two.pdf');
        writeFileSync(two, 'two');
        await keepSentFiles(sent('toolu_1', one, two), { root });

        expect(await findKeptSentFile(one, { root })).toBeNull();
        const kept = await findKeptSentFile(two, { root });
        expect(kept && readFileSync(kept, 'utf8')).toBe('two');
    });

    it('go away 30 days after they were sent', async () => {
        const old = join(project, 'old.mp4');
        const recent = join(project, 'recent.mp4');
        writeFileSync(old, 'old');
        writeFileSync(recent, 'recent');
        await keepSentFiles(sent('toolu_1', old), { root });
        const past = new Date(Date.now() - 31 * 24 * 60 * 60 * 1000);
        const [entry] = readdirSync(root);
        utimesSync(join(root, entry!, 'toolu_1'), past, past);

        await keepSentFiles(sent('toolu_2', recent), { root });

        expect(await findKeptSentFile(old, { root })).toBeNull();
        expect(await findKeptSentFile(recent, { root })).not.toBeNull();
        expect(readdirSync(root)).toHaveLength(1);
    });

    it('are the only thing kept: other tools and messages leave nothing', async () => {
        const file = join(project, 'notes.txt');
        writeFileSync(file, 'notes');
        for (const message of [
            { type: 'user', message: { role: 'user', content: 'hello' } },
            { type: 'user', message: { content: [{ type: 'tool_result', tool_use_id: 'toolu_1' }] }, toolUseResult: { file: { filePath: file } } },
            { type: 'user', message: { content: [{ type: 'tool_result', tool_use_id: 'toolu_1' }] }, toolUseResult: { attachments: [{ path: file }] } },
            { type: 'assistant', message: { content: [{ type: 'tool_use', id: 'toolu_1', name: 'SendUserFile', input: { files: [file] } }] } },
            null,
        ]) {
            await keepSentFiles(message, { root });
        }

        expect(existsSync(root)).toBe(false);
    });
});
