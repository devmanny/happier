import { describe, expect, it, vi } from 'vitest';

import { createClaudeUnifiedInputArbiter } from './createClaudeUnifiedInputArbiter';
import { createClaudeUnifiedInFlightSteerEvaluator } from './createClaudeUnifiedInFlightSteerEvaluator';
import { createClaudeUnifiedPromptInjector } from './createClaudeUnifiedPromptInjector';
import { runTerminalPromptSubmission, resolveTerminalPromptSubmissionFailureReason } from '@/integrations/terminalHost/promptSubmitVerification';

describe('createClaudeUnifiedInputArbiter', () => {
  it.each(['accepted', 'retired'] as const)('releases a waiting terminal submission when its canonical delivery is %s', async settledState => {
    let state: 'pending' | 'accepted' | 'retired' = 'pending';
    const acceptedTexts: string[] = [];
    const failures: unknown[] = [];
    let enterCount = 0;
    const lifetime = new AbortController();
    const injector = createClaudeUnifiedPromptInjector({
      // External terminal boundary; keep the arbiter, injector and submission owner real.
      inputInjection: {
        hostKind: 'tmux',
        injectUserPrompt: async input => {
          const result = await runTerminalPromptSubmission({
            promptText: input.text,
            signal: lifetime.signal,
            resolveDeliveryState: input.resolveDeliveryState,
            verifyStagedBeforeSubmit: async () => false,
            submitEnter: async () => { enterCount += 1; return 'success'; },
            wait: async () => { state = settledState; },
          });
          return result.success
            ? { status: 'injected', at: Date.now(), bytesWritten: input.text.length }
            : { status: 'failed', reason: resolveTerminalPromptSubmissionFailureReason(result.reason), phase: result.phase, duplicateRisk: result.duplicateRisk, recoverable: true };
        },
      },
    });
    const arbiter = createClaudeUnifiedInputArbiter({
      quietPeriodMs: 0,
      injectPrompt: injector.injectPrompt,
      resolvePromptDeliveryState: () => state,
      onPromptAccepted: async batch => { acceptedTexts.push(batch.message); },
      onInjectionFailure: failure => { failures.push(failure); },
    });
    try {
      arbiter.observeLifecycle({ type: 'turn_state', state: 'idle' });
      arbiter.observeLifecycle({ type: 'output' });
      await arbiter.enqueueUiMessage({
        message: 'manually settled prompt', origin: { kind: 'ui_pending' }, userMessageLocalIds: ['waiting-row'],
      });
      await arbiter.drainWhenSafe();
      expect(enterCount).toBe(0);
      expect(acceptedTexts).toEqual(settledState === 'accepted' ? ['manually settled prompt'] : []);
      expect(failures).toEqual([]);
      expect(arbiter.snapshot().queuedCount).toBe(0);
      expect(arbiter.snapshot().headInputState).toBe(settledState === 'accepted' ? 'submitted' : null);
    } finally {
      lifetime.abort();
      await arbiter.dispose();
    }
  });

  it.each(['steer', 'send'] as const)('steers a live generating terminal even when recorded turn state says idle (action=%s)', async (pendingProviderAction) => {
    const wiring = createClaudeUnifiedInFlightSteerEvaluator({
      hostAdapter: {
        captureInputState: async () => ({
          stable: true,
          currentInput: '● Reading files\n✶ Forging… (42s · esc to interrupt)',
          observedAt: 10_000,
        }),
      },
      handle: {
        kind: 'tmux', sessionName: 'recorded-idle-live-turn', paneId: '%1',
        attachMetadata: {
          attachStrategy: 'terminal_host', topology: 'shared', locality: 'same_machine', liveProbe: 'required',
        },
      },
      telemetry: { emit: () => {} },
    });
    const injectPrompt = vi.fn(async (batch: Readonly<{ message: string }>) => ({
      status: 'injected' as const, at: 10_000, bytesWritten: batch.message.length,
    }));
    const onProviderAcceptancePending = vi.fn();
    const interruptActiveTurn = vi.fn(async () => {});
    const arbiter = createClaudeUnifiedInputArbiter({
      quietPeriodMs: 0,
      injectPrompt,
      evaluateInFlightSteer: wiring.evaluateInFlightSteer,
      isCanonicalTurnActive: () => false,
      onProviderAcceptancePending,
      interruptActiveTurn,
    });
    try {
      arbiter.observeLifecycle({ type: 'turn_state', state: 'idle' });
      arbiter.observeLifecycle({ type: 'output' });
      await arbiter.enqueueUiMessage({
        message: 'continue without interruption', origin: { kind: 'ui_pending' },
        pendingProviderAction,
        pendingRequestedAction: { v: 1, kind: 'steer_now' },
        userMessageLocalIds: ['recorded-idle-steer'],
      });
      await arbiter.drainWhenSafe();
      expect(injectPrompt).toHaveBeenCalledWith(expect.objectContaining({
        userMessageLocalIds: ['recorded-idle-steer'],
      }), expect.objectContaining({ inFlightSteer: true }));
      expect(onProviderAcceptancePending).toHaveBeenCalledWith(expect.anything(), expect.objectContaining({
        acceptedAs: 'in_flight_steer',
      }), expect.any(Number));
      expect(interruptActiveTurn).not.toHaveBeenCalled();
    } finally {
      await arbiter.dispose();
      wiring.dispose();
    }
  });
  it('fills Claude native steer queue without waiting for prior steer consumption', async () => {
    const injectedTexts: string[] = [];
    const acceptedTexts: string[] = [];
    const arbiter = createClaudeUnifiedInputArbiter({
      quietPeriodMs: 0,
      evaluateInFlightSteer: vi.fn(async () => ({ steer: true as const })),
      onPromptAccepted: vi.fn(async (batch) => {
        acceptedTexts.push(batch.message);
      }),
      injectPrompt: vi.fn(async (batch) => {
        injectedTexts.push(batch.message);
        return {
          status: 'injected' as const,
          at: 10_000,
          bytesWritten: batch.message.length,
          inFlightSteer: true,
        };
      }),
    });
    arbiter.observeLifecycle({ type: 'turn_state', state: 'running', observedAtMs: 10_000 });

    const first = {
      message: 'first steer',
      origin: { kind: 'ui_pending' as const },
      pendingProviderAction: 'steer' as const,
      userMessageLocalIds: ['first-steer'],
    };
    const second = { ...first, message: 'second steer', userMessageLocalIds: ['second-steer'] };
    const third = { ...first, message: 'third steer', userMessageLocalIds: ['third-steer'] };

    await arbiter.enqueueUiMessage(first);
    await arbiter.drainWhenSafe();
    await arbiter.observePromptCustodyByTerminal(first);
    await arbiter.enqueueUiMessage(second);
    await arbiter.enqueueUiMessage(third);
    await arbiter.drainWhenSafe();

    expect(injectedTexts).toEqual(['first steer', 'second steer', 'third steer']);
    expect(arbiter.snapshot()).toMatchObject({
      queuedCount: 2,
      terminalCustodyCount: 1,
      providerAcceptancePendingCount: 0,
    });
    await expect(arbiter.confirmPromptAcceptedByProviderIf((batch) => batch === first)).resolves.toBe(true);
    await expect(arbiter.confirmPromptAcceptedByProviderIf((batch) => batch === second)).resolves.toBe(true);
    await expect(arbiter.confirmPromptAcceptedByProviderIf((batch) => batch === third)).resolves.toBe(true);
    expect(acceptedTexts).toEqual(['first steer', 'second steer', 'third steer']);

    await arbiter.dispose();
  });

  it('retains every submitted steer when the active terminal fails before consumption', async () => {
    const first = { message: 'failure first', origin: { kind: 'ui_pending' as const }, pendingProviderAction: 'steer' as const };
    const second = { ...first, message: 'failure second' };
    const third = { ...first, message: 'failure third' };
    const failures: string[] = [];
    const arbiter = createClaudeUnifiedInputArbiter({
      quietPeriodMs: 0,
      evaluateInFlightSteer: vi.fn(async () => ({ steer: true as const })),
      injectPrompt: vi.fn(async (batch) => ({
        status: 'injected' as const,
        at: 10_000,
        bytesWritten: batch.message.length,
        inFlightSteer: true,
      })),
      onInjectionFailure: vi.fn(async ({ batch }) => {
        failures.push(batch.message);
        return { action: 'surfaced_runtime_issue' as const };
      }),
    });
    arbiter.observeLifecycle({ type: 'turn_state', state: 'running', observedAtMs: 10_000 });
    await arbiter.enqueueUiMessage(first);
    await arbiter.drainWhenSafe();
    await arbiter.observePromptCustodyByTerminal(first);
    await arbiter.enqueueUiMessage(second);
    await arbiter.enqueueUiMessage(third);
    await arbiter.drainWhenSafe();

    await expect(arbiter.observePendingProviderAcceptanceTerminalFailure()).resolves.toBe(true);
    expect(failures).toEqual(['failure second', 'failure third']);
    expect(arbiter.snapshot()).toMatchObject({ terminalCustodyCount: 3, queuedCount: 0 });
    await arbiter.dispose();
  });

  it('settles an injected goal control without opening or awaiting a provider turn', async () => {
    const injectPrompt = vi.fn(async (batch: Readonly<{ message: string }>) => ({
      status: 'injected' as const,
      at: 10_000,
      bytesWritten: batch.message.length,
    }));
    const onProviderAcceptancePending = vi.fn();
    const onPromptInjected = vi.fn();
    const onPromptAccepted = vi.fn();
    const arbiter = createClaudeUnifiedInputArbiter({
      quietPeriodMs: 0,
      injectPrompt,
      onProviderAcceptancePending,
      onPromptInjected,
      onPromptAccepted,
    });
    arbiter.observeLifecycle({ type: 'turn_state', state: 'idle', observedAtMs: 10_000 });
    arbiter.observeLifecycle({ type: 'output', observedAtMs: 10_000 });

    await arbiter.enqueueUiMessage({
      message: '/goal clear',
      origin: { kind: 'goal_control' },
    });
    await arbiter.drainWhenSafe();

    expect(injectPrompt).toHaveBeenCalledOnce();
    expect(onProviderAcceptancePending).not.toHaveBeenCalled();
    expect(onPromptInjected).not.toHaveBeenCalled();
    expect(onPromptAccepted).not.toHaveBeenCalled();
    expect(arbiter.snapshot()).toMatchObject({
      queuedCount: 0,
      providerAcceptancePendingCount: 0,
      terminalCustodyCount: 0,
      headInputState: 'submitted',
    });

    await arbiter.enqueueUiMessage({
      message: 'the next real prompt',
      origin: { kind: 'ui_pending' },
      userMessageLocalIds: ['next-real-prompt'],
    });
    await arbiter.drainWhenSafe();

    expect(injectPrompt).toHaveBeenCalledTimes(2);
    expect(onProviderAcceptancePending).toHaveBeenCalledOnce();
    expect(onProviderAcceptancePending).toHaveBeenCalledWith(
      expect.objectContaining({ userMessageLocalIds: ['next-real-prompt'] }),
      expect.objectContaining({ acceptedAs: 'new_turn' }),
      10_000,
    );
    expect(onPromptInjected).toHaveBeenCalledOnce();
    expect(onPromptAccepted).not.toHaveBeenCalled();
    expect(arbiter.snapshot()).toMatchObject({
      queuedCount: 1,
      providerAcceptancePendingCount: 1,
      terminalCustodyCount: 0,
      headInputState: 'awaiting_provider_acceptance',
    });

    await arbiter.dispose();
  });

  it('fails closed when prompt-only acceptance matches multiple terminal-custody rows', async () => {
    const acceptedLocalIds: string[] = [];
    const arbiter = createClaudeUnifiedInputArbiter({
      quietPeriodMs: 0,
      evaluateInFlightSteer: vi.fn(async () => ({ steer: true as const })),
      injectPrompt: vi.fn(async (batch) => ({
        status: 'injected' as const,
        at: 10_000,
        bytesWritten: batch.message.length,
        inFlightSteer: true,
      })),
      onPromptAccepted: (batch) => {
        acceptedLocalIds.push(...(batch.userMessageLocalIds ?? []));
      },
    });
    arbiter.observeLifecycle({ type: 'turn_state', state: 'running', observedAtMs: 10_000 });

    const first = {
      message: 'identical accepted steer',
      origin: { kind: 'ui_pending' as const },
      pendingProviderAction: 'steer' as const,
      userMessageLocalIds: ['first-local'],
    };
    const second = {
      ...first,
      userMessageLocalIds: ['second-local'],
    };
    await arbiter.enqueueUiMessage(first);
    await arbiter.drainWhenSafe();
    await arbiter.observePromptCustodyByTerminal(first);
    await arbiter.enqueueUiMessage(second);
    await arbiter.drainWhenSafe();
    await arbiter.observePromptCustodyByTerminal(second);

    await expect(arbiter.confirmPromptAcceptedByProviderIf(
      (batch) => batch.message === 'identical accepted steer',
    )).resolves.toBe(false);
    expect(acceptedLocalIds).toEqual([]);
    expect(arbiter.snapshot()).toMatchObject({ terminalCustodyCount: 2 });

    await arbiter.dispose();
  });

  it('closes the pump snapshot-to-wait race with the arbiter state version', async () => {
    const arbiter = createClaudeUnifiedInputArbiter({
      quietPeriodMs: 0,
      injectPrompt: vi.fn(async (batch: Readonly<{ message: string }>) => ({
        status: 'injected' as const,
        at: 10_000,
        bytesWritten: batch.message.length,
      })),
    });
    arbiter.observeLifecycle({ type: 'turn_state', state: 'idle', observedAtMs: 10_000 });
    arbiter.observeLifecycle({ type: 'output', observedAtMs: 10_000 });
    await arbiter.enqueueUiMessage({
      message: 'exact pending prompt',
      origin: { kind: 'ui_pending' },
      userMessageLocalIds: ['pending-local'],
    });
    await arbiter.drainWhenSafe();
    const pausedSnapshot = arbiter.snapshot();

    await arbiter.confirmPromptAcceptedByProviderIf(
      (batch) => batch.userMessageLocalIds?.includes('pending-local') === true,
    );

    await expect(arbiter.waitForPendingQueuePumpStateChange({
      afterVersion: pausedSnapshot.pendingQueuePumpStateVersion,
      abortSignal: new AbortController().signal,
    })).resolves.toBe(true);
  });

  it('keeps newer running lifecycle truth when provider acceptance settles the submitted batch', async () => {
    let nowMs = 10_000;
    const injectPrompt = vi.fn(async (batch: Readonly<{ message: string }>, options?: Readonly<{ inFlightSteer?: boolean }>) => ({
      status: 'injected' as const,
      at: nowMs,
      bytesWritten: batch.message.length,
      ...(options?.inFlightSteer ? { inFlightSteer: true } : {}),
    }));
    const evaluateInFlightSteer = vi.fn(async () => ({ steer: true as const }));
    const onInjectionFailure = vi.fn();
    const arbiter = createClaudeUnifiedInputArbiter({
      nowMs: () => nowMs,
      quietPeriodMs: 0,
      injectPrompt,
      evaluateInFlightSteer,
      onInjectionFailure,
    });

    arbiter.observeLifecycle({ type: 'turn_state', state: 'idle', observedAtMs: nowMs });
    arbiter.observeLifecycle({ type: 'output', observedAtMs: nowMs });
    await arbiter.enqueueUiMessage({
      message: 'start the provider turn',
      origin: { kind: 'ui_pending' },
      userMessageLocalIds: ['start-local'],
    });
    await arbiter.drainWhenSafe();

    arbiter.observeLifecycle({ type: 'turn_state', state: 'running', observedAtMs: ++nowMs });
    await expect(arbiter.confirmPromptAcceptedByProviderIf(
      (batch) => batch.userMessageLocalIds?.includes('start-local') === true,
    )).resolves.toBe(true);

    expect(arbiter.snapshot().turnState).toBe('running');

    await arbiter.enqueueUiMessage({
      message: 'steer the active provider turn',
      origin: { kind: 'ui_pending' },
      pendingProviderAction: 'steer',
      userMessageLocalIds: ['steer-local'],
    });
    await arbiter.drainWhenSafe();

    expect(evaluateInFlightSteer).toHaveBeenCalledTimes(1);
    expect(injectPrompt).toHaveBeenLastCalledWith(
      expect.objectContaining({ pendingProviderAction: 'steer' }),
      expect.objectContaining({ inFlightSteer: true }),
    );
    expect(onInjectionFailure).not.toHaveBeenCalled();
  });

  it.each([
    ['mid-turn steer', 'running', 'steer', '/mcp'],
    ['idle new turn', 'idle', 'send', '/mcp'],
  ] as const)('refuses a panel-only slash command before writing it (%s) and keeps delivering later input', async (_label, turnState, pendingProviderAction, panelMessage) => {
    // Claude Code 2.1.322 opens `/mcp` as an interactive panel, even mid-turn, and writes no
    // transcript row on open, Esc or the next prompt (incident cmw9m36zc, 11 nov 2026), so its
    // delivery could never be accepted and every later row waited behind it.
    const injectedTexts: string[] = [];
    const onInjectionFailure = vi.fn(async () => ({ action: 'claimed_pending_delivery' as const }));
    const arbiter = createClaudeUnifiedInputArbiter({
      nowMs: () => 10_000,
      quietPeriodMs: 0,
      injectPrompt: vi.fn(async (batch) => {
        injectedTexts.push(batch.message);
        return { status: 'injected' as const, at: 10_000, bytesWritten: batch.message.length };
      }),
      evaluateInFlightSteer: async () => ({ steer: true, turnLikelyEnded: false }),
      resolvePromptDeliveryState: (batch) => (injectedTexts.includes(batch.message) ? 'accepted' : 'pending'),
      onInjectionFailure,
    });

    arbiter.observeLifecycle({ type: 'turn_state', state: turnState, observedAtMs: 10_000 });
    arbiter.observeLifecycle({ type: 'output', observedAtMs: 10_000 });
    await arbiter.enqueueUiMessage({
      message: panelMessage, origin: { kind: 'ui_pending' }, userMessageLocalIds: ['panel-row'], pendingProviderAction,
    });
    await arbiter.enqueueUiMessage({
      message: 'later prompt', origin: { kind: 'ui_pending' }, userMessageLocalIds: ['later-row'], pendingProviderAction,
    });
    await arbiter.drainWhenSafe();

    expect(onInjectionFailure).toHaveBeenCalledTimes(1);
    expect(onInjectionFailure).toHaveBeenCalledWith(expect.objectContaining({
      failureState: 'failed_terminal',
      batch: expect.objectContaining({ userMessageLocalIds: ['panel-row'] }),
      result: expect.objectContaining({ reason: 'unsupported_command', phase: 'before_write', duplicateRisk: 'none' }),
    }));
    expect(injectedTexts).toEqual(['later prompt']);

    await arbiter.dispose();
  });

  it('keeps an ambiguous after-enter attempt available for later exact provider acceptance', async () => {
    const acceptedLocalIds: string[] = [];
    const onInjectionFailure = vi.fn(async () => ({ action: 'claimed_pending_delivery' as const }));
    const arbiter = createClaudeUnifiedInputArbiter({
      nowMs: () => 10_000,
      quietPeriodMs: 0,
      injectPrompt: vi.fn(async () => ({
        status: 'failed' as const,
        reason: 'verification_failed' as const,
        phase: 'after_enter_unknown' as const,
        duplicateRisk: 'possible' as const,
        recoverable: true,
      })),
      onInjectionFailure,
      onPromptAccepted: (batch) => {
        acceptedLocalIds.push(...(batch.userMessageLocalIds ?? []));
      },
    });

    arbiter.observeLifecycle({ type: 'turn_state', state: 'idle', observedAtMs: 10_000 });
    arbiter.observeLifecycle({ type: 'output', observedAtMs: 10_000 });
    await arbiter.enqueueUiMessage({
      message: 'prompt accepted just after terminal verification became ambiguous',
      origin: { kind: 'ui_pending' },
      userMessageLocalIds: ['late-exact-local'],
    });
    await arbiter.drainWhenSafe();

    expect(onInjectionFailure).toHaveBeenCalledWith(expect.objectContaining({
      failureState: 'failed_ambiguous',
    }));
    expect(arbiter.snapshot()).toMatchObject({
      queuedCount: 0,
      terminalCustodyCount: 1,
      pendingInjectionCount: 0,
    });

    await expect(arbiter.confirmPromptAcceptedByProviderIf(
      (batch) => batch.userMessageLocalIds?.includes('late-exact-local') === true,
    )).resolves.toBe(true);
    expect(acceptedLocalIds).toEqual(['late-exact-local']);
    expect(arbiter.snapshot()).toMatchObject({
      queuedCount: 0,
      terminalCustodyCount: 0,
    });

    await arbiter.dispose();
  });

  it('moves a prompt into non-blocking terminal custody when Enter was never attempted', async () => {
    const onProviderAcceptancePending = vi.fn();
    const onInjectionFailure = vi.fn(async () => ({ action: 'claimed_pending_delivery' as const }));
    const arbiter = createClaudeUnifiedInputArbiter({
      nowMs: () => 10_000,
      quietPeriodMs: 0,
      injectPrompt: vi.fn(async () => ({
        status: 'failed' as const,
        reason: 'timeout' as const,
        phase: 'after_write_before_enter' as const,
        duplicateRisk: 'possible' as const,
        recoverable: true,
      })),
      onProviderAcceptancePending,
      onInjectionFailure,
    });

    arbiter.observeLifecycle({ type: 'turn_state', state: 'idle', observedAtMs: 10_000 });
    arbiter.observeLifecycle({ type: 'output', observedAtMs: 10_000 });
    await arbiter.enqueueUiMessage({
      message: 'prompt accepted after terminal verification timed out',
      origin: { kind: 'ui_pending' },
      userMessageLocalIds: ['after-write-local'],
    });
    await arbiter.drainWhenSafe();

    expect(onProviderAcceptancePending).toHaveBeenCalledOnce();
    expect(onProviderAcceptancePending).toHaveBeenCalledWith(
      expect.objectContaining({ userMessageLocalIds: ['after-write-local'] }),
      expect.objectContaining({ acceptedAs: 'new_turn' }),
      10_000,
    );
    expect(onInjectionFailure).toHaveBeenCalledWith(expect.objectContaining({
      failureState: 'failed_ambiguous',
      result: expect.objectContaining({
        phase: 'after_write_before_enter',
      }),
    }));
    expect(arbiter.snapshot()).toMatchObject({
      queuedCount: 0,
      pendingInjectionCount: 0,
      providerAcceptancePendingCount: 0,
      terminalCustodyCount: 1,
      headInputState: 'terminal_custody',
    });

    await arbiter.dispose();
  });

  it('retires exact terminal custody after the canonical Pending row is discarded', async () => {
    let deliveryState: 'pending' | 'accepted' | 'retired' = 'pending';
    const arbiter = createClaudeUnifiedInputArbiter({
      nowMs: () => 10_000,
      quietPeriodMs: 0,
      injectPrompt: vi.fn()
        .mockResolvedValueOnce({
          status: 'failed' as const,
          reason: 'timeout' as const,
          phase: 'after_write_before_enter' as const,
          duplicateRisk: 'possible' as const,
          recoverable: true,
        })
        .mockResolvedValueOnce({
          status: 'injected' as const,
          at: 10_001,
          bytesWritten: 11,
        }),
      onInjectionFailure: vi.fn(async () => ({ action: 'claimed_pending_delivery' as const })),
      resolvePromptDeliveryState: batch => batch.userMessageLocalIds?.includes('discarded-local') ? deliveryState : 'pending',
    });

    arbiter.observeLifecycle({ type: 'turn_state', state: 'idle', observedAtMs: 10_000 });
    arbiter.observeLifecycle({ type: 'output', observedAtMs: 10_000 });
    await arbiter.enqueueUiMessage({
      message: 'old prompt',
      origin: { kind: 'ui_pending' },
      userMessageLocalIds: ['discarded-local'],
    });
    await arbiter.drainWhenSafe();
    expect(arbiter.snapshot().terminalCustodyCount).toBe(1);

    deliveryState = 'retired';
    await arbiter.enqueueUiMessage({
      message: 'new prompt',
      origin: { kind: 'ui_pending' },
      userMessageLocalIds: ['new-local'],
    });
    await arbiter.drainWhenSafe();

    expect(arbiter.snapshot()).toMatchObject({
      terminalCustodyCount: 0,
      providerAcceptancePendingCount: 1,
    });

    await arbiter.dispose();
  });

  it('releases a submitted queue head once its canonical Pending row is retired', async () => {
    // Live incident 2026-09-18 (session cmtyf86rp1a1ttm237czmr4ts): provider acceptance is
    // correlated by prompt text, which a provider may re-render across the terminal round-trip.
    // Canonical Pending retirement is the authoritative "this row is done" signal; without
    // consuming it at the queue head the arbiter keeps provider-acceptance backpressure forever
    // and every later Pending row starves.
    let deliveryState: 'pending' | 'accepted' | 'retired' = 'pending';
    const arbiter = createClaudeUnifiedInputArbiter({
      nowMs: () => 10_000,
      quietPeriodMs: 0,
      injectPrompt: vi.fn(async () => ({
        status: 'injected' as const,
        at: 10_001,
        bytesWritten: 12,
      })),
      resolvePromptDeliveryState: () => deliveryState,
    });

    arbiter.observeLifecycle({ type: 'turn_state', state: 'idle', observedAtMs: 10_000 });
    arbiter.observeLifecycle({ type: 'output', observedAtMs: 10_000 });
    await arbiter.enqueueUiMessage({
      message: 'delivered but never text-correlated',
      origin: { kind: 'ui_pending' },
      userMessageLocalIds: ['stuck-local'],
    });
    await arbiter.drainWhenSafe();
    expect(arbiter.snapshot()).toMatchObject({
      queuedCount: 1,
      providerAcceptancePendingCount: 1,
    });

    const backpressuredVersion = arbiter.snapshot().pendingQueuePumpStateVersion;
    deliveryState = 'retired';
    await arbiter.drainWhenSafe();

    expect(arbiter.snapshot()).toMatchObject({
      queuedCount: 0,
      providerAcceptancePendingCount: 0,
      terminalCustodyCount: 0,
    });
    // The pending-queue pump parks on this version until the backpressure state changes.
    expect(arbiter.snapshot().pendingQueuePumpStateVersion).not.toBe(backpressuredVersion);

    await arbiter.dispose();
  });

  it('keeps a submitted prompt available for late acceptance after terminal observation is lost', async () => {
    const acceptedLocalIds: string[] = [];
    const onInjectionFailure = vi.fn(async () => ({ action: 'claimed_pending_delivery' as const }));
    const arbiter = createClaudeUnifiedInputArbiter({
      nowMs: () => 10_000,
      quietPeriodMs: 0,
      injectPrompt: vi.fn(async () => ({
        status: 'injected' as const,
        at: 10_000,
        bytesWritten: 25,
      })),
      onInjectionFailure,
      onPromptAccepted: (batch) => {
        acceptedLocalIds.push(...(batch.userMessageLocalIds ?? []));
      },
    });

    arbiter.observeLifecycle({ type: 'turn_state', state: 'idle', observedAtMs: 10_000 });
    arbiter.observeLifecycle({ type: 'output', observedAtMs: 10_000 });
    await arbiter.enqueueUiMessage({
      message: 'submitted before terminal observation was lost',
      origin: { kind: 'ui_pending' },
      userMessageLocalIds: ['late-after-terminal-loss'],
    });
    await arbiter.drainWhenSafe();

    await expect(arbiter.observePendingProviderAcceptanceTerminalFailure()).resolves.toBe(true);
    expect(onInjectionFailure).toHaveBeenCalledWith(expect.objectContaining({
      failureState: 'failed_ambiguous',
    }));
    expect(arbiter.snapshot()).toMatchObject({
      queuedCount: 0,
      terminalCustodyCount: 1,
      pendingInjectionCount: 0,
    });

    await expect(arbiter.confirmPromptAcceptedByProviderIf(
      (batch) => batch.userMessageLocalIds?.includes('late-after-terminal-loss') === true,
    )).resolves.toBe(true);
    expect(acceptedLocalIds).toEqual(['late-after-terminal-loss']);
    expect(arbiter.snapshot().terminalCustodyCount).toBe(0);

    await arbiter.dispose();
  });

  it.each(['during', 'after'] as const)(
    'stops holding later prompts once the turn a submitted prompt started ends without exact evidence (turn started %s injection)',
    async (turnStart) => {
      // Veta session cmwgooqdw70e1qh01cv3p73v5, 7–8 Dec 2026: Claude answered a prompt whose text it
      // recorded differently, so exact evidence never came; the head held every later row for 16 h.
      const failures: Array<Readonly<{ localIds: readonly string[]; failureState: string }>> = [];
      const injected: string[] = [];
      const acceptedLocalIds: string[] = [];
      let arbiter: ReturnType<typeof createClaudeUnifiedInputArbiter> | null = null;
      arbiter = createClaudeUnifiedInputArbiter({
        nowMs: () => 10_000,
        quietPeriodMs: 0,
        injectPrompt: vi.fn(async (batch: Readonly<{ message: string }>) => {
          injected.push(batch.message);
          // Claude's UserPromptSubmit opens the turn while the injector still verifies the composer.
          if (turnStart === 'during' && injected.length === 1) {
            arbiter?.observeLifecycle({ type: 'turn_state', state: 'running', observedAtMs: 10_000 });
          }
          return { status: 'injected' as const, at: 10_000, bytesWritten: batch.message.length };
        }),
        onInjectionFailure: vi.fn(async ({ batch, failureState }) => {
          failures.push({ localIds: batch.userMessageLocalIds ?? [], failureState });
          return { action: 'surfaced_runtime_issue' as const };
        }),
        onPromptAccepted: (batch) => {
          acceptedLocalIds.push(...(batch.userMessageLocalIds ?? []));
        },
      });

      arbiter.observeLifecycle({ type: 'turn_state', state: 'idle', observedAtMs: 10_000 });
      arbiter.observeLifecycle({ type: 'output', observedAtMs: 10_000 });
      await arbiter.enqueueUiMessage({
        message: 'report Claude records differently',
        origin: { kind: 'ui_pending' },
        userMessageLocalIds: ['uncorrelated'],
      });
      await arbiter.drainWhenSafe();
      if (turnStart === 'after') {
        // A turn end before this prompt opened a turn says nothing about it.
        arbiter.observeLifecycle({ type: 'turn_state', state: 'idle', observedAtMs: 10_000 });
        await arbiter.drainWhenSafe();
        expect(failures).toEqual([]);
        expect(arbiter.snapshot().providerAcceptancePendingCount).toBe(1);
        arbiter.observeLifecycle({ type: 'turn_state', state: 'running', observedAtMs: 10_000 });
      }
      const backpressuredVersion = arbiter.snapshot().pendingQueuePumpStateVersion;
      arbiter.observeLifecycle({ type: 'turn_state', state: 'finalizing', observedAtMs: 10_000 });
      arbiter.observeLifecycle({ type: 'turn_state', state: 'idle', observedAtMs: 10_000 });

      await vi.waitFor(() => {
        expect(failures).toEqual([{ localIds: ['uncorrelated'], failureState: 'failed_ambiguous' }]);
      });
      expect(arbiter.snapshot()).toMatchObject({
        queuedCount: 0,
        providerAcceptancePendingCount: 0,
        terminalCustodyCount: 1,
      });
      // The pending-queue pump parks on this version until the backpressure state changes.
      expect(arbiter.snapshot().pendingQueuePumpStateVersion).not.toBe(backpressuredVersion);

      await arbiter.enqueueUiMessage({
        message: 'the next row',
        origin: { kind: 'ui_pending' },
        userMessageLocalIds: ['next-row'],
      });
      await arbiter.drainWhenSafe();
      expect(injected).toEqual(['report Claude records differently', 'the next row']);

      // Exact evidence that arrives late still settles the row as delivered.
      await expect(arbiter.confirmPromptAcceptedByProviderIf(
        (batch) => batch.userMessageLocalIds?.includes('uncorrelated') === true,
      )).resolves.toBe(true);
      expect(acceptedLocalIds).toEqual(['uncorrelated']);

      await arbiter.dispose();
    },
  );

  it('keeps an ordinary submitted prompt awaiting exact acceptance across compaction completion', async () => {
    const acceptedLocalIds: string[] = [];
    const injectPrompt = vi.fn(async (batch: Readonly<{ message: string }>) => ({
      status: 'injected' as const,
      at: 10_000,
      bytesWritten: batch.message.length,
    }));
    const arbiter = createClaudeUnifiedInputArbiter({
      nowMs: () => 10_000,
      quietPeriodMs: 0,
      injectPrompt,
      onPromptAccepted: (batch) => {
        acceptedLocalIds.push(...(batch.userMessageLocalIds ?? []));
      },
    });

    arbiter.observeLifecycle({ type: 'turn_state', state: 'idle', observedAtMs: 10_000 });
    arbiter.observeLifecycle({ type: 'output', observedAtMs: 10_000 });
    await arbiter.enqueueUiMessage({
      message: 'ordinary prompt queued while Claude compacts',
      origin: { kind: 'ui_pending' },
      userMessageLocalIds: ['pending-through-compaction'],
    });
    await arbiter.drainWhenSafe();

    arbiter.observeLifecycle({ type: 'compaction', phase: 'completed', observedAtMs: 10_001 });
    arbiter.observeLifecycle({ type: 'turn_state', state: 'idle', observedAtMs: 10_001 });
    await arbiter.drainWhenSafe();

    expect(injectPrompt).toHaveBeenCalledTimes(1);
    await expect(arbiter.confirmPromptAcceptedByProviderIf(
      (batch) => batch.userMessageLocalIds?.includes('pending-through-compaction') === true,
    )).resolves.toBe(true);
    expect(acceptedLocalIds).toEqual(['pending-through-compaction']);

    await arbiter.dispose();
  });

  it('claims interrupt-and-run only for the exact native queued custody head while its turn is live', async () => {
    const arbiter = createClaudeUnifiedInputArbiter({
      nowMs: () => 10_000,
      quietPeriodMs: 0,
      injectPrompt: vi.fn(async (batch: Readonly<{ message: string }>) => ({
        status: 'injected' as const,
        at: 10_000,
        bytesWritten: batch.message.length,
        inFlightSteer: true,
      })),
      evaluateInFlightSteer: vi.fn(async () => ({ steer: true as const })),
    });

    arbiter.observeLifecycle({ type: 'turn_state', state: 'running', observedAtMs: 10_000 });
    arbiter.observeLifecycle({ type: 'output', observedAtMs: 10_000 });
    const head = {
      message: 'queued head',
      origin: { kind: 'ui_pending' as const },
      pendingProviderAction: 'steer' as const,
      userMessageLocalIds: ['head-local'],
    };
    await arbiter.enqueueUiMessage(head);
    await arbiter.drainWhenSafe();
    await expect(arbiter.observePromptCustodyByTerminal(head)).resolves.toBe(true);

    expect(arbiter.readPendingInputInterruptAndRunLocalId()).toBe('head-local');
    expect(arbiter.claimPendingInputInterruptAndRun('wrong-local')).toBe(false);
    expect(arbiter.claimPendingInputInterruptAndRun('head-local')).toBe(true);
    expect(arbiter.claimPendingInputInterruptAndRun('head-local')).toBe(false);

    await expect(arbiter.confirmPromptAcceptedByProviderIf(
      (batch) => batch.userMessageLocalIds?.includes('head-local') === true,
    )).resolves.toBe(true);
    expect(arbiter.snapshot().terminalCustodyCount).toBe(0);
  });

  it('does not expose interrupt-and-run for non-head, non-singleton, accepted, or ended-turn custody', async () => {
    const arbiter = createClaudeUnifiedInputArbiter({
      nowMs: () => 10_000,
      quietPeriodMs: 0,
      injectPrompt: vi.fn(async (batch: Readonly<{ message: string }>) => ({
        status: 'injected' as const,
        at: 10_000,
        bytesWritten: batch.message.length,
        inFlightSteer: true,
      })),
      evaluateInFlightSteer: vi.fn(async () => ({ steer: true as const })),
    });

    arbiter.observeLifecycle({ type: 'turn_state', state: 'running', observedAtMs: 10_000 });
    arbiter.observeLifecycle({ type: 'output', observedAtMs: 10_000 });
    const head = {
      message: 'ambiguous ids',
      origin: { kind: 'ui_pending' as const },
      pendingProviderAction: 'steer' as const,
      userMessageLocalIds: ['head-a', 'head-b'],
    };
    await arbiter.enqueueUiMessage(head);
    await arbiter.drainWhenSafe();
    await arbiter.observePromptCustodyByTerminal(head);

    expect(arbiter.readPendingInputInterruptAndRunLocalId()).toBeNull();
    expect(arbiter.claimPendingInputInterruptAndRun('head-a')).toBe(false);

    await arbiter.confirmPromptAcceptedByProviderIf((batch) => batch === head);
    expect(arbiter.readPendingInputInterruptAndRunLocalId()).toBeNull();

    const ended = {
      message: 'turn ends after custody',
      origin: { kind: 'ui_pending' as const },
      pendingProviderAction: 'steer' as const,
      userMessageLocalIds: ['ended-local'],
    };
    await arbiter.enqueueUiMessage(ended);
    await arbiter.drainWhenSafe();
    await arbiter.observePromptCustodyByTerminal(ended);
    arbiter.observeLifecycle({ type: 'turn_state', state: 'idle', observedAtMs: 10_001 });

    expect(arbiter.readPendingInputInterruptAndRunLocalId()).toBeNull();
    expect(arbiter.claimPendingInputInterruptAndRun('ended-local')).toBe(false);
  });

  it('accepts the submitted compact command exactly once when compaction completes', async () => {
    const acceptedLocalIds: string[] = [];
    const injectPrompt = vi.fn(async (batch: Readonly<{ message: string }>) => ({
      status: 'injected' as const,
      at: 10_000,
      bytesWritten: batch.message.length,
    }));
    const arbiter = createClaudeUnifiedInputArbiter({
      nowMs: () => 10_000,
      quietPeriodMs: 0,
      injectPrompt,
      onPromptAccepted: (batch) => {
        acceptedLocalIds.push(...(batch.userMessageLocalIds ?? []));
      },
    });

    arbiter.observeLifecycle({ type: 'turn_state', state: 'idle', observedAtMs: 10_000 });
    arbiter.observeLifecycle({ type: 'output', observedAtMs: 10_000 });
    await arbiter.enqueueUiMessage({
      message: '/compact',
      origin: { kind: 'ui_pending' },
      userMessageLocalIds: ['compact-local'],
    });
    await arbiter.drainWhenSafe();

    arbiter.observeLifecycle({ type: 'compaction', phase: 'completed', observedAtMs: 10_001 });
    await arbiter.drainWhenSafe();

    expect(injectPrompt).toHaveBeenCalledTimes(1);
    expect(acceptedLocalIds).toEqual(['compact-local']);
    expect(arbiter.snapshot()).toMatchObject({
      queuedCount: 0,
      providerAcceptancePendingCount: 0,
      headInputState: 'submitted',
    });

    await arbiter.dispose();
  });

  it.each(['steer_now', 'steer_if_active'] as const)('handles %s after turn-end lifecycle evidence without bypassing conditional admission', async (kind) => {
    const injectPrompt = vi.fn(async (batch: Readonly<{ message: string }>) => ({
      status: 'injected' as const,
      at: 10_000,
      bytesWritten: batch.message.length,
    }));
    const evaluateInFlightSteer = vi.fn(async () => ({ steer: true as const, turnLikelyEnded: true }));
    const onInjectionFailure = vi.fn(async () => ({ action: 'claimed_pending_delivery' as const }));
    const arbiter = createClaudeUnifiedInputArbiter({
      nowMs: () => 10_000,
      quietPeriodMs: 0,
      injectPrompt,
      evaluateInFlightSteer,
      onInjectionFailure,
    });

    arbiter.observeLifecycle({ type: 'turn_state', state: 'idle' });
    arbiter.observeLifecycle({ type: 'output' });
    await arbiter.enqueueUiMessage({
      message: 'start the provider turn',
      origin: { kind: 'ui_pending' },
      userMessageLocalIds: ['start-local'],
    });
    await arbiter.drainWhenSafe();
    arbiter.observeLifecycle({ type: 'turn_state', state: 'running' });
    await arbiter.confirmPromptAcceptedByProviderIf(
      (batch) => batch.userMessageLocalIds?.includes('start-local') === true,
    );
    arbiter.observeLifecycle({ type: 'turn_state', state: 'idle' });

    await arbiter.enqueueUiMessage({
      message: 'continue the completed turn',
      origin: { kind: 'ui_pending' },
      pendingProviderAction: 'steer',
      pendingRequestedAction: { v: 1, kind },
      userMessageLocalIds: ['steer-after-stop'],
    });
    await arbiter.drainWhenSafe();

    expect(evaluateInFlightSteer).toHaveBeenCalledTimes(1);
    if (kind === 'steer_if_active') {
      expect(injectPrompt).toHaveBeenCalledTimes(1);
      expect(onInjectionFailure).toHaveBeenCalledWith(expect.objectContaining({
        batch: expect.objectContaining({ userMessageLocalIds: ['steer-after-stop'] }),
        result: expect.objectContaining({ reason: 'no_target', phase: 'before_write', duplicateRisk: 'none' }),
      }));
      await arbiter.dispose();
      return;
    }
    expect(injectPrompt).toHaveBeenCalledTimes(2);
    expect(injectPrompt).toHaveBeenLastCalledWith(expect.objectContaining({
      message: 'continue the completed turn',
      userMessageLocalIds: ['steer-after-stop'],
    }), expect.objectContaining({ resolveDeliveryState: expect.any(Function) }));
    expect(onInjectionFailure).not.toHaveBeenCalled();
    await arbiter.dispose();
  });

  // Characterization (passes on arrival): the user-authorized Clear Terminal Draft relies on this
  // wake to re-deliver the held batch itself; clients must not Retry the blocked row.
  it('notifyTerminalComposerCleared re-drives a draft-deferred head batch immediately', async () => {
    vi.useFakeTimers();
    const injectPrompt = vi.fn()
      .mockResolvedValueOnce({ status: 'deferred' as const, reason: 'user_typing', retryAfterMs: 30_000 })
      .mockResolvedValue({ status: 'injected' as const, at: 0, bytesWritten: 10 });
    const arbiter = createClaudeUnifiedInputArbiter({ quietPeriodMs: 0, injectPrompt });
    try {
      arbiter.observeLifecycle({ type: 'turn_state', state: 'idle' });
      arbiter.observeLifecycle({ type: 'output' });
      await arbiter.enqueueUiMessage({
        message: 'held batch', origin: { kind: 'ui_pending' }, userMessageLocalIds: ['blocked-row'],
      });
      await arbiter.drainWhenSafe();
      expect(injectPrompt).toHaveBeenCalledTimes(1);
      await vi.advanceTimersByTimeAsync(1_000);
      expect(injectPrompt).toHaveBeenCalledTimes(1);

      arbiter.notifyTerminalComposerCleared();
      await vi.advanceTimersByTimeAsync(0);

      expect(injectPrompt).toHaveBeenCalledTimes(2);
      expect(injectPrompt.mock.calls[1]?.[0]).toMatchObject({ userMessageLocalIds: ['blocked-row'] });
    } finally {
      await arbiter.dispose();
      vi.useRealTimers();
    }
  });

  it.each([
    { composer: 'holds the interrupted prompt', promptBack: true },
    { composer: 'is empty', promptBack: false },
  ])('after Send now, sends again the prompt of the interrupted turn when Claude\'s composer $composer', async ({ promptBack }) => {
    // Claude Code 2.1.326: an Escape before Claude answers drops the turn and puts its prompt back
    // in the composer; the guard then clears it, so only a resend gets it to the agent.
    const injected: string[] = [];
    const isPromptBackInComposer = vi.fn(async (message: string) => promptBack && message === 'original prompt');
    const arbiter = createClaudeUnifiedInputArbiter<Record<string, never>>({
      quietPeriodMs: 0,
      injectPrompt: async (batch) => {
        injected.push(batch.message);
        return { status: 'injected', at: Date.now(), bytesWritten: batch.message.length };
      },
      interruptActiveTurn: vi.fn(async () => {}),
      isPromptBackInComposer,
    });
    try {
      arbiter.observeLifecycle({ type: 'turn_state', state: 'idle' });
      arbiter.observeLifecycle({ type: 'output' });
      await arbiter.enqueueUiMessage({
        message: 'original prompt', mode: {}, origin: { kind: 'ui_pending' }, userMessageLocalIds: ['original'],
      });
      await arbiter.drainWhenSafe();
      await arbiter.confirmPromptAcceptedByProviderIf((batch) => batch.message === 'original prompt');
      arbiter.observeLifecycle({ type: 'turn_state', state: 'running' });

      await arbiter.enqueueUiMessage({
        message: 'send now prompt', mode: {}, origin: { kind: 'ui_pending' },
        pendingProviderAction: 'interrupt_and_send', userMessageLocalIds: ['send-now'],
      });
      await arbiter.drainWhenSafe();
      arbiter.observeLifecycle({ type: 'turn_state', state: 'idle' });
      await arbiter.drainWhenSafe();
      expect(injected).toEqual(['original prompt', 'send now prompt']);

      await arbiter.confirmPromptAcceptedByProviderIf((batch) => batch.message === 'send now prompt');
      arbiter.observeLifecycle({ type: 'turn_state', state: 'running' });
      await arbiter.drainWhenSafe();
      expect(injected).toEqual(['original prompt', 'send now prompt']);
      arbiter.observeLifecycle({ type: 'turn_state', state: 'idle' });
      await arbiter.drainWhenSafe();

      expect(injected).toEqual(promptBack
        ? ['original prompt', 'send now prompt', 'original prompt']
        : ['original prompt', 'send now prompt']);
    } finally {
      await arbiter.dispose();
    }
  });
});

