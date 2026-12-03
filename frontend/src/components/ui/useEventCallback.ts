import { useCallback, useLayoutEffect, useRef } from "react";

// Actions run after commit. A retained component must call the handler belonging
// to the latest snapshot, even when the row itself did not render.
export function useEventCallback<A extends unknown[], R>(
  action: (...args: A) => R,
): (...args: A) => R;
export function useEventCallback<A extends unknown[], R>(
  action: ((...args: A) => R) | undefined,
): ((...args: A) => R) | undefined;
export function useEventCallback<A extends unknown[], R>(
  action: ((...args: A) => R) | undefined,
) {
  const latest = useRef(action);
  useLayoutEffect(() => {
    latest.current = action;
  }, [action]);
  const invoke = useCallback((...args: A) => latest.current?.(...args), []);
  return action ? invoke : undefined;
}
