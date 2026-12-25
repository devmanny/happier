import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

import type { AccountKvUpdatesSocket } from '@/api/kv/accountKvUpdatesSocket';

import { runAgentFileSyncWorker, type AgentFileSyncWorkerHandle } from './agentFileSyncWorker';

const KEY = `agentfile/${'a'.repeat(32)}`;
const OWN = `agentfile/${'b'.repeat(32)}`;

function fakeSocket() {
  const listeners: { connect: Array<() => void>; update: Array<(update: unknown) => void> } = { connect: [], update: [] };
  const socket: AccountKvUpdatesSocket & { connected: boolean } = {
    connected: false,
    onConnect: (listener) => { listeners.connect.push(listener); },
    onUpdate: (listener) => { listeners.update.push(listener); },
    connect: () => { socket.connected = true; for (const listener of listeners.connect) listener(); },
    disconnect: () => { socket.connected = false; },
  };
  const write = (...changes: Array<{ key: string; version: number }>) => {
    for (const listener of listeners.update) listener({ body: { t: 'kv-batch-update', changes } });
  };
  return { socket, write };
}

describe('runAgentFileSyncWorker', () => {
  let worker: AgentFileSyncWorkerHandle | null = null;
  let enabled = true;
  const calls: string[] = [];
  const sync = {
    knows: (key: string) => key === OWN,
    refresh: vi.fn(async (keys?: readonly string[]) => { calls.push(keys ? `read ${keys.length}` : 'read all'); }),
    reconcile: vi.fn(async () => {
      calls.push('reconcile');
      return { pushed: 0, pulled: 0, merged: 0, restored: 0, conflicts: [], deferred: 0 };
    }),
  };

  beforeEach(() => {
    vi.useFakeTimers();
    calls.length = 0;
    enabled = true;
  });
  afterEach(() => {
    worker?.stop();
    vi.useRealTimers();
  });

  const start = () => {
    const { socket, write } = fakeSocket();
    worker = runAgentFileSyncWorker({ socket, sync, isEnabled: () => enabled });
    return { socket, write };
  };

  it('catches up on connect, then follows the account\'s writes and this machine\'s edits', async () => {
    const { write } = start();
    await worker!.settled();
    expect(calls).toEqual(['read all', 'reconcile']);
    write({ key: KEY, version: 3 }, { key: 'task/1', version: 9 });
    await worker!.settled();
    expect(calls.slice(2)).toEqual(['read 1', 'reconcile']);
    await vi.advanceTimersByTimeAsync(60_000);
    await worker!.settled();
    expect(calls.slice(4)).toEqual(['reconcile']);
  });

  it('ignores writes of other records and the echo of its own', async () => {
    const { write } = start();
    await worker!.settled();
    write({ key: 'task/1', version: 1 }, { key: OWN, version: 2 });
    await worker!.settled();
    expect(calls).toHaveLength(2);
  });

  it('does nothing and stays disconnected until the account turns it on, and stops when it is turned off', async () => {
    enabled = false;
    const { socket } = start();
    await vi.advanceTimersByTimeAsync(120_000);
    expect([socket.connected, calls.length]).toEqual([false, 0]);
    enabled = true;
    await vi.advanceTimersByTimeAsync(60_000);
    await worker!.settled();
    expect([socket.connected, calls[0]]).toEqual([true, 'read all']);
    enabled = false;
    const before = calls.length;
    await vi.advanceTimersByTimeAsync(60_000);
    await worker!.settled();
    expect([socket.connected, calls.length]).toEqual([false, before]);
  });

  it('reads the changed rows again after a pass that failed', async () => {
    const { write } = start();
    await worker!.settled();
    sync.refresh.mockRejectedValueOnce(new Error('relay timed out'));
    write({ key: KEY, version: 3 });
    await worker!.settled();
    await vi.advanceTimersByTimeAsync(60_000);
    await worker!.settled();
    expect(calls.slice(2)).toEqual(['read 1', 'reconcile']);
  });
});
