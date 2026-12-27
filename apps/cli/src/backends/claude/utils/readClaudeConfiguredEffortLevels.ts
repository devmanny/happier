import { readFile } from 'node:fs/promises';
import { join } from 'node:path';

function readObject(value: unknown): Record<string, unknown> | null {
  return Boolean(value) && typeof value === 'object' && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : null;
}

/**
 * The effort Claude Code's user settings start each model with (`modelSettings[<id>].effortLevel`).
 *
 * Read only to show the level a launch without `--effort` really gets; Claude Code applies it by
 * itself. The general `effortLevel` is left out: Claude Code doesn't apply it to every model.
 * A missing or unusable file configures nothing.
 */
export async function readClaudeConfiguredEffortLevels(claudeConfigDir: string): Promise<ReadonlyMap<string, string>> {
  const levels = new Map<string, string>();
  try {
    const settings = readObject(JSON.parse(await readFile(join(claudeConfigDir, 'settings.json'), 'utf8')));
    for (const [modelId, raw] of Object.entries(readObject(settings?.modelSettings) ?? {})) {
      const level = readObject(raw)?.effortLevel;
      if (typeof level === 'string') levels.set(modelId.trim().toLowerCase(), level.trim().toLowerCase());
    }
  } catch {
    // Nothing configured that can be known from here.
  }
  return levels;
}
