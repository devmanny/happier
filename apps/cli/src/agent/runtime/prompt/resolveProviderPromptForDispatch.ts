import {
    HAPPIER_STRUCTURED_INPUT_METADATA_KEY_V1,
    MENTION_BOUNDS,
    sanitizeMentionRefsV1,
} from '@happier-dev/protocol';

import { fitHappierReplaySeedWithinTotalBudget } from '@happier-dev/agents';

import { configuration } from '@/configuration';
import {
    resolveProviderPromptWithReplaySeed,
    type ReplaySeedSettlementResultV1,
} from '@/agent/runtime/replaySeed/replaySeedV1';
import {
    resolveStructuredInputProviderContextInMeta,
    type StructuredInputCatalogReaders,
} from '@/agent/runtime/prompt/resolveStructuredInputProviderContext';
import { buildSessionReferenceBlockV1, HAPPIER_SESSION_REFERENCE_OPEN_TAG } from '@/agent/runtime/prompt/sessionReferenceBlock';
import { AGENT_OTHER_THREADS_TURN_CONTEXT_HEADER } from '@/session/agentMemory/agentMemory';
import { logger } from '@/ui/logger';
import { getAgentMemory } from '@/session/agentMemory/startAgentMemory';
import { callerParentSessionId } from '@/session/agentTasks/runAgentTaskTool';
import { getAgentTasks } from '@/session/agentTasks/startAgentTasks';
import { CHILD_REQUESTS_GUIDANCE } from '@/session/lineage/childSessionNotice';

/**
 * Prompt finalization: the one place a queued user message becomes the exact prompt and
 * metadata a provider receives (D-21a).
 *
 * remote-dev has FOUR independent prompt-dispatch owners — the ACP family, Codex, Claude and
 * Gemini each run their own loop — so there is no single dispatch site to hook. The module
 * every one of them already shares is the replay seed, which is why finalization is built as
 * an enclosing owner around it rather than as a fifth parallel path. Every send and steer
 * across all four families passes through here.
 */

export type ProviderPromptDispatchSession = Readonly<{
    /** The Happier session; an agent thread's per-turn context is looked up by it. */
    sessionId?: string;
    getMetadataSnapshot: () => unknown;
    updateMetadata: (updater: (metadata: any) => any) => void | Promise<void>;
    refreshSessionSnapshotFromServerBestEffort?: (opts?: { reason: 'connect' | 'waitForMetadataUpdate' }) => Promise<void>;
    ensureMetadataSnapshot?: (opts?: { timeoutMs?: number; abortSignal?: AbortSignal }) => Promise<unknown>;
}>;

/**
 * D-27: the total resolved reference context in one message is bounded, and exceeding it
 * rejects the send rather than silently truncating references the user selected.
 *
 * `maxReferenceBlockChars` bounds the session text block on its own — inside that block the
 * overflow policy is to drop trailing entries and SAY SO, which is bounded and visible.
 * `maxResolvedContextChars` is the cross-kind total, so a message cannot assemble an unbounded
 * provider context out of several individually-bounded kinds.
 */
export class ResolvedMentionContextTooLargeError extends Error {
    readonly code = 'mention_resolved_context_too_large';
    readonly totalChars: number;
    readonly maxChars: number;

    constructor(totalChars: number, maxChars: number) {
        super(
            `Resolved composer reference context is ${totalChars} characters, over the ${maxChars} `
            + 'character limit for one message. Remove some references and send again.',
        );
        this.name = 'ResolvedMentionContextTooLargeError';
        this.totalChars = totalChars;
        this.maxChars = maxChars;
    }
}

function readResolvedContextChars(meta: unknown, key: 'skillMentions' | 'vendorPluginMentions'): number {
    if (!meta || typeof meta !== 'object' || Array.isArray(meta)) return 0;
    const envelope = (meta as Record<string, unknown>)[HAPPIER_STRUCTURED_INPUT_METADATA_KEY_V1];
    if (!envelope || typeof envelope !== 'object' || Array.isArray(envelope)) return 0;
    const records = (envelope as Record<string, unknown>)[key];
    if (!Array.isArray(records) || records.length === 0) return 0;
    // The serialized records are exactly what the provider adapters read, so their length is the
    // context this message spends — not an approximation of it.
    return JSON.stringify(records).length;
}

function countInboundReferences(meta: unknown): number {
    if (!meta || typeof meta !== 'object' || Array.isArray(meta)) return 0;
    const envelope = (meta as Record<string, unknown>)[HAPPIER_STRUCTURED_INPUT_METADATA_KEY_V1];
    if (!envelope || typeof envelope !== 'object' || Array.isArray(envelope)) return 0;
    return sanitizeMentionRefsV1((envelope as Record<string, unknown>).mentions).length;
}

export type ResolvedProviderPromptForDispatch = Readonly<{
    providerPrompt: string;
    /** The dispatch metadata, with composer references resolved to provider context. */
    meta: unknown;
    seedApplied: boolean;
    seedText: string;
    /**
     * Retire the replay seed. The caller invokes this only after the provider ACCEPTED
     * this prompt; a prompt rejected before effect leaves the seed live for the retry.
     */
    settleReplaySeedOnProviderAcceptance: () => Promise<ReplaySeedSettlementResultV1>;
}>;

/** Advisory context: a read failure never blocks the send, but it is logged. */
async function readAdvisory<T>(label: string, read: () => Promise<T | null>): Promise<T | null> {
    try {
        return await read();
    } catch (error) {
        logger.warn(`[PromptDispatch] Agent ${label} unavailable (non-fatal)`, {
            error: error instanceof Error ? error.message : String(error),
        });
        return null;
    }
}

const AGENT_TASK_BOARD_HEADER = '[Happier · your open tasks (update them with tarea_actualizar and their id).]';
const PARENT_REQUESTS_HEADER = '[Happier · you are a child session: you report to session';

/**
 * A child's standing instruction, with its open requests: what it waits on lives as tasks on its
 * parent's board, so the parent reads every child's needs from the account's tasks at each of its
 * turns instead of from the notices it was sent (Manny's ask, Dec 2026).
 */
function parentRequestsBlock(parentSessionId: string, requests: string | null): string {
  return [
    `${PARENT_REQUESTS_HEADER} ${parentSessionId}, which answers you and tells the user what you need.]`,
    'Whenever you wait on anything from it or from the user (an answer, a decision, data, an approval), leave it as a task:'
      + ' tarea_crear with assignee "parent" and a title that says exactly what you need. Close it (tarea_actualizar, status done)'
      + ' once it is resolved, wherever the answer came from. Say it plainly at the end of your turn too.'
      + ' A permission prompt or a question you ask the user with a tool goes on its board by itself; leave no task for those.',
    ...(requests ? ['Your open requests:', requests] : []),
  ].join('\n');
}

/**
 * Whether `suffix` is the provider-only context this owner appends after the prompt body, joined
 * by a blank line: Session references, then the agent turn context. It lets recovery recognize a
 * delivered prompt in a provider transcript without reproducing that context.
 */
export function isHappierProviderOnlyPromptSuffix(suffix: string): boolean {
    return [HAPPIER_SESSION_REFERENCE_OPEN_TAG, AGENT_OTHER_THREADS_TURN_CONTEXT_HEADER, AGENT_TASK_BOARD_HEADER, PARENT_REQUESTS_HEADER]
        .some((header) => suffix.startsWith(header));
}

/** What a thread hears at each turn start: its other threads, its open tasks, then, for a child, its requests to its parent. */
async function readAgentTurnContext(sessionId: string | undefined): Promise<string | null> {
    const memory = getAgentMemory(sessionId);
    const tasks = getAgentTasks(sessionId);
    const parent = tasks ? callerParentSessionId(tasks.caller) : null;
    const [threads, board, requests] = await Promise.all([
        memory ? readAdvisory('thread context', () => memory.turnContextBlock()) : null,
        // Tasks assigned to this thread's agent, or to the session itself (with or without an agent).
        tasks ? readAdvisory('task board', () => tasks.store.boardFor({ agentId: tasks.caller.agent?.id, sessionId: tasks.caller.sessionId })) : null,
        tasks && parent ? readAdvisory('parent requests', () => tasks.store.requestsFrom(tasks.caller.sessionId)) : null,
    ]);
    // A parent's board also says how to handle what its children wait on: it rides here, not each notice.
    const boardBlock = board?.text
        ? [AGENT_TASK_BOARD_HEADER, board.text, ...(board.fromOtherSessions ? [CHILD_REQUESTS_GUIDANCE] : [])].join('\n')
        : null;
    const parentBlock = parent ? parentRequestsBlock(parent, requests) : null;
    return [threads, boardBlock, parentBlock].filter(Boolean).join('\n\n') || null;
}

export async function resolveProviderPromptForDispatch(params: Readonly<{
    session: ProviderPromptDispatchSession;
    userText: string;
    /**
     * Whether this prompt opens a conversation turn that may carry Happier's turn context: the
     * replay seed before it and the agent thread context after it. False for a command the
     * provider must receive verbatim (appended text becomes its arguments, or turns it into plain
     * text) and for a prompt an earlier dispatch already resolved.
     */
    allowTurnContext: boolean;
    localId: string | null;
    nowMs: number;
    refreshMetadataBeforeRead: boolean;
    meta?: unknown;
    catalogs?: StructuredInputCatalogReaders;
}>): Promise<ResolvedProviderPromptForDispatch> {
    // Built from the INBOUND metadata, before resolution strips `mentions[]`. It is a text
    // projection, so it reaches every backend family and both directions (send and steer)
    // without a single signature change (D-21a) — including the backends whose prompt call
    // takes only a string.
    const sessionReferenceBlock = buildSessionReferenceBlockV1(params.meta);

    // Reference resolution runs BEFORE the seed, because consuming the replay seed mutates
    // session metadata: a send rejected by D-27 must not have burned the seed on its way out.
    const meta = await resolveStructuredInputProviderContextInMeta({
        meta: params.meta,
        ...(params.catalogs ? { catalogs: params.catalogs } : {}),
        onDiagnostic: (diagnostic) => {
            logger.infoFile(
                `[PromptDispatch] ${diagnostic.catalog} catalog ${diagnostic.reason}; `
                + `${diagnostic.referenceCount} composer reference(s) contributed no provider item`,
            );
        },
    });

    // D-27's total bound, checked here because this is the only place both projections of the
    // resolved context exist. It runs BEFORE the seed for the same reason resolution does: a
    // send rejected by the bound must not have burned the replay seed on its way out.
    //
    // Only a message that actually carried references is measured. A legacy envelope's per-kind
    // arrays are provider context this resolver never produced, and bounding them here would
    // reject sends that have nothing to do with composer references.
    if (countInboundReferences(params.meta) > 0) {
        const totalChars = (sessionReferenceBlock?.length ?? 0)
            + readResolvedContextChars(meta, 'skillMentions')
            + readResolvedContextChars(meta, 'vendorPluginMentions');
        if (totalChars > MENTION_BOUNDS.maxResolvedContextChars) {
            throw new ResolvedMentionContextTooLargeError(totalChars, MENTION_BOUNDS.maxResolvedContextChars);
        }
    }

    const seedResolution = await resolveProviderPromptWithReplaySeed({
        session: params.session,
        userText: params.userText,
        allowSeed: params.allowTurnContext,
        localId: params.localId,
        nowMs: params.nowMs,
        refreshMetadataBeforeRead: params.refreshMetadataBeforeRead,
    });

    // ONE total, not two. The seed's cap is enforced when the seed is built, but
    // the Session-reference block is appended here — so without this the prompt
    // exceeds the configured seed cap by up to the reference bound. The seed
    // gives way, never the reference block: the block carries Session
    // identities that must not be truncated, and the seed states its own loss.
    //
    // Only an APPLIED seed is refitted. When no seed was applied the prompt is
    // the user's own message plus the reference block, and clipping the user's
    // text is not this owner's decision.
    const fittedSeedText = seedResolution.seedApplied
        ? fitHappierReplaySeedWithinTotalBudget({
            seedText: seedResolution.seedText,
            // A persisted seed may have been sealed under a larger Account or
            // wire cap than this daemon allows. Even without a Session
            // reference it therefore goes through the one dispatch budget;
            // only the actual rendered reference block consumes a reservation.
            reservedChars: sessionReferenceBlock ? sessionReferenceBlock.length + 2 : 0,
            maxPromptChars: configuration.replaySeedMaxChars,
        })
        : '';
    const promptBody = seedResolution.seedApplied
        ? (fittedSeedText ? `${fittedSeedText}\n\n${params.userText}` : params.userText)
        : seedResolution.providerPrompt;

    // Applied means DELIVERED. When the reservation leaves no room the fit yields
    // nothing and the provider receives only the user's text, so reporting the
    // seed as applied would let every backend's settle branch retire it — and
    // retiring blanks `seedText`, destroying the whole replay context for a
    // prompt that carried none of it. Undelivered is unsettled: the seed stays
    // for the next dispatch, which may well have room.
    const seedDelivered = seedResolution.seedApplied && fittedSeedText.length > 0;

    // An agent thread hears, every turn, what its other threads are doing. Provider-only text,
    // like the reference block: the stored message stays the user's own.
    const agentTurnContext = params.allowTurnContext ? await readAgentTurnContext(params.session.sessionId) : null;
    const providerPrompt = [promptBody, sessionReferenceBlock, agentTurnContext].filter(Boolean).join('\n\n');

    return {
        providerPrompt,
        meta,
        seedApplied: seedDelivered,
        seedText: fittedSeedText || seedResolution.seedText,
        settleReplaySeedOnProviderAcceptance: seedResolution.settleReplaySeedOnProviderAcceptance,
    };
}
