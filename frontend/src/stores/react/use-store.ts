import { useLayoutEffect, useReducer, useRef } from "react";

/** The read side each store exports: its value now, and change notices. */
export type ReadableStore<S> = {
  get(): S;
  subscribe(listener: () => void): () => void;
};

const identity = <S>(state: S) => state as unknown;

/**
 * Reads a store in React: the whole value, or what `select` takes from it.
 * The component renders again only when that selection changes; `equal`
 * decides whether a new selection is the same as the last (default
 * `Object.is`), so a selector that builds a new object can still keep it
 * from rendering. `select` may be written inline.
 *
 * A change renders in the batch of the code that wrote the store, like a
 * `setState` it made itself. That is why this is not
 * `useSyncExternalStore`, whose updates always render at once, ahead of
 * the rest of the batch: while the App still holds state that changes
 * together with a store (the snapshot it renders, readiness), that pulled
 * those changes into a render of their own, before the ones that follow
 * them, and effects ran on a combination that never existed before (the
 * Task list shown while the session was still unavailable). The trade:
 * a concurrent render could read two different values of one store, and
 * nothing here renders concurrently. Revisit when the App no longer holds
 * state batched with a store's writes.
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
  const [, rerender] = useReducer((count: number) => count + 1, 0);
  const next = select(store.get());
  // The selection this component last rendered: an equal one keeps it.
  const rendered = useRef<{ value: T } | null>(null);
  const value =
    rendered.current && equal(rendered.current.value, next)
      ? rendered.current.value
      : next;
  const latest = useRef({ select, equal, value });
  useLayoutEffect(() => {
    rendered.current = { value };
    latest.current = { select, equal, value };
  });
  useLayoutEffect(() => {
    const changed = () => {
      const { select, equal, value } = latest.current;
      if (!equal(value, select(store.get()))) rerender();
    };
    const unsubscribe = store.subscribe(changed);
    // A write between the render and this subscription.
    changed();
    return unsubscribe;
  }, [store]);
  return value;
}
