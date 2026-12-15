import type { NavigationPlace } from "../stores/navigation.ts";

/**
 * What the App holds over the shown Task's conversation, each open or not.
 * The App composes all of it, so it is the App that says whether the
 * conversation is in front of the person; the Run opens nothing unasked
 * under any of it (the balance prompt, features/tasks).
 */
export type ConversationCovers = {
  /** Where the person is: another page, or Settings or search over it. */
  place: NavigationPlace;
  /**
   * AppShell's: no overlay, drawer or undocked Task panel is over the
   * Task's stage.
   */
  stageExposed: boolean;
  /** The dialogs the App composes over a Task in the workbench. */
  dialogs: {
    rename: boolean;
    deletion: boolean;
    feedback: boolean;
    quickModel: boolean;
    mediaViewer: boolean;
  };
};

/** Whether anything the App holds is over the shown Task's conversation. */
export function conversationCovered({
  place,
  stageExposed,
  dialogs,
}: ConversationCovers): boolean {
  return (
    place.route !== "workbench" ||
    place.settingsOpen ||
    place.searchOpen ||
    !stageExposed ||
    Object.values(dialogs).some(Boolean)
  );
}
