import type { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js';
import { z } from 'zod';

import {
  DEVICE_COMPUTER_MAX_WAIT_MS,
  DEVICE_COMPUTER_RPC_METHOD,
  DeviceComputerRequestSchema,
  DeviceComputerResponseSchema,
  type DeviceComputerRequest,
  type DeviceComputerResponse,
} from '@happier-dev/protocol';
import { isRpcMethodNotAvailableError } from '@happier-dev/protocol/rpcErrors';

/** One encrypted account RPC to the session's own Mac (see `callExactMachineRpc`). */
export type DeviceComputerTransport = (params: Readonly<{
  method: string;
  request: DeviceComputerRequest;
  timeoutMs: number;
}>) => Promise<unknown>;

/** Reading a big window, or opening an app, takes the Mac a while; Happier Screen answers before this. */
const TIMEOUT_MS = 60_000;
const DEFAULT_WAIT_MS = 10_000;

const failure = (errorCode: string, error: string): DeviceComputerResponse => ({ ok: false, errorCode, error });

/** Sends one operation of one session to Happier Screen on that session's Mac. Never sent twice: it may have been done. */
export async function invokeDeviceComputer(
  transport: DeviceComputerTransport,
  session: Readonly<{ sessionId: string; sessionTitle: string | null }>,
  rawRequest: Readonly<Record<string, unknown>>,
): Promise<DeviceComputerResponse> {
  const { sessionId, sessionTitle } = session;
  // The calling session owns the call: an agent can't act for another one.
  const parsed = DeviceComputerRequestSchema.safeParse({ ...rawRequest, sessionId, sessionTitle: sessionTitle ?? undefined });
  if (!parsed.success) {
    return failure('invalid_request', parsed.error.issues.map((issue: { message: string }) => issue.message).join('; '));
  }
  const request = parsed.data;
  const timeoutMs = TIMEOUT_MS + (request.op === 'wait' ? request.timeoutMs ?? DEFAULT_WAIT_MS : 0);
  let raw: unknown;
  try {
    raw = await transport({ method: DEVICE_COMPUTER_RPC_METHOD, request, timeoutMs });
  } catch (error) {
    if (isRpcMethodNotAvailableError(error)) {
      return failure('unavailable', 'Happier Screen isn\'t running on this Mac. The user turns it on in Happier for Mac, Settings, Remote Screen, and lets agents use the Mac there.');
    }
    return failure('unavailable', `This Mac didn't answer: ${error instanceof Error ? error.message : String(error)}. It may have been done: read the window before trying again.`);
  }
  const response = DeviceComputerResponseSchema.safeParse(raw);
  return response.success ? response.data : failure('unavailable', 'This Mac answered something this version of Happier doesn\'t understand; update both.');
}

const ref = z.string().describe('Ref from your last computer_read (e.g. "e12").');
const app = z.string().optional().describe('App by name, bundle id or process id: its window in use.');
const window = z.string().optional().describe('Window id from computer_apps (e.g. "w123").');
const bringToFront = z.boolean().optional()
  .describe('Bring the window to the front first. It takes the screen from whoever is using this Mac, so only when the app ignores it in the background.');

export type DeviceComputerToolSpec = Readonly<{
  name: `computer_${DeviceComputerRequest['op']}`;
  title: string;
  description: string;
  inputSchema: Record<string, z.ZodType>;
}>;

/**
 * The tools to use the session's Mac: one definition list for the session MCP server (which runs them)
 * and the stdio bridge providers use (which forwards them to that server). They ask for permission like
 * any other tool: unlike the integrated browser, this is the user's own screen.
 */
export const DEVICE_COMPUTER_MCP_TOOLS: readonly DeviceComputerToolSpec[] = [
  {
    name: 'computer_apps',
    title: 'Mac: apps',
    description: 'List the apps open on this Mac with their windows and window ids. Start here to use any app of the user\'s Mac: read a window with computer_read, then act on its refs. It works in the background, without moving what the user is looking at.',
    inputSchema: {},
  },
  {
    name: 'computer_read',
    title: 'Mac: read window',
    description: 'Read a window of this Mac as text: one line per element, each with a ref like [e12] for computer_click, computer_type and computer_menu. Refs are those of your last read: read again after the window changes, and to check what an action did.',
    inputSchema: {
      app,
      window,
      image: z.boolean().optional().describe('Add a picture of the window: when the text isn\'t enough.'),
      maxChars: z.number().int().positive().optional().describe('Longest text (20,000 by default).'),
    },
  },
  {
    name: 'computer_screenshot',
    title: 'Mac: screenshot',
    description: 'Take a picture of a window of this Mac, even behind others, or of the whole display with neither app nor window.',
    inputSchema: { app, window },
  },
  {
    name: 'computer_click',
    title: 'Mac: click',
    description: 'Click an element by its ref. A plain click works in the background, except in apps like Slack, Spark or Chrome, which come to the front.',
    inputSchema: {
      ref,
      button: z.enum(['left', 'right']).optional(),
      count: z.number().int().min(1).max(3).optional().describe('2 for a double click.'),
      bringToFront,
    },
  },
  {
    name: 'computer_type',
    title: 'Mac: type',
    description: 'Write text in a field by its ref, where its cursor is or instead of what it has, and check that it\'s there. Line breaks don\'t send. Never sends by itself: submit presses Return after. Web pages and apps like Slack or Spark come to the front to take it. It refuses password fields: the user writes their own.',
    inputSchema: {
      ref,
      text: z.string(),
      replace: z.boolean().optional().describe('Instead of what the field has.'),
      submit: z.boolean().optional().describe('Press Return after writing.'),
      bringToFront,
    },
  },
  {
    name: 'computer_key',
    title: 'Mac: press key',
    description: 'Press a key or shortcut in an app, e.g. "return", "escape", "pagedown", "cmd+shift+t". Shortcuts with cmd need the app in front (bringToFront). For those with punctuation use computer_menu; to write, computer_type.',
    inputSchema: { key: z.string(), app, window, ref: ref.optional(), bringToFront },
  },
  {
    name: 'computer_menu',
    title: 'Mac: choose menu item',
    description: 'Choose an item of an app\'s menu bar, or of the pop-up menu a ref opens. If it isn\'t there, it says which ones are.',
    inputSchema: {
      path: z.array(z.string()).min(1).describe('The items in order, e.g. ["File", "Export as PDF…"].'),
      app,
      window,
      ref: ref.optional(),
      bringToFront,
    },
  },
  {
    name: 'computer_open',
    title: 'Mac: open',
    description: 'Open an app of this Mac, or a link or file, with that app if both are given.',
    inputSchema: {
      app: z.string().optional().describe('App by name or bundle id.'),
      url: z.string().optional().describe('A link, or a file\'s full path.'),
      bringToFront,
    },
  },
  {
    name: 'computer_wait',
    title: 'Mac: wait',
    description: `Wait until a text appears in a window, or is gone. Up to ${DEVICE_COMPUTER_MAX_WAIT_MS} ms.`,
    inputSchema: { text: z.string(), gone: z.boolean().optional(), app, window, timeoutMs: z.number().int().positive().optional() },
  },
];

function formatResponse(response: DeviceComputerResponse) {
  if (!response.ok) return { content: [{ type: 'text' as const, text: `${response.errorCode}: ${response.error}` }], isError: true };
  const { image, window: shown, text, truncated } = response;
  // As text and not JSON: a window's outline is mostly quotes and line breaks.
  const where = shown ? `${shown.app}, "${shown.title}"${shown.id ? ` [${shown.id}]` : ''}, on ${response.computer}` : response.computer;
  return {
    content: [
      ...(image ? [{ type: 'image' as const, data: image.data, mimeType: image.mimeType }] : []),
      { type: 'text' as const, text: [where, text, truncated ? '(There is more: ask for more with maxChars.)' : ''].filter(Boolean).join('\n') },
    ],
  };
}

export function registerDeviceComputerMcpTools(
  server: McpServer,
  deps: Readonly<{ invoke: (request: Readonly<Record<string, unknown>>) => Promise<DeviceComputerResponse> }>,
): void {
  for (const tool of DEVICE_COMPUTER_MCP_TOOLS) {
    server.registerTool(
      tool.name,
      { title: tool.title, description: tool.description, inputSchema: tool.inputSchema },
      async (args: Record<string, unknown>) => formatResponse(await deps.invoke({ ...args, op: tool.name.slice('computer_'.length) })),
    );
  }
}
