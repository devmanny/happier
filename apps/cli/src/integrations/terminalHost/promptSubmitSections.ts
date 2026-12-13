/**
 * Per-pane order between a prompt write and an interrupt key.
 *
 * A TUI that reads Escape and the next Enter in one input read takes them as Alt+Enter: Claude Code
 * 2.1.326 inserts a newline, neither interrupting the turn nor submitting the prompt (reproduced
 * 12 Dec 2026; Kelpi voz runner pid 26938 left the prompt unsent in the composer). The keys come
 * from separate tmux/zellij commands, but a busy provider reads them together. An interrupt
 * therefore waits until every prompt write on its pane has written its Enter (or ended without
 * one), so the Escape always follows that Enter; Enter then Escape reads as two keys.
 *
 * A waiting interrupt also marks those writes: one whose prompt has not staged yet gives up before
 * Enter instead of holding the interrupt for the rest of the session stall budget.
 */
export type TerminalPromptSubmitSection = Readonly<{
  /** Call after the Enter is written, or when the write ends without one. Idempotent. */
  close: () => void;
  /** True once an interrupt on the pane waits for this write. */
  interruptRequested: () => boolean;
}>;

export type TerminalPromptSubmitSections = Readonly<{
  /** Opens a section before the prompt is written. */
  open(paneKey: string): TerminalPromptSubmitSection;
  /** Marks every section open on the pane now and resolves once all of them have closed. */
  requestInterrupt(paneKey: string): Promise<void>;
}>;

type OpenSection = {
  readonly closed: Promise<void>;
  interruptRequested: boolean;
};

export function createTerminalPromptSubmitSections(): TerminalPromptSubmitSections {
  const openByPane = new Map<string, Set<OpenSection>>();
  return {
    open(paneKey) {
      let resolveClosed!: () => void;
      const section: OpenSection = {
        closed: new Promise<void>((resolve) => {
          resolveClosed = resolve;
        }),
        interruptRequested: false,
      };
      const sections = openByPane.get(paneKey) ?? new Set<OpenSection>();
      sections.add(section);
      openByPane.set(paneKey, sections);
      let isClosed = false;
      return {
        close() {
          if (isClosed) return;
          isClosed = true;
          sections.delete(section);
          if (sections.size === 0 && openByPane.get(paneKey) === sections) openByPane.delete(paneKey);
          resolveClosed();
        },
        interruptRequested: () => section.interruptRequested,
      };
    },
    async requestInterrupt(paneKey) {
      const sections = openByPane.get(paneKey);
      if (!sections || sections.size === 0) return;
      const waiting = [...sections];
      for (const section of waiting) section.interruptRequested = true;
      await Promise.all(waiting.map((section) => section.closed));
    },
  };
}
