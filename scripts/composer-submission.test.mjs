import { productStateFixture } from "./test-support/product-view-fixture.mjs";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement, createRef, useState } from "react";
import { createServer } from "vite";
import { holdSyncFailures } from "./test-support/sync-failures.mjs";

const dom = new JSDOM("<!doctype html><html><body></body></html>", {
  pretendToBeVisual: true,
  url: "http://localhost/",
});
if (!dom.window.PointerEvent) dom.window.PointerEvent = dom.window.MouseEvent;
// This suite exercises the app shell; the logo's canvas has its own tests.
dom.window.HTMLCanvasElement.prototype.getContext = () => null;

Object.assign(globalThis, {
  window: dom.window,
  document: dom.window.document,
  Node: dom.window.Node,
  NodeFilter: dom.window.NodeFilter,
  DocumentFragment: dom.window.DocumentFragment,
  Element: dom.window.Element,
  HTMLElement: dom.window.HTMLElement,
  HTMLButtonElement: dom.window.HTMLButtonElement,
  HTMLInputElement: dom.window.HTMLInputElement,
  MutationObserver: dom.window.MutationObserver,
  CustomEvent: dom.window.CustomEvent,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  PointerEvent: dom.window.PointerEvent,
});
const resizeObservers = [];
globalThis.ResizeObserver = class {
  constructor(callback) {
    this.callback = callback;
    this.target = null;
    resizeObservers.push(this);
  }

  observe(target) {
    this.target = target;
  }

  disconnect() {
    this.target = null;
  }

  notify(width = 320) {
    this.callback([
      {
        target: this.target,
        contentRect: { width },
      },
    ]);
  }
};
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});

if (!HTMLElement.prototype.hasPointerCapture)
  HTMLElement.prototype.hasPointerCapture = () => false;
if (!HTMLElement.prototype.setPointerCapture)
  HTMLElement.prototype.setPointerCapture = () => undefined;
if (!HTMLElement.prototype.releasePointerCapture)
  HTMLElement.prototype.releasePointerCapture = () => undefined;
if (!HTMLElement.prototype.scrollIntoView)
  HTMLElement.prototype.scrollIntoView = () => undefined;
HTMLButtonElement.prototype.getBoundingClientRect = () => ({
  x: 16,
  y: 16,
  width: 320,
  height: 36,
  top: 16,
  right: 336,
  bottom: 52,
  left: 16,
  toJSON() {
    return this;
  },
});

const { act, cleanup, fireEvent, render, screen, waitFor, within } =
  await import("./renderer-testing-library.mjs");
const { default: userEvent } = await import("@testing-library/user-event");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
await holdSyncFailures(vite);
const { SkillRequests } = await vite.ssrLoadModule(
  "/src/services/requests/skills.ts",
);
const { FileRequests } = await vite.ssrLoadModule(
  "/src/services/requests/files.ts",
);
const { WorkspaceRequests } = await vite.ssrLoadModule(
  "/src/services/requests/workspaces.ts",
);
const { AttachmentRequests } = await vite.ssrLoadModule(
  "/src/services/requests/attachments.ts",
);
const { TaskRequests } = await vite.ssrLoadModule(
  "/src/services/requests/tasks.ts",
);

const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");
test.afterEach(() => cleanup());
test.after(async () => {
  await vite.close();
  dom.window.close();
});

function pasteItems(target, items) {
  const event = new window.Event("paste", { bubbles: true, cancelable: true });
  Object.defineProperty(event, "clipboardData", {
    value: {
      items,
      get files() {
        throw new Error("Do not extract the same clipboard files twice");
      },
      getData: () => "companion clipboard text",
    },
  });
  fireEvent(target, event);
  return event;
}

function imageItem(file) {
  return { kind: "file", type: file.type, getAsFile: () => file };
}

/** A Host that keeps drafts in a map, as Product Control keeps them on disk. */
function draftKey(slot) {
  return `${slot.kind}:${slot.taskId ?? slot.project ?? slot.operationId}`;
}
function fakeDraftHost(stored) {
  return {
    describeDrafts: async () => {
      const description = {
        available: true,
        store: "c".repeat(32),
        tasks: [],
        projects: [],
        handoffs: [],
      };
      for (const [key, value] of stored) {
        const [kind, id] = key.split(":");
        if (kind === "task") description.tasks.push(id);
        else if (kind === "new") description.projects.push(id);
        else if (kind === "handoff")
          description.handoffs.push({ operationId: id, ...value });
      }
      return description;
    },
    readDraft: async (slot) => {
      const value = stored.get(draftKey(slot));
      return value === undefined
        ? { state: "missing", value: null }
        : { state: "ready", value: structuredClone(value) };
    },
    writeDraft: async (slot, value) => {
      if (value === null) {
        stored.delete(draftKey(slot));
        return "removed";
      }
      stored.set(draftKey(slot), structuredClone(value));
      return "saved";
    },
    importLegacyDrafts: async () => new Map(),
  };
}

async function renderSubmissionApp(
  ctx,
  {
    newTask = false,
    draft = null,
    attachmentsEnabled,
    active = false,
    inputReady = true,
    workspace,
    drafts = new Map(),
  } = {},
) {
  window.matchMedia = (query) => ({
    matches: false,
    media: query,
    addEventListener() {},
    removeEventListener() {},
  });
  globalThis.CSS ??= { escape: (value) => value.replace(/["\\]/g, "\\$&") };
  const { default: App } = await vite.ssrLoadModule("/src/app/App.tsx");
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  const snapshot = JSON.parse(
    await readFile(
      "frontend/src/contracts/__fixtures__/app-snapshot.fixture",
      "utf8",
    ),
  );
  snapshot.capabilities.automaticWorkspaces = true;
  if (workspace) Object.assign(snapshot.workspaces[0], workspace);
  if (attachmentsEnabled !== undefined)
    snapshot.capabilities.attachments.enabled = attachmentsEnabled;
  const task = structuredClone(snapshot.tasks[0]);
  Object.assign(task, {
    title: "Submission task",
    activeOperation: null,
    currentRunId: null,
    currentRunPhase: null,
    runs: [],
  });
  if (active) {
    const live = structuredClone(snapshot.tasks[0].runs[0]);
    Object.assign(live, {
      phase: "running",
      terminal: null,
      activity: { kind: "waiting_model" },
      additionalInputs: [],
    });
    Object.assign(task, {
      activeOperation: { kind: "run", id: live.id },
      currentRunId: live.id,
      currentRunPhase: "running",
      runs: [live],
      pendingUi: null,
      inputReady,
    });
  }
  task.skillCatalog.availability = "unavailable";
  snapshot.tasks = newTask ? [] : [task];
  let revision;
  let rejectRevision;
  let connectionGeneration = 0;
  // A generation whose reads fail: a lost sync that only a new one ends.
  let failingGeneration = null;
  let resolveRun;
  const createResolvers = [];
  const createRejectors = [];
  const createRequests = [];
  const running = new Promise((resolve) => {
    resolveRun = resolve;
  });
  const inputs = [],
    deliveries = [],
    targets = [],
    operationIds = [],
    cancellations = [];
  let creations = 0;
  let shortcut = () => {};
  for (const [name, fn] of Object.entries({
    ...fakeDraftHost(drafts),
    available: () => true,
    onShortcut: (consume) => {
      shortcut = consume;
      return () => {};
    },
    onHostSignal: () => () => {},
    onTaskOpen: () => () => {},
    onAppRevision: (callback, reject) => {
      revision = callback;
      rejectRevision = reject;
      return () => {};
    },
    connect: async () => String(++connectionGeneration),
    disconnect: async () => {},
    ping: async () => {},
    fetchSnapshot: async (scope) => {
      if (failingGeneration === connectionGeneration)
        throw new Error("read unavailable");
      const { personalSkills, ...view } = snapshot;
      return productStateFixture(view, scope);
    },
    "skills.readScope": async (_generation, _epoch, _reader, target) =>
      target
        ? {
            available: true,
            catalog:
              target.kind === "personal" && snapshot.personalSkills
                ? snapshot.personalSkills
                : task.skillCatalog,
            sourceDiscovery: null,
            management: null,
          }
        : null,
    "tasks.create": (...args) => {
      creations += 1;
      createRequests.push(args);
      return new Promise((resolve, reject) => {
        createResolvers.push(resolve);
        createRejectors.push(reject);
      });
    },
    cancel: async (taskId, runId) => {
      cancellations.push([taskId, runId]);
      return { taskId, runId, cancelRequested: true };
    },
    "tasks.stop": async (taskId) => {
      cancellations.push([taskId]);
    },
    "tasks.sendInput": (operationId, taskId, input, delivery) => {
      inputs.push([taskId, null, input]);
      deliveries.push(delivery);
      targets.push({ taskId });
      operationIds.push(operationId);
      return running.then((result) => {
        if (result instanceof Error) throw result;
        if (result.outcome) return result;
        return {
          taskId,
          operationId,
          outcome: result.accepted ? "accepted" : "rejected",
          reason: result.accepted ? null : result.reason,
        };
      });
    },
  }))
    if (name.startsWith("skills."))
      ctx.mock.method(
        SkillRequests.prototype,
        name.slice("skills.".length),
        fn,
      );
    else if (name.startsWith("tasks."))
      ctx.mock.method(TaskRequests.prototype, name.slice("tasks.".length), fn);
    else ctx.mock.method(BridgeClient.prototype, name, fn);
  render(
    createElement(
      I18nContext.Provider,
      {
        value: {
          locale: "en-US",
          setLocale() {},
          t: (id, values) => translate("en-US", id, values),
        },
      },
      createElement(App),
    ),
  );
  await waitFor(() => assert.ok(revision));
  await waitFor(() =>
    assert.ok(
      document.querySelector(".composer-bar textarea") &&
        !document.querySelector(".composer-bar textarea").disabled,
    ),
  );
  if (!newTask) {
    const button = (
      await screen.findAllByRole("button", { name: /Submission task/ })
    )[0];
    fireEvent.click(button);
    await screen.findByRole("button", {
      name: "Task information",
      exact: true,
    });
  }
  const textarea = document.querySelector(".composer-bar textarea");
  return {
    textarea,
    /** The Host sends a native shortcut (`app.zon`). */
    shortcut: (id) => act(async () => shortcut({ id })),
    drafts,
    snapshot,
    task,
    inputs,
    deliveries,
    targets,
    operationIds,
    cancellations,
    creations: () => creations,
    createRequests,
    connectionGeneration: () => connectionGeneration,
    loseSync: async () => {
      failingGeneration = connectionGeneration;
      snapshot.revision = String(BigInt(snapshot.revision) + 1n);
      await act(async () =>
        revision(snapshot.revision, snapshot.securityEpoch ?? "1"),
      );
    },
    publish: async () => {
      snapshot.revision = String(BigInt(snapshot.revision) + 1n);
      await act(async () =>
        revision(snapshot.revision, snapshot.securityEpoch ?? "1"),
      );
    },
    created: async (createdTask = task, index = 0) =>
      act(async () => {
        const workspace = createRequests[index]?.[0];
        createdTask.projectId = createRequests[index]?.[5] ?? null;
        if (workspace?.kind === "manual") {
          createdTask.workspaceId = workspace.workspaceId;
          if (workspace.ensureProjectEntry) {
            const directory = snapshot.workspaces.find(
              (candidate) => candidate.id === workspace.workspaceId,
            );
            directory.projectEntry = true;
            createdTask.projectId = workspace.workspaceId;
          }
        }
        createResolvers[index]({
          accepted: true,
          taskId: createdTask.id,
          projectId: createdTask.projectId,
          bindingEpoch: createdTask.binding.epoch,
          mcpAuthority: { kind: "ready", selection: "none" },
        });
      }),
    rejectCreation: async (reason, blockingTaskId, index = 0) =>
      act(async () =>
        createResolvers[index]({
          accepted: false,
          taskId: null,
          projectId: null,
          bindingEpoch: null,
          mcpAuthority: null,
          reason,
          ...(blockingTaskId ? { blockingTaskId } : {}),
        }),
      ),
    loseCreationReply: async (index = 0) =>
      act(async () => createRejectors[index](new Error("creation reply lost"))),
    settle: async (result = { accepted: true }) =>
      act(async () => resolveRun(result)),
  };
}

test("isolated Task hides its controls, keeps the draft and allows other Tasks, new Tasks and retry", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  const { TaskDetailContractError } = await vite.ssrLoadModule(
    "/src/contracts/contract-error.ts",
  );
  const other = {
    ...structuredClone(fixture.task),
    id: "98",
    title: "Another task",
  };
  fixture.snapshot.tasks.push(other);
  fireEvent.change(fixture.textarea, {
    target: { value: "retain this draft" },
  });
  let broken = true;
  const reads = [];
  ctx.mock.method(BridgeClient.prototype, "fetchSnapshot", async (scope) => {
    reads.push(scope.taskId);
    const view = productStateFixture(fixture.snapshot, scope);
    if (scope.taskId === fixture.task.id && broken)
      throw new TaskDetailContractError(
        scope.taskId,
        view.securityEpoch,
        view.revision,
        "private diagnostic",
      );
    return view;
  });
  await fixture.publish();
  const reload = () => screen.getByRole("button", { name: "Reload task" });
  await waitFor(() => assert.equal(reload().disabled, false));
  assert.equal(document.querySelector(".composer-bar textarea"), null);
  assert.equal(
    screen.queryByRole("button", { name: "Task information" }),
    null,
  );
  assert.equal(screen.queryByText(/private diagnostic/), null);
  assert.deepEqual(reads, [fixture.task.id, null]);
  await fixture.publish();
  await waitFor(() => assert.equal(reads.length, 3));
  assert.equal(reads.at(-1), null);
  fireEvent.click(screen.getAllByRole("button", { name: /Another task/ })[0]);
  await screen.findByRole("button", { name: "Task information" });
  assert.equal(reads.at(-1), other.id);
  assert.equal(document.querySelector(".composer-bar textarea").value, "");
  fireEvent.click(
    screen.getByRole("button", { name: "New task", exact: true }),
  );
  await waitFor(() =>
    assert.equal(
      document.querySelector(".composer-bar textarea").disabled,
      false,
    ),
  );
  fireEvent.click(
    screen.getAllByRole("button", { name: /Submission task/ })[0],
  );
  await waitFor(() => assert.equal(reload().disabled, false));
  broken = false;
  fireEvent.click(reload());
  await waitFor(() =>
    assert.equal(
      document.querySelector(".composer-bar textarea")?.value,
      "retain this draft",
    ),
  );
  assert.equal(fixture.connectionGeneration(), 1);
  assert.equal(fixture.inputs.length, 0);
});

test("an isolated Task's receipt cannot trigger history reads or Stop in another Task or draft", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  const { TaskDetailContractError } = await vite.ssrLoadModule(
    "/src/contracts/contract-error.ts",
  );
  const other = {
    ...structuredClone(fixture.task),
    id: "98",
    title: "Idle task",
  };
  fixture.snapshot.tasks.push(other);
  await sendOne(fixture, "A is waiting");
  const operationId = fixture.operationIds[0];
  fixture.task.inputSubmissions = [
    {
      submission: {
        operationId,
        receivedAtUnixMs: null,
        presentationOrder: null,
        anchorRunId: null,
        afterOutputCount: 0,
      },
      input: { kind: "text", text: "A is waiting", redacted: false },
      state: "waiting",
      reason: null,
    },
  ];
  fixture.snapshot.revision = "2";
  let broken = true;
  const reads = [];
  ctx.mock.method(BridgeClient.prototype, "fetchSnapshot", async (scope) => {
    const view = productStateFixture(fixture.snapshot, scope);
    reads.push(view);
    if (scope.taskId === fixture.task.id && broken)
      throw new TaskDetailContractError(
        scope.taskId,
        view.securityEpoch,
        view.revision,
        "bad detail",
      );
    return view;
  });
  await fixture.settle();
  await screen.findByRole("button", { name: "Reload task" });
  fireEvent.click(screen.getAllByRole("button", { name: /Idle task/ })[0]);
  await screen.findByRole("button", { name: "Task information" });
  for (const revision of ["3", "4"]) {
    await fixture.publish();
    await waitFor(() => assert.equal(reads.at(-1).revision, revision));
    assert.equal(reads.at(-1).scope.taskId, other.id);
    assert.deepEqual(reads.at(-1).receipts, [
      { taskId: fixture.task.id, operationId, observed: true },
    ]);
    assert.equal(screen.queryByRole("button", { name: "Stop task" }), null);
    assert.ok(screen.getByRole("button", { name: "Send" }));
  }
  const editor = document.querySelector(".composer-bar textarea");
  fireEvent.keyDown(editor, { key: "Escape" });
  fireEvent.keyDown(editor, { key: "Escape" });
  fireEvent.click(
    screen.getByRole("button", { name: "New task", exact: true }),
  );
  await waitFor(() => assert.equal(reads.at(-1).scope.taskId, null));
  assert.equal(screen.queryByRole("button", { name: "Stop task" }), null);
  assert.deepEqual(fixture.cancellations, []);
  assert.equal(
    reads.filter((v) => v.scope.taskId === fixture.task.id).length,
    1,
  );
  broken = false;
  fireEvent.click(
    screen.getAllByRole("button", { name: /Submission task/ })[0],
  );
  fireEvent.click(await screen.findByRole("button", { name: "Stop task" }));
  await waitFor(() =>
    assert.deepEqual(fixture.cancellations, [[fixture.task.id]]),
  );
  assert.equal(fixture.inputs.length, 1);
});

test("Stop names only its Task: the queued messages stay in the conversation as stopped and none goes to the draft", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { active: true });
  const message = (operationId, text, state = "waiting") => ({
    submission: {
      operationId,
      receivedAtUnixMs: "1792390000000",
      presentationOrder: null,
      anchorRunId: fixture.task.runs[0].id,
      afterOutputCount: 0,
    },
    input: { kind: "text", text, redacted: false },
    state,
    reason: null,
    queue:
      state === "waiting"
        ? { phase: "queued", insertBlocker: null, insertNotice: null }
        : null,
    ...(state === "cancelled" ? { retryAvailable: true } : {}),
  });
  fixture.task.inputSubmissions = [
    message("queued-a", "first"),
    message("queued-b", "second"),
  ];
  await fixture.publish();
  await screen.findByText("second");
  const stops = [];
  ctx.mock.method(TaskRequests.prototype, "stop", async (...args) => {
    stops.push(args);
    // Every queued message stays in the record as stopped, each with the
    // copy it may be sent again from.
    fixture.task.inputSubmissions = [
      message("queued-a", "first", "cancelled"),
      message("queued-b", "second", "cancelled"),
    ];
    return { taskId: args[0], stopRequested: true };
  });
  await act(async () =>
    fireEvent.click(screen.getByRole("button", { name: "Stop task" })),
  );
  assert.deepEqual(stops, [[fixture.task.id]]);
  await fixture.publish();
  await waitFor(() =>
    assert.equal(screen.getAllByRole("button", { name: "Resend" }).length, 2),
  );
  assert.equal(screen.getAllByRole("button", { name: "Delete" }).length, 2);
  assert.ok(screen.getByText("first"));
  assert.ok(screen.getByText("second"));
  assert.equal(document.querySelector(".composer-bar textarea").value, "");
});

test("a queued message taken back to edit stops on the Host, fills only an empty composer, and otherwise stays stopped", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { active: true });
  const queued = (operationId, text) => ({
    submission: {
      operationId,
      receivedAtUnixMs: "1792390000000",
      presentationOrder: null,
      anchorRunId: fixture.task.runs[0].id,
      afterOutputCount: 0,
    },
    input: { kind: "text", text, redacted: false },
    state: "waiting",
    reason: null,
    queue: { phase: "queued", insertBlocker: null, insertNotice: null },
  });
  // What the Host keeps of a message an edit stopped.
  const stopped = (operationId, text) => ({
    ...queued(operationId, text),
    state: "cancelled",
    queue: null,
    retryAvailable: true,
  });
  fixture.task.inputSubmissions = [
    queued("queued-a", "first"),
    queued("queued-b", "second"),
    queued("queued-c", "third"),
    queued("queued-d", "fourth"),
  ];
  await fixture.publish();
  await screen.findByText("second");
  const stops = [];
  ctx.mock.method(
    TaskRequests.prototype,
    "stopInput",
    (taskId, operationId) =>
      new Promise((resolve, reject) =>
        stops.push({ taskId, operationId, resolve, reject }),
      ),
  );
  const deletions = [];
  // What the Host had of the Task's draft when the stopped copy went.
  const draftAtDeletion = [];
  ctx.mock.method(
    TaskRequests.prototype,
    "deleteInput",
    async (taskId, operationId) => {
      deletions.push([taskId, operationId]);
      draftAtDeletion.push(fixture.drafts.get(`task:${taskId}`)?.draft.text);
      return { taskId, operationId, deleted: true, reason: null };
    },
  );
  const withdrawals = [];
  ctx.mock.method(TaskRequests.prototype, "withdrawInput", async (...args) => {
    withdrawals.push(args);
    throw new Error("an edit removes nothing outright");
  });
  const queue = () =>
    within(screen.getByRole("list", { name: "Queued messages" }));
  const editButtons = () => queue().getAllByRole("button", { name: "Edit" });
  const answer = (operationId) => ({
    taskId: fixture.task.id,
    operationId,
    stopped: true,
    reason: null,
  });

  // A composer with content takes nothing back: nothing is merged into it.
  fireEvent.change(fixture.textarea, { target: { value: "typing" } });
  assert.equal(editButtons()[0].disabled, true);
  assert.equal(editButtons()[0].title, "The composer has unsent content");
  // Into an empty composer the message comes back as it was, and its
  // stopped copy leaves the conversation.
  fireEvent.change(fixture.textarea, { target: { value: "" } });
  await waitFor(() => assert.equal(editButtons()[0].disabled, false));
  fireEvent.click(editButtons()[0]);
  assert.deepEqual(
    stops.map(({ taskId, operationId }) => [taskId, operationId]),
    [[fixture.task.id, "queued-a"]],
  );
  fixture.task.inputSubmissions = [
    stopped("queued-a", "first"),
    queued("queued-b", "second"),
    queued("queued-c", "third"),
    queued("queued-d", "fourth"),
  ];
  await act(async () => stops[0].resolve(answer("queued-a")));
  await waitFor(() => assert.equal(fixture.textarea.value, "first"));
  await waitFor(() =>
    assert.deepEqual(deletions, [[fixture.task.id, "queued-a"]]),
  );
  // The copy went only once the Host had the draft.
  assert.deepEqual(draftAtDeletion, ["first"]);
  assert.equal(fixture.inputs.length, 0);

  // The composer filled while the Host answered: nothing is merged and
  // nothing is sent. The message stays in the conversation as stopped,
  // with its own resend and delete, and the user is told once.
  fixture.task.inputSubmissions = [
    queued("queued-b", "second"),
    queued("queued-c", "third"),
    queued("queued-d", "fourth"),
  ];
  await fixture.publish();
  fireEvent.change(fixture.textarea, { target: { value: "" } });
  await waitFor(() => assert.equal(editButtons().length, 3));
  await waitFor(() => assert.equal(editButtons()[0].disabled, false));
  fireEvent.click(editButtons()[0]);
  assert.equal(stops.length, 2);
  assert.equal(stops[1].operationId, "queued-b");
  fireEvent.change(fixture.textarea, { target: { value: "new words" } });
  fixture.task.inputSubmissions = [
    stopped("queued-b", "second"),
    queued("queued-c", "third"),
    queued("queued-d", "fourth"),
  ];
  await act(async () => stops[1].resolve(answer("queued-b")));
  await waitFor(() =>
    assert.ok(
      screen.queryAllByText(
        "The composer had new content, so the message stays in the conversation as stopped.",
      ).length > 0,
    ),
  );
  assert.equal(fixture.textarea.value, "new words");
  assert.equal(fixture.inputs.length, 0);
  assert.equal(deletions.length, 1);

  // An answer that is lost is read back by the message's own operation id:
  // the record says it stopped, so it comes into the empty composer.
  fireEvent.change(fixture.textarea, { target: { value: "" } });
  await waitFor(() => assert.equal(editButtons()[0].disabled, false));
  fireEvent.click(editButtons()[0]);
  assert.equal(stops[2].operationId, "queued-c");
  fixture.task.inputSubmissions = [
    stopped("queued-b", "second"),
    stopped("queued-c", "third"),
    queued("queued-d", "fourth"),
  ];
  await act(async () => stops[2].reject(new Error("answer lost")));
  await waitFor(() => assert.equal(fixture.textarea.value, "third"));
  await waitFor(() =>
    assert.deepEqual(deletions[1], [fixture.task.id, "queued-c"]),
  );
  assert.equal(draftAtDeletion[1], "third");
  // A record still waiting proves it did not stop: the composer stays
  // empty and the result is only unconfirmed. Nothing is read from a
  // record that cannot be found.
  fixture.task.inputSubmissions = [
    stopped("queued-b", "second"),
    queued("queued-d", "fourth"),
  ];
  await fixture.publish();
  fireEvent.change(fixture.textarea, { target: { value: "" } });
  await waitFor(() => assert.equal(editButtons().length, 1));
  await waitFor(() => assert.equal(editButtons()[0].disabled, false));
  fireEvent.click(editButtons()[0]);
  assert.equal(stops[3].operationId, "queued-d");
  await act(async () => stops[3].reject(new Error("answer lost")));
  await waitFor(() =>
    assert.ok(screen.queryAllByText(/result not yet confirmed/).length > 0),
  );
  assert.equal(fixture.textarea.value, "");
  assert.equal(deletions.length, 2);
  assert.equal(fixture.inputs.length, 0);
  assert.equal(withdrawals.length, 0);
});

test("a queued message taken back to edit keeps its stopped copy until the Host has recorded the draft", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { active: true });
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  const queued = {
    submission: {
      operationId: "queued-a",
      receivedAtUnixMs: "1792390000000",
      presentationOrder: null,
      anchorRunId: fixture.task.runs[0].id,
      afterOutputCount: 0,
    },
    input: { kind: "text", text: "first", redacted: false },
    state: "waiting",
    reason: null,
    queue: { phase: "queued", insertBlocker: null, insertNotice: null },
  };
  fixture.task.inputSubmissions = [queued];
  await fixture.publish();
  await screen.findByText("first");
  ctx.mock.method(
    TaskRequests.prototype,
    "stopInput",
    async (taskId, operationId) => {
      fixture.task.inputSubmissions = [
        { ...queued, state: "cancelled", queue: null, retryAvailable: true },
      ];
      return { taskId, operationId, stopped: true, reason: null };
    },
  );
  const deletions = [];
  ctx.mock.method(
    TaskRequests.prototype,
    "deleteInput",
    async (taskId, operationId) => {
      deletions.push([taskId, operationId]);
      return { taskId, operationId, deleted: true, reason: null };
    },
  );
  // The Host cannot record drafts now.
  ctx.mock.method(BridgeClient.prototype, "writeDraft", async () => {
    throw new Error("draft store unavailable");
  });
  const edit = within(
    screen.getByRole("list", { name: "Queued messages" }),
  ).getByRole("button", { name: "Edit" });
  fireEvent.click(edit);
  await waitFor(() => assert.equal(fixture.textarea.value, "first"));
  // The draft lives in this window only, so the stopped copy stays the
  // message's durable form, and the user is told.
  await waitFor(() =>
    assert.ok(
      screen.queryAllByText(
        "The message is in the composer. Its draft is not saved yet, so its stopped copy stays in the conversation.",
      ).length > 0,
    ),
  );
  assert.equal(deletions.length, 0);
  assert.equal(fixture.inputs.length, 0);
});

const reloadNote =
  "Unsent attachments are not kept after reload. Add them again before sending.";
const noteDraft = {
  kind: "text",
  quotes: [],
  text: "",
  attachmentsReloadRequired: true,
};
/** How many times the Composer asks for its files again. */
const reloadNotes = () => screen.queryAllByText(reloadNote).length;

/** The queue's message that is only `attachment`, then one of plain text. */
function queuedFileThenText(fixture, attachment) {
  const queued = (operationId, input) => ({
    submission: {
      operationId,
      receivedAtUnixMs: "1792390000000",
      presentationOrder: null,
      anchorRunId: fixture.task.runs[0].id,
      afterOutputCount: 0,
    },
    input,
    state: "waiting",
    reason: null,
    queue: { phase: "queued", insertBlocker: null, insertNotice: null },
  });
  return [
    queued("queued-file", {
      kind: "multimodal",
      text: null,
      attachments: [{ sizeBytes: "12", redacted: false, ...attachment }],
      skill: null,
      redacted: false,
    }),
    queued("queued-text", { kind: "text", text: "second", redacted: false }),
  ];
}
const queueEditButtons = () =>
  within(screen.getByRole("list", { name: "Queued messages" })).getAllByRole(
    "button",
    { name: "Edit" },
  );

for (const { name, attachment, ending } of [
  {
    name: "TXT",
    attachment: { kind: "file", displayName: "notes.txt" },
    ending: "removed",
  },
  {
    name: "PNG",
    attachment: {
      kind: "image",
      format: "png",
      displayName: "chart.png",
      media: true,
    },
    ending: "sent",
  },
])
  test(`a queued message that is only a ${name} leaves its note with the Host before its copy goes, over a reload and until files are chosen`, async (ctx) => {
    const fixture = await renderSubmissionApp(ctx, { active: true });
    const slot = `task:${fixture.task.id}`;
    const [file, text] = queuedFileThenText(fixture, attachment);
    fixture.task.inputSubmissions = [file, text];
    await fixture.publish();
    await screen.findByText("second");
    ctx.mock.method(
      TaskRequests.prototype,
      "stopInput",
      async (taskId, operationId) => {
        fixture.task.inputSubmissions = [
          { ...file, state: "cancelled", queue: null, retryAvailable: true },
          text,
        ];
        return { taskId, operationId, stopped: true, reason: null };
      },
    );
    // What the Host had of the Task's draft when the stopped copy went.
    const deletions = [];
    ctx.mock.method(
      TaskRequests.prototype,
      "deleteInput",
      async (taskId, operationId) => {
        deletions.push([
          operationId,
          structuredClone(fixture.drafts.get(`task:${taskId}`)?.draft ?? null),
        ]);
        fixture.task.inputSubmissions = [text];
        return { taskId, operationId, deleted: true, reason: null };
      },
    );
    fireEvent.click(queueEditButtons()[0]);
    await waitFor(() =>
      assert.deepEqual(deletions, [["queued-file", noteDraft]]),
    );
    assert.equal(reloadNotes(), 1);
    await waitFor(() => assert.equal(queueEditButtons().length, 1));
    assert.equal(queueEditButtons()[0].disabled, true);
    // Text typed and taken out again is saved like any other, note and all.
    fireEvent.change(fixture.textarea, { target: { value: "later" } });
    await waitFor(() =>
      assert.equal(fixture.drafts.get(slot)?.draft.text, "later"),
    );
    fireEvent.change(fixture.textarea, { target: { value: "" } });
    await waitFor(() =>
      assert.notEqual(fixture.drafts.get(slot)?.draft.text, "later"),
    );
    assert.deepEqual(fixture.drafts.get(slot)?.draft, noteDraft);

    // The page is loaded again: only what the Host kept is left.
    cleanup();
    const again = await renderPendingPasteApp(ctx, {
      active: true,
      drafts: fixture.drafts,
    });
    again.task.inputSubmissions = [text];
    await again.publish();
    await screen.findByText("second");
    assert.equal(reloadNotes(), 1);
    assert.equal(queueEditButtons()[0].disabled, true);
    assert.deepEqual(again.drafts.get(slot)?.draft, noteDraft);

    // Files chosen again take the note's place; without them nothing is left.
    await again.begin();
    await again.finish();
    await screen.findByText(again.attachment.displayName);
    assert.equal(reloadNotes(), 0);
    if (ending === "removed") {
      ctx.mock.method(AttachmentRequests.prototype, "release", async () => ({
        released: true,
      }));
      fireEvent.click(
        screen.getByRole("button", {
          name: `Remove ${again.attachment.displayName}`,
        }),
      );
    } else {
      fireEvent.click(screen.getByRole("button", { name: "Send" }));
      await waitFor(() => assert.equal(again.inputs.length, 1));
      assert.deepEqual(again.inputs[0][2].attachmentTokens, [
        again.attachment.token,
      ]);
      await again.settle({ accepted: true });
    }
    await waitFor(() => assert.equal(again.drafts.has(slot), false));
    assert.equal(reloadNotes(), 0);
    await waitFor(() => assert.equal(queueEditButtons()[0].disabled, false));
  });

test("a queued message that is only a file keeps its stopped copy when the Host does not record its note", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { active: true });
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  for (const attachment of [
    { kind: "file", displayName: "notes.txt" },
    {
      kind: "image",
      format: "png",
      displayName: "chart.png",
      media: true,
    },
  ]) {
    const [file] = queuedFileThenText(fixture, attachment);
    fixture.task.inputSubmissions = [file];
    await fixture.publish();
    await waitFor(() => assert.equal(queueEditButtons()[0].disabled, false));
    ctx.mock.method(
      TaskRequests.prototype,
      "stopInput",
      async (taskId, operationId) => {
        fixture.task.inputSubmissions = [
          { ...file, state: "cancelled", queue: null, retryAvailable: true },
        ];
        return { taskId, operationId, stopped: true, reason: null };
      },
    );
    const deletions = [];
    ctx.mock.method(TaskRequests.prototype, "deleteInput", async (...args) => {
      deletions.push(args);
    });
    // Full: the Host answers, and keeps what it had.
    const written = [];
    const refused = ctx.mock.method(
      BridgeClient.prototype,
      "writeDraft",
      async (_slot, value) => {
        written.push(structuredClone(value));
        return "quota_exceeded";
      },
    );
    fireEvent.click(queueEditButtons()[0]);
    await waitFor(() =>
      assert.ok(
        screen.queryAllByText(
          "The message is in the composer. Its draft is not saved yet, so its stopped copy stays in the conversation.",
        ).length > 0,
      ),
    );
    assert.deepEqual(written, [{ draft: noteDraft }]);
    assert.equal(deletions.length, 0);
    assert.equal(reloadNotes(), 1);
    refused.mock.restore();
    // Sending text is one way the note goes; here the next case starts over.
    fireEvent.change(fixture.textarea, { target: { value: "sent" } });
    fireEvent.click(screen.getByRole("button", { name: "Send" }));
    await fixture.settle({ accepted: true });
    await waitFor(() => assert.equal(reloadNotes(), 0));
  }
});

test("a sent draft stays on the Host until its input is accepted", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  const slot = `task:${fixture.task.id}`;
  fireEvent.change(fixture.textarea, { target: { value: "keep until sent" } });
  await waitFor(() =>
    assert.equal(fixture.drafts.get(slot)?.draft.text, "keep until sent"),
  );
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  await waitFor(() => assert.equal(fixture.inputs.length, 1));
  assert.equal(fixture.textarea.value, "");
  assert.equal(fixture.drafts.get(slot)?.draft.text, "keep until sent");
  await fixture.settle({ accepted: true });
  await waitFor(() => assert.equal(fixture.drafts.has(slot), false));
});

test("App sends a selected Skill and its message from the first unscoped draft", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  const refresh = ctx.mock.method(
    SkillRequests.prototype,
    "refreshCatalog",
    async () => ({ accepted: true, reason: null }),
  );
  const skill = (id, displayName, enabled = true) => ({
    skillId: id,
    skillPolicyKey: id,
    invocationName: id,
    displayName,
    description: "Fixture Skill",
    argumentNames: [],
    maxValues: 1,
    enabled,
  });
  fixture.snapshot.capabilities.composerSkillVersion = "1";
  fixture.snapshot.personalSkills = {
    availability: "ready",
    redacted: false,
    revision: "personal-catalog",
    selectionRevision: "1",
    skills: [
      skill("docx", "Built-in Word"),
      skill("review", "Personal Review"),
      skill("pptx", "PPTX"),
      skill("disabled", "Disabled Skill", false),
    ],
    issues: [],
  };
  await fixture.publish();
  const user = userEvent.setup({ document });
  await user.type(fixture.textarea, "/");
  assert.ok(await screen.findByRole("option", { name: /Built-in Word/ }));
  const pptx = screen.getByRole("option", { name: /^PPTX \/pptx / });
  assert.ok(within(pptx).getByText("PPTX"));
  assert.ok(within(pptx).getByText("/pptx"));
  assert.ok(within(pptx).getByText("Fixture Skill"));
  const menu = screen.getByRole("listbox", { name: "Composer actions" });
  for (const option of within(menu).getAllByRole("option")) {
    assert.ok(option.querySelector('svg[aria-hidden="true"]'));
  }
  const commands = within(menu).getByRole("group", { name: "Commands" });
  const [firstCommandIcon, secondCommandIcon] =
    commands.querySelectorAll("svg");
  assert.ok(firstCommandIcon.isEqualNode(secondCommandIcon));
  assert.equal(screen.queryByRole("option", { name: /Disabled Skill/ }), null);
  assert.equal(refresh.mock.callCount(), 1);
  await user.click(screen.getByRole("option", { name: /Built-in Word/ }));
  const message = "帮我把这些要点整理成 Word 周报。\n- 梳理本周交付";
  fireEvent.change(fixture.textarea, { target: { value: message } });
  assert.equal(fixture.textarea.value, message);
  assert.equal(document.activeElement, fixture.textarea);
  assert.equal(fixture.creations(), 0);
  await user.click(screen.getByRole("button", { name: "Send" }));
  assert.equal(fixture.creations(), 1);
  assert.deepEqual(fixture.createRequests[0][0], { kind: "automatic" });
  assert.deepEqual(fixture.createRequests[0].slice(2, 4), [
    "personal-catalog",
    "1",
  ]);
  await fixture.created();
  assert.deepEqual(fixture.inputs[0][2], {
    kind: "skill",
    skillId: "docx",
    catalogRevision: "personal-catalog",
    selectionRevision: "1",
    argumentValues: [message],
  });
  await fixture.settle();
});

test("App image paste shares staging, rejects overlapping paste and sends the latest draft with existing images", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  fixture.snapshot.capabilities.attachments.enabled = true;
  await fixture.publish();
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  const { AttachmentAddOperation } = await vite.ssrLoadModule(
    "/src/services/attachment-receive.ts",
  );
  const file = new File(["image bytes"], "capture.png", { type: "image/png" });
  const descriptor = (token, name) => ({
    token: token.repeat(48),
    kind: "image",
    format: "png",
    displayName: name,
    sizeBytes: String(file.size),
  });
  const operations = [];
  const sources = [];
  const chunks = [];
  let finishSecond;
  const second = new Promise((resolve) => {
    finishSecond = resolve;
  });
  ctx.mock.method(AttachmentRequests.prototype, "add", () => {
    const index = operations.length;
    const op = new AttachmentAddOperation(
      {
        begin: async (source) => {
          sources.push(source);
          return { status: "accepted" };
        },
        append: async (...chunk) => {
          chunks.push(chunk);
          return { status: "accepted" };
        },
        finish: async () =>
          index === 0
            ? { status: "ready", attachments: [descriptor("a", "first.png")] }
            : second,
        cancel: async () => ({ status: "cleaned", released: true }),
        recover: async () => assert.fail("No recovery expected"),
      },
      3,
    );
    operations.push(op);
    return op;
  });
  fireEvent.change(fixture.textarea, { target: { value: "old instruction" } });
  pasteItems(fixture.textarea, [imageItem(file)]);
  await screen.findByText("first.png");
  pasteItems(fixture.textarea, [imageItem(file)]);
  const pendingCard = screen
    .getByText("capture.png")
    .closest("[role=listitem]");
  assert.equal(pendingCard.getAttribute("aria-busy"), "true");
  assert.match(pendingCard.textContent, /Processing.*11 B/);
  assert.ok(pendingCard.querySelector(".attachment-thumbnail"));
  assert.equal(
    screen.getByRole("button", { name: "Send", exact: true }).disabled,
    true,
  );
  await waitFor(() => assert.equal(sources.length, 2));
  fireEvent.change(fixture.textarea, {
    target: { value: "new instruction while adding" },
  });
  pasteItems(fixture.textarea, [imageItem(file)]);
  assert.match(screen.getByRole("alert").textContent, /still being processed/);
  assert.equal(operations.length, 2);
  await act(async () =>
    finishSecond({
      status: "ready",
      attachments: [descriptor("b", "second.png")],
    }),
  );
  await screen.findByText("second.png");
  assert.equal(screen.queryByText("capture.png"), null);
  assert.equal(screen.queryByRole("alert"), null);
  assert.equal(fixture.textarea.value, "new instruction while adding");
  assert.ok(screen.getByText("first.png"));
  assert.ok(sources.every((source) => source.kind === "file_bytes"));
  assert.equal(chunks.length, 2 * Math.ceil(file.size / 3));
  assert.equal(
    screen.getByRole("button", { name: "Send", exact: true }).disabled,
    false,
  );
  fireEvent.click(screen.getByRole("button", { name: "Send", exact: true }));
  await waitFor(() => assert.equal(fixture.inputs.length, 1));
  assert.deepEqual(fixture.inputs[0][2], {
    kind: "multimodal",
    text: "new instruction while adding",
    attachmentTokens: ["a".repeat(48), "b".repeat(48)],
    skill: null,
  });
  await fixture.settle();
});

// The Composer takes files dropped on the window only while the workbench
// shows it; a draft's image opens in the App's viewer.

test("App takes files dropped on the window only while the workbench shows the Composer, and opens a draft image in the viewer", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  fixture.snapshot.capabilities.attachments.enabled = true;
  await fixture.publish();
  const { AttachmentAddOperation } = await vite.ssrLoadModule(
    "/src/services/attachment-receive.ts",
  );
  ctx.mock.getter(
    AttachmentRequests.prototype,
    "inputMode",
    () => "file_bytes",
  );
  const file = new File(["image bytes"], "dropped.png", { type: "image/png" });
  const sources = [];
  ctx.mock.method(
    AttachmentRequests.prototype,
    "add",
    () =>
      new AttachmentAddOperation(
        {
          begin: async (source) => {
            sources.push(source);
            return { status: "accepted" };
          },
          append: async () => ({ status: "accepted" }),
          finish: async () => ({
            status: "ready",
            attachments: [
              {
                token: "d".repeat(48),
                kind: "image",
                format: "png",
                displayName: "dropped.png",
                sizeBytes: String(file.size),
              },
            ],
          }),
          cancel: async () => ({ status: "cleaned", released: true }),
          recover: async () => assert.fail("No recovery expected"),
        },
        3,
      ),
  );
  const drop = () =>
    act(() => {
      const event = new window.Event("drop", {
        bubbles: true,
        cancelable: true,
      });
      Object.defineProperty(event, "dataTransfer", {
        value: { files: [file], types: ["Files"] },
      });
      document.dispatchEvent(event);
    });

  const user = userEvent.setup({ document });
  await user.click(
    screen.getByRole("button", { name: /Account and application menu/ }),
  );
  await user.click(
    await screen.findByRole("menuitem", { name: "Settings", exact: true }),
  );
  const settings = await screen.findByRole("dialog", { name: "Settings" });
  await drop();
  await act(() => new Promise((resolve) => setTimeout(resolve, 20)));
  assert.equal(sources.length, 0, "a drop over Settings adds nothing");
  fireEvent.keyDown(settings, { key: "Escape" });
  await waitFor(() =>
    assert.equal(screen.queryByRole("dialog", { name: "Settings" }), null),
  );

  await drop();
  await waitFor(() => assert.equal(sources.length, 1));
  assert.equal(sources[0].kind, "file_bytes");
  fireEvent.click(
    await screen.findByRole("button", { name: "Preview dropped.png" }),
  );
  await screen.findByRole("dialog", { name: /dropped\.png/ });
});

test("App releases a Task draft's attachments once the Task leaves the list", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  fixture.snapshot.capabilities.attachments.enabled = true;
  await fixture.publish();
  const { AttachmentAddOperation } = await vite.ssrLoadModule(
    "/src/services/attachment-receive.ts",
  );
  const file = new File(["image bytes"], "kept.png", { type: "image/png" });
  ctx.mock.method(
    AttachmentRequests.prototype,
    "add",
    () =>
      new AttachmentAddOperation(
        {
          begin: async () => ({ status: "accepted" }),
          append: async () => ({ status: "accepted" }),
          finish: async () => ({
            status: "ready",
            attachments: [
              {
                token: "k".repeat(48),
                kind: "image",
                format: "png",
                displayName: "kept.png",
                sizeBytes: String(file.size),
              },
            ],
          }),
          cancel: async () => ({ status: "cleaned", released: true }),
          recover: async () => assert.fail("No recovery expected"),
        },
        3,
      ),
  );
  const released = [];
  ctx.mock.method(AttachmentRequests.prototype, "release", async (token) => {
    released.push(token);
    return { released: true };
  });
  fireEvent.change(fixture.textarea, { target: { value: "with a picture" } });
  pasteItems(fixture.textarea, [imageItem(file)]);
  await screen.findByText("kept.png");
  await fixture.publish();
  assert.deepEqual(released, []);

  fixture.snapshot.tasks = [];
  await fixture.publish();
  await waitFor(() => assert.deepEqual(released, ["k".repeat(48)]));
});

async function renderPendingPasteApp(ctx, options) {
  const fixture = await renderSubmissionApp(ctx, options);
  fixture.snapshot.capabilities.attachments.enabled = true;
  await fixture.publish();
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  const { AttachmentAddOperation } = await vite.ssrLoadModule(
    "/src/services/attachment-receive.ts",
  );
  let resolveFinish,
    finishing = false,
    cancellations = 0,
    additions = 0;
  const finished = new Promise((resolve) => {
    resolveFinish = resolve;
  });
  ctx.mock.method(AttachmentRequests.prototype, "add", () => {
    additions++;
    return new AttachmentAddOperation(
      {
        begin: async () => ({ status: "accepted" }),
        append: async () => ({ status: "accepted" }),
        finish: () => {
          finishing = true;
          return finished;
        },
        cancel: async () => {
          cancellations++;
          return { status: "cleaned", released: true };
        },
        recover: async () => assert.fail("No connection recovery expected"),
      },
      3,
    );
  });
  const file = new File(["image"], "pending.png", { type: "image/png" });
  const attachment = {
    token: "c".repeat(48),
    kind: "image",
    format: "png",
    displayName: file.name,
    sizeBytes: String(file.size),
  };
  return {
    ...fixture,
    begin: async () => {
      pasteItems(fixture.textarea, [imageItem(file)]);
      await waitFor(() => assert.ok(finishing));
    },
    finish: async (result = { status: "ready", attachments: [attachment] }) =>
      act(async () => resolveFinish(result)),
    cancellations: () => cancellations,
    additions: () => additions,
    attachment,
  };
}

async function renderSkillAttachmentApp(ctx) {
  const f = await renderPendingPasteApp(ctx, { newTask: true });
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  ctx.mock.method(SkillRequests.prototype, "refreshCatalog", async () => ({
    accepted: true,
    reason: null,
  }));
  f.snapshot.capabilities.composerSkillVersion = "1";
  f.snapshot.personalSkills = {
    availability: "ready",
    redacted: false,
    revision: "personal-catalog",
    selectionRevision: "1",
    skills: [
      {
        skillId: "xlsx",
        skillPolicyKey: "xlsx",
        invocationName: "xlsx",
        displayName: "Built-in Excel",
        description: "Fixture Skill",
        argumentNames: [],
        maxValues: 64,
        enabled: true,
      },
    ],
    issues: [],
  };
  await f.publish();
  return f;
}

async function sendSkillWithAttachment(f, message) {
  await userEvent
    .setup({ document })
    .click(screen.getByRole("button", { name: "Send", exact: true }));
  assert.equal(f.creations(), 1);
  // The new Task is created against the catalog the selection came from.
  assert.deepEqual(f.createRequests[0].slice(2, 4), ["personal-catalog", "1"]);
  await f.created();
  await waitFor(() => assert.equal(f.inputs.length, 1));
  assert.deepEqual(f.inputs[0][2], {
    kind: "multimodal",
    text: message,
    attachmentTokens: [f.attachment.token],
    skill: {
      skillId: "xlsx",
      catalogRevision: "personal-catalog",
      selectionRevision: "1",
    },
  });
  await f.settle();
}

test("App sends a Skill chosen after an attachment as one message with it", async (ctx) => {
  const f = await renderSkillAttachmentApp(ctx);
  await f.begin();
  await f.finish();
  await screen.findByText("pending.png");
  // With an attachment the Slash menu lists Skills only.
  const user = userEvent.setup({ document });
  await user.type(f.textarea, "/");
  const menu = await screen.findByRole("listbox", { name: "Composer actions" });
  assert.equal(within(menu).queryByRole("group", { name: "Commands" }), null);
  await user.click(
    within(menu).getByRole("option", { name: /Built-in Excel/ }),
  );
  assert.ok(document.querySelector(".composer-skill-tag"));
  await screen.findByText("pending.png");
  const message = "按月份汇总这份表格里的销售额";
  fireEvent.change(f.textarea, { target: { value: message } });
  await sendSkillWithAttachment(f, message);
});

test("App keeps a selected Skill when an attachment is added and sends both", async (ctx) => {
  const f = await renderSkillAttachmentApp(ctx);
  const user = userEvent.setup({ document });
  await user.type(f.textarea, "/xl");
  await user.click(
    await screen.findByRole("option", { name: /Built-in Excel/ }),
  );
  const message = "按月份汇总这份表格里的销售额";
  fireEvent.change(f.textarea, { target: { value: message } });
  await f.begin();
  await f.finish();
  await screen.findByText("pending.png");
  // The Skill and the text the user typed survive the attachment.
  assert.ok(document.querySelector(".composer-skill-tag"));
  assert.equal(f.textarea.value, message);
  await sendSkillWithAttachment(f, message);
});

test("App image paste reports unavailable attachments without starting a writer", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { attachmentsEnabled: false });
  const user = userEvent.setup({ document });
  await user.click(screen.getByRole("button", { name: "Add to message" }));
  assert.ok(await screen.findByRole("menuitem", { name: "Add Skill" }));
  assert.equal(screen.queryByRole("menuitem", { name: "Add files" }), null);
  await user.keyboard("{Escape}");
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  ctx.mock.method(AttachmentRequests.prototype, "add", () =>
    assert.fail("Unavailable attachments must not reserve resources"),
  );
  const file = new File(["png"], "a.png", { type: "image/png" });
  const event = pasteItems(fixture.textarea, [imageItem(file)]);
  assert.equal(event.defaultPrevented, true);
  assert.match(screen.getByRole("alert").textContent, /cannot be added/);
  assert.equal(AttachmentRequests.prototype.add.mock.callCount(), 0);
  assert.equal(fixture.inputs.length, 0);
});

test("a rejected paste removes its processing card", async (ctx) => {
  const f = await renderPendingPasteApp(ctx);
  await f.begin();
  assert.ok(screen.getByText("pending.png"));
  await f.finish({ status: "rejected", reason: "read_failed" });
  assert.equal(screen.queryByText("pending.png"), null);
  assert.ok(screen.getByRole("alert"));
});

test("App cancelled image paste preserves edits and ignores a late ready result", async (ctx) => {
  const f = await renderPendingPasteApp(ctx);
  fireEvent.change(f.textarea, { target: { value: "keep original draft" } });
  await f.begin();
  fireEvent.change(f.textarea, { target: { value: "edited during staging" } });
  fireEvent.click(screen.getByRole("button", { name: "Cancel adding files" }));
  await waitFor(() =>
    assert.equal(
      screen.getByRole("button", { name: "Add to message" }).disabled,
      false,
    ),
  );
  await f.finish();
  assert.equal(f.cancellations(), 1);
  assert.equal(f.textarea.value, "edited during staging");
  assert.equal(screen.queryByText("pending.png"), null);
  assert.equal(f.inputs.length, 0);
});

test("App image paste cannot hand off to a Task after leaving and returning", async (ctx) => {
  const f = await renderPendingPasteApp(ctx);
  const other = structuredClone(f.task);
  other.id = String(BigInt(f.task.id) + 1n);
  other.title = "Other paste task";
  f.snapshot.tasks.push(other);
  await f.publish();
  fireEvent.change(f.textarea, { target: { value: "source Task draft" } });
  await f.begin();
  fireEvent.click(
    (await screen.findAllByRole("button", { name: /Other paste task/ }))[0],
  );
  await waitFor(() =>
    assert.equal(document.querySelector(".composer-bar textarea").value, ""),
  );
  fireEvent.change(document.querySelector(".composer-bar textarea"), {
    target: { value: "other Task draft" },
  });
  fireEvent.click(
    (await screen.findAllByRole("button", { name: /Submission task/ }))[0],
  );
  await waitFor(() =>
    assert.equal(
      document.querySelector(".composer-bar textarea").value,
      "source Task draft",
    ),
  );
  await f.finish();
  assert.equal(f.cancellations(), 1);
  assert.equal(screen.queryByText("pending.png"), null);
  assert.equal(f.inputs.length, 0);
  fireEvent.click(
    (await screen.findAllByRole("button", { name: /Other paste task/ }))[0],
  );
  assert.equal(
    document.querySelector(".composer-bar textarea").value,
    "other Task draft",
  );
  assert.equal(screen.queryByText("pending.png"), null);
});

test("App image-only paste sends through the existing multimodal Run input", async (ctx) => {
  const f = await renderPendingPasteApp(ctx);
  assert.equal(f.textarea.value, "");
  await f.begin();
  await f.finish();
  await screen.findByText("pending.png");
  const send = screen.getByRole("button", { name: "Send", exact: true });
  assert.equal(send.disabled, false);
  fireEvent.click(send);
  await waitFor(() => assert.equal(f.inputs.length, 1));
  assert.deepEqual(f.inputs[0][2], {
    kind: "multimodal",
    text: "",
    attachmentTokens: [f.attachment.token],
    skill: null,
  });
  await f.settle();
});

for (const method of ["Enter", "click"]) {
  test(`App ${method} send keeps the editor focused and preserves edits before acknowledgement`, async (ctx) => {
    const fixture = await renderSubmissionApp(ctx);
    const user = userEvent.setup({ document });
    await user.type(fixture.textarea, "first instruction");
    if (method === "Enter") await user.keyboard("{Enter}");
    else
      await user.click(
        screen.getByRole("button", { name: "Send", exact: true }),
      );
    assert.equal(fixture.inputs.length, 1);
    assert.equal(fixture.textarea.disabled, false);
    assert.equal(document.activeElement, fixture.textarea);
    await user.clear(fixture.textarea);
    await user.type(fixture.textarea, "next instruction{Enter}");
    assert.equal(
      fixture.inputs.length,
      2,
      "the next explicit message must not wait for the first reply",
    );
    await user.type(fixture.textarea, "third unsent draft");
    await fixture.settle();
    await waitFor(() =>
      assert.equal(
        screen.getByRole("button", { name: "Send", exact: true }).disabled,
        false,
      ),
    );
    assert.equal(fixture.textarea.value, "third unsent draft");
    assert.equal(document.activeElement, fixture.textarea);
  });
}

test("App first send preserves the textarea, caret and IME composition across Task creation", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const user = userEvent.setup({ document });
  await user.type(fixture.textarea, "first instruction{Enter}");
  assert.equal(fixture.creations(), 1);
  assert.equal(fixture.textarea.disabled, false);
  await user.clear(fixture.textarea);
  await user.type(fixture.textarea, "next draft");
  await fixture.created();
  assert.equal(fixture.creations(), 1);
  fireEvent.compositionStart(fixture.textarea);
  fixture.textarea.setSelectionRange(3, 3);
  fixture.snapshot.tasks = [fixture.task];
  await fixture.publish();
  await waitFor(() =>
    assert.equal(
      document.querySelector(".workbench-view").dataset.view,
      "task",
    ),
  );
  assert.equal(
    document.querySelector(".composer-bar textarea"),
    fixture.textarea,
  );
  assert.equal(fixture.textarea.value, "next draft");
  assert.equal(fixture.textarea.selectionStart, 3);
  assert.equal(document.activeElement, fixture.textarea);
  await fixture.settle();
  assert.equal(fixture.textarea.value, "next draft");
  // Retaining the Composer instance also retains its in-progress IME latch.
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  assert.equal(fixture.inputs.length, 1);
  fireEvent.compositionEnd(fixture.textarea);
});

test("App acknowledgement clears only the submitted draft and never steals outside focus", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  const user = userEvent.setup({ document });
  await user.type(fixture.textarea, "first instruction{Enter}");
  const outside = screen.getByRole("button", { name: "New task", exact: true });
  outside.focus();
  await fixture.settle();
  await waitFor(() => assert.equal(fixture.textarea.value, ""));
  assert.equal(document.activeElement, outside);
});

test("App rejected send preserves the latest edit and allows a deliberate retry", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  const user = userEvent.setup({ document });
  await user.type(fixture.textarea, "first instruction{Enter}");
  await user.clear(fixture.textarea);
  await user.type(fixture.textarea, "revised instruction");
  await fixture.settle({ accepted: false, reason: "catalog_loading" });
  await waitFor(() =>
    assert.equal(
      screen.getByRole("button", { name: "Send", exact: true }).disabled,
      false,
    ),
  );
  assert.equal(fixture.textarea.value, "revised instruction");
  assert.equal(document.activeElement, fixture.textarea);
});

test("App first accepted send clears its original version after Task handoff without losing focus", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const user = userEvent.setup({ document });
  await user.type(fixture.textarea, "first instruction{Enter}");
  await fixture.created();
  fixture.snapshot.tasks = [fixture.task];
  await fixture.publish();
  await waitFor(() => assert.equal(fixture.inputs.length, 1));
  await fixture.settle();
  await waitFor(() => assert.equal(fixture.textarea.value, ""));
  assert.equal(
    document.querySelector(".composer-bar textarea"),
    fixture.textarea,
  );
  assert.equal(document.activeElement, fixture.textarea);
  assert.equal(fixture.textarea.disabled, false);
  await user.type(fixture.textarea, "follow-up");
  assert.equal(fixture.textarea.value, "follow-up");
});

for (const catalogFirst of [true, false]) {
  test(`App reselects a disabled model after creation rejection with catalog ${catalogFirst ? "before" : "after"} the reply`, async (ctx) => {
    const fixture = await renderSubmissionApp(ctx, { newTask: true });
    const user = userEvent.setup({ document });
    const provider = fixture.snapshot.models.providers[0];
    const original = provider.models[0];
    provider.models.push({
      ...original,
      id: "replacement",
      displayName: "Replacement model",
    });
    await fixture.publish();
    await user.type(fixture.textarea, "Original instruction{Enter}");
    await waitFor(() => assert.equal(fixture.creations(), 1));

    const disableModel = async () => {
      provider.models = provider.models.filter(
        (model) => model.id !== original.id,
      );
      provider.catalogGeneration = String(
        BigInt(provider.catalogGeneration) + 1n,
      );
      Object.assign(fixture.snapshot.newTaskAdmission, {
        available: true,
        reason: "none",
      });
      await fixture.publish();
    };
    if (catalogFirst) await disableModel();
    await fixture.rejectCreation("execution_unavailable");
    if (!catalogFirst) await disableModel();

    const selector = await screen.findByRole("combobox", { name: "Model" });
    await waitFor(() =>
      assert.equal(selector.textContent, original.displayName),
    );
    assert.equal(selector.disabled, false);
    assert.equal(
      screen.getByRole("combobox", { name: "Choose working directory" })
        .disabled,
      false,
    );
    assert.equal(screen.getByRole("button", { name: "Send" }).disabled, true);
    assert.ok(screen.getByText("Original instruction"));
    assert.equal(fixture.inputs.length, 0);
    assert.equal(fixture.creations(), 1);

    await user.click(selector);
    await user.click(
      await screen.findByRole("option", { name: "Replacement model" }),
    );
    // The refused message keeps its own record and resend; what the user
    // writes now goes with the model just chosen.
    assert.ok(screen.getByRole("button", { name: "Resend" }));
    assert.equal(fixture.textarea.value, "");
    await user.type(fixture.textarea, "Original instruction");
    await user.click(screen.getByRole("button", { name: "Send" }));
    await waitFor(() => assert.equal(fixture.creations(), 2));
    assert.deepEqual(fixture.createRequests[1], [
      { kind: "automatic" },
      {
        targetModelRef: { sourceId: provider.id, modelId: "replacement" },
        expectedSourceGeneration: provider.sourceGeneration,
        expectedCatalogGeneration: provider.catalogGeneration,
      },
      null,
      null,
      "auto_review",
      null,
    ]);
    await fixture.created(fixture.task, 1);
    await waitFor(() => assert.equal(fixture.inputs.length, 1));
    assert.equal(fixture.inputs[0][2].text, "Original instruction");
    await fixture.settle();
  });
}

test("App shared creation rejection preserves later edits and resends each refused message from its own record", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const user = userEvent.setup({ document });
  for (const text of [
    "First rejected instruction",
    "Second rejected instruction",
  ]) {
    fireEvent.change(fixture.textarea, { target: { value: text } });
    fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  }
  assert.equal(fixture.creations(), 1);
  await user.type(fixture.textarea, "Newer unsent draft");
  await fixture.rejectCreation("execution_unavailable");
  const selector = await screen.findByRole("combobox", { name: "Model" });
  assert.equal(selector.disabled, false);
  assert.ok(screen.getByText("First rejected instruction"));
  assert.ok(screen.getByText("Second rejected instruction"));
  assert.equal(fixture.inputs.length, 0);
  assert.equal(fixture.creations(), 1);
  assert.ok(document.activeElement === fixture.textarea);
  // Each refused message resends from its own record: the draft being
  // written and the focus stay as they are.
  const resend = screen.getAllByRole("button", { name: "Resend" });
  assert.equal(resend.length, 2);
  // Their Task is not made yet, so nobody else can have its conversation.
  assert.deepEqual(
    resend.map((button) => button.disabled),
    [false, false],
  );
  fireEvent.click(resend[0]);
  assert.equal(fixture.textarea.value, "Newer unsent draft");
  assert.ok(document.activeElement === fixture.textarea);
  await waitFor(() => assert.equal(fixture.creations(), 2));
  await fixture.created(fixture.task, 1);
  await waitFor(() => assert.equal(fixture.inputs.length, 1));
  assert.equal(fixture.inputs[0][2].text, "First rejected instruction");
  await fixture.settle();
});

test("App sends the first message of a Task of whose MCP servers the Host knows nothing yet", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const { decodeTaskCreateResult } = await vite.ssrLoadModule(
    "/src/contracts/decode-contracts.ts",
  );
  ctx.mock.method(TaskRequests.prototype, "create", async () =>
    decodeTaskCreateResult({
      accepted: true,
      taskId: fixture.task.id,
      projectId: null,
      bindingEpoch: fixture.task.binding.epoch,
      mcpAuthority: null,
      reason: null,
    }),
  );
  fireEvent.change(fixture.textarea, { target: { value: "first message" } });
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  await waitFor(() => assert.equal(fixture.inputs.length, 1));
  assert.deepEqual(fixture.targets, [{ taskId: fixture.task.id }]);
  assert.equal(fixture.inputs[0][2].text, "first message");
  await fixture.settle();
  assert.equal(screen.queryByText(translate("en-US", "input.unknown")), null);
});

test("App creation retry captures another source and the newly selected Workspace", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const user = userEvent.setup({ document });
  const model = fixture.snapshot.models.providers[0].models[0];
  await user.click(screen.getByRole("combobox", { name: "Model" }));
  await user.click(
    await screen.findByRole("option", { name: model.displayName }),
  );
  await user.type(fixture.textarea, "Selected official model{Enter}");
  await waitFor(() => assert.equal(fixture.creations(), 1));
  assert.equal(fixture.createRequests[0][1].targetModelRef.sourceId, "metask");
  await fixture.rejectCreation("stale_catalog");

  fixture.snapshot.models.providers[0].models = [];
  fixture.snapshot.models.providers[0].errorCode = "no_models";
  fixture.snapshot.models.customProviders = [
    {
      id: "custom-replacement",
      builtinProviderId: null,
      displayName: "Custom",
      protocol: "anthropic_messages",
      normalizedBaseUrl: "https://custom.example.com/v1/messages",
      state: "ready",
      credentialStatus: "ready",
      enabled: true,
      providerRevision: "2",
      sourceGeneration: "23",
      catalogGeneration: "29",
      models: [
        {
          ...model,
          id: "custom-model",
          displayName: "Custom replacement",
          ready: true,
          testStatus: "connected",
        },
      ],
    },
  ];
  fixture.snapshot.workspaces[0].epoch = "2";
  await fixture.publish();
  await user.click(await screen.findByRole("combobox", { name: "Model" }));
  await user.click(
    await screen.findByRole("option", { name: "Custom replacement" }),
  );
  await selectManualSubmissionWorkspace(user);
  await user.type(fixture.textarea, "Use new configuration{Enter}");
  await waitFor(() => assert.equal(fixture.creations(), 2));
  assert.deepEqual(fixture.createRequests[1], [
    {
      kind: "manual",
      workspaceId: fixture.snapshot.workspaces[0].id,
      expectedWorkspaceEpoch: "2",
      ensureProjectEntry: true,
    },
    {
      targetModelRef: {
        sourceId: "custom-replacement",
        modelId: "custom-model",
      },
      expectedSourceGeneration: "23",
      expectedCatalogGeneration: "29",
    },
    null,
    null,
    "auto_review",
    null,
  ]);
  await fixture.created(fixture.task, 1);
  await waitFor(() => assert.equal(fixture.inputs.length, 1));
  assert.equal(fixture.inputs[0][2].text, "Use new configuration");
  await fixture.settle();
});

test("App unknown creation retains identity and never implicitly creates another Task", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const user = userEvent.setup({ document });
  await user.type(fixture.textarea, "Unknown first instruction{Enter}");
  await waitFor(() => assert.equal(fixture.creations(), 1));
  await fixture.loseCreationReply();
  assert.ok(screen.getByRole("combobox", { name: "Model" }));
  await user.type(fixture.textarea, "Later explicit instruction{Enter}");
  await waitFor(() =>
    assert.ok(screen.getByText("Later explicit instruction")),
  );
  assert.equal(fixture.creations(), 1);
  assert.equal(fixture.inputs.length, 0);
  assert.ok(screen.getByText("Unknown first instruction"));
});

test("Composer shows loading on a cold directory switch, then uses that directory's Skill", async (ctx) => {
  const f = await renderSubmissionApp(ctx, { newTask: true });
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  const fresh = JSON.parse(
    await readFile(
      "frontend/src/contracts/__fixtures__/skill-catalog-ready.fixture",
      "utf8",
    ),
  );
  const pending = Promise.withResolvers();
  ctx.mock.method(
    SkillRequests.prototype,
    "readScope",
    async (_generation, _securityEpoch, reader, target) => {
      if (!target) return null;
      if (reader === "composer" && target.workspaceId === "2")
        return pending.promise;
      return {
        available: true,
        catalog: f.task.skillCatalog,
        sourceDiscovery: null,
        management: null,
      };
    },
  );
  ctx.mock.method(
    WorkspaceRequests.prototype,
    "refreshSkillCatalog",
    async () => ({ accepted: true, reason: null }),
  );
  f.snapshot.workspaces.push({
    ...structuredClone(f.snapshot.workspaces[0]),
    id: "2",
    displayName: "Cold directory",
    canonicalRoot: "/cold",
  });
  await f.publish();
  const user = userEvent.setup({ document });
  await user.click(
    await screen.findByRole("button", {
      name: "New conversation in “Cold directory”",
    }),
  );
  await user.type(f.textarea, "/");
  await screen.findByText("Skills are still loading. Text remains available.");
  await act(async () =>
    pending.resolve({
      available: true,
      catalog: fresh,
      sourceDiscovery: null,
      management: null,
    }),
  );
  const skill = await screen.findByRole("option", { name: /Review/ });
  assert.ok(skill);
  assert.equal(
    screen.queryByText("Skills are still loading. Text remains available."),
    null,
  );
});

test("streaming task revisions keep the Skill reader quiet and failed scoped reads explain themselves without error codes", async (ctx) => {
  const f = await renderSubmissionApp(ctx, { active: true });
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  let reads = 0;
  let failure = "QueueFull";
  ctx.mock.method(
    SkillRequests.prototype,
    "readScope",
    async (_generation, _epoch, reader, target) => {
      if (!target || reader !== "composer") return null;
      reads++;
      if (failure) throw new Error(failure);
      return {
        available: true,
        catalog: f.task.skillCatalog,
        sourceDiscovery: null,
        management: null,
      };
    },
  );
  for (let i = 0; i < 12; i++) {
    f.task.runs[0].output.response += " stream";
    await f.publish();
  }
  assert.equal(reads, 0);
  f.snapshot.capabilities.composerSkillVersion = "42";
  await f.publish();
  const capacity = await screen.findByText(/Could not read Skills/);
  assert.match(capacity.textContent, /not enough processing capacity/);
  assert.doesNotMatch(capacity.textContent, /QueueFull/);
  assert.equal(reads, 1);
  // A name the Renderer does not know reads generically, never verbatim.
  failure = "CatalogReaderLost";
  const user = userEvent.setup({ document });
  await user.click(screen.getByRole("button", { name: "Retry", exact: true }));
  await waitFor(() => assert.equal(reads, 2));
  const generic = await screen.findByText(/Could not read Skills/);
  await waitFor(() =>
    assert.match(generic.textContent, /Something went wrong/),
  );
  assert.doesNotMatch(generic.textContent, /CatalogReaderLost/);
  failure = null;
  await user.click(screen.getByRole("button", { name: "Retry", exact: true }));
  await waitFor(() =>
    assert.equal(screen.queryByText(/Could not read Skills/), null),
  );
  assert.equal(reads, 3);
});

test("a restarted Automatic task opens both Skill pickers using its Workspace catalog", async (ctx) => {
  const f = await renderSubmissionApp(ctx, {
    workspace: { kind: "automatic", projectEntry: false, recentOrder: "0" },
  });
  Object.assign(f.task, {
    projectId: null,
    continuationAvailable: false,
    continuationUnavailableReason: "session_recovery_required",
    continuationRecoveryAvailable: true,
  });
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  const catalog = JSON.parse(
    await readFile(
      "frontend/src/contracts/__fixtures__/skill-catalog-ready.fixture",
      "utf8",
    ),
  );
  const workspace = f.snapshot.workspaces[0];
  ctx.mock.method(
    SkillRequests.prototype,
    "readScope",
    async (_generation, _epoch, reader, scope) => {
      if (!scope) return null;
      assert.equal(reader, "composer");
      assert.equal(scope.workspaceId, workspace.id);
      return {
        available: true,
        catalog,
        management: null,
        sourceDiscovery: null,
      };
    },
  );
  const refresh = ctx.mock.method(
    WorkspaceRequests.prototype,
    "refreshSkillCatalog",
    async (id, epoch) => {
      assert.deepEqual([id, epoch], [workspace.id, workspace.epoch]);
      return { accepted: true, reason: null };
    },
  );
  f.snapshot.capabilities.composerSkillVersion = "2";
  await f.publish();
  const user = userEvent.setup({ document });
  await user.type(f.textarea, "/");
  await screen.findByRole("option", { name: /Review/ });
  await user.clear(f.textarea);
  await user.click(screen.getByRole("button", { name: "Add to message" }));
  await user.click(await screen.findByRole("menuitem", { name: "Add Skill" }));
  await user.click(await screen.findByRole("menuitem", { name: /Review/ }));
  assert.equal(refresh.mock.callCount(), 2);
  assert.equal(
    screen.queryByText("This workspace is no longer available."),
    null,
  );
});

test("an unavailable composer Skill scope shows no failure and rereads when its version moves", async (ctx) => {
  const f = await renderSubmissionApp(ctx, { active: true });
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  const ready = JSON.parse(
    await readFile(
      "frontend/src/contracts/__fixtures__/skill-catalog-ready.fixture",
      "utf8",
    ),
  );
  let readable = false;
  let reads = 0;
  ctx.mock.method(
    SkillRequests.prototype,
    "readScope",
    async (_generation, _epoch, reader, target) => {
      if (!target || reader !== "composer") return null;
      reads++;
      return readable
        ? {
            available: true,
            catalog: ready,
            sourceDiscovery: null,
            management: null,
          }
        : {
            available: false,
            catalog: null,
            sourceDiscovery: null,
            management: null,
          };
    },
  );
  f.snapshot.capabilities.composerSkillVersion = "42";
  await f.publish();
  await waitFor(() => assert.equal(reads, 1));
  await userEvent.setup({ document }).type(f.textarea, "/");
  await screen.findByText("Skills are unavailable in this context.");
  assert.equal(screen.queryByText(/Could not read Skills/), null);
  readable = true;
  f.snapshot.capabilities.composerSkillVersion = "43";
  await f.publish();
  assert.ok(await screen.findByRole("option", { name: /Review/ }));
  assert.equal(reads, 2);
  assert.equal(screen.queryByText(/Could not read Skills/), null);
});

test("directory picker lists, expands and searches only the sidebar projects in sidebar order", async (ctx) => {
  const f = await renderSubmissionApp(ctx, { newTask: true });
  for (let id = 2; id <= 14; id++)
    f.snapshot.workspaces.push({
      ...f.snapshot.workspaces[0],
      id: String(id),
      recentOrder: String(id),
      displayName: "Project " + id,
      canonicalRoot: "/projects/path-" + id,
    });
  f.snapshot.workspaces.push(
    {
      ...f.snapshot.workspaces[0],
      id: "15",
      recentOrder: "15",
      displayName: "Removed project",
      canonicalRoot: "/projects/path-2-removed",
      projectEntry: false,
    },
    {
      ...f.snapshot.workspaces[0],
      id: "16",
      recentOrder: "8",
      displayName: "Registered directory",
      canonicalRoot: "/projects/path-2-registered",
      projectEntry: false,
    },
  );
  await f.publish();
  const user = userEvent.setup({ document });
  await waitFor(() =>
    assert.equal(document.querySelectorAll(".task-project-heading").length, 14),
  );
  const sidebarProjects = Array.from(
    document.querySelectorAll(".task-project-heading"),
    (heading) => heading.textContent,
  );
  const choices = () =>
    within(screen.getByRole("listbox"))
      .getAllByRole("option")
      .map(
        (option) =>
          option.querySelector(".selection-menu-item-copy").textContent,
      );
  const footer = ["Open local folder", "No working directory"];
  const picker = screen.getByRole("combobox", {
    name: "Choose working directory",
  });
  await user.click(picker);
  await screen.findByRole("listbox");
  assert.deepEqual(choices(), [...sidebarProjects.slice(0, 8), ...footer]);
  await user.click(
    screen.getByRole("button", { name: "Show all directories" }),
  );
  await waitFor(() =>
    assert.deepEqual(choices(), [...sidebarProjects, ...footer]),
  );
  await user.type(screen.getByLabelText("Search directories"), "path-2");
  await waitFor(() => assert.deepEqual(choices(), ["Project 2", ...footer]));
  await user.click(
    screen.getByRole("option", { name: "Project 2", exact: true }),
  );
  assert.equal(picker.textContent, "Project 2");
});

test("App old creation rejection cannot unlock a newer pending creation", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const user = userEvent.setup({ document });
  const secondProject = {
    ...structuredClone(fixture.snapshot.workspaces[0]),
    id: "2",
    displayName: "Second project",
    canonicalRoot: "/second-project",
  };
  fixture.snapshot.workspaces.push(secondProject);
  await fixture.publish();
  const original = fixture.snapshot.models.providers[0].models[0];
  await user.click(screen.getByRole("combobox", { name: "Model" }));
  await user.click(
    await screen.findByRole("option", { name: original.displayName }),
  );
  await user.type(fixture.textarea, "Old pending creation{Enter}");
  await waitFor(() => assert.equal(fixture.creations(), 1));
  await user.click(
    screen.getByRole("button", {
      name: "New conversation in “Second project”",
      exact: true,
    }),
  );
  await screen.findByRole("combobox", { name: "Model" });
  await user.type(fixture.textarea, "New pending creation{Enter}");
  await waitFor(() => assert.equal(fixture.creations(), 2));
  await user.type(fixture.textarea, "Draft after new creation");
  await fixture.rejectCreation("execution_unavailable", undefined, 0);
  assert.equal(screen.queryByRole("combobox", { name: "Model" }), null);
  assert.equal(fixture.textarea.value, "Draft after new creation");
  assert.equal(document.activeElement, fixture.textarea);
  assert.equal(fixture.creations(), 2);
  const created = {
    ...structuredClone(fixture.task),
    id: "9",
    workspaceId: "2",
    projectId: "2",
  };
  await fixture.created(created, 1);
  fixture.snapshot.tasks = [created];
  await fixture.publish();
  await waitFor(() => assert.equal(fixture.inputs.length, 1));
  assert.equal(fixture.inputs[0][2].text, "New pending creation");
  assert.equal(fixture.textarea.value, "Draft after new creation");
  await fixture.settle();
});

test("App send rejection keeps the created Task identity for a later send", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const user = userEvent.setup({ document });
  await user.type(fixture.textarea, "First send{Enter}");
  await fixture.created();
  fixture.snapshot.tasks = [fixture.task];
  await fixture.publish();
  await waitFor(() => assert.equal(fixture.inputs.length, 1));
  await fixture.settle({ accepted: false, reason: "capacity_reached" });
  await user.type(fixture.textarea, "Later send{Enter}");
  await waitFor(() => assert.equal(fixture.inputs.length, 2));
  assert.equal(fixture.creations(), 1);
  assert.ok(
    fixture.targets.every((target) => target.taskId === fixture.task.id),
  );
});

test("App rejected creation resends its own record with the attachment grant it still holds", async (ctx) => {
  const fixture = await renderPendingPasteApp(ctx, { newTask: true });
  const user = userEvent.setup({ document });
  await user.type(fixture.textarea, "Instruction with attachment");
  await fixture.begin();
  await fixture.finish();
  await screen.findByText(fixture.attachment.displayName);
  await user.click(screen.getByRole("button", { name: "Send" }));
  await waitFor(() => assert.equal(fixture.creations(), 1));
  await fixture.rejectCreation("execution_unavailable");
  await screen.findByRole("combobox", { name: "Model" });
  // The refused message still holds its file: it is sent again from its
  // own record, and the composer stays as it is.
  assert.ok(screen.getByText(fixture.attachment.displayName));
  await user.click(screen.getByRole("button", { name: "Resend" }));
  assert.equal(fixture.textarea.value, "");
  assert.equal(fixture.additions(), 1);
  await waitFor(() => assert.equal(fixture.creations(), 2));
  await fixture.created(fixture.task, 1);
  await waitFor(() => assert.equal(fixture.inputs.length, 1));
  assert.deepEqual(fixture.inputs[0][2], {
    kind: "multimodal",
    text: "Instruction with attachment",
    attachmentTokens: [fixture.attachment.token],
    skill: null,
  });
  await fixture.settle();
});

test("App releases rejected draft grants before staging new files", async (ctx) => {
  const fixture = await renderPendingPasteApp(ctx);
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  const released = [];
  ctx.mock.method(AttachmentRequests.prototype, "release", async (token) => {
    released.push(token);
    return true;
  });
  fireEvent.change(fixture.textarea, {
    target: { value: "rejected with a file" },
  });
  await fixture.begin();
  await fixture.finish();
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  await waitFor(() => assert.equal(fixture.inputs.length, 1));
  await fixture.settle({ accepted: false, reason: "capacity_reached" });
  assert.deepEqual(released, []);

  const secondTask = {
    ...structuredClone(fixture.task),
    id: "4",
    title: "Second task",
  };
  fixture.snapshot.tasks.push(secondTask);
  await fixture.publish();
  fireEvent.click(
    (await screen.findAllByRole("button", { name: /Second task/ }))[0],
  );
  await screen.findByRole("button", { name: "Task information", exact: true });
  const nextEditor = document.querySelector(".composer-bar textarea");
  const file = new File(["new image"], "new.png", { type: "image/png" });
  pasteItems(nextEditor, [imageItem(file)]);
  await waitFor(() => assert.equal(fixture.additions(), 2));
  assert.deepEqual(released, [fixture.attachment.token]);
});

test("App cancelled creation can reselect only after Host definitively rejects it", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const user = userEvent.setup({ document });
  await user.type(fixture.textarea, "Cancel before creation reply{Enter}");
  await waitFor(() => assert.equal(fixture.creations(), 1));
  await user.click(screen.getByRole("button", { name: "Stop task" }));
  await screen.findByText("Stopped");
  assert.equal(screen.queryByRole("combobox", { name: "Model" }), null);
  await fixture.rejectCreation("execution_unavailable");
  const selector = await screen.findByRole("combobox", { name: "Model" });
  assert.equal(selector.disabled, false);
  assert.equal(fixture.creations(), 1);
  assert.equal(fixture.inputs.length, 0);
});

test("App releases rejected identity before the follow-up Snapshot finishes", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const user = userEvent.setup({ document });
  await user.type(fixture.textarea, "Reject with delayed refresh{Enter}");
  await waitFor(() => assert.equal(fixture.creations(), 1));
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  let releaseRead;
  const delayed = new Promise((resolve) => {
    releaseRead = resolve;
  });
  ctx.mock.method(BridgeClient.prototype, "fetchSnapshot", async (scope) => {
    await delayed;
    return productStateFixture(fixture.snapshot, scope);
  });
  try {
    await fixture.rejectCreation("execution_unavailable");
    const selector = await screen.findByRole("combobox", { name: "Model" });
    assert.equal(selector.disabled, false);
    assert.equal(fixture.creations(), 1);
    assert.equal(fixture.inputs.length, 0);
  } finally {
    await act(async () => releaseRead());
  }
});

test("App empty catalog after creation rejection keeps input and exposes catalog recovery", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const user = userEvent.setup({ document });
  await user.type(fixture.textarea, "No replacement available{Enter}");
  await waitFor(() => assert.equal(fixture.creations(), 1));
  fixture.snapshot.models.providers[0].models = [];
  fixture.snapshot.models.providers[0].errorCode = "no_models";
  fixture.snapshot.newTaskAdmission.available = false;
  await fixture.publish();
  await fixture.rejectCreation("execution_unavailable");
  const recovery = await screen.findByRole("button", {
    name: "Retry",
    exact: true,
  });
  assert.equal(recovery.disabled, false);
  assert.ok(screen.queryByRole("combobox", { name: "Model" }) === null);
  // The refused message keeps its text in the conversation, to resend or
  // delete; the composer is left as it was.
  assert.ok(screen.getByText("No replacement available"));
  assert.ok(screen.getByRole("button", { name: "Delete" }));
  assert.equal(fixture.textarea.value, "");
  assert.equal(screen.getByRole("button", { name: "Send" }).disabled, true);
  assert.equal(fixture.creations(), 1);
  assert.equal(fixture.inputs.length, 0);
});

test("A Metask draft waits out its connection, then sends the same text", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const user = userEvent.setup({ document });
  await user.type(fixture.textarea, "Keep this input");
  for (const [metask, message] of [
    [
      "recovering",
      "Connecting to Metask. You can send once it's connected; your text is kept.",
    ],
    [
      "unreachable",
      "Can't reach Metask right now. MetaWork keeps retrying; your text is kept.",
    ],
  ]) {
    fixture.snapshot.newTaskAdmission.metask = metask;
    await fixture.publish();
    await screen.findByText(message);
    assert.equal(screen.getByRole("button", { name: "Send" }).disabled, true);
  }
  fixture.snapshot.newTaskAdmission.metask = "none";
  await fixture.publish();
  await waitFor(() =>
    assert.equal(screen.getByRole("button", { name: "Send" }).disabled, false),
  );
  assert.equal(fixture.textarea.value, "Keep this input");
  assert.equal(fixture.creations(), 0);
  await user.click(screen.getByRole("button", { name: "Send" }));
  await waitFor(() => assert.equal(fixture.creations(), 1));
});

test("An existing Task offers model catalog retry while preserving its draft", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  const { ModelRequests } = await vite.ssrLoadModule(
    "/src/services/requests/models.ts",
  );
  const refresh = ctx.mock.method(
    ModelRequests.prototype,
    "refreshCatalog",
    async () => ({ accepted: true, reason: null }),
  );
  const user = userEvent.setup({ document });
  await user.type(fixture.textarea, "Keep this input");
  fixture.task.modelInputBlocker = "models_catalog_loading";
  await fixture.publish();
  await screen.findByText("Waiting for the Metask model catalog to refresh.");
  assert.equal(
    screen.queryByRole("button", { name: "Retry model refresh" }),
    null,
  );
  fixture.task.modelInputBlocker = "models_catalog_failed";
  await fixture.publish();
  await user.click(
    await screen.findByRole("button", { name: "Retry model refresh" }),
  );
  await waitFor(() => assert.equal(refresh.mock.callCount(), 1));
  fixture.task.modelInputBlocker = "metask_connection_unavailable";
  await fixture.publish();
  await screen.findByText(
    "Can't reach Metask right now. The message was not run.",
  );
  assert.equal(fixture.textarea.value, "Keep this input");
  assert.equal(fixture.inputs.length, 0);
});

test("Retry model refresh waits for the model configuration command in flight", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  const { ModelRequests } = await vite.ssrLoadModule(
    "/src/services/requests/models.ts",
  );
  let answer;
  const refresh = ctx.mock.method(
    ModelRequests.prototype,
    "refreshCatalog",
    () => new Promise((resolve) => (answer = resolve)),
  );
  fixture.task.modelInputBlocker = "models_catalog_failed";
  await fixture.publish();
  const retry = await screen.findByRole("button", {
    name: "Retry model refresh",
  });
  assert.equal(retry.disabled, false);
  fireEvent.click(retry);
  await waitFor(() => assert.equal(refresh.mock.callCount(), 1));
  // Another click would send nothing and say that the refresh failed.
  assert.equal(retry.disabled, true);
  fireEvent.click(retry);
  assert.ok(
    screen.queryByText(translate("en-US", "model_setup.catalog_failed")) ===
      null,
    "a refresh that was not sent is said to have failed",
  );
  await act(async () => answer({ accepted: true, errorCode: "none" }));
  await waitFor(() => assert.equal(retry.disabled, false));
  assert.equal(refresh.mock.callCount(), 1);
});

test("A retryable Session close offers an epoch-bound action without sending input", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  const { TaskRequests } = await vite.ssrLoadModule(
    "/src/services/requests/tasks.ts",
  );
  const close = ctx.mock.method(
    TaskRequests.prototype,
    "retrySessionClose",
    async () => true,
  );
  const user = userEvent.setup({ document });
  fixture.task.sessionCloseRetryAvailable = true;
  await fixture.publish();
  await user.click(
    await screen.findByRole("button", { name: "Retry closing session" }),
  );
  await waitFor(() => assert.equal(close.mock.callCount(), 1));
  assert.deepEqual(close.mock.calls[0].arguments, [
    fixture.task.id,
    fixture.task.binding.epoch,
  ]);
  assert.equal(fixture.inputs.length, 0);
});

test("App previous-generation rejection cannot disturb a new connection's creation", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const user = userEvent.setup({ document });
  await user.type(fixture.textarea, "Old connection creation{Enter}");
  await waitFor(() => assert.equal(fixture.creations(), 1));
  await fixture.loseSync();
  await user.click(
    await screen.findByRole(
      "button",
      { name: "Retry syncing", exact: true },
      { timeout: 3500 },
    ),
  );
  // The old generation still cannot read, so the retry builds a new one.
  await waitFor(() => assert.equal(fixture.connectionGeneration(), 2), {
    timeout: 3500,
  });
  await screen.findByRole("combobox", { name: "Model" });
  await user.type(fixture.textarea, "New connection creation{Enter}");
  await waitFor(() => assert.equal(fixture.creations(), 2));
  await fixture.rejectCreation("execution_unavailable", undefined, 0);
  assert.equal(screen.queryByRole("combobox", { name: "Model" }), null);
  assert.equal(fixture.creations(), 2);
  assert.equal(fixture.inputs.length, 0);
  await fixture.created(fixture.task, 1);
  fixture.snapshot.tasks = [fixture.task];
  await fixture.publish();
  await waitFor(() => assert.equal(fixture.inputs.length, 1));
  assert.equal(fixture.inputs[0][2].text, "New connection creation");
  await fixture.settle();
});

test("the collapsed sidebar shortcut disappears while the new task page is visible", async (ctx) => {
  const sidebarPreference = "metawork.panel.workspaces";
  const previous = window.localStorage.getItem(sidebarPreference);
  window.localStorage.removeItem(sidebarPreference);
  ctx.after(() => {
    if (previous === null) window.localStorage.removeItem(sidebarPreference);
    else window.localStorage.setItem(sidebarPreference, previous);
  });
  const fixture = await renderSubmissionApp(ctx);
  const user = userEvent.setup({ document });
  const titlebar = within(document.querySelector(".titlebar-leading-actions"));
  const sidebar = within(document.getElementById("workspace-sidebar"));
  const toggle = titlebar.getByRole("button", { name: "Toggle task sidebar" });
  const shortcut = { name: "New task", exact: true };
  const draftHeading = { name: "What would you like to do today?" };

  assert.equal(titlebar.queryByRole("button", shortcut), null);
  await user.click(toggle);
  await user.click(titlebar.getByRole("button", shortcut));
  await screen.findByRole("heading", draftHeading);
  assert.equal(toggle.getAttribute("aria-expanded"), "false");
  assert.equal(titlebar.queryByRole("button", shortcut), null);

  await user.click(toggle);
  assert.ok(sidebar.getByRole("button", shortcut));
  await user.click(sidebar.getByRole("button", { name: "Plugins" }));
  assert.equal(titlebar.queryByRole("button", shortcut), null);
  assert.equal(
    titlebar.getByRole("button", { name: "Toggle task sidebar" }).disabled,
    true,
  );
  assert.equal(titlebar.queryByRole("button", shortcut), null);
  await fixture.shortcut("task.new");
  await screen.findByRole("heading", draftHeading);
  assert.equal(titlebar.queryByRole("button", shortcut), null);
});

test("App sets a model's reasoning effort through Models and keeps Host's value when it is not saved", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const provider = fixture.snapshot.models.providers[0];
  const model = provider.models[0];
  provider.models = [
    {
      ...model,
      id: "kimi-k3.1-pro",
      displayName: "kimi-k3.1-pro",
      reasoningEffort: { efforts: ["low", "high", "max"], selected: "max" },
    },
    { ...model, id: "glm-5.3-flash", displayName: "glm-5.3-flash" },
  ];
  fixture.snapshot.models.defaultSelection = {
    sourceId: "metask",
    modelId: "kimi-k3.1-pro",
  };
  fixture.snapshot.models.defaultSelectionDisplayName = "kimi-k3.1-pro";
  await fixture.publish();
  const { ModelRequests } = await vite.ssrLoadModule(
    "/src/services/requests/models.ts",
  );
  let settle;
  const setEffort = ctx.mock.method(
    ModelRequests.prototype,
    "setReasoningEffort",
    () =>
      new Promise((resolve) => {
        settle = resolve;
      }),
  );
  const selector = screen.getByRole("combobox", { name: "Model" });
  await waitFor(() => assert.match(selector.textContent, /kimi-k3.1-pro/));
  const user = userEvent.setup({ document });
  await user.click(selector);
  // A narrow window reaches the selected model's details through the entry.
  await user.click(
    await screen.findByRole("button", { name: "Model details" }),
  );
  const group = await screen.findByRole("radiogroup", {
    name: "Reasoning effort",
  });
  await user.click(within(group).getByRole("radio", { name: "Low" }));
  assert.deepEqual(setEffort.mock.calls[0].arguments, [
    { sourceId: "metask", modelId: "kimi-k3.1-pro" },
    "low",
  ]);
  // One choice at a time.
  await waitFor(() =>
    assert.equal(
      within(group).getByRole("radio", { name: "High" }).disabled,
      true,
    ),
  );
  settle({ accepted: false, errorCode: "persistence_failed" });
  await screen.findByText(
    "The reasoning effort wasn't saved; the previous one still applies.",
  );
  // The menu shows what Host still holds.
  await waitFor(() =>
    assert.equal(
      within(group)
        .getByRole("radio", { name: "Max" })
        .getAttribute("aria-checked"),
      "true",
    ),
  );
  assert.equal(
    within(group)
      .getByRole("radio", { name: "Low" })
      .getAttribute("aria-checked"),
    "false",
  );
  // A model that offers no choice shows none.
  await user.click(
    await screen.findByRole("button", { name: "Back to models" }),
  );
  await user.click(
    await screen.findByRole("option", { name: /glm-5.3-flash/ }),
  );
  await waitFor(() => assert.match(selector.textContent, /glm-5.3-flash/));
  await user.click(selector);
  await screen.findByRole("option", { name: /kimi-k3.1-pro/ });
  await user.click(
    await screen.findByRole("button", { name: "Model details" }),
  );
  await screen.findByRole("complementary", { name: "Model details" });
  assert.equal(screen.queryByRole("radiogroup"), null);
});

test("a reasoning effort chosen in a Task is that Task's, shows Host's value, and says why it was refused", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  const provider = fixture.snapshot.models.providers[0];
  const modelRef = { sourceId: "metask", modelId: "kimi-k3.1-pro" };
  provider.models = [
    {
      ...provider.models[0],
      id: modelRef.modelId,
      displayName: "kimi-k3.1-pro",
      reasoningEffort: { efforts: ["low", "high", "max"], selected: "max" },
    },
  ];
  fixture.task.modelIntent = {
    modelRef,
    selectionRevision: "1",
    state: "committed",
  };
  fixture.task.reasoningEffort = "high";
  await fixture.publish();
  const { ModelRequests } = await vite.ssrLoadModule(
    "/src/services/requests/models.ts",
  );
  const { TaskRequests } = await vite.ssrLoadModule(
    "/src/services/requests/tasks.ts",
  );
  const forNewTasks = ctx.mock.method(
    ModelRequests.prototype,
    "setReasoningEffort",
    async () => assert.fail("a Task's choice is not for new Tasks"),
  );
  let answer = async () => {
    fixture.task.reasoningEffort = "low";
    return { accepted: true, taskId: fixture.task.id, reason: null };
  };
  const setEffort = ctx.mock.method(
    TaskRequests.prototype,
    "setReasoningEffort",
    () => answer(),
  );
  const user = userEvent.setup({ document });
  await user.click(screen.getByRole("combobox", { name: "Model" }));
  await user.click(
    await screen.findByRole("button", { name: "Model details" }),
  );
  const group = await screen.findByRole("radiogroup", {
    name: "Reasoning effort",
  });
  const checked = () =>
    within(group)
      .getAllByRole("radio")
      .filter((radio) => radio.getAttribute("aria-checked") === "true")
      .map((radio) => radio.textContent)
      .join();
  // The Task's own, not the one last chosen for the model.
  assert.equal(checked(), "High");
  await user.click(within(group).getByRole("radio", { name: "Low" }));
  assert.deepEqual(setEffort.mock.calls[0].arguments, [
    fixture.task.id,
    modelRef,
    "low",
  ]);
  await waitFor(() => assert.equal(checked(), "Low"));

  answer = async () => ({
    accepted: false,
    taskId: fixture.task.id,
    reason: "persistence_failed",
  });
  await waitFor(() =>
    assert.equal(
      within(group).getByRole("radio", { name: "Max" }).disabled,
      false,
    ),
  );
  await user.click(within(group).getByRole("radio", { name: "Max" }));
  // Shown once, beside what is read aloud.
  await screen.findByText(
    "The reasoning effort wasn't saved; the previous one still applies.",
    { selector: "strong" },
  );
  assert.equal(checked(), "Low");
  assert.equal(forNewTasks.mock.callCount(), 0);
});

test("the task model menu omits routine help but still explains a VIP lock", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  const user = userEvent.setup({ document });
  const model = fixture.snapshot.models.providers[0].models[0];
  fixture.task.modelIntent = {
    modelRef: { sourceId: "metask", modelId: model.id },
    selectionRevision: "1",
    state: "committed",
  };
  await fixture.publish();
  const trigger = screen.getByRole("combobox", { name: "Model" });
  await user.click(trigger);
  await screen.findByRole("option", { name: model.displayName });
  assert.equal(document.querySelectorAll(".model-picker-context").length, 0);
  await user.keyboard("{Escape}");

  model.vipLock = { minLevel: 3 };
  await fixture.publish();
  const warning = "The current model needs a higher VIP level.";
  await waitFor(() => assert.equal(trigger.title, warning));
  await user.click(trigger);
  assert.ok(
    (await screen.findByText(warning)).matches(".model-picker-context"),
  );
});

test("App new Task and existing Tasks list every source while existing Tasks keep their actual Run model", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const provider = fixture.snapshot.models.providers[0];
  const model = provider.models[0];
  provider.models = [
    { ...model, id: "minimax-m3", displayName: "minimax-m3" },
    { ...model, id: "glm-5.3-flash", displayName: "glm-5.3-flash" },
    {
      ...model,
      id: "DeepSeek-V4.1-Flash-1017",
      displayName: "DeepSeek-V4.1-Flash-1017",
    },
    { ...model, id: "kimi-k3.1-pro", displayName: "kimi-k3.1-pro" },
  ];
  fixture.snapshot.models.customProviders = [
    {
      id: "cc",
      builtinProviderId: null,
      displayName: "cc",
      protocol: "anthropic_messages",
      normalizedBaseUrl: "https://custom.example.com/v1",
      state: "ready",
      credentialStatus: "ready",
      enabled: true,
      providerRevision: "1",
      sourceGeneration: "23",
      catalogGeneration: "29",
      models: [
        {
          ...model,
          id: "gpt-5.6-sol",
          displayName: "gpt-5.6-sol",
          ready: true,
          testStatus: "connected",
        },
      ],
    },
  ];
  const defaultModel = { sourceId: "metask", modelId: "minimax-m3" };
  fixture.snapshot.models.defaultSelection = defaultModel;
  fixture.snapshot.models.defaultSelectionDisplayName = "minimax-m3";
  await fixture.publish();
  const selector = screen.getByRole("combobox", { name: "Model" });
  await waitFor(() => assert.match(selector.textContent, /minimax-m3/));
  assert.equal(
    selector.querySelector(".model-vendor-icon")?.dataset.vendor,
    "minimax",
  );
  const user = userEvent.setup({ document });
  await user.click(selector);
  const customOption = await screen.findByRole("option", {
    name: /gpt-5.6-sol/,
  });
  assert.equal(customOption.textContent, "gpt-5.6-sol");
  const customGroup = screen.getByRole("group", { name: "Custom models" });
  assert.equal(customOption.closest('[role="group"]') === customGroup, true);
  assert.equal(customGroup.querySelector("small") === null, true);
  // Rows carry only the Host name, in Host catalog order.
  assert.deepEqual(
    screen.getAllByRole("option").map((option) => option.textContent),
    [
      "minimax-m3",
      "glm-5.3-flash",
      "DeepSeek-V4.1-Flash-1017",
      "kimi-k3.1-pro",
      "gpt-5.6-sol",
    ],
  );
  await user.click(customOption);
  await waitFor(() =>
    assert.equal(
      document.querySelector(".composer-model-trigger").textContent,
      "gpt-5.6-sol",
    ),
  );
  assert.equal(
    selector.querySelector(".model-vendor-icon")?.dataset.vendor,
    "custom",
  );
  assert.deepEqual(fixture.snapshot.models.defaultSelection, defaultModel);
  await user.click(selector);
  await user.click(
    await screen.findByRole("option", { name: /glm-5.3-flash/ }),
  );
  assert.equal(
    selector.querySelector(".model-vendor-icon")?.dataset.vendor,
    "glm",
  );
  await user.type(fixture.textarea, "How can we forecast the weather?{Enter}");
  await waitFor(() => assert.equal(fixture.creations(), 1));
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  assert.deepEqual(TaskRequests.prototype.create.mock.calls[0].arguments[1], {
    targetModelRef: { sourceId: "metask", modelId: "glm-5.3-flash" },
    expectedSourceGeneration: provider.sourceGeneration,
    expectedCatalogGeneration: provider.catalogGeneration,
  });
  fixture.task.binding.model = "glm-5.3-flash";
  fixture.task.modelIntent = {
    modelRef: { sourceId: "metask", modelId: "glm-5.3-flash" },
    selectionRevision: "1",
    state: "committed",
  };
  await fixture.created();
  fixture.snapshot.tasks = [fixture.task];
  await fixture.publish();
  await waitFor(() => assert.equal(fixture.inputs.length, 1));
  const run = JSON.parse(
    await readFile(
      "frontend/src/contracts/__fixtures__/app-snapshot.fixture",
      "utf8",
    ),
  ).tasks[0].runs[0];
  run.execution.model = "glm-5.3-flash";
  fixture.task.activeOperation = { kind: "run", id: run.id };
  fixture.task.currentRunId = run.id;
  fixture.task.currentRunPhase = run.phase;
  fixture.task.runs = [run];
  await fixture.settle();
  await fixture.publish();
  await waitFor(() => {
    const label = document.querySelector(".composer-model-trigger").textContent;
    assert.equal(label, "glm-5.3-flash");
    assert.doesNotMatch(label, /Next run/);
  });
  ctx.mock.method(
    TaskRequests.prototype,
    "selectModel",
    async (_taskId, _revision, modelRef) => {
      fixture.task.modelIntent = {
        modelRef,
        selectionRevision: "2",
        state: "committed",
      };
      return {
        accepted: true,
        taskId: fixture.task.id,
        selectionRevision: "2",
        reason: null,
      };
    },
  );
  fixture.snapshot.models.defaultSelection = {
    sourceId: "cc",
    modelId: "gpt-5.6-sol",
  };
  fixture.snapshot.models.defaultSelectionDisplayName = null;
  await fixture.publish();
  await user.click(screen.getByRole("combobox", { name: "Model" }));
  // An existing Task offers the same catalog as a new Task, Custom included.
  const existingCustomOption = await screen.findByRole("option", {
    name: /gpt-5.6-sol/,
  });
  assert.equal(
    existingCustomOption.closest('[role="group"]') ===
      screen.getByRole("group", { name: "Custom models" }),
    true,
  );
  assert.deepEqual(
    screen.getAllByRole("option").map((option) => option.textContent),
    [
      "minimax-m3",
      "glm-5.3-flash",
      "DeepSeek-V4.1-Flash-1017",
      "kimi-k3.1-pro",
      "gpt-5.6-sol",
    ],
  );
  await user.click(await screen.findByRole("option", { name: /minimax-m3/ }));
  await waitFor(() => {
    const label = document.querySelector(".composer-model-trigger").textContent;
    assert.equal(label, "minimax-m3");
    assert.doesNotMatch(label, /Next run/);
  });
  await user.click(screen.getByRole("button", { name: "Task information" }));
  const fact = screen.getByText("Current run model").parentElement;
  assert.equal(fact.querySelector("dd").textContent, "glm-5.3-flash");
  assert.equal(
    screen.getByText("Selected provider").parentElement.querySelector("dd")
      .textContent,
    "Metask",
  );
  assert.equal(
    screen.getByText("Current run protocol").parentElement.querySelector("dd")
      .textContent,
    "Anthropic Messages",
  );
  await user.keyboard("{Escape}");
  assert.deepEqual(fixture.snapshot.models.defaultSelection, {
    sourceId: "cc",
    modelId: "gpt-5.6-sol",
  });
  await user.click(
    screen.getByRole("button", { name: "New task", exact: true }),
  );
  await user.click(screen.getByRole("combobox", { name: "Model" }));
  assert.ok(await screen.findByRole("option", { name: /minimax-m3/ }));
  assert.ok(screen.getByRole("option", { name: /glm-5.3-flash/ }));
  assert.deepEqual(
    screen.getAllByRole("option").map((option) => option.textContent),
    [
      "minimax-m3",
      "glm-5.3-flash",
      "DeepSeek-V4.1-Flash-1017",
      "kimi-k3.1-pro",
      "gpt-5.6-sol",
    ],
  );
  await user.click(screen.getByRole("option", { name: /gpt-5.6-sol/ }));
  await waitFor(() =>
    assert.equal(
      document.querySelector(".composer-model-trigger").textContent,
      "gpt-5.6-sol",
    ),
  );
  await user.type(fixture.textarea, "Use my custom Provider{Enter}");
  await waitFor(() => assert.equal(fixture.creations(), 2));
  assert.deepEqual(TaskRequests.prototype.create.mock.calls[1].arguments[1], {
    targetModelRef: { sourceId: "cc", modelId: "gpt-5.6-sol" },
    expectedSourceGeneration: "23",
    expectedCatalogGeneration: "29",
  });
  assert.deepEqual(fixture.snapshot.models.defaultSelection, {
    sourceId: "cc",
    modelId: "gpt-5.6-sol",
  });
});

test("App sends the current Metask model ID for a unique saved display name", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const metask = fixture.snapshot.models.providers.find(
    (provider) => provider.id === "metask",
  );
  const original = metask.models[0];
  fixture.snapshot.models.defaultSelection = {
    sourceId: "metask",
    modelId: original.id,
  };
  fixture.snapshot.models.defaultSelectionDisplayName = original.displayName;
  metask.models = [{ ...original, id: "current-metask-model" }];
  metask.catalogGeneration = "98";
  await fixture.publish();

  const user = userEvent.setup({ document });
  await user.type(fixture.textarea, "Use the saved model{Enter}");
  await waitFor(() => assert.equal(fixture.creations(), 1));
  assert.deepEqual(fixture.createRequests[0][1], {
    targetModelRef: { sourceId: "metask", modelId: "current-metask-model" },
    expectedSourceGeneration: metask.sourceGeneration,
    expectedCatalogGeneration: "98",
  });
});

test("App late send result preserves another Task's draft and focus", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  const user = userEvent.setup({ document });
  await user.type(fixture.textarea, "first instruction{Enter}");
  await user.click(
    screen.getByRole("button", { name: "New task", exact: true }),
  );
  const next = document.querySelector(".composer-bar textarea");
  await user.type(next, "different task draft");
  await fixture.settle();
  assert.equal(next.value, "different task draft");
  assert.equal(document.activeElement, next);
});

test("App composes MCP installation cards only into their owning Task and Run", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { active: true });
  const { McpRequests } = await vite.ssrLoadModule(
    "/src/services/requests/mcp.ts",
  );
  const user = userEvent.setup({ document });
  const calls = [];
  ctx.mock.method(
    McpRequests.prototype,
    "cancelInstallation",
    async (...args) => {
      calls.push(args);
      return { outcome: "unchanged", desiredGeneration: "9" };
    },
  );
  const operation = {
    serverId: "owned-server",
    taskId: fixture.task.id,
    runId: fixture.task.runs[0].id,
    revision: "2",
    desiredGeneration: "9",
    displayName: "Current installation",
    phase: "connecting",
    failure: null,
    authorizationFailure: null,
    targetOrigin: null,
    command: "node",
    canCancel: true,
    missingCredentials: [],
  };
  fixture.snapshot.mcpInstallation = {
    operations: [
      operation,
      {
        ...operation,
        serverId: "other-task",
        taskId: "999",
        displayName: "Another Task installation",
      },
      {
        ...operation,
        serverId: "other-run",
        runId: "999",
        displayName: "Another Run installation",
      },
    ],
    notice: { taskId: operation.taskId, runId: operation.runId, action: "add" },
  };
  await fixture.publish();
  await screen.findByText("Current installation");
  assert.equal(screen.queryByText("Another Task installation"), null);
  assert.equal(screen.queryByText("Another Run installation"), null);
  assert.ok(screen.getByText(/Could not create the connector/));
  await user.click(screen.getByRole("button", { name: "Cancel installation" }));
  assert.deepEqual(calls, [[operation.serverId, operation.revision]]);

  fixture.snapshot.mcpInstallation.notice = {
    taskId: operation.taskId,
    runId: "999",
    action: "add",
  };
  await fixture.publish();
  await waitFor(() =>
    assert.ok(screen.queryByText(/Could not create the connector/) === null),
  );
  assert.ok(screen.getByText("Current installation"));

  // A removal the Run asked for and MetaWork did not carry out.
  fixture.snapshot.mcpInstallation.notice = {
    taskId: operation.taskId,
    runId: operation.runId,
    action: "remove",
  };
  await fixture.publish();
  await screen.findByText(/The connector was not removed/);
  assert.equal(screen.queryByText(/Could not create the connector/), null);
});

test("Task information shows the directory name and opens the bound Workspace by identity", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  const user = userEvent.setup({ document });
  const workspace = fixture.snapshot.workspaces[0];
  const openWorkspace = ctx.mock.method(
    WorkspaceRequests.prototype,
    "open",
    async () => ({ opened: false, reason: "directory_unavailable" }),
  );
  await user.click(screen.getByRole("button", { name: "Task information" }));
  const information = within(
    screen.getByRole("dialog", { name: "Task information" }),
  );
  assert.equal(information.queryByText("Project", { exact: true }), null);
  const directory = information.getByText("Working directory").parentElement;
  assert.equal(
    directory.querySelector("dd").textContent,
    workspace.displayName,
  );
  assert.ok(!screen.queryByText(workspace.canonicalRoot));
  const open = screen.getByRole("button", { name: "Open project folder" });
  for (const [result, message] of [
    [
      { opened: false, reason: "directory_unavailable" },
      "Could not open the project folder. Check that it is still available and try again.",
    ],
    [
      { opened: false, reason: "workspace_unavailable" },
      "Could not open the project folder because the project has changed. Refresh and try again, or choose the project again.",
    ],
    [
      { opened: false, reason: "system_open_failed" },
      "The system file manager could not open the project folder. Please try again.",
    ],
    [null, "Could not open the project folder. Please try again."],
  ]) {
    openWorkspace.mock.mockImplementation(async () => {
      if (!result) throw new Error("Host unavailable");
      return result;
    });
    await user.click(open);
    const notice = await within(directory).findByRole("alert");
    assert.equal(notice.textContent, message);
    await user.click(
      within(directory).getByRole("button", { name: "Dismiss this notice" }),
    );
    assert.equal(within(directory).queryByRole("alert"), null);
    assert.ok(document.activeElement === open);
  }
  assert.equal(openWorkspace.mock.callCount(), 4);
  for (const call of openWorkspace.mock.calls)
    assert.deepEqual(call.arguments, [workspace.id, workspace.epoch]);
  openWorkspace.mock.mockImplementation(async () => ({
    opened: false,
    reason: "system_open_failed",
  }));
  await user.click(open);
  await within(directory).findByRole("alert");
  openWorkspace.mock.mockImplementation(async () => ({ opened: true }));
  await user.click(open);
  assert.equal(openWorkspace.mock.callCount(), 6);
  await waitFor(() =>
    assert.equal(within(directory).queryByRole("alert"), null),
  );
  assert.equal(
    directory.querySelector("dd").textContent,
    workspace.displayName,
  );
});

test("App explains Workspace selection failures below the Composer and preserves the draft", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const user = userEvent.setup({ document });
  const pick = ctx.mock.method(
    WorkspaceRequests.prototype,
    "choose",
    async () => {
      throw new Error("WorkspaceDirectoryCapacity");
    },
  );
  const selector = screen.getByRole("combobox", {
    name: "Choose working directory",
  });
  const chooseFolder = async () => {
    await user.click(selector);
    await user.click(
      await screen.findByRole("option", { name: "Open local folder" }),
    );
  };
  await user.type(fixture.textarea, "Keep my draft");
  await chooseFolder();
  const capacity = await screen.findByText(
    /Adding this directory would exceed the directory list size limit/,
    { selector: ".composer-workspace-notice > p" },
  );
  assert.ok(capacity.closest(".composer-workspace-notice"));
  assert.equal(capacity.closest(".ai-composer-toolbar"), null);
  assert.equal(capacity.parentElement.querySelector("details"), null);
  assert.equal(fixture.textarea.value, "Keep my draft");

  pick.mock.mockImplementation(async () => {
    throw new Error("DialogFailed");
  });
  await chooseFolder();
  const failure = await screen.findByText(
    "The workspace could not be opened. Choose it again.",
    { selector: ".composer-workspace-notice > p" },
  );
  const details = failure.parentElement.querySelector("details");
  assert.equal(details.open, false);
  await user.click(details.querySelector("summary"));
  assert.equal(details.open, true);
  assert.equal(details.querySelector("pre").textContent, "DialogFailed");
  assert.equal(fixture.textarea.value, "Keep my draft");
});

test("App keeps Workspace selection in the draft toolbar and hides the automatic path after creation", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const user = userEvent.setup({ document });
  const selector = await screen.findByRole("combobox", {
    name: "Choose working directory",
  });
  assert.ok(selector.closest(".ai-composer-toolbar"));
  assert.equal(selector.textContent, "Choose working directory");
  await user.click(selector);
  const noWorkingDirectory = await screen.findByRole("option", {
    name: "No working directory",
    selected: true,
  });
  assert.ok(screen.getAllByRole("option").at(-1) === noWorkingDirectory);
  await user.keyboard("{Escape}");

  await user.type(fixture.textarea, "Start conversation{Enter}");
  await waitFor(() => assert.equal(fixture.creations(), 1));
  assert.equal(selector.disabled, true);
  assert.ok(selector.closest(".ai-composer-toolbar"));

  const path = "/data/workspaces/deadbeefdeadbeef";
  Object.assign(fixture.snapshot.workspaces[0], {
    kind: "automatic",
    canonicalRoot: path,
    recentOrder: "0",
  });
  await fixture.created();
  fixture.snapshot.tasks = [fixture.task];
  await fixture.publish();

  await waitFor(() =>
    assert.ok(!document.querySelector(".composer-workspace-trigger")),
  );
  assert.ok(!screen.queryByText(path));
  assert.ok(!document.querySelector(".composer-workspace-context"));
  await user.click(
    await screen.findByRole("button", { name: "Task information" }),
  );
  assert.ok(
    !within(document.querySelector(".task-information")).queryByText(
      "Working directory",
    ),
  );
  assert.ok(!screen.queryByText(path));
  await fixture.settle();
});

test("App leaving Task creation keeps the submitted target and preserves the other draft", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const user = userEvent.setup({ document });
  await user.type(fixture.textarea, "first instruction{Enter}");
  await fixture.created();
  const other = {
    ...structuredClone(fixture.task),
    id: "4",
    title: "Other task",
  };
  fixture.snapshot.tasks = [other];
  await fixture.publish();
  fireEvent.click(
    (await screen.findAllByRole("button", { name: /Other task/ }))[0],
  );
  await user.type(
    document.querySelector(".composer-bar textarea"),
    "other task draft",
  );
  fixture.snapshot.tasks.push(fixture.task);
  await fixture.publish();
  assert.equal(fixture.inputs.length, 1);
  assert.equal(
    document.querySelector(".composer-bar textarea").value,
    "other task draft",
  );
  // The input is not accepted yet: the Host keeps the submitted text, while
  // the New task Composer shows it as taken.
  await waitFor(() =>
    assert.equal(
      fixture.drafts.get("new:unscoped")?.draft.text,
      "first instruction",
    ),
  );
});

test("App sends to the current Run without preparation and shows Stop when its busy draft is cleared", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { active: true });
  const editor = fixture.textarea;
  fireEvent.change(editor, { target: { value: "new constraint" } });
  fireEvent.keyDown(editor, { key: "Enter" });
  await waitFor(() => assert.equal(fixture.inputs.length, 1));
  assert.deepEqual(fixture.targets, [{ taskId: fixture.task.id }]);
  assert.equal(fixture.creations(), 0);
  fireEvent.change(editor, { target: { value: "newer unsent intent" } });
  assert.equal(screen.queryByRole("button", { name: "Stop task" }), null);
  assert.ok(screen.getByRole("button", { name: "Send" }));
  fireEvent.change(editor, { target: { value: "" } });
  const stop = screen.getByRole("button", { name: "Stop task" });
  assert.equal(stop.disabled, false);
  fireEvent.click(stop);
  await waitFor(() => assert.equal(fixture.cancellations.length, 1));
  fireEvent.change(editor, { target: { value: "newer unsent intent" } });
  await fixture.settle();
  assert.equal(editor.value, "newer unsent intent");
  assert.equal(fixture.inputs.length, 1);
});

test("App double Escape uses the existing Task stop path and preserves an unsent draft", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { active: true });
  fireEvent.change(fixture.textarea, { target: { value: "keep this unsent" } });
  fixture.textarea.focus();
  fireEvent.keyDown(fixture.textarea, { key: "Escape" });
  assert.deepEqual(fixture.cancellations, []);
  fireEvent.keyDown(fixture.textarea, { key: "Escape", repeat: true });
  assert.deepEqual(fixture.cancellations, []);
  fireEvent.keyDown(fixture.textarea, { key: "Escape" });
  await waitFor(() =>
    assert.deepEqual(fixture.cancellations, [[fixture.task.id]]),
  );
  fireEvent.keyDown(fixture.textarea, { key: "Escape" });
  fireEvent.keyDown(fixture.textarea, { key: "Escape" });
  assert.equal(fixture.cancellations.length, 1);
  assert.equal(fixture.textarea.value, "keep this unsent");
  assert.deepEqual(fixture.inputs, []);
});

test("App double Escape cancels delayed creation without consuming a later instruction", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  fireEvent.change(fixture.textarea, {
    target: { value: "cancel before identity" },
  });
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  fireEvent.keyDown(fixture.textarea, { key: "Escape" });
  assert.equal(screen.queryByText("Stopped"), null);
  fireEvent.keyDown(fixture.textarea, { key: "Escape" });
  await screen.findByText("Stopped");
  fireEvent.change(fixture.textarea, { target: { value: "later intent" } });
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  await fixture.created();
  await waitFor(() => assert.equal(fixture.inputs.length, 1));
  assert.equal(fixture.inputs[0][2].text, "later intent");
  await fixture.settle();
});

test("App sends while the Run is not ready and keeps later drafts independent", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, {
    active: true,
    inputReady: false,
  });
  fireEvent.change(fixture.textarea, { target: { value: "A" } });
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  assert.equal(fixture.inputs.length, 1);
  assert.equal(fixture.textarea.value, "");
  fireEvent.change(fixture.textarea, { target: { value: "B" } });
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  assert.equal(fixture.inputs.length, 2);
  assert.equal(fixture.textarea.value, "");
  fireEvent.change(fixture.textarea, { target: { value: "unsent C" } });
  await fixture.settle();
  assert.equal(fixture.textarea.value, "unsent C");
  assert.equal(fixture.inputs.length, 2);
});

test("App keeps the ordinary Composer prompt when the Runtime can accept input for recovery", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  fixture.task.continuationAvailable = false;
  fixture.task.continuationRecoveryAvailable = false;
  fixture.task.continuationUnavailableReason = "runtime_unavailable";
  await fixture.publish();
  assert.equal(fixture.textarea.placeholder, "Work with MetaWork");
  fireEvent.change(fixture.textarea, { target: { value: "Continue" } });
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  await waitFor(() => assert.equal(fixture.inputs.length, 1));
  await fixture.settle();
});

function finishWithPendingContinuation(fixture) {
  const run = fixture.task.runs[0];
  Object.assign(run, {
    phase: "completed",
    activity: null,
    terminal: {
      outcome: "completed",
      cause: null,
      diagnosticDisposition: "absent",
      recordingIncomplete: false,
      feedback: {
        guidance: "none",
        reason: null,
      },
      environmentFault: null,
      modelError: null,
      executionLoss: null,
    },
    additionalInputs: [
      {
        submission: null,
        id: "1",
        afterOutputCount: 0,
        operationId: "already-submitted",
        text: "submitted follow up",
        redacted: false,
        sequence: 1,
        adoptedTurn: null,
        order: null,
        state: "continuing",
        transferredToRunId: null,
        continuationReason: null,
      },
    ],
  });
  Object.assign(fixture.task, {
    activeOperation: null,
    currentRunPhase: null,
    inputReady: false,
    continuationAvailable: false,
    continuationRecoveryAvailable: false,
  });
  return run;
}

test("App can Stop a completed source while its continuation is reserved", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { active: true });
  const source = finishWithPendingContinuation(fixture);
  await fixture.publish();
  await waitFor(() => assert.ok(screen.getByText("submitted follow up")));
  assert.equal(fixture.textarea.disabled, false);
  assert.equal(
    screen.queryByRole("button", { name: "Put back in the editor" }),
    null,
  );
  const stop = screen.getByRole("button", { name: "Stop task" });
  assert.equal(stop.disabled, false);
  fireEvent.click(stop);
  await waitFor(() =>
    assert.deepEqual(fixture.cancellations, [[fixture.task.id]]),
  );
  assert.deepEqual(fixture.inputs, []);
});

test("App accepts a new message during continuation cleanup", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { active: true });
  finishWithPendingContinuation(fixture);
  await fixture.publish();
  fireEvent.change(fixture.textarea, {
    target: { value: "new explicit intent" },
  });
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  assert.equal(fixture.inputs.length, 1);
  assert.deepEqual(fixture.targets, [{ taskId: fixture.task.id }]);
  await fixture.settle();
  assert.equal(fixture.textarea.value, "");
});
test("App accepts text while a Skill Run is active", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, {
    active: true,
    inputReady: false,
  });
  fixture.task.runs[0].input = {
    kind: "skill",
    skillId: "review",
    catalogRevision: "1",
    invocationName: "review",
    displayName: "Review",
    argumentValues: [],
    redacted: false,
  };
  await fixture.publish();
  fireEvent.change(fixture.textarea, { target: { value: "new constraint" } });
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  assert.equal(fixture.inputs.length, 1);
  await fixture.settle();
  assert.equal(fixture.textarea.value, "");
});

test("App keeps the current Run draft editable through a transient snapshot failure without submitting on recovery", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { active: true });
  const editor = fixture.textarea;
  fireEvent.change(editor, {
    target: { value: "unsent before transport loss" },
  });
  editor.focus();
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  let reads = 0;
  let releaseRead;
  const recovered = new Promise((resolve) => {
    releaseRead = resolve;
  });
  ctx.mock.method(BridgeClient.prototype, "fetchSnapshot", async (scope) => {
    if (++reads === 1) throw new Error("snapshot temporarily unavailable");
    await recovered;
    return productStateFixture(fixture.snapshot, scope);
  });
  try {
    await fixture.publish();
    await waitFor(() =>
      assert.equal(screen.getByRole("button", { name: "Send" }).disabled, true),
    );
    assert.equal(editor.disabled, false);
    assert.equal(document.activeElement, editor);
    fireEvent.change(editor, { target: { value: "newer unsent constraint" } });
    fireEvent.keyDown(editor, { key: "Enter" });
    assert.equal(fixture.inputs.length, 0);
    await act(async () => releaseRead());
    await waitFor(() =>
      assert.equal(
        screen.getByRole("button", { name: "Send" }).disabled,
        false,
      ),
    );
    assert.equal(editor.value, "newer unsent constraint");
    assert.equal(document.activeElement, editor);
    assert.equal(fixture.inputs.length, 0);
  } finally {
    releaseRead();
  }
});

test("App uncertain submission is retained as a message and never replays on completion", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { active: true });
  fireEvent.change(fixture.textarea, {
    target: { value: "possibly submitted" },
  });
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  await waitFor(() => assert.equal(fixture.inputs.length, 1));
  await fixture.settle(new Error("response lost"));
  assert.equal(fixture.textarea.value, "");
  await waitFor(() => assert.ok(screen.getByText("Not executed")));
  assert.ok(screen.getByText("possibly submitted"));
  fixture.task.activeOperation = null;
  fixture.task.currentRunPhase = "completed";
  fixture.task.inputReady = false;
  Object.assign(fixture.task.runs[0], {
    phase: "completed",
    activity: null,
    terminal: {
      outcome: "completed",
      cause: null,
      diagnosticDisposition: "absent",
      recordingIncomplete: false,
      feedback: {
        guidance: "none",
        reason: null,
      },
      environmentFault: null,
      modelError: null,
      executionLoss: null,
    },
  });
  await fixture.publish();
  assert.equal(fixture.inputs.length, 1);
  assert.equal(fixture.textarea.value, "");
});

test("App resolves a late canonical input receipt without erasing a newer draft or resending", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { active: true });
  fireEvent.change(fixture.textarea, {
    target: { value: "original uncertain input" },
  });
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  await waitFor(() => assert.equal(fixture.inputs.length, 1));
  await fixture.settle(new Error("response lost"));
  await waitFor(() => assert.ok(screen.getByText("Not executed")));
  fireEvent.change(fixture.textarea, {
    target: { value: "newer unsent draft" },
  });
  fixture.task.inputSubmissions = [
    {
      submission: {
        operationId: fixture.operationIds[0],
        receivedAtUnixMs: null,
        presentationOrder: null,
        anchorRunId: fixture.task.currentRunId,
        afterOutputCount: 0,
      },
      input: {
        kind: "text",
        text: "original uncertain input",
        redacted: false,
      },
      state: "waiting",
      reason: null,
    },
  ];
  await fixture.publish();
  await waitFor(() =>
    assert.equal(
      document.querySelectorAll(".local-input-submissions .task-input-copy")
        .length,
      0,
    ),
  );
  assert.equal(fixture.textarea.value, "newer unsent draft");
  assert.equal(fixture.inputs.length, 1);
});

test("App idle follow-up addresses only Task when currentRunId is zero", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { active: true });
  const previous = fixture.task.runs[0].id;
  fixture.task.activeOperation = null;
  fixture.task.currentRunId = "0";
  fixture.task.currentRunPhase = null;
  fixture.task.inputReady = false;
  Object.assign(fixture.task.runs[0], {
    phase: "completed",
    activity: null,
    terminal: {
      outcome: "completed",
      cause: null,
      diagnosticDisposition: "absent",
      recordingIncomplete: false,
      feedback: {
        guidance: "none",
        reason: null,
      },
      environmentFault: null,
      modelError: null,
      executionLoss: null,
    },
  });
  await fixture.publish();
  await waitFor(() =>
    assert.equal(
      document.querySelector(".ai-composer")?.getAttribute("data-state"),
      "normal",
    ),
  );
  fireEvent.change(fixture.textarea, {
    target: { value: "Explicit next Run" },
  });
  await waitFor(() =>
    assert.equal(screen.getByRole("button", { name: "Send" }).disabled, false),
  );
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  await waitFor(() => assert.equal(fixture.inputs.length, 1));
  assert.deepEqual(fixture.targets, [{ taskId: fixture.task.id }]);
  await fixture.settle();
  assert.equal(fixture.textarea.value, "");
});

test("late creation does not select a newly opened draft", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  fireEvent.change(fixture.textarea, {
    target: { value: "old submitted intent" },
  });
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  fireEvent.click(
    screen.getByRole("button", { name: "New task", exact: true }),
  );
  fireEvent.change(fixture.textarea, { target: { value: "new unsent draft" } });
  await fixture.created();
  fixture.snapshot.tasks = [fixture.task];
  await fixture.publish();
  // The sent message reads on, and the new draft stays in the composer.
  assert.ok(screen.getByText("old submitted intent"));
  assert.equal(fixture.textarea.value, "new unsent draft");
  assert.equal(fixture.inputs.length, 1);
  await fixture.settle();
});

test("stop during delayed creation immediately marks the local message and still accepts a later send", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  fireEvent.change(fixture.textarea, {
    target: { value: "cancel before identity" },
  });
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  fireEvent.click(screen.getByRole("button", { name: "Stop task" }));
  await screen.findByText("Stopped");
  fireEvent.change(fixture.textarea, {
    target: { value: "new intent after stop" },
  });
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  assert.equal(fixture.creations(), 1);
  await fixture.created();
  await waitFor(() => assert.equal(fixture.inputs.length, 1));
  assert.equal(fixture.inputs[0][2].text, "new intent after stop");
  await fixture.settle();
});

test("pending Task identity keeps later input independent of a changed new-Task default", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  fireEvent.change(fixture.textarea, { target: { value: "first intent" } });
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  fixture.snapshot.newTaskAdmission.available = false;
  await fixture.publish();
  fireEvent.change(fixture.textarea, { target: { value: "second intent" } });
  assert.equal(screen.getByRole("button", { name: "Send" }).disabled, false);
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  assert.equal(fixture.creations(), 1);
  await fixture.created();
  await waitFor(() => assert.equal(fixture.inputs.length, 2));
  await fixture.settle();
});

async function selectManualSubmissionWorkspace(user) {
  fireEvent.keyDown(
    screen.getByRole("combobox", { name: "Choose working directory" }),
    { key: "ArrowDown" },
  );
  await user.click(
    await screen.findByRole("option", { name: /^metawork-test/ }),
  );
}

for (const kind of ["manual", "automatic"])
  test(`App offers files and Skills in the add menu for a ${kind} Workspace`, async (ctx) => {
    await renderSubmissionApp(ctx, { workspace: { kind } });
    const user = userEvent.setup({ document });
    await user.click(screen.getByRole("button", { name: "Add to message" }));
    await screen.findByRole("menuitem", { name: "Add files" });
    assert.deepEqual(
      screen.getAllByRole("menuitem").map((item) => item.textContent),
      [
        "Add files",
        "Reference conversation files",
        "Goal",
        "Add Skill",
        "Add Connector",
      ],
    );
  });

test("App creates a separate Task when the same Workspace is used for another new task", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const user = userEvent.setup({ document });
  await selectManualSubmissionWorkspace(user);
  fireEvent.change(fixture.textarea, { target: { value: "first Task input" } });
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  await fixture.created();
  fixture.snapshot.tasks = [fixture.task];
  await fixture.publish();
  await fixture.settle();

  fireEvent.click(
    screen.getByRole("button", { name: "New task", exact: true }),
  );
  const workspace = fixture.snapshot.workspaces[0];
  assert.equal(
    screen.getByRole("combobox", { name: "Choose working directory" })
      .textContent,
    workspace.displayName,
  );
  fireEvent.change(fixture.textarea, {
    target: { value: "second Task input" },
  });
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  assert.equal(fixture.creations(), 2);
  assert.deepEqual(fixture.createRequests[1][0], {
    kind: "manual",
    workspaceId: workspace.id,
    expectedWorkspaceEpoch: workspace.epoch,
    ensureProjectEntry: true,
  });
  assert.equal(fixture.inputs.length, 1);

  const secondTask = {
    ...structuredClone(fixture.task),
    id: "4",
    title: "Second task",
  };
  await fixture.created(secondTask, 1);
  assert.deepEqual(fixture.targets, [
    { taskId: fixture.task.id },
    { taskId: secondTask.id },
  ]);
  assert.deepEqual(
    fixture.inputs.map((entry) => entry[2].text),
    ["first Task input", "second Task input"],
  );
});

test("changing the inherited working directory before sending creates the Task in the selected project", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  const inherited = fixture.snapshot.workspaces[0];
  const workspace = {
    ...inherited,
    id: "2",
    epoch: "3",
    displayName: "Project B",
    canonicalRoot: "/tmp/project-b",
    recentOrder: String(BigInt(inherited.recentOrder) + 1n),
  };
  fixture.snapshot.workspaces.push(workspace);
  await fixture.publish();

  const user = userEvent.setup({ document });
  await user.click(
    screen.getByRole("button", { name: "New task", exact: true }),
  );
  const picker = screen.getByRole("combobox", {
    name: "Choose working directory",
  });
  assert.equal(picker.textContent, inherited.displayName);
  await user.click(picker);
  const sidebarProjects = Array.from(
    document.querySelectorAll(".task-project-heading"),
    (heading) => heading.textContent,
  );
  assert.deepEqual(sidebarProjects, [
    workspace.displayName,
    inherited.displayName,
  ]);
  assert.deepEqual(
    within(await screen.findByRole("listbox"))
      .getAllByRole("option")
      .map(
        (option) =>
          option.querySelector(".selection-menu-item-copy").textContent,
      ),
    [...sidebarProjects, "Open local folder", "No working directory"],
  );
  await user.click(await screen.findByRole("option", { name: "Project B" }));
  assert.equal(picker.textContent, workspace.displayName);

  fireEvent.change(fixture.textarea, { target: { value: "Use Project B" } });
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  assert.deepEqual(fixture.createRequests[0][0], {
    kind: "manual",
    workspaceId: workspace.id,
    expectedWorkspaceEpoch: workspace.epoch,
    ensureProjectEntry: true,
  });
});

for (const [scenario, workspace] of [
  ["an Automatic directory", { kind: "automatic" }],
  ["a removed project", { projectEntry: false }],
])
  test(`New task uses the default for a Task with ${scenario}`, async (ctx) => {
    const fixture = await renderSubmissionApp(ctx, { workspace });
    fireEvent.click(
      screen.getByRole("button", { name: "New task", exact: true }),
    );
    fireEvent.change(fixture.textarea, {
      target: { value: "Use the default" },
    });
    fireEvent.keyDown(fixture.textarea, { key: "Enter" });
    assert.deepEqual(fixture.createRequests[0][0], { kind: "automatic" });
  });

test("late Workspace creation cannot attach old messages or selection to a newly opened draft", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const user = userEvent.setup({ document });
  fixture.snapshot.workspaces.push({
    ...structuredClone(fixture.snapshot.workspaces[0]),
    id: "2",
    displayName: "Separate project",
    canonicalRoot: "/separate-project",
  });
  await fixture.publish();
  await selectManualSubmissionWorkspace(user);
  fireEvent.change(fixture.textarea, {
    target: { value: "old pending creation" },
  });
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  fireEvent.click(
    screen.getByRole("button", {
      name: "New conversation in “Separate project”",
      exact: true,
    }),
  );
  fireEvent.change(fixture.textarea, { target: { value: "new unsent draft" } });

  await fixture.created();
  fixture.snapshot.tasks = [fixture.task];
  await fixture.publish();
  assert.equal(
    document.querySelector(".workbench-view").dataset.view,
    "new-task",
  );
  assert.equal(fixture.textarea.value, "new unsent draft");
  assert.equal(Boolean(screen.queryByText("old pending creation")), false);
  assert.equal(fixture.inputs.length, 1);

  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  assert.equal(fixture.creations(), 2);
  const secondTask = {
    ...structuredClone(fixture.task),
    id: "4",
    workspaceId: "2",
    projectId: "2",
  };
  await fixture.created(secondTask, 1);
  await fixture.settle();
  assert.deepEqual(fixture.targets, [
    { taskId: fixture.task.id },
    { taskId: secondTask.id },
  ]);
});

test("App retains accepted messages across Tasks at local capacity and preserves the next draft until reconciliation", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { active: true });
  await fixture.settle({ accepted: true });
  async function sendAccepted(text) {
    fireEvent.change(fixture.textarea, { target: { value: text } });
    fireEvent.keyDown(fixture.textarea, { key: "Enter" });
    await act(async () => {});
  }
  for (let i = 0; i < 32; i++) await sendAccepted(`first-accepted-${i}`);
  const secondTask = {
    ...structuredClone(fixture.task),
    id: "4",
    title: "Second task",
  };
  fixture.snapshot.tasks.push(secondTask);
  await fixture.publish();
  fireEvent.click(
    (await screen.findAllByRole("button", { name: /Second task/ }))[0],
  );
  await screen.findByRole("button", { name: "Task information", exact: true });
  for (let i = 0; i < 32; i++) await sendAccepted(`second-accepted-${i}`);

  await sendAccepted("draft kept at capacity");
  assert.equal(fixture.inputs.length, 64);
  assert.equal(fixture.textarea.value, "draft kept at capacity");
  assert.equal(fixture.textarea.disabled, false);
  assert.equal(screen.getByRole("button", { name: "Send" }).disabled, true);
  assert.ok(screen.getByText(/Local submission storage is full/));
  // Messages the Host does not show yet read in the Task's queue while it
  // has work, and at the end of its conversation otherwise.
  const localMessages = () =>
    document.querySelectorAll('.composer-queue-item[data-phase="sending"]')
      .length +
    document.querySelectorAll(".local-input-submissions .task-input-copy")
      .length;
  assert.equal(localMessages(), 32);

  fireEvent.click(
    screen.getAllByRole("button", { name: /Submission task/ })[0],
  );
  assert.ok(screen.getByText("first-accepted-0"));
  assert.equal(localMessages(), 32);
  fireEvent.click(screen.getAllByRole("button", { name: /Second task/ })[0]);
  assert.equal(fixture.textarea.value, "draft kept at capacity");

  fixture.task.inputSubmissions = [
    {
      submission: {
        operationId: fixture.operationIds[0],
        receivedAtUnixMs: null,
        presentationOrder: null,
        anchorRunId: null,
        afterOutputCount: 0,
      },
      input: { kind: "text", text: "first-accepted-0", redacted: false },
      state: "waiting",
      reason: null,
    },
  ];
  await fixture.publish();
  assert.equal(fixture.inputs.length, 64);
  await waitFor(() =>
    assert.equal(
      Boolean(screen.queryByText(/Local submission storage is full/)),
      false,
    ),
  );
  assert.equal(screen.getByRole("button", { name: "Send" }).disabled, false);
  assert.equal(fixture.textarea.value, "draft kept at capacity");
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  await act(async () => {});
  assert.equal(fixture.inputs.length, 65);
  assert.equal(fixture.inputs.at(-1)[2].text, "draft kept at capacity");
});

async function sendOne(fixture, text) {
  fireEvent.change(fixture.textarea, { target: { value: text } });
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  await act(async () => {});
}

test("a lost submission reply resolves to Not executed once the Host answers its receipt", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  await sendOne(fixture, "lost reply");
  assert.ok(screen.getByRole("button", { name: "Stop task" }));
  await fixture.settle(new Error("response lost"));
  await waitFor(() => assert.ok(screen.getByText("Not executed")));
  // The same count owns the Stop control and the local submission capacity.
  assert.ok(screen.queryByRole("button", { name: "Stop task" }) === null);
  assert.ok(screen.getByRole("button", { name: "Send" }));
  assert.ok(screen.queryByText(/Submission is unconfirmed/) === null);
  assert.ok(screen.queryByText(/Local submission storage is full/) === null);
  assert.ok(screen.getByText("lost reply"));
  // The receipt proves it did not run: its text goes again to the same
  // Task as a new operation, and the composer stays as it is.
  assert.ok(screen.getByRole("button", { name: "Delete" }));
  fireEvent.change(fixture.textarea, { target: { value: "newer draft" } });
  fireEvent.click(screen.getByRole("button", { name: "Resend" }));
  await waitFor(() => assert.equal(fixture.inputs.length, 2));
  assert.equal(fixture.inputs[1][0], fixture.task.id);
  assert.deepEqual(fixture.inputs[1][2], {
    kind: "text",
    text: "lost reply",
  });
  assert.notEqual(fixture.operationIds[1], fixture.operationIds[0]);
  assert.equal(fixture.textarea.value, "newer draft");
});

test("a lost reply whose submission the Host received is never marked Not executed", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  await sendOne(fixture, "received after all");
  fixture.task.inputSubmissions = [
    {
      submission: {
        operationId: fixture.operationIds[0],
        receivedAtUnixMs: null,
        presentationOrder: null,
        anchorRunId: null,
        afterOutputCount: 0,
      },
      input: { kind: "text", text: "received after all", redacted: false },
      state: "waiting",
      reason: null,
    },
  ];
  await fixture.settle(new Error("response lost"));
  await waitFor(() =>
    assert.equal(
      document.querySelectorAll(".local-input-submissions .task-input-copy")
        .length,
      0,
    ),
  );
  assert.equal(screen.queryByText("Not executed"), null);
  assert.ok(screen.getByText("received after all"));
  assert.ok(screen.getByRole("button", { name: "Stop task" }));
});

test("an unanswered receipt keeps a lost submission unknown while the Task still runs", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { active: true });
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  // In this flow the receipt question is the only read of a single Run page.
  ctx.mock.method(BridgeClient.prototype, "fetchSnapshot", async (scope) => {
    if (scope.runLimit === 1 && scope.receipts.length)
      throw new Error("receipt read unavailable");
    return productStateFixture(fixture.snapshot, scope);
  });
  await sendOne(fixture, "never answered");
  await fixture.settle(new Error("response lost"));
  await fixture.publish();
  assert.ok(screen.getByText(/Submission is unconfirmed/));
  assert.equal(screen.queryByText("Not executed"), null);
  assert.ok(screen.getByRole("button", { name: "Stop task" }));
});

test("a receipt answer in flight when the reply is lost cannot deny the submission", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  const reads = [];
  ctx.mock.method(
    BridgeClient.prototype,
    "fetchSnapshot",
    (scope) =>
      new Promise((resolve) => {
        reads.push({
          scope,
          release: () => resolve(productStateFixture(fixture.snapshot, scope)),
        });
      }),
  );
  // In this flow the receipt question is the only read of a single Run page.
  const receiptRead = () =>
    reads.find(
      (read) => read.scope.runLimit === 1 && read.scope.receipts.length,
    );
  await sendOne(fixture, "lost after answer");
  const inFlight = reads.find((read) => read.scope.receipts.length);
  assert.ok(inFlight);
  assert.equal(receiptRead(), undefined);
  await fixture.settle(new Error("response lost"));
  await act(async () => inFlight.release());
  assert.equal(screen.queryByText("Not executed"), null);
  assert.ok(screen.getByText(/Submission is unconfirmed/));
  assert.ok(screen.getByRole("button", { name: "Stop task" }));
  const answer = receiptRead();
  assert.ok(answer);
  assert.equal(answer.scope.taskId, null);
  await act(async () => answer.release());
  await waitFor(() => assert.ok(screen.getByText("Not executed")));
  assert.equal(screen.queryByRole("button", { name: "Stop task" }), null);
});

test("App bounds rejected drafts without using another Task's send capacity", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { active: true });
  await fixture.settle({ accepted: false, reason: "capacity_reached" });
  async function send(text) {
    const editor = document.querySelector(".composer-bar textarea");
    fireEvent.change(editor, { target: { value: text } });
    fireEvent.keyDown(editor, { key: "Enter" });
    await act(async () => {});
  }
  for (let i = 0; i < 65; i++) await send(`rejected-draft-${i}`);
  assert.equal(fixture.inputs.length, 65);
  assert.equal(screen.queryByText("rejected-draft-0"), null);
  assert.ok(screen.getByText("rejected-draft-64"));

  const secondTask = {
    ...structuredClone(fixture.task),
    id: "4",
    title: "Second task",
  };
  fixture.snapshot.tasks.push(secondTask);
  await fixture.publish();
  fireEvent.click(
    (await screen.findAllByRole("button", { name: /Second task/ }))[0],
  );
  await screen.findByRole("button", { name: "Task information", exact: true });
  await send("can send to another task");
  assert.equal(fixture.inputs.length, 66);
  assert.equal(fixture.inputs.at(-1)[0], secondTask.id);
});

test("App names the Task blocking Session release and allows a later explicit creation retry", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  fireEvent.change(fixture.textarea, {
    target: { value: "My unsent instruction" },
  });
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  await waitFor(() => assert.equal(fixture.creations(), 1));
  await fixture.rejectCreation("session_close_failed", "7");
  await screen.findByText(
    "The session for task “7” could not close. Resolve that task before retrying.",
  );
  assert.equal(fixture.inputs.length, 0);
  fireEvent.change(fixture.textarea, {
    target: { value: "My deliberate retry" },
  });
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  await waitFor(() => assert.equal(fixture.creations(), 2));
  await fixture.created(fixture.task, 1);
  await waitFor(() => assert.equal(fixture.inputs.length, 1));
  assert.equal(fixture.inputs[0][2].text, "My deliberate retry");
  await fixture.settle();
});

test("security refresh during first creation preserves local Stop and later input ordering", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  fireEvent.change(fixture.textarea, {
    target: { value: "cancel before identity" },
  });
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  fixture.snapshot.securityEpoch = "2";
  await fixture.publish();
  await waitFor(() =>
    assert.equal(
      screen.getByRole("button", { name: "Stop task" }).disabled,
      false,
    ),
  );
  fireEvent.click(screen.getByRole("button", { name: "Stop task" }));
  await screen.findByText("Stopped");
  const textarea = document.querySelector(".composer-bar textarea");
  fireEvent.change(textarea, { target: { value: "after security and stop" } });
  fireEvent.keyDown(textarea, { key: "Enter" });
  assert.equal(fixture.creations(), 1);
  await fixture.created();
  await waitFor(() => assert.equal(fixture.inputs.length, 1));
  assert.equal(fixture.inputs[0][2].text, "after security and stop");
  assert.equal(fixture.cancellations.length, 1);
  await fixture.settle();
});

for (const missingSource of [false, true]) {
  test(`App lets a historical Task ${missingSource ? "whose source was deleted" : "without intent"} explicitly choose any ready source`, async (ctx) => {
    const fixture = await renderSubmissionApp(ctx);
    fixture.task.modelIntent = missingSource
      ? {
          modelRef: { sourceId: "deleted-source", modelId: "old-model" },
          selectionRevision: "7",
          state: "committed",
        }
      : null;
    const nextRevision = missingSource ? "8" : "1";
    const model = fixture.snapshot.models.providers[0].models[0];
    fixture.snapshot.models.customProviders = [
      {
        id: "historical-choice",
        displayName: "Other source",
        enabled: true,
        state: "ready",
        credentialStatus: "ready",
        sourceGeneration: "7",
        catalogGeneration: "8",
        protocol: "openai_responses",
        normalizedBaseUrl: "https://example.test/responses",
        providerRevision: "1",
        builtinProviderId: null,
        models: [
          {
            ...model,
            id: "other-model",
            displayName: "Other model",
            ready: true,
            testStatus: "connected",
          },
        ],
      },
    ];
    const { BridgeClient } = await vite.ssrLoadModule(
      "/src/services/client.ts",
    );
    const selection = ctx.mock.method(
      TaskRequests.prototype,
      "selectModel",
      async (taskId, revision, modelRef) => {
        fixture.task.modelIntent = {
          modelRef,
          selectionRevision: nextRevision,
          state: "committed",
        };
        return {
          accepted: true,
          taskId,
          selectionRevision: nextRevision,
          reason: null,
        };
      },
    );
    await fixture.publish();
    const user = userEvent.setup({ document });
    await user.type(fixture.textarea, "Keep this draft");
    await user.click(screen.getByRole("combobox", { name: "Model" }));
    await user.click(
      await screen.findByRole("option", { name: "Other model", exact: true }),
    );
    await waitFor(() => assert.equal(selection.mock.callCount(), 1));
    assert.deepEqual(selection.mock.calls[0].arguments, [
      fixture.task.id,
      missingSource ? "7" : "0",
      { sourceId: "historical-choice", modelId: "other-model" },
      "7",
      "8",
    ]);
    assert.equal(fixture.creations(), 0);
    assert.equal(fixture.inputs.length, 0);
    assert.equal(fixture.textarea.value, "Keep this draft");
  });
}

test("App schedule_persistence_failed preserves later edits and resends each refused message from its own record", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const user = userEvent.setup({ document });
  for (const text of [
    "First rejected instruction",
    "Second rejected instruction",
  ]) {
    fireEvent.change(fixture.textarea, { target: { value: text } });
    fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  }
  assert.equal(fixture.creations(), 1);
  await user.type(fixture.textarea, "Newer unsent draft");
  await fixture.rejectCreation("schedule_persistence_failed");
  const selector = await screen.findByRole("combobox", { name: "Model" });
  assert.equal(selector.disabled, false);
  assert.ok(screen.getByText("First rejected instruction"));
  assert.ok(screen.getByText("Second rejected instruction"));
  assert.equal(fixture.inputs.length, 0);
  assert.equal(fixture.creations(), 1);
  assert.ok(document.activeElement === fixture.textarea);
  // Each refused message resends from its own record: the draft being
  // written and the focus stay as they are.
  const resend = screen.getAllByRole("button", { name: "Resend" });
  assert.equal(resend.length, 2);
  fireEvent.click(resend[0]);
  assert.equal(fixture.textarea.value, "Newer unsent draft");
  assert.ok(document.activeElement === fixture.textarea);
  await waitFor(() => assert.equal(fixture.creations(), 2));
  await fixture.created(fixture.task, 1);
  await waitFor(() => assert.equal(fixture.inputs.length, 1));
  assert.equal(fixture.inputs[0][2].text, "First rejected instruction");
  await fixture.settle();
});

test("App schedule_persistence_unavailable preserves later edits and resends each refused message from its own record", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const user = userEvent.setup({ document });
  for (const text of [
    "First rejected instruction",
    "Second rejected instruction",
  ]) {
    fireEvent.change(fixture.textarea, { target: { value: text } });
    fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  }
  assert.equal(fixture.creations(), 1);
  await user.type(fixture.textarea, "Newer unsent draft");
  await fixture.rejectCreation("schedule_persistence_unavailable");
  const selector = await screen.findByRole("combobox", { name: "Model" });
  assert.equal(selector.disabled, false);
  assert.ok(screen.getByText("First rejected instruction"));
  assert.ok(screen.getByText("Second rejected instruction"));
  assert.equal(fixture.inputs.length, 0);
  assert.equal(fixture.creations(), 1);
  assert.ok(document.activeElement === fixture.textarea);
  // Each refused message resends from its own record: the draft being
  // written and the focus stay as they are.
  const resend = screen.getAllByRole("button", { name: "Resend" });
  assert.equal(resend.length, 2);
  fireEvent.click(resend[0]);
  assert.equal(fixture.textarea.value, "Newer unsent draft");
  assert.ok(document.activeElement === fixture.textarea);
  await waitFor(() => assert.equal(fixture.creations(), 2));
  await fixture.created(fixture.task, 1);
  await waitFor(() => assert.equal(fixture.inputs.length, 1));
  assert.equal(fixture.inputs[0][2].text, "First rejected instruction");
  await fixture.settle();
});

test("App schedule_persistence_outcome_unknown preserves later edits and resends each refused message from its own record", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const user = userEvent.setup({ document });
  for (const text of [
    "First rejected instruction",
    "Second rejected instruction",
  ]) {
    fireEvent.change(fixture.textarea, { target: { value: text } });
    fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  }
  assert.equal(fixture.creations(), 1);
  await user.type(fixture.textarea, "Newer unsent draft");
  await fixture.rejectCreation("schedule_persistence_outcome_unknown");
  const selector = await screen.findByRole("combobox", { name: "Model" });
  assert.equal(selector.disabled, false);
  assert.ok(screen.getByText("First rejected instruction"));
  assert.ok(screen.getByText("Second rejected instruction"));
  assert.equal(fixture.inputs.length, 0);
  assert.equal(fixture.creations(), 1);
  assert.ok(document.activeElement === fixture.textarea);
  // Each refused message resends from its own record: the draft being
  // written and the focus stay as they are.
  const resend = screen.getAllByRole("button", { name: "Resend" });
  assert.equal(resend.length, 2);
  fireEvent.click(resend[0]);
  assert.equal(fixture.textarea.value, "Newer unsent draft");
  assert.ok(document.activeElement === fixture.textarea);
  await waitFor(() => assert.equal(fixture.creations(), 2));
  await fixture.created(fixture.task, 1);
  await waitFor(() => assert.equal(fixture.inputs.length, 1));
  assert.equal(fixture.inputs[0][2].text, "First rejected instruction");
  await fixture.settle();
});

test("creation rejection after security refresh releases its session for an explicit new model choice", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const provider = fixture.snapshot.models.providers[0];
  provider.models.push({
    ...structuredClone(provider.models[0]),
    id: "integration-alternative",
    displayName: "Integration alternative",
  });
  await fixture.publish();
  fireEvent.change(fixture.textarea, {
    target: { value: "first rejected instruction" },
  });
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  assert.equal(fixture.creations(), 1);
  const first = fixture.createRequests[0][1].targetModelRef;
  fixture.snapshot.securityEpoch = "2";
  await fixture.publish();
  await fixture.rejectCreation("execution_unavailable");
  await waitFor(() =>
    assert.equal(
      screen.getByRole("combobox", { name: "Model" }).disabled,
      false,
    ),
  );
  const source = fixture.snapshot.models.providers.find(
    (provider) => provider.id === first.sourceId,
  );
  const next = source.models.find(
    (model) => model.id !== first.modelId && model.ready !== false,
  );
  assert.ok(next);
  const user = userEvent.setup({ document });
  await user.click(screen.getByRole("combobox", { name: "Model" }));
  await user.click(
    await screen.findByRole("option", { name: next.displayName, exact: true }),
  );
  const textarea = document.querySelector(".composer-bar textarea");
  fireEvent.change(textarea, {
    target: { value: "explicit retry with new model" },
  });
  fireEvent.keyDown(textarea, { key: "Enter" });
  await waitFor(() => assert.equal(fixture.creations(), 2));
  assert.deepEqual(fixture.createRequests[1][1].targetModelRef, {
    sourceId: source.id,
    modelId: next.id,
  });
  assert.equal(fixture.inputs.length, 0);
  await fixture.created(fixture.task, 1);
  await waitFor(() => assert.equal(fixture.inputs.length, 1));
  assert.equal(fixture.inputs[0][2].text, "explicit retry with new model");
  await fixture.settle();
});

test("a working directory opened outside the project list becomes a project only on successful first creation", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  const user = userEvent.setup({ document });
  const project = fixture.snapshot.workspaces[0];
  const directory = {
    ...structuredClone(project),
    id: "2",
    displayName: "Directory C",
    canonicalRoot: "/directory-c",
    projectEntry: false,
  };
  const chooseWorkspace = ctx.mock.method(
    WorkspaceRequests.prototype,
    "choose",
    async () => ({ selected: true, workspaceId: directory.id }),
  );
  fixture.snapshot.workspaces.push(directory);
  await fixture.publish();
  await user.click(
    screen.getByRole("button", { name: "New task", exact: true }),
  );
  await user.type(fixture.textarea, "Work for P in C");
  const picker = screen.getByRole("combobox", {
    name: "Choose working directory",
  });
  await user.click(picker);
  await user.click(
    await screen.findByRole("option", {
      name: "Open local folder",
      exact: true,
    }),
  );
  assert.equal(chooseWorkspace.mock.callCount(), 1);
  await waitFor(() => assert.equal(picker.textContent, directory.displayName));
  assert.equal(picker.title, directory.canonicalRoot);
  await user.click(picker);
  await screen.findByRole("option", { name: project.displayName, exact: true });
  assert.deepEqual(
    within(screen.getByRole("listbox"))
      .getAllByRole("option")
      .map(
        (option) =>
          option.querySelector(".selection-menu-item-copy").textContent,
      ),
    [project.displayName, "Open local folder", "No working directory"],
  );
  await user.keyboard("{Escape}");
  assert.equal(picker.textContent, directory.displayName);
  assert.equal(fixture.textarea.value, "Work for P in C");
  assert.equal(screen.queryByRole("combobox", { name: "Project" }), null);
  assert.equal(screen.queryByText("No project", { exact: true }), null);
  assert.equal(fixture.creations(), 0);
  assert.equal(document.querySelector('[data-workspace-id="2"]'), null);
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  await waitFor(() => assert.equal(fixture.creations(), 1));
  assert.deepEqual(fixture.createRequests[0][0], {
    kind: "manual",
    workspaceId: "2",
    expectedWorkspaceEpoch: directory.epoch,
    ensureProjectEntry: true,
  });
  assert.equal(fixture.createRequests[0][5], null);
  assert.equal(
    screen.getByRole("combobox", { name: "Choose working directory" }).disabled,
    true,
  );
  await fixture.rejectCreation("workspace_changed");
  await screen.findByText(
    "This workspace changed. Review its latest state and try again.",
  );
  assert.equal(document.querySelector('[data-workspace-id="2"]'), null);
  // A resend would carry the workspace state the Host turned down: the
  // message is deleted and written again from the composer.
  assert.ok(screen.queryByRole("button", { name: "Resend" }) === null);
  await user.click(screen.getByRole("button", { name: "Delete" }));
  assert.ok(screen.queryByText("Work for P in C") === null);
  await user.type(fixture.textarea, "Work for P in C{Enter}");
  await waitFor(() => assert.equal(fixture.creations(), 2));
  const created = { ...structuredClone(fixture.task), id: "9" };
  fixture.snapshot.tasks.push(created);
  await fixture.created(created, 1);
  await fixture.publish();
  await waitFor(() =>
    assert.ok(
      document.querySelector('[data-workspace-id="2"] [data-task-id="9"]'),
    ),
  );
  assert.equal(created.workspaceId, "2");
  assert.equal(created.projectId, "2");
  await fixture.settle();
  await user.click(
    screen.getByRole("button", { name: "New task", exact: true }),
  );
  await user.click(
    screen.getByRole("combobox", { name: "Choose working directory" }),
  );
  assert.ok(
    await screen.findByRole("option", {
      name: directory.displayName,
      exact: true,
    }),
  );
});

test("returning to a project draft consumes the original pending creation", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  const user = userEvent.setup({ document });
  const project = fixture.snapshot.workspaces[0];
  await user.click(
    screen.getByRole("button", { name: "New task", exact: true }),
  );
  await user.type(fixture.textarea, "First project input{Enter}");
  await waitFor(() => assert.equal(fixture.creations(), 1));
  await user.click(
    screen.getAllByRole("button", { name: /Submission task/ })[0],
  );
  await user.click(
    screen.getByRole("button", { name: "New task", exact: true }),
  );
  assert.equal(
    screen.getByRole("combobox", { name: "Choose working directory" }).disabled,
    true,
  );
  await user.type(fixture.textarea, "After returning{Enter}");
  assert.equal(fixture.creations(), 1);
  const created = {
    ...structuredClone(fixture.task),
    id: "9",
    title: "Created project task",
    projectId: project.id,
  };
  fixture.snapshot.tasks.push(created);
  await fixture.created(created);
  await fixture.publish();
  await waitFor(() => assert.equal(fixture.inputs.length, 2));
  assert.deepEqual(
    fixture.inputs.map((input) => input[0]),
    ["9", "9"],
  );
  await fixture.settle();
});

test("a created Task deleted while away cannot keep its project draft locked", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  const user = userEvent.setup({ document });
  await user.click(
    screen.getByRole("button", { name: "New task", exact: true }),
  );
  await user.type(fixture.textarea, "Original creation{Enter}");
  await waitFor(() => assert.equal(fixture.creations(), 1));
  await user.click(
    screen.getAllByRole("button", { name: /Submission task/ })[0],
  );
  const created = {
    ...structuredClone(fixture.task),
    id: "9",
    title: "Created while away",
  };
  fixture.snapshot.tasks.push(created);
  await fixture.created(created);
  await fixture.publish();
  fixture.snapshot.tasks = fixture.snapshot.tasks.filter(
    (task) => task.id !== "9",
  );
  await fixture.publish();
  await user.click(
    screen.getByRole("button", { name: "New task", exact: true }),
  );
  assert.equal(
    screen.getByRole("combobox", { name: "Choose working directory" }).disabled,
    false,
  );
  fireEvent.change(fixture.textarea, {
    target: { value: "New creation after deletion" },
  });
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  await waitFor(() => assert.equal(fixture.creations(), 2));
  await fixture.rejectCreation("execution_unavailable", undefined, 1);
  await fixture.settle();
});

test("opening a project preserves the unscoped draft when the project draft already has an explicit directory choice", async (ctx) => {
  // The Host already keeps Project Q's draft with an explicit directory.
  const drafts = new Map([
    [
      "new:2",
      {
        directory: { kind: "explicit", workspaceId: null },
        draft: {
          kind: "text",
          quotes: [],
          text: "",
          attachmentsReloadRequired: false,
        },
        originalMessage: null,
      },
    ],
  ]);
  const fixture = await renderSubmissionApp(ctx, { newTask: true, drafts });
  const user = userEvent.setup({ document });
  fixture.snapshot.workspaces.push({
    ...structuredClone(fixture.snapshot.workspaces[0]),
    id: "2",
    displayName: "Project Q",
    canonicalRoot: "/project-q",
  });
  await fixture.publish();
  await user.type(fixture.textarea, "Keep the unscoped draft");
  await user.click(
    screen.getByRole("button", { name: "New conversation in “Project Q”" }),
  );
  assert.equal(fixture.textarea.value, "");
  await screen.findByText(
    "Your original draft was kept. You are viewing the destination project’s draft.",
  );
  await user.click(
    screen.getByRole("button", { name: "New task", exact: true }),
  );
  assert.equal(fixture.textarea.value, "Keep the unscoped draft");
});

test("a knowledge space used in a chat begins the new task's draft and keeps what it said", async (ctx) => {
  const { KnowledgeRequests } = await vite.ssrLoadModule(
    "/src/services/requests/knowledge.ts",
  );
  const spaces = [
    {
      id: "resource_package:0123456789abcdef0123456789abcdef",
      name: "Research",
      description: "",
      owner: "",
      shared: false,
      files: 3,
      state: "ready",
      searchable: true,
    },
  ];
  for (const [name, answer] of Object.entries({
    listSpaces: { state: "ready", spaces },
    readMeasures: { state: "ready", measures: [] },
  }))
    ctx.mock.method(KnowledgeRequests.prototype, name, async () => answer);
  // A Task is open: this page has not shown the stored draft yet.
  const drafts = new Map([
    [
      "new:unscoped",
      {
        directory: { kind: "project_default" },
        draft: {
          ...noteDraft,
          text: "compare the two plans",
          attachmentsReloadRequired: false,
        },
        originalMessage: null,
      },
    ],
  ]);
  const fixture = await renderSubmissionApp(ctx, { drafts });
  const user = userEvent.setup({ document });
  Object.assign(fixture.snapshot.account, {
    state: "authenticated",
    accountId: "7",
  });
  await fixture.publish();
  // The page has no entry in the navigation for now.
  const { navigationWriter } = await vite.ssrLoadModule(
    "/src/stores/navigation-writer.ts",
  );
  // Used again, it is not begun twice.
  for (const _ of [1, 2]) {
    act(() => navigationWriter.setRoute("knowledge"));
    await user.click(
      await screen.findByRole("button", { name: "Use in a chat" }),
    );
    await waitFor(() =>
      assert.equal(
        document.querySelector(".composer-bar textarea")?.value,
        "Answer from the knowledge space “Research”: compare the two plans",
      ),
    );
  }
});

test("opening a project takes along a draft that only asks for its files again", async (ctx) => {
  const project = { kind: "project_default" };
  const drafts = new Map([
    [
      "new:unscoped",
      { directory: project, draft: noteDraft, originalMessage: null },
    ],
  ]);
  const fixture = await renderSubmissionApp(ctx, { newTask: true, drafts });
  const user = userEvent.setup({ document });
  fixture.snapshot.workspaces.push({
    ...structuredClone(fixture.snapshot.workspaces[0]),
    id: "2",
    displayName: "Project Q",
    canonicalRoot: "/project-q",
  });
  await fixture.publish();
  await waitFor(() => assert.equal(reloadNotes(), 1));
  await user.click(
    await screen.findByRole("button", {
      name: "New conversation in “Project Q”",
    }),
  );
  assert.equal(reloadNotes(), 1);
  await waitFor(() =>
    assert.deepEqual(
      [...drafts],
      [
        [
          "new:2",
          { directory: project, draft: noteDraft, originalMessage: null },
        ],
      ],
    ),
  );
});

for (const path of ["fresh", "lost", "not-created"]) {
  test(
    "Inbox handoff takes the verified task into the workbench: " + path,
    async (ctx) => {
      const fixture = await renderSubmissionApp(ctx, { newTask: true });
      const { BridgeClient } = await vite.ssrLoadModule(
        "/src/services/client.ts",
      );
      const account = "a".repeat(64);
      const storeId = "c".repeat(32);
      const message = {
        id: "9",
        kind: "message",
        unavailableReason: null,
        direction: "in",
        fromPeerId: "ann",
        fromName: "Ann",
        fromAgent: "Writer",
        text: "First\r\n\nSecond",
        unread: false,
        recipients: [],
        truncated: false,
        sentAtMs: "1700000000000",
        taskIds: ["old"],
      };
      const remote = {
        id: "new",
        canLink: true,
        name: "Review fixtures",
        progress: "doing",
        state: null,
        path: "Metawork / Review fixtures",
        description: "Check fixture coverage.\r\nKeep the existing cases.",
        assignees: ["Ann"],
        createdBy: null,
        updatedAtMs: null,
        lastNote:
          path === "fresh"
            ? {
                text: "Review the updated fixtures.\u2028Assignment withdrawn.",
                by: "Bob",
                atMs: "1700000000000",
              }
            : null,
        notes: [
          {
            text: "Review the updated fixtures.",
            by: "Bob",
            atMs: "1700000000000",
          },
        ],
        children: [],
      };
      const calls = [];
      for (const [name, fn] of Object.entries({
        listInboxPeople: async () => ({
          state: "ready",
          people: [{ peerId: "ann", name: "Ann", username: "ann" }],
        }),
        retryInbox: async () => ({ outcome: "accepted" }),
        readInboxConversation: async () => ({
          state: "ready",
          peerId: "ann",
          revision: "1",
          complete: true,
          messages: [
            message,
            {
              ...message,
              id: "10",
              text: "A different handover message",
              sentAtMs: "1700000001000",
            },
          ],
          hasEarlier: false,
        }),
        readInboxTask: async () => ({
          state: "ready",
          requestId: "4",
          task: remote,
          file: null,
          project: null,
        }),
        "tasks.handoffSessions": async () => ({
          storeId,
          sessions: fixture.creations()
            ? [{ taskId: fixture.task.id, preferred: true }]
            : [],
        }),
        "tasks.reconcileHandoff": async (draft) => {
          calls.push(draft);
          return path === "not-created" ? null : fixture.task.id;
        },
      }))
        if (name.startsWith("tasks."))
          ctx.mock.method(
            TaskRequests.prototype,
            name.slice("tasks.".length),
            fn,
          );
        else ctx.mock.method(BridgeClient.prototype, name, fn);
      Object.assign(fixture.snapshot.inbox, {
        state: "ready",
        binding: "1",
        accountScope: account,
        unreadTotal: "0",
        conversationsLoaded: true,
        conversations: [
          {
            peerId: "ann",
            name: "Ann",
            username: "ann",
            unread: "0",
            lastAtMs: null,
            latest: {
              id: "9",
              direction: "in",
              preview: "First",
              sentAtMs: message.sentAtMs,
              unavailable: null,
            },
            revision: "1",
          },
        ],
      });
      await fixture.publish();
      const user = userEvent.setup({ document });
      await user.click(
        await screen.findByRole("button", { name: /^Messages/ }),
      );
      await user.click(await screen.findByRole("button", { name: /^Ann/ }));
      await user.click(
        (
          await screen.findAllByRole("button", {
            name: "Review fixtures Task #new",
          })
        )[0],
      );
      await user.click(
        await screen.findByRole("button", { name: "Start a work session" }),
      );
      let area = document.querySelector(".composer-bar textarea");
      const prompt = area.value;
      assert.equal(
        prompt,
        "Check the latest progress on MetaTeam task #new, then continue working on it.",
      );
      const quoteCheckbox = () =>
        screen.getByRole("checkbox", { name: "Quote original message" });
      const quoteCards = () =>
        [...document.querySelectorAll(".composer-quote .quote-card-text")].map(
          (card) => card.textContent,
        );
      function assertSessionComposer() {
        assert.equal(screen.queryByText("Source task"), null);
        assert.equal(
          screen.queryByRole("checkbox", { name: "Quote original message" }),
          null,
        );
      }
      assert.equal(quoteCheckbox().checked, false);
      const source = screen.getByText("Source task").parentElement;
      assert.ok(area.closest(".ai-composer").contains(source));
      assert.match(source.textContent, /Review fixtures.*#new/);
      if (path === "fresh") {
        await user.click(quoteCheckbox());
        const edited = "Review the examples I selected.";
        fireEvent.change(area, { target: { value: edited } });
        assert.deepEqual(quoteCards(), ["First\n\nSecond"]);
        await user.click(quoteCheckbox());
        assert.deepEqual(quoteCards(), []);
        assert.equal(area.value, edited);
        // The card's own button takes the choice back too.
        await user.click(quoteCheckbox());
        await user.click(screen.getByRole("button", { name: "Remove quote" }));
        assert.deepEqual(quoteCards(), []);
        assert.equal(quoteCheckbox().checked, false);
        assert.ok(document.activeElement === area);
        await user.click(quoteCheckbox());
        assert.equal(fixture.creations(), 0);
        // Reopening the same draft through another card keeps the original reference.
        await user.click(screen.getByRole("button", { name: /^Messages/ }));
        await user.click(await screen.findByRole("button", { name: /^Ann/ }));
        await user.click(
          (await screen.findAllByRole("button", { name: "Resume draft" }))[1],
        );
        area = document.querySelector(".composer-bar textarea");
        assert.equal(quoteCheckbox().checked, true);
        assert.deepEqual(quoteCards(), ["First\n\nSecond"]);
        assert.equal(area.value, edited);
        await user.click(screen.getByRole("button", { name: /^Messages/ }));
        await user.click(await screen.findByRole("button", { name: /^Ann/ }));
        await user.click(
          (
            await screen.findAllByRole("button", {
              name: "Review fixtures Task #new",
            })
          )[1],
        );
        await user.click(
          await screen.findByRole("button", { name: "Other options" }),
        );
        await user.click(
          await screen.findByRole("menuitem", {
            name: "Start another session",
          }),
        );
        area = document.querySelector(".composer-bar textarea");
        assert.equal(area.value, prompt);
        assert.equal(quoteCheckbox().checked, false);
        await user.click(quoteCheckbox());
        assert.deepEqual(quoteCards(), ["A different handover message"]);
      } else if (path === "lost") {
        await user.click(quoteCheckbox());
      }
      // The quote says who wrote the message and when, before its words.
      const sentAt = path === "fresh" ? 1700000001000 : 1700000000000;
      const submitted = {
        kind: "text",
        text: area.value,
        ...(quoteCheckbox().checked
          ? {
              quotes: [
                {
                  source: "inbox",
                  text: `Ann · Agent Writer · ${new Date(sentAt).toISOString()} · #new\n${quoteCards()[0]}`,
                },
              ],
            }
          : {}),
      };
      assert.equal(fixture.creations(), 0);
      await selectManualSubmissionWorkspace(user);
      fireEvent.keyDown(area, { key: "Enter", code: "Enter" });
      await waitFor(() => assert.equal(fixture.creations(), 1));
      const creation = fixture.createRequests[0][6];
      assert.deepEqual(creation.source, {
        account,
        binding: "1",
        referenced: "old",
        canonical: "new",
      });
      assert.equal(creation.storeId, storeId);
      assert.match(creation.operationId, /^[a-f0-9]{32}$/);
      if (path === "fresh") {
        await fixture.created();
        await waitFor(() => assert.equal(fixture.inputs.length, 1));
        assert.deepEqual(fixture.inputs[0][2], submitted);
        fixture.snapshot.tasks = [fixture.task];
        await fixture.publish();
        assertSessionComposer();
        // The view now asked for has the Task's page, and in it the message
        // with its card.
        await fixture.publish();
        await until(
          () =>
            document.querySelector(".message-quote .quote-card-text")
              ?.textContent === submitted.quotes[0].text,
          "the sent message's card",
        );
        await fixture.settle();
        await user.click(screen.getByRole("button", { name: /^Messages/ }));
        await user.click(await screen.findByRole("button", { name: /^Ann/ }));
        await user.click(
          (
            await screen.findAllByRole("button", {
              name: /Continue in workbench/,
            })
          )[0],
        );
        await waitFor(() =>
          assert.ok(document.querySelector(".composer-bar textarea")),
        );
        assertSessionComposer();
        const followup = document.querySelector(".composer-bar textarea");
        fireEvent.change(followup, {
          target: { value: "Continue the analysis" },
        });
        fireEvent.keyDown(followup, { key: "Enter", code: "Enter" });
        await waitFor(() => assert.equal(fixture.inputs.length, 2));
        assert.equal(fixture.inputs[1][2].text, "Continue the analysis");
        assertSessionComposer();
      } else {
        await fixture.loseCreationReply();
        const check = await screen.findByRole("button", {
          name: "Check creation result",
        });
        assert.equal(fixture.inputs.length, 0);
        assert.equal(area.disabled || area.readOnly, true);
        if (path === "lost") fixture.snapshot.tasks = [fixture.task];
        await user.click(check);
        await waitFor(() => assert.equal(calls.length, 1));
        await fixture.publish();
        assert.equal(calls[0].operationId, creation.operationId);
        if (path === "not-created") {
          assert.equal(fixture.creations(), 1);
          assert.equal(fixture.inputs.length, 0);
          await waitFor(() =>
            assert.equal(area.disabled || area.readOnly, false),
          );
          assert.equal(quoteCheckbox().checked, false);
          await user.click(quoteCheckbox());
          await user.click(quoteCheckbox());
          fireEvent.keyDown(area, { key: "Enter", code: "Enter" });
          await waitFor(() => assert.equal(fixture.creations(), 2));
          assert.equal(
            fixture.createRequests[1][6].operationId,
            creation.operationId,
          );
          await fixture.created(fixture.task, 1);
          await waitFor(() => assert.equal(fixture.inputs.length, 1));
          fixture.snapshot.tasks = [fixture.task];
          await fixture.publish();
          assertSessionComposer();
          assert.equal(fixture.inputs[0][2].text, prompt);
          fixture.task.inputSubmissions = [
            {
              submission: {
                operationId: fixture.operationIds[0],
                receivedAtUnixMs: null,
                presentationOrder: null,
                anchorRunId: null,
                afterOutputCount: 0,
              },
              input: { kind: "text", text: prompt, redacted: false },
              state: "waiting",
              reason: null,
            },
          ];
          await fixture.settle(new Error("input receipt lost"));
          await fixture.publish();
          await waitFor(() => assert.ok(!screen.queryByText("Source task")));
          return;
        }
        assert.equal(fixture.creations(), 1);
        assert.equal(fixture.inputs.length, 0);
        await waitFor(() =>
          assert.equal(
            document.querySelector(".composer-bar textarea").value,
            submitted.text,
          ),
        );
        assertSessionComposer();
        const recovered = document.querySelector(".composer-bar textarea");
        assert.deepEqual(
          quoteCards(),
          submitted.quotes.map((quote) => quote.text),
        );
        assert.match(quoteCards()[0], /\nFirst\n\nSecond$/);
        assert.equal(fixture.inputs.length, 0);
        fireEvent.keyDown(recovered, { key: "Enter", code: "Enter" });
        await waitFor(() => assert.equal(fixture.inputs.length, 1));
        await fixture.settle({ accepted: false, reason: "capacity_reached" });
        assertSessionComposer();
      }
    },
  );
}

/**
 * Waits until `ready()` holds, then returns. The check is a plain boolean:
 * a failed assert on a jsdom element inspects the whole document.
 */
async function until(ready, what) {
  await waitFor(() => {
    if (!ready()) throw new Error(`still waiting: ${what}`);
  });
}

/**
 * Shows the inbox card of MetaTeam task #new, as the person reaches it:
 * Messages, then Ann's conversation. The inbox reads `remote` each time,
 * so a change to it is what the next read sees.
 */
async function showInboxTask(ctx, fixture, remote = inboxTask()) {
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  const account = "a".repeat(64);
  const message = {
    id: "9",
    kind: "message",
    unavailableReason: null,
    direction: "in",
    fromPeerId: "ann",
    fromName: "Ann",
    fromAgent: "Writer",
    text: "First",
    unread: false,
    recipients: [],
    truncated: false,
    sentAtMs: "1700000000000",
    taskIds: ["old"],
  };
  let reads = 0;
  for (const [name, fn] of Object.entries({
    listInboxPeople: async () => ({
      state: "ready",
      people: [{ peerId: "ann", name: "Ann", username: "ann" }],
    }),
    retryInbox: async () => ({ outcome: "accepted" }),
    readInboxConversation: async () => ({
      state: "ready",
      peerId: "ann",
      revision: "1",
      complete: true,
      messages: [message],
      hasEarlier: false,
    }),
    readInboxTask: async () => ({
      state: "ready",
      requestId: String(++reads),
      task: structuredClone(remote),
      file: null,
      project: null,
    }),
    "tasks.handoffSessions": async () => ({
      storeId: "c".repeat(32),
      sessions: [],
    }),
  }))
    if (name.startsWith("tasks."))
      ctx.mock.method(TaskRequests.prototype, name.slice("tasks.".length), fn);
    else ctx.mock.method(BridgeClient.prototype, name, fn);
  Object.assign(fixture.snapshot.inbox, {
    state: "ready",
    binding: "1",
    accountScope: account,
    unreadTotal: "0",
    conversationsLoaded: true,
    conversations: [
      {
        peerId: "ann",
        name: "Ann",
        username: "ann",
        unread: "0",
        lastAtMs: null,
        latest: {
          id: "9",
          direction: "in",
          preview: "First",
          sentAtMs: message.sentAtMs,
          unavailable: null,
        },
        revision: "1",
      },
    ],
  });
  await fixture.publish();
  const user = userEvent.setup({ document });
  await openInboxCard(user);
  return user;
}

/** MetaTeam task #new, as the inbox reads it. */
function inboxTask() {
  return {
    id: "new",
    canLink: true,
    name: "Review fixtures",
    progress: "doing",
    state: null,
    path: "Metawork / Review fixtures",
    description: "Check fixture coverage.",
    assignees: ["Ann"],
    createdBy: null,
    updatedAtMs: null,
    lastNote: null,
    notes: [],
    children: [],
  };
}

/**
 * Messages, Ann's conversation, then the card of MetaTeam task #new, which
 * reads the task again: the card keeps the name it was first listed with.
 */
async function openInboxCard(user) {
  await user.click(await screen.findByRole("button", { name: /^Messages/ }));
  await user.click(await screen.findByRole("button", { name: /^Ann/ }));
  await user.click(
    (
      await screen.findAllByRole("button", {
        name: "Review fixtures Task #new",
      })
    )[0],
  );
}

/**
 * Opens a new task's draft from an inbox Task card, as the person does:
 * the card of MetaTeam task #new, then "Start a work session".
 */
async function openInboxHandoff(ctx, fixture) {
  const user = await showInboxTask(ctx, fixture);
  await user.click(
    await screen.findByRole("button", { name: "Start a work session" }),
  );
  await screen.findByText("Source task");
  return user;
}

/** Makes the Host draft store fail to keep any inbox handoff's record. */
async function failHandoffRecords(ctx) {
  const { HostDraftStore } = await vite.ssrLoadModule(
    "/src/features/composer/host-drafts.ts",
  );
  const set = HostDraftStore.prototype.set;
  ctx.mock.method(HostDraftStore.prototype, "set", function (slot, value) {
    if (slot.kind === "handoff") throw new Error("handoff record not written");
    return set.call(this, slot, value);
  });
}

test("a handoff whose record cannot take a new model keeps its model and says the draft was not saved", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const provider = fixture.snapshot.models.providers[0];
  const model = provider.models[0];
  provider.models = [
    { ...model, id: "minimax-m3", displayName: "minimax-m3" },
    { ...model, id: "glm-5.3-flash", displayName: "glm-5.3-flash" },
  ];
  fixture.snapshot.models.defaultSelection = {
    sourceId: "metask",
    modelId: "minimax-m3",
  };
  fixture.snapshot.models.defaultSelectionDisplayName = "minimax-m3";
  const user = await openInboxHandoff(ctx, fixture);
  const label = () =>
    document.querySelector(".composer-model-trigger").textContent;
  await until(() => label() === "minimax-m3", "the default model shows");
  // The handoff's record is where its model is kept; it cannot be written.
  await failHandoffRecords(ctx);
  await user.click(screen.getByRole("combobox", { name: "Model" }));
  await user.click(
    await screen.findByRole("option", { name: /glm-5.3-flash/ }),
  );
  await screen.findByText(
    translate("en-US", "handoff.store_failed"),
    {},
    { timeout: 5000 },
  );
  assert.equal(label(), "minimax-m3");
  assert.equal(fixture.creations(), 0);
});

test("an inbox handoff's draft shows no starter cards", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const starters = () => document.querySelector(".capability-starters-slot");
  await until(
    () => starters()?.dataset.hidden === "false",
    "the new task's draft shows its starter cards",
  );
  await openInboxHandoff(ctx, fixture);
  assert.equal(starters()?.dataset.hidden, "true");
});

test("a handoff whose record cannot be kept says so in the inbox, and the notice goes once a Task opens", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  await failHandoffRecords(ctx);
  const user = await showInboxTask(ctx, fixture);
  await user.click(
    await screen.findByRole("button", { name: "Start a work session" }),
  );
  const notice = translate("en-US", "handoff.store_failed");
  await screen.findByText(notice);
  // Back in the workbench, it stays over the Composer until a Task opens.
  await user.keyboard("{Escape}");
  await user.click(await screen.findByRole("button", { name: /^Workbench/ }));
  await screen.findByText(notice);
  await user.click(
    (await screen.findAllByRole("button", { name: /Submission task/ }))[0],
  );
  await screen.findByRole("button", { name: "Task information", exact: true });
  assert.ok(screen.queryByText(notice) === null, "the notice is still shown");
});

test("an inbox task renamed since its handoff was drafted gives the draft its new name", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const remote = inboxTask();
  const user = await showInboxTask(ctx, fixture, remote);
  await user.click(
    await screen.findByRole("button", { name: "Start a work session" }),
  );
  const title = () =>
    document.querySelector(".composer-task-source-title")?.textContent;
  await until(() => title() === "Review fixtures", "the source shows");
  remote.name = "Review the fixtures again";
  await openInboxCard(user);
  await user.click(
    (await screen.findAllByRole("button", { name: "Resume draft" }))[0],
  );
  await screen.findByText("Source task");
  assert.equal(title(), "Review the fixtures again");
});

test("a lost handoff creation the Host made moves its draft to the Task, even when the Task is listed later", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  let checked = 0;
  ctx.mock.method(TaskRequests.prototype, "reconcileHandoff", async () => {
    checked += 1;
    return fixture.task.id;
  });
  const user = await openInboxHandoff(ctx, fixture);
  const area = document.querySelector(".composer-bar textarea");
  const prompt = area.value;
  await selectManualSubmissionWorkspace(user);
  fireEvent.keyDown(area, { key: "Enter", code: "Enter" });
  await until(() => fixture.creations() === 1, "the Task is created");
  await fixture.loseCreationReply();
  // The Host made the Task, but no view lists it yet when it says so.
  await user.click(
    await screen.findByRole("button", { name: "Check creation result" }),
  );
  await until(() => checked === 1, "the creation is checked");
  await fixture.publish();
  fixture.snapshot.tasks = [fixture.task];
  await fixture.publish();
  await screen.findByRole("button", { name: "Task information", exact: true });
  await until(
    () => document.querySelector(".composer-bar textarea")?.value === prompt,
    "the Task's Composer holds the handoff's message",
  );
  assert.equal(fixture.inputs.length, 0);
});

test("a recovered handoff keeps its own draft until the Task's is on disk", async (ctx) => {
  const drafts = new Map();
  const fixture = await renderSubmissionApp(ctx, { newTask: true, drafts });
  ctx.mock.method(
    TaskRequests.prototype,
    "reconcileHandoff",
    async () => fixture.task.id,
  );
  const user = await openInboxHandoff(ctx, fixture);
  await user.click(
    screen.getByRole("checkbox", { name: "Quote original message" }),
  );
  const area = document.querySelector(".composer-bar textarea");
  const prompt = area.value;
  await selectManualSubmissionWorkspace(user);
  fireEvent.keyDown(area, { key: "Enter", code: "Enter" });
  await until(() => fixture.creations() === 1, "the Task is created");
  await fixture.loseCreationReply();
  fixture.snapshot.tasks = [fixture.task];
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  const write = BridgeClient.prototype.writeDraft;
  const written = [];
  ctx.mock.method(BridgeClient.prototype, "writeDraft", (slot, value) => {
    written.push([slot.kind, value === null]);
    // Full: the Host keeps what it had.
    return slot.kind === "task" ? "quota_exceeded" : write(slot, value);
  });
  await user.click(
    await screen.findByRole("button", { name: "Check creation result" }),
  );
  await fixture.publish();
  await screen.findByText("The draft could not be saved. Check local storage.");
  assert.equal(document.querySelector(".composer-bar textarea").value, prompt);
  assert.equal(document.querySelectorAll(".composer-quote").length, 1);
  const kept = (kind) =>
    [...drafts.keys()].filter((key) => key.startsWith(kind + ":")).length;
  assert.equal(kept("task"), 0);
  assert.equal(kept("new_handoff"), 1);
  assert.equal(kept("handoff"), 1);
  assert.equal(
    written.some(([kind, removed]) => kind !== "task" && removed),
    false,
  );
});

test("a handoff quotes its message beside a Skill or files, and not past the limit", async () => {
  const { handoffInput } = await vite.ssrLoadModule(
    "/src/features/composer/hooks/handoff.ts",
  );
  const message = { text: "Ann\nFirst", included: true };
  const draft = { kind: "text", quotes: [], text: "reply" };
  assert.equal(handoffInput(draft, { ...message, included: false }), draft);
  assert.equal(handoffInput(draft, undefined), draft);
  assert.deepEqual(handoffInput(draft, message), {
    ...draft,
    quotes: [{ source: "inbox", text: "Ann\nFirst" }],
  });
  const files = { ...draft, kind: "multimodal", attachments: [], skill: null };
  assert.equal(handoffInput(files, message).quotes.length, 1);
  assert.equal(
    handoffInput({ ...draft, text: "x".repeat(256 * 1024) }, message),
    null,
  );
});

test("a lost handoff creation leaves a Task's draft that asks for its files again, and says both are kept", async (ctx) => {
  const drafts = new Map([["task:3", { draft: noteDraft }]]);
  const fixture = await renderSubmissionApp(ctx, { newTask: true, drafts });
  assert.equal(fixture.task.id, "3");
  ctx.mock.method(
    TaskRequests.prototype,
    "reconcileHandoff",
    async () => fixture.task.id,
  );
  const user = await openInboxHandoff(ctx, fixture);
  const area = document.querySelector(".composer-bar textarea");
  await selectManualSubmissionWorkspace(user);
  fireEvent.keyDown(area, { key: "Enter", code: "Enter" });
  await until(() => fixture.creations() === 1, "the Task is created");
  await fixture.loseCreationReply();
  fixture.snapshot.tasks = [fixture.task];
  await user.click(
    await screen.findByRole("button", { name: "Check creation result" }),
  );
  await fixture.publish();
  await screen.findByRole("button", { name: "Task information", exact: true });
  await until(() => reloadNotes() === 1, "the Task's own draft shows");
  assert.equal(document.querySelector(".composer-bar textarea").value, "");
  assert.deepEqual(drafts.get("task:3"), { draft: noteDraft });
  assert.equal(
    [...drafts.keys()].filter((key) => key.startsWith("new_handoff:")).length,
    1,
  );
  assert.equal(fixture.inputs.length, 0);
});

test("a message sent to a Task reads after its latest Run until the Host shows it", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  const { tasks } = JSON.parse(
    await readFile(
      "frontend/src/contracts/__fixtures__/app-snapshot.fixture",
      "utf8",
    ),
  );
  const run = (id, response) =>
    Object.assign(structuredClone(tasks[0].runs[0]), {
      id,
      phase: "completed",
      activity: null,
      terminal: {
        outcome: "completed",
        cause: null,
        diagnosticDisposition: "absent",
        recordingIncomplete: false,
        feedback: {
          guidance: "none",
          reason: null,
        },
        environmentFault: null,
        modelError: null,
        executionLoss: null,
      },
      additionalInputs: [],
      output: {
        commentary: [],
        response,
        responseKind: "final",
        provisional: "",
        redacted: false,
        provisionalRedacted: false,
      },
    });
  Object.assign(fixture.task, {
    currentRunId: "7",
    runs: [run("6", "The first answer"), run("7", "The second answer")],
  });
  await fixture.publish();
  const second = await screen.findByText("The second answer");
  fireEvent.change(fixture.textarea, { target: { value: "One more thing" } });
  fireEvent.keyDown(fixture.textarea, { key: "Enter", code: "Enter" });
  await until(() => fixture.inputs.length === 1, "the message is sent");
  const sent = await screen.findByText("One more thing", {
    selector: ".local-input-submissions *",
  });
  assert.ok(
    second.compareDocumentPosition(sent) & Node.DOCUMENT_POSITION_FOLLOWING,
    "the sent message reads before the latest Run's answer",
  );
});

/// A finished Task that delivered one file, with the Host's reference staging
/// and file checks recorded.
async function renderReferenceApp(ctx) {
  const fixture = await renderSubmissionApp(ctx, {
    active: true,
    attachmentsEnabled: true,
  });
  const run = fixture.task.runs[0];
  Object.assign(run, {
    phase: "completed",
    activity: null,
    terminal: {
      outcome: "completed",
      cause: null,
      diagnosticDisposition: "absent",
      recordingIncomplete: false,
      feedback: {
        guidance: "none",
        reason: null,
      },
      environmentFault: null,
      modelError: null,
      executionLoss: null,
    },
    additionalInputs: [],
  });
  const output = {
    id: "0a".repeat(16),
    displayPath: "results/report.txt",
    kind: "file",
    anchor: null,
    sizeBytes: "12",
    contentVersion: "0a0a0a0a0a0a0a0a",
    redacted: false,
  };
  run.outputs = [output];
  Object.assign(fixture.task, {
    activeOperation: null,
    currentRunPhase: null,
    inputReady: true,
    // An earlier turn's is what the reply's link leads to.
    conversationOutputs: [
      {
        ...output,
        id: "0e".repeat(16),
        runId: "1",
        displayPath: "earlier.txt",
      },
      { ...output, runId: run.id },
    ],
  });
  await fixture.publish();
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  const { AttachmentAddOperation } = await vite.ssrLoadModule(
    "/src/services/attachment-receive.ts",
  );
  const sources = [];
  let rejection = null;
  ctx.mock.method(
    AttachmentRequests.prototype,
    "add",
    () =>
      new AttachmentAddOperation(
        {
          begin: async (source) => {
            sources.push(source);
            if (rejection) return { status: "rejected", reason: rejection };
            return {
              status: "ready",
              attachments: [
                {
                  token: "d".repeat(48),
                  kind: "file",
                  displayName: "report.txt",
                  sizeBytes: "12",
                },
              ],
            };
          },
          append: async () => assert.fail("A reference sends no bytes"),
          finish: async () => assert.fail("A reference is ready at once"),
          cancel: async () => ({ status: "cleaned", released: true }),
          recover: async () => assert.fail("No recovery expected"),
        },
        3,
      ),
  );
  const checks = [];
  let check = "ready";
  ctx.mock.method(FileRequests.prototype, "action", async (target, action) => {
    checks.push([target, action]);
    return check;
  });
  const user = userEvent.setup({ document });
  return {
    fixture,
    run,
    output,
    sources,
    checks,
    answerChecksWith: (value) => {
      check = value;
    },
    rejectAddsWith: (reason) => {
      rejection = reason;
    },
    chips: () => document.querySelectorAll(".composer-attachment").length,
    reference: async () => {
      await user.click(screen.getByRole("button", { name: "Add to message" }));
      await user.click(
        await screen.findByRole("menuitem", {
          name: "Reference conversation files",
        }),
      );
      const picker = await screen.findByRole("dialog", {
        name: "Reference conversation files",
      });
      await user.click(
        within(picker).getByRole("button", { name: /report\.txt/ }),
      );
    },
  };
}

test("App adds a conversation file once however often the same file is chosen", async (ctx) => {
  const app = await renderReferenceApp(ctx);
  await app.reference();
  await waitFor(() => assert.equal(app.chips(), 1));
  await app.reference();
  await waitFor(() => assert.ok(!screen.queryByRole("dialog")));
  assert.equal(app.chips(), 1);
  assert.deepEqual(app.sources, [
    {
      kind: "workspace_file",
      target: {
        kind: "output",
        taskId: app.fixture.task.id,
        runId: app.run.id,
        outputId: app.output.id,
      },
    },
  ]);
  assert.equal(app.fixture.inputs.length, 0);
});

test("App enables Send when a file is added to an empty message", async (ctx) => {
  const app = await renderReferenceApp(ctx);
  const send = () => screen.getByRole("button", { name: "Send", exact: true });
  await waitFor(() => assert.equal(send().disabled, true));
  await app.reference();
  await waitFor(() => assert.equal(send().disabled, false));
  fireEvent.click(send());
  await waitFor(() => assert.equal(app.fixture.inputs.length, 1));
  assert.deepEqual(app.fixture.inputs[0][2], {
    kind: "multimodal",
    text: "",
    attachmentTokens: ["d".repeat(48)],
    skill: null,
  });
  await app.fixture.settle();
});

test("App keeps the whole draft when a referenced file fails its check before sending", async (ctx) => {
  const app = await renderReferenceApp(ctx);
  await app.reference();
  await waitFor(() => assert.equal(app.chips(), 1));
  fireEvent.change(app.fixture.textarea, {
    target: { value: "Summarize the report" },
  });
  app.answerChecksWith("missing");
  fireEvent.keyDown(app.fixture.textarea, { key: "Enter" });
  await screen.findByText(/The referenced workspace file is unavailable/);
  assert.deepEqual(app.checks, [
    [
      {
        kind: "output",
        taskId: app.fixture.task.id,
        runId: app.run.id,
        outputId: app.output.id,
      },
      "check_current",
    ],
  ]);
  assert.equal(app.fixture.inputs.length, 0);
  assert.equal(app.fixture.textarea.value, "Summarize the report");
  assert.equal(app.chips(), 1);
});

test("App explains a file menu reference that cannot be added in one place, with its reason", async (ctx) => {
  const app = await renderReferenceApp(ctx);
  app.rejectAddsWith("file_too_large");
  fireEvent.click(
    await screen.findByRole("button", { name: "View all outputs (2)" }),
  );
  const row = await screen
    .findByRole("button", { name: "report.txt" })
    .catch(() => screen.findByRole("group", { name: "report.txt" }));
  fireEvent.contextMenu(row, { clientX: 20, clientY: 20 });
  const menu = await screen.findByRole("menu", { name: "File actions" });
  fireEvent.click(
    within(menu).getByRole("menuitem", { name: "Reference in conversation" }),
  );
  await screen.findByText(/exceeds the per-file limit/);
  await waitFor(() => assert.equal(app.sources.length, 1));
  assert.equal(screen.queryByText(/Cannot reference this file now/), null);
  assert.equal(app.chips(), 0);
});

function setupControlledStarterAnimation(ctx, textarea) {
  let now = 1000;
  let nextFrameId = 1;
  const frames = new Map();
  const originalRaf = window.requestAnimationFrame;
  const originalCancelRaf = window.cancelAnimationFrame;
  const originalNow = performance.now.bind(performance);
  const originalGlobalRaf = globalThis.requestAnimationFrame;
  const originalGlobalCancelRaf = globalThis.cancelAnimationFrame;

  const scheduleFrame = (callback) => {
    const id = nextFrameId++;
    frames.set(id, callback);
    return id;
  };
  const cancelFrame = (id) => {
    frames.delete(id);
  };

  window.requestAnimationFrame = scheduleFrame;
  window.cancelAnimationFrame = cancelFrame;
  globalThis.requestAnimationFrame = scheduleFrame;
  globalThis.cancelAnimationFrame = cancelFrame;
  performance.now = () => now;
  textarea.getBoundingClientRect = () => ({
    x: 40,
    y: 420,
    width: 640,
    height: 120,
    top: 420,
    right: 680,
    bottom: 540,
    left: 40,
    toJSON() {
      return this;
    },
  });

  ctx.after(() => {
    window.requestAnimationFrame = originalRaf;
    window.cancelAnimationFrame = originalCancelRaf;
    globalThis.requestAnimationFrame = originalGlobalRaf;
    globalThis.cancelAnimationFrame = originalGlobalCancelRaf;
    performance.now = originalNow;
    delete textarea.getBoundingClientRect;
  });

  return {
    advanceTo(offsetMs) {
      now = 1000 + offsetMs;
      const queued = Array.from(frames.entries());
      frames.clear();
      for (const [, callback] of queued) {
        callback(now);
      }
    },
  };
}

test("App capability starter card cancels its morph animation when the user types before completion", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const clock = setupControlledStarterAnimation(ctx, fixture.textarea);
  const user = userEvent.setup({ document });
  const card = screen.getByRole("button", { name: /Local workspace/i });

  await user.click(card);
  await act(async () => {
    clock.advanceTo(100);
  });
  await user.type(fixture.textarea, "My newer instruction");
  await act(async () => {
    clock.advanceTo(350);
    clock.advanceTo(550);
    clock.advanceTo(600);
  });

  assert.equal(fixture.textarea.value, "My newer instruction");
  assert.equal(document.querySelectorAll(".capability-morph-ghost").length, 0);
  assert.equal(document.querySelectorAll(".capability-morph-reveal").length, 0);
  assert.equal(fixture.textarea.style.opacity, "");
  assert.equal(fixture.textarea.hasAttribute("data-starter-hiding"), false);
});

test("App capability starter card cancels its morph animation when switching to a project draft", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  fixture.snapshot.workspaces.push({
    ...structuredClone(fixture.snapshot.workspaces[0]),
    id: "2",
    displayName: "Project Q",
    canonicalRoot: "/project-q",
  });
  await fixture.publish();
  const projectButton = await screen.findByRole("button", {
    name: "New conversation in “Project Q”",
  });
  const clock = setupControlledStarterAnimation(ctx, fixture.textarea);
  const user = userEvent.setup({ document });
  const card = screen.getByRole("button", { name: /Local workspace/i });

  await user.click(card);
  await act(async () => {
    clock.advanceTo(100);
  });
  await user.click(projectButton);
  await act(async () => {
    clock.advanceTo(550);
    clock.advanceTo(600);
  });

  assert.equal(fixture.textarea.value, "");
  assert.equal(document.querySelectorAll(".capability-morph-ghost").length, 0);
  assert.equal(document.querySelectorAll(".capability-morph-reveal").length, 0);
  assert.equal(
    document
      .querySelector(".capability-starters-slot")
      ?.getAttribute("data-hidden"),
    "false",
  );
});

test("a starter card's prompt is the goal's where the draft sets one", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  fireEvent.change(fixture.textarea, { target: { value: "/goal " } });
  const tag = () => document.querySelector(".composer-goal-tag") !== null;
  assert.ok(tag());
  const clock = setupControlledStarterAnimation(ctx, fixture.textarea);
  const user = userEvent.setup({ document });
  await user.click(screen.getByRole("button", { name: /Local workspace/i }));
  await act(async () => {
    for (const at of [150, 350, 550, 600]) clock.advanceTo(at);
  });
  assert.match(fixture.textarea.value, /Review the latest changes/);
  assert.ok(tag());
});

test("App capability starter card applies its preset prompt after the morph animation finishes", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const clock = setupControlledStarterAnimation(ctx, fixture.textarea);
  const user = userEvent.setup({ document });
  const card = screen.getByRole("button", { name: /Local workspace/i });
  const starterCount = document.querySelectorAll(
    ".capability-card:not(:disabled)",
  ).length;
  assert.ok(starterCount >= 2);

  await user.click(card);
  await act(async () => {
    clock.advanceTo(150);
    clock.advanceTo(350);
    clock.advanceTo(550);
    clock.advanceTo(600);
  });

  assert.match(fixture.textarea.value, /Review the latest changes/);
  const firstPrompt = fixture.textarea.value;
  await user.click(
    screen.getByRole("button", { name: /Plugin collaboration/i }),
  );
  assert.equal(document.querySelectorAll(".capability-morph-ghost").length, 1);
  await act(async () => {
    clock.advanceTo(750);
    clock.advanceTo(950);
    clock.advanceTo(1150);
    clock.advanceTo(1200);
  });
  assert.notEqual(fixture.textarea.value, firstPrompt);
  assert.doesNotMatch(fixture.textarea.value, /Review the latest changes/);
  assert.match(fixture.textarea.value, /plugins/i);
  const previousDraft = fixture.textarea.value;
  await user.click(screen.getByRole("button", { name: /Local workspace/i }));
  await act(async () => clock.advanceTo(1300));
  await user.click(
    screen.getByRole("button", { name: /Plugin collaboration/i }),
  );
  assert.equal(document.querySelectorAll(".capability-morph-ghost").length, 1);
  await act(async () => {
    clock.advanceTo(1500);
    clock.advanceTo(1850);
    clock.advanceTo(1900);
  });
  assert.equal(fixture.textarea.value, previousDraft);
  assert.equal(
    fixture.textarea.value.split("Review the latest changes").length,
    1,
  );
  assert.equal(
    document.querySelectorAll(".capability-card:not(:disabled)").length,
    starterCount,
  );
  assert.equal(document.querySelectorAll(".capability-morph-ghost").length, 0);
  assert.equal(document.querySelectorAll(".capability-morph-reveal").length, 0);
  assert.equal(
    document
      .querySelector(".capability-starters-slot")
      ?.getAttribute("data-hidden"),
    "false",
  );
});

test("the reply links to all outputs beneath its files while the header remains an icon", async (ctx) => {
  const app = await renderReferenceApp(ctx);
  const opener = await screen.findByRole("button", {
    name: "View all outputs (2)",
  });
  assert.ok(opener.classList.contains("run-outputs-link"));
  assert.ok(opener.closest(".ai-exchange"));
  assert.ok(
    opener.previousElementSibling?.classList.contains("run-deliverables"),
  );
  const toggle = document.querySelector(".titlebar-task-panel-toggle");
  assert.equal(toggle.textContent.trim(), "");
  assert.equal(toggle.getAttribute("aria-expanded"), "false");
  fireEvent.click(toggle);
  await waitFor(() =>
    assert.equal(
      document.querySelectorAll("#task-panel [data-output-id]").length,
      2,
    ),
  );
  fireEvent.click(toggle);
  fireEvent.click(opener);
  await waitFor(() =>
    assert.equal(
      document.querySelectorAll("#task-panel [data-output-id]").length,
      2,
    ),
  );
  fireEvent.click(toggle);
  assert.equal(toggle.getAttribute("aria-expanded"), "false");
  app.fixture.task.conversationOutputs.push({
    ...app.output,
    id: "0b".repeat(16),
    runId: app.run.id,
    displayPath: "results/second.txt",
  });
  await app.fixture.publish();
  const updated = await screen.findByRole("button", {
    name: "View all outputs (3)",
  });
  assert.equal(toggle.getAttribute("aria-expanded"), "false");
  fireEvent.click(updated);
  await waitFor(() =>
    assert.equal(
      document.querySelectorAll("#task-panel [data-output-id]").length,
      3,
    ),
  );
  app.fixture.task.conversationOutputs = [];
  await app.fixture.publish();
  await screen.findByText("No outputs yet. Generated files will appear here.");
  assert.equal(document.querySelector(".run-outputs-link"), null);
});

function withNavigatorPlatform(platform, fn) {
  const previous = Object.getOwnPropertyDescriptor(navigator, "platform");
  Object.defineProperty(navigator, "platform", {
    configurable: true,
    value: platform,
  });
  return Promise.resolve()
    .then(fn)
    .finally(() => {
      if (previous) Object.defineProperty(navigator, "platform", previous);
      else delete navigator.platform;
    });
}

test("Enter queues during an active run with a Ctrl+Enter hint, and Ctrl+Enter / Cmd+Enter inserts when the draft is empty", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { active: true });
  await fixture.settle({ accepted: true });

  const queuedRecord = (
    operationId,
    text,
    queueOverrides = {
      phase: "queued",
      insertBlocker: null,
      insertNotice: null,
    },
  ) => ({
    submission: {
      operationId,
      receivedAtUnixMs: "1792390000000",
      presentationOrder: null,
      anchorRunId: fixture.task.runs[0].id,
      afterOutputCount: 0,
    },
    input: { kind: "text", text, redacted: false },
    state: "waiting",
    reason: null,
    queue: queueOverrides,
  });

  // Plain Enter during an active run queues the message for the next run.
  fireEvent.change(fixture.textarea, { target: { value: "first queued" } });
  fireEvent.keyDown(fixture.textarea, { key: "Enter" });
  await waitFor(() => assert.equal(fixture.inputs.length, 1));
  assert.equal(fixture.deliveries[0], "next_run");
  assert.equal(fixture.textarea.value, "");

  const firstId = fixture.operationIds[0];
  fixture.task.inputSubmissions = [
    queuedRecord("blocked-msg", "cannot insert", {
      phase: "queued",
      insertBlocker: "unsupported_input",
      insertNotice: null,
    }),
    queuedRecord(firstId, "first queued"),
    queuedRecord("second-queued", "second queued"),
    queuedRecord("third-queued", "third queued"),
  ];
  await fixture.publish();
  await screen.findByText("third queued");

  // Only the shortcut target advertises it, in the tooltip alone.
  assert.equal(screen.queryAllByText(/Ctrl\+Enter/).length, 0);
  const insertButtons = screen.getAllByRole("button", { name: "Insert now" });
  assert.equal(insertButtons.length, 4);
  assert.equal(insertButtons[0].disabled, true);
  assert.equal(insertButtons[1].disabled, false);
  assert.ok(insertButtons[1].querySelector(".lucide-arrow-up"));
  assert.ok(screen.getByTitle("Insert now (Ctrl+Enter)") === insertButtons[1]);
  assert.equal(insertButtons[2].title, "Insert now");

  // Typing a draft removes the shortcut from the tooltip until cleared.
  fireEvent.change(fixture.textarea, { target: { value: "typing draft" } });
  assert.equal(
    screen.getAllByRole("button", { name: "Insert now" })[1].title,
    "Insert now",
  );
  fireEvent.change(fixture.textarea, { target: { value: "" } });
  assert.equal(
    screen.getAllByRole("button", { name: "Insert now" })[1].title,
    "Insert now (Ctrl+Enter)",
  );

  const inserts = [];
  ctx.mock.method(
    TaskRequests.prototype,
    "insertInput",
    async (taskId, opId) => {
      inserts.push([taskId, opId]);
      return { taskId, operationId: opId, accepted: true, reason: null };
    },
  );

  // Focusing a queue row action button does NOT intercept Ctrl+Enter to insert row 1.
  await withNavigatorPlatform("Win32", async () => {
    const deleteButtons = screen.getAllByRole("button", { name: "Delete" });
    await act(async () => {
      fireEvent.keyDown(deleteButtons[3], { key: "Enter", ctrlKey: true });
    });
    assert.equal(inserts.length, 0);

    // Windows/Linux: Ctrl+Enter with an empty draft inserts the first insertable queued message.
    await act(async () => {
      fireEvent.keyDown(fixture.textarea, { key: "Enter", ctrlKey: true });
    });
    await waitFor(() => assert.equal(inserts.length, 1));
    assert.deepEqual(inserts[0], [fixture.task.id, firstId]);
    assert.equal(fixture.inputs.length, 1);
  });

  // Once the first message is inserting, the shortcut target and hint advance FIFO.
  fixture.task.inputSubmissions[1] = queuedRecord(firstId, "first queued", {
    phase: "inserting",
    insertBlocker: null,
    insertNotice: null,
  });
  await fixture.publish();
  await waitFor(() => {
    const nextHint = screen.getByTitle("Insert now (Ctrl+Enter)");
    assert.ok(
      nextHint
        .closest(".composer-queue-item")
        .textContent.includes("second queued"),
    );
  });

  // macOS: both Ctrl+Enter and Cmd+Enter insert the next insertable queued message.
  await withNavigatorPlatform("MacIntel", async () => {
    await act(async () => {
      fireEvent.keyDown(fixture.textarea, { key: "Enter", ctrlKey: true });
    });
    await waitFor(() => assert.equal(inserts.length, 2));
    assert.deepEqual(inserts[1], [fixture.task.id, "second-queued"]);

    fixture.task.inputSubmissions[2] = queuedRecord(
      "second-queued",
      "second queued",
      { phase: "inserting", insertBlocker: null, insertNotice: null },
    );
    await fixture.publish();
    await waitFor(() => {
      const nextHint = screen.getByTitle("Insert now (Ctrl+Enter)");
      assert.ok(
        nextHint
          .closest(".composer-queue-item")
          .textContent.includes("third queued"),
      );
    });

    // Also works with Meta+Enter and when focus is inside the composer footer outside textarea.
    const stopButton = screen.getByRole("button", { name: "Stop task" });
    await act(async () => {
      fireEvent.keyDown(stopButton, { key: "Enter", metaKey: true });
    });
    await waitFor(() => assert.equal(inserts.length, 3));
    assert.deepEqual(inserts[2], [fixture.task.id, "third-queued"]);
  });

  assert.equal(fixture.inputs.length, 1);
});

test("Queue shortcut hint hides and Ctrl+Enter does not insert when the composer is disabled", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { active: true });
  await fixture.settle({ accepted: true });
  fixture.task.inputSubmissions = [
    {
      submission: {
        operationId: "queued-while-closing",
        receivedAtUnixMs: "1792390000000",
        presentationOrder: null,
        anchorRunId: fixture.task.runs[0].id,
        afterOutputCount: 0,
      },
      input: { kind: "text", text: "waiting item", redacted: false },
      state: "waiting",
      reason: null,
      queue: { phase: "queued", insertBlocker: null, insertNotice: null },
    },
  ];
  await fixture.publish();
  await screen.findByText("waiting item");
  assert.ok(screen.getByTitle("Insert now (Ctrl+Enter)"));

  const inserts = [];
  ctx.mock.method(
    TaskRequests.prototype,
    "insertInput",
    async (taskId, opId) => {
      inserts.push([taskId, opId]);
      return { taskId, operationId: opId, accepted: true, reason: null };
    },
  );

  // Closing the task disables the composer, hiding the shortcut hint and blocking Ctrl+Enter.
  fixture.task.lifecycle = "closing";
  await fixture.publish();
  await waitFor(() =>
    assert.equal(screen.queryAllByTitle("Insert now (Ctrl+Enter)").length, 0),
  );
  assert.equal(
    screen.getByRole("button", { name: "Insert now" }).title,
    "Insert now",
  );
  await act(async () => {
    fireEvent.keyDown(fixture.textarea, { key: "Enter", ctrlKey: true });
    fireEvent.keyDown(document.querySelector(".composer-bar"), {
      key: "Enter",
      ctrlKey: true,
    });
  });
  assert.equal(inserts.length, 0);
});

test("Ctrl+Enter with draft content submits the draft to current_run without inserting queued messages", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { active: true });
  await fixture.settle({ accepted: true });
  fixture.task.inputSubmissions = [
    {
      submission: {
        operationId: "already-queued",
        receivedAtUnixMs: "1792390000000",
        presentationOrder: null,
        anchorRunId: fixture.task.runs[0].id,
        afterOutputCount: 0,
      },
      input: { kind: "text", text: "queued message", redacted: false },
      state: "waiting",
      reason: null,
      queue: { phase: "queued", insertBlocker: null, insertNotice: null },
    },
  ];
  await fixture.publish();
  await screen.findByText("queued message");

  const inserts = [];
  ctx.mock.method(
    TaskRequests.prototype,
    "insertInput",
    async (taskId, opId) => {
      inserts.push([taskId, opId]);
      return { taskId, operationId: opId, accepted: true, reason: null };
    },
  );

  await withNavigatorPlatform("MacIntel", async () => {
    fireEvent.change(fixture.textarea, {
      target: { value: "direct mid-run draft" },
    });
    await act(async () => {
      fireEvent.keyDown(fixture.textarea, { key: "Enter", ctrlKey: true });
    });
    await waitFor(() => assert.equal(fixture.inputs.length, 1));
    assert.equal(fixture.inputs[0][2].text, "direct mid-run draft");
    assert.equal(fixture.deliveries[0], "current_run");
    assert.equal(inserts.length, 0);
  });
});

/** The Host's record of a message that waits for its Run. */
const waitingRecord = (operationId, text, anchorRunId = null) => ({
  submission: {
    operationId,
    receivedAtUnixMs: "1792390000000",
    presentationOrder: null,
    anchorRunId,
    afterOutputCount: 0,
  },
  input: { kind: "text", text, redacted: false },
  state: "waiting",
  reason: null,
  queue: { phase: "queued", insertBlocker: "no_run", insertNotice: null },
});

/** Every place `text` reads in from now on, each time it moves. */
function followPlaces(ctx, text) {
  const places = [];
  const look = () => {
    const place = [
      ["queue", ".composer-queue"],
      ["conversation", ".ai-conversation-content"],
      ["new task", ".new-task-content"],
    ]
      .filter(([, where]) =>
        [...document.querySelectorAll(where)].some((node) =>
          node.textContent.includes(text),
        ),
      )
      .map(([name]) => name)
      .join(" and ");
    if (place !== places.at(-1)) places.push(place);
  };
  const observer = new window.MutationObserver(look);
  observer.observe(document.body, {
    childList: true,
    characterData: true,
    subtree: true,
  });
  ctx.after(() => observer.disconnect());
  return places;
}

/** Publishes the Task as it is now and waits until the page shows that: its
 * title says so. */
async function publishAs(fixture, title) {
  fixture.task.title = title;
  await fixture.publish();
  await until(() => document.body.textContent.includes(title), title);
}

/** The Run of `record`, under way. */
async function runningRun(id, record) {
  const { tasks } = JSON.parse(
    await readFile(
      "frontend/src/contracts/__fixtures__/app-snapshot.fixture",
      "utf8",
    ),
  );
  return Object.assign(structuredClone(tasks[0].runs[0]), {
    id,
    phase: "running",
    terminal: null,
    activity: { kind: "waiting_model" },
    additionalInputs: [],
    input: record.input,
    submission: record.submission,
  });
}

test("the first message of a new Task reads in the conversation from Send until its Run, in no other place, and says that it is starting", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const greeting = translate("en-US", "task.empty_title");
  const starting = translate("en-US", "queue.starting");
  assert.ok(screen.getByText(greeting));
  fireEvent.change(fixture.textarea, { target: { value: "Plan the week" } });
  const places = followPlaces(ctx, "Plan the week");
  const reads = (what) => {
    assert.deepEqual(places.at(-1), "conversation", what);
    assert.ok(!screen.queryByText(greeting), what);
    assert.equal(
      document.querySelector(".workbench-view").dataset.view,
      "task",
      what,
    );
    assert.equal(screen.getAllByText("Plan the week").length, 1, what);
    assert.ok(
      document.querySelector(".composer-bar textarea") === fixture.textarea,
      what,
    );
    assert.ok(document.activeElement === fixture.textarea, what);
  };
  fixture.textarea.focus();
  fireEvent.keyDown(fixture.textarea, { key: "Enter", code: "Enter" });
  await until(() => fixture.creations() === 1, "the Task is made");
  reads("while the Task is made");
  assert.ok(screen.getByText(starting));

  await fixture.created();
  await until(() => fixture.inputs.length === 1, "the message is sent");
  const record = waitingRecord(fixture.operationIds[0], "Plan the week");
  fixture.snapshot.tasks = [fixture.task];
  await publishAs(fixture, "The Task is open");
  reads("before the Host has it");

  // The Host has it, and opens the conversation for it.
  await fixture.settle();
  fixture.task.inputSubmissions = [record];
  await fixture.publish();
  await until(
    () => document.querySelector(".local-input-submissions") === null,
    "the Host shows it",
  );
  reads("while it waits");
  assert.ok(screen.getByText(starting));
  fixture.task.activeOperation = { kind: "restore", id: "1" };
  record.queue.phase = "starting";
  await publishAs(fixture, "Its conversation opens");
  reads("while its conversation opens");
  fixture.task.activeOperation = null;
  record.queue.phase = "queued";
  await publishAs(fixture, "Its Run is prepared");
  reads("while its Run is prepared");

  const run = await runningRun("1", record);
  Object.assign(fixture.task, {
    inputSubmissions: [],
    activeOperation: { kind: "run", id: "1" },
    currentRunId: "1",
    currentRunPhase: "running",
    runs: [run],
  });
  await fixture.publish();
  await until(() => screen.queryByText(starting) === null, "its Run began");
  reads("once its Run began");
  assert.deepEqual(
    places,
    ["", "conversation"].slice(places[0] === "" ? 0 : 1),
  );
});

/** What a Task that shares its conversation tells of it. */
const sharing = (state, more = {}) => ({
  state,
  product: "metacodes",
  pid: 4821,
  reason: null,
  sinceMs: null,
  wakeups: 0,
  previousExecution: false,
  checking: false,
  loading: false,
  loadFailed: false,
  newerFormat: false,
  root: null,
  takeover: "none",
  refusal: null,
  notice: "none",
  fromCopy: false,
  wakeupsEnded: 0,
  messageReturned: false,
  editReturned: false,
  loaded: 0,
  content: null,
  folder: null,
  ...more,
  controls: {
    send: true,
    takeOver: null,
    rename: false,
    archive: false,
    delete: false,
    change: false,
    copy: false,
  },
});

const quotes = [{ source: "assistant", text: "the part that is quoted" }];
const skill = {
  skillId: "a".repeat(64),
  catalogRevision: "b".repeat(64),
  invocationName: "plan",
  displayName: "Plan",
};

// The Host does not say what a message waits for, only whether a turn is ahead
// of it. So these are all that a page can show of a wait, each held as long as
// it takes to look.
for (const [what, input] of [
  ["a message", { kind: "text", text: "Not sure yet" }],
  ["a message that quotes", { kind: "text", text: "Not sure yet", quotes }],
  ["a Skill", { kind: "skill", ...skill, argumentValues: ["Not sure yet"] }],
  [
    "a message with files and a Skill",
    {
      kind: "multimodal",
      text: "Not sure yet",
      attachments: [
        {
          kind: "file",
          displayName: "notes.txt",
          sizeBytes: "12",
          redacted: false,
        },
      ],
      skill: { ...skill, arguments: "Not sure yet" },
      quotes,
    },
  ],
  ["a retry", { kind: "retry" }],
])
  test(`${what} stays where it is in the conversation whatever it waits for, and is queued only behind a turn or a compaction`, async (ctx) => {
    const fixture = await renderSubmissionApp(ctx, { active: true });
    const { task, snapshot } = fixture;
    // The Task has a turn that is over.
    const ended = task.runs[0];
    Object.assign(ended, {
      phase: "completed",
      activity: null,
      terminal: {
        outcome: "completed",
        cause: null,
        diagnosticDisposition: "absent",
        recordingIncomplete: false,
        feedback: { guidance: "none", reason: null },
        environmentFault: null,
        modelError: null,
        executionLoss: null,
      },
    });
    const idle = {
      activeOperation: null,
      currentRunId: null,
      currentRunPhase: null,
    };
    const record = waitingRecord("waiting-a", "", ended.id);
    record.input = { ...input, redacted: false };
    Object.assign(task, idle, { inputSubmissions: [record] });
    await fixture.publish();
    const own = () => {
      const found = [
        ...document.querySelectorAll(
          input.kind === "retry"
            ? ".starting-line"
            : '[data-operation-id="waiting-a"]',
        ),
      ].filter((node) => node.closest(".ai-conversation-content"));
      assert.ok(found.length <= 1, "it reads once");
      return found[0] ?? null;
    };
    await until(own, "it reads in the conversation");
    const node = own();
    /** What it comes after. */
    const before = () => {
      const all = [
        ...document
          .querySelector(".ai-conversation-content")
          .querySelectorAll("*"),
      ];
      return all.indexOf(own());
    };
    const place = before();
    const usual = structuredClone({
      task,
      capabilities: snapshot.capabilities,
    });
    const waits = {
      "nothing it says": {},
      "its conversation is opened": {
        activeOperation: { kind: "restore", id: "1" },
      },
      "the app has just started": {
        continuationAvailable: false,
        continuationUnavailableReason: "session_recovery_required",
        continuationRecoveryAvailable: true,
        binding: {
          ...task.binding,
          availability: "unavailable",
          unavailableReason: "runtime_detached",
        },
      },
      "its Workspace cannot be read": {
        continuationAvailable: false,
        continuationUnavailableReason: "workspace_unavailable",
      },
      "its Skills are read": {
        skillCatalog: { ...task.skillCatalog, availability: "loading" },
      },
      "the models are listed": {
        modelSelectionAvailability: "catalog_loading",
      },
      "MetaCodes has the conversation": {
        sharing: sharing("held_busy", { reason: "run" }),
      },
      "MetaCodes hands the conversation over": {
        sharing: sharing("handing_over"),
      },
      "the shared copy is saved": { sharing: sharing("syncing") },
      "the last save is not confirmed": { history: "outcome_unknown" },
      "the history cannot be written": { history: "write_failed" },
    };
    for (const [wait, { history, ...facts }] of Object.entries(waits)) {
      Object.assign(task, structuredClone(usual.task), facts);
      if (!facts.sharing) delete task.sharing;
      snapshot.capabilities.taskHistoryPersistenceHealth =
        history ?? usual.capabilities.taskHistoryPersistenceHealth;
      await publishAs(fixture, wait);
      assert.ok(!document.querySelector(".composer-queue"), wait);
      assert.ok(own() === node, `${wait}: it is still the same`);
      assert.equal(before(), place, `${wait}: it is where it was`);
    }
    snapshot.capabilities.taskHistoryPersistenceHealth =
      usual.capabilities.taskHistoryPersistenceHealth;
    delete task.sharing;

    // Behind other work it is queued, and once that is over it is not.
    const compact = {
      activeOperation: { kind: "compact", id: "2" },
    };
    Object.assign(task, structuredClone(usual.task), compact);
    await fixture.publish();
    await until(
      () => document.querySelector(".composer-queue"),
      "it is queued behind a compaction",
    );
    assert.ok(!own());
    Object.assign(task, structuredClone(usual.task));
    await fixture.publish();
    await until(own, "it is prepared");
    assert.ok(!document.querySelector(".composer-queue"));
  });

test("of two messages sent at once the first begins in the conversation and the second waits in the queue from the start", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  const send = (text) => {
    fireEvent.change(fixture.textarea, { target: { value: text } });
    fireEvent.keyDown(fixture.textarea, { key: "Enter", code: "Enter" });
  };
  const first = followPlaces(ctx, "First of all");
  const second = followPlaces(ctx, "And then this");
  send("First of all");
  await until(() => fixture.creations() === 1, "the Task is made");
  send("And then this");
  await until(() => second.at(-1) === "queue", "the second one is queued");
  await fixture.created();
  await until(() => fixture.inputs.length === 2, "both are sent");
  fixture.snapshot.tasks = [fixture.task];
  await fixture.publish();
  await fixture.settle();
  const [a, b] = ["First of all", "And then this"].map((text, index) =>
    waitingRecord(fixture.operationIds[index], text),
  );
  fixture.task.inputSubmissions = [a, b];
  await fixture.publish();
  const run = await runningRun("1", a);
  Object.assign(fixture.task, {
    inputSubmissions: [b],
    activeOperation: { kind: "run", id: "1" },
    currentRunId: "1",
    currentRunPhase: "running",
    runs: [run],
  });
  await fixture.publish();
  const moved = (places) => places.filter((place) => place !== "");
  assert.deepEqual(moved(first), ["conversation"]);
  assert.deepEqual(moved(second), ["queue"]);

  // The first turn ends: nothing is ahead of the second one any more.
  Object.assign(run, {
    phase: "completed",
    activity: null,
    terminal: {
      outcome: "completed",
      cause: null,
      diagnosticDisposition: "absent",
      recordingIncomplete: false,
      feedback: { guidance: "none", reason: null },
      environmentFault: null,
      modelError: null,
      executionLoss: null,
    },
  });
  Object.assign(fixture.task, { activeOperation: null, currentRunPhase: null });
  await fixture.publish();
  await until(() => second.at(-1) === "conversation", "the second one begins");
  assert.deepEqual(moved(second), ["queue", "conversation"]);
  assert.ok(!document.querySelector(".composer-queue"));
});

test("a message that waits for the history says so, and can be taken back or deleted where it reads", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  const record = waitingRecord("waiting-a", "Not sure yet");
  fixture.task.inputSubmissions = [record];
  fixture.snapshot.capabilities.taskHistoryPersistenceHealth =
    "outcome_unknown";
  await fixture.publish();
  const text = await screen.findByText("Not sure yet");
  const message = within(text.closest('[data-operation-id="waiting-a"]'));
  assert.ok(!document.querySelector(".composer-queue"));
  assert.ok(message.getByText(translate("en-US", "input.waiting_for_history")));

  const asked = [];
  ctx.mock.method(
    TaskRequests.prototype,
    "withdrawInput",
    async (taskId, operationId) => {
      asked.push(["withdraw", taskId, operationId]);
      return { taskId, operationId, withdrawn: true, reason: null };
    },
  );
  ctx.mock.method(
    TaskRequests.prototype,
    "stopInput",
    async (taskId, operationId) => {
      asked.push(["stop", taskId, operationId]);
      fixture.task.inputSubmissions = [
        { ...record, state: "cancelled", queue: null, retryAvailable: true },
      ];
      return { taskId, operationId, stopped: true, reason: null };
    },
  );
  ctx.mock.method(
    TaskRequests.prototype,
    "deleteInput",
    async (taskId, operationId) => ({
      taskId,
      operationId,
      deleted: true,
      reason: null,
    }),
  );
  await act(async () =>
    fireEvent.click(message.getByRole("button", { name: "Delete" })),
  );
  assert.deepEqual(asked, [["withdraw", fixture.task.id, "waiting-a"]]);
  // What is being written is not replaced.
  fireEvent.change(fixture.textarea, { target: { value: "typing" } });
  await until(
    () => message.getByRole("button", { name: "Edit" }).disabled,
    "nothing is taken back into a draft",
  );
  fireEvent.change(fixture.textarea, { target: { value: "" } });
  await until(
    () => !message.getByRole("button", { name: "Edit" }).disabled,
    "it can be taken back",
  );
  await act(async () =>
    fireEvent.click(message.getByRole("button", { name: "Edit" })),
  );
  assert.deepEqual(asked.at(-1), ["stop", fixture.task.id, "waiting-a"]);
  await waitFor(() => assert.equal(fixture.textarea.value, "Not sure yet"));
  assert.ok(document.activeElement === fixture.textarea);
});

test("a message that is starting has no buttons of its own, and Stop leaves it where it reads, to be sent again or deleted", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx);
  const record = waitingRecord("waiting-a", "Not sure yet");
  fixture.task.inputSubmissions = [record];
  await fixture.publish();
  const places = followPlaces(ctx, "Not sure yet");
  const message = () =>
    within(document.querySelector('[data-operation-id="waiting-a"]'));
  await until(
    () => document.querySelector('[data-operation-id="waiting-a"]'),
    "the message is there",
  );
  ctx.mock.method(TaskRequests.prototype, "stop", async (taskId) => {
    fixture.task.activeOperation = null;
    fixture.task.inputSubmissions = [
      { ...record, state: "cancelled", queue: null, retryAvailable: true },
    ];
    return { taskId, stopRequested: true };
  });
  // Also while its conversation is opened.
  for (const opening of [false, true]) {
    fixture.task.activeOperation = opening
      ? { kind: "restore", id: "1" }
      : null;
    record.queue.phase = opening ? "starting" : "queued";
    await publishAs(fixture, opening ? "It is opened" : "It waits");
    assert.ok(message().getByText(translate("en-US", "queue.starting")));
    for (const name of ["Edit", "Delete"])
      assert.ok(!message().queryByRole("button", { name }), name);
    assert.equal(
      screen.getByRole("button", { name: "Stop task" }).disabled,
      false,
    );
  }
  await act(async () =>
    fireEvent.click(screen.getByRole("button", { name: "Stop task" })),
  );
  await fixture.publish();
  await message().findByText(translate("en-US", "input.cancelled"));
  for (const name of ["Resend", "Delete"])
    assert.ok(message().getByRole("button", { name }), name);
  assert.ok(places.every((place) => place === "conversation" || place === ""));
  assert.ok(!document.querySelector(".composer-queue"));
});

test("a refused first message stays where it was sent, with its reason", async (ctx) => {
  const fixture = await renderSubmissionApp(ctx, { newTask: true });
  fireEvent.change(fixture.textarea, { target: { value: "Try this" } });
  const places = followPlaces(ctx, "Try this");
  fireEvent.keyDown(fixture.textarea, { key: "Enter", code: "Enter" });
  await until(() => fixture.creations() === 1, "the Task is made");
  await fixture.rejectCreation("catalog_unavailable");
  await screen.findByText(translate("en-US", "input.unexecuted"));
  assert.deepEqual(
    places.filter((place) => place !== ""),
    ["conversation"],
  );
  // Without it the page for a new Task is back.
  fireEvent.click(screen.getByRole("button", { name: "Delete" }));
  assert.ok(await screen.findByText(translate("en-US", "task.empty_title")));
});
