import {
  pastedTextLineCountMatchesPrompt,
  parseExactClaudePastedTextMarkerLineCount,
  setAsideClaudeImageAttachments,
} from './claudePastedTextMarker';

import {
  CLAUDE_IMAGE_ATTACHMENT_MARKERS,
  CLAUDE_UNIFIED_LONG_COMPOSER_RESIDUE_MIN_CHARS,
  isClaudeUnifiedComposerTextMatch,
  normalizeClaudeUnifiedComposerRenderingText,
  normalizeClaudeUnifiedPromptIdentityText,
} from './promptIdentity';

const DEFAULT_LIMIT = 32;
const DEFAULT_PREFIX_RESIDUE_WINDOW_MS = 2 * 60_000;
const DEFAULT_LARGE_COLLAPSED_PASTE_MARKER_WINDOW_MS = 10 * 60_000;
const LARGE_COLLAPSED_PASTE_MARKER_MIN_LINES = 200;
const MIN_CONTEXTUAL_PREFIX_RESIDUE_CHARS = 32;

export type ClaudeOwnComposerTextLog = Readonly<{
  /** Record a text WE wrote into the TUI (injected prompt). Bounded FIFO. */
  record: (text: string) => void;
  /**
   * Mark a text whose terminal write failed after bytes may already have reached the composer.
   * This enables a short-prefix match for the same bounded residue window; ordinary records keep
   * rejecting short windows so genuine user drafts remain protected.
   */
  recordPossiblePartialResidue: (text: string, opts?: { minPrefixChars?: number | undefined }) => void;
  /**
   * True when the composer draft matches recorded own text, two or more whole recorded texts of
   * identity-carrying length painted together, or a long visible window from an interrupted own
   * injection. Short windows
   * are accepted only during an explicitly recorded possible-write interval so a genuine user
   * draft does not classify as ours.
   */
  matches: (draft: string) => boolean;
}>;

function normalize(value: string): string {
  return normalizeClaudeUnifiedPromptIdentityText(value);
}

/**
 * Soft-wrap-insensitive form (C11 live, runner pid 20327): the TUI renders a long draft wrapped
 * across lines, so equality must ignore WHERE whitespace breaks fall — but every word must still
 * match exactly (a genuine user draft never collapses to a recorded text).
 */
type OwnComposerTextLogEntry = Readonly<{
  text: string;
  collapsedText: string;
  clearableCandidates: readonly string[];
  injectedText: string;
  recordedAtMs: number;
  shortPrefixResidueUntilMs?: number | undefined;
  minShortPrefixResidueChars: number;
}>;

function isRecordedComposerWindow(params: Readonly<{
  entry: OwnComposerTextLogEntry;
  normalizedDraft: string;
  nowMs: number;
}>): boolean {
  // A long exact window carries the same content identity as the full recorded text. Keep it valid
  // for as long as that bounded entry remains recorded: a failed Enter can leave Claude's viewport
  // parked on the tail for hours. Only weak, short possible-write evidence expires by time.
  const longRecordedWindow = params.normalizedDraft.length >= CLAUDE_UNIFIED_LONG_COMPOSER_RESIDUE_MIN_CHARS;
  const contextualShortPrefixResidue = params.normalizedDraft.length >= params.entry.minShortPrefixResidueChars
    && params.entry.shortPrefixResidueUntilMs !== undefined
    && params.nowMs <= params.entry.shortPrefixResidueUntilMs;
  if (!longRecordedWindow && !contextualShortPrefixResidue) return false;
  return isClaudeUnifiedComposerTextMatch({
    promptText: params.entry.text,
    composerText: params.normalizedDraft,
    minPrefixChars: contextualShortPrefixResidue
      ? params.entry.minShortPrefixResidueChars
      : CLAUDE_UNIFIED_LONG_COMPOSER_RESIDUE_MIN_CHARS,
  });
}

/**
 * True when the whole draft is two or more COMPLETE recorded texts, repeats allowed, with nothing
 * or only whitespace between them. A stalled TUI can paint an earlier own paste and a later one
 * (for example a Send Again copy) together; that composer holds only text we wrote. A partial,
 * truncated, or extended entry never covers the draft, so a genuine user edit stays foreign.
 *
 * Only entries that carry identity on their own may be pieces: at least
 * {@link MIN_CONTEXTUAL_PREFIX_RESIDUE_CHARS}, the shortest fragment this log ever accepts as own
 * evidence. The log also holds transcript-seeded replies and controller-typed commands, so short
 * entries such as "sí" and "dale" would otherwise make a user's "sí dale" ours, and the guard
 * would erase it. A short own composite stays foreign and blocked, which is the safe failure.
 */
function isConcatenationOfRecordedTexts(
  draft: string,
  entries: readonly OwnComposerTextLogEntry[],
  form: 'text' | 'collapsedText',
): boolean {
  const pieces = [...new Set(entries
    .filter((entry) => entry.text.length >= MIN_CONTEXTUAL_PREFIX_RESIDUE_CHARS)
    .map((entry) => entry[form]))];
  if (pieces.length === 0) return false;
  const visited = new Set<number>([0]);
  const starts = [0];
  while (starts.length > 0) {
    const start = starts.pop()!;
    for (const piece of pieces) {
      if (!draft.startsWith(piece, start)) continue;
      let next = start + piece.length;
      // A single piece covering the whole draft is an exact match, owned by the caller's check.
      if (next === draft.length) {
        if (start > 0) return true;
        continue;
      }
      while (next < draft.length && /\s/.test(draft[next]!)) next += 1;
      if (!visited.has(next)) {
        visited.add(next);
        starts.push(next);
      }
    }
  }
  return false;
}

function isCollapsedPasteMarkerMatch(params: Readonly<{
  entry: OwnComposerTextLogEntry;
  collapsedPasteLineCount: number | null;
  nowMs: number;
  prefixResidueWindowMs: number;
  largeCollapsedPasteMarkerWindowMs: number;
}>): boolean {
  if (
    params.collapsedPasteLineCount === null
    || !pastedTextLineCountMatchesPrompt({
      promptText: params.entry.injectedText,
      pastedLineCount: params.collapsedPasteLineCount,
    })
  ) {
    return false;
  }
  const markerWindowMs = params.collapsedPasteLineCount >= LARGE_COLLAPSED_PASTE_MARKER_MIN_LINES
    ? params.largeCollapsedPasteMarkerWindowMs
    : params.prefixResidueWindowMs;
  return params.nowMs - params.entry.recordedAtMs <= markerWindowMs;
}

/**
 * Bounded log of texts the Claude Unified runtime itself wrote into the TUI (lane X, incident
 * cmq8y3nlx): a leftover composer draft that matches one of them, including a long viewport window
 * from a truncated injection, is OUR OWN residue and may be cleared, while anything else is treated
 * as a genuine user draft.
 */
export function createClaudeOwnComposerTextLog(opts?: Readonly<{
  limit?: number;
  nowMs?: (() => number) | undefined;
  prefixResidueWindowMs?: number | undefined;
  largeCollapsedPasteMarkerWindowMs?: number | undefined;
}>): ClaudeOwnComposerTextLog {
  const limit = Math.max(1, Math.trunc(opts?.limit ?? DEFAULT_LIMIT));
  const nowMs = opts?.nowMs ?? Date.now;
  const prefixResidueWindowMs = Math.max(0, Math.trunc(opts?.prefixResidueWindowMs ?? DEFAULT_PREFIX_RESIDUE_WINDOW_MS));
  const largeCollapsedPasteMarkerWindowMs = Math.max(
    prefixResidueWindowMs,
    Math.trunc(opts?.largeCollapsedPasteMarkerWindowMs ?? DEFAULT_LARGE_COLLAPSED_PASTE_MARKER_WINDOW_MS),
  );
  const entries: OwnComposerTextLogEntry[] = [];

  const createEntry = (
    normalized: string,
    injectedText: string,
    recordedAtMs: number,
    shortPrefixResidueUntilMs?: number | undefined,
    minShortPrefixResidueChars = MIN_CONTEXTUAL_PREFIX_RESIDUE_CHARS,
  ): OwnComposerTextLogEntry => {
    const collapsedText = normalizeClaudeUnifiedComposerRenderingText(normalized);
    return {
      text: normalized,
      collapsedText,
      // Clearable ownership is intentionally limited to the full injected text. Individual
      // prompt lines are only near-match evidence and must not become an Escape-clearing action.
      clearableCandidates: [normalized, collapsedText],
      // Claude counts the pasted bytes, including wrapper and outer blank lines that semantic
      // identity deliberately removes. Keep the original input as the single counting source.
      injectedText,
      recordedAtMs,
      shortPrefixResidueUntilMs,
      minShortPrefixResidueChars,
    };
  };

  const trimToLimit = (): void => {
    while (entries.length > limit) entries.shift();
  };

  /** Whether the draft is one of `candidates`, as typed, painted, collapsed or partly visible. */
  function matchesEntries(draft: string, candidates: readonly OwnComposerTextLogEntry[]): boolean {
    const normalized = normalize(draft);
    if (normalized.length === 0) return false;
    const collapsed = normalizeClaudeUnifiedComposerRenderingText(normalized);
    const referenceMs = nowMs();
    const collapsedPasteLineCount = parseExactClaudePastedTextMarkerLineCount(normalized);
    return candidates.some((entry) => (
      entry.clearableCandidates.includes(normalized)
      || entry.clearableCandidates.includes(collapsed)
      || isCollapsedPasteMarkerMatch({
        entry,
        collapsedPasteLineCount,
        nowMs: referenceMs,
        prefixResidueWindowMs,
        largeCollapsedPasteMarkerWindowMs,
      })
      || isRecordedComposerWindow({
        entry,
        normalizedDraft: normalized,
        nowMs: referenceMs,
      })
      || (collapsed !== normalized && isRecordedComposerWindow({
        entry,
        normalizedDraft: collapsed,
        nowMs: referenceMs,
      }))
    ))
      || isConcatenationOfRecordedTexts(normalized, candidates, 'text')
      || isConcatenationOfRecordedTexts(collapsed, candidates, 'collapsedText');
  }

  return {
    record(text) {
      const normalized = normalize(text);
      if (normalized.length === 0) return;
      entries.push(createEntry(normalized, text, nowMs()));
      trimToLimit();
    },
    recordPossiblePartialResidue(text, recordOpts) {
      const normalized = normalize(text);
      if (normalized.length === 0) return;
      const now = nowMs();
      const shortPrefixResidueUntilMs = now + prefixResidueWindowMs;
      const minShortPrefixResidueChars = Math.max(
        1,
        Math.trunc(recordOpts?.minPrefixChars ?? MIN_CONTEXTUAL_PREFIX_RESIDUE_CHARS),
      );
      const existingIndex = entries.findIndex((entry) => entry.injectedText === text);
      if (existingIndex >= 0) {
        const existing = entries[existingIndex];
        if (existing) {
          entries[existingIndex] = {
            ...existing,
            shortPrefixResidueUntilMs,
            minShortPrefixResidueChars: Math.min(existing.minShortPrefixResidueChars, minShortPrefixResidueChars),
          };
        }
        return;
      }
      entries.push(createEntry(normalized, text, now, shortPrefixResidueUntilMs, minShortPrefixResidueChars));
      trimToLimit();
    },
    matches(draft) {
      // Claude attached an entry's image-path lines as `[Image #N]`: compare that entry without them.
      const attached = entries.flatMap((entry) => {
        const compared = setAsideClaudeImageAttachments({ promptText: entry.injectedText, composerText: draft });
        if (!compared || compared.composerText === draft) return [];
        const normalizedPrompt = normalize(compared.promptText);
        return normalizedPrompt ? [{
          draft: compared.composerText,
          entry: createEntry(normalizedPrompt, compared.promptText, entry.recordedAtMs,
            entry.shortPrefixResidueUntilMs, entry.minShortPrefixResidueChars),
        }] : [];
      });
      // A draft with images is ours only through an entry whose image-path lines match them in count.
      if (attached.length > 0 || draft.search(CLAUDE_IMAGE_ATTACHMENT_MARKERS) >= 0) {
        return attached.some(({ draft: rest, entry }) => matchesEntries(rest, [entry]));
      }
      return matchesEntries(draft, entries);
    },
  };
}
