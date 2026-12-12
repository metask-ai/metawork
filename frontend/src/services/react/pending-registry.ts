/**
 * The shared pending registry (plan §6): the Host commands in flight that
 * other features must see, counted by key and by the connection generation
 * each began in. Only the current generation's entries count, so a new
 * generation starts with none pending; an older one's entries go when their
 * commands return. Immutable values, so HostProvider can hold them as
 * React state.
 */
export type PendingEntries = ReadonlyMap<string, number>;

export const noPending: PendingEntries = new Map();

function entryOf(generation: string, key: string) {
  return JSON.stringify([generation, key]);
}

export function isPending(
  entries: PendingEntries,
  generation: string,
  key: string,
): boolean {
  return entries.has(entryOf(generation, key));
}

export function beginPending(
  entries: PendingEntries,
  generation: string,
  key: string,
): PendingEntries {
  const entry = entryOf(generation, key);
  const next = new Map(entries);
  next.set(entry, (entries.get(entry) ?? 0) + 1);
  return next;
}

export function endPending(
  entries: PendingEntries,
  generation: string,
  key: string,
): PendingEntries {
  const entry = entryOf(generation, key);
  const count = entries.get(entry);
  if (count === undefined) return entries;
  const next = new Map(entries);
  if (count > 1) next.set(entry, count - 1);
  else next.delete(entry);
  return next;
}
