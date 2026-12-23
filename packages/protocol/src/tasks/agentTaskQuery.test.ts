import { describe, expect, it } from 'vitest';

import type { AgentTaskV1 } from './agentTask.js';
import { describeAgentTask, describeAgentTaskRow, selectAgentTasks } from './agentTaskQuery.js';

const HOUR = 3_600_000;
const at = (ms: number) => `@${ms}`;

function task(overrides: Partial<AgentTaskV1> = {}): AgentTaskV1 {
  return {
    v: 1,
    id: 't1',
    title: 'Revisar TestFlight',
    assignee: { kind: 'user' },
    status: 'todo',
    threads: [],
    log: [],
    createdAt: 0,
    updatedAt: 0,
    ...overrides,
  };
}

const ids = (tasks: readonly AgentTaskV1[]) => tasks.map((entry) => entry.id);

describe('listing tasks', () => {
  const tasks = [
    task({ id: 'later', dueAt: 9 * HOUR, createdAt: 1 }),
    task({ id: 'done', status: 'done', updatedAt: 5 }),
    task({ id: 'undated', createdAt: 2 }),
    task({ id: 'overdue', status: 'blocked', dueAt: 1 * HOUR, createdAt: 3 }),
    task({ id: 'archived', status: 'blocked', archivedAt: 7, updatedAt: 7 }),
  ];

  it('keeps the open tasks unless told otherwise, the most pressing first', () => {
    expect(ids(selectAgentTasks(tasks, {}))).toEqual(['overdue', 'later', 'undated']);
  });

  it('lists the closed ones, done or archived, the latest change first, and everything on request', () => {
    expect(ids(selectAgentTasks(tasks, { state: 'closed' }))).toEqual(['archived', 'done']);
    expect(ids(selectAgentTasks(tasks, { state: 'all' }))).toEqual(['overdue', 'later', 'undated', 'archived', 'done']);
  });

  it('filters by one status among the tasks that are not archived', () => {
    expect(ids(selectAgentTasks(tasks, { state: 'blocked' }))).toEqual(['overdue']);
    expect(ids(selectAgentTasks(tasks, { state: 'done' }))).toEqual(['done']);
  });

  it('filters by who has the task: an exact assignee, or what a thread works', () => {
    const owned = [
      task({ id: 'user' }),
      task({ id: 'mateo', assignee: { kind: 'agent', agentId: 'a-mateo' } }),
      task({ id: 'leo', assignee: { kind: 'agent', agentId: 'a-leo' } }),
      task({ id: 'session', assignee: { kind: 'session', sessionId: 's1' } }),
    ];
    expect(ids(selectAgentTasks(owned, { assignee: { kind: 'user' } }))).toEqual(['user']);
    expect(ids(selectAgentTasks(owned, { assignee: { kind: 'agent', agentId: 'a-leo' } }))).toEqual(['leo']);
    expect(ids(selectAgentTasks(owned, { assignee: { kind: 'session', sessionId: 's1' } }))).toEqual(['session']);
    expect(ids(selectAgentTasks(owned, { workedBy: { agentId: 'a-mateo', sessionId: 's1' } }))).toEqual(['mateo', 'session']);
  });

  it('finds the tasks holding every word asked for, whatever the case or accents, wherever it is written', () => {
    const written = [
      task({ id: 'title', title: 'Factura de Pollo Pepe' }),
      task({ id: 'description', description: 'Pedirle a Mario la FACTURA del pollo' }),
      task({ id: 'comment', log: [{ at: 1, by: { kind: 'user' }, text: 'Ya llegó la factura; falta el pollo' }] }),
      task({ id: 'source', title: 'Pollo', source: { kind: 'email', label: 'Factura 882', url: 'https://mail.example/msg/9' } }),
      task({ id: 'other', title: 'Factura de luz' }),
    ];
    expect(ids(selectAgentTasks(written, { query: 'pollo factura' })).sort()).toEqual(['comment', 'description', 'source', 'title']);
    expect(ids(selectAgentTasks(written, { query: 'LLEGO' }))).toEqual(['comment']);
    expect(ids(selectAgentTasks(written, { query: 'msg/9' }))).toEqual(['source']);
  });
});

describe('reading a task', () => {
  it('gives the task as stored, with its history, every instant in the reader\'s format', () => {
    const stored = {
      ...task({
        id: 't9',
        title: 'Dentista',
        description: 'Confirmar la cita',
        status: 'blocked',
        startAt: 2 * HOUR,
        dueAt: 5 * HOUR,
        source: { kind: 'chat', label: 'WhatsApp · Wendoline', url: 'https://wa.me/msg/1', sessionId: 's1' },
        threads: ['s1'],
        createdBy: { kind: 'agent', agentId: 'a-mateo', sessionId: 's1' },
        createdAt: 10,
        updatedAt: 30,
        log: [
          { at: 20, by: { kind: 'agent', agentId: 'a-mateo', sessionId: 's1' }, status: 'blocked', text: 'Falta la dirección' },
          { at: 30, by: { kind: 'user' }, text: 'Es en Polanco' },
        ],
        occurrences: [{ id: 'run1', startedAt: 40, finishedAt: 50, status: 'completed', note: 'Sin errores' }],
        notifiedV1: { dueSoonAt: 25 },
      }),
      // A field a newer build wrote is part of the task too.
      waitingOn: 'Mario',
    };

    expect(describeAgentTask(stored as AgentTaskV1, 3 * HOUR, at)).toEqual({
      v: 1,
      id: 't9',
      title: 'Dentista',
      status: 'blocked',
      assignee: { kind: 'user' },
      description: 'Confirmar la cita',
      startAt: `@${2 * HOUR}`,
      dueAt: `@${5 * HOUR}`,
      due: 'due in 2 h',
      source: { kind: 'chat', label: 'WhatsApp · Wendoline', url: 'https://wa.me/msg/1', sessionId: 's1' },
      threads: ['s1'],
      createdBy: { kind: 'agent', agentId: 'a-mateo', sessionId: 's1' },
      waitingOn: 'Mario',
      createdAt: '@10',
      updatedAt: '@30',
      occurrences: [{ id: 'run1', startedAt: '@40', finishedAt: '@50', status: 'completed', note: 'Sin errores' }],
      notifiedV1: { dueSoonAt: '@25' },
      log: [
        { at: '@20', by: { kind: 'agent', agentId: 'a-mateo', sessionId: 's1' }, status: 'blocked', text: 'Falta la dirección' },
        { at: '@30', by: { kind: 'user' }, text: 'Es en Polanco' },
      ],
    });
  });

  it('says how far the due date is only while the task is open', () => {
    expect(describeAgentTask(task({ dueAt: HOUR }), 3 * HOUR, at).due).toBe('overdue by 2 h');
    expect(describeAgentTask(task({ dueAt: HOUR, status: 'done' }), 3 * HOUR, at)).not.toHaveProperty('due');
  });

  it('describes a task in a listing by what tells it apart', () => {
    expect(describeAgentTaskRow(task({
      id: 't2',
      title: 'Cable',
      status: 'in_progress',
      description: 'USB-C de dos metros',
      dueAt: 5 * HOUR,
      updatedAt: 30,
      source: { kind: 'chat', label: 'WhatsApp · Wendoline' },
      log: [{ at: 20, by: { kind: 'user' }, text: 'Ya lo pedí' }, { at: 30, by: { kind: 'user' }, status: 'in_progress' }],
    }), 3 * HOUR, at)).toEqual({
      id: 't2',
      title: 'Cable',
      status: 'in_progress',
      assignee: { kind: 'user' },
      dueAt: `@${5 * HOUR}`,
      due: 'due in 2 h',
      source: 'WhatsApp · Wendoline',
      comments: 1,
      updatedAt: '@30',
    });
    expect(describeAgentTaskRow(task({ archivedAt: 7, updatedAt: 7 }), 0, at)).toEqual({
      id: 't1',
      title: 'Revisar TestFlight',
      status: 'todo',
      assignee: { kind: 'user' },
      archived: true,
      updatedAt: '@7',
    });
  });
});
