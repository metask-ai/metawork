/** The main pages of the window. Settings is an overlay, not a page. */
export type ShellRoute =
  "workbench" | "skills" | "mcp" | "scheduled-tasks" | "inbox";

/** Where settings opens: its title, or one of its sections. */
export type SettingsFocusTarget = "title" | "account" | "models" | "archived";

/**
 * What a feature may ask of navigation. The app layer implements it and
 * provides it through stores/react/navigation.ts: opening a Task or a draft
 * also settles the handoff, the drafts and the focus, which several features
 * own (plan §7). Features take it from `useNavigationActions()` instead of
 * receiving callbacks as props. Navigation state itself still lives in the
 * App until the navigation PR moves it here.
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
};
