import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterEach, describe, expect, it, vi } from 'vitest';

import { buildHappierReplayPromptFromDialog } from '@happier-dev/agents';

import type { InheritedUncertainPendingDelivery } from '@/api/session/sessionClientPort';
import {
  classifyClaudeInheritedPendingDelivery,
  recoverClaudeUnifiedInheritedPendingDeliveries,
} from './inheritedPendingDeliveryRecovery';

// Row shapes as Claude Code 2.x writes them (observed on the 2026-11-10 restart incident).
const iso = (ms: number) => new Date(ms).toISOString();
let uuidSeq = 0;
const nextUuid = () => `00000000-0000-4000-8000-${String(++uuidSeq).padStart(12, '0')}`;
const userPrompt = (text: string, atMs: number, extra: Record<string, unknown> = {}) => ({
  type: 'user', uuid: nextUuid(), parentUuid: nextUuid(), sessionId: 'claude-1', timestamp: iso(atMs), isSidechain: false,
  userType: 'external', promptSource: 'typed', message: { role: 'user', content: text }, ...extra,
});
const nativeQueue = (operation: 'enqueue' | 'remove', text: string, atMs: number) => ({
  type: 'queue-operation', operation, content: text, sessionId: 'claude-1', timestamp: iso(atMs),
});
const queuedCommand = (text: string, atMs: number) => ({
  type: 'attachment', uuid: nextUuid(), parentUuid: nextUuid(), sessionId: 'claude-1', timestamp: iso(atMs), isSidechain: false,
  attachment: { type: 'queued_command', prompt: text, commandMode: 'prompt', origin: { kind: 'human' }, timestamp: iso(atMs) },
});
const assistant = (atMs: number) => ({
  type: 'assistant', uuid: nextUuid(), sessionId: 'claude-1', timestamp: iso(atMs), isSidechain: false,
  message: { role: 'assistant', content: [{ type: 'text', text: 'ok' }] },
});

const CREATED = Date.parse('2026-11-10T16:36:31.459Z');
const RESTART = Date.parse('2026-11-10T16:57:34.000Z');
const PROMPT = 'Acabo de reiniciar la MAC, revisa si llegó todo';
// The seed a handoff prefixes to the target's first prompt, quoting the earlier conversation.
const replaySeed = (quoted: string) => buildHappierReplayPromptFromDialog({
  previousSessionId: 'sess_prev',
  strategy: 'recent_messages',
  recentMessagesCount: 10,
  dialog: [{ role: 'User', createdAt: 1, text: quoted }, { role: 'Assistant', createdAt: 2, text: 'listo' }],
});

function classify(rows: readonly unknown[], overrides: Partial<Parameters<typeof classifyClaudeInheritedPendingDelivery>[0]> = {}) {
  return classifyClaudeInheritedPendingDelivery({
    promptText: PROMPT,
    createdAtMs: CREATED,
    evidenceBeforeMs: RESTART,
    transcriptRows: rows,
    predecessorConfirmedDead: true,
    competingPromptTexts: [],
    ...overrides,
  });
}

describe('classifyClaudeInheritedPendingDelivery', () => {
  it('is received when the predecessor consumed exactly this prompt once', () => {
    expect(classify([assistant(CREATED - 5_000), userPrompt(PROMPT, CREATED + 60_000)])).toBe('received');
    // A steer consumed from Claude's native queue, pasted-content markers and all.
    expect(classify([
      nativeQueue('enqueue', `<pasted_content id="9b65">\n${PROMPT}\n</pasted_content id="9b65">`, CREATED + 60_000),
      nativeQueue('remove', PROMPT, CREATED + 70_000),
      queuedCommand(`<pasted_content id="9b65">\n${PROMPT}\n</pasted_content id="9b65">`, CREATED + 70_000),
    ])).toBe('received');
  });

  it('is received for a consumed steer whose consumption row is stamped before its enqueue (incident cmwyimjvw4buyqh01nx3pp1oh)', () => {
    // Claude 2.1.326 stamps the queued_command attachment with the submit time, ~60 ms before the
    // enqueue row, and writes it after the remove row. A successor must settle it, never resend it.
    const steerAt = CREATED + 60_000;
    expect(classify([
      nativeQueue('enqueue', PROMPT, steerAt + 64),
      userPrompt('[tool result]', steerAt + 8_733),
      nativeQueue('remove', PROMPT, steerAt + 8_751),
      queuedCommand(PROMPT, steerAt),
      assistant(steerAt + 9_000),
    ])).toBe('received');
  });

  it('settles, never resends, a WhatsApp prompt Claude recorded without its bidi isolates (incident cmwyimjvw4buyqh01nx3pp1oh)', () => {
    // The verdict was not_received and the row ran a fifth time: the stored text carries U+2068/U+2069
    // around each @mention and Claude records the prompt without them, so nothing matched at all.
    const stored = 'lo de ED   @\u2068Rosy\u2069 @\u2068Daniel\u00a0Durand\u00a0TrimRx\u2069 me pasan los precios finales?';
    const recorded = 'lo de ED   @Rosy @Daniel\u00a0Durand\u00a0TrimRx me pasan los precios finales?';
    expect(classify([assistant(CREATED - 5_000), userPrompt(recorded, CREATED + 60_000)], { promptText: stored })).toBe('received');
    expect(classify([
      nativeQueue('enqueue', recorded, CREATED + 60_064),
      nativeQueue('remove', recorded, CREATED + 68_751),
      queuedCommand(recorded, CREATED + 60_000),
    ], { promptText: stored })).toBe('received');
  });

  it('recognizes the prompt with the provider-only context Happier appends, and nothing else', () => {
    const board = '[Happier · your open tasks (update them with tarea_actualizar and their id).]\n- t1 Publicar build';
    expect(classify([userPrompt(`${PROMPT}\n\n${board}`, CREATED + 1_000)])).toBe('received');
    expect(classify([userPrompt(`${PROMPT}\n\n<happier_session_reference>\n- session id: s2\n</happier_session_reference>`, CREATED + 1_000)])).toBe('received');
    // A different, longer message that merely starts with the same words is not this prompt.
    expect(classify([userPrompt(`${PROMPT}\n\nY además revisa los logs`, CREATED + 1_000)])).toBe('undetermined');
  });

  it('recognizes the first prompt after a handoff, which carries the replay seed before it (incident cmvxboooo00r1ko0191208wlt)', () => {
    const board = '[Happier · your open tasks (update them with tarea_actualizar and their id).]\n- t1 Publicar build';
    // Claude wraps the whole paste; the seed quotes the earlier conversation, this prompt included.
    const wrapped = (text: string) => `\n\n<pasted_content id="3c5d">\n${text}\n</pasted_content id="3c5d">\n`;
    const seed = replaySeed(PROMPT);
    expect(classify([userPrompt(wrapped(`${seed}\n\n${PROMPT}`), CREATED + 1_000)])).toBe('received');
    expect(classify([userPrompt(wrapped(`${seed}\n\n${PROMPT}\n\n${board}`), CREATED + 1_000)])).toBe('received');
    // Another prompt after the same seed only quotes this one.
    expect(classify([userPrompt(`${seed}\n\notra pregunta`, CREATED + 1_000)])).toBe('undetermined');
    // Only Happier's own seed may precede the stored text.
    expect(classify([userPrompt(`Texto previo cualquiera\n\n${PROMPT}`, CREATED + 1_000)])).toBe('undetermined');
  });

  it('is not received when the dead predecessor never consumed it, even if its native queue held it', () => {
    // The 2026-11-10 incident: enqueued 79 s after the claim, never removed, then the Mac restarted.
    expect(classify([assistant(CREATED - 1_000), nativeQueue('enqueue', PROMPT, CREATED + 256_000)])).toBe('not_received');
    // Never reached Claude at all.
    expect(classify([assistant(CREATED - 1_000)])).toBe('not_received');
  });

  it('stays undetermined whenever the evidence could be another prompt or the predecessor may still act', () => {
    // Two identical consumptions, or another inherited row with the same text: no exact identity.
    expect(classify([userPrompt(PROMPT, CREATED + 1_000), userPrompt(PROMPT, CREATED + 2_000)])).toBe('undetermined');
    expect(classify([userPrompt(PROMPT, CREATED + 1_000)], { competingPromptTexts: [`  ${PROMPT}\n`] })).toBe('undetermined');
    // Delivered inside a larger prompt (batched or with a replay seed).
    expect(classify([userPrompt(`contexto previo\n\n${PROMPT}`, CREATED + 1_000)])).toBe('undetermined');
    // Claude took it out of its queue but the consumption row is missing.
    expect(classify([nativeQueue('enqueue', PROMPT, CREATED + 1_000), nativeQueue('remove', PROMPT, CREATED + 2_000)])).toBe('undetermined');
    // No proof the predecessor is gone: its terminal may still be holding the prompt.
    expect(classify([nativeQueue('enqueue', PROMPT, CREATED + 1_000)], { predecessorConfirmedDead: false })).toBe('undetermined');
    expect(classify([], { predecessorConfirmedDead: false })).toBe('undetermined');
    // No readable transcript at all.
    expect(classify([], { transcriptRows: null })).toBe('undetermined');
    // A transcript that starts after the row existed may not be the one its claimant wrote.
    expect(classify([assistant(CREATED + 1_000), nativeQueue('enqueue', PROMPT, CREATED + 2_000)])).toBe('undetermined');
  });

  it('only counts the predecessor window, after the row existed and before this runner started', () => {
    // The same text sent earlier was an older message; one after the restart is this runner's own.
    expect(classify([userPrompt(PROMPT, CREATED - 60_000), userPrompt(PROMPT, RESTART + 5_000)])).toBe('not_received');
    // Sidechain and meta rows are not the main conversation receiving the prompt.
    expect(classify([
      assistant(CREATED - 1_000),
      userPrompt(PROMPT, CREATED + 1_000, { isSidechain: true }),
      userPrompt(PROMPT, CREATED + 2_000, { isMeta: true }),
    ])).toBe('not_received');
  });
});

describe('recoverClaudeUnifiedInheritedPendingDeliveries', () => {
  let dir: string | null = null;
  afterEach(async () => {
    if (dir) await rm(dir, { recursive: true, force: true });
    dir = null;
  });

  async function transcript(rows: readonly unknown[]): Promise<string> {
    dir = await mkdtemp(join(tmpdir(), 'inherited-delivery-'));
    const path = join(dir, 'claude-1.jsonl');
    await writeFile(path, `${rows.map((row) => JSON.stringify(row)).join('\n')}\n`);
    return path;
  }

  const inherited = (localId: string, text: string, extra: Partial<InheritedUncertainPendingDelivery> = {}): InheritedUncertainPendingDelivery => ({
    localId,
    createdAt: CREATED,
    requestedAction: { v: 1, kind: 'enqueue' },
    message: { role: 'user', content: { type: 'text', text } } as InheritedUncertainPendingDelivery['message'],
    earlierQueuedLocalIds: [],
    ...extra,
  });

  function client(rows: InheritedUncertainPendingDelivery[], settled: boolean = true) {
    return {
      listInheritedUncertainPendingDeliveries: vi.fn(async () => rows),
      settleInheritedPendingDeliveryAccepted: vi.fn(async () => settled),
      redeliverInheritedPendingDelivery: vi.fn(async () => true),
    };
  }

  it('settles what the predecessor consumed, resends what it never got, and leaves the rest to the owner', async () => {
    const path = await transcript([
      assistant(CREATED - 1_000),
      userPrompt('primero', CREATED + 10_000),
      nativeQueue('enqueue', 'segundo', CREATED + 20_000),
      userPrompt('tercero', CREATED + 30_000),
      userPrompt('tercero', CREATED + 40_000),
    ]);
    const port = client([
      inherited('consumed', 'primero'),
      inherited('lost', 'segundo', { earlierQueuedLocalIds: ['consumed'] }),
      inherited('ambiguous', 'tercero', { earlierQueuedLocalIds: ['consumed', 'lost'] }),
      inherited('unreadable', 'x', { message: null }),
    ]);

    const decisions = await recoverClaudeUnifiedInheritedPendingDeliveries({
      client: port, transcriptPath: path, predecessorConfirmedDead: true, evidenceBeforeMs: RESTART,
    });

    expect(decisions).toEqual([
      { localId: 'consumed', verdict: 'received', outcome: 'settled' },
      { localId: 'lost', verdict: 'not_received', outcome: 'resent' },
      { localId: 'ambiguous', verdict: 'undetermined', outcome: 'left' },
      { localId: 'unreadable', verdict: 'undetermined', outcome: 'left' },
    ]);
    expect(port.settleInheritedPendingDeliveryAccepted).toHaveBeenCalledTimes(1);
    expect(port.settleInheritedPendingDeliveryAccepted).toHaveBeenCalledWith('consumed');
    expect(port.redeliverInheritedPendingDelivery).toHaveBeenCalledTimes(1);
    expect(port.redeliverInheritedPendingDelivery).toHaveBeenCalledWith('lost');
  });

  it('retires the replay seed a settled handoff prompt carried, and never a seed it did not carry', async () => {
    const seed = replaySeed('lo anterior');
    const path = await transcript([assistant(CREATED - 1_000), userPrompt(`${seed}\n\nprimero`, CREATED + 10_000)]);
    const seedMetadata = (seedText: string) => ({
      replaySeedV1: { v: 1, seedText, sourceSessionId: 'sess_prev', sourceCutoffSeqInclusive: 4, createdAtMs: 1 },
    });
    const recover = async (initial: ReturnType<typeof seedMetadata>) => {
      let metadata: unknown = initial;
      const port = {
        ...client([inherited('handoff', 'primero')]),
        updateMetadata: vi.fn(async (updater: (current: any) => any) => { metadata = updater(metadata); }),
      };
      const decisions = await recoverClaudeUnifiedInheritedPendingDeliveries({
        client: port, transcriptPath: path, predecessorConfirmedDead: true, evidenceBeforeMs: RESTART,
      });
      return { decisions, metadata };
    };

    const delivered = await recover(seedMetadata(seed));
    expect(delivered.decisions).toEqual([{ localId: 'handoff', verdict: 'received', outcome: 'settled' }]);
    expect(delivered.metadata).toMatchObject({ replaySeedV1: { seedText: '', appliedToLocalId: 'handoff' } });

    // A later handoff's seed is still owed to the provider.
    const newer = replaySeed('otra conversación');
    expect((await recover(seedMetadata(newer))).metadata).toEqual(seedMetadata(newer));
  });

  it('does not settle an ordinary row behind one still unresolved, which the server would refuse', async () => {
    const path = await transcript([
      assistant(CREATED - 1_000),
      userPrompt('tercero', CREATED + 1_000), userPrompt('tercero', CREATED + 2_000),
      userPrompt('cuarto', CREATED + 3_000), userPrompt('quinto', CREATED + 4_000),
    ]);
    const port = client([
      inherited('ambiguous', 'tercero'),
      inherited('behind', 'cuarto', { earlierQueuedLocalIds: ['ambiguous'] }),
      // An exact action is settled out of order, as the server allows.
      inherited('steer', 'quinto', { earlierQueuedLocalIds: ['ambiguous', 'behind'], requestedAction: { v: 1, kind: 'steer_if_active' } }),
    ]);

    const decisions = await recoverClaudeUnifiedInheritedPendingDeliveries({
      client: port, transcriptPath: path, predecessorConfirmedDead: false, evidenceBeforeMs: RESTART,
    });

    expect(decisions.map((decision) => [decision.localId, decision.outcome])).toEqual([
      ['ambiguous', 'left'],
      ['behind', 'left'],
      ['steer', 'settled'],
    ]);
    expect(port.settleInheritedPendingDeliveryAccepted).toHaveBeenCalledTimes(1);
    expect(port.settleInheritedPendingDeliveryAccepted).toHaveBeenCalledWith('steer');
  });
});
