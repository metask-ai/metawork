import type { ReactNode } from "react";
import type { MarkdownWebLink } from "../../components/ai/Markdown.tsx";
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
 * hands it in; `attention` is the App's locator of a request that needs
 * the person.
 */
export function TaskSidePanel({
  panel,
  attention,
  webLink,
  outputs,
}: {
  panel: TaskPanelControl;
  attention: ReactNode;
  webLink: MarkdownWebLink;
  /** The Task's outputs, shown in the outputs tab. */
  outputs: ReactNode;
}) {
  const { t } = useI18n();
  const { target, previews, views, fileChanges, task } = panel;
  const panelTarget = target.target;
  const activePreview =
    target.activeTab && target.activeTab.kind !== "review"
      ? previews.resources[target.activeTab.tabId]
      : undefined;
  const filePreviewViewState: FilePreviewViewState | null = !activePreview
    ? null
    : {
        selected: activePreview.reference,
        phase: activePreview.kind === "loading" ? "loading" : "settled",
        preview:
          activePreview.kind === "loading" ? null : activePreview.preview,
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
      (panelTarget.kind === "workspace" &&
        previewTarget.kind === "workspace" &&
        panelTarget.workspaceId === previewTarget.workspaceId &&
        panelTarget.workspaceEpoch === previewTarget.workspaceEpoch &&
        panelTarget.path === previewTarget.path));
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
      attention={attention}
      actions={
        !target.waitingForRun &&
        (panelTarget.kind === "preview" || panelTarget.kind === "workspace") &&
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
      ) : panelTarget.kind === "empty" ? (
        <p className="task-panel-empty">{t("task_panel.empty")}</p>
      ) : (panelTarget.kind === "preview" ||
          panelTarget.kind === "workspace") &&
        previewMatchesTarget &&
        filePreviewViewState ? (
        <FilePreviewView
          key={JSON.stringify([
            activePreview?.tabId,
            activePreview?.requestGeneration,
          ])}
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
        />
      ) : panelTarget.kind === "outputs" && task?.conversationOutputs ? (
        <div className="task-panel-review">
          {task.conversationOutputs.length === 0 && (
            <p className="task-panel-empty">{t("outputs.empty")}</p>
          )}
          {outputs}
        </div>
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
