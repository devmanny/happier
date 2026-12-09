import { describe, expect, it, vi } from 'vitest';

import type {
  SessionRuntimeActivityContributionHandle,
} from '@/session/runtimeActivity/types';
import { createClaudeProviderActivityLedger } from '../providerActivity/createClaudeProviderActivityLedger';
import { createClaudeProviderRuntimeActivityAdapter } from '../providerActivity/createClaudeProviderRuntimeActivityAdapter';
import type { ClaudeWorkflowTaskReference } from '../workflows/claudeWorkflowTaskReference';
import type { SessionHookData } from '../utils/startHookServer';
import { createClaudeUnifiedHookLifecycleBridge } from './createClaudeUnifiedHookLifecycleBridge';
import { TERMINAL_INPUT_QUIET_PERIOD_MS } from '@/agent/runtime/terminal/injection/arbiter';

describe('createClaudeUnifiedHookLifecycleBridge', () => {
  it('emits no target Activity truth when the unified bridge is disposed', async () => {
    const handle = {
      report: vi.fn(async () => {}),
      markUnknown: vi.fn(async () => {}),
      dispose: vi.fn(async () => {}),
    } satisfies SessionRuntimeActivityContributionHandle;
    const providerActivityLedger = createClaudeProviderActivityLedger();
    const adapter = createClaudeProviderRuntimeActivityAdapter({
      contributionHandle: handle,
      providerActivityLedger,
    });
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: () => () => undefined,
      arbiter: {
        observeLifecycle: vi.fn(),
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(true),
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      runtimeActivityAdapter: adapter,
      providerActivityLedger,
    });

    bridge.start({ abortSignal: new AbortController().signal });
    bridge.dispose();
    await Promise.resolve();

    expect(handle.report).not.toHaveBeenCalled();
    expect(handle.markUnknown).not.toHaveBeenCalled();
  });

  it('settles an accepted local command without waiting for provider submission hooks', async () => {
    const observeLifecycle = vi.fn();
    const drainWhenSafe = vi.fn().mockResolvedValue(undefined);
    const onThinkingChange = vi.fn();
    const onReady = vi.fn();
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: () => () => undefined,
      arbiter: {
        observeLifecycle,
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(true),
        drainWhenSafe,
      },
      completionQuiescenceMs: 0,
      onThinkingChange,
      onReady,
    });

    try {
      await bridge.settleAttemptLocalCommandCompleted();

      expect(onThinkingChange).toHaveBeenCalledWith(false);
      expect(onReady).toHaveBeenCalledTimes(1);
      expect(observeLifecycle).toHaveBeenCalledWith({ type: 'turn_state', state: 'idle' });
      expect(observeLifecycle).toHaveBeenCalledWith({ type: 'output' });
      expect(drainWhenSafe).toHaveBeenCalledTimes(1);
    } finally {
      bridge.dispose();
    }
    await new Promise((resolve) => setTimeout(resolve, TERMINAL_INPUT_QUIET_PERIOD_MS + 20));
    expect(drainWhenSafe).toHaveBeenCalledTimes(1);
  });

  it('reconciles a provider-accepted prompt on UserPromptSubmit', async () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const confirmPromptAcceptedByProvider = vi.fn().mockResolvedValue(true);
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle: vi.fn(),
        confirmPromptAcceptedByProvider,
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      expect(hook).toBeTypeOf('function');
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({ hook_event_name: 'UserPromptSubmit', session_id: 'claude-session-id' });
      await vi.waitFor(() => {
        expect(confirmPromptAcceptedByProvider).toHaveBeenCalledTimes(1);
      });
    } finally {
      bridge.dispose();
    }
  });

  it('notifies provider prompt start before acceptance reconciliation on UserPromptSubmit', async () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const calls: string[] = [];
    const onProviderPromptStarted = vi.fn(() => {
      calls.push('provider_prompt_started');
    });
    const confirmPromptAcceptedByProvider = vi.fn(async () => {
      calls.push('accepted');
      return true;
    });
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle: vi.fn(),
        confirmPromptAcceptedByProvider,
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      onProviderPromptStarted,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      expect(hook).toBeTypeOf('function');
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({ hook_event_name: 'UserPromptSubmit', session_id: 'claude-session-id' });

      expect(onProviderPromptStarted).toHaveBeenCalledTimes(1);
      await vi.waitFor(() => {
        expect(confirmPromptAcceptedByProvider).toHaveBeenCalledTimes(1);
      });
      expect(calls).toEqual(['provider_prompt_started', 'accepted']);
    } finally {
      bridge.dispose();
    }
  });

  it('does not treat a hook-originated task notification as provider prompt start evidence', async () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const observeLifecycle = vi.fn();
    const confirmPromptAcceptedByProvider = vi.fn().mockResolvedValue(true);
    const onProviderPromptStarted = vi.fn();
    const onTrustedProviderProgress = vi.fn();
    const onThinkingChange = vi.fn();
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle,
        confirmPromptAcceptedByProvider,
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      onProviderPromptStarted,
      onTrustedProviderProgress,
      onThinkingChange,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      expect(hook).toBeTypeOf('function');
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({
        hook_event_name: 'UserPromptSubmit',
        session_id: 'claude-session-id',
        prompt: [
          '<task-notification>',
          '<task-id>agent_1</task-id>',
          '<tool-use-id>toolu_1</tool-use-id>',
          '<status>completed</status>',
          '</task-notification>',
        ].join('\n'),
      });

      await new Promise((resolve) => setTimeout(resolve, 0));
      expect(onProviderPromptStarted).not.toHaveBeenCalled();
      expect(onTrustedProviderProgress).not.toHaveBeenCalled();
      expect(confirmPromptAcceptedByProvider).not.toHaveBeenCalled();
      expect(onThinkingChange).not.toHaveBeenCalledWith(true);
      expect(observeLifecycle).not.toHaveBeenCalledWith({ type: 'turn_state', state: 'running' });
    } finally {
      bridge.dispose();
    }
  });

  it('correlates a UserPromptSubmit that echoes the injected prompt wrapped in paste markers', async () => {
    // Claude Code 2.1.259 records a bracketed-paste prompt wrapped in its own paste markers, so
    // the hook echo is not byte-identical to the injected text. Without unwrapping, acceptance for
    // every multi-line Pending prompt never correlates and the row stays "delivering" forever
    // (live incident 2026-09-18, session cmtyf86rp1a1ttm237czmr4ts).
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const injectedMessage = 'first line\n\nsecond line\nthird line';
    const submittedBatch = {
      message: injectedMessage,
      origin: { kind: 'ui_pending' as const },
      userMessageLocalIds: ['pasted-local'],
    };
    const matchedBatches: unknown[] = [];
    const confirmPromptAcceptedByProviderIf = vi.fn(
      async (matcher: (batch: typeof submittedBatch) => boolean) => {
        if (!matcher(submittedBatch)) return false;
        matchedBatches.push(submittedBatch);
        return true;
      },
    );
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle: vi.fn(),
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(true),
        confirmPromptAcceptedByProviderIf,
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      } as unknown as Parameters<typeof createClaudeUnifiedHookLifecycleBridge>[0]['arbiter'],
      completionQuiescenceMs: 0,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({
        hook_event_name: 'UserPromptSubmit',
        session_id: 'claude-session-id',
        prompt_id: 'pasted-prompt',
        prompt: `\n\n<pasted_content id="9b65">\n${injectedMessage}\n</pasted_content id="9b65">\n`,
      });

      await vi.waitFor(() => {
        expect(matchedBatches).toEqual([submittedBatch]);
      });
    } finally {
      bridge.dispose();
    }
  });

  it('keeps the first task notification after SessionStart resume foreground-inert', async () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const onProviderPromptStarted = vi.fn();
    const confirmPromptAcceptedByProvider = vi.fn().mockResolvedValue(true);
    const observeLifecycle = vi.fn();
    const onThinkingChange = vi.fn();
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle,
        confirmPromptAcceptedByProvider,
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      onProviderPromptStarted,
      onThinkingChange,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({ hook_event_name: 'SessionStart', session_id: 'claude-session-id', source: 'resume' });
      const continuation = {
        hook_event_name: 'UserPromptSubmit',
        session_id: 'claude-session-id',
        prompt_id: 'task-notification-prompt',
        prompt: '<task-notification><task-id>agent_1</task-id><status>completed</status></task-notification>',
      };
      hook(continuation);
      hook(continuation);

      await new Promise((resolve) => setTimeout(resolve, 0));
      expect(onProviderPromptStarted).not.toHaveBeenCalled();
      expect(confirmPromptAcceptedByProvider).not.toHaveBeenCalled();
      expect(onThinkingChange).not.toHaveBeenCalledWith(true);
      expect(observeLifecycle).not.toHaveBeenCalledWith({ type: 'turn_state', state: 'running' });

      bridge.observeTranscript({
        type: 'user',
        uuid: 'task-notification-row',
        sessionId: 'claude-session-id',
        promptId: 'task-notification-prompt',
        isSidechain: false,
        origin: { kind: 'task-notification' },
        message: { content: continuation.prompt },
      } as any);
      bridge.observeTranscript({
        type: 'assistant',
        uuid: 'task-notification-reaction',
        parentUuid: 'task-notification-row',
        session_id: 'claude-session-id',
        isSidechain: false,
        message: {
          stop_reason: 'tool_use',
          content: [{ type: 'tool_use', id: 'toolu_reaction', name: 'Bash', input: {} }],
        },
      } as any);

      await vi.waitFor(() => {
        expect(onThinkingChange).toHaveBeenCalledWith(true);
        expect(observeLifecycle).toHaveBeenCalledWith({ type: 'turn_state', state: 'running' });
      });
      expect(onProviderPromptStarted).not.toHaveBeenCalled();
      expect(confirmPromptAcceptedByProvider).not.toHaveBeenCalled();
    } finally {
      bridge.dispose();
    }
  });

  it('does not attribute the first non-task native resume prompt to a pending delivery candidate', async () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const onProviderPromptStarted = vi.fn();
    const confirmPromptAcceptedByProvider = vi.fn().mockResolvedValue(true);
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => { subscribedHook = undefined; };
      },
      arbiter: {
        observeLifecycle: vi.fn(),
        confirmPromptAcceptedByProvider,
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      onProviderPromptStarted,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');
      hook({ hook_event_name: 'SessionStart', session_id: 'claude-session-id', source: 'resume' });
      hook({ hook_event_name: 'UserPromptSubmit', session_id: 'claude-session-id', prompt: 'native resumed prompt' });

      await vi.waitFor(() => expect(onProviderPromptStarted).toHaveBeenCalledTimes(1));
      expect(confirmPromptAcceptedByProvider).not.toHaveBeenCalled();
    } finally {
      bridge.dispose();
    }
  });

  it('accepts the exact prompt Happier injected as the first prompt after a native resume (incident cmvxboooo00r1ko0191208wlt)', async () => {
    // A queued handoff prompt is delivered right after `claude --resume`. Its UserPromptSubmit is the
    // first prompt hook of the resumed session; dropping it left the 117K replay prompt unaccepted
    // once a slow post-submit screen check pushed transcript evidence out of its window.
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const injectedBatch = { message: '<pasted_content id="3c5d">\nreplayed context\n\nmy question\n</pasted_content id="3c5d">' };
    const confirmPromptAcceptedByProvider = vi.fn().mockResolvedValue(true);
    const confirmPromptAcceptedByProviderIf = vi.fn(async (matcher: (batch: any) => boolean) => matcher(injectedBatch));
    const onAcceptedPromptSubmitEvidence = vi.fn();
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => { subscribedHook = undefined; };
      },
      arbiter: {
        observeLifecycle: vi.fn(),
        confirmPromptAcceptedByProvider,
        confirmPromptAcceptedByProviderIf,
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      onAcceptedPromptSubmitEvidence,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');
      hook({ hook_event_name: 'SessionStart', session_id: 'claude-session-id', source: 'resume' });
      hook({
        hook_event_name: 'UserPromptSubmit',
        session_id: 'claude-session-id',
        prompt_id: 'resumed-prompt-id',
        prompt: 'replayed context\n\nmy question',
      });

      await vi.waitFor(() => expect(onAcceptedPromptSubmitEvidence).toHaveBeenCalledWith({
        batch: injectedBatch,
        promptId: 'resumed-prompt-id',
        sessionId: 'claude-session-id',
      }));
      expect(confirmPromptAcceptedByProviderIf).toHaveBeenCalledWith(expect.any(Function), 'prompt_submit');
      // Claude's own continuation prompt carries no Happier identity: the identity-free rule stays off.
      hook({ hook_event_name: 'SessionStart', session_id: 'claude-session-id', source: 'resume' });
      confirmPromptAcceptedByProviderIf.mockResolvedValueOnce(false);
      hook({ hook_event_name: 'UserPromptSubmit', session_id: 'claude-session-id', prompt: 'Continue from where you left off.' });
      await new Promise((resolve) => setTimeout(resolve, 0));
      expect(confirmPromptAcceptedByProvider).not.toHaveBeenCalled();
    } finally {
      bridge.dispose();
    }
  });

  it('waits for async provider prompt start before completing a terminal-originated turn', async () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    let resolveProviderStarted: (() => void) | undefined;
    const onProviderPromptStarted = vi.fn(() => new Promise<void>((resolve) => {
      resolveProviderStarted = resolve;
    }));
    const onReady = vi.fn();
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle: vi.fn(),
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(false),
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      onProviderPromptStarted,
      onReady,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      expect(hook).toBeTypeOf('function');
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({ hook_event_name: 'UserPromptSubmit', session_id: 'claude-session-id' });
      await vi.waitFor(() => {
        expect(onProviderPromptStarted).toHaveBeenCalledTimes(1);
      });

      hook({
        hook_event_name: 'Stop',
        session_id: 'claude-session-id',
        background_tasks: [],
      });

      await new Promise((resolve) => setTimeout(resolve, 0));
      expect(onReady).not.toHaveBeenCalled();
      resolveProviderStarted?.();
      await vi.waitFor(() => {
        expect(onReady).toHaveBeenCalledTimes(1);
      });
    } finally {
      bridge.dispose();
    }
  });

  it('blocks input injection while Claude is waiting on a permission request and redrains after completion', async () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const observeLifecycle = vi.fn();
    const drainWhenSafe = vi.fn().mockResolvedValue(undefined);
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle,
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(false),
        drainWhenSafe,
      },
      completionQuiescenceMs: 0,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      expect(hook).toBeTypeOf('function');
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({ hook_event_name: 'PermissionRequest', session_id: 'claude-session-id', tool_use_id: ' toolu_1\n' });
      expect(observeLifecycle).toHaveBeenCalledWith({ type: 'permission', blocked: true });

      hook({ hook_event_name: 'PostToolUse', session_id: 'claude-session-id', tool_use_id: 'toolu_1' });
      expect(observeLifecycle).not.toHaveBeenCalledWith({ type: 'permission', blocked: false });

      hook({ hook_event_name: 'PostToolUse', session_id: 'claude-session-id', tool_use_id: ' toolu_1\n' });
      expect(observeLifecycle).toHaveBeenCalledWith({ type: 'permission', blocked: false });
      await vi.waitFor(() => {
        expect(drainWhenSafe).toHaveBeenCalled();
      });
    } finally {
      bridge.dispose();
    }
  });

  it('requests one dialog-screen observation after a primary PostToolUse hook but not a sidechain hook', () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const onMainSessionScreenMayHaveChanged = vi.fn();
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle: vi.fn(),
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(false),
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      onMainSessionScreenMayHaveChanged,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      expect(hook).toBeTypeOf('function');
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({
        hook_event_name: 'PostToolUse',
        session_id: 'claude-session-id',
        tool_use_id: 'sidechain-tool',
        agent_id: 'agent-sidechain-1',
      });
      expect(onMainSessionScreenMayHaveChanged).not.toHaveBeenCalled();

      hook({
        hook_event_name: 'PostToolUse',
        session_id: 'claude-session-id',
        tool_use_id: 'main-tool',
      });
      expect(onMainSessionScreenMayHaveChanged).toHaveBeenCalledTimes(1);
    } finally {
      bridge.dispose();
    }
  });

  it('does not treat SessionStart alone as trusted prompt progress', async () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const onTrustedProviderProgress = vi.fn();
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle: vi.fn(),
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(false),
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      onTrustedProviderProgress,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      expect(hook).toBeTypeOf('function');
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({ hook_event_name: 'SessionStart', session_id: 'claude-session-id' });
      expect(onTrustedProviderProgress).not.toHaveBeenCalled();

      hook({ hook_event_name: 'UserPromptSubmit', session_id: 'claude-session-id' });
      expect(onTrustedProviderProgress).toHaveBeenCalledTimes(1);
    } finally {
      bridge.dispose();
    }
  });

  it('keeps input injection blocked until all correlated permission requests complete', async () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const observeLifecycle = vi.fn();
    const drainWhenSafe = vi.fn().mockResolvedValue(undefined);
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle,
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(false),
        drainWhenSafe,
      },
      completionQuiescenceMs: 0,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      expect(hook).toBeTypeOf('function');
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({ hook_event_name: 'PermissionRequest', session_id: 'claude-session-id', tool_use_id: 'toolu_1' });
      hook({ hook_event_name: 'PermissionRequest', session_id: 'claude-session-id', tool_use_id: 'toolu_2' });
      expect(observeLifecycle).toHaveBeenCalledWith({ type: 'permission', blocked: true });

      hook({ hook_event_name: 'PostToolUse', session_id: 'claude-session-id', tool_use_id: 'toolu_1' });
      expect(observeLifecycle).not.toHaveBeenCalledWith({ type: 'permission', blocked: false });
      expect(drainWhenSafe).not.toHaveBeenCalled();

      hook({ hook_event_name: 'PermissionRequestCompleted', session_id: 'claude-session-id', tool_use_id: 'toolu_2' });
      expect(observeLifecycle).toHaveBeenCalledWith({ type: 'permission', blocked: false });
      await vi.waitFor(() => {
        expect(drainWhenSafe).toHaveBeenCalled();
      });
    } finally {
      bridge.dispose();
    }
  });

  it('forwards Claude compaction hooks to the input arbiter lifecycle', async () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const observeLifecycle = vi.fn();
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle,
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(false),
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      expect(hook).toBeTypeOf('function');
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({ hook_event_name: 'PreCompact', session_id: 'claude-session-id' });
      hook({ hook_event_name: 'PostCompact', session_id: 'claude-session-id' });

      expect(observeLifecycle).toHaveBeenCalledWith({ type: 'compaction', phase: 'started' });
      expect(observeLifecycle).toHaveBeenCalledWith({ type: 'compaction', phase: 'completed' });
    } finally {
      bridge.dispose();
    }
  });

  it('forwards Claude compact boundary transcript rows as compaction completion', async () => {
    const observeLifecycle = vi.fn();
    const drainWhenSafe = vi.fn().mockResolvedValue(undefined);
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: () => null,
      arbiter: {
        observeLifecycle,
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(false),
        drainWhenSafe,
      },
      completionQuiescenceMs: 0,
    });

    try {
      bridge.observeTranscript({
        type: 'system',
        uuid: 'compact-boundary-1',
        subtype: 'compact_boundary',
        session_id: 'claude-session-id',
      } as any);

      expect(observeLifecycle).toHaveBeenCalledWith({ type: 'compaction', phase: 'completed' });
      expect(observeLifecycle).toHaveBeenCalledWith({ type: 'turn_state', state: 'idle' });
      expect(observeLifecycle).toHaveBeenCalledWith({ type: 'output' });
      expect(drainWhenSafe).toHaveBeenCalledTimes(1);
    } finally {
      bridge.dispose();
    }
  });

  it('does not open a turn when Claude compacts while idle before this runner saw any turn', async () => {
    // Claude Code 2.1.319 "idle compaction": with no turn running, Claude compacts before the prompt
    // cache expires and writes an `auto` compact boundary exactly like a mid-turn auto-compact. A
    // runner that restarted after Claude's last turn has never seen a terminal turn, so that boundary
    // must not read as the continuation of one (live session a325234f, 10 Nov: the runner then
    // reported a turn for 6 h and the relay held every message as waiting_for_foreground_turn).
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const observeLifecycle = vi.fn();
    const onThinkingChange = vi.fn();
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle,
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(false),
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      onThinkingChange,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({ hook_event_name: 'PreCompact', session_id: 'claude-session-id', trigger: 'auto' });
      bridge.observeTranscript({
        type: 'system',
        subtype: 'compact_boundary',
        uuid: 'idle-compact-boundary',
        parentUuid: null,
        isSidechain: false,
        compactMetadata: { trigger: 'auto', preTokens: 350063, durationMs: 85324 },
        sessionId: 'claude-session-id',
      } as any);
      bridge.observeTranscript({
        type: 'user',
        uuid: 'idle-compact-summary',
        isCompactSummary: true,
        isVisibleInTranscriptOnly: true,
        message: { role: 'user', content: 'This session is being continued from a previous conversation.' },
        sessionId: 'claude-session-id',
      } as any);
      bridge.observeTranscript({
        type: 'system',
        subtype: 'informational',
        uuid: 'idle-compact-notice',
        content: 'Compacted while idle, before the prompt cache expired',
        sessionId: 'claude-session-id',
      } as any);
      hook({ hook_event_name: 'PostCompact', session_id: 'claude-session-id', trigger: 'auto' });
      hook({ hook_event_name: 'SessionStart', session_id: 'claude-session-id', source: 'compact' });
      await new Promise((resolve) => setTimeout(resolve, 0));

      expect(onThinkingChange).not.toHaveBeenCalledWith(true);
      const turnStates = observeLifecycle.mock.calls
        .map(([observation]) => observation)
        .filter((observation) => observation.type === 'turn_state')
        .map((observation) => observation.state);
      expect(turnStates).not.toContain('running');
      expect(turnStates.at(-1)).toBe('idle');
    } finally {
      bridge.dispose();
    }
  });

  it.each([
    { screen: 'idle at its prompt', turnEndedOnScreen: true },
    { screen: 'still working', turnEndedOnScreen: false },
  ])('reconciles a stalled turn with the screen when Claude is $screen', async ({ turnEndedOnScreen }) => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const onThinkingChange = vi.fn();
    const onReady = vi.fn();
    const onStalled = vi.fn();
    const isTurnEndedOnScreen = vi.fn().mockResolvedValue(turnEndedOnScreen);
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle: vi.fn(),
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(true),
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      onThinkingChange,
      onReady,
      turnStallScreenProbe: { quietMs: 5, maxAttempts: 3, onStalled, isTurnEndedOnScreen },
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      // A turn whose Stop hook never arrives.
      hook({ hook_event_name: 'UserPromptSubmit', session_id: 'claude-session-id' });
      expect(onThinkingChange).toHaveBeenLastCalledWith(true);

      await vi.waitFor(() => {
        expect(isTurnEndedOnScreen).toHaveBeenCalledTimes(turnEndedOnScreen ? 1 : 3);
      });
      await new Promise((resolve) => setTimeout(resolve, 30));

      if (turnEndedOnScreen) {
        expect(onReady).toHaveBeenCalledTimes(1);
        expect(onThinkingChange).toHaveBeenLastCalledWith(false);
        expect(onStalled).not.toHaveBeenCalled();
      } else {
        expect(onReady).not.toHaveBeenCalled();
        expect(onThinkingChange).toHaveBeenLastCalledWith(true);
        expect(onStalled).toHaveBeenCalledTimes(3);
      }
    } finally {
      bridge.dispose();
    }
  });

  it.each([
    { screen: 'back at its prompt', turnEndedOnScreen: true },
    { screen: 'still working', turnEndedOnScreen: false },
  ])('ends a turn Happier interrupted right away when Claude is $screen', async ({ turnEndedOnScreen }) => {
    // An Escape before Claude answers drops the turn with no Stop hook and no transcript row
    // (Claude Code 2.1.326); the 45 s stall window held a "send now" message behind it.
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const onThinkingChange = vi.fn();
    const onPromptTurnTerminal = vi.fn();
    const isTurnEndedOnScreen = vi.fn().mockResolvedValue(turnEndedOnScreen);
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle: vi.fn(),
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(true),
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      onThinkingChange,
      onPromptTurnTerminal,
      turnStallScreenProbe: { quietMs: 60_000, maxAttempts: 3, onStalled: vi.fn(), isTurnEndedOnScreen },
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');
      hook({ hook_event_name: 'UserPromptSubmit', session_id: 'claude-session-id' });

      bridge.observeTurnInterruptRequested();

      await vi.waitFor(() => {
        expect(isTurnEndedOnScreen).toHaveBeenCalledTimes(1);
      }, { timeout: 3_000 });
      await new Promise((resolve) => setTimeout(resolve, 30));

      if (turnEndedOnScreen) {
        expect(onPromptTurnTerminal).toHaveBeenCalledWith(expect.objectContaining({ reason: 'aborted' }));
        expect(onThinkingChange).toHaveBeenLastCalledWith(false);
      } else {
        expect(onPromptTurnTerminal).not.toHaveBeenCalled();
        expect(onThinkingChange).toHaveBeenLastCalledWith(true);
      }
    } finally {
      bridge.dispose();
    }
  });

  it('does not let sidechain compact boundary transcript rows complete the parent compaction lifecycle', () => {
    const observeLifecycle = vi.fn();
    const drainWhenSafe = vi.fn().mockResolvedValue(undefined);
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: () => null,
      arbiter: {
        observeLifecycle,
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(false),
        drainWhenSafe,
      },
      completionQuiescenceMs: 0,
    });

    try {
      bridge.observeTranscript({
        type: 'system',
        uuid: 'sidechain-compact-boundary',
        subtype: 'compact_boundary',
        session_id: 'claude-sidechain-session-id',
        isSidechain: true,
      } as any);

      expect(observeLifecycle).not.toHaveBeenCalled();
      expect(drainWhenSafe).not.toHaveBeenCalled();
    } finally {
      bridge.dispose();
    }
  });

  it('waits for async ready completion before redraining after a completed turn', async () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    let resolveReady: (() => void) | undefined;
    const observeLifecycle = vi.fn();
    const onReady = vi.fn(() => new Promise<void>((resolve) => {
      resolveReady = resolve;
    }));
    const drainWhenSafe = vi.fn().mockResolvedValue(undefined);
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle,
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(true),
        drainWhenSafe,
      },
      completionQuiescenceMs: 0,
      onReady,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      expect(hook).toBeTypeOf('function');
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({ hook_event_name: 'UserPromptSubmit', session_id: 'claude-session-id' });
      await vi.waitFor(() => {
        expect(onReady).not.toHaveBeenCalled();
      });

      hook({
        hook_event_name: 'Stop',
        session_id: 'claude-session-id',
        background_tasks: [],
      });

      await vi.waitFor(() => {
        expect(onReady).toHaveBeenCalledTimes(1);
      });
      expect(observeLifecycle).not.toHaveBeenCalledWith({ type: 'turn_state', state: 'idle' });
      expect(drainWhenSafe).not.toHaveBeenCalled();
      resolveReady?.();
      await vi.waitFor(() => {
        expect(observeLifecycle).toHaveBeenCalledWith({ type: 'turn_state', state: 'idle' });
      });
      await vi.waitFor(() => {
        expect(drainWhenSafe).toHaveBeenCalledTimes(1);
      });
    } finally {
      bridge.dispose();
    }
  });

  it('surfaces hook-only StopFailure rate-limit details', async () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const onUsageLimitDetails = vi.fn();
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle: vi.fn(),
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(false),
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      onUsageLimitDetails,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      expect(hook).toBeTypeOf('function');
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({
        hook_event_name: 'StopFailure',
        session_id: 'claude-session-id',
        error: 'rate_limit',
        error_type: 'legacy_should_not_win',
      } as any);

      await vi.waitFor(() => {
        expect(onUsageLimitDetails).toHaveBeenCalledWith(expect.objectContaining({
          v: 1,
          recoverability: 'wait',
        }));
        expect(onUsageLimitDetails.mock.calls[0]?.[0]).not.toHaveProperty('providerLimitId');
      });
    } finally {
      bridge.dispose();
    }
  });

  it('surfaces hook-only StopFailure overloaded details from the last assistant message', async () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const onUsageLimitDetails = vi.fn();
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle: vi.fn(),
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(false),
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      onUsageLimitDetails,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      expect(hook).toBeTypeOf('function');
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({
        hook_event_name: 'StopFailure',
        session_id: 'claude-session-id',
        error: 'server_error',
        last_assistant_message: 'API Error: 529 Overloaded. This is a server-side issue, usually temporary — try again in a moment.',
      } as any);

      await vi.waitFor(() => {
        expect(onUsageLimitDetails).toHaveBeenCalledWith(expect.objectContaining({
          v: 1,
          limitCategory: 'capacity',
          providerLimitId: 'server_overloaded',
          recoverability: 'wait',
        }));
      });
    } finally {
      bridge.dispose();
    }
  });

  it('routes a hook-only StopFailure(authentication_failed) into the runtime-auth failure owner', async () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const onUsageLimitDetails = vi.fn();
    const onRuntimeAuthFailureEvent = vi.fn();
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle: vi.fn(),
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(false),
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      onUsageLimitDetails,
      onRuntimeAuthFailureEvent,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      expect(hook).toBeTypeOf('function');
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({ hook_event_name: 'UserPromptSubmit', session_id: 'claude-session-id' });
      hook({
        hook_event_name: 'StopFailure',
        session_id: 'claude-session-id',
        error: 'authentication_failed',
        last_assistant_message: 'Not logged in · Please run /login',
      } as any);

      await vi.waitFor(() => {
        expect(onRuntimeAuthFailureEvent).toHaveBeenCalledWith(expect.objectContaining({
          error: 'authentication_failed',
        }));
      });
      // Auth-failed StopFailure is NOT a usage-limit — the usage-limit mapper must not fire for it.
      expect(onUsageLimitDetails).not.toHaveBeenCalled();
    } finally {
      bridge.dispose();
    }
  });

  it('does not route a sidechain StopFailure(authentication_failed) into the runtime-auth failure owner', async () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const onRuntimeAuthFailureEvent = vi.fn();
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle: vi.fn(),
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(false),
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      onRuntimeAuthFailureEvent,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      expect(hook).toBeTypeOf('function');
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({ hook_event_name: 'UserPromptSubmit', session_id: 'claude-session-id' });
      hook({
        hook_event_name: 'StopFailure',
        session_id: 'claude-session-id',
        agent_id: 'agent_sidechain_1',
        error: 'authentication_failed',
      } as any);

      await new Promise((resolve) => setTimeout(resolve, 0));
      expect(onRuntimeAuthFailureEvent).not.toHaveBeenCalled();
    } finally {
      bridge.dispose();
    }
  });

  it.each([
    'Please run /login · API Error: 401 OAuth access token has been revoked.',
    'Please run /login · API Error: 401 OAuth access token has expired. Re-authenticate to continue.',
  ])('routes definitive sidechain OAuth failure without promoting generic subagent auth evidence: %s', async (lastAssistantMessage) => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const onRuntimeAuthFailureEvent = vi.fn();
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle: vi.fn(),
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(false),
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      onRuntimeAuthFailureEvent,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({
        hook_event_name: 'StopFailure',
        session_id: 'claude-session-id',
        agent_id: 'agent_sidechain_1',
        error: 'authentication_failed',
        last_assistant_message: lastAssistantMessage,
      } as any);

      await vi.waitFor(() => {
        expect(onRuntimeAuthFailureEvent).toHaveBeenCalledOnce();
      });
    } finally {
      bridge.dispose();
    }
  });

  it('surfaces transcript-only Claude auth API errors and marks the turn failed', async () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const observeLifecycle = vi.fn();
    const onRuntimeAuthFailureEvent = vi.fn();
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle,
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(false),
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      onRuntimeAuthFailureEvent,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      expect(hook).toBeTypeOf('function');
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({ hook_event_name: 'UserPromptSubmit', session_id: 'claude-session-id' });
      bridge.observeTranscript({
        type: 'assistant',
        uuid: 'assistant-auth-failure',
        isApiErrorMessage: true,
        error: 'authentication_failed',
        message: {
          role: 'assistant',
          content: [{ type: 'text', text: 'Not logged in · Please run /login' }],
        },
      } as any);

      await vi.waitFor(() => {
        expect(onRuntimeAuthFailureEvent).toHaveBeenCalledWith(expect.objectContaining({
          error: 'authentication_failed',
        }));
      });
      await vi.waitFor(() => {
        expect(observeLifecycle).toHaveBeenCalledWith({ type: 'turn_state', state: 'idle' });
      });
    } finally {
      bridge.dispose();
    }
  });

  it('runs the terminal prompt-failure projection before clearing the thinking state', async () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const order: string[] = [];
    const onThinkingChange = vi.fn((thinking: boolean) => {
      order.push(`thinking:${thinking}`);
    });
    const onPromptTurnTerminal = vi.fn(() => {
      order.push('prompt_turn_terminal');
    });
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle: vi.fn(),
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(false),
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      onThinkingChange,
      onPromptTurnTerminal,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      expect(hook).toBeTypeOf('function');
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({ hook_event_name: 'UserPromptSubmit', session_id: 'claude-session-id' });
      bridge.observeTranscript({
        type: 'assistant',
        uuid: 'assistant-provider-error-ordering',
        isApiErrorMessage: true,
        apiErrorStatus: 529,
        error: 'server_error',
        message: {
          role: 'assistant',
          content: [{ type: 'text', text: 'API Error: 529 Overloaded.' }],
        },
      } as any);

      await vi.waitFor(() => {
        expect(onPromptTurnTerminal).toHaveBeenCalledTimes(1);
      });
      await vi.waitFor(() => {
        expect(onThinkingChange).toHaveBeenCalledWith(false);
      });
      // A failed terminal turn must terminalize before the thinking state is
      // cleared; otherwise onThinkingChange(false) emits task_complete first and
      // the failed turn is recorded as completed.
      expect(order.indexOf('prompt_turn_terminal')).toBeGreaterThanOrEqual(0);
      expect(order.indexOf('prompt_turn_terminal')).toBeLessThan(order.indexOf('thinking:false'));
    } finally {
      bridge.dispose();
    }
  });

  it('passes the pending provider-acceptance terminal-failure observation result to failed terminal projection', async () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const observePendingProviderAcceptanceTerminalFailure = vi.fn().mockResolvedValue(false);
    const onPromptTurnTerminal = vi.fn();
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle: vi.fn(),
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(false),
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
        observePendingProviderAcceptanceTerminalFailure,
      },
      completionQuiescenceMs: 0,
      onPromptTurnTerminal,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      expect(hook).toBeTypeOf('function');
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({ hook_event_name: 'UserPromptSubmit', session_id: 'claude-session-id' });
      hook({ hook_event_name: 'StopFailure', session_id: 'claude-session-id' });

      await vi.waitFor(() => {
        expect(onPromptTurnTerminal).toHaveBeenCalledWith(expect.objectContaining({
          reason: 'failed',
          source: 'claude_hook_stop_failure',
          providerAcceptanceFailureObserved: false,
        }));
      });
      expect(observePendingProviderAcceptanceTerminalFailure).toHaveBeenCalledTimes(1);
    } finally {
      bridge.dispose();
    }
  });

  it('ignores sidechain-attributed terminal hooks so a subagent StopFailure cannot terminalize the turn', async () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const onThinkingChange = vi.fn();
    const onPromptTurnTerminal = vi.fn();
    const onSessionEnd = vi.fn();
    const onReady = vi.fn();
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle: vi.fn(),
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(false),
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      onThinkingChange,
      onPromptTurnTerminal,
      onSessionEnd,
      onReady,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      expect(hook).toBeTypeOf('function');
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({ hook_event_name: 'UserPromptSubmit', session_id: 'claude-session-id' });
      await vi.waitFor(() => {
        expect(onThinkingChange).toHaveBeenCalledWith(true);
      });

      // Live incident 2026-06-12 (session cmq8171…): five subagent auth StopFailures
      // marked the primary turn failed while the main agent kept working.
      hook({
        hook_event_name: 'StopFailure',
        session_id: 'claude-session-id',
        agent_id: 'agent_sidechain_1',
        agent_type: 'general-purpose',
        error: 'authentication_failed',
      } as any);
      hook({
        hook_event_name: 'SessionEnd',
        session_id: 'claude-session-id',
        agent_id: 'agent_sidechain_1',
        reason: 'other',
      });
      await new Promise((resolve) => setTimeout(resolve, 0));
      expect(onPromptTurnTerminal).not.toHaveBeenCalled();
      expect(onSessionEnd).not.toHaveBeenCalled();
      expect(onThinkingChange).not.toHaveBeenCalledWith(false);

      // The main-agent Stop still completes the turn normally afterwards.
      hook({ hook_event_name: 'Stop', session_id: 'claude-session-id', background_tasks: [] });
      await vi.waitFor(() => {
        expect(onReady).toHaveBeenCalledTimes(1);
      });
      expect(onPromptTurnTerminal).not.toHaveBeenCalled();
    } finally {
      bridge.dispose();
    }
  });

  it('does not release main-agent permission blocks on sidechain terminal hooks', async () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const observeLifecycle = vi.fn();
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle,
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(false),
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      expect(hook).toBeTypeOf('function');
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({ hook_event_name: 'PermissionRequest', session_id: 'claude-session-id', tool_use_id: 'toolu_main' });
      expect(observeLifecycle).toHaveBeenCalledWith({ type: 'permission', blocked: true });

      hook({
        hook_event_name: 'StopFailure',
        session_id: 'claude-session-id',
        agent_id: 'agent_sidechain_1',
        error: 'authentication_failed',
      } as any);
      expect(observeLifecycle).not.toHaveBeenCalledWith({ type: 'permission', blocked: false });

      hook({ hook_event_name: 'PostToolUse', session_id: 'claude-session-id', tool_use_id: 'toolu_main' });
      expect(observeLifecycle).toHaveBeenCalledWith({ type: 'permission', blocked: false });
    } finally {
      bridge.dispose();
    }
  });

  it('ignores sidechain UserPromptSubmit for prompt acceptance, prompt start, and config metadata', async () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const confirmPromptAcceptedByProvider = vi.fn().mockResolvedValue(true);
    const onProviderPromptStarted = vi.fn();
    const onTrustedProviderProgress = vi.fn();
    const onProviderPromptSubmitMetadata = vi.fn();
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle: vi.fn(),
        confirmPromptAcceptedByProvider,
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      onProviderPromptStarted,
      onTrustedProviderProgress,
      onProviderPromptSubmitMetadata,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      expect(hook).toBeTypeOf('function');
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({
        hook_event_name: 'UserPromptSubmit',
        session_id: 'claude-session-id',
        agent_id: 'agent_sidechain_1',
        permission_mode: 'auto',
      });
      await new Promise((resolve) => setTimeout(resolve, 0));
      expect(confirmPromptAcceptedByProvider).not.toHaveBeenCalled();
      expect(onProviderPromptStarted).not.toHaveBeenCalled();
      expect(onTrustedProviderProgress).not.toHaveBeenCalled();
      expect(onProviderPromptSubmitMetadata).not.toHaveBeenCalled();
    } finally {
      bridge.dispose();
    }
  });

  it('surfaces transcript-only provider API errors as terminal prompt failures', async () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const observeLifecycle = vi.fn();
    const onPromptTurnTerminal = vi.fn();
    const onUsageLimitDetails = vi.fn();
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle,
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(false),
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      onPromptTurnTerminal,
      onUsageLimitDetails,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      expect(hook).toBeTypeOf('function');
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({ hook_event_name: 'UserPromptSubmit', session_id: 'claude-session-id' });
      bridge.observeTranscript({
        type: 'assistant',
        uuid: 'assistant-provider-error',
        isApiErrorMessage: true,
        apiErrorStatus: 529,
        error: 'server_error',
        message: {
          role: 'assistant',
          content: [{ type: 'text', text: 'API Error: 529 Overloaded.' }],
        },
      } as any);

      await vi.waitFor(() => {
        expect(onPromptTurnTerminal).toHaveBeenCalledWith(expect.objectContaining({
          reason: 'failed',
          source: 'claude_transcript_api_error',
          detail: 'api_error',
        }));
      });
      await vi.waitFor(() => {
        expect(onUsageLimitDetails).toHaveBeenCalledWith(expect.objectContaining({
          limitCategory: 'capacity',
          providerLimitId: 'server_overloaded',
        }));
      });
      await vi.waitFor(() => {
        expect(observeLifecycle).toHaveBeenCalledWith({ type: 'turn_state', state: 'idle' });
      });
    } finally {
      bridge.dispose();
    }
  });

  it('fires foreground ready from completion candidate even when detached provider tasks remain active', async () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const onThinkingChange = vi.fn();
    const onReady = vi.fn();
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle: vi.fn(),
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(true),
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      onThinkingChange,
      onReady,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      expect(hook).toBeTypeOf('function');
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({ hook_event_name: 'UserPromptSubmit', session_id: 'claude-session-id' });
      bridge.observeTranscript({
        type: 'user',
        uuid: 'launch-detached-agent',
        message: {
          content: [{ type: 'tool_result', tool_use_id: 'toolu_1', content: 'Async agent launched successfully.' }],
        },
        toolUseResult: { isAsync: true, status: 'async_launched', agentId: 'agent_1' },
      } as any);
      bridge.observeTranscript({
        type: 'assistant',
        uuid: 'foreground-answer-complete',
        message: { stop_reason: 'end_turn', content: [{ type: 'text', text: 'Foreground answer is ready.' }] },
      } as any);

      await vi.waitFor(() => {
        expect(onReady).toHaveBeenCalledTimes(1);
      });
      expect(onThinkingChange).toHaveBeenCalledWith(false);
    } finally {
      bridge.dispose();
    }
  });

  it('does not reopen thinking or parent ready for detached task notifications after foreground completion', async () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const onThinkingChange = vi.fn();
    const onReady = vi.fn();
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle: vi.fn(),
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(true),
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      onThinkingChange,
      onReady,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      expect(hook).toBeTypeOf('function');
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      hook({ hook_event_name: 'UserPromptSubmit', session_id: 'claude-session-id' });
      hook({ hook_event_name: 'Stop', session_id: 'claude-session-id', background_tasks: [] });

      await vi.waitFor(() => {
        expect(onReady).toHaveBeenCalledTimes(1);
      });
      onThinkingChange.mockClear();
      onReady.mockClear();

      bridge.observeTranscript({
        type: 'user',
        uuid: 'late-agent-completed',
        origin: { kind: 'task-notification', taskId: 'agent_1', status: 'completed' },
        message: { content: '<task-notification><task-id>agent_1</task-id><status>completed</status></task-notification>' },
      } as any);
      hook({ hook_event_name: 'SessionStart', session_id: 'claude-session-id' });

      await new Promise((resolve) => setTimeout(resolve, 0));
      expect(onThinkingChange).not.toHaveBeenCalledWith(true);
      expect(onReady).not.toHaveBeenCalled();
    } finally {
      bridge.dispose();
    }
  });

  // Live session cmwd9winf25v7qh016b8qv8pi (13 Nov): a runner restarted while Claude ran a 2-minute
  // Bash call reattached to the live pane. Its lifecycle never saw that turn's UserPromptSubmit, so
  // Claude worked for five more minutes while the app showed the turn finished.
  it('opens the running turn from main-chain tool progress when this runner never saw it start', async () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const observeLifecycle = vi.fn();
    const onThinkingChange = vi.fn();
    const onReady = vi.fn();
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle,
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(true),
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      onThinkingChange,
      onReady,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      // A subagent's tool call is not the main conversation's turn.
      bridge.observeTranscript({
        type: 'assistant',
        uuid: 'sidechain-tool-use',
        isSidechain: true,
        message: { role: 'assistant', stop_reason: 'tool_use', content: [{ type: 'tool_use', id: 'toolu_side', name: 'Read', input: {} }] },
        sessionId: 'claude-session-id',
      } as any);
      await new Promise((resolve) => setTimeout(resolve, 0));
      expect(onThinkingChange).not.toHaveBeenCalledWith(true);

      bridge.observeTranscript({
        type: 'user',
        uuid: 'main-tool-result',
        isSidechain: false,
        message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: 'toolu_bash', content: 'moved to background' }] },
        sessionId: 'claude-session-id',
      } as any);
      expect(onThinkingChange).toHaveBeenLastCalledWith(true);
      expect(observeLifecycle).toHaveBeenCalledWith({ type: 'turn_state', state: 'running' });

      bridge.observeTranscript({
        type: 'assistant',
        uuid: 'main-tool-use',
        isSidechain: false,
        message: { role: 'assistant', stop_reason: 'tool_use', content: [{ type: 'tool_use', id: 'toolu_ls', name: 'Bash', input: {} }] },
        sessionId: 'claude-session-id',
      } as any);
      expect(onThinkingChange).toHaveBeenCalledTimes(1);

      hook({ hook_event_name: 'Stop', session_id: 'claude-session-id' });
      await vi.waitFor(() => {
        expect(onReady).toHaveBeenCalledTimes(1);
      });
      expect(onThinkingChange).toHaveBeenLastCalledWith(false);
    } finally {
      bridge.dispose();
    }
  });

  it.each([
    { screen: 'still generating', running: true },
    { screen: 'idle at its prompt', running: false },
  ])('reads whether Claude is mid-turn when this runner starts observing a terminal $screen', async ({ running }) => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const onThinkingChange = vi.fn();
    const onReady = vi.fn();
    const isTurnRunningOnScreen = vi.fn().mockResolvedValue(running);
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle: vi.fn(),
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(true),
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      onThinkingChange,
      onReady,
      isTurnRunningOnScreen,
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      await vi.waitFor(() => {
        expect(isTurnRunningOnScreen).toHaveBeenCalledTimes(1);
      });
      await new Promise((resolve) => setTimeout(resolve, 0));
      if (!running) {
        expect(onThinkingChange).not.toHaveBeenCalled();
        return;
      }
      expect(onThinkingChange).toHaveBeenLastCalledWith(true);

      hook({ hook_event_name: 'Stop', session_id: 'claude-session-id' });
      await vi.waitFor(() => {
        expect(onReady).toHaveBeenCalledTimes(1);
      });
      expect(onThinkingChange).toHaveBeenLastCalledWith(false);
    } finally {
      bridge.dispose();
    }
  });

  it('does not open a turn from a start-time screen read that a lifecycle event overtook', async () => {
    let subscribedHook: ((data: SessionHookData) => void) | undefined;
    const onThinkingChange = vi.fn();
    let resolveScreen: ((running: boolean) => void) | undefined;
    const bridge = createClaudeUnifiedHookLifecycleBridge({
      subscribeClaudeSessionHooks: (callback) => {
        subscribedHook = callback;
        return () => {
          subscribedHook = undefined;
        };
      },
      arbiter: {
        observeLifecycle: vi.fn(),
        confirmPromptAcceptedByProvider: vi.fn().mockResolvedValue(true),
        drainWhenSafe: vi.fn().mockResolvedValue(undefined),
      },
      completionQuiescenceMs: 0,
      onThinkingChange,
      onReady: vi.fn(),
      isTurnRunningOnScreen: () => new Promise<boolean>((resolve) => {
        resolveScreen = resolve;
      }),
    });

    try {
      bridge.start({ abortSignal: new AbortController().signal });
      const hook = subscribedHook;
      if (typeof hook !== 'function') throw new Error('Claude session hook subscription was not registered');

      // The turn the screen showed ends before the read returns.
      hook({ hook_event_name: 'Stop', session_id: 'claude-session-id' });
      await new Promise((resolve) => setTimeout(resolve, 0));
      onThinkingChange.mockClear();
      resolveScreen?.(true);
      await new Promise((resolve) => setTimeout(resolve, 0));

      expect(onThinkingChange).not.toHaveBeenCalled();
    } finally {
      bridge.dispose();
    }
  });
});
