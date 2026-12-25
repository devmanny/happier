import { createUserScopedSocket, UPDATES_LEAN_V1_CAPABILITY } from '@/api/session/sockets';

/**
 * Where the daemon hears the account's KV writes, as `kv-batch-update` updates. The machine socket
 * does not carry them, so this is a lean user-scoped connection.
 */
export type AccountKvUpdatesSocket = Readonly<{
  onConnect: (listener: () => void) => void;
  onUpdate: (listener: (update: unknown) => void) => void;
  connect: () => void;
  disconnect: () => void;
}>;

export function createAccountKvUpdatesSocket(params: Readonly<{ token: string }>): AccountKvUpdatesSocket {
  const io = createUserScopedSocket({ token: params.token, capabilities: [UPDATES_LEAN_V1_CAPABILITY], reconnection: true });
  return {
    onConnect: (listener) => { io.on('connect', listener); },
    onUpdate: (listener) => { io.on('update', listener); },
    connect: () => { io.connect(); },
    disconnect: () => { io.disconnect(); },
  };
}

/** The rows a `kv-batch-update` wrote; empty for any other update. */
export function changedAccountKvRows(update: unknown): Array<Readonly<{ key: string; version: number | null }>> {
  const body = (update as { body?: { t?: unknown; changes?: unknown } } | null)?.body;
  if (body?.t !== 'kv-batch-update' || !Array.isArray(body.changes)) return [];
  return (body.changes as Array<{ key?: unknown; version?: unknown } | null>).flatMap((change) => (typeof change?.key === 'string'
    ? [{ key: change.key, version: typeof change.version === 'number' ? change.version : null }]
    : []));
}
