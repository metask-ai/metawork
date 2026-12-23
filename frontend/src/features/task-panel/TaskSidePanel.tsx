import type { ReactNode } from "react";
import type { MarkdownWebLink } from "../../components/ai/Markdown.tsx";
import { VersionNote } from "../../components/VersionNote.tsx";
import { useI18n } from "../../i18n/context.ts";
import { FileChangesView } from "./FileChangesView.tsx";
import {
  FilePreviewRefreshAction,
  FilePreviewView,
  type FilePreviewViewState,
} from "./FilePreviewView.tsx";
import { taskPanelFile, type TaskPanelControl } from "./hooks.ts";
import { TaskPanel } from "./TaskPanel.tsx";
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
  outputs,
  listSearch,
}: {
  panel: TaskPanelControl;
  webLink: MarkdownWebLink;
  /** Every output of the Task, one kind of row whatever made it. */
  outputs: ReactNode;
  listSearch: ReactNode;
}) {
  const { t } = useI18n();
  const { target, previews, views, fileChanges } = panel;
  const panelTarget = target.target;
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
    panelTarget.kind !== "empty" &&
    previewTarget !== undefined &&
    panelTarget.taskId === previewTarget.taskId &&
    ((panelTarget.kind === "preview" &&
      previewTarget.kind === "reference" &&
      panelTarget.runId === previewTarget.runId &&
      panelTarget.referenceId === previewTarget.fileReferenceId) ||
      ((panelTarget.kind === "output" ||
        panelTarget.kind === "outputVersion") &&
        previewTarget.kind === panelTarget.kind &&
        panelTarget.runId === previewTarget.runId &&
        panelTarget.outputId === previewTarget.outputId) ||
      (panelTarget.kind === "workspace" &&
        previewTarget.kind === "workspace" &&
        panelTarget.workspaceId === previewTarget.workspaceId &&
        panelTarget.workspaceEpoch === previewTarget.workspaceEpoch &&
        panelTarget.path === previewTarget.path));
  const versionTab =
    target.activeTab?.kind === "outputVersion" ? target.activeTab : null;
  const versionPreview =
    versionTab && previewMatchesTarget ? filePreviewViewState?.preview : null;
  // A copy that was there when the tab opened and is not now was cleared.
  // One of a kind that has no preview is there all the same, and says so.
  const versionGap =
    versionTab &&
    (versionTab.version.unavailable ??
      (versionPreview?.state === "missing"
        ? "cleared"
        : versionPreview?.state === "unsupported" && !versionPreview.reason
          ? "no_preview"
          : null));
  const reviewMatchesTarget =
    panelTarget.kind === "review" &&
    fileChanges.kind !== "closed" &&
    panelTarget.taskId === fileChanges.taskId &&
    panelTarget.runId === fileChanges.runId;
  const title =
    panelTarget.kind === "empty"
      ? t("task_panel.title")
      : panelTarget.kind === "review"
        ? t("file_changes.review")
        : panelTarget.kind === "outputs"
          ? t("outputs.title")
          : previewMatchesTarget && filePreviewViewState
            ? filePreviewViewState.selected.displayPath
            : t("file_preview.title");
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
      tabs={target.session.tabs}
      activeTabId={target.session.activeTabId}
      actions={
        !target.waitingForRun &&
        previewMatchesTarget &&
        filePreviewViewState &&
        // A kept copy never changes: there is nothing to read again.
        !versionTab ? (
          <FilePreviewRefreshAction
            state={filePreviewViewState}
            onRefresh={panel.refreshPreview}
          />
        ) : null
      }
      onSelectTab={target.selectTab}
      onCloseTab={panel.closeTab}
    >
      {versionTab && (
        <VersionNote
          version={versionTab.version}
          copy={
            versionGap === null || versionGap === "no_preview"
              ? taskPanelFile(versionTab)
              : null
          }
          onLatest={panel.openLatestOfVersion}
        />
      )}
      {target.waitingForRun ? (
        <p role="status" aria-busy="true">
          {t("common.loading")}
        </p>
      ) : outputs ? (
        outputs
      ) : panelTarget.kind === "empty" ? (
        <p className="task-panel-empty">{t("task_panel.empty")}</p>
      ) : versionGap ? (
        <div className="task-panel-resource-state">
          <p>{t(`outputs.version.${versionGap}`)}</p>
        </div>
      ) : previewMatchesTarget && filePreviewViewState ? (
        <FilePreviewView
          key={activePreview?.tabId}
          state={filePreviewViewState}
          file={target.activeTab ? taskPanelFile(target.activeTab) : null}
          webLink={webLink}
          mode={activePanelView?.previewMode ?? "preview"}
          scrollTop={activePanelView?.scrollTop ?? 0}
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
      ) : panelTarget.kind === "review" && reviewMatchesTarget ? (
        <FileChangesView
          key={`${fileChanges.taskId}:${fileChanges.runId}`}
          changes={fileChanges.changes}
          diffs={fileChanges.diffs}
          expandedFiles={activePanelView?.expandedFiles ?? {}}
          focus={fileChanges.focus}
          scrollTop={activePanelView?.scrollTop ?? 0}
          onFileExpandedChange={(displayPath, expanded) => {
            if (target.activeTab)
              views.setFileExpanded(
                target.activeTab.tabId,
                displayPath,
                expanded,
              );
          }}
          onFocusHandled={panel.fileChangeFocusHandled}
          onScrollTopChange={(scrollTop) => {
            if (target.activeTab)
              views.setScrollTop(target.activeTab.tabId, scrollTop);
          }}
          onLoad={panel.loadFileChangeDiff}
          registerDisabled={!panel.outputRegistrationAvailable}
          onRegister={(changeId, signal) =>
            panel.registerOutput(
              fileChanges.taskId,
              fileChanges.runId,
              changeId,
              signal,
            )
          }
        />
      ) : null}
    </TaskPanel>
  );
}
