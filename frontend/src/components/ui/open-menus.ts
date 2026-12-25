import { useEffect, useState } from "react";

import { useEventCallback } from "./useEventCallback.ts";

const openMenus = new Set<() => void>();

/**
 * Closes every open menu and select box, as a press outside them does.
 * Dialogs and popovers stay. For a press the interface cannot see: one on
 * a native view beside it.
 */
export function closeOpenMenus() {
  for (const close of [...openMenus]) close();
}

/** `closeOpenMenus` reaches this menu through `close` while it is open. */
export function useOpenMenu(open: boolean, close: () => void) {
  const latest = useEventCallback(close);
  useEffect(() => {
    if (!open) return;
    openMenus.add(latest);
    return () => {
      openMenus.delete(latest);
    };
  }, [open, latest]);
}

/**
 * The open state of a select box, the caller's own if it keeps one, for
 * `closeOpenMenus` to close. The caller hears of that as of any other
 * change, only without an event behind it.
 */
export function useSelectOpen<Details>({
  open: given,
  defaultOpen = false,
  onOpenChange,
}: {
  open?: boolean;
  defaultOpen?: boolean;
  onOpenChange?: (open: boolean, details: Details) => void;
}) {
  const [own, setOwn] = useState(defaultOpen);
  const open = given ?? own;
  useOpenMenu(open, () => {
    setOwn(false);
    (onOpenChange as ((open: boolean) => void) | undefined)?.(false);
  });
  return {
    open,
    onOpenChange: (next: boolean, details: Details) => {
      setOwn(next);
      onOpenChange?.(next, details);
    },
  };
}
