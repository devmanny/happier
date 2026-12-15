/**
 * Claude records a bracketed-paste prompt wrapped in its own paste markers, each on its own line:
 *
 *   <pasted_content id="9b65">
 *   …the pasted text…
 *   </pasted_content id="9b65">
 *
 * The closing marker repeats the id, so this is not XML. The markers describe how the text
 * reached the composer, never what the prompt says, so prompt identity is the unwrapped text on
 * both sides of the terminal round-trip. Observed on Claude Code 2.1.259 (live incident
 * 2026-09-18, session cmtyf86rp1a1ttm237czmr4ts): without this, every multi-line prompt Happier
 * pastes reads back as different text, so provider acceptance never correlates and the delivered
 * message stays "delivering" forever.
 */
const CLAUDE_PASTED_CONTENT_MARKER_LINE = /^<\/?pasted_content id="[^"]*">$/;

/**
 * Inside the pasted block Claude escapes every quoted marker so the text cannot close its own
 * block: `<pasted_content` becomes `<\pasted_content` and `</pasted_content` becomes
 * `<\/pasted_content` (Claude Code 2.1.322 tmux probe, 11 nov 2026; live incident session
 * cmvepv5n2621nnw01h6njbmwb, where a child-session notice quoting the marker never correlated and
 * held the whole queue). It is undone before marker lines are dropped, so a quoted marker line reads
 * the same on both sides. Claude also catches confusable spellings (homoglyphs, fillers); those are
 * not undone, so a prompt quoting one still cannot correlate by text.
 */
const CLAUDE_PASTED_CONTENT_MARKER_ESCAPE = /<\\(?=\/?pasted_content)/g;

/** Claude Code's marker for an image it attached to the prompt: `[Image #N]`. */
export const CLAUDE_IMAGE_ATTACHMENT_MARKERS = /\[\s*Image\s*#\s*\d+\s*\]/gi;
const CLAUDE_IMAGE_ATTACHMENT_MARKER = /\[\s*Image\s*#\s*\d+\s*\]/i;
/** A pasted line Claude Code takes for an image file's path: an absolute or home path and nothing else. */
export const CLAUDE_IMAGE_PATH_LINE = /^\s*(?:\/|~\/)\S(?:.*\S)?\.(?:png|jpe?g|gif|webp)\s*$/i;

/**
 * Characters a prompt can carry that Claude does not record or paint as written (Claude Code
 * 2.1.326, incident cmwyimjvw4buyqh01nx3pp1oh, 27 Nov 2026): text copied from WhatsApp wraps each
 * @mention in bidi isolates (U+2068 … U+2069). Claude paints such format characters (Unicode Cf:
 * U+200B–U+200F, U+202A–U+202E, U+2060–U+2069, U+FEFF, U+00AD, …) as U+FFFD while the prompt is
 * staged and records the prompt without them; a captured screen may show NBSP and other space
 * separators as plain spaces; U+2028/U+2029 break lines. Before this, staging never recognized the
 * prompt (no Enter, "not sure it reached the agent"), and acceptance and the successor's inherited
 * recovery never correlated it, so one row was delivered five times.
 */
const LINE_OR_PARAGRAPH_SEPARATOR = /[\u2028\u2029]/g;
const FORMAT_CHARACTER = /\p{Cf}/gu;
const SPACE_SEPARATOR = /\p{Zs}/gu;
const ZERO_WIDTH_JOINER = '\u200d';
/**
 * Claude Code 2.1.326 records each tab of a prompt as four spaces, wherever it sits on the line
 * (Veta session cmwgooqdw70e1qh01cv3p73v5, 7 Dec 2026: a report quoting a tab-indented diff was
 * answered but never accepted, and held the queue for 16 h).
 */
const TAB = /\t/g;
const CLAUDE_RECORDED_TAB = '    ';

/**
 * The text Happier types for a prompt: without format characters Claude would paint as U+FFFD,
 * keeping the zero-width joiner inside emoji sequences, NBSP, and every other character.
 */
export function prepareClaudeUnifiedPromptTextForTerminal(value: string): string {
  return value
    .replace(LINE_OR_PARAGRAPH_SEPARATOR, '\n')
    .replace(FORMAT_CHARACTER, (character) => (character === ZERO_WIDTH_JOINER ? character : ''));
}

/** One canonical character form for prompt identity: what Happier stored, typed, saw, or Claude recorded. */
function canonicalizeClaudeUnifiedPromptCharacters(value: string): string {
  return value
    .replace(LINE_OR_PARAGRAPH_SEPARATOR, '\n')
    .replace(FORMAT_CHARACTER, '')
    .replace(SPACE_SEPARATOR, ' ')
    .replace(TAB, CLAUDE_RECORDED_TAB);
}

/**
 * Claude Code attaches each pasted line that is only an image's path (Claude Code 2.1.326, Veta
 * session cmwgooqdw70e1qh01cv3p73v5, 6 Dec 2026): it records `[Image #N]` markers instead and
 * drops those lines and every blank line. A prompt with image paths or markers therefore reads
 * without them and without blank lines on both sides of the round-trip.
 */
export function normalizeClaudeUnifiedPromptIdentityText(value: string): string {
  const lines = canonicalizeClaudeUnifiedPromptCharacters(value)
    .replace(/\r\n?/g, '\n')
    .replace(CLAUDE_PASTED_CONTENT_MARKER_ESCAPE, '<')
    .split('\n')
    .map((line) => line.trimEnd())
    .filter((line) => !CLAUDE_PASTED_CONTENT_MARKER_LINE.test(line));
  const carriesImages = lines.some((line) => CLAUDE_IMAGE_ATTACHMENT_MARKER.test(line) || CLAUDE_IMAGE_PATH_LINE.test(line));
  if (!carriesImages) return lines.join('\n').trim();
  return lines
    .map((line) => (CLAUDE_IMAGE_ATTACHMENT_MARKER.test(line) ? line.replace(CLAUDE_IMAGE_ATTACHMENT_MARKERS, ' ').trim() : line))
    .filter((line) => line.trim().length > 0 && !CLAUDE_IMAGE_PATH_LINE.test(line))
    .join('\n')
    .trim();
}

/**
 * Claude may render one logical composer value across several terminal rows. This form is used
 * for recorded candidate text; matching also handles row breaks within tokens below.
 */
export function normalizeClaudeUnifiedComposerRenderingText(value: string): string {
  return normalizeClaudeUnifiedPromptIdentityText(value).replace(/\s+/g, ' ');
}

export const CLAUDE_UNIFIED_LONG_COMPOSER_RESIDUE_MIN_CHARS = 256;

/**
 * Match the complete logical composer text, or a sufficiently long visible window when Claude's
 * terminal viewport exposes only part of a longer draft. The cursor may leave that window at the
 * beginning, middle, or end of the prompt. A captured row break may fall at a word boundary or
 * inside a token; the actual characters on each row must still match the prompt.
 */
export function isClaudeUnifiedComposerTextMatch(params: Readonly<{
  promptText: string;
  composerText: string;
  minPrefixChars?: number | undefined;
  /** Only for verification of the current authorized paste, never historical draft ownership. */
  allowShortVisibleWindow?: boolean | undefined;
}>): boolean {
  const promptText = normalizeClaudeUnifiedComposerRenderingText(params.promptText);
  const composerLines = normalizeClaudeUnifiedPromptIdentityText(params.composerText)
    .split('\n')
    .map((line) => line.replace(/\s+/g, ' ').trim())
    .filter(Boolean);
  if (!promptText || composerLines.length === 0) return false;
  const composerLength = composerLines.join(' ').length;

  const minPrefixChars = Math.max(
    1,
    Math.trunc(params.minPrefixChars ?? CLAUDE_UNIFIED_LONG_COMPOSER_RESIDUE_MIN_CHARS),
  );
  // A captured row break can stand for either an actual whitespace boundary or no character at
  // all when the terminal wraps inside a URL or JSON token. Keep spaces within each row required.
  const firstLine = composerLines[0]!;
  const remainingLines = composerLines.slice(1);
  for (let start = promptText.indexOf(firstLine); start !== -1; start = promptText.indexOf(firstLine, start + 1)) {
    let end = start + firstLine.length;
    let matches = true;
    for (const line of remainingLines) {
      if (promptText.startsWith(line, end)) {
        end += line.length;
      } else if (promptText[end] === ' ' && promptText.startsWith(line, end + 1)) {
        end += line.length + 1;
      } else {
        matches = false;
        break;
      }
    }
    if (!matches) continue;
    if (start === 0 && end === promptText.length) return true;
    if (params.allowShortVisibleWindow) return true;
    if (composerLength >= CLAUDE_UNIFIED_LONG_COMPOSER_RESIDUE_MIN_CHARS) return true;
    // Short possible-write residues are prefix-only so a genuine user draft that merely shares
    // a phrase with an earlier injection is never treated as controller-owned.
    if (start === 0 && composerLength >= minPrefixChars) return true;
  }
  return false;
}
