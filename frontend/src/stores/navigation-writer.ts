import type {
  NavigationPlace,
  NavigationState,
  SettingsFocusTarget,
  ShellRoute,
} from "./navigation.ts";

/**
 * The write side of the navigation store, and the store itself: where the
 * person is, the page and whether Settings or search is open over it, and
 * where Settings opened. The module that holds the value is the only one
 * that can change it. R8 keeps this module to app/; stores/navigation.ts
 * takes `navigationSource`, and nothing else, from it and is what every
 * other layer reads.
 *
 * A place is one object. A write that changes the page, Settings or search
 * replaces it; one that changes none of them keeps it, so a feature that
 * compares the place it read earlier with the current one learns whether
 * the person moved since, even if they came back. The app layer writes in
 * event handlers, effects and the snapshot store's listeners, never while
 * rendering: a render reads the place the writes before it left.
 */
const initialState: NavigationState = {
  place: { route: "workbench", settingsOpen: false, searchOpen: false },
  settingsFocus: "title",
  notificationTaskMissing: null,
};
let state = initialState;
let missingNotifications = 0;
const listeners = new Set<() => void>();

function publish(next: NavigationState) {
  if (state === next) return;
  state = next;
  for (const listener of [...listeners]) listener();
}

/** The place with `change` made: the same object when nothing changed. */
function placeWith(change: Partial<NavigationPlace>): NavigationPlace {
  const place = state.place;
  const next = { ...place, ...change };
  return next.route === place.route &&
    next.settingsOpen === place.settingsOpen &&
    next.searchOpen === place.searchOpen
    ? place
    : next;
}

function move(change: Partial<NavigationPlace>) {
  const place = placeWith(change);
  if (place !== state.place) publish({ ...state, place });
}

/** The read side, for stores/navigation.ts to export. */
export const navigationSource = {
  get: (): NavigationState => state,
  subscribe(listener: () => void): () => void {
    listeners.add(listener);
    return () => {
      listeners.delete(listener);
    };
  },
};

/**
 * Called by the app layer's navigation. Each method stands alone: it can be
 * taken off the object.
 */
export const navigationWriter = {
  /** Shows a main page. */
  setRoute(route: ShellRoute) {
    move({ route });
  },
  /** Shows Settings over the page at `focus`, or moves it there. */
  openSettings(focus: SettingsFocusTarget) {
    const place = placeWith({ settingsOpen: true });
    if (place === state.place && focus === state.settingsFocus) return;
    publish({ ...state, place, settingsFocus: focus });
  },
  /** Takes Settings away; it opens at its own place next time. */
  closeSettings() {
    move({ settingsOpen: false });
  },
  /** Shows or hides search over the page. */
  setSearchOpen(open: boolean) {
    move({ searchOpen: open });
  },
  /** A notification's Task cannot be found: the Task list says so. */
  notificationTaskMissing() {
    missingNotifications++;
    publish({ ...state, notificationTaskMissing: missingNotifications });
  },
  /** The Task list says no more that a notification's Task was missing. */
  clearNotificationTaskMissing() {
    if (state.notificationTaskMissing === null) return;
    publish({ ...state, notificationTaskMissing: null });
  },
  /**
   * The workbench with nothing over it, where the App starts: as the
   * provider that owns the store mounts and leaves.
   */
  reset() {
    publish(initialState);
  },
};
