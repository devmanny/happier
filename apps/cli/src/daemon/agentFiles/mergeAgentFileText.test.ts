import { describe, expect, it } from 'vitest';

import { mergeAgentFileText } from './mergeAgentFileText';

const lines = (...items: string[]) => `${items.join('\n')}\n`;
const note = '.claude/projects/-Users-ana/memory/note.md';
const index = '.claude/projects/-Users-ana/memory/MEMORY.md';

describe('mergeAgentFileText', () => {
  it('keeps edits made to different lines on both machines', () => {
    expect(mergeAgentFileText({
      path: note,
      base: lines('one', 'two', 'three', 'four', 'five'),
      local: lines('ONE', 'two', 'three', 'four', 'five'),
      remote: lines('one', 'two', 'three', 'five', 'six'),
    })).toBe(lines('ONE', 'two', 'three', 'five', 'six'));
  });

  it('takes one copy of an edit both machines made', () => {
    expect(mergeAgentFileText({
      path: note, base: lines('one', 'two', 'three'), local: lines('one', 'TWO', 'three', 'four'), remote: lines('one', 'TWO', 'three'),
    })).toBe(lines('one', 'TWO', 'three', 'four'));
  });

  it('reports a conflict when both rewrote the same line, or wrote the file separately', () => {
    expect(mergeAgentFileText({ path: note, base: lines('one', 'two'), local: lines('one', 'mine'), remote: lines('one', 'theirs') })).toBeNull();
    expect(mergeAgentFileText({ path: note, base: null, local: lines('mine'), remote: lines('theirs') })).toBeNull();
  });

  it('does not call the note\'s own modification date a conflict, and keeps the later one', () => {
    const dated = (date: string, ...body: string[]) => lines('---', 'metadata:', `  modified: ${date}`, '---', '', ...body);
    expect(mergeAgentFileText({
      path: note,
      base: dated('2026-01-01', 'one', 'two', 'three'),
      local: dated('2026-01-03', 'ONE', 'two', 'three'),
      remote: dated('2026-01-02', 'one', 'two', 'THREE'),
    })).toBe(dated('2026-01-03', 'ONE', 'two', 'THREE'));
  });

  it('keeps the entries both machines added to a memory index', () => {
    expect(mergeAgentFileText({
      path: index, base: lines('- a', '- b'), local: lines('- a', '- b', '- mine'), remote: lines('- a', '- b', '- theirs'),
    })).toBe(lines('- a', '- b', '- mine', '- theirs'));
  });

  it('does not bring back an index entry one machine replaced while the other added next to it', () => {
    const merged = mergeAgentFileText({
      path: index, base: lines('- a', '- b'), local: lines('- a', '- b', '- mine'), remote: lines('- a', '- b, reworded'),
    });
    expect(merged?.split('\n').filter(Boolean).sort()).toEqual(['- a', '- b, reworded', '- mine']);
  });

  it('merges an index whose last line has no line break', () => {
    expect(mergeAgentFileText({ path: index, base: '- a', local: '- a\n- mine', remote: '- a\n- theirs' })).toBe('- a\n- mine\n- theirs');
  });
});
