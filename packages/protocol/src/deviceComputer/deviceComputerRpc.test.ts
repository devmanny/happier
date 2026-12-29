import { describe, expect, it } from 'vitest';

import {
  DEVICE_COMPUTER_MAX_WAIT_MS,
  DEVICE_COMPUTER_RPC_METHOD,
  DeviceComputerRequestSchema,
  DeviceComputerResponseSchema,
} from './deviceComputerRpc.js';

const session = { sessionId: 's1', sessionTitle: 'Tomás · Invoices' };
const accepts = (request: Record<string, unknown>) => DeviceComputerRequestSchema.safeParse({ ...session, ...request }).success;

describe('device computer RPC contract', () => {
  it('has the method Happier Screen registers', () => {
    expect(DEVICE_COMPUTER_RPC_METHOD).toBe('device.computer.v1');
  });

  it('accepts each operation of the calling session', () => {
    for (const request of [
      { op: 'apps' },
      { op: 'read', app: 'Spark', maxChars: 500, image: true },
      { op: 'screenshot' },
      { op: 'click', ref: 'e3', button: 'right', count: 2, bringToFront: true },
      { op: 'type', ref: 'e1', text: ' a\nb ', replace: true, submit: true },
      { op: 'key', app: 'Mail', key: 'cmd+shift+t' },
      { op: 'menu', app: 'TextEdit', path: ['File', 'Open…'] },
      { op: 'open', url: 'https://example.com' },
      { op: 'wait', window: 'w12', text: 'Sent', gone: true, timeoutMs: DEVICE_COMPUTER_MAX_WAIT_MS },
    ]) {
      expect(accepts(request), JSON.stringify(request)).toBe(true);
    }
  });

  it('refuses what is incomplete, and a key with nowhere to go', () => {
    for (const request of [
      { op: 'click' },
      { op: 'click', ref: 'e1', count: 9 },
      { op: 'type', ref: 'e1' },
      { op: 'key', key: 'return' },
      { op: 'menu', path: ['File'] },
      { op: 'menu', app: 'Mail', path: [] },
      { op: 'open' },
      { op: 'wait', text: 'x', timeoutMs: DEVICE_COMPUTER_MAX_WAIT_MS + 1 },
      { op: 'read', selector: '#x' },
    ]) {
      expect(accepts(request), JSON.stringify(request)).toBe(false);
    }
    expect(DeviceComputerRequestSchema.safeParse({ op: 'apps' }).success).toBe(false);
  });

  it('reads the answers of Happier Screen', () => {
    expect(DeviceComputerResponseSchema.safeParse({
      ok: true, computer: 'Mac mini', text: '- window "Inbox" [e1]', truncated: true,
      window: { app: 'Spark', title: 'Inbox', id: 'w12' },
      image: { mimeType: 'image/jpeg', data: 'aGk=', width: 10, height: 5 },
    }).success).toBe(true);
    expect(DeviceComputerResponseSchema.safeParse({ ok: false, errorCode: 'not_verified', error: 'The field is as it was.' }).success).toBe(true);
    // A code this build doesn't know is still a failure with its explanation.
    expect(DeviceComputerResponseSchema.safeParse({ ok: false, errorCode: 'something_new', error: 'x' }).success).toBe(true);
  });
});
