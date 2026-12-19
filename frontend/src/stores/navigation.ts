import { navigationSource } from "./navigation-writer.ts";

/** The main pages of the window. Settings is an overlay, not a page. */
export type ShellRoute =
  "workbench" | "skills" | "mcp" | "scheduled-tasks" | "inbox";

/** Where settings opens: its title, or one of its sections. */
export type SettingsFocusTarget =
  "title" | "account" | "models" | "memory" | "archived";

/**
 * Where the person is: the page, and whether Settings or search is open over
 * it. The store keeps one object per place and replaces it when any part
 * changes, so a feature that compares the object it read earlier with the
 * current one learns whether the person moved since, even if they came back.
 */
export type NavigationPlace = {
  readonly route: ShellRoute;
  readonly settingsOpen: boolean;
  readonly searchOpen: boolean;
};

/** Where the person is, and where Settings opened while it is open. */
export type NavigationState = {
  readonly place: NavigationPlace;
  readonly settingsFocus: SettingsFocusTarget;
  /**
   * A system notification asked for a Task the window cannot find: the
   * Task list opens and says so at its top until the person dismisses it,
   * opens a Task or a new one, or a later notification finds its Task. Each
   * such notification is a new number; null when there is nothing to say.
   */
  readonly notificationTaskMissing: number | null;
};

/**
 * Navigation as an external store: where the person is now. Only the app
 * layer writes it, through stores/navigation-writer.ts (R8), and never while
 * rendering, so every reader in one render, the App and the features below
 * it, sees the place that render shows. Code that must see the place after
 * an await reads `navigationStore.get()`.
 */
export const navigationStore: {
  get(): NavigationState;
  subscribe(listener: () => void): () => void;
} = navigationSource;

/**
 * What a feature may ask of navigation. The app layer implements it in
 * app/navigation.ts and provides it through stores/react/navigation.ts:
 * opening a Task or a draft also settles the handoff, the drafts and the
 * focus, which several features own (plan §7). Features take it from
 * `useNavigationActions()` instead of receiving callbacks as props.
 */
export type NavigationActions = {
  /** Shows a Task in the workbench; an archived one opens the archive. */
  openTask(taskId: string): void;
  /**
   * Opens the new-task draft of a project, or the one without a project
   * (`null`), and focuses the composer.
   */
  openNewTaskDraft(projectId: string | null): void;
  /** Switches the main page; the current page does nothing. */
  openAppPage(route: ShellRoute): void;
  /** Opens settings at a section; the title when none is named. */
  openSettings(target?: SettingsFocusTarget): void;
  /**
   * Where the person is now: in a render, the place that render shows. A
   * result that arrives later and would move them (opening the Task a
   * command started) goes ahead only while this is still the place they
   * acted in.
   */
  currentPlace(): NavigationPlace;
};
