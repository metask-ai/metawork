import { Files } from "lucide-react";
import {
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type CSSProperties,
  type ReactNode,
} from "react";
import { Icon } from "../../components/ui/Icon.tsx";
import { Tooltip } from "../../components/ui/tooltip.tsx";
import { ResizableSeparator } from "../../components/ui/ResizableSeparator.tsx";
import { FileTypeIcon } from "../../components/FileTypeIcon.tsx";
import { useI18n } from "../../i18n/context.ts";
import {
  FileMenuScope,
  useOpenFileMenu,
  type MenuFile,
} from "../../components/FileMenu.tsx";
import { contextMenuProps } from "../../components/ui/context-menu-anchor.ts";
import type { TaskPanelTab } from "./task-panel-state.ts";
import type { WebPage } from "./web-pages.ts";

function pathSegments(path: string): string[] {
  return path.split(/[\\/]/).filter(Boolean);
}

function revealTaskPanelTab(list: HTMLElement, tab: HTMLElement): void {
  const shortcut = list.querySelector<HTMLElement>("[data-list]");
  if (tab === shortcut) return;
  const listRect = list.getBoundingClientRect();
  const start = listRect.left + (shortcut?.offsetWidth ?? 0);
  const tabRect = tab.getBoundingClientRect();
  if (tabRect.left < start) list.scrollLeft -= start - tabRect.left;
  else if (tabRect.right > listRect.right)
    list.scrollLeft += tabRect.right - listRect.right;
}

export function taskPanelTabLabels(tabs: TaskPanelTab[]): Map<string, string> {
  const labels = new Map<string, string>();
  const previews = tabs.filter((tab) => "displayPath" in tab);
  for (const tab of previews) {
    const fallback = pathSegments(tab.displayPath).at(-1) ?? tab.displayPath;
    const base = tab.title || fallback;
    const peers = previews.filter(
      (candidate) =>
        (candidate.title || pathSegments(candidate.displayPath).at(-1)) ===
        base,
    );
    if (peers.length === 1) {
      labels.set(tab.tabId, base);
      continue;
    }
    const segments = pathSegments(tab.displayPath);
    let label = tab.displayPath;
    for (let length = 2; length <= segments.length; length += 1) {
      const suffix = segments.slice(-length).join("/");
      if (
        peers.every(
          (candidate) =>
            candidate.tabId === tab.tabId ||
            pathSegments(candidate.displayPath).slice(-length).join("/") !==
              suffix,
        )
      ) {
        label = suffix;
        break;
      }
    }
    const identical = peers.filter(
      (candidate) => candidate.displayPath === tab.displayPath,
    );
    if (identical.length > 1)
      label = `${label} · ${identical.findIndex((candidate) => candidate.tabId === tab.tabId) + 1}`;
    labels.set(tab.tabId, label);
  }
  return labels;
}

/** The host an address names, for a page without a title. */
function addressHost(address: string): string {
  try {
    return new URL(address).host || address;
  } catch {
    return address;
  }
}

type TaskPanelProps = {
  title: string;
  listSearch?: ReactNode;
  tabs: TaskPanelTab[];
  activeTabId: string | null;
  /** The file a tab shows, whose menu its button opens. */
  fileOf?: (tab: TaskPanelTab) => MenuFile | null;
  /** The web page a tab shows now, which may be an HTML file's. */
  webPageOf?: (tab: TaskPanelTab) => WebPage | undefined;
  /** Opens a tab for a web page; without it there is no button for one. */
  onOpenWebPage?: (opener: HTMLButtonElement) => void;
  fileTreeOpen: boolean;
  onToggleFileTree: () => void;
  fileTree?: ReactNode;
  children: ReactNode;
  actions?: ReactNode;
  onSelectTab: (tabId: string) => void;
  onCloseTab: (tabId: string) => void;
};

export function TaskPanel(props: TaskPanelProps) {
  return (
    <FileMenuScope
      className="task-panel-scope"
      resetKey={props.tabs[0]?.taskId}
      noticeKey={props.activeTabId ?? ""}
    >
      <TaskPanelFrame {...props} />
    </FileMenuScope>
  );
}

function TaskPanelFrame({
  title,
  listSearch,
  tabs: sessionTabs,
  activeTabId,
  fileOf,
  webPageOf,
  onOpenWebPage,
  fileTreeOpen,
  onToggleFileTree,
  fileTree,
  children,
  actions,
  onSelectTab,
  onCloseTab,
}: TaskPanelProps) {
  const { t } = useI18n();
  const openMenu = useOpenFileMenu();
  // The output list is the panel's starting view. Show its shortcut only
  // when there are other views to switch between.
  const outputs = sessionTabs.find((tab) => tab.kind === "outputs");
  const listOnly = !!outputs && sessionTabs.length === 1;
  const tabs =
    outputs && sessionTabs[0] !== outputs
      ? [outputs, ...sessionTabs.filter((tab) => tab !== outputs)]
      : sessionTabs;
  const labels = taskPanelTabLabels(tabs);
  const fileTreeToggleLabel = t(
    fileTreeOpen ? "task_panel.hide_file_tree" : "task_panel.show_file_tree",
  );
  const [focusedTabId, setFocusedTabId] = useState(activeTabId);
  const tabList = useRef<HTMLDivElement | null>(null);
  const tabButtons = useRef(new Map<string, HTMLButtonElement>());
  const body = useRef<HTMLDivElement>(null);
  const [bodyWidth, setBodyWidth] = useState(600);
  const [fileTreeWidth, setFileTreeWidth] = useState(200);
  const [resizingTree, setResizingTree] = useState(false);
  const treeMaximum = Math.min(480, Math.floor(bodyWidth * 0.6));
  const treeMinimum = Math.min(132, treeMaximum);
  const treeWidth = Math.min(treeMaximum, Math.max(treeMinimum, fileTreeWidth));

  useEffect(() => {
    if (!fileTreeOpen) setResizingTree(false);
  }, [fileTreeOpen]);

  useLayoutEffect(() => {
    const element = body.current;
    if (!element) return;
    const measure = () => {
      const width = element.getBoundingClientRect().width;
      if (width > 0) setBodyWidth(width);
    };
    const observer =
      typeof ResizeObserver === "undefined"
        ? null
        : new ResizeObserver(measure);
    observer?.observe(element);
    window.addEventListener("resize", measure);
    measure();
    return () => {
      observer?.disconnect();
      window.removeEventListener("resize", measure);
    };
  }, []);

  function revealTab(tabId: string) {
    const list = tabList.current;
    const tab = tabButtons.current.get(tabId)?.parentElement;
    if (!list || !tab) return;
    revealTaskPanelTab(list, tab);
  }

  useEffect(() => {
    if (
      focusedTabId &&
      tabs.some((candidate) => candidate.tabId === focusedTabId)
    )
      return;
    setFocusedTabId(activeTabId ?? tabs[0]?.tabId ?? null);
  }, [activeTabId, focusedTabId, tabs]);

  useLayoutEffect(() => {
    if (!activeTabId) return;
    revealTab(activeTabId);
  }, [activeTabId]);

  /**
   * Whether a tab shows a page of the web. A file's tab does once its page
   * has gone there, and then does not go by the file's name.
   */
  function onWeb(tab: TaskPanelTab): boolean {
    if (tab.kind === "web") return true;
    return webPageOf?.(tab)?.file === null;
  }

  function labelFor(tab: TaskPanelTab): string {
    if (tab.kind === "outputs") return t("outputs.title");
    if (onWeb(tab)) {
      const page = webPageOf?.(tab);
      return (
        page?.title ||
        (page?.address ? addressHost(page.address) : t("web_page.new_tab"))
      );
    }
    if (tab.kind === "web") return t("web_page.new_tab");
    return tab.kind === "review"
      ? t("file_changes.review")
      : (labels.get(tab.tabId) ?? tab.displayPath);
  }

  function moveTabFocus(currentTabId: string, key: string) {
    const index = tabs.findIndex((tab) => tab.tabId === currentTabId);
    if (index < 0) return;
    const nextIndex =
      key === "Home"
        ? 0
        : key === "End"
          ? tabs.length - 1
          : key === "ArrowLeft"
            ? (index - 1 + tabs.length) % tabs.length
            : key === "ArrowRight"
              ? (index + 1) % tabs.length
              : index;
    const next = tabs[nextIndex];
    if (!next || next.tabId === currentTabId) return;
    setFocusedTabId(next.tabId);
    revealTab(next.tabId);
    tabButtons.current.get(next.tabId)?.focus({ preventScroll: true });
  }

  return (
    <div
      className="task-panel-frame"
      data-list-search={listSearch ? true : undefined}
    >
      <header className="task-panel-header">
        <h2 id="task-panel-title" className="sr-only">
          {title}
        </h2>
        {listOnly ? (
          <div
            className="task-panel-header-spacer"
            data-task-panel-tab-id={outputs.tabId}
            tabIndex={-1}
          >
            {listSearch}
          </div>
        ) : tabs.length > 0 ? (
          <div
            ref={tabList}
            className="task-panel-tabs"
            role="tablist"
            aria-label={t("task_panel.tabs")}
          >
            {tabs.map((tab, index) => {
              const active = tab.tabId === activeTabId;
              const isList = tab.kind === "outputs";
              const label = labelFor(tab);
              const tabDomId = `task-panel-tab-${index}`;
              const file = fileOf?.(tab);
              const menu = contextMenuProps(
                openMenu && file && ((event) => openMenu(file, event)),
              );
              return (
                <div
                  className="task-panel-tab-item"
                  data-active={active}
                  data-list={isList || undefined}
                  key={tab.tabId}
                >
                  <button
                    ref={(element) => {
                      if (element) tabButtons.current.set(tab.tabId, element);
                      else tabButtons.current.delete(tab.tabId);
                    }}
                    type="button"
                    id={tabDomId}
                    data-task-panel-tab-id={tab.tabId}
                    className="task-panel-tab focus-ring"
                    role="tab"
                    aria-label={isList ? label : undefined}
                    aria-selected={active}
                    aria-controls="task-panel-tabpanel"
                    tabIndex={
                      tab.tabId === (focusedTabId ?? activeTabId) ? 0 : -1
                    }
                    title={
                      isList
                        ? t("outputs.all_files")
                        : "displayPath" in tab && !onWeb(tab)
                          ? tab.displayPath
                          : // A page names itself; its address says what it is.
                            (webPageOf?.(tab)?.address ?? label)
                    }
                    onFocus={() => setFocusedTabId(tab.tabId)}
                    onClick={() => onSelectTab(tab.tabId)}
                    {...menu}
                    onKeyDown={(event) => {
                      menu.onKeyDown?.(event);
                      if (
                        !["ArrowLeft", "ArrowRight", "Home", "End"].includes(
                          event.key,
                        )
                      )
                        return;
                      event.preventDefault();
                      moveTabFocus(tab.tabId, event.key);
                    }}
                  >
                    {isList ? (
                      <Files size={16} strokeWidth={1.7} aria-hidden="true" />
                    ) : onWeb(tab) ? (
                      <Icon name="globe" />
                    ) : "displayPath" in tab ? (
                      <FileTypeIcon name={tab.displayPath} />
                    ) : (
                      <Icon name="file-diff" />
                    )}
                    {!isList && <span>{label}</span>}
                  </button>
                  {!isList && (
                    <button
                      type="button"
                      className="task-panel-tab-close focus-ring"
                      aria-label={t("task_panel.close_tab", { title: label })}
                      onClick={() => onCloseTab(tab.tabId)}
                    >
                      <Icon name="close" />
                    </button>
                  )}
                </div>
              );
            })}
          </div>
        ) : (
          <div className="task-panel-header-spacer" />
        )}
        <div className="task-panel-header-actions">
          {!listOnly && tabs.length > 0 && (
            <span className="task-panel-context-action-slot">{actions}</span>
          )}
          {onOpenWebPage && (
            <Tooltip.Root>
              <Tooltip.Trigger
                render={
                  <button
                    type="button"
                    className="task-panel-header-action focus-ring"
                    aria-label={t("web_page.open")}
                    onClick={(event) => onOpenWebPage(event.currentTarget)}
                  />
                }
              >
                <Icon name="globe" />
              </Tooltip.Trigger>
              <Tooltip.Portal>
                <Tooltip.Positioner side="bottom" align="end">
                  <Tooltip.Popup>{t("web_page.open")}</Tooltip.Popup>
                </Tooltip.Positioner>
              </Tooltip.Portal>
            </Tooltip.Root>
          )}
          <Tooltip.Root>
            <Tooltip.Trigger
              render={
                <button
                  type="button"
                  className="task-panel-header-action task-panel-file-tree-toggle focus-ring"
                  aria-label={fileTreeToggleLabel}
                  aria-expanded={fileTreeOpen}
                  aria-controls="task-panel-file-tree"
                  onClick={onToggleFileTree}
                />
              }
            >
              <Icon name="file-tree" />
            </Tooltip.Trigger>
            <Tooltip.Portal>
              <Tooltip.Positioner side="bottom" align="end">
                <Tooltip.Popup>{fileTreeToggleLabel}</Tooltip.Popup>
              </Tooltip.Positioner>
            </Tooltip.Portal>
          </Tooltip.Root>
        </div>
      </header>
      <div
        ref={body}
        className="task-panel-body"
        data-resizing-tree={resizingTree}
        style={{ "--file-tree-width": `${treeWidth}px` } as CSSProperties}
      >
        {activeTabId ? (
          <div
            id="task-panel-tabpanel"
            className="task-panel-content"
            role={listOnly ? undefined : "tabpanel"}
            aria-labelledby={
              listOnly
                ? undefined
                : `task-panel-tab-${tabs.findIndex((tab) => tab.tabId === activeTabId)}`
            }
          >
            {children}
          </div>
        ) : (
          <div className="task-panel-content">{children}</div>
        )}
        <div
          className="task-panel-file-tree-slot"
          data-open={fileTreeOpen}
          aria-hidden={!fileTreeOpen}
          inert={!fileTreeOpen}
        >
          {fileTreeOpen && (
            <ResizableSeparator
              className="task-panel-tree-resize-handle"
              label={t("task_panel.resize_file_tree")}
              value={treeWidth}
              minimum={treeMinimum}
              maximum={treeMaximum}
              step={16}
              reverse
              onChange={setFileTreeWidth}
              onCommit={setFileTreeWidth}
              onResizeStart={() => setResizingTree(true)}
              onResizeEnd={() => setResizingTree(false)}
            />
          )}
          <aside
            id="task-panel-file-tree"
            className="task-panel-file-tree"
            aria-label={t("task_panel.file_tree")}
          >
            <h3 className="task-panel-file-tree-heading">
              <Icon name="workspace" />
              {t("task_panel.file_tree")}
            </h3>
            {fileTree}
          </aside>
        </div>
      </div>
    </div>
  );
}
