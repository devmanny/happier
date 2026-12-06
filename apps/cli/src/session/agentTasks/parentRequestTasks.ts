import { createHash } from 'node:crypto';

import {
  applyAgentTaskUpdate,
  isAgentTaskOpen,
  isAskUserQuestionToolName,
  normalizeStructuredQuestionDescriptors,
} from '@happier-dev/protocol';

import type { AgentRequestKind } from '@/agent/permissions/requestKind';
import { getSessionNotificationTitle } from '@/agent/runtime/readyNotificationContext';

import { callerParentSessionId } from './runAgentTaskTool';
import { getAgentTasks, type AgentTasksContext } from './startAgentTasks';

export type ParentRequest = Readonly<{
  requestId: string;
  requestKind: AgentRequestKind;
  toolName: string;
  toolInput: unknown;
  /** The request as the user sees it (`summarizeToolInputForNotification`). */
  toolDetails: string | null;
}>;

/** The requests each runner put on a parent's board, so settling any other request writes nothing. */
const openedByContext = new WeakMap<AgentTasksContext, Set<string>>();

/** The same id on every publish of one request, so a republish after a reconnect finds its task. */
function requestTaskId(sessionId: string, requestId: string): string {
  const hex = createHash('sha256').update(`session-request\0${sessionId}\0${requestId}`).digest('hex');
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20, 32)}`;
}

/** The questions themselves, not their short headers: what the parent has to relay. */
function questionsAsked(toolInput: unknown): string | null {
  const questions = toolInput && typeof toolInput === 'object' ? (toolInput as { questions?: unknown }).questions : undefined;
  const normalized = normalizeStructuredQuestionDescriptors(questions);
  if (!normalized.ok) return null;
  const asked = normalized.questions.map((question) => (question.question ?? question.header)?.trim()).filter(Boolean);
  return asked.length > 0 ? asked.join(' / ') : null;
}

function requestTitle(request: ParentRequest): string {
  const asked = isAskUserQuestionToolName(request.toolName) ? questionsAsked(request.toolInput) : null;
  if (asked) return `Answer: ${asked}`;
  const summary = request.toolDetails?.split('\n').map((line) => line.trim()).find(Boolean);
  const verb = request.requestKind === 'permission' ? 'Approve' : 'Respond to';
  return `${verb} ${request.toolName}${summary ? `: ${summary}` : ''}`;
}

/**
 * A child session stopped on a permission or a question that only the user can answer: it goes on
 * the parent's board as a task from the child, so the parent tells the user even when other notices
 * bury the child's, and `closeParentRequestTask` closes it once it is answered.
 */
export function openParentRequestTask(sessionId: string, request: ParentRequest): void {
  const tasks = getAgentTasks(sessionId);
  const parentSessionId = tasks ? callerParentSessionId(tasks.caller) : null;
  if (!tasks || !parentSessionId) return;
  let opened = openedByContext.get(tasks);
  if (!opened) openedByContext.set(tasks, opened = new Set());
  opened.add(request.requestId);

  const childTitle = getSessionNotificationTitle(tasks.caller.readMetadata);
  const answer = request.requestKind === 'permission' ? 'approves or denies it' : 'answers it';
  const description = [
    `Session ${childTitle ? `“${childTitle}” ` : ''}(${sessionId}) is stopped until the user ${answer} in the Happier app, in that session; only the user can. Tell them. This task closes by itself once it is answered.`,
    request.toolDetails,
  ].filter(Boolean).join('\n\n');
  tasks.run('open parent request task', () => tasks.store.createWithId(requestTaskId(sessionId, request.requestId), {
    title: requestTitle(request),
    description,
    status: 'todo',
    assignee: { kind: 'session', sessionId: parentSessionId },
    source: { kind: 'session', sessionId, ...(childTitle ? { label: childTitle } : {}) },
    createdBy: { kind: 'session', sessionId },
    threads: [],
  }));
}

/** The request was answered, denied or canceled: its task on the parent's board is done. */
export function closeParentRequestTask(sessionId: string, requestId: string): void {
  const tasks = getAgentTasks(sessionId);
  if (!tasks || !openedByContext.get(tasks)?.delete(requestId)) return;
  tasks.run('close parent request task', () => tasks.store.update(requestTaskId(sessionId, requestId), (task, now) => (
    isAgentTaskOpen(task) ? applyAgentTaskUpdate(task, { status: 'done', by: { kind: 'session', sessionId } }, now) : task
  )));
}
