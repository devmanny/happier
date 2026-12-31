import { homedir } from 'node:os';

import type { MessageComposeRequestV1 } from '@happier-dev/protocol';

import { createExecutionRunPermissionHandler } from '@/agent/executionRuns/policy/executionRunPermissionDecision';
import { runEphemeralExecutionRunTextPrompt } from '@/agent/executionRuns/runtime/runEphemeralExecutionRunTextPrompt';

import { ClaudeSdkAgentBackend } from '../sdkAgentBackend/ClaudeSdkAgentBackend';
import { readClaudeWritingStyle } from './readClaudeWritingStyle';

/** Someone is waiting with a keyboard open: the quickest model that still sounds like the user. */
const MODEL = 'sonnet';
const EFFORT = 'low';

const INSTRUCTIONS = `You write chat messages for the user. They read what you write and send it themselves, as their own words.

You receive one of these:
- What they dictated. Usually it tells you what to say to someone ("tell him I'll be late", "dile que no puedo"); sometimes it already is the message. Write that message.
- A message already written, and what they say about it ("simpler", "no, add that I'm stopping for gas", "leave it as it was"). Make that change and leave the rest of the message as it is, their own edits included.

Everything they say is spoken: it can have filler words, repetitions and corrections halfway. Keep only what they ended up meaning ("tomorrow no Friday" and "a las cuatro no a las cinco" mean Friday and five).

The message goes to that person, in the first person, ready to send:
- Only what they asked to say. Never add reasons, times, apologies, promises, greetings or thanks they didn't say.
- In the language they dictated in, or the message is in, unless they ask for another one ("in English", "en inglés"). Asking for a language or a change is an instruction for you, not part of the message.
- It goes into one text field: at most one line per idea, without blank lines.

Answer with the text of the whole message and nothing else: no quotes, no explanation, no signature, no alternatives.`;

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

function prompt(request: MessageComposeRequestV1): string {
  if (!request.change) return `What the user dictated:\n${request.draft}`;
  const earlier = (request.earlier ?? []).map((version, index) => `Version ${index + 1}:\n${version}`);
  return [
    ...(earlier.length > 0 ? [`What the message was before, oldest first (the first is what they dictated):\n\n${earlier.join('\n\n')}`] : []),
    `The message now:\n${request.draft}`,
    `What the user says about it:\n${request.change}`,
  ].join('\n\n');
}

/** The message the request asks for, in the user's style; throws when Claude doesn't answer. */
export async function composeMessageWithClaude(request: MessageComposeRequestV1): Promise<string> {
  const style = await readClaudeWritingStyle(process.env);
  const cwd = homedir();
  const text = await runEphemeralExecutionRunTextPrompt({
    cwd,
    sessionId: 'message-compose',
    backendId: 'claude',
    modelId: MODEL,
    permissionMode: 'no_tools',
    intent: 'message_compose',
    prompt: prompt(request),
    createBackend: () => new ClaudeSdkAgentBackend({
      cwd,
      modelId: MODEL,
      permissionHandler: createExecutionRunPermissionHandler({ backendId: 'claude', permissionMode: 'no_tools' }),
      textOnly: { systemPrompt: systemPrompt(style), effort: EFFORT },
    }),
  });
  return withCapitalOpeningI(text);
}
