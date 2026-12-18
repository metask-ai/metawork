import {
  useCallback,
  useEffect,
  useInsertionEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type Dispatch,
  type RefObject,
} from "react";
import type { AppSnapshot, TaskView } from "../contracts/contracts.ts";
import type { ModelSetup } from "../features/models/hooks.ts";
import { useHostConnection, useHostSession } from "../services/react/host.tsx";
import { attentionStatus, observeFeedback } from "../stores/feedback-state.ts";
import { feedbackWriter } from "../stores/feedback-writer.ts";
import {
  navigationStore,
  type NavigationActions,
  type SettingsFocusTarget,
  type ShellRoute,
} from "../stores/navigation.ts";
import { navigationWriter } from "../stores/navigation-writer.ts";
import { useStore } from "../stores/react/use-store.ts";
import { snapshotStore } from "../stores/snapshot.ts";
import type { AppAction } from "../stores/store.ts";

/** Where focus goes when search closes. */
export type SearchFocusDestination = "opener" | "external" | { taskId: string };

/** A Task a system notification asks to open, in its connection generation. */
export type TaskOpenTarget = { generation: string; taskId: string };

/** Whether the snapshot has an inbox; none before the first one. */
function snapshotHasInbox(snapshot: AppSnapshot | null) {
  return (snapshot?.inbox.state ?? "unavailable") !== "unavailable";
}

/** Shows a main page; the inbox only while the snapshot has one. */
function showPage(route: ShellRoute) {
  navigationWriter.setRoute(
    route === "inbox" && !snapshotHasInbox(snapshotStore.get())
      ? "workbench"
      : route,
  );
}

/** The first element focus can go to: shown, enabled and still in place. */
function focusTarget(...targets: (HTMLElement | null)[]) {
  return targets.find(
    (target) =>
      target?.isConnected &&
      target !== document.body &&
      !target.closest("[inert], [hidden]") &&
      !target.matches(":disabled") &&
      target.checkVisibility?.({ visibilityProperty: true }) !== false,
  );
}

function notificationUnavailable() {
  feedbackWriter.update((current) =>
    observeFeedback(
      current,
      "notification:navigation",
      "result",
      attentionStatus("scheduled.notification_unavailable", {
        scope: "execution",
      }),
    ),
  );
}

/**
 * What navigation needs of the App's other parts. Several features own the
 * state that moving through the window settles (plan §7): the handoff, the
 * new task's draft and its submission, the model setup, what search shows.
 * Until they leave the App, the App hands their parts in here.
 */
export type NavigationInput = {
  /** The snapshot the App renders: an archived Task opens the archive. */
  snapshot: AppSnapshot;
  /** The Task the workbench shows. */
  activeTask: TaskView | null;
  activeTaskId: string | null;
  /** The App's Task selection (stores/store.ts). */
  dispatch: Dispatch<AppAction>;
  /** Focused as a draft opens; Settings over the model setup returns here. */
  composer: RefObject<HTMLTextAreaElement | null>;
  /** The model setup, which Settings and a notification take over. */
  modelSetup: Pick<ModelSetup, "open" | "finish" | "hide" | "returnFocus">;
  /** A Task is being renamed: the shortcuts wait. */
  renaming: boolean;
  /** Where the New task shortcut and button start the draft. */
  newTaskProjectId: string | null;
  /** Leaves the inbox handoff's draft, as another Task or draft opens. */
  leaveHandoff(): void;
  /**
   * Readies the new task's draft of a project (`null`: without one) before
   * it shows: the handoff, the draft's choices and its submission. Returns
   * the Task a submission of that draft already created, to open once a
   * committed view lists it.
   */
  prepareNewTaskDraft(projectId: string | null): string | null;
  /**
   * What search shows starts afresh: as it opens, and as it closes,
   * however it closes (features/search).
   */
  search: { opening(): void; closed(): void };
  /** Where focus returns after search: the button, or the Task's stage. */
  searchButton: RefObject<HTMLButtonElement | null>;
  taskStage: RefObject<HTMLElement | null>;
};

/**
 * Navigation, the app layer's coordination across features (plan §7): where
 * the person is, in stores/navigation.ts, and every way they move. Opening a
 * Task, a draft, a page, Settings or search; where focus returns when
 * Settings or search closes; the keyboard shortcuts; a Task a system
 * notification opens; the Task that opens once a committed view lists it;
 * the request a Task's locator focuses. Features reach it through the
 * `actions` the App provides (stores/react/navigation.ts); the rest is for
 * the App, which still holds the parts of other features navigation moves.
 *
 * A function here belongs to the render that made it, as it did in the App:
 * the shortcuts' listeners keep the ones of the render they last subscribed
 * in. `actions` is one object for the App's life that calls the functions
 * of the latest committed render.
 */
export function useNavigation(input: NavigationInput) {
  const {
    snapshot,
    activeTask,
    activeTaskId,
    dispatch,
    composer,
    modelSetup,
    renaming,
    newTaskProjectId,
    leaveHandoff,
    prepareNewTaskDraft,
    searchButton,
    taskStage,
  } = input;
  const {
    place: { route, settingsOpen, searchOpen },
  } = useStore(navigationStore);
  const {
    generation,
    unavailable,
    refresh: refreshSnapshot,
  } = useHostSession();
  const generationNow = useHostConnection().generation;
  // The Task to open once a committed view lists it: one a submission, a
  // handoff or a notification created or asked for.
  const pendingTaskSelection = useRef<string | null>(null);
  // Where focus was as Settings opened, to return there as it closes.
  const settingsRestoreFocus = useRef<HTMLElement | null>(null);
  // What had focus as search opened, and where focus goes as it closes.
  const searchOpener = useRef<HTMLElement | null>(null);
  const searchFocusDestination = useRef<SearchFocusDestination>("opener");
  const [notificationTarget, setNotificationTarget] =
    useState<TaskOpenTarget | null>(null);
  const notificationRequest = useRef(0);

  function openTask(taskId: string) {
    if (
      snapshot.taskIndex.some((task) => task.id === taskId && task.archived)
    ) {
      openSettings("archived");
      return;
    }
    leaveHandoff();
    pendingTaskSelection.current = null;
    showPage("workbench");
    dispatch({ type: "task.selected", taskId });
  }
  function openAppPage(destination: ShellRoute) {
    if (route === destination) return;
    pendingTaskSelection.current = null;
    showPage(destination);
  }
  function openSettings(
    target: SettingsFocusTarget = "title",
    returnFocus?: HTMLElement | null,
  ) {
    if (modelSetup.open) {
      modelSetup.returnFocus.current = null;
      modelSetup.finish();
    }
    if (!settingsOpen) {
      settingsRestoreFocus.current =
        returnFocus ??
        (modelSetup.open
          ? composer.current
          : document.activeElement instanceof HTMLElement
            ? document.activeElement
            : null);
    }
    navigationWriter.openSettings(target);
  }
  /** Closes Settings and returns focus to where it was opened from. */
  function closeSettings() {
    navigationWriter.closeSettings();
    window.requestAnimationFrame(() => {
      settingsRestoreFocus.current?.focus();
      settingsRestoreFocus.current = null;
    });
  }
  const openNewTaskDraft = useCallback(
    (projectId: string | null) => {
      const created = prepareNewTaskDraft(projectId);
      pendingTaskSelection.current = null;
      showPage("workbench");
      dispatch({ type: "task.draft.opened", projectId });
      if (created) {
        pendingTaskSelection.current = created;
        void refreshSnapshot().catch(() => undefined);
      }
      window.requestAnimationFrame(() => composer.current?.focus());
    },
    // dispatch and composer stay the same.
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [prepareNewTaskDraft, refreshSnapshot],
  );
  const beginNewTask = useCallback(
    () => openNewTaskDraft(newTaskProjectId),
    [newTaskProjectId, openNewTaskDraft],
  );

  // The parts the App hands in, as the latest committed render had them,
  // for what outlives a render: the provided actions and search's close.
  const latest = useRef({
    openTask,
    openNewTaskDraft,
    openAppPage,
    openSettings,
    search: input.search,
  });
  useInsertionEffect(() => {
    latest.current = {
      openTask,
      openNewTaskDraft,
      openAppPage,
      openSettings,
      search: input.search,
    };
  });

  const openSearch = useCallback(
    (opener?: HTMLElement) => {
      if (searchOpen) return;
      searchOpener.current =
        opener ??
        (document.activeElement instanceof HTMLElement
          ? document.activeElement
          : null);
      searchFocusDestination.current = "opener";
      latest.current.search.opening();
      navigationWriter.setSearchOpen(true);
    },
    [searchOpen],
  );
  const closeSearch = useCallback((destination: SearchFocusDestination) => {
    searchFocusDestination.current = destination;
    latest.current.search.closed();
    navigationWriter.setSearchOpen(false);
  }, []);
  /**
   * Search opened the Task of a result, now shown: Settings and search
   * close over it, and focus goes to the Task.
   */
  const showSearchResult = useCallback(
    (taskId: string) => {
      navigationWriter.closeSettings();
      closeSearch({ taskId });
    },
    [closeSearch],
  );
  /** Search has closed: focus goes where its close said. */
  function restoreSearchFocus() {
    const destination = searchFocusDestination.current;
    const focused = document.activeElement;
    if (
      searchOpen ||
      destination === "external" ||
      (focused &&
        focused !== document.body &&
        !focused.closest(".search-dialog"))
    )
      return;
    if (destination === "opener") {
      focusTarget(searchOpener.current, searchButton.current)?.focus({
        preventScroll: true,
      });
    } else if (
      route === "workbench" &&
      !settingsOpen &&
      activeTaskId === destination.taskId
    ) {
      focusTarget(taskStage.current)?.focus({ preventScroll: true });
    }
  }

  // Cmd+K opens search and Cmd+N the new task's draft, except while the
  // session is unavailable, the model setup is open or a Task is renamed.
  useEffect(() => {
    const openSearchOrDraft = (event: KeyboardEvent) => {
      if (!event.metaKey && !event.ctrlKey) return;
      const key = event.key.toLowerCase();
      if (key !== "k" && key !== "n") return;
      event.preventDefault();
      if (unavailable || modelSetup.open || renaming) return;
      if (key === "k") {
        openSearch();
      } else {
        beginNewTask();
      }
    };
    window.addEventListener("keydown", openSearchOrDraft);
    return () => window.removeEventListener("keydown", openSearchOrDraft);
  }, [beginNewTask, unavailable, modelSetup.open, openSearch, renaming]);
  /**
   * The native shortcut that opens Settings, except while the session is
   * unavailable or a Task is renamed. The App's listener keeps this
   * function from the render it last subscribed in.
   */
  const settingsShortcut = useCallback(() => {
    if (unavailable || renaming) return;
    openSettings();
    // openSettings is this render's, as the listener always had it.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [unavailable, renaming]);

  /**
   * A system notification asks to open a Task. It goes ahead in its own
   * generation once the session is available; one of an older generation
   * is dropped.
   */
  const taskOpenRequested = useCallback((target: TaskOpenTarget) => {
    notificationRequest.current++;
    setNotificationTarget(target);
  }, []);
  useEffect(() => {
    if (!notificationTarget) return;
    if (BigInt(notificationTarget.generation) < BigInt(generation)) {
      setNotificationTarget(null);
      return;
    }
    if (unavailable || notificationTarget.generation !== generation) return;
    const target = notificationTarget;
    const request = notificationRequest.current;
    setNotificationTarget(null);
    navigationWriter.closeSettings();
    modelSetup.hide();
    closeSearch("external");
    showPage("workbench");
    pendingTaskSelection.current = target.taskId;
    void refreshSnapshot()
      .then(() => {
        if (
          request !== notificationRequest.current ||
          target.generation !== generationNow.current
        )
          return;
        if (
          !snapshotStore
            .get()
            ?.taskIndex.some((task) => task.id === target.taskId)
        ) {
          pendingTaskSelection.current = null;
          notificationUnavailable();
        } else {
          feedbackWriter.update((current) =>
            observeFeedback(current, "notification:navigation", "result", null),
          );
        }
      })
      .catch(() => {
        if (
          request === notificationRequest.current &&
          target.generation === generationNow.current
        ) {
          pendingTaskSelection.current = null;
          // Failed observation belongs to the connection, not notification delivery.
        }
      });
    // The model setup is this render's, as the effect always had it.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [
    notificationTarget,
    generation,
    unavailable,
    closeSearch,
    refreshSnapshot,
  ]);

  // The inbox page leaves with the inbox, as the snapshot that ends it is
  // accepted (or cleared), so the render that shows that snapshot shows the
  // workbench. It only moves the page; the order among the snapshot store's
  // listeners does not matter to it.
  useLayoutEffect(() => {
    const leaveInbox = () => {
      if (
        navigationStore.get().place.route === "inbox" &&
        !snapshotHasInbox(snapshotStore.get())
      )
        navigationWriter.setRoute("workbench");
    };
    leaveInbox();
    return snapshotStore.subscribe(leaveInbox);
  }, []);

  /** Opens the Task once a committed view lists it. */
  const selectTaskWhenListed = useCallback((taskId: string) => {
    pendingTaskSelection.current = taskId;
  }, []);
  /** No Task waits to open any more. */
  const forgetPendingTask = useCallback(() => {
    pendingTaskSelection.current = null;
  }, []);
  /** Whether `taskId` is the Task waiting to open. */
  const taskPending = useCallback(
    (taskId: string) => pendingTaskSelection.current === taskId,
    [],
  );
  /**
   * The acceptance hub's step, after the App's reducer took `next`: the
   * Task waiting to open opens if `next` lists it. It must follow the
   * snapshot's dispatch, which the reducer checks the selection against,
   * so it is not a listener of the snapshot store (those run as the
   * snapshot is accepted, before it). `beforeOpen` moves what the Composer
   * kept for the Task to it first.
   */
  const openListedTask = useCallback(
    (next: AppSnapshot, beforeOpen: (taskId: string) => void) => {
      const taskId = pendingTaskSelection.current;
      if (!taskId || !next.taskIndex.some((task) => task.id === taskId)) return;
      beforeOpen(taskId);
      pendingTaskSelection.current = null;
      dispatch({ type: "task.selected", taskId });
    },
    // dispatch stays the same.
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [],
  );

  /** Takes the person to the open Task's request that needs them. */
  function focusPendingRequest() {
    const requestId = activeTask?.pendingUi?.requestId;
    if (!requestId) return;
    const target = document.getElementById(`ui-request-${requestId}`);
    target?.scrollIntoView({ block: "center", behavior: "smooth" });
    window.requestAnimationFrame(() => target?.focus());
  }

  const actions = useMemo<NavigationActions>(
    () => ({
      openTask: (taskId) => latest.current.openTask(taskId),
      openNewTaskDraft: (projectId) =>
        latest.current.openNewTaskDraft(projectId),
      openAppPage: (route) => latest.current.openAppPage(route),
      openSettings: (target) => latest.current.openSettings(target),
      // The store's place: in a render, the one that render shows.
      currentPlace: () => navigationStore.get().place,
    }),
    [],
  );

  return {
    actions,
    openTask,
    openAppPage,
    openSettings,
    closeSettings,
    openNewTaskDraft,
    beginNewTask,
    showPage,
    openSearch,
    closeSearch,
    showSearchResult,
    restoreSearchFocus,
    settingsShortcut,
    taskOpenRequested,
    notificationUnavailable,
    selectTaskWhenListed,
    forgetPendingTask,
    taskPending,
    openListedTask,
    focusPendingRequest,
  };
}
