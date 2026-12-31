import { readFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join } from 'node:path';

import { resolveClaudeConfigDirOverride } from '../utils/resolveClaudeConfigDirOverride';

/**
 * How the user writes, as Claude keeps it in their `my-writing-style` skill; null without one. Only
 * the description of the voice: the skill's steps for an agent (show the draft, ask about it, update
 * the profile) begin at "Applying this profile".
 */
export async function readClaudeWritingStyle(env: NodeJS.ProcessEnv): Promise<string | null> {
  const configDir = resolveClaudeConfigDirOverride(env) ?? join(homedir(), '.claude');
  let skill: string;
  try {
    skill = await readFile(join(configDir, 'skills', 'my-writing-style', 'SKILL.md'), 'utf8');
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === 'ENOENT') return null;
    throw error;
  }
  const style = skill
    .replace(/^---\r?\n[\s\S]*?\r?\n---\r?\n/u, '')
    .split(/^## Applying this profile\b/mu)[0]!
    .trim();
  return style.length > 0 ? style : null;
}
