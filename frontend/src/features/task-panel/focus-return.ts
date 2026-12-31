export type SidePanelFocusTarget = {
  isConnected: boolean;
  focus: () => void;
  hasAttribute?: (name: string) => boolean;
};

function usable(target: SidePanelFocusTarget | null): boolean {
  return Boolean(
    target?.isConnected && target.hasAttribute?.("disabled") !== true,
  );
}

/**
 * Where focus goes when the Task panel, or its last tab, closes: back to
 * what opened it if that can still take focus, else to the panel's toggle.
 */
export function sidePanelFocusReturnTarget(
  opener: SidePanelFocusTarget | null,
  fallback: SidePanelFocusTarget | null,
): SidePanelFocusTarget | null {
  if (usable(opener)) return opener;
  return usable(fallback) ? fallback : null;
}
