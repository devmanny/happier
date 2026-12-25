import { homedir } from 'node:os';
import { join } from 'node:path';

import { deriveAccountScopedLookupId, isAgentFileKvKey } from '@happier-dev/protocol';

import { resolveServerHttpBaseUrl } from '@/api/client/serverHttpBaseUrl';
import { createAccountKvHttpTransport } from '@/api/kv/accountKvHttpTransport';
import { changedAccountKvRows, createAccountKvUpdatesSocket, type AccountKvUpdatesSocket } from '@/api/kv/accountKvUpdatesSocket';
import { configuration } from '@/configuration';
import { resolveAccountScopedCryptoMaterial, type Credentials } from '@/persistence';
import { getActiveAccountSettingsSnapshot } from '@/settings/accountSettings/activeAccountSettingsSnapshot';
import { logger } from '@/ui/logger';

import { AgentFileSync } from './agentFileSync';

/** How often this machine looks for its own edits; the account's arrive on the socket. */
const LOCAL_SCAN_INTERVAL_MS = 60_000;

export type AgentFileSyncWorkerHandle = Readonly<{
  stop: () => void;
  /** Resolves once the pass in progress, if any, has finished. */
  settled: () => Promise<void>;
}>;

/**
 * Keeps this machine's agent files in step with the account while the account has the sync on.
 * Every (re)connect reads all the account's files, catching up on what changed while away; after
 * that only changed rows are read. One pass at a time; what arrives during a pass runs after it.
 */
export function runAgentFileSyncWorker(params: Readonly<{
  socket: AccountKvUpdatesSocket;
  sync: Pick<AgentFileSync, 'knows' | 'refresh' | 'reconcile'>;
  isEnabled: () => boolean;
}>): AgentFileSyncWorkerHandle {
  const { socket, sync, isEnabled } = params;
  let toRead: Set<string> | 'all' = new Set();
  let wanted = false;
  let running: Promise<void> | null = null;
  let connected = false;
  let stopped = false;

  const pass = async () => {
    const reading = toRead;
    toRead = new Set();
    try {
      if (reading === 'all') await sync.refresh();
      else if (reading.size > 0) await sync.refresh([...reading]);
    } catch (error) {
      // Still unread: the next pass must not compare against rows known to be out of date.
      toRead = reading === 'all' || (toRead as Set<string> | 'all') === 'all' ? 'all' : new Set([...reading, ...(toRead as Set<string>)]);
      throw error;
    }
    const result = await sync.reconcile();
    if (result.pushed + result.pulled + result.merged > 0) {
      logger.debug('[AGENT FILES] Synced', { ...result, conflicts: result.conflicts.length });
    }
    if (result.conflicts.length > 0) {
      logger.warn('[AGENT FILES] Two machines rewrote the same lines; the later edit stands and the other is kept', { files: result.conflicts.length });
    }
  };

  const run = () => {
    wanted = true;
    if (running || stopped) return;
    running = (async () => {
      while (wanted && !stopped && isEnabled()) {
        wanted = false;
        await pass().catch((error: unknown) => {
          logger.warn('[AGENT FILES] Sync failed (tried again on the next pass)', { error: error instanceof Error ? error.message : String(error) });
        });
      }
    })().finally(() => { running = null; });
  };

  const tick = () => {
    if (!isEnabled()) {
      if (connected) socket.disconnect();
      connected = false;
      return;
    }
    if (!connected) {
      connected = true;
      socket.connect();
      return;
    }
    run();
  };

  socket.onConnect(() => {
    toRead = 'all';
    run();
  });
  socket.onUpdate((update) => {
    const keys = changedAccountKvRows(update)
      .filter(({ key, version }) => isAgentFileKvKey(key) && (version === null || !sync.knows(key, version)))
      .map(({ key }) => key);
    if (keys.length === 0) return;
    if (toRead !== 'all') for (const key of keys) toRead.add(key);
    run();
  });

  tick();
  const timer = setInterval(tick, LOCAL_SCAN_INTERVAL_MS);
  timer.unref?.();

  return {
    stop: () => {
      stopped = true;
      clearInterval(timer);
      socket.disconnect();
    },
    settled: async () => {
      while (running) await running;
    },
  };
}

/** The daemon's agent file sync on the account's relay; null without account encryption. */
export function startAgentFileSyncWorker(params: Readonly<{ credentials: Credentials }>): AgentFileSyncWorkerHandle | null {
  const { credentials } = params;
  if (!credentials.encryption) return null;
  const material = resolveAccountScopedCryptoMaterial(credentials);
  // What was last agreed belongs to one account on one relay: on another it would read as deletions.
  const scope = deriveAccountScopedLookupId({ kind: 'agent_file', material, value: `state:${resolveServerHttpBaseUrl()}` });
  return runAgentFileSyncWorker({
    socket: createAccountKvUpdatesSocket({ token: credentials.token }),
    sync: new AgentFileSync({
      homeDir: homedir(),
      stateDir: join(configuration.happyHomeDir, 'agent-files', scope),
      transport: createAccountKvHttpTransport({ token: credentials.token }),
      material,
    }),
    isEnabled: () => getActiveAccountSettingsSnapshot()?.settings?.agentFilesSyncEnabled === true,
  });
}
