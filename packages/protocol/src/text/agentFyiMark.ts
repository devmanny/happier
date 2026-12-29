/**
 * `<fyi>` on the first line of an agent's message: it is only for the record, so clients show it
 * without calling for attention and never read it aloud by themselves (taught by
 * `HAPPIER_BASE_SYSTEM_PROMPT_FYI_V1`; the Apple app's reader is HappierKit `FYIMark`).
 */
const OPENING = /^\s*<fyi\s*\/?>\s*/i;
const CLOSING = /\s*<\/fyi>\s*$/i;

/** The message without its mark; any other text comes back as it is. */
export function stripAgentFyiMark(text: string): string {
  return OPENING.test(text) ? text.replace(OPENING, '').replace(CLOSING, '') : text;
}
