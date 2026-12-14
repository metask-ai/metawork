import { createContext, useContext } from "react";
import type { NavigationActions } from "../navigation.ts";

const NavigationContext = createContext<NavigationActions | null>(null);

/**
 * Provides the navigation actions. R8: only app/ renders it, because only
 * the app layer implements navigation; a feature that provided its own could
 * reroute the features below it.
 */
export const NavigationProvider = NavigationContext.Provider;

/** The navigation actions the app layer provides. */
export function useNavigationActions(): NavigationActions {
  const actions = useContext(NavigationContext);
  if (!actions)
    throw new Error("useNavigationActions needs a NavigationProvider above it");
  return actions;
}
