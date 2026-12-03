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
const readTask = async (taskId) =>
  (await fetchWorkbenchSnapshot(invoke, { ...initialViewScope, taskId }))
    .taskPage?.task;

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

async function completedRun(taskId, previous, label) {
  return waitFor(label, async () => {
    const task = await readTask(taskId);
    const last = task?.runs.at(-1);
    if (
      !last ||
      last.id === previous ||
      task.activeOperation !== null ||
      !last.terminal
    )
      return null;
    check(
      last.terminal.outcome === "completed",
      `${label}: ${JSON.stringify(last.terminal)}`,
    );
    return last;
  });
}

function renderedRuns(viewport) {
  return Array.from(
    viewport.querySelectorAll("[data-run-id]"),
    (run) => run.dataset.runId,
  );
}

async function selectTask(taskId) {
  const row = await waitFor("Task row", () =>
    document.querySelector(
      `.task-list-item[data-task-id="${CSS.escape(taskId)}"]`,
    ),
  );
  row.click();
  await waitFor("selected Task composer", () =>
    document.getElementById(`task-approval-mode-${taskId}`),
  );
  return waitFor("conversation viewport", () =>
    document.querySelector(viewportSelector),
  );
}

async function loadHistory(viewport, history) {
  await waitFor(
    "initial four history Runs",
    () => renderedRuns(viewport).length === 4,
  );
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
  // The viewport's scroll event restores following-latest state without a
  // smooth-scroll animation still running when the timed reply begins.
  viewport.scrollTop = viewport.scrollHeight;
  await waitFor(
    "conversation at bottom",
    () =>
      viewport.scrollHeight - viewport.clientHeight - viewport.scrollTop <= 2 &&
      !document.querySelector(".ai-conversation-jump"),
  );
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

async function measure(viewport, taskId, id, history) {
  const loadedRuns = renderedRuns(viewport).length;
  check(
    loadedRuns === history.length,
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
    renderedRuns(viewport).join(",") === [...history, runId].join(","),
    `${id}: Renderer Run IDs changed during measurement`,
  );
  // Read the terminal data only after frame collection. While collecting,
  // the real Renderer is the only snapshot consumer.
  const terminal = await completedRun(taskId, history.at(-1), id);
  check(terminal.id === runId, `${id}: terminal Run from another reply`);
  return { id, loadedRuns, frames, finalText: terminal.output.response };
}

export async function runStreamingTimingRenderer({ cases, receipt }) {
  let result;
  try {
    const createTask = await taskFactory();
    const samples = [];
    for (const { id, loadedRuns } of cases) {
      const taskId = await createTask();
      const history = [];
      for (let index = 0; index < loadedRuns; index++) {
        const operationId = `history-${index + 1}`;
        await send(taskId, operationId);
        const finished = await completedRun(
          taskId,
          history.at(-1),
          operationId,
        );
        history.push(finished.id);
      }
      const viewport = await selectTask(taskId);
      if (loadedRuns) await loadHistory(viewport, history);
      samples.push(await measure(viewport, taskId, id, history));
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
