import { describe, expect, it } from 'vitest';

import { openAccountScopedBlobCiphertext, parseAgentTaskV1 } from '@happier-dev/protocol';

import { ACCOUNT_KV_LIST_MAX_ROWS } from '@/api/kv/accountKvHttpTransport';
import { createInMemoryAccountKv } from '@/api/kv/inMemoryAccountKv.testkit';

import { AgentTaskStore } from './agentTaskStore';
import { runAgentTaskTool } from './runAgentTaskTool';

const material = { type: 'dataKey', machineKey: new Uint8Array(32).fill(4) } as const;

function setup() {
  const kv = createInMemoryAccountKv();
  let ids = 0;
  const store = new AgentTaskStore({ transport: kv.transport, material, now: () => 1_000, newId: () => `t${++ids}` });
  const read = (id: string) => {
    const value = kv.rows.get(`task/${id}`)?.value;
    return value ? parseAgentTaskV1(openAccountScopedBlobCiphertext({ kind: 'agent_task', material, ciphertext: value })?.value) : null;
  };
  return { kv, store, read };
}

const mateo = { agent: { id: 'a-mateo', name: 'Mateo', emoji: '🤖' }, sessionId: 's1' };

describe('runAgentTaskTool', () => {
  it('lets an agent leave the user a task with a due date and a link to where it came from', async () => {
    const { store, read } = setup();
    const result = await runAgentTaskTool({ store, caller: mateo, operation: 'create', input: {
      title: 'Comprar el cable USB-C', assignee: 'user', dueAt: '2026-11-10T18:00:00-06:00',
      sourceKind: 'chat', sourceLabel: 'WhatsApp · Wendoline', sourceUrl: 'https://wa.me/msg/1',
    } });
    expect(result).toMatchObject({ ok: true, taskId: 't1' });
    expect(read('t1')).toMatchObject({
      title: 'Comprar el cable USB-C', assignee: { kind: 'user' }, status: 'todo',
      dueAt: Date.parse('2026-11-10T18:00:00-06:00'),
      source: { kind: 'chat', label: 'WhatsApp · Wendoline', url: 'https://wa.me/msg/1', sessionId: 's1' },
      createdBy: { kind: 'agent', agentId: 'a-mateo', sessionId: 's1' }, threads: [],
    });
  });

  it('lets a child session leave its parent a request, named after the child', async () => {
    const { store, read } = setup();
    const child = {
      agent: null, sessionId: 'child',
      readMetadata: () => ({ summary: { text: 'hoja-partidas' }, spawnedBySessionV1: { v: 1, parentSessionId: 'parent' } }),
    };
    const result = await runAgentTaskTool({ store, caller: child, operation: 'create', input: { title: 'Elegir el formato del folio', assignee: 'parent' } });
    expect(result).toMatchObject({ ok: true, assignee: { kind: 'session', sessionId: 'parent' } });
    expect(read('t1')).toMatchObject({ source: { kind: 'session', sessionId: 'child', label: 'hoja-partidas' }, threads: [] });

    const orphan = { agent: null, sessionId: 'top', readMetadata: () => ({}) };
    expect(await runAgentTaskTool({ store, caller: orphan, operation: 'create', input: { title: 'X', assignee: 'parent' } }))
      .toMatchObject({ ok: false });
  });

  it('links the creating session as a thread only when it works the task itself', async () => {
    const { store, read } = setup();
    const agenda = { agent: null, sessionId: 's9' };
    await runAgentTaskTool({ store, caller: mateo, operation: 'create', input: { title: 'Login' } });
    await runAgentTaskTool({ store, caller: mateo, operation: 'create', input: { title: 'Revisar', assignee: 'a-mateo' } });
    await runAgentTaskTool({ store, caller: mateo, operation: 'create', input: { title: 'Pruebas', assignee: 'a-leo' } });
    await runAgentTaskTool({ store, caller: agenda, operation: 'create', input: { title: 'Dentista', assignee: 'user' } });
    await runAgentTaskTool({ store, caller: agenda, operation: 'create', input: { title: 'Resumen', assignee: 'me' } });
    expect(['t1', 't2', 't3', 't4', 't5'].map((id) => read(id)?.threads)).toEqual([['s1'], ['s1'], [], [], ['s9']]);
    // The session it came from stays linked as its origin, not as a session that worked it.
    expect(read('t3')?.source).toEqual({ kind: 'session', sessionId: 's1' });
    expect(read('t4')?.source).toEqual({ kind: 'session', sessionId: 's9' });
  });

  it('links an updating session only when it works the task', async () => {
    const { store, read } = setup();
    const agenda = { agent: null, sessionId: 's9' };
    await runAgentTaskTool({ store, caller: agenda, operation: 'create', input: { title: 'Dentista', assignee: 'user' } });
    await runAgentTaskTool({ store, caller: agenda, operation: 'update', input: { taskId: 't1', status: 'blocked', comment: 'Falta la dirección' } });
    await runAgentTaskTool({ store, caller: mateo, operation: 'update', input: { taskId: 't1', comment: 'Le escribí al consultorio' } });
    expect(read('t1')).toMatchObject({ status: 'blocked', threads: [] });
    // Taking it over ("me") is working it.
    await runAgentTaskTool({ store, caller: mateo, operation: 'update', input: { taskId: 't1', assignee: 'me', status: 'in_progress' } });
    expect(read('t1')?.threads).toEqual(['s1']);
  });

  it('assigns "me" to the calling agent and refuses it for a session without one', async () => {
    const { store, read } = setup();
    await runAgentTaskTool({ store, caller: mateo, operation: 'create', input: { title: 'Notas', assignee: 'me' } });
    expect(read('t1')?.assignee).toEqual({ kind: 'agent', agentId: 'a-mateo', name: 'Mateo', emoji: '🤖' });
    // A session without an agent: "me" is the session itself.
    await runAgentTaskTool({ store, caller: { agent: null, sessionId: 's9' }, operation: 'create', input: { title: 'x', assignee: 'me' } });
    expect(read('t2')?.assignee).toEqual({ kind: 'session', sessionId: 's9' });
  });

  it('updates status with a comment, links the thread and rejects a bad date', async () => {
    const { store, read } = setup();
    await runAgentTaskTool({ store, caller: mateo, operation: 'create', input: { title: 'Login', assignee: 'me' } });
    const updated = await runAgentTaskTool({ store, caller: { ...mateo, sessionId: 's2' }, operation: 'update', input: {
      taskId: 't1', status: 'in_review', comment: 'Listo para revisar',
    } });
    expect(updated).toMatchObject({ ok: true, status: 'in_review' });
    expect(read('t1')).toMatchObject({ status: 'in_review', threads: ['s1', 's2'] });
    expect(read('t1')?.log.at(-1)).toMatchObject({ text: 'Listo para revisar', status: 'in_review', by: { kind: 'agent', agentId: 'a-mateo', sessionId: 's2' } });
    expect(await runAgentTaskTool({ store, caller: mateo, operation: 'update', input: { taskId: 't1', dueAt: 'mañana' } }))
      .toMatchObject({ ok: false, error: expect.stringContaining('dueAt') });
    expect(await runAgentTaskTool({ store, caller: mateo, operation: 'update', input: { taskId: 'missing', status: 'done' } }))
      .toMatchObject({ ok: false });
  });

  it('keeps a repeating task open: an agent\'s "done" becomes its occurrence\'s result, or is refused', async () => {
    const { store, read } = setup();
    const recurrence = { v: 1 as const, timezone: 'UTC', continuity: 'new_thread' as const, paused: false, rules: [{ id: 'r1', kind: 'weekly' as const, weekdays: [1], time: '09:00' }] };
    await store.create({ title: 'Revisión diaria', assignee: { kind: 'agent', agentId: 'a-mateo' }, status: 'in_progress', threads: ['s1'], recurrence,
      occurrences: [{ id: 'run1', startedAt: 1, sessionId: 's1', status: 'running' }] });

    const done = await runAgentTaskTool({ store, caller: mateo, operation: 'update', input: { taskId: 't1', status: 'done', comment: 'Sin errores hoy' } });
    expect(done).toMatchObject({ ok: true, status: 'in_progress', occurrence: { id: 'run1', status: 'completed' } });
    expect(done.message).toContain('repeats');
    expect(read('t1')).toMatchObject({ status: 'in_progress' });
    expect(read('t1')?.occurrences?.[0]).toMatchObject({ status: 'completed', note: 'Sin errores hoy' });
    expect(read('t1')?.log.at(-1)).toMatchObject({ text: 'Sin errores hoy' });

    // No occurrence of its own running: refused, task untouched.
    const refused = await runAgentTaskTool({ store, caller: { ...mateo, sessionId: 's9' }, operation: 'update', input: { taskId: 't1', status: 'done' } });
    expect(refused).toMatchObject({ ok: false, error: expect.stringContaining('only the user') });
    expect(read('t1')?.status).toBe('in_progress');
  });

  it('reads one task whole: what it asks, where it came from and its history, with dates as the tools take them', async () => {
    const { store, read } = setup();
    await runAgentTaskTool({ store, caller: mateo, operation: 'create', input: {
      title: 'Dentista', assignee: 'user', description: 'Confirmar la cita', dueAt: '2026-11-10T18:00:00-06:00',
      sourceKind: 'chat', sourceLabel: 'WhatsApp · Wendoline', sourceUrl: 'https://wa.me/msg/1',
    } });
    await runAgentTaskTool({ store, caller: mateo, operation: 'update', input: { taskId: 't1', status: 'blocked', comment: 'Falta la dirección' } });
    const before = read('t1');

    const result = await runAgentTaskTool({
      store, caller: { agent: null, sessionId: 's7' }, operation: 'read', input: { taskId: 't1' },
      now: () => Date.parse('2026-11-10T16:00:00-06:00'),
    }) as { ok: boolean; task: { dueAt: string; log: Array<{ at: string }> } };
    expect(result).toMatchObject({ ok: true, task: {
      id: 't1', title: 'Dentista', status: 'blocked', assignee: { kind: 'user' }, description: 'Confirmar la cita', due: 'due in 2 h',
      source: { kind: 'chat', label: 'WhatsApp · Wendoline', url: 'https://wa.me/msg/1', sessionId: 's1' },
      log: [{ status: 'blocked', text: 'Falta la dirección', by: { kind: 'agent', agentId: 'a-mateo', sessionId: 's1' } }],
    } });
    expect(result.task.dueAt).toMatch(/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[+-]\d{2}:\d{2}$/);
    expect(Date.parse(result.task.dueAt)).toBe(Date.parse('2026-11-10T18:00:00-06:00'));
    expect(Date.parse(result.task.log[0]!.at)).toBe(1_000);
    // Reading changes nothing: the reader is not linked to the task.
    expect(read('t1')).toEqual(before);

    expect(await runAgentTaskTool({ store, caller: mateo, operation: 'read', input: { taskId: 'missing' } }))
      .toEqual({ ok: false, error: 'task missing not found' });
    expect(await runAgentTaskTool({ store, caller: mateo, operation: 'read', input: {} })).toEqual({ ok: false, error: 'taskId is required' });
  });

  it('lists tasks by state, by who has them and by what they say, closed ones included', async () => {
    const { store } = setup();
    const agenda = { agent: null, sessionId: 's9' };
    await runAgentTaskTool({ store, caller: mateo, operation: 'create', input: { title: 'Login', assignee: 'me' } });
    await runAgentTaskTool({ store, caller: mateo, operation: 'create', input: { title: 'Comprar el cable', assignee: 'user', description: 'USB-C de dos metros' } });
    await runAgentTaskTool({ store, caller: agenda, operation: 'create', input: { title: 'Resumen', assignee: 'me' } });
    await runAgentTaskTool({ store, caller: mateo, operation: 'create', input: { title: 'Pagar la luz', assignee: 'user' } });
    await runAgentTaskTool({ store, caller: mateo, operation: 'update', input: { taskId: 't4', status: 'done', comment: 'Pagado; el cable sigue pendiente' } });

    const list = async (caller: typeof mateo | typeof agenda, input: Record<string, unknown>) =>
      await runAgentTaskTool({ store, caller, operation: 'list', input }) as { ok: boolean; total: number; tasks: Array<{ id: string; title: string }> };
    const titles = async (caller: typeof mateo | typeof agenda, input: Record<string, unknown>) => (await list(caller, input)).tasks.map((row) => row.title);

    expect(await list(mateo, {})).toMatchObject({ ok: true, total: 3, tasks: [{ id: 't1', status: 'todo' }, { id: 't2' }, { id: 't3' }] });
    expect(await titles(mateo, { assignee: 'user' })).toEqual(['Comprar el cable']);
    expect(await titles(mateo, { assignee: 'me' })).toEqual(['Login']);
    expect(await titles(agenda, { assignee: 'me' })).toEqual(['Resumen']);
    expect(await titles(mateo, { assignee: 'a-mateo' })).toEqual(['Login']);
    expect(await titles(mateo, { status: 'closed' })).toEqual(['Pagar la luz']);
    expect(await titles(mateo, { status: 'done' })).toEqual(['Pagar la luz']);
    expect(await titles(mateo, { status: 'all', query: 'CABLE' })).toEqual(['Comprar el cable', 'Pagar la luz']);

    expect(await list(mateo, { status: 'pending' })).toMatchObject({ ok: false });
  });

  it('returns a listing one page at a time, saying how much follows and where to go on', async () => {
    const { store } = setup();
    // Due on consecutive days, so the listing's order is theirs.
    for (let index = 1; index <= 51; index += 1) {
      await runAgentTaskTool({ store, caller: mateo, operation: 'create', input: {
        title: `Pendiente ${index}`, assignee: 'user', dueAt: new Date(Date.UTC(2026, 0, index)).toISOString(),
      } });
    }
    const list = async (input: Record<string, unknown>) =>
      await runAgentTaskTool({ store, caller: mateo, operation: 'list', input }) as { ok: boolean; tasks: Array<{ title: string }> };
    const titles = async (input: Record<string, unknown>) => (await list(input)).tasks.map((row) => row.title);

    // A page is 50 rows unless the caller asks for another size: more than that is not cut silently.
    const first = await list({});
    expect(first).toMatchObject({ ok: true, total: 51, more: 1, nextOffset: 50 });
    expect(first.tasks).toHaveLength(50);
    const rest = await list({ offset: 50 });
    expect(rest).toMatchObject({ ok: true, total: 51, tasks: [{ title: 'Pendiente 51' }] });
    expect(rest).not.toHaveProperty('more');
    expect(rest).not.toHaveProperty('nextOffset');

    const whole = await list({ limit: 51 });
    expect(whole.tasks).toHaveLength(51);
    expect(whole).not.toHaveProperty('more');

    expect(await list({ limit: 2, offset: 2 })).toMatchObject({ total: 51, more: 47, nextOffset: 4 });
    expect(await titles({ limit: 2, offset: 2 })).toEqual(['Pendiente 3', 'Pendiente 4']);
    expect(await list({ offset: 51 })).toMatchObject({ ok: true, total: 51, tasks: [] });

    for (const input of [{ limit: 0 }, { limit: 1.5 }, { offset: -1 }, { offset: '2' }]) {
      expect(await list(input)).toMatchObject({ ok: false });
    }
  });

  it('says so when one listing could not hold every task', async () => {
    const { kv, store } = setup();
    await runAgentTaskTool({ store, caller: mateo, operation: 'create', input: { title: 'Login', assignee: 'me' } });
    for (let index = 0; index < ACCOUNT_KV_LIST_MAX_ROWS; index += 1) {
      await kv.transport.mutate([{ key: `task/zz-${index}`, value: 'unreadable', version: -1 }]);
    }
    expect(await runAgentTaskTool({ store, caller: mateo, operation: 'list', input: {} }))
      .toMatchObject({ ok: true, incomplete: expect.stringContaining('some may be missing') });
    expect(await runAgentTaskTool({ store: setup().store, caller: mateo, operation: 'list', input: {} })).not.toHaveProperty('incomplete');
  });

  it('builds the calling agent\'s board from its open tasks', async () => {
    const { store } = setup();
    await runAgentTaskTool({ store, caller: mateo, operation: 'create', input: { title: 'Login', assignee: 'me' } });
    await runAgentTaskTool({ store, caller: mateo, operation: 'create', input: { title: 'Cable', assignee: 'user' } });
    const { text: board } = await store.boardFor({ agentId: 'a-mateo', sessionId: 's1' });
    expect(board).toContain('t1 · Login · To do');
    expect(board).not.toContain('Cable');
  });
});
