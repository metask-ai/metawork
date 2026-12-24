import { useEffect, useState } from "react";

export type FilePreviewMode = "preview" | "source";

export type TaskPanelTabViewState = {
  previewMode: FilePreviewMode;
  scrollTop: number;
  expandedFiles: Record<string, boolean>;
  outputFilter?: { query: string; category: string; expanded: boolean };
};

const defaultViewState: TaskPanelTabViewState = {
  previewMode: "preview",
  scrollTop: 0,
  expandedFiles: {},
};

export function useTaskPanelViewStates(validTabIds: ReadonlySet<string>) {
  const [states, setStates] = useState<Record<string, TaskPanelTabViewState>>(
    {},
  );

  function stateFor(tabId: string): TaskPanelTabViewState {
    return states[tabId] ?? defaultViewState;
  }

  function update(
    tabId: string,
    updateState: (current: TaskPanelTabViewState) => TaskPanelTabViewState,
  ) {
    setStates((current) => ({
      ...current,
      [tabId]: updateState(current[tabId] ?? defaultViewState),
    }));
  }

  useEffect(() => {
    setStates((current) => {
      const next = Object.fromEntries(
        Object.entries(current).filter(([tabId]) => validTabIds.has(tabId)),
      );
      return Object.keys(next).length === Object.keys(current).length
        ? current
        : next;
    });
  }, [validTabIds]);

  return {
    stateFor,
    // Opening a file from a reply asks for its rendered result. Merely
    // switching between existing tabs still restores the user's last mode.
    showResult(tabId: string) {
      if (stateFor(tabId).previewMode !== "source") return;
      update(tabId, (current) => ({
        ...current,
        previewMode: "preview",
        scrollTop: 0,
      }));
    },
    reset(tabId: string) {
      setStates((current) => {
        if (!(tabId in current)) return current;
        const next = { ...current };
        delete next[tabId];
        return next;
      });
    },
    setPreviewMode(tabId: string, previewMode: FilePreviewMode) {
      update(tabId, (current) => ({ ...current, previewMode }));
    },
    setScrollTop(tabId: string, scrollTop: number) {
      update(tabId, (current) => ({ ...current, scrollTop }));
    },
    setOutputFilter(
      tabId: string,
      outputFilter: TaskPanelTabViewState["outputFilter"],
    ) {
      update(tabId, (current) => ({ ...current, outputFilter }));
    },
    setFilesExpanded(
      tabId: string,
      keys: readonly string[],
      expanded: boolean,
    ) {
      update(tabId, (current) => ({
        ...current,
        expandedFiles: {
          ...current.expandedFiles,
          ...Object.fromEntries(keys.map((key) => [key, expanded])),
        },
      }));
    },
  };
}
