import { useEffect, useMemo, useRef, useSyncExternalStore } from "react";

/** The read side each store exports: its value now, and change notices. */
export type ReadableStore<S> = {
  get(): S;
  subscribe(listener: () => void): () => void;
};

type Selection<T> = { value: T } | null;

const identity = <S>(state: S) => state as unknown;

/**
 * Reads a store in React: the whole value, or what `select` takes from it.
 * The component renders again only when that selection changes; `equal`
 * decides whether a new selection is the same as the last (default
 * `Object.is`), so a selector that builds a new object can still keep it
 * from rendering. `select` may be written inline.
 *
 * The same memoization as React's `useSyncExternalStoreWithSelector`:
 * `useSyncExternalStore` needs the same value back while the store has not
 * changed, or it renders forever.
 */
export function useStore<S>(store: ReadableStore<S>): S;
export function useStore<S, T>(
  store: ReadableStore<S>,
  select: (state: S) => T,
  equal?: (left: T, right: T) => boolean,
): T;
export function useStore<S, T>(
  store: ReadableStore<S>,
  select: (state: S) => T = identity as (state: S) => T,
  equal: (left: T, right: T) => boolean = Object.is,
): T {
  // The selection the last commit rendered: a new selector that selects an
  // equal value hands it back.
  const committed = useRef<Selection<T>>(null);
  const read = useMemo(() => {
    let memo: { state: S; value: T } | null = null;
    return () => {
      const state = store.get();
      if (memo && Object.is(memo.state, state)) return memo.value;
      const next = select(state);
      const previous = memo ? { value: memo.value } : committed.current;
      if (previous && equal(previous.value, next)) {
        memo = { state, value: previous.value };
        return previous.value;
      }
      memo = { state, value: next };
      return next;
    };
  }, [store, select, equal]);
  const subscribe = useMemo(
    () => (listener: () => void) => store.subscribe(listener),
    [store],
  );
  const value = useSyncExternalStore(subscribe, read, read);
  useEffect(() => {
    committed.current = { value };
  }, [value]);
  return value;
}
