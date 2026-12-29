import type { Metadata } from '@/api/types';
import { logger } from '@/ui/logger';

import { reconcileClaudeSessionModelsState } from '../sessionModels/reconcileClaudeSessionModelsState';
import { resolveClaudeEffortLevelsFromModelDescriptor } from '../models/resolveClaudeModelCatalog';
import { isCuratedClaudeModelId, resolveClaudeEffortLevelsForModel } from '../utils/claudeEffort';
import { probeClaudeInstalledRuntimeCapabilities, type ClaudeInstalledRuntimeCapabilities } from './probeClaudeInstalledRuntimeCapabilities';
import { resolveClaudeSessionModelsState } from './resolveClaudeSessionModelsState';

/** Options that only exist while the installed CLI can apply `--effort`. */
type EffortDependentOptionId = 'reasoning_effort' | 'ultracode';

/**
 * Drop effort-dependent overrides the selected model or the installed CLI is known not to have.
 *
 * Hiding the controls from `sessionModelsV1` is not enough: the composer emits whatever overrides
 * are in metadata regardless of which options are advertised, and treats them as non-steerable — so
 * a stale `ultracode` would keep riding later prompts and could push a busy send down the
 * "provider config change refused" path.
 *
 * Only what is known: a model newer than the static table on a start without the Models API (an
 * expired token, no network), or a capability probe that timed out, says nothing about the model.
 * Dropping the user's level then lost it at every such start.
 */
function withoutUnsupportedEffortDependentOverrides(
  prev: Metadata,
  unsupportedOptionIds: readonly EffortDependentOptionId[],
): Metadata {
  if (unsupportedOptionIds.length === 0) return prev;

  const next = { ...prev };
  let changed = false;

  for (const key of ['sessionConfigOptionOverridesV1', 'acpConfigOptionOverridesV1'] as const) {
    const state = prev[key];
    const overrides = state?.overrides;
    if (!overrides) continue;
    if (!unsupportedOptionIds.some((id) => id in overrides)) continue;

    const retained = Object.fromEntries(
      Object.entries(overrides).filter(
        ([id]) => !unsupportedOptionIds.includes(id as EffortDependentOptionId),
      ),
    );
    next[key] = { ...state, overrides: retained };
    changed = true;
  }

  return changed ? next : prev;
}

export async function publishClaudeSessionModelsMetadataBestEffort(params: Readonly<{
  cwd: string;
  timeoutMs: number;
  currentModelId: string;
  reconcileModels?: typeof reconcileClaudeSessionModelsState;
  accountSettings?: Readonly<Record<string, unknown>> | null;
  session: Readonly<{
    ensureMetadataSnapshot: (opts: Readonly<{ timeoutMs: number }>) => Promise<unknown>;
    updateMetadata: (updater: (prev: Metadata) => Metadata) => Promise<void>;
  }>;
  nowMs?: () => number;
  probeInstalledRuntimeCapabilities?: (
    params: Readonly<{ cwd: string; timeoutMs: number }>,
  ) => Promise<ClaudeInstalledRuntimeCapabilities>;
}>): Promise<void> {
  const currentModelId = String(params.currentModelId ?? '').trim();
  if (!currentModelId) return;

  const snapshot = await params.session.ensureMetadataSnapshot({ timeoutMs: 60_000 }).catch(() => null);
  if (!snapshot) return;

  const installedCapabilities = await (params.probeInstalledRuntimeCapabilities ?? probeClaudeInstalledRuntimeCapabilities)(
    { cwd: params.cwd, timeoutMs: params.timeoutMs },
  ).catch(() => null);
  if (!installedCapabilities) return;

  const state = await resolveClaudeSessionModelsState({
    cwd: params.cwd,
    timeoutMs: params.timeoutMs,
    currentModelId,
    nowMs: params.nowMs ?? (() => Date.now()),
    accountSettings: params.accountSettings,
    probeInstalledRuntimeCapabilities: async () => installedCapabilities,
  }).catch(() => null);
  if (!state) return;

  const selectedModel = state.availableModels.find(
    (model) => model.id === currentModelId || model.extendedContextModelId === currentModelId,
  );
  // Membership is not capability evidence for bare aliases. Use the same model policy as launch,
  // including curated models that deliberately reject effort and discovered models' reported tiers.
  const effortLevels = resolveClaudeEffortLevelsForModel(
    currentModelId, resolveClaudeEffortLevelsFromModelDescriptor(selectedModel),
  );
  // The options a list carries are already filtered by the installed CLI, so they say something
  // about the model only when that CLI takes `--effort`. `updatedAt` is zero for the static list.
  const effortLevelsAreKnown = isCuratedClaudeModelId(currentModelId)
    || (state.updatedAt > 0 && selectedModel !== undefined && installedCapabilities.supportsEffort);
  const runtimeIsKnown = installedCapabilities.conclusive !== false;
  const unsupportedOptionIds: EffortDependentOptionId[] = [];
  if ((runtimeIsKnown && !installedCapabilities.supportsEffort) || (effortLevelsAreKnown && effortLevels.length === 0)) {
    unsupportedOptionIds.push('reasoning_effort');
  }
  if (
    (runtimeIsKnown && !(installedCapabilities.supportsEffort && installedCapabilities.supportsUltracode))
    || (effortLevelsAreKnown && !effortLevels.includes('xhigh'))
  ) {
    unsupportedOptionIds.push('ultracode');
  }

  try {
    await params.session.updateMetadata((prev) => {
      const base = withoutUnsupportedEffortDependentOverrides(prev, unsupportedOptionIds);
      const reconciled = (params.reconcileModels ?? reconcileClaudeSessionModelsState)({
        metadata: base,
        incomingState: state,
        source: 'catalog',
      });
      return {
        ...base,
        sessionModelsV1: reconciled,
        acpSessionModelsV1: reconciled,
      };
    });
  } catch (error) {
    logger.debug('[claude] Failed to publish session models metadata (non-fatal)', error);
  }
}
