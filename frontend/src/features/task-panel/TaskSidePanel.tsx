import type { ReactNode } from "react";
import type { MarkdownWebLink } from "../../components/ai/Markdown.tsx";
import { Tabs } from "../../components/ui/tabs.tsx";
import { useI18n } from "../../i18n/context.ts";
import { useStore } from "../../stores/react/use-store.ts";
import { FileChangesView } from "./FileChangesView.tsx";
import {
  FilePreviewRefreshAction,
  FilePreviewView,
  type FilePreviewViewState,
} from "./FilePreviewView.tsx";
import { taskPanelFile, type TaskPanelControl } from "./hooks.ts";
import { htmlFileTab } from "./task-panel-state.ts";
import { TaskPanel } from "./TaskPanel.tsx";
import { WebPageView } from "./WebPageView.tsx";
import { WorkspaceFileTree } from "./WorkspaceFileTree.tsx";

/**
 * The Task panel's content, from the App's one instance of useTaskPanel:
 * its tabs, the file tree, and the active tab's preview, review or
 * outputs. The outputs list is the Task content's own view, so the App
 * hands it in.
 */
export function TaskSidePanel({
  panel,
  webLink,
  onOpenInBrowser,
  outputs,
  listSearch,
}: {
  panel: TaskPanelControl;
  webLink: MarkdownWebLink;
  /** Hands an address to the system browser; false when it could not. */
  onOpenInBrowser: (address: string) => Promise<boolean>;
  /** Every output of the Task, one kind of row whatever made it. */
  outputs: ReactNode;
  listSearch: ReactNode;
}) {
  const { t } = useI18n();
  const { target, previews, views, fileChanges } = panel;
  const panelTarget = target.target;
  const webPages = useStore(panel.webPages);
  const activePreview =
    target.activeTab && target.activeTab.kind !== "review"
      ? previews.resources[target.activeTab.tabId]
      : undefined;
  const filePreviewViewState: FilePreviewViewState | null = !activePreview
    ? null
    : {
        selected: activePreview.reference,
        ...(activePreview.kind === "loading"
          ? { phase: "loading", preview: null }
          : {
              phase: activePreview.rereading ? "rereading" : "settled",
              preview: activePreview.preview,
              next: activePreview.next,
            }),
      };
  const activePanelView = target.activeTab
    ? views.stateFor(target.activeTab.tabId)
    : null;
  const previewTarget = activePreview?.target;
  const previewMatchesTarget =
    activePreview !== undefined &&
    panelTarget.kind !== "empty" &&
    previewTarget !== undefined &&
    panelTarget.taskId === previewTarget.taskId &&
    ((panelTarget.kind === "preview" &&
      previewTarget.kind === "reference" &&
      panelTarget.runId === previewTarget.runId &&
      panelTarget.referenceId === previewTarget.fileReferenceId) ||
      (panelTarget.kind === "output" &&
        previewTarget.kind === "output" &&
        panelTarget.runId === previewTarget.runId &&
        panelTarget.outputId === previewTarget.outputId) ||
      (panelTarget.kind === "workspace" &&
        previewTarget.kind === "workspace" &&
        panelTarget.workspaceId === previewTarget.workspaceId &&
        panelTarget.workspaceEpoch === previewTarget.workspaceEpoch &&
        panelTarget.path === previewTarget.path));
  const reviewTab =
    target.activeTab?.kind === "review" ? target.activeTab : null;
  const htmlTab = htmlFileTab(target.activeTab);
  const shownPage = target.activeTab && panel.webPageShown(target.activeTab);
  const title =
    panelTarget.kind === "empty"
      ? t("task_panel.title")
      : panelTarget.kind === "review"
        ? t("file_changes.review")
        : panelTarget.kind === "outputs"
          ? t("outputs.title")
          : panelTarget.kind === "web"
            ? t("web_page.title")
            : htmlTab
              ? htmlTab.displayPath
              : previewMatchesTarget && filePreviewViewState
                ? filePreviewViewState.selected.displayPath
                : t("file_preview.title");
  const page = shownPage && (
    <WebPageView
      key={shownPage}
      pages={panel.webPages}
      pageId={shownPage}
      onOpenInBrowser={onOpenInBrowser}
      fileAt={(path) =>
        htmlTab?.displayPath === path
          ? taskPanelFile(htmlTab)
          : panel.treeFile(path)
      }
    />
  );
  const filePreview = previewMatchesTarget && filePreviewViewState && (
    <FilePreviewView
      key={activePreview.tabId}
      state={filePreviewViewState}
      file={target.activeTab ? taskPanelFile(target.activeTab) : null}
      webLink={webLink}
      onOpenInBrowser={onOpenInBrowser}
      mode={activePanelView?.previewMode ?? "preview"}
      scrollTop={activePanelView?.scrollTop ?? 0}
      documentPosition={views.documentPosition(activePreview.tabId)}
      onModeChange={(mode) => {
        if (target.activeTab)
          views.setPreviewMode(target.activeTab.tabId, mode);
      }}
      onScrollTopChange={(scrollTop) => {
        if (target.activeTab)
          views.setScrollTop(target.activeTab.tabId, scrollTop);
      }}
      onRetry={panel.refreshPreview}
      onNextSettled={(next) => {
        if (activePreview) previews.showNext(activePreview.tabId, next);
      }}
    />
  );
  return (
    <TaskPanel
      title={title}
      listSearch={listSearch}
      fileTreeOpen={panel.fileTreeOpen}
      onToggleFileTree={panel.toggleFileTree}
      fileTree={
        <WorkspaceFileTree
          key={panel.treeScope}
          tree={panel.tree}
          available={panel.workspaceFilesAvailable}
          selectedPath={
            target.activeTab && "displayPath" in target.activeTab
              ? target.activeTab.displayPath
              : null
          }
          onOpen={panel.openTreeFile}
          fileOf={panel.treeFile}
        />
      }
      fileOf={taskPanelFile}
      webPageOf={(tab) => webPages[panel.webPageShown(tab) ?? ""]}
      onOpenWebPage={
        panel.webPagesAvailable
          ? (opener) => panel.openWebPage(null, opener)
          : undefined
      }
      tabs={target.session.tabs}
      activeTabId={target.session.activeTabId}
      actions={
        !target.waitingForRun &&
        !shownPage &&
        previewMatchesTarget &&
        filePreviewViewState ? (
          <FilePreviewRefreshAction
            state={filePreviewViewState}
            onRefresh={panel.refreshPreview}
          />
        ) : null
      }
      onSelectTab={target.selectTab}
      onCloseTab={panel.closeTab}
    >
      {target.waitingForRun ? (
        <p role="status" aria-busy="true">
          {t("common.loading")}
        </p>
      ) : outputs ? (
        outputs
      ) : panelTarget.kind === "empty" ? (
        <p className="task-panel-empty">{t("task_panel.empty")}</p>
      ) : htmlTab && (page || filePreview) ? (
        <Tabs.Root
          key={htmlTab.tabId}
          render={<section />}
          className="task-panel-resource-view"
          value={page ? "page" : "source"}
          onValueChange={(value) =>
            value === "page"
              ? panel.showWebPage(htmlTab)
              : panel.showSource(htmlTab)
          }
        >
          <Tabs.List
            className="task-panel-preview-modes"
            aria-label={t("file_preview.mode")}
          >
            <Tabs.Tab value="page">{t("web_page.title")}</Tabs.Tab>
            <Tabs.Tab value="source">{t("file_preview.source")}</Tabs.Tab>
          </Tabs.List>
          {/* One panel, whatever it shows: a second one still leaving would
              take half of the page's room. */}
          <Tabs.Panel
            value={page ? "page" : "source"}
            className="min-h-0 flex-1 pt-0"
          >
            {page || filePreview}
          </Tabs.Panel>
        </Tabs.Root>
      ) : page ? (
        page
      ) : filePreview ? (
        filePreview
      ) : reviewTab ? (
        <FileChangesView
          key={JSON.stringify([
            reviewTab.taskId,
            fileChanges.opening,
            fileChanges.scope,
          ])}
          review={fileChanges}
          manifest={panel.runManifest}
          filesAvailable={panel.workspaceFilesAvailable}
          menuFile={panel.changedFile}
          onOpenFile={panel.openTreeFile}
          onScopeChange={panel.reviewTurn}
          expandedFiles={activePanelView?.expandedFiles ?? {}}
          onFilesExpandedChange={(keys, expanded) =>
            views.setFilesExpanded(reviewTab.tabId, keys, expanded)
          }
          scrollTop={activePanelView?.scrollTop ?? 0}
          onScrollTopChange={(scrollTop) =>
            views.setScrollTop(reviewTab.tabId, scrollTop)
          }
        />
      ) : null}
    </TaskPanel>
  );
}
