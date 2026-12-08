import {
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type CSSProperties,
  type ReactNode,
  type Ref,
  type RefObject,
} from "react";

import { Icon } from "../components/ui/Icon.tsx";
import { BrandLogo } from "../components/ui/BrandLogo.tsx";
import { ResizableSeparator } from "../components/ui/ResizableSeparator.tsx";
import { WindowControls } from "../components/ui/WindowControls.tsx";
import { WindowTitlebar } from "../components/ui/WindowTitlebar.tsx";
import { bindWindowTitlebar } from "../bridge/window-chrome.ts";
import { shouldDismissSidePanelForEscape } from "./side-panel-interaction.ts";
import { useI18n } from "../i18n/context.ts";
import { desktopPlatform, isInputMethodKey } from "../platform/keyboard.ts";
import {
  readLocalPreference,
  writeLocalPreference,
} from "../platform/local-preferences.ts";

const leftPreference = "metawork.panel.workspaces";
const leftWidthPreference = "metawork.panel.workspaces.width";
const defaultLeftWidth = 320;
const minimumLeftWidth = 240;
const maximumLeftWidth = 480;
const leftWidthStep = 16;
const primaryNavigationWidth = 64;
const desktopWorkbenchWidth = 820;
const rightSharePreference = "metawork.panel.task.share";
const defaultRightShare = 1 / 3;
const defaultRightOverlayWidth = 400;
const minimumRightWidth = 360;
const minimumTaskStageWidth = 360;
const minimumDockedWorkAreaWidth = minimumTaskStageWidth + minimumRightWidth;
const rightWidthStep = 16;
const blankStageSelector =
  ".task-stage, .workbench-view, .task-workspace, .new-task-scroll, .new-task-view, .new-task-content, .new-task-upper, .new-task-hero, .ai-conversation, .ai-conversation-viewport, .ai-conversation-content, .ai-conversation-empty, .ai-exchange, .run-reading-flow, .ai-message, .ai-message > .file-menu-scope, .run-deliverables, .run-files, .run-files-list, .run-files-list > li, .file-menu-scope.reply-media";

function normalizeRightShare(value: number) {
  return Number.isFinite(value) && value > 0 && value < 1
    ? value
    : defaultRightShare;
}

export function resolveWorkbenchColumns({
  containerWidth,
  leftOpen,
  leftWidth,
  navigationWidth = 0,
  rightOpen,
  rightShare,
}: {
  containerWidth: number;
  leftOpen: boolean;
  leftWidth: number;
  navigationWidth?: number;
  rightOpen: boolean;
  rightShare: number;
}) {
  const resolvedContainerWidth =
    Number.isFinite(containerWidth) && containerWidth > 0
      ? Math.floor(containerWidth)
      : 0;
  const desktop = resolvedContainerWidth >= desktopWorkbenchWidth;
  const dockedNavigationWidth = desktop ? navigationWidth : 0;
  const leftMaximum = clampLeftWidth(
    resolvedContainerWidth - dockedNavigationWidth - minimumTaskStageWidth,
  );
  const dockedListWidth =
    desktop && leftOpen ? Math.min(clampLeftWidth(leftWidth), leftMaximum) : 0;
  const dockedLeftWidth = dockedNavigationWidth + dockedListWidth;
  const leftColumns = { dockedLeftWidth, dockedListWidth, leftMaximum };
  const availableWidth = Math.max(0, resolvedContainerWidth - dockedLeftWidth);
  const normalizedRightShare = normalizeRightShare(rightShare);
  const rightMinimum = minimumRightWidth;
  const rightMaximum = Math.max(
    minimumRightWidth,
    availableWidth - minimumTaskStageWidth,
  );
  const docked = rightOpen && availableWidth >= minimumDockedWorkAreaWidth;

  if (!docked) {
    return {
      ...leftColumns,
      availableWidth,
      docked,
      middleWidth: availableWidth,
      rightWidth: rightOpen
        ? Math.min(
            defaultRightOverlayWidth,
            Math.max(0, resolvedContainerWidth - 44),
          )
        : 0,
      rightMinimum,
      rightMaximum,
      rightShare: normalizedRightShare,
    };
  }

  const rightWidth = Math.ceil(
    Math.min(
      rightMaximum,
      Math.max(rightMinimum, availableWidth * normalizedRightShare),
    ),
  );
  return {
    ...leftColumns,
    availableWidth,
    docked,
    middleWidth: availableWidth - rightWidth,
    rightWidth,
    rightMinimum: Math.ceil(rightMinimum),
    rightMaximum: Math.ceil(rightMaximum),
    rightShare: normalizedRightShare,
  };
}

export function isTaskStageExposed({
  viewportWidth,
  leftOpen,
  rightPanelOpen,
  rightPanelDocked,
  overlayOpen,
}: {
  viewportWidth: number;
  leftOpen: boolean;
  rightPanelOpen: boolean;
  rightPanelDocked: boolean;
  overlayOpen: boolean;
}) {
  return (
    !overlayOpen &&
    !(leftOpen && viewportWidth < desktopWorkbenchWidth) &&
    !(rightPanelOpen && !rightPanelDocked)
  );
}

function clampLeftWidth(value: number) {
  return Math.min(maximumLeftWidth, Math.max(minimumLeftWidth, value));
}

function initialLeftWidth() {
  const stored = readLocalPreference(leftWidthPreference);
  if (stored === null) return defaultLeftWidth;
  const parsed = Number(stored);
  return Number.isFinite(parsed) ? clampLeftWidth(parsed) : defaultLeftWidth;
}

function initialRightShare() {
  const stored = readLocalPreference(rightSharePreference);
  if (stored === null) return defaultRightShare;
  const parsed = Number(stored);
  return normalizeRightShare(parsed);
}

function preferredPanelOpen(key: string) {
  return readLocalPreference(key) !== "closed";
}

function initialLeftPanel() {
  if (typeof window === "undefined") return true;
  return (
    window.innerWidth >= desktopWorkbenchWidth &&
    preferredPanelOpen(leftPreference)
  );
}

// A minimized or hidden window can report an empty viewport. That is not a
// narrow layout, so it must neither collapse panels nor replace the width.
function hasViewport() {
  return window.innerWidth > 0;
}

export function AppShell({
  taskTitle,
  contextVisible,
  headerActions,
  attentionNotice,
  attentionContent,
  attentionBusy = false,
  attentionAnnouncement,
  onSearch,
  onNewTask,
  newTaskDisabled,
  searchButtonRef,
  taskStageRef,
  taskStageLabel,
  navigation,
  left,
  leftPanelKind = "tasks",
  rightPanel,
  rightPanelOpen,
  onDismissRightPanel,
  onToggleRightPanel,
  onEnlargeReplyImage,
  rightPanelToggleRef,
  onTaskStageExposureChange,
  overlay,
  children,
}: {
  taskTitle: string;
  contextVisible: boolean;
  headerActions?: ReactNode;
  attentionNotice: string | null;
  attentionContent?: ReactNode;
  attentionBusy?: boolean;
  attentionAnnouncement?: { key: number; text: string } | null;
  onSearch: (opener: HTMLButtonElement) => void;
  onNewTask?: () => void;
  newTaskDisabled: boolean;
  searchButtonRef?: RefObject<HTMLButtonElement | null>;
  taskStageRef?: Ref<HTMLElement>;
  taskStageLabel?: string;
  navigation?: (dismissDrawer: () => void) => ReactNode;
  left: ((dismissDrawer: () => void) => ReactNode) | null;
  leftPanelKind?: "tasks" | "conversations";
  rightPanel: ReactNode | null;
  rightPanelOpen: boolean;
  onDismissRightPanel: (restoreFocus?: boolean) => void;
  onToggleRightPanel: (opener: HTMLButtonElement) => void;
  onEnlargeReplyImage?: (opener: HTMLButtonElement) => boolean;
  rightPanelToggleRef?: Ref<HTMLButtonElement>;
  onTaskStageExposureChange?: (exposed: boolean) => void;
  overlay?: ReactNode;
  children: ReactNode;
}) {
  const { t } = useI18n();
  const [leftOpen, setLeftOpen] = useState(initialLeftPanel);
  const [conversationListOpen, setConversationListOpen] = useState(true);
  const [leftWidth, setLeftWidth] = useState(initialLeftWidth);
  const [rightShare, setRightShare] = useState(initialRightShare);
  const [resizingLeft, setResizingLeft] = useState(false);
  const [resizingRight, setResizingRight] = useState(false);
  const [workbenchWidth, setWorkbenchWidth] = useState(() =>
    typeof window === "undefined" ? 1440 : window.innerWidth,
  );
  const workbenchElement = useRef<HTMLElement>(null);
  const sidebarToggle = useRef<HTMLButtonElement>(null);
  const wideWorkbench = workbenchWidth >= desktopWorkbenchWidth;
  const leftAvailable = left !== null;
  const leftToggleAvailable =
    leftAvailable || (!wideWorkbench && navigation !== undefined);
  const sidebarToggleAvailable = leftAvailable || navigation !== undefined;
  const navigationVisible = navigation !== undefined;
  const showingConversations = leftPanelKind === "conversations";
  const effectiveLeftOpen =
    leftToggleAvailable &&
    (wideWorkbench && showingConversations ? conversationListOpen : leftOpen);
  const drawerOpen = !wideWorkbench && effectiveLeftOpen;
  const sidebarVisible =
    drawerOpen || (wideWorkbench && (effectiveLeftOpen || navigationVisible));
  const sidebarToggleLabel = t(
    !wideWorkbench
      ? "app.toggle_navigation"
      : showingConversations
        ? "inbox.toggle_conversations"
        : "app.toggle_sidebar",
  );
  const navigationWidth = navigationVisible ? primaryNavigationWidth : 0;
  const newTaskShortcut = desktopPlatform() === "macos" ? "⌘N" : "Ctrl+N";
  const effectiveRightPanelOpen = rightPanelOpen;
  const [rightPanelPresent, setRightPanelPresent] = useState(rightPanelOpen);
  const rightPanelElement = useRef<HTMLElement>(null);
  useLayoutEffect(() => {
    if (rightPanelOpen) {
      setRightPanelPresent(true);
      return;
    }
    // Keep live content through the exit; CSS owns its duration, including
    // reduced motion. Reopening invalidates this completion without remounting.
    const animations = rightPanelElement.current?.getAnimations?.() ?? [];
    if (animations.length === 0) {
      setRightPanelPresent(false);
      return;
    }
    let current = true;
    void Promise.allSettled(
      animations.map((animation) => animation.finished),
    ).then(() => {
      if (current) setRightPanelPresent(false);
    });
    return () => {
      current = false;
    };
  }, [rightPanelOpen]);
  const firstImageClick = useRef<{
    opener: HTMLButtonElement;
    openedPanel: boolean;
    x: number;
    y: number;
  } | null>(null);
  const blankStagePress = useRef<{
    target: EventTarget;
    x: number;
    y: number;
    hadSelection: boolean;
  } | null>(null);
  const columns = resolveWorkbenchColumns({
    containerWidth: workbenchWidth,
    leftOpen: effectiveLeftOpen,
    leftWidth,
    navigationWidth,
    rightOpen: effectiveRightPanelOpen,
    rightShare,
  });
  const rightPanelPlacement = effectiveRightPanelOpen
    ? columns
    : resolveWorkbenchColumns({
        containerWidth: workbenchWidth,
        leftOpen: effectiveLeftOpen,
        leftWidth,
        navigationWidth,
        rightOpen: true,
        rightShare,
      });
  const rightPanelDocked = rightPanelPlacement.docked;
  const taskStageExposed = isTaskStageExposed({
    viewportWidth: workbenchWidth,
    leftOpen: effectiveLeftOpen,
    rightPanelOpen: effectiveRightPanelOpen,
    rightPanelDocked,
    overlayOpen: Boolean(overlay),
  });
  const attentionDetails = useRef<HTMLDetailsElement>(null);
  const compositionTarget = useRef<EventTarget | null>(null);
  const attentionHadFocus = useRef(false);
  const attentionFocusedElement = useRef<HTMLElement | null>(null);
  const localSearchButton = useRef<HTMLButtonElement>(null);
  const searchButton = searchButtonRef ?? localSearchButton;

  useLayoutEffect(() => {
    const focusedControlWasRemoved =
      attentionFocusedElement.current !== null &&
      !attentionFocusedElement.current.isConnected &&
      document.activeElement === document.body;
    if (
      (!attentionNotice && attentionHadFocus.current) ||
      focusedControlWasRemoved
    ) {
      attentionHadFocus.current = false;
      attentionFocusedElement.current = null;
      if (attentionNotice)
        attentionDetails.current?.querySelector("summary")?.focus();
      else searchButton.current?.focus();
    }
  }, [attentionNotice, attentionContent]);

  useLayoutEffect(() => {
    onTaskStageExposureChange?.(taskStageExposed);
  }, [onTaskStageExposureChange, taskStageExposed]);

  useEffect(() => {
    const narrow = window.matchMedia(
      `(max-width: ${desktopWorkbenchWidth - 1}px)`,
    );
    const closeForViewport = () => {
      if (narrow.matches && hasViewport()) setLeftOpen(false);
    };
    narrow.addEventListener("change", closeForViewport);
    return () => {
      narrow.removeEventListener("change", closeForViewport);
    };
  }, []);

  useLayoutEffect(() => {
    const element = workbenchElement.current;
    if (!element) return;
    const measure = (observedWidth?: number) => {
      if (!hasViewport()) return;
      const measuredWidth =
        observedWidth && observedWidth > 0
          ? observedWidth
          : element.getBoundingClientRect().width;
      const nextWidth = measuredWidth > 0 ? measuredWidth : window.innerWidth;
      setWorkbenchWidth((current) =>
        current === nextWidth ? current : nextWidth,
      );
    };
    const observer =
      typeof ResizeObserver === "undefined"
        ? null
        : new ResizeObserver((entries) =>
            measure(
              entries.find((entry) => entry.target === element)?.contentRect
                .width,
            ),
          );
    observer?.observe(element);
    const observeWindowFallback = () => measure();
    window.addEventListener("resize", observeWindowFallback);
    measure();
    return () => {
      observer?.disconnect();
      window.removeEventListener("resize", observeWindowFallback);
    };
  }, []);

  useEffect(() => {
    if (effectiveRightPanelOpen && !wideWorkbench) setLeftOpen(false);
  }, [effectiveRightPanelOpen, wideWorkbench]);

  // Narrow layouts collapse the sidebar without rewriting the saved choice, so
  // regaining the desktop width restores that choice.
  const wasWideWorkbench = useRef(wideWorkbench);
  useEffect(() => {
    const widened = wideWorkbench && !wasWideWorkbench.current;
    wasWideWorkbench.current = wideWorkbench;
    if (widened) setLeftOpen(preferredPanelOpen(leftPreference));
  }, [wideWorkbench]);

  useEffect(() => {
    if (!resizingRight || (effectiveRightPanelOpen && rightPanelDocked)) return;
    writeLocalPreference(rightSharePreference, String(rightShare));
    setResizingRight(false);
  }, [effectiveRightPanelOpen, resizingRight, rightPanelDocked, rightShare]);

  useEffect(() => {
    if (overlay && attentionDetails.current)
      attentionDetails.current.open = false;
  }, [overlay]);

  function toggleLeft() {
    if (!leftToggleAvailable) return;
    if (wideWorkbench && showingConversations) {
      setConversationListOpen((open) => !open);
      return;
    }
    const next = !leftOpen;
    if (wideWorkbench)
      writeLocalPreference(leftPreference, next ? "open" : "closed");
    else if (next && effectiveRightPanelOpen) onDismissRightPanel(false);
    setLeftOpen(next);
  }

  function dismissDrawer() {
    if (!drawerOpen) return;
    setLeftOpen(false);
    sidebarToggle.current?.focus();
  }

  function shareForRightWidth(width: number) {
    if (columns.availableWidth <= 0) return defaultRightShare;
    return normalizeRightShare(width / columns.availableWidth);
  }

  function changeRightWidth(width: number) {
    setRightShare(shareForRightWidth(width));
  }

  function commitRightWidth(width: number) {
    writeLocalPreference(
      rightSharePreference,
      String(shareForRightWidth(width)),
    );
  }

  return (
    <main
      ref={workbenchElement}
      className="app-window"
      data-left-open={effectiveLeftOpen}
      data-right-panel-open={effectiveRightPanelOpen}
      data-right-panel-docked={rightPanelDocked}
      data-resizing-left={resizingLeft}
      data-resizing-right={resizingRight}
      style={
        {
          "--left-column-width": `${Math.min(leftWidth, columns.leftMaximum)}px`,
          "--left-column": `${columns.dockedLeftWidth}px`,
          "--primary-navigation-width": `${navigationWidth}px`,
          "--docked-navigation-width": `${wideWorkbench ? navigationWidth : 0}px`,
          "--right-panel-width": `${rightPanelPlacement.rightWidth}px`,
        } as CSSProperties
      }
      onCompositionStartCapture={(event) => {
        compositionTarget.current = event.target;
      }}
      onCompositionEndCapture={(event) => {
        if (compositionTarget.current === event.target)
          compositionTarget.current = null;
      }}
      onFocusCapture={(event) => {
        if (compositionTarget.current !== event.target)
          compositionTarget.current = null;
      }}
      onBlurCapture={(event) => {
        if (compositionTarget.current === event.target)
          compositionTarget.current = null;
      }}
      onKeyDownCapture={(event) => {
        if (
          event.defaultPrevented ||
          isInputMethodKey(
            event.nativeEvent,
            compositionTarget.current !== null,
          )
        )
          return;
        if (event.key === "Escape" && attentionDetails.current?.open) {
          event.preventDefault();
          attentionDetails.current.open = false;
          attentionDetails.current.querySelector("summary")?.focus();
        }
      }}
      onKeyDown={(event) => {
        if (
          event.key !== "Escape" ||
          isInputMethodKey(
            event.nativeEvent,
            compositionTarget.current !== null,
          )
        )
          return;
        const target = event.target as HTMLElement;
        if (
          target.closest(
            '[role="dialog"], [role="menu"], [role="alertdialog"]',
          ) ||
          // The modal can mount one frame before it receives initial focus.
          document.querySelector('[role="dialog"][data-open]')
        )
          return;
        if (drawerOpen && !event.defaultPrevented) {
          event.preventDefault();
          dismissDrawer();
          return;
        }
        if (
          !shouldDismissSidePanelForEscape(
            effectiveRightPanelOpen,
            event.key,
            event.defaultPrevented,
          )
        )
          return;
        event.preventDefault();
        onDismissRightPanel();
      }}
    >
      <WindowTitlebar ref={bindWindowTitlebar} className="workbench-commandbar">
        <div
          className="commandbar-leading-actions"
          data-native-window-drag-exclude=""
        >
          {navigation && <BrandLogo label={t("app.name")} markOnly />}
          <div
            className="commandbar-inert-content"
            inert={overlay ? true : undefined}
          >
            {sidebarToggleAvailable && (
              <button
                ref={sidebarToggle}
                className="icon-button focus-ring"
                disabled={!leftToggleAvailable}
                aria-controls={
                  leftToggleAvailable
                    ? wideWorkbench && leftAvailable
                      ? "workspace-task-list"
                      : "workspace-sidebar"
                    : undefined
                }
                aria-expanded={
                  leftToggleAvailable ? effectiveLeftOpen : undefined
                }
                aria-label={sidebarToggleLabel}
                title={
                  leftToggleAvailable
                    ? sidebarToggleLabel
                    : t("app.sidebar_unavailable")
                }
                onClick={toggleLeft}
              >
                <Icon name="sidebar" />
              </button>
            )}
            <button
              className="icon-button focus-ring"
              ref={searchButton}
              aria-label={t("search.open")}
              onClick={(event) => onSearch(event.currentTarget)}
            >
              <Icon name="search" />
            </button>
            {onNewTask &&
              leftAvailable &&
              !effectiveLeftOpen &&
              !showingConversations && (
                <button
                  type="button"
                  className="icon-button focus-ring"
                  aria-label={t("task.new")}
                  title={`${t("task.new")} (${newTaskShortcut})`}
                  disabled={newTaskDisabled}
                  onClick={onNewTask}
                >
                  <Icon name="new-task" />
                </button>
              )}
          </div>
        </div>
        <div
          className="commandbar-context"
          data-visible={contextVisible}
          data-native-window-drag-exclude={overlay ? "" : undefined}
        >
          <div
            className="commandbar-inert-content"
            inert={overlay ? true : undefined}
          >
            {contextVisible && (
              <span className="commandbar-task">{taskTitle}</span>
            )}
          </div>
        </div>
        <div
          className="commandbar-alert-slot"
          data-native-window-drag-exclude=""
        >
          <span
            className="sr-only"
            role="status"
            aria-live="polite"
            aria-atomic="true"
          >
            <span key={attentionAnnouncement?.key ?? 0}>
              {attentionAnnouncement === undefined
                ? (attentionNotice ?? "")
                : (attentionAnnouncement?.text ?? "")}
            </span>
          </span>
          <div
            className="commandbar-inert-content"
            inert={overlay ? true : undefined}
          >
            <div className="commandbar-context-actions">{headerActions}</div>
            {!showingConversations && (
              <button
                type="button"
                ref={rightPanelToggleRef}
                className="icon-button commandbar-task-panel-toggle focus-ring"
                aria-controls="task-panel"
                aria-expanded={effectiveRightPanelOpen}
                aria-label={t(
                  effectiveRightPanelOpen
                    ? "task_panel.hide"
                    : "task_panel.open",
                )}
                title={t(
                  effectiveRightPanelOpen
                    ? "task_panel.hide"
                    : "task_panel.open",
                )}
                onClick={(event) => onToggleRightPanel(event.currentTarget)}
              >
                <Icon name="sidebar-right" />
              </button>
            )}

            {attentionNotice && (
              <details
                ref={attentionDetails}
                className="commandbar-alert"
                data-recovering={attentionBusy}
                onFocusCapture={(event) => {
                  attentionHadFocus.current = true;
                  attentionFocusedElement.current = event.target as HTMLElement;
                }}
                onBlurCapture={(event) => {
                  if (
                    !event.currentTarget.contains(
                      event.relatedTarget as Node | null,
                    )
                  ) {
                    attentionHadFocus.current = false;
                    if (
                      event.relatedTarget !== null ||
                      attentionFocusedElement.current?.isConnected
                    )
                      attentionFocusedElement.current = null;
                  }
                }}
              >
                <summary aria-label={attentionNotice}>
                  {attentionBusy ? (
                    <i
                      className="connection-recovery-mark"
                      aria-hidden="true"
                    />
                  ) : (
                    <Icon name="warning" />
                  )}
                  <span>{attentionNotice}</span>
                </summary>
                <div className="commandbar-alert-content">
                  {attentionContent ?? <p>{attentionNotice}</p>}
                </div>
              </details>
            )}
          </div>
        </div>
        <WindowControls
          labels={{
            controls: t("window.controls"),
            minimize: t("window.minimize"),
            maximize: t("window.maximize"),
            restore: t("window.restore"),
            close: t("window.close"),
          }}
        />
      </WindowTitlebar>

      <div
        className="app-columns"
        inert={overlay ? true : undefined}
        onClickCapture={(event) => {
          const first = firstImageClick.current;
          firstImageClick.current = null;
          if (
            !onEnlargeReplyImage ||
            !(event.target instanceof Element) ||
            !event.currentTarget.contains(event.target) ||
            event.button !== 0 ||
            event.ctrlKey ||
            event.metaKey ||
            event.altKey ||
            event.shiftKey
          )
            return;
          const image = event.target.closest<HTMLButtonElement>(
            ".task-stage button.reply-image-open",
          );
          if (event.detail === 1 && image) {
            firstImageClick.current = {
              opener: image,
              openedPanel: !effectiveRightPanelOpen,
              x: event.clientX,
              y: event.clientY,
            };
          }
          // Opening the panel can move or cover the original button between
          // clicks. The browser's click count still identifies the gesture.
          if (
            event.detail === 2 &&
            first?.opener.isConnected &&
            effectiveRightPanelOpen &&
            (image === first.opener ||
              (first.openedPanel &&
                Math.hypot(event.clientX - first.x, event.clientY - first.y) <=
                  5)) &&
            onEnlargeReplyImage(first.opener)
          ) {
            event.preventDefault();
            event.stopPropagation();
          }
        }}
      >
        {(leftAvailable || navigationVisible) && (
          <aside
            id="workspace-sidebar"
            className="workspace-sidebar"
            aria-hidden={!sidebarVisible}
            inert={!sidebarVisible}
          >
            {navigation?.(dismissDrawer)}
            {left && (
              <div
                id="workspace-task-list"
                className="workspace-task-list"
                hidden={!effectiveLeftOpen}
              >
                {left(dismissDrawer)}
              </div>
            )}
          </aside>
        )}
        {effectiveLeftOpen && wideWorkbench && (
          <ResizableSeparator
            className="workspace-resize-handle"
            label={t("app.resize_sidebar")}
            value={columns.dockedListWidth}
            minimum={minimumLeftWidth}
            maximum={columns.leftMaximum}
            step={leftWidthStep}
            onChange={setLeftWidth}
            onCommit={(width) =>
              writeLocalPreference(leftWidthPreference, String(width))
            }
            onResizeStart={() => setResizingLeft(true)}
            onResizeEnd={() => setResizingLeft(false)}
          />
        )}
        <section
          className="task-stage"
          onPointerDown={(event) => {
            const target = event.target;
            blankStagePress.current =
              effectiveRightPanelOpen &&
              !overlay &&
              !drawerOpen &&
              event.button === 0 &&
              !event.ctrlKey &&
              !event.metaKey &&
              !event.shiftKey &&
              target instanceof HTMLElement &&
              event.currentTarget.contains(target) &&
              target.matches(blankStageSelector)
                ? {
                    target,
                    x: event.clientX,
                    y: event.clientY,
                    hadSelection: window.getSelection()?.isCollapsed === false,
                  }
                : null;
          }}
          onPointerCancel={() => {
            blankStagePress.current = null;
          }}
          onClick={(event) => {
            const pressed = blankStagePress.current;
            blankStagePress.current = null;
            if (
              !effectiveRightPanelOpen ||
              overlay ||
              drawerOpen ||
              event.defaultPrevented ||
              event.detail !== 1 ||
              !pressed ||
              pressed.target !== event.target ||
              pressed.hadSelection ||
              window.getSelection()?.isCollapsed === false ||
              Math.hypot(event.clientX - pressed.x, event.clientY - pressed.y) >
                5
            )
              return;
            onDismissRightPanel();
          }}
          inert={drawerOpen}
          ref={taskStageRef}
          aria-label={taskStageLabel}
          role={taskStageLabel ? "group" : undefined}
          tabIndex={taskStageLabel ? -1 : undefined}
        >
          {children}
        </section>
        {effectiveRightPanelOpen && rightPanelDocked && (
          <ResizableSeparator
            className="task-panel-resize-handle"
            label={t("app.resize_task_panel")}
            value={columns.rightWidth}
            minimum={columns.rightMinimum}
            maximum={columns.rightMaximum}
            step={rightWidthStep}
            reverse
            onChange={changeRightWidth}
            onCommit={commitRightWidth}
            onResizeStart={() => setResizingRight(true)}
            onResizeEnd={() => setResizingRight(false)}
          />
        )}
        <aside
          id="task-panel"
          ref={rightPanelElement}
          className="task-panel"
          aria-labelledby={
            effectiveRightPanelOpen ? "task-panel-title" : undefined
          }
          aria-hidden={!effectiveRightPanelOpen}
          inert={!effectiveRightPanelOpen}
        >
          {effectiveRightPanelOpen || rightPanelPresent ? rightPanel : null}
        </aside>
      </div>

      {overlay && <div className="app-overlay-layer">{overlay}</div>}

      {drawerOpen && !overlay && (
        <button
          className="panel-scrim"
          aria-label={t("app.dismiss_panels")}
          onClick={dismissDrawer}
        />
      )}
    </main>
  );
}
