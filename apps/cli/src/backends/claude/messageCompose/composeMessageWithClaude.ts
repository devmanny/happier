import { homedir } from 'node:os';

import { createExecutionRunPermissionHandler } from '@/agent/executionRuns/policy/executionRunPermissionDecision';
import { runEphemeralExecutionRunTextPrompt } from '@/agent/executionRuns/runtime/runEphemeralExecutionRunTextPrompt';

import { ClaudeSdkAgentBackend } from '../sdkAgentBackend/ClaudeSdkAgentBackend';
import { readClaudeWritingStyle } from './readClaudeWritingStyle';

/** Someone is waiting with a keyboard open: the quickest model that still sounds like the user. */
const MODEL = 'sonnet';
const EFFORT = 'low';

const INSTRUCTIONS = `You write chat messages for the user, who dictates to you. They read what you write and send it themselves, as their own words.

You receive what they said out loud. Usually it tells you what to say to someone ("tell him I'll be late", "dile que no puedo"); sometimes it already is the message. It can have filler words, repetitions and corrections halfway ("tomorrow, no, Friday"): keep only what they ended up meaning.

Write that message, to that person, in the first person, ready to send:
- Only what they asked to say. Never add reasons, times, apologies, promises, greetings or thanks they didn't say.
- In the language they dictated in, unless they ask for another one ("in English", "en inglés"). Asking for a language is an instruction for you, not part of the message.
- It goes into one text field: at most one line per idea, without blank lines.

Answer with the text of the message and nothing else: no quotes, no explanation, no signature, no alternatives.`;

/** After the style on purpose: said before it, a voice that "starts in lowercase" won over them. */
const ABOVE_THE_STYLE = `Whatever the style says:
- In English the pronoun I is a capital letter: I, I'm, I'll, I've, I'd.
- A greeting, a "please" or a "thank you" goes in only if they dictated it.`;

function systemPrompt(style: string | null): string {
  const parts = style ? [INSTRUCTIONS, `This is how the user writes:\n\n${style}`, ABOVE_THE_STYLE] : [INSTRUCTIONS, ABOVE_THE_STYLE];
  return parts.join('\n\n');
}

/**
 * The English pronoun opening a line, which a voice that "starts in lowercase" got as "i" every time,
 * whatever the instructions said. Only there: inside a line "i" is a word in other languages.
 */
function withCapitalOpeningI(text: string): string {
  return text.replace(/^i(?=['’\s])/gmu, 'I');
}

/** The message the user's dictation asks for, in their style; throws when Claude doesn't answer. */
export async function composeMessageWithClaude(dictation: string): Promise<string> {
  const style = await readClaudeWritingStyle(process.env);
  const cwd = homedir();
  const text = await runEphemeralExecutionRunTextPrompt({
    cwd,
    sessionId: 'message-compose',
    backendId: 'claude',
    modelId: MODEL,
    permissionMode: 'no_tools',
    intent: 'message_compose',
    prompt: `What the user dictated:\n${dictation}`,
    createBackend: () => new ClaudeSdkAgentBackend({
      cwd,
      modelId: MODEL,
      permissionHandler: createExecutionRunPermissionHandler({ backendId: 'claude', permissionMode: 'no_tools' }),
      textOnly: { systemPrompt: systemPrompt(style), effort: EFFORT },
    }),
  });
  return withCapitalOpeningI(text);
}
