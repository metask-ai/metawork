export function shouldDismissSidePanelForEscape(
  open: boolean,
  key: string,
  defaultPrevented: boolean,
): boolean {
  return open && key === "Escape" && !defaultPrevented;
}
