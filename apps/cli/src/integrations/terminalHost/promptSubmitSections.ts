/**
 * Per-pane order between a prompt write and an interrupt key.
 *
 * A TUI that reads Escape and the next Enter in one input read takes them as Alt+Enter: Claude Code
 * 2.1.326 inserts a newline, neither interrupting the turn nor submitting the prompt (reproduced
 * 12 Dec 2026; Kelpi voz runner pid 26938 left the prompt unsent in the composer). The keys come
 * from separate tmux/zellij commands, but a busy provider reads them together. An interrupt
 * therefore waits until every prompt write on its pane has written its Enter (or ended without
 * one), so the Escape always follows that Enter; Enter then Escape reads as two keys.
 */
export type TerminalPromptSubmitSections = Readonly<{
  /** Opens a section before the prompt is written; `close` after its Enter is written. Idempotent. */
  open(paneKey: string): Readonly<{ close: () => void }>;
  /** Resolves once no section that is open now remains open on the pane. */
  whenClosed(paneKey: string): Promise<void>;
}>;

export function createTerminalPromptSubmitSections(): TerminalPromptSubmitSections {
  const openByPane = new Map<string, Set<Promise<void>>>();
  return {
    open(paneKey) {
      let resolveClosed!: () => void;
      const closed = new Promise<void>((resolve) => {
        resolveClosed = resolve;
      });
      const sections = openByPane.get(paneKey) ?? new Set<Promise<void>>();
      sections.add(closed);
      openByPane.set(paneKey, sections);
      let isClosed = false;
      return {
        close() {
          if (isClosed) return;
          isClosed = true;
          sections.delete(closed);
          if (sections.size === 0 && openByPane.get(paneKey) === sections) openByPane.delete(paneKey);
          resolveClosed();
        },
      };
    },
    async whenClosed(paneKey) {
      const sections = openByPane.get(paneKey);
      if (!sections || sections.size === 0) return;
      await Promise.all([...sections]);
    },
  };
}
