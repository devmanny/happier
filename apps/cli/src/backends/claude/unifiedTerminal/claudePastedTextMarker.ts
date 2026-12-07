const CLAUDE_PASTED_TEXT_MARKER = /\[\s*Pasted text(?:\s*#\s*\d+)?\s*\+\s*([0-9][0-9,._\s]*)\s+lines?\s*\]/i;
const CLAUDE_PASTED_TEXT_MARKER_ONLY = /^\s*\[\s*Pasted text(?:\s*#\s*\d+)?\s*\+\s*([0-9][0-9,._\s]*)\s+lines?\s*\]\s*$/i;
const CLAUDE_PASTED_TEXT_MARKER_WITHOUT_COUNT_ONLY = /^\s*\[\s*Pasted text(?:\s*#\s*\d+)?\s*\]\s*$/i;
const CLAUDE_PASTE_BLOCKS = /\[[^\]]+\]/g;
const CLAUDE_IMAGE_ATTACHMENT_BLOCKS = /\[\s*Image\s*#\s*\d+\s*\]/gi;
/** A pasted line Claude Code takes for an image file's path: an absolute or home path and nothing else. */
const IMAGE_PATH_LINE = /^\s*(?:\/|~\/)\S(?:.*\S)?\.(?:png|jpe?g|gif|webp)\s*$/i;

export type ClaudeComposerComparison = Readonly<{ promptText: string; composerText: string }>;

/**
 * Claude Code attaches every pasted line that is only an image file's path: it paints `[Image #N]`
 * ahead of the rest of the paste and leaves that line out of it (Dec 2026, a child's report with
 * 15 newlines, three of them screenshot paths: `[Image #1] [Image #2] [Image #3][Pasted text #4 +12 lines]`).
 * The prompt and composer to compare once those attachments are set aside; null when the composer
 * holds another number of images than the prompt has image-path lines, so it is not this prompt.
 */
export function setAsideClaudeImageAttachments(params: ClaudeComposerComparison): ClaudeComposerComparison | null {
  const images = params.composerText.match(CLAUDE_IMAGE_ATTACHMENT_BLOCKS)?.length ?? 0;
  if (images === 0) return params;
  const lines = params.promptText.replace(/\r\n?/g, '\n').split('\n');
  const kept = lines.filter((line) => !IMAGE_PATH_LINE.test(line));
  if (lines.length - kept.length !== images) return null;
  return {
    promptText: kept.join('\n'),
    composerText: params.composerText.replace(CLAUDE_IMAGE_ATTACHMENT_BLOCKS, ' ').trim(),
  };
}

export function countPromptNewlines(value: string): number {
  let count = 0;
  for (let index = 0; index < value.length; index += 1) {
    if (value.charCodeAt(index) === 10) count += 1;
  }
  return count;
}

export function parseClaudePastedTextMarkerLineCount(text: string): number | null {
  const match = CLAUDE_PASTED_TEXT_MARKER.exec(text);
  if (!match) return null;
  const digits = match[1]?.replace(/\D/g, '') ?? '';
  if (!digits) return null;
  const parsed = Number.parseInt(digits, 10);
  return Number.isSafeInteger(parsed) && parsed >= 0 ? parsed : null;
}

export function parseExactClaudePastedTextMarkerLineCount(text: string): number | null {
  const match = CLAUDE_PASTED_TEXT_MARKER_ONLY.exec(text);
  if (!match) return null;
  const digits = match[1]?.replace(/\D/g, '') ?? '';
  if (!digits) return null;
  const parsed = Number.parseInt(digits, 10);
  return Number.isSafeInteger(parsed) && parsed >= 0 ? parsed : null;
}

/**
 * Whether the whole composer contains only Claude's collapsed-paste markers. Claude omits the
 * line count for sufficiently large single-line pastes (`[Pasted text #1]`), so submission
 * verification cannot rely exclusively on the count-bearing representation. Chunked transport
 * writes produce adjacent blocks; non-marker text must still fail verification.
 *
 * Count-free markers carry no prompt identity and must therefore remain scoped to an active
 * write/submit verification attempt. Durable draft ownership continues to use the line-count
 * parser above.
 */
export function isExactClaudePastedTextMarker(text: string): boolean {
  const blocks = text.match(CLAUDE_PASTE_BLOCKS);
  return blocks !== null
    && text.replace(CLAUDE_PASTE_BLOCKS, '').trim().length === 0
    && blocks.every(block => parseExactClaudePastedTextMarkerLineCount(block) !== null
      || CLAUDE_PASTED_TEXT_MARKER_WITHOUT_COUNT_ONLY.test(block));
}

export function pastedTextLineCountMatchesPrompt(params: Readonly<{
  promptText: string;
  pastedLineCount: number;
}>): boolean {
  const expectedNewlines = countPromptNewlines(params.promptText.replace(/\r\n?/g, '\n'));
  const lowerBound = Math.max(1, expectedNewlines - 2);
  const upperBound = expectedNewlines + 3;
  return expectedNewlines > 0
    && params.pastedLineCount >= lowerBound && params.pastedLineCount <= upperBound;
}
