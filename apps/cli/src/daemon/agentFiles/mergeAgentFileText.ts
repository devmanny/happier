import { diffArrays } from 'diff';

type Hunk = Readonly<{ start: number; end: number; lines: readonly string[] }>;

/** A note's own `modified:` stamp changes with every edit, so it must not make two edits collide. */
const MODIFIED_STAMP = /^([ \t]*modified:[ \t]*)(\S+)[ \t]*$/m;

function hunksOf(base: readonly string[], side: readonly string[]): Hunk[] {
  const hunks: Array<{ start: number; end: number; lines: string[] }> = [];
  let at = 0;
  let open: { start: number; end: number; lines: string[] } | null = null;
  for (const change of diffArrays([...base], [...side])) {
    if (!change.added && !change.removed) {
      at += change.value.length;
      open = null;
      continue;
    }
    if (!open) {
      open = { start: at, end: at, lines: [] };
      hunks.push(open);
    }
    if (change.added) open.lines.push(...change.value);
    else {
      at += change.value.length;
      open.end = at;
    }
  }
  return hunks;
}

/** What one side made of `base[start, end)`. */
function regionOf(base: readonly string[], hunks: readonly Hunk[], start: number, end: number): string[] {
  const lines: string[] = [];
  let at = start;
  for (const hunk of hunks) {
    if (hunk.start < start || hunk.end > end) continue;
    lines.push(...base.slice(at, hunk.start), ...hunk.lines);
    at = hunk.end;
  }
  return [...lines, ...base.slice(at, end)];
}

/** Both sides' entries: neither side's additions are lost, and a line either side dropped stays out. */
function unionOf(base: readonly string[], local: readonly string[], remote: readonly string[]): string[] {
  return [
    ...local.filter((line) => !base.includes(line) || remote.includes(line)),
    ...remote.filter((line) => !base.includes(line) && !local.includes(line)),
  ];
}

function withLatestStamp(texts: readonly [string, string, string]): readonly [string, string, string] {
  const [, local, remote] = texts.map((text) => MODIFIED_STAMP.exec(text)?.[2]);
  if (!local || !remote) return texts;
  const latest = local > remote ? local : remote;
  const [base, ours, theirs] = texts.map((text) => text.replace(MODIFIED_STAMP, (_, label: string) => label + latest));
  return [base!, ours!, theirs!];
}

/**
 * Merges two machines' edits of one text file line by line against the version they last shared
 * (`base`, null when they never shared one). Null when both changed the same or touching lines,
 * except in a memory index (`MEMORY.md`), a list of entries, where both machines' entries are kept.
 */
export function mergeAgentFileText(params: Readonly<{ path: string; base: string | null; local: string; remote: string }>): string | null {
  const [base, local, remote] = withLatestStamp([params.base ?? '', params.local, params.remote]).map((text) => text.split('\n'));
  const sides = [hunksOf(base!, local!), hunksOf(base!, remote!)] as const;
  const isIndex = params.path.endsWith('/MEMORY.md');

  const merged: string[] = [];
  let at = 0;
  const hunks = [...sides[0], ...sides[1]].sort((a, b) => a.start - b.start || a.end - b.end);
  for (let i = 0; i < hunks.length;) {
    const start = hunks[i]!.start;
    let end = hunks[i]!.end;
    let next = i + 1;
    while (next < hunks.length && hunks[next]!.start <= end) {
      end = Math.max(end, hunks[next]!.end);
      next += 1;
    }
    const group = hunks.slice(i, next);
    const ours = regionOf(base!, sides[0].filter((hunk) => group.includes(hunk)), start, end);
    const theirs = regionOf(base!, sides[1].filter((hunk) => group.includes(hunk)), start, end);
    merged.push(...base!.slice(at, start));
    if (group.every((hunk) => sides[0].includes(hunk)) || ours.join('\n') === theirs.join('\n')) merged.push(...ours);
    else if (group.every((hunk) => sides[1].includes(hunk))) merged.push(...theirs);
    else if (isIndex) merged.push(...unionOf(base!.slice(start, end), ours, theirs));
    else return null;
    at = end;
    i = next;
  }
  return [...merged, ...base!.slice(at)].join('\n');
}
