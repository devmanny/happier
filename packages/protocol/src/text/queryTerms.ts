function fold(text: string): string {
  return text.normalize('NFD').replace(/\p{Diacritic}/gu, '').toLowerCase();
}

/**
 * Tells whether a text holds every word of `query`, whatever the case or accents; null when the
 * query has no word. The server can't search sealed values, so this runs where they are decrypted.
 */
export function matchEveryQueryTerm(query: string): ((text: string) => boolean) | null {
  const terms = fold(query).split(/\s+/).filter(Boolean);
  if (terms.length === 0) return null;
  return (text) => {
    const folded = fold(text);
    return terms.every((term) => folded.includes(term));
  };
}
