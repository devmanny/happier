import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { mkdir, stat, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { applyEnvValues, restoreEnvValues, snapshotEnvValues } from '@/testkit/env/envSnapshot';
import { createTempDir, removeTempDir } from '@/testkit/fs/tempDir';
import type { Credentials } from '@/persistence';

describe('memoryWorker', () => {
  const envBackup = snapshotEnvValues(['HAPPIER_HOME_DIR', 'HAPPIER_SERVER_URL', 'HAPPIER_WEBAPP_URL']);
  let homeDir: string | undefined;

  beforeEach(async () => {
    homeDir = await createTempDir('happier-memory-worker-');
    applyEnvValues({
      HAPPIER_HOME_DIR: homeDir,
      HAPPIER_SERVER_URL: 'https://api.example.test',
      HAPPIER_WEBAPP_URL: 'https://app.example.test',
    });
    vi.resetModules();
  });

  afterEach(async () => {
    vi.doUnmock('@huggingface/transformers');
    restoreEnvValues(envBackup);
    vi.resetModules();
    if (homeDir) await removeTempDir(homeDir);
  });

  it.each([false, true])('exposes the worker while cold inference initializes (disable while pending: %s)', async (disableWhilePending) => {
    let finishInitialization = () => {};
    let initializationStarted = () => {};
    let initializationFinished = () => {};
    const transformerEnvironment = { cacheDir: '' };
    const pending = new Promise<void>((resolve) => { finishInitialization = resolve; });
    const started = new Promise<void>((resolve) => { initializationStarted = resolve; });
    const finished = new Promise<void>((resolve) => { initializationFinished = resolve; });
    // Transformers is the native/model-loading boundary; worker/provider lifecycle stays real.
    vi.doMock('@huggingface/transformers', () => ({
      env: transformerEnvironment,
      pipeline: async () => {
        initializationStarted();
        await pending;
        await mkdir(transformerEnvironment.cacheDir, { recursive: true });
        await writeFile(join(transformerEnvironment.cacheDir, 'model.bin'), 'downloaded fixture');
        initializationFinished();
        return async () => ({ data: new Float32Array([1, 0]), dims: [1, 2] });
      },
    }));
    const { writeMemorySettingsToDisk } = await import('@/settings/memorySettings');
    await writeMemorySettingsToDisk({ v: 1, enabled: true, indexMode: 'deep', embeddings: { mode: 'preset', presetId: 'balanced' } });
    const { startMemoryWorker } = await import('./memoryWorker');
    const starting = startMemoryWorker({ credentials: { token: 't', encryption: { type: 'legacy', secret: new Uint8Array(32).fill(1) } }, machineId: 'machine_1' });
    const worker = await Promise.race([
      starting,
      started.then(() => new Promise<null>((resolve) => setImmediate(() => resolve(null)))),
    ]);
    try {
      expect(worker, 'Daemon must be able to register memory RPC while inference is pending').not.toBeNull();
      expect(worker?.getEmbeddingsDiagnostics()).toMatchObject({ runtimeState: 'downloading' });
      if (disableWhilePending) {
        await writeMemorySettingsToDisk({ v: 1, enabled: false, indexMode: 'deep', deleteOnDisable: true });
        await worker?.reloadSettings();
      }
      finishInitialization();
      if (disableWhilePending) {
        await finished;
        await new Promise<void>((resolve) => setImmediate(resolve));
        expect(worker?.getEmbeddingsDiagnostics()).toMatchObject({ runtimeState: 'unavailable', usingFallback: false });
        await vi.waitFor(async () => {
          await expect(stat(join(transformerEnvironment.cacheDir, 'model.bin'))).rejects.toBeTruthy();
        });
      } else {
        await vi.waitFor(() => expect(worker?.getEmbeddingsDiagnostics()).toMatchObject({ runtimeState: 'ready', usingFallback: false }));
      }
    } finally {
      finishInitialization();
      (await starting).stop();
    }
  }, 60_000);

  it('creates the tier-1 sqlite DB when enabled', async () => {
    const { writeMemorySettingsToDisk } = await import('@/settings/memorySettings');
    await writeMemorySettingsToDisk({ v: 1, enabled: true, indexMode: 'hints' });

    const { configuration } = await import('@/configuration');
    const { startMemoryWorker } = await import('./memoryWorker');

    const credentials: Credentials = { token: 't', encryption: { type: 'legacy', secret: new Uint8Array(32).fill(1) } };
    const worker = await startMemoryWorker({
      credentials,
      machineId: 'machine_1',
    });

    await worker.reloadSettings();
    const s = await stat(join(configuration.activeServerDir, 'memory', 'memory.sqlite'));
    expect(s.isFile()).toBe(true);

    worker.stop();
  });

  it('loads persisted settings when the worker starts so status matches the saved machine configuration', async () => {
    const { writeMemorySettingsToDisk } = await import('@/settings/memorySettings');
    await writeMemorySettingsToDisk({ v: 1, enabled: true, indexMode: 'hints' });

    const { startMemoryWorker } = await import('./memoryWorker');

    const credentials: Credentials = { token: 't', encryption: { type: 'legacy', secret: new Uint8Array(32).fill(1) } };
    const worker = await startMemoryWorker({
      credentials,
      machineId: 'machine_1',
    });

    expect(worker.getSettings().enabled).toBe(true);
    expect(worker.getTier1DbPath()).toBeTruthy();

    worker.stop();
  });

  it('creates the deep sqlite DB when enabled in deep mode', async () => {
    const { writeMemorySettingsToDisk } = await import('@/settings/memorySettings');
    await writeMemorySettingsToDisk({ v: 1, enabled: true, indexMode: 'deep' });

    const { configuration } = await import('@/configuration');
    const { startMemoryWorker } = await import('./memoryWorker');

    const credentials: Credentials = { token: 't', encryption: { type: 'legacy', secret: new Uint8Array(32).fill(1) } };
    const worker = await startMemoryWorker({
      credentials,
      machineId: 'machine_1',
    });

    await worker.reloadSettings();
    const s = await stat(join(configuration.activeServerDir, 'memory', 'deep.sqlite'));
    expect(s.isFile()).toBe(true);

    worker.stop();
  });

  it('resolves embeddings diagnostics on settings reload even before any session indexing runs', async () => {
    const { writeMemorySettingsToDisk } = await import('@/settings/memorySettings');
    await writeMemorySettingsToDisk({
      v: 1,
      enabled: true,
      indexMode: 'deep',
      embeddings: {
        mode: 'custom',
        custom: {
          kind: 'openai_compatible',
          baseUrl: 'https://embeddings.example.test/v1',
          apiKey: { _isSecretValue: true, value: 'sk-test' },
          model: 'text-embedding-3-small',
        },
      },
    });

    const { startMemoryWorker } = await import('./memoryWorker');

    const credentials: Credentials = { token: 't', encryption: { type: 'legacy', secret: new Uint8Array(32).fill(1) } };
    const worker = await startMemoryWorker({
      credentials,
      machineId: 'machine_1',
      deps: {
        fetchDecryptedTranscriptPageAfterSeq: async () => ({ rows: [], hasMore: false, lastSeq: null }),
      },
    });

    await worker.reloadSettings();

    expect(worker.getEmbeddingsDiagnostics()).toMatchObject({
      mode: 'custom',
      providerKind: 'openai_compatible',
      modelId: 'text-embedding-3-small',
      runtimeState: 'ready',
      usingFallback: false,
    });

    worker.stop();
  });

  it('reuses a failed embeddings resolution across background ticks but retries on explicit use and settings reload', async () => {
    vi.useFakeTimers();
    const argvBackup = process.argv.slice();
    let publishInventory = () => {};
    const inventoryReady = new Promise<void>((resolve) => { publishInventory = resolve; });
    const fetchSessionsPage = vi.fn(async () => {
      await inventoryReady;
      return {
        sessions: [{ id: 'sess-1', createdAt: 1_000, updatedAt: 2_000, activeAt: 0 }],
        nextCursor: null,
        hasNext: false,
      };
    });
    const pipeline = vi.fn(async () => {
      throw new Error('permanent local embeddings failure');
    });
    try {
      vi.doMock('@huggingface/transformers', () => ({ env: {}, pipeline }));
      vi.doMock('@/session/transport/http/sessionsHttp', () => ({
        fetchSessionsPage,
        fetchSessionById: async () => ({}),
      }));
      vi.doMock('@/session/replay/fetchEncryptedTranscriptMessages', () => ({
        fetchEncryptedTranscriptMessagesPage: async () => ({
          messages: [],
          hasMore: false,
          nextBeforeSeq: null,
          nextAfterSeq: null,
        }),
      }));
      process.argv = ['node', 'happier', 'daemon', 'start-sync'];
      vi.doMock('@/configuration', async () => {
        const actual = await vi.importActual<typeof import('@/configuration')>('@/configuration');
        return {
          ...actual,
          configuration: { ...actual.configuration, isDaemonProcess: true },
        };
      });

      const { writeMemorySettingsToDisk } = await import('@/settings/memorySettings');
      const {
        resetActiveAccountSettingsSnapshotForTests,
        setActiveAccountSettingsSnapshot,
      } = await import('@/settings/accountSettings/activeAccountSettingsSnapshot');
      const { accountSettingsParse } = await import('@happier-dev/protocol');
      resetActiveAccountSettingsSnapshotForTests();
      await writeMemorySettingsToDisk({
        v: 1,
        enabled: true,
        indexMode: 'deep',
        backfillPolicy: 'new_only',
        worker: {
          tickIntervalMs: 500,
          inventoryRefreshIntervalMs: 5_000,
          maxSessionsPerTick: 1,
          sessionListPageLimit: 10,
        },
        embeddings: { mode: 'preset', presetId: 'balanced' },
      });

      const { startMemoryWorker } = await import('./memoryWorker');
      const worker = await startMemoryWorker({
        credentials: { token: 't', encryption: { type: 'legacy', secret: new Uint8Array(32).fill(1) } },
        machineId: 'machine_1',
        deps: { fetchDecryptedTranscriptPageAfterSeq: async () => ({ rows: [], hasMore: false, lastSeq: null }) },
      });
      try {
        await vi.waitFor(() => expect(pipeline).toHaveBeenCalledTimes(1));
        await vi.waitFor(() => expect(fetchSessionsPage).toHaveBeenCalledTimes(1));
        publishInventory();
        await fetchSessionsPage.mock.results[0]!.value;
        await vi.advanceTimersByTimeAsync(2_500);
        expect(pipeline).toHaveBeenCalledTimes(1);

        setActiveAccountSettingsSnapshot({
          source: 'cache',
          settings: accountSettingsParse({}),
          settingsVersion: 1,
          loadedAtMs: Date.now(),
          settingsSecretsReadKeys: [],
        });
        await vi.waitFor(() => expect(pipeline).toHaveBeenCalledTimes(2));
        await vi.advanceTimersByTimeAsync(1_000);
        expect(pipeline).toHaveBeenCalledTimes(2);

        await worker.ensureUpToDate('sess-1');
        expect(pipeline).toHaveBeenCalledTimes(3);
        await vi.advanceTimersByTimeAsync(1_500);
        expect(pipeline).toHaveBeenCalledTimes(3);

        await worker.reloadSettings();
        await vi.waitFor(() => expect(pipeline).toHaveBeenCalledTimes(4));
      } finally {
        publishInventory();
        worker.stop();
        resetActiveAccountSettingsSnapshotForTests();
      }
    } finally {
      vi.doUnmock('@/configuration');
      vi.doUnmock('@/session/transport/http/sessionsHttp');
      vi.doUnmock('@/session/replay/fetchEncryptedTranscriptMessages');
      process.argv = argvBackup;
      vi.useRealTimers();
    }
  });

  it('deletes DBs when disabled with deleteOnDisable=true', async () => {
    const { writeMemorySettingsToDisk } = await import('@/settings/memorySettings');
    await writeMemorySettingsToDisk({ v: 1, enabled: true, indexMode: 'hints' });

    const { configuration } = await import('@/configuration');
    const { startMemoryWorker } = await import('./memoryWorker');

    const credentials: Credentials = { token: 't', encryption: { type: 'legacy', secret: new Uint8Array(32).fill(1) } };
    const worker = await startMemoryWorker({
      credentials,
      machineId: 'machine_1',
    });

    await worker.reloadSettings();
    const dummyCacheDir = join(configuration.activeServerDir, 'memory', 'models', 'transformers');
    await mkdir(dummyCacheDir, { recursive: true });
    await writeFile(join(dummyCacheDir, 'dummy.bin'), 'x', 'utf8');
    await writeMemorySettingsToDisk({ v: 1, enabled: false, indexMode: 'hints', deleteOnDisable: true });
    await worker.reloadSettings();

    await expect(stat(join(configuration.activeServerDir, 'memory', 'memory.sqlite'))).rejects.toBeTruthy();
    await expect(stat(join(dummyCacheDir, 'dummy.bin'))).rejects.toBeTruthy();
    worker.stop();
  });

  it('switches conversation search on and off for this machine, deleting the local index only when asked', async () => {
    const { configuration } = await import('@/configuration');
    const { readMemorySettingsFromDisk } = await import('@/settings/memorySettings');
    const { startMemoryWorker } = await import('./memoryWorker');
    const worker = await startMemoryWorker({
      credentials: { token: 't', encryption: { type: 'legacy', secret: new Uint8Array(32).fill(1) } },
      machineId: 'machine_1',
      deps: { fetchDecryptedTranscriptPageAfterSeq: async () => ({ rows: [], hasMore: false, lastSeq: null }) },
    });
    try {
      expect(await worker.getMessageSearchStatus()).toEqual({ v: 1, enabled: false, state: 'off', coverage: null, indexBytes: null });

      const on = await worker.setMessageSearch({ v: 1, enabled: true, deleteIndex: false });
      expect(on).toMatchObject({ enabled: true, state: 'indexing' });
      expect(on.indexBytes).toBeGreaterThan(0);
      expect(await readMemorySettingsFromDisk()).toMatchObject({ enabled: true, indexMode: 'deep', backfillPolicy: 'all_history' });
      expect(worker.getDeepIndex()).not.toBeNull();

      const off = await worker.setMessageSearch({ v: 1, enabled: false, deleteIndex: false });
      expect(off).toMatchObject({ enabled: false, state: 'off', coverage: null });
      expect(off.indexBytes).toBeGreaterThan(0);
      expect(worker.getDeepIndex()).toBeNull();

      const deleted = await worker.setMessageSearch({ v: 1, enabled: false, deleteIndex: true });
      expect(deleted).toEqual({ v: 1, enabled: false, state: 'off', coverage: null, indexBytes: null });
      await expect(stat(join(configuration.activeServerDir, 'memory'))).rejects.toBeTruthy();
      expect((await readMemorySettingsFromDisk()).deleteOnDisable).toBe(false);
    } finally {
      worker.stop();
    }
  });

  it('hydrates summary_shard.v1 system records into the tier-1 index', async () => {
    const { writeMemorySettingsToDisk } = await import('@/settings/memorySettings');
    await writeMemorySettingsToDisk({ v: 1, enabled: true, indexMode: 'hints' });

    const { startMemoryWorker } = await import('./memoryWorker');
    const { searchTier1Memory } = await import('./searchMemory');

    const credentials: Credentials = { token: 't', encryption: { type: 'legacy', secret: new Uint8Array(32).fill(1) } };
    const worker = await startMemoryWorker({
      credentials,
      machineId: 'machine_1',
      deps: {
        fetchDecryptedTranscriptPageAfterSeq: async () => ({ rows: [], hasMore: false, lastSeq: null }),
        fetchCommittedSummaryShards: async () => [{
          v: 1,
          seqFrom: 10,
          seqTo: 12,
          createdAtFromMs: 1000,
          createdAtToMs: 2000,
          summary: 'We discussed integrating OpenClaw memory search.',
          keywords: ['openclaw', 'memory'],
          entities: ['Happier'],
          decisions: ['Make memory search opt-in'],
        }],
      },
    });

    await worker.reloadSettings();
    await worker.ensureUpToDate('sess-1');

    const dbPath = worker.getTier1DbPath();
    expect(dbPath).toBeTruthy();

    const result = searchTier1Memory({
      dbPath: dbPath!,
      query: { v: 1, query: 'openclaw', scope: { type: 'global' }, mode: 'hints' },
    });

    expect(result.ok).toBe(true);
    if (!result.ok) return;
    expect(result.hits.length).toBe(1);
    expect(result.hits[0]!.sessionId).toBe('sess-1');

    worker.stop();
  });

  it('indexes transcript text into the deep index when ensureUpToDate is called', async () => {
    const { writeMemorySettingsToDisk } = await import('@/settings/memorySettings');
    await writeMemorySettingsToDisk({ v: 1, enabled: true, indexMode: 'deep' });

    const { startMemoryWorker } = await import('./memoryWorker');
    const { searchTier2Memory } = await import('./searchMemory');

    const credentials: Credentials = { token: 't', encryption: { type: 'legacy', secret: new Uint8Array(32).fill(1) } };
    const worker = await startMemoryWorker({
      credentials,
      machineId: 'machine_1',
      deps: {
        fetchDecryptedTranscriptPageAfterSeq: async () => ({
          rows: [
            { seq: 1, createdAtMs: 1000, role: 'user' as const, content: { type: 'text', text: 'hello openclaw' } },
            { seq: 2, createdAtMs: 2000, role: 'agent' as const, content: { type: 'text', text: 'we discussed memory search' } },
          ],
          hasMore: false,
          lastSeq: 2,
        }),
      },
    });

    await worker.reloadSettings();
    await worker.ensureUpToDate('sess-1');

    const tier1Path = worker.getTier1DbPath();
    expect(tier1Path).toBeTruthy();
    if (tier1Path) {
      const { openSummaryShardIndexDb } = await import('./summaryShardIndexDb');
      const tier1 = openSummaryShardIndexDb({ dbPath: tier1Path });
      const cursors = tier1.getSessionCursors({ sessionId: 'sess-1', nowMs: Date.now() });
      expect(cursors.lastDeepIndexedSeq).toBe(2);
      tier1.close();
    }

    const deep = worker.getDeepIndex();
    expect(deep).toBeTruthy();

    const result = await searchTier2Memory({
      deep: deep!,
      query: { v: 1, query: 'openclaw', scope: { type: 'global' }, mode: 'deep' },
      previewChars: 240,
    });

    expect(result.ok).toBe(true);
    if (!result.ok) return;
    expect(result.hits.length).toBeGreaterThan(0);
    expect(result.hits[0]!.sessionId).toBe('sess-1');

    worker.stop();
  });

  it('indexes all selected candidate sessions when ensureUpToDate is called without a session id', async () => {
    const fetchSessionsPage = vi.fn(async () => ({
      sessions: [{ id: 'sess-1', createdAt: 1_000, updatedAt: 2_000, activeAt: 0 }],
      nextCursor: null,
      hasNext: false,
    }));

    vi.doMock('@/session/transport/http/sessionsHttp', async (importOriginal) => {
      const actual = await importOriginal<typeof import('@/session/transport/http/sessionsHttp')>();
      return {
        ...actual,
        fetchSessionsPage,
      };
    });

    const { writeMemorySettingsToDisk } = await import('@/settings/memorySettings');
    await writeMemorySettingsToDisk({
      v: 1,
      enabled: true,
      indexMode: 'deep',
      backfillPolicy: 'all_history',
      worker: {
        tickIntervalMs: 500,
        inventoryRefreshIntervalMs: 5_000,
        maxSessionsPerTick: 1,
        sessionListPageLimit: 10,
      },
    });

    const { startMemoryWorker } = await import('./memoryWorker');

    const credentials: Credentials = { token: 't', encryption: { type: 'legacy', secret: new Uint8Array(32).fill(1) } };
    const worker = await startMemoryWorker({
      credentials,
      machineId: 'machine_1',
      deps: {
        fetchDecryptedTranscriptPageAfterSeq: async ({ sessionId }) => ({
          rows: sessionId === 'sess-1'
            ? [{ seq: 1, createdAtMs: 1000, role: 'user' as const, content: { type: 'text', text: 'candidate openclaw memory row' } }]
            : [],
          hasMore: false,
          lastSeq: sessionId === 'sess-1' ? 1 : null,
        }),
      },
    });

    await worker.reloadSettings();
    await worker.ensureUpToDate();

    const tier1Path = worker.getTier1DbPath();
    expect(tier1Path).toBeTruthy();
    const { openSummaryShardIndexDb } = await import('./summaryShardIndexDb');
    const tier1 = openSummaryShardIndexDb({ dbPath: tier1Path! });
    expect(tier1.getSessionCursors({ sessionId: 'sess-1', nowMs: Date.now() }).lastDeepIndexedSeq).toBe(1);
    tier1.close();
    expect(fetchSessionsPage).toHaveBeenCalledWith(expect.objectContaining({ activeOnly: false, limit: 10 }));

    worker.stop();
  });

  it('paginates selected transcript rows for full light coverage instead of indexing only the latest window', async () => {
    const fetchSessionById = vi.fn(async () => ({}));
    const fetchEncryptedTranscriptMessagesPage = vi.fn(async (args: { beforeSeq?: number; roles?: readonly string[] }) => {
      if (args.roles?.includes('user') && args.beforeSeq === undefined) {
        return {
          messages: [
            {
              id: 'row-newer',
              seq: 2,
              createdAt: 2_000,
              messageRole: 'user',
              content: { t: 'plain', v: { role: 'user', content: { type: 'text', text: 'newer semantic memory row' } } },
            },
          ],
          hasMore: true,
          nextBeforeSeq: 2,
          nextAfterSeq: null,
        };
      }
      if (args.roles?.includes('user') && args.beforeSeq === 2) {
        return {
          messages: [
            {
              id: 'row-older',
              seq: 1,
              createdAt: 1_000,
              messageRole: 'user',
              content: { t: 'plain', v: { role: 'user', content: { type: 'text', text: 'older full coverage sentinel' } } },
            },
          ],
          hasMore: false,
          nextBeforeSeq: null,
          nextAfterSeq: null,
        };
      }
      return { messages: [], hasMore: false, nextBeforeSeq: null, nextAfterSeq: null };
    });
    let promptText = '';
    const runMemoryHintsExecutionRun = vi.fn(async ({ prompt }: { prompt: string }) => {
      promptText = prompt;
      return JSON.stringify({
        shard: {
          v: 1,
          seqFrom: 1,
          seqTo: 2,
          createdAtFromMs: 1_000,
          createdAtToMs: 2_000,
          summary: 'Full coverage indexed older and newer semantic rows.',
          keywords: [],
          entities: [],
          decisions: [],
        },
        synopsis: null,
      });
    });

    vi.doMock('@/session/transport/http/sessionsHttp', async (importOriginal) => {
      const actual = await importOriginal<typeof import('@/session/transport/http/sessionsHttp')>();
      return {
        ...actual,
        fetchSessionById,
        fetchSessionsPage: vi.fn(async () => ({ sessions: [], nextCursor: null, hasNext: false })),
      };
    });
    vi.doMock('@/session/replay/fetchEncryptedTranscriptMessages', () => ({
      fetchEncryptedTranscriptMessagesPage,
    }));
    vi.doMock('./hints/runMemoryHintsExecutionRun', () => ({
      runMemoryHintsExecutionRun,
    }));
    vi.doMock('@/session/systemRecords/memory/fetchMemorySystemRecords', () => ({
      fetchMemorySummaryShardSystemRecords: async () => [],
    }));
    vi.doMock('@/session/systemRecords/memory/commitMemorySystemRecords', () => ({
      commitMemorySystemRecords: async () => {},
    }));
    vi.doMock('@/configuration', async () => {
      const actual = await vi.importActual<typeof import('@/configuration')>('@/configuration');
      return {
        ...actual,
        configuration: {
          ...actual.configuration,
          isDaemonProcess: true,
          memoryMaxTranscriptWindowMessages: 1,
        },
      };
    });

    const { writeMemorySettingsToDisk } = await import('@/settings/memorySettings');
    await writeMemorySettingsToDisk({
      v: 1,
      enabled: true,
      indexMode: 'hints',
      backfillPolicy: 'all_history',
      coveragePolicy: { type: 'full' },
      hints: {
        updateMode: 'continuous',
        idleDelayMs: 0,
        windowSizeMessages: 5,
        targetShardMessages: 10,
        maxShardChars: 12_000,
        maxSummaryChars: 500,
        maxKeywords: 5,
        maxEntities: 5,
        maxDecisions: 5,
        maxRunsPerHour: 999,
        maxShardsPerSession: 250,
        failureBackoffBaseMs: 0,
        failureBackoffMaxMs: 0,
      },
    });

    const { startMemoryWorker } = await import('./memoryWorker');

    const credentials: Credentials = { token: 't', encryption: { type: 'legacy', secret: new Uint8Array(32).fill(1) } };
    const worker = await startMemoryWorker({
      credentials,
      machineId: 'machine_1',
    });

    await worker.reloadSettings();
    expect(worker.getSettings()).toMatchObject({ enabled: true, indexMode: 'hints', backfillPolicy: 'all_history' });
    await worker.ensureUpToDate('sess-full');

    expect(fetchEncryptedTranscriptMessagesPage).toHaveBeenCalled();
    expect(promptText).toContain('older full coverage sentinel');
    expect(fetchEncryptedTranscriptMessagesPage).toHaveBeenCalledWith(expect.objectContaining({ roles: ['user', 'agent'] }));
    expect(fetchEncryptedTranscriptMessagesPage).toHaveBeenCalledWith(expect.objectContaining({ beforeSeq: 2, roles: ['user', 'agent'] }));

    worker.stop();
  });

  it('logs retryable selected-transcript fetch failures through the shared server endpoint classifier', async () => {
    const fetchSessionById = vi.fn(async () => ({}));
    const fetchSessionsPage = vi.fn(async () => ({ sessions: [], nextCursor: null, hasNext: false }));
    const maintenanceError = Object.assign(new Error('planned maintenance'), {
      response: { status: 503 },
    });
    const fetchEncryptedTranscriptMessagesPage = vi.fn(async () => {
      throw maintenanceError;
    });
    const loggerDebug = vi.fn();
    const runMemoryHintsExecutionRun = vi.fn(async () => {
      throw new Error('summarizer should not run when transcript rows are unavailable');
    });

    vi.doMock('@/ui/logger', () => ({
      logger: { debug: loggerDebug },
    }));
    vi.doMock('@/session/transport/http/sessionsHttp', () => ({
      fetchSessionById,
      fetchSessionsPage,
    }));
    vi.doMock('@/session/replay/fetchEncryptedTranscriptMessages', () => ({
      fetchEncryptedTranscriptMessagesPage,
    }));
    vi.doMock('./hints/runMemoryHintsExecutionRun', () => ({
      runMemoryHintsExecutionRun,
    }));
    vi.doMock('@/session/systemRecords/memory/commitMemorySystemRecords', () => ({
      commitMemorySystemRecords: async () => {},
    }));

    const { resetServerEndpointFailureLogSamplingForTests } = await import('@/api/client/serverEndpointFailureLog');
    resetServerEndpointFailureLogSamplingForTests();
    const { writeMemorySettingsToDisk } = await import('@/settings/memorySettings');
    await writeMemorySettingsToDisk({
      v: 1,
      enabled: true,
      indexMode: 'hints',
      backfillPolicy: 'all_history',
      coveragePolicy: { type: 'full' },
      hints: {
        updateMode: 'continuous',
        idleDelayMs: 0,
        windowSizeMessages: 5,
        targetShardMessages: 10,
        maxShardChars: 12_000,
        maxSummaryChars: 500,
        maxKeywords: 5,
        maxEntities: 5,
        maxDecisions: 5,
        maxRunsPerHour: 999,
        maxShardsPerSession: 250,
        failureBackoffBaseMs: 0,
        failureBackoffMaxMs: 0,
      },
    });

    const { startMemoryWorker } = await import('./memoryWorker');

    const credentials: Credentials = { token: 't', encryption: { type: 'legacy', secret: new Uint8Array(32).fill(1) } };
    const worker = await startMemoryWorker({
      credentials,
      machineId: 'machine_1',
    });

    await worker.reloadSettings();
    await worker.ensureUpToDate('sess-maintenance');

    expect(fetchEncryptedTranscriptMessagesPage).toHaveBeenCalled();
    expect(runMemoryHintsExecutionRun).not.toHaveBeenCalled();
    expect(loggerDebug).toHaveBeenCalledWith(
      '[API] memory worker selected transcript rows temporarily unavailable; will retry or recover when the server is ready.',
      expect.objectContaining({
        classification: expect.objectContaining({
          retryable: true,
          statusCode: 503,
        }),
      }),
    );
    expect(loggerDebug.mock.calls.map((call) => call[0])).not.toContain(
      '[memoryWorker] Failed to fetch/decrypt selected transcript rows (best-effort)',
    );

    worker.stop();
  });

  it('continues background deep indexing for recently updated inactive sessions when backfill policy is new_only', async () => {
    vi.useFakeTimers();
    const argvBackup = process.argv.slice();
    try {
      const fetchSessionsPage = vi.fn(async ({ activeOnly }: { activeOnly?: boolean }) => ({
        sessions: activeOnly
          ? []
          : [
            {
              id: 'sess-1',
              createdAt: 1_000,
              updatedAt: 9_000,
              activeAt: 0,
            },
          ],
        nextCursor: null,
        hasNext: false,
      }));
      const fetchSessionById = vi.fn(async () => ({}));
      const fetchEncryptedTranscriptMessagesPage = vi.fn(async () => ({
        messages: [],
        hasMore: false,
        nextBeforeSeq: null,
        nextAfterSeq: null,
      }));

      vi.doMock('@/session/transport/http/sessionsHttp', () => ({
        fetchSessionsPage,
        fetchSessionById,
      }));
      vi.doMock('@/session/replay/fetchEncryptedTranscriptMessages', () => ({
        fetchEncryptedTranscriptMessagesPage,
      }));

      const { writeMemorySettingsToDisk } = await import('@/settings/memorySettings');
      await writeMemorySettingsToDisk({
        v: 1,
        enabled: true,
        indexMode: 'deep',
        backfillPolicy: 'new_only',
        worker: {
          tickIntervalMs: 500,
          inventoryRefreshIntervalMs: 5_000,
          maxSessionsPerTick: 1,
          sessionListPageLimit: 10,
        },
      });

      const rows = [
        { seq: 1, createdAtMs: 1_000, role: 'user' as const, content: { type: 'text', text: 'initial deep memory row' } },
      ];

      process.argv = ['node', 'happier', 'daemon', 'start-sync'];
      vi.doMock('@/configuration', async () => {
        const actual = await vi.importActual<typeof import('@/configuration')>('@/configuration');
        return {
          ...actual,
          configuration: {
            ...actual.configuration,
            isDaemonProcess: true,
          },
        };
      });
      const { startMemoryWorker } = await import('./memoryWorker');
      const credentials: Credentials = { token: 't', encryption: { type: 'legacy', secret: new Uint8Array(32).fill(1) } };
      const worker = await startMemoryWorker({
        credentials,
        machineId: 'machine_1',
        deps: {
          fetchDecryptedTranscriptPageAfterSeq: async ({ afterSeq }) => {
            const page = rows.filter((row) => row.seq > afterSeq);
            return { rows: page, hasMore: false, lastSeq: page.at(-1)?.seq ?? null };
          },
        },
      });

      await worker.reloadSettings();

      const { openSummaryShardIndexDb } = await import('./summaryShardIndexDb');
      const tier1Before = openSummaryShardIndexDb({ dbPath: worker.getTier1DbPath()! });
      tier1Before.markDeepIndexSuccess({ sessionId: 'sess-1', seqTo: 1, nowMs: 5_000 });
      expect(tier1Before.getSessionCursors({ sessionId: 'sess-1', nowMs: 5_000 }).lastDeepIndexedSeq).toBe(1);
      tier1Before.close();

      rows.push({
        seq: 2,
        createdAtMs: 2_000,
        role: 'user' as const,
        content: { type: 'text', text: 'inactive session follow-up should be indexed' },
      });

      await vi.advanceTimersByTimeAsync(6_500);
      expect(fetchSessionsPage).toHaveBeenCalled();

      const tier1After = openSummaryShardIndexDb({ dbPath: worker.getTier1DbPath()! });
      expect(tier1After.getSessionCursors({ sessionId: 'sess-1', nowMs: 15_000 }).lastDeepIndexedSeq).toBe(2);
      tier1After.close();

      expect(fetchSessionsPage).toHaveBeenCalledWith(expect.objectContaining({ activeOnly: false }));
      worker.stop();
    } finally {
      process.argv = argvBackup;
      vi.useRealTimers();
    }
  });
  it('backfills every session, archived ones too, one page per request, then reads only sessions whose head moves', async () => {
    vi.useFakeTimers();
    const argvBackup = process.argv.slice();
    try {
      type FakeSession = {
        id: string;
        seq: number;
        archived: boolean;
        metadata: Record<string, unknown>;
        rows: Array<{ seq: number; role: 'user' | 'agent'; text: string }>;
      };
      const sessions: FakeSession[] = [
        { id: 'sess-a', seq: 3, archived: false, metadata: { summary: { text: 'Alpha plan' }, flavor: 'claude' }, rows: [
          { seq: 1, role: 'user', text: 'alpha question about relays' },
          { seq: 2, role: 'agent', text: 'alpha answer about relays' },
        ] },
        { id: 'sess-b', seq: 1, archived: false, metadata: { name: 'Beta', flavor: 'codex' }, rows: [{ seq: 1, role: 'user', text: 'beta words' }] },
        { id: 'sess-c', seq: 2, archived: false, metadata: { path: '/work/gamma' }, rows: [
          { seq: 1, role: 'user', text: 'gamma first' },
          { seq: 2, role: 'agent', text: 'gamma second' },
        ] },
        { id: 'sess-d', seq: 1, archived: true, metadata: { name: 'Delta' }, rows: [{ seq: 1, role: 'user', text: 'archived zanahoria notes' }] },
      ];
      const record = (session: FakeSession) => ({
        id: session.id,
        seq: session.seq,
        createdAt: 1_000,
        updatedAt: 2_000,
        activeAt: 0,
        encryptionMode: 'plain',
        metadata: JSON.stringify(session.metadata),
        dataEncryptionKey: null,
      });
      const fetchSessionsPage = vi.fn(async ({ cursor, limit, archivedOnly }: { cursor?: string; limit?: number; archivedOnly?: boolean }) => {
        const listed = sessions.filter((session) => session.archived === Boolean(archivedOnly));
        const start = cursor ? Number(cursor) : 0;
        const end = start + (limit ?? 50);
        return {
          sessions: listed.slice(start, end).map(record),
          nextCursor: end < listed.length ? String(end) : null,
          hasNext: end < listed.length,
        };
      });
      const fetchSessionById = vi.fn(async ({ sessionId }: { sessionId: string }) => {
        const session = sessions.find((candidate) => candidate.id === sessionId);
        return session ? record(session) : null;
      });
      const fetchEncryptedTranscriptMessagesPage = vi.fn(async ({ sessionId, afterSeq, limit }: { sessionId: string; afterSeq?: number; limit: number; roles?: readonly string[] }) => {
        const after = (sessions.find((session) => session.id === sessionId)?.rows ?? []).filter((row) => row.seq > (afterSeq ?? 0));
        const page = after.slice(0, limit);
        return {
          messages: page.map((row) => ({
            id: `${sessionId}-${row.seq}`,
            seq: row.seq,
            createdAt: 1_000 + row.seq,
            messageRole: row.role,
            content: { t: 'plain', v: { role: row.role, content: { type: 'text', text: row.text } } },
          })),
          hasMore: after.length > page.length,
          nextBeforeSeq: null,
          nextAfterSeq: after.length > page.length ? page[page.length - 1]!.seq : null,
        };
      });

      // HTTP is the system boundary; the worker, cursors and index stay real.
      vi.doMock('@/session/transport/http/sessionsHttp', async (importOriginal) => ({
        ...(await importOriginal<typeof import('@/session/transport/http/sessionsHttp')>()),
        fetchSessionsPage,
        fetchSessionById,
      }));
      vi.doMock('@/session/replay/fetchEncryptedTranscriptMessages', () => ({ fetchEncryptedTranscriptMessagesPage }));
      process.argv = ['node', 'happier', 'daemon', 'start-sync'];
      vi.doMock('@/configuration', async () => {
        const actual = await vi.importActual<typeof import('@/configuration')>('@/configuration');
        return { ...actual, configuration: { ...actual.configuration, isDaemonProcess: true, memoryMaxTranscriptWindowMessages: 50 } };
      });

      const { writeMemorySettingsToDisk } = await import('@/settings/memorySettings');
      await writeMemorySettingsToDisk({
        v: 1,
        enabled: true,
        indexMode: 'deep',
        backfillPolicy: 'all_history',
        worker: { tickIntervalMs: 500, inventoryRefreshIntervalMs: 5_000, maxSessionsPerTick: 1, sessionListPageLimit: 2 },
      });
      const { startMemoryWorker } = await import('./memoryWorker');
      const worker = await startMemoryWorker({
        credentials: { token: 't', encryption: { type: 'legacy', secret: new Uint8Array(32).fill(1) } },
        machineId: 'machine_1',
      });
      const search = (query: string) =>
        worker.getDeepIndex()?.searchMessages({ query, scope: { type: 'global' }, limit: 20, offset: 0 }).hits ?? [];

      try {
        // Each tick also does real work (the index's own file), which on a busy machine outlasts the
        // simulated seconds: keep them running until it has caught up (`waitFor` advances the timers).
        const caughtUp = { timeout: 20_000, interval: 50 };
        await vi.advanceTimersByTimeAsync(16_000);
        await vi.waitFor(() => expect(worker.getDeepIndexCoverage()).toMatchObject({ backfillComplete: true, pendingSessionCount: 0 }), caughtUp);

        expect(search('zanahoria').map((hit) => hit.sessionId)).toEqual(['sess-d']);
        expect(search('gamma')).toHaveLength(2);
        expect(search('alpha')[0]?.session).toEqual({ title: 'Alpha plan', agent: 'claude' });
        expect(fetchEncryptedTranscriptMessagesPage.mock.calls.every(([args]) => args.roles?.join(',') === 'user,agent')).toBe(true);
        expect(worker.getDeepIndexCoverage()).toEqual({ messageCount: 6, sessionCount: 4, knownSessionCount: 4, pendingSessionCount: 0, backfillComplete: true });

        const transcriptCallsWhenCaughtUp = fetchEncryptedTranscriptMessagesPage.mock.calls.length;
        await vi.advanceTimersByTimeAsync(4_000);
        expect(fetchEncryptedTranscriptMessagesPage.mock.calls.length).toBe(transcriptCallsWhenCaughtUp);

        sessions[0]!.rows.push({ seq: 4, role: 'agent', text: 'alpha follow-up about rollback' });
        sessions[0]!.seq = 4;
        await vi.advanceTimersByTimeAsync(6_000);
        await vi.waitFor(() => expect(search('rollback').map((hit) => [hit.sessionId, hit.seq])).toEqual([['sess-a', 4]]), caughtUp);
        expect(fetchEncryptedTranscriptMessagesPage.mock.calls.length).toBe(transcriptCallsWhenCaughtUp + 1);
      } finally {
        worker.stop();
      }
    } finally {
      process.argv = argvBackup;
      vi.useRealTimers();
    }
  });
});
