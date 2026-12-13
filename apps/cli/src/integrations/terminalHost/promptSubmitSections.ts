import type { TerminalHostHandle } from '@happier-dev/agents';

/**
 * Per-pane order between a prompt write and an interrupt key.
 *
 * A TUI that reads Escape and the next Enter in one input read takes them as Alt+Enter: Claude Code
 * 2.1.326 inserts a newline, neither interrupting the turn nor submitting the prompt (reproduced
 * 12 Dec 2026; a Stop pressed while a steer sat between paste and Enter left that steer unsent in
 * the composer). The keys come from separate host commands, but a busy provider reads them
 * together. An interrupt therefore waits until every prompt write on its pane has written its
 * Enter (or ended without one), so the Escape always follows that Enter; Enter then Escape reads as
 * two keys.
 *
 * A waiting interrupt also marks those writes: one whose prompt has not staged yet gives up before
 * Enter instead of holding the interrupt for the rest of the session lifetime.
 *
 * The registry is process-wide because some hosts build a fresh adapter per call; the key names the
 * pane, so unrelated panes never wait on each other.
 */
export type TerminalPromptSubmitSection = Readonly<{
  /** Call after the Enter is written, or when the write ends without one. Idempotent. */
  close: () => void;
  /** True once an interrupt on the pane waits for this write. */
  interruptRequested: () => boolean;
}>;

export type TerminalPromptSubmitSections = Readonly<{
  /** Opens a section before the prompt is written. */
  open(handle: TerminalPromptSubmitSectionTarget): TerminalPromptSubmitSection;
  /** Marks every section open on the pane now and resolves once all of them have closed. */
  requestInterrupt(handle: TerminalPromptSubmitSectionTarget): Promise<void>;
}>;

export type TerminalPromptSubmitSectionTarget = Pick<TerminalHostHandle, 'kind' | 'sessionName' | 'paneId'>;

type OpenSection = {
  readonly closed: Promise<void>;
  interruptRequested: boolean;
};

function sectionKey(handle: TerminalPromptSubmitSectionTarget): string {
  return [handle.kind, handle.sessionName, handle.paneId ?? ''].join('\u0000');
}

export function createTerminalPromptSubmitSections(): TerminalPromptSubmitSections {
  const openByPane = new Map<string, Set<OpenSection>>();
  return {
    open(handle) {
      const paneKey = sectionKey(handle);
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
    async requestInterrupt(handle) {
      const sections = openByPane.get(sectionKey(handle));
      if (!sections || sections.size === 0) return;
      const waiting = [...sections];
      for (const section of waiting) section.interruptRequested = true;
      await Promise.all(waiting.map((section) => section.closed));
    },
  };
}

export const terminalPromptSubmitSections = createTerminalPromptSubmitSections();
