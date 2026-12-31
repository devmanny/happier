import { z } from 'zod';

/**
 * `daemon.message.compose`: the message a draft asks for, in the user's own way of writing. The draft
 * is what they dictated ("tell him I'll be late"), or a message already written that they want changed
 * ("simpler", "add that I'm stopping for gas"). The machine writes it; whoever asked puts it in front
 * of the user, who sends it. Nothing is sent or kept here.
 */
export const MessageComposeRequestV1Schema = z.object({
  v: z.literal(1),
  /** What the user dictated; with `change`, the message as it is now, their own edits included. */
  draft: z.string().trim().min(1),
  /** What to change in it, in the user's words. */
  change: z.string().trim().min(1).optional(),
  /** What the draft was before, oldest first: a change can go back to it ("leave it as it was"). */
  earlier: z.array(z.string()).optional(),
}).passthrough();
export type MessageComposeRequestV1 = z.infer<typeof MessageComposeRequestV1Schema>;

export const MessageComposeErrorCodeV1Schema = z.enum(['invalid_parameters', 'compose_failed']);
export type MessageComposeErrorCodeV1 = z.infer<typeof MessageComposeErrorCodeV1Schema>;

export const MessageComposeResultV1Schema = z.discriminatedUnion('ok', [
  z.object({ v: z.literal(1), ok: z.literal(true), text: z.string().min(1) }).passthrough(),
  z.object({ v: z.literal(1), ok: z.literal(false), errorCode: MessageComposeErrorCodeV1Schema, error: z.string() }).passthrough(),
]);
export type MessageComposeResultV1 = z.infer<typeof MessageComposeResultV1Schema>;
