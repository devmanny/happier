import { describe, expect, it, vi } from 'vitest';
import { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { InMemoryTransport } from '@modelcontextprotocol/sdk/inMemory.js';
import { DeviceComputerRequestSchema } from '@happier-dev/protocol';
import { RPC_ERROR_CODES } from '@happier-dev/protocol/rpc';
import { RpcError } from '@happier-dev/protocol/rpcErrors';

import { isTrustedAlwaysAutoApproveToolName } from '@/agent/permissions/alwaysAutoApproveToolName';

import { DEVICE_COMPUTER_MCP_TOOLS, invokeDeviceComputer, registerDeviceComputerMcpTools } from './deviceComputerTools';

const session = { sessionId: 'sess_a', sessionTitle: 'Invoices' };
const done = { ok: true as const, computer: 'Mac mini', text: 'Pressed.' };

async function connect(transport: (call: { method: string; request: Record<string, unknown>; timeoutMs: number }) => Promise<unknown>) {
  const server = new McpServer({ name: 'test', version: '1.0.0' });
  registerDeviceComputerMcpTools(server, { invoke: (request) => invokeDeviceComputer(transport as never, session, request) });
  const [clientTransport, serverTransport] = InMemoryTransport.createLinkedPair();
  const client = new Client({ name: 'client', version: '1.0.0' });
  await Promise.all([server.connect(serverTransport), client.connect(clientTransport)]);
  return client;
}

describe('computer tools', () => {
  it('offers a tool for each thing the Mac can be asked', async () => {
    const client = await connect(async () => done);
    const { tools } = await client.listTools();
    const operations = DeviceComputerRequestSchema.options.map((option) => `computer_${option.shape.op.value}`);
    expect(tools.map((tool) => tool.name).sort()).toEqual(operations.sort());
  });

  it('acts for the calling session, whatever session an agent names', async () => {
    const transport = vi.fn(async () => done);
    const client = await connect(transport);
    await client.callTool({ name: 'computer_click', arguments: { ref: 'e3', bringToFront: true } });
    expect(transport).toHaveBeenCalledWith(expect.objectContaining({
      method: 'device.computer.v1',
      request: { op: 'click', ref: 'e3', bringToFront: true, sessionId: 'sess_a', sessionTitle: 'Invoices' },
    }));
    await invokeDeviceComputer(transport as never, session, { op: 'apps', sessionId: 'sess_b' });
    expect(transport).toHaveBeenLastCalledWith(expect.objectContaining({ request: expect.objectContaining({ sessionId: 'sess_a' }) }));
  });

  it('gives the outline as plain text, with the picture first', async () => {
    const client = await connect(async () => ({
      ...done, text: '- window "Inbox" [e1]', truncated: true, window: { app: 'Spark', title: 'Inbox', id: 'w12' },
      image: { mimeType: 'image/jpeg', data: 'aGk=', width: 4, height: 2 },
    }));
    const { content } = await client.callTool({ name: 'computer_read', arguments: { app: 'Spark', image: true } });
    const [image, text] = content as Array<{ type: string; text?: string; data?: string }>;
    expect(image).toMatchObject({ type: 'image', data: 'aGk=' });
    expect(text?.text?.split('\n').slice(0, 2)).toEqual(['Spark, "Inbox" [w12], on Mac mini', '- window "Inbox" [e1]']);
    expect(text?.text).toContain('maxChars');
  });

  it('says why it could not, and never does it twice', async () => {
    const refused = await (await connect(async () => ({ ok: false, errorCode: 'disabled', error: 'Off.' })))
      .callTool({ name: 'computer_apps', arguments: {} });
    expect(refused).toMatchObject({ isError: true, content: [{ text: 'disabled: Off.' }] });

    const transport = vi.fn(async () => { throw new Error('Machine RPC call timeout'); });
    const lost = await invokeDeviceComputer(transport, session, { op: 'click', ref: 'e1' });
    expect(lost).toMatchObject({ ok: false, errorCode: 'unavailable', error: expect.stringContaining('read the window') });
    expect(transport).toHaveBeenCalledTimes(1);

    const off = await invokeDeviceComputer(async () => { throw new RpcError('x', RPC_ERROR_CODES.METHOD_NOT_AVAILABLE); }, session, { op: 'apps' });
    expect(off).toMatchObject({ ok: false, error: expect.stringContaining('Happier Screen') });
  });

  it('refuses an incomplete request without asking the Mac', async () => {
    const transport = vi.fn(async () => done);
    await expect(invokeDeviceComputer(transport, session, { op: 'key', key: 'return' })).resolves.toMatchObject({ errorCode: 'invalid_request' });
    expect(transport).not.toHaveBeenCalled();
  });

  it('lets a wait last what it asked for', async () => {
    const transport = vi.fn(async () => done);
    await invokeDeviceComputer(transport, session, { op: 'wait', text: 'Sent', timeoutMs: 100_000 });
    expect((transport.mock.calls as unknown as [[{ timeoutMs: number }]])[0][0].timeoutMs).toBeGreaterThan(100_000);
  });

  it('asks for permission: it is the user\'s own screen', () => {
    for (const tool of DEVICE_COMPUTER_MCP_TOOLS) expect(isTrustedAlwaysAutoApproveToolName(`mcp__happier__${tool.name}`)).toBe(false);
  });
});
