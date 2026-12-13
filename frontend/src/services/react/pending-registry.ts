/**
 * The shared pending registry (plan §6): the Host commands in flight that
 * other features must see, counted by key and by the connection generation
 * each began in, and for a call fenced by it, by the security epoch too.
 * Only entries of the current generation (and security epoch) count, so a
 * new generation starts with none pending, and a new security epoch with
 * none of the calls it fences; older entries go when their commands return.
 * Immutable values, so HostProvider can hold them as React state.
 */
export type PendingEntries = ReadonlyMap<string, number>;

export const noPending: PendingEntries = new Map();

/** `securityEpoch` is null for a call fenced by its generation alone. */
function entryOf(
  generation: string,
  key: string,
  securityEpoch: string | null,
) {
  return JSON.stringify([generation, securityEpoch, key]);
}

/**
 * Whether `key` is in flight now: in `generation`, and for calls fenced by
 * the security epoch, in `securityEpoch` too. Without it, only calls fenced
 * by their generation alone count.
 */
export function isPending(
  entries: PendingEntries,
  generation: string,
  key: string,
  securityEpoch?: string,
): boolean {
  return (
    entries.has(entryOf(generation, key, null)) ||
    (securityEpoch !== undefined &&
      entries.has(entryOf(generation, key, securityEpoch)))
  );
}

export function beginPending(
  entries: PendingEntries,
  generation: string,
  key: string,
  securityEpoch: string | null = null,
): PendingEntries {
  const entry = entryOf(generation, key, securityEpoch);
  const next = new Map(entries);
  next.set(entry, (entries.get(entry) ?? 0) + 1);
  return next;
}

export function endPending(
  entries: PendingEntries,
  generation: string,
  key: string,
  securityEpoch: string | null = null,
): PendingEntries {
  const entry = entryOf(generation, key, securityEpoch);
  const count = entries.get(entry);
  if (count === undefined) return entries;
  const next = new Map(entries);
  if (count > 1) next.set(entry, count - 1);
  else next.delete(entry);
  return next;
}
