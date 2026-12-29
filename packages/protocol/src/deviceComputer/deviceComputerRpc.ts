import { z } from 'zod';

/**
 * A session agent using a Mac: reading a window, clicking, typing.
 *
 * Transport: an ordinary machine RPC over the relay, end-to-end encrypted with that machine's key.
 * Happier Screen, the Mac app's helper, registers `<machineId>:device.computer.v1`; the daemon never
 * does. It answers `disabled` until the user lets agents use that Mac in its settings, and again once
 * they stop them from the menu bar. Mirrored by HappierKit `ComputerControlRPC`.
 */
export const DEVICE_COMPUTER_RPC_METHOD = 'device.computer.v1';

/**
 * Upper bound of one `wait`, inside the relay's 300 s forward, so the Mac answers with a typed
 * `timeout` instead of the relay dropping the call.
 */
export const DEVICE_COMPUTER_MAX_WAIT_MS = 120_000;

const Text = z.string().trim().min(1);
/** Set by the CLI from the session whose MCP server made the call; agents never supply it. */
const SessionScope = { sessionId: Text, sessionTitle: z.string().optional() };
/** A window by id, or an app's focused one; with neither, the one in front. */
const target = { app: Text.optional(), window: Text.optional() };
const bringToFront = z.boolean().optional();

export const DeviceComputerRequestSchema = z.union([
  z.object({ op: z.literal('apps'), ...SessionScope }).strict(),
  z.object({
    op: z.literal('read'),
    ...SessionScope,
    ...target,
    maxChars: z.number().int().positive().max(200_000).optional(),
    image: z.boolean().optional(),
  }).strict(),
  z.object({ op: z.literal('screenshot'), ...SessionScope, ...target }).strict(),
  z.object({
    op: z.literal('click'),
    ...SessionScope,
    ref: Text,
    button: z.enum(['left', 'right']).optional(),
    count: z.number().int().min(1).max(3).optional(),
    bringToFront,
  }).strict(),
  z.object({
    op: z.literal('type'),
    ...SessionScope,
    ref: Text,
    text: z.string(),
    replace: z.boolean().optional(),
    submit: z.boolean().optional(),
    bringToFront,
  }).strict(),
  z.object({ op: z.literal('key'), ...SessionScope, ...target, ref: Text.optional(), key: Text, bringToFront }).strict()
    .refine((value) => value.ref ?? value.app ?? value.window, { message: 'Say where the key goes: ref, app or window' }),
  z.object({ op: z.literal('menu'), ...SessionScope, ...target, ref: Text.optional(), path: z.array(z.string().min(1)).min(1), bringToFront }).strict()
    .refine((value) => value.ref ?? value.app ?? value.window, { message: 'Say whose menu: app, window or ref' }),
  z.object({ op: z.literal('open'), ...SessionScope, app: Text.optional(), url: Text.optional(), bringToFront }).strict()
    .refine((value) => value.app ?? value.url, { message: 'app or url is required' }),
  z.object({
    op: z.literal('wait'),
    ...SessionScope,
    ...target,
    text: Text,
    gone: z.boolean().optional(),
    timeoutMs: z.number().int().positive().max(DEVICE_COMPUTER_MAX_WAIT_MS).optional(),
  }).strict(),
]);
export type DeviceComputerRequest = z.infer<typeof DeviceComputerRequestSchema>;

export const DeviceComputerSuccessSchema = z.object({
  ok: z.literal(true),
  /** The Mac's name. */
  computer: z.string(),
  text: z.string(),
  truncated: z.boolean().optional(),
  window: z.object({ app: z.string(), title: z.string(), id: z.string().optional() }).optional(),
  image: z.object({
    mimeType: z.literal('image/jpeg'),
    data: z.string().min(1),
    width: z.number().int().nonnegative(),
    height: z.number().int().nonnegative(),
  }).optional(),
});
export type DeviceComputerSuccess = z.infer<typeof DeviceComputerSuccessSchema>;

/**
 * `errorCode` as Happier Screen says it (`ComputerControlError.Code`): disabled, permission_missing,
 * app_not_found, window_not_found, element_not_found, refused, not_verified, timeout, unavailable,
 * invalid_request. Open, because the app and the CLI update separately and `error` explains it.
 */
export const DeviceComputerFailureSchema = z.object({ ok: z.literal(false), errorCode: z.string(), error: z.string() });
export type DeviceComputerFailure = z.infer<typeof DeviceComputerFailureSchema>;

export const DeviceComputerResponseSchema = z.discriminatedUnion('ok', [DeviceComputerSuccessSchema, DeviceComputerFailureSchema]);
export type DeviceComputerResponse = z.infer<typeof DeviceComputerResponseSchema>;
