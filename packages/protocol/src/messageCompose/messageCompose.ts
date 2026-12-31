import { z } from 'zod';

/**
 * `daemon.message.compose`: a message written from what the user dictated ("tell him I'll be late"),
 * in the user's own way of writing. The machine writes it; whoever asked puts it in front of the
 * user, who sends it. Nothing is sent or kept here.
 */
export const MessageComposeRequestV1Schema = z.object({
  v: z.literal(1),
  /** What the user said, as it was heard. */
  dictation: z.string().trim().min(1),
}).passthrough();
export type MessageComposeRequestV1 = z.infer<typeof MessageComposeRequestV1Schema>;

export const MessageComposeErrorCodeV1Schema = z.enum(['invalid_parameters', 'compose_failed']);
export type MessageComposeErrorCodeV1 = z.infer<typeof MessageComposeErrorCodeV1Schema>;

export const MessageComposeResultV1Schema = z.discriminatedUnion('ok', [
  z.object({ v: z.literal(1), ok: z.literal(true), text: z.string().min(1) }).passthrough(),
  z.object({ v: z.literal(1), ok: z.literal(false), errorCode: MessageComposeErrorCodeV1Schema, error: z.string() }).passthrough(),
]);
export type MessageComposeResultV1 = z.infer<typeof MessageComposeResultV1Schema>;
