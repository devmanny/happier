import type { ClaudeGoalStatusTranscriptEvent } from '../workState/claudeGoalStatus';

/**
 * A native Claude Code transcript `attachment` record. The inner `attachment`
 * object is intentionally open: the router dispatches by `attachment.type` and
 * each typed handler owns the deeper parsing for its subtype.
 */
export type ClaudeAttachmentRecord = Readonly<{
  type: 'attachment';
  uuid?: string;
  sessionId?: string;
  timestamp?: string;
  attachment: Readonly<{ type: string; [key: string]: unknown }>;
}>;

/** Parsed `queued_command` attachment (a deferred/queued prompt). */
export type ClaudeQueuedCommandAttachment = Readonly<{
  prompt: string;
}>;

/**
 * Typed dispatch callbacks for {@link routeClaudeAttachment}. All optional and
 * forward-compatible: unknown `attachment.type` values are ignored (or routed
 * to `onUnknown` when provided).
 */
export type ClaudeAttachmentHandlers = Readonly<{
  onGoalStatus?: (event: ClaudeGoalStatusTranscriptEvent) => void;
  onQueuedCommand?: (command: ClaudeQueuedCommandAttachment) => void;
  onUnknown?: (record: ClaudeAttachmentRecord) => void;
}>;

function readRecord(value: unknown): Record<string, unknown> | null {
  return value && typeof value === 'object' && !Array.isArray(value)
    ? value as Record<string, unknown>
    : null;
}

/**
 * Narrow an arbitrary transcript value to a well-formed attachment envelope.
 * Returns null for anything that is not an `attachment` record carrying an
 * `attachment.type`.
 */
export function readClaudeAttachmentRecord(value: unknown): ClaudeAttachmentRecord | null {
  const message = readRecord(value);
  if (!message || message.type !== 'attachment') return null;

  const attachment = readRecord(message.attachment);
  const attachmentType = attachment && typeof attachment.type === 'string' ? attachment.type : null;
  if (!attachment || !attachmentType) return null;

  return {
    type: 'attachment',
    ...(typeof message.uuid === 'string' ? { uuid: message.uuid } : {}),
    ...(typeof message.sessionId === 'string' ? { sessionId: message.sessionId } : {}),
    ...(typeof message.timestamp === 'string' ? { timestamp: message.timestamp } : {}),
    attachment: { ...attachment, type: attachmentType },
  };
}

/**
 * A queued prompt's text. Claude Code records the prompt as a string, or, when it carries images,
 * as content blocks: its text, then each image (Claude Code 2.1.326, 23 Dec 2026).
 */
function readQueuedPromptText(prompt: unknown): string | null {
  if (typeof prompt === 'string') return prompt;
  if (!Array.isArray(prompt)) return null;
  return prompt
    .map((block) => {
      const part = readRecord(block);
      return part?.type === 'text' && typeof part.text === 'string' ? part.text : '';
    })
    .join('');
}

/**
 * Parse a `queued_command` attachment's prompt. Shared by the attachment router
 * and the accepted-prompt transcript discovery so the `queued_command` literal +
 * prompt extraction live in one place.
 */
export function parseClaudeQueuedCommandAttachment(value: unknown): ClaudeQueuedCommandAttachment | null {
  const record = readClaudeAttachmentRecord(value);
  if (!record || record.attachment.type !== 'queued_command') return null;
  const prompt = readQueuedPromptText(record.attachment.prompt);
  return prompt ? { prompt } : null;
}
