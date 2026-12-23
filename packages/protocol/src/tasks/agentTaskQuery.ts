import { matchEveryQueryTerm } from '../text/queryTerms.js';
import {
  AGENT_TASK_STATUSES,
  compareOpenAgentTasks,
  describeTaskDue,
  isAgentTaskOpen,
  isAgentTaskWorkedBy,
  type AgentTaskAssignee,
  type AgentTaskV1,
  type AgentTaskWorker,
} from './agentTask.js';

/**
 * Looking tasks up after the fact (`tarea_listar`, `tarea_leer`): the turn-start board only shows a
 * thread's own open tasks, so this is how anyone checks the rest, the closed ones included.
 */

/** Which tasks a listing keeps: open, closed (done or archived), all, or one status among those not archived. */
export const AGENT_TASK_LIST_STATES = ['open', 'closed', 'all', ...AGENT_TASK_STATUSES] as const;
export type AgentTaskListState = (typeof AGENT_TASK_LIST_STATES)[number];

export type AgentTaskSelection = Readonly<{
  /** Open ones when absent. */
  state?: AgentTaskListState;
  /** Exactly who it is for. */
  assignee?: AgentTaskAssignee;
  /** What this thread works: its agent's tasks and its session's. */
  workedBy?: AgentTaskWorker;
  /** Words that must all appear in what the task says (case and accents ignored). */
  query?: string;
}>;

function isInState(task: AgentTaskV1, state: AgentTaskListState): boolean {
  if (state === 'all') return true;
  if (state === 'open') return isAgentTaskOpen(task);
  if (state === 'closed') return !isAgentTaskOpen(task);
  return task.status === state && task.archivedAt === undefined;
}

function isSameAssignee(a: AgentTaskAssignee, b: AgentTaskAssignee): boolean {
  if (a.kind === 'user') return b.kind === 'user';
  if (a.kind === 'agent') return b.kind === 'agent' && a.agentId === b.agentId;
  return b.kind === 'session' && a.sessionId === b.sessionId;
}

/** Everything written on a task that someone might remember it by. */
function searchableText(task: AgentTaskV1): string {
  const assignee = task.assignee;
  return [
    task.title,
    task.description,
    task.source?.label,
    task.source?.url,
    task.directory,
    assignee.kind === 'agent' ? assignee.name : assignee.kind === 'session' ? assignee.title : undefined,
    ...task.log.map((entry) => entry.text),
    ...(task.occurrences ?? []).map((entry) => entry.note),
  ].filter(Boolean).join('\n');
}

/** The tasks a selection keeps: open ones first, in the board's order, then closed ones, the latest change first. */
export function selectAgentTasks(tasks: readonly AgentTaskV1[], selection: AgentTaskSelection): AgentTaskV1[] {
  const { assignee, workedBy } = selection;
  const state = selection.state ?? 'open';
  const matches = selection.query ? matchEveryQueryTerm(selection.query) : null;
  const kept = tasks.filter((task) => isInState(task, state)
    && (!assignee || isSameAssignee(task.assignee, assignee))
    && (!workedBy || isAgentTaskWorkedBy(task.assignee, workedBy))
    && (!matches || matches(searchableText(task))));
  return [
    ...kept.filter(isAgentTaskOpen).sort(compareOpenAgentTasks),
    ...kept.filter((task) => !isAgentTaskOpen(task)).sort((a, b) => b.updatedAt - a.updatedAt),
  ];
}

/** How an instant (epoch ms) is written for whoever reads the task. */
export type FormatTaskInstant = (ms: number) => string;

function withInstants(value: Record<string, unknown>, keys: readonly string[], formatInstant: FormatTaskInstant): Record<string, unknown> {
  const next = { ...value };
  for (const key of keys) {
    const instant = next[key];
    if (typeof instant === 'number') next[key] = formatInstant(instant);
  }
  return next;
}

function describeOpenTaskDue(task: AgentTaskV1, now: number): { due?: string } {
  const due = isAgentTaskOpen(task) ? describeTaskDue(task, now) : null;
  return due ? { due } : {};
}

/**
 * A task as stored, nothing left out (fields a newer build wrote included), with every instant
 * written for the reader and, while it is open, how far its due date is.
 */
export function describeAgentTask(task: AgentTaskV1, now: number, formatInstant: FormatTaskInstant): Record<string, unknown> {
  return {
    ...withInstants(task, ['startAt', 'dueAt', 'createdAt', 'updatedAt', 'archivedAt'], formatInstant),
    ...describeOpenTaskDue(task, now),
    log: task.log.map((entry) => withInstants(entry, ['at'], formatInstant)),
    ...(task.occurrences
      ? { occurrences: task.occurrences.map((entry) => withInstants(entry, ['dueAt', 'startedAt', 'finishedAt'], formatInstant)) }
      : {}),
    ...(task.scheduledStartV1 ? { scheduledStartV1: withInstants(task.scheduledStartV1, ['at'], formatInstant) } : {}),
    ...(task.notifiedV1 ? { notifiedV1: withInstants(task.notifiedV1, ['dueSoonAt', 'overdueAt'], formatInstant) } : {}),
  };
}

/** A task in a listing: what tells it apart from the others. The whole task is `describeAgentTask`. */
export function describeAgentTaskRow(task: AgentTaskV1, now: number, formatInstant: FormatTaskInstant): Record<string, unknown> {
  const source = task.source?.label ?? task.source?.url;
  const comments = task.log.filter((entry) => entry.text).length;
  return {
    id: task.id,
    title: task.title,
    status: task.status,
    assignee: task.assignee,
    ...(task.dueAt !== undefined ? { dueAt: formatInstant(task.dueAt) } : {}),
    ...describeOpenTaskDue(task, now),
    ...(source ? { source } : {}),
    ...(comments > 0 ? { comments } : {}),
    ...(task.archivedAt !== undefined ? { archived: true } : {}),
    updatedAt: formatInstant(task.updatedAt),
  };
}
