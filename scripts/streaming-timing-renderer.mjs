// Bundled separately and injected only into the desktop timing fixture.
import { commands } from "../frontend/src/bridge/commands.ts";
import { initialViewScope } from "../frontend/src/bridge/contracts.ts";
import { fetchWorkbenchSnapshot } from "../frontend/src/bridge/snapshot/snapshot-client.ts";

const viewportSelector = ".ai-conversation-viewport";
const provisional = '[data-output-disposition="provisional"]';
const final = '[data-output-disposition="final"]';

function check(condition, message) {
  if (!condition) throw new Error(message);
}

async function waitFor(label, read, timeoutMs = 20_000) {
  const deadline = performance.now() + timeoutMs;
  let lastError;
  while (performance.now() < deadline) {
    try {
      const value = await read();
      if (value) return value;
    } catch (error) {
      if (error?.message !== "StaleSnapshot") throw error;
      lastError = error;
    }
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  throw new Error(`Timed out waiting for ${label}`, { cause: lastError });
}

const invoke = (command, payload) => window.zero.invoke(command, payload);

async function taskFactory() {
  await waitFor(
    "Renderer bootstrap",
    () => window.zero?.invoke && document.querySelector("textarea"),
  );
  const chosen = await invoke(commands.chooseWorkspace, {});
  check(chosen?.selected, "The automation Workspace choice failed");
  const { workspaceId } = chosen;
  const snapshot = await waitFor(
    "fixture model and Workspace Skill catalog",
    async () => {
      const view = await fetchWorkbenchSnapshot(invoke);
      const workspace = view.workspaces.find((item) => item.id === workspaceId);
      return view.models.customProviders[0]?.models.length &&
        ["ready", "degraded"].includes(workspace?.skillCatalog.availability)
        ? { workspace, model: view.models.customProviders[0] }
        : null;
    },
  );
  const { workspace, model } = snapshot;
  return async () => {
    const created = await invoke(commands.createTask, {
      projectId: null,
      workspace: {
        kind: "manual",
        workspaceId,
        expectedWorkspaceEpoch: workspace.epoch,
      },
      modelSelection: {
        targetModelRef: { sourceId: model.id, modelId: model.models[0].id },
        expectedSourceGeneration: model.sourceGeneration,
        expectedCatalogGeneration: model.catalogGeneration,
      },
      expectedSkillCatalogRevision: workspace.skillCatalog.revision,
      expectedSkillSelectionRevision: workspace.skillCatalog.selectionRevision,
      approvalMode: "manual",
    });
    check(created?.accepted, `Task create failed: ${JSON.stringify(created)}`);
    return created.taskId;
  };
}

async function send(taskId, operationId) {
  const sent = await invoke(commands.sendInput, {
    taskId,
    operationId,
    input: { kind: "text", text: "Review" },
  });
  check(
    sent?.outcome === "accepted",
    `${operationId} failed: ${JSON.stringify(sent)}`,
  );
}

async function completedRun(taskId, runId, history, label) {
  return waitFor(label, async () => {
    const { taskPage } = await fetchWorkbenchSnapshot(invoke, {
      ...initialViewScope,
      taskId,
    });
    const last = taskPage?.task.runs.at(-1);
    if (
      !last ||
      last.id !== runId ||
      taskPage.task.activeOperation !== null ||
      !last.terminal
    )
      return null;
    check(
      last.terminal.outcome === "completed",
      `${label}: ${JSON.stringify(last.terminal)}`,
    );
    check(
      taskPage.runManifest.map((run) => run.id).join(",") ===
        [...history, runId].join(",") &&
        taskPage.runManifest.every(
          (run) => run.terminal?.outcome === "completed",
        ),
      `${label}: Product did not confirm the expected completed Runs`,
    );
    return last;
  });
}

function runElements(viewport) {
  return Array.from(viewport.querySelectorAll("[data-run-id]"));
}

function renderedRuns(viewport) {
  return runElements(viewport).map((run) => run.dataset.runId);
}

const selectedTaskRow = '.task-list-item[aria-current="page"]';

async function selectTask(taskId, phase) {
  const rowSelector = `.task-list-item[data-task-id="${CSS.escape(taskId)}"]`;
  const getRow = () => document.querySelector(rowSelector);
  const getTrigger = () =>
    document.getElementById(`task-approval-mode-${taskId}`);
  const started = performance.now();
  let clickedAt = null;
  let selectedAt = null;
  try {
    await waitFor("Task row", () => {
      const row = getRow();
      if (!row || row.disabled) return false;
      // Find and click in one turn. An intervening snapshot can replace a row.
      clickedAt = performance.now();
      row.click();
      return true;
    });
    await waitFor("Task row selection", () =>
      document.querySelector(`${rowSelector}[aria-current="page"]`),
    );
    selectedAt = performance.now();
    return await waitFor("selected Task composer and conversation", () => {
      const workbench = document.querySelector(
        '.workbench-view[data-view="task"]',
      );
      const selected = document.querySelector(
        `${rowSelector}[aria-current="page"]`,
      );
      return selected && workbench?.contains(getTrigger())
        ? workbench.querySelector(viewportSelector)
        : null;
    });
  } catch (error) {
    const row = getRow();
    const workbench = document.querySelector(".workbench-view");
    const elapsed = (at) => (at === null ? null : Math.round(at - started));
    const diagnostic = {
      phase,
      taskId,
      rowPresent: Boolean(row),
      rowDisabled: row?.disabled ?? null,
      selectedTaskId:
        document.querySelector(selectedTaskRow)?.dataset.taskId ?? null,
      view: workbench?.dataset.view ?? null,
      visibleApprovalTrigger:
        workbench?.querySelector('[id^="task-approval-mode-"]')?.id ?? null,
      conversationPresent: Boolean(workbench?.querySelector(viewportSelector)),
      newTaskDisabled:
        document.querySelector(".sidebar-new-task")?.disabled ?? null,
      visibility: document.visibilityState,
      clickedAfterMs: elapsed(clickedAt),
      selectedAfterMs: elapsed(selectedAt),
      elapsedMs: elapsed(performance.now()),
    };
    throw new Error(`${error.message}: ${JSON.stringify(diagnostic)}`, {
      cause: error,
    });
  }
}

async function seedHistory(viewport, taskId, count) {
  const history = [];
  // Snapshot begin replaces the window's frozen read. Only the live
  // Renderer reads snapshots while these runs are generating revisions.
  for (let index = 0; index < count; index++) {
    const operationId = `history-${index + 1}`;
    await send(taskId, operationId);
    const runId = await waitFor(
      `${operationId} terminal reply in Renderer`,
      () => {
        const latest = runElements(viewport).at(-1);
        return latest &&
          latest.dataset.runId !== history.at(-1) &&
          latest.querySelector(final) &&
          latest.querySelector('.message-info-bar[data-role="assistant"]') &&
          !document.querySelector(".composer-stop")
          ? latest.dataset.runId
          : null;
      },
    );
    history.push(runId);
  }
  return history;
}

async function loadHistory(viewport, history) {
  const start = performance.now();
  let loaded = 4;
  while (loaded < history.length) {
    viewport.scrollTop = 0;
    // The wheel handler also handles paging when the scrollbar is already at
    // zero. It calls the same HistoryGoal path as an upward user scroll.
    viewport.dispatchEvent(
      new WheelEvent("wheel", {
        bubbles: true,
        cancelable: true,
        deltaY: -120,
      }),
    );
    loaded = await waitFor(`history page after ${loaded} Runs`, () => {
      const count = renderedRuns(viewport).length;
      return count > loaded ? count : null;
    });
  }
  check(
    renderedRuns(viewport).join(",") === history.join(","),
    "Renderer did not retain all expected history Runs",
  );
  const pagingMs = performance.now() - start;
  // The viewport's scroll event restores following-latest state without a
  // smooth-scroll animation still running when the timed reply begins.
  viewport.scrollTop = viewport.scrollHeight;
  await waitFor(
    "conversation at bottom",
    () =>
      viewport.scrollHeight - viewport.clientHeight - viewport.scrollTop <= 2 &&
      !document.querySelector(".ai-conversation-jump"),
  );
  return pagingMs;
}

function includesOutput(record, selector) {
  const target =
    record.target.nodeType === Node.ELEMENT_NODE
      ? record.target
      : record.target.parentElement;
  if (target?.closest(selector)) return true;
  return Array.from(record.addedNodes).some(
    (node) =>
      node.nodeType === Node.ELEMENT_NODE &&
      (node.matches(selector) || node.querySelector(selector)),
  );
}

async function measure(viewport, taskId, id, history, loadedHistory) {
  const loadedRuns = renderedRuns(viewport).length;
  check(
    renderedRuns(viewport).join(",") === loadedHistory.join(","),
    `${id}: wrong number of Runs before sending`,
  );
  const prior = new Set(history);
  const frames = [];
  let pending = null;
  let hidden = document.visibilityState !== "visible";
  const noteVisibility = () => {
    hidden ||= document.visibilityState !== "visible";
  };
  document.addEventListener("visibilitychange", noteVisibility);
  let finish;
  const finished = new Promise((resolve) => {
    finish = resolve;
  });
  const observer = new MutationObserver((records) => {
    if (
      pending === null &&
      records.some(
        (record) =>
          record.type !== "attributes" && includesOutput(record, provisional),
      )
    ) {
      pending = requestAnimationFrame((timestamp) => {
        frames.push(performance.timeOrigin + timestamp);
        pending = null;
      });
    }
    if (records.some((record) => includesOutput(record, final))) {
      for (const reply of viewport.querySelectorAll(final)) {
        const runId = reply.closest("[data-run-id]")?.dataset.runId;
        if (runId && !prior.has(runId)) finish(runId);
      }
    }
  });
  observer.observe(viewport, {
    subtree: true,
    childList: true,
    characterData: true,
    attributes: true,
    attributeFilter: ["data-output-disposition"],
  });
  const timeout = setTimeout(() => finish(null), 100_000);
  let runId;
  try {
    await send(taskId, id);
    runId = await finished;
    check(runId, `${id}: terminal reply did not appear in the Renderer`);
    check(!hidden, `${id}: WebView was hidden while measuring`);
  } finally {
    clearTimeout(timeout);
    observer.disconnect();
    if (pending !== null) cancelAnimationFrame(pending);
    document.removeEventListener("visibilitychange", noteVisibility);
  }
  check(
    renderedRuns(viewport).join(",") === [...loadedHistory, runId].join(","),
    `${id}: Renderer Run IDs changed during measurement`,
  );
  // Read the terminal data only after frame collection. While collecting,
  // the real Renderer is the only snapshot consumer.
  const terminal = await completedRun(taskId, runId, history, id);
  return { id, loadedRuns, frames, finalText: terminal.output.response };
}

export async function runStreamingTimingRenderer({ cases, receipt }) {
  let result;
  try {
    const createTask = await taskFactory();
    const samples = [];
    const otherTask = await createTask();
    for (const { id, historyRuns, loadedRuns } of cases) {
      const taskId = await createTask();
      let viewport = await selectTask(taskId, `${id} initial selection`);
      let history = [];
      let pagingMs = null;
      if (historyRuns) {
        history = await seedHistory(viewport, taskId, historyRuns);
        await selectTask(otherTask, "leave seeded history");
        viewport = await selectTask(taskId, "reopen seeded history");
        await waitFor(
          "initial four history Runs",
          () =>
            renderedRuns(viewport).join(",") === history.slice(-4).join(","),
        );
        if (loadedRuns === historyRuns)
          pagingMs = await loadHistory(viewport, history);
      }
      const sample = await measure(
        viewport,
        taskId,
        id,
        history,
        history.slice(-loadedRuns),
      );
      samples.push({ ...sample, pagingMs });
    }
    result = { samples };
  } catch (error) {
    result = {
      error: [String(error), error?.stack].filter(Boolean).join("\n"),
    };
  }
  const response = await fetch(receipt, {
    method: "POST",
    body: JSON.stringify(result),
  });
  check(response.ok, `Renderer receipt failed: HTTP ${response.status}`);
}
