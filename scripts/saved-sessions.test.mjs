import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";

import { BridgeClient } from "../frontend/src/bridge/client.ts";
import { commands } from "../frontend/src/bridge/commands.ts";
import { decodeWorkbenchSnapshot } from "../frontend/src/bridge/decode-contracts.ts";
import {
  decodeSavedSessionImport,
  decodeSavedSessionList,
  decodeTranscriptPage,
  decodeTranscriptSegments,
} from "../frontend/src/bridge/saved-sessions.ts";

const dom = new JSDOM("<!doctype html><html><body></body></html>", {
  pretendToBeVisual: true,
  url: "http://localhost/",
});
dom.window.PointerEvent ??= dom.window.MouseEvent;
for (const name of [
  "window",
  "document",
  "Node",
  "NodeFilter",
  "DocumentFragment",
  "Element",
  "Event",
  "FocusEvent",
  "KeyboardEvent",
  "MouseEvent",
  "HTMLElement",
  "HTMLButtonElement",
  "HTMLInputElement",
  "MutationObserver",
  "CustomEvent",
  "PointerEvent",
])
  globalThis[name] = name === "window" ? dom.window : dom.window[name];
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});
globalThis.getComputedStyle = dom.window.getComputedStyle.bind(dom.window);
globalThis.requestAnimationFrame = dom.window.requestAnimationFrame.bind(
  dom.window,
);
globalThis.cancelAnimationFrame = dom.window.cancelAnimationFrame.bind(
  dom.window,
);
globalThis.ResizeObserver = class {
  observe() {}
  unobserve() {}
  disconnect() {}
};
globalThis.CSS = { escape: (value) => value.replace(/["\\]/g, "\\$&") };
window.matchMedia = (query) => ({
  matches: false,
  media: query,
  addEventListener() {},
  removeEventListener() {},
});
for (const name of [
  "scrollIntoView",
  "setPointerCapture",
  "releasePointerCapture",
])
  HTMLElement.prototype[name] ??= () => {};
HTMLElement.prototype.hasPointerCapture ??= () => false;
HTMLElement.prototype.scrollTo = () => undefined;

const { cleanup, fireEvent, render, screen, waitFor } =
  await import("./renderer-testing-library.mjs");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { TaskContent } = await vite.ssrLoadModule(
  "/src/features/tasks/TaskContent.tsx",
);
const { SavedSessionActions } = await vite.ssrLoadModule(
  "/src/features/tasks/SavedSessionActions.tsx",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");
test.after(async () => {
  cleanup();
  await vite.close();
});
test.afterEach(() => cleanup());

// Assertions compare booleans or strings, never DOM nodes: a failing assert
// would inspect the whole jsdom window and exhaust the heap before reporting.

function withI18n(child, locale = "en-US") {
  return createElement(
    I18nContext.Provider,
    {
      value: {
        locale,
        setLocale() {},
        t: (id, values) => translate(locale, id, values),
      },
    },
    child,
  );
}

const key = { generation: "1", requestId: "7" };
const envelope = (state, result = null) => ({ ...key, state, result });
const entry = (overrides = {}) => ({
  sessionId: "000001a2431a8119c7b05378",
  title: "fix the parser",
  messageCount: "4",
  modifiedAtUnixMs: "1733400000000",
  taskId: null,
  ...overrides,
});
const block = (text, overrides = {}) => ({
  kind: "text",
  isError: false,
  truncated: false,
  name: "",
  text,
  ...overrides,
});
const message = (index, role, blocks) => ({
  index: String(index),
  role,
  truncated: false,
  blocks,
});
const page = (messages, overrides = {}) =>
  envelope("ready", {
    total: "4",
    compactBoundary: "0",
    previousBefore: null,
    messages,
    ...overrides,
  });

test("a saved-session answer is held to the request that asked for it", () => {
  const listed = decodeSavedSessionList(
    envelope("ready", {
      sessions: [entry(), entry({ sessionId: "c".repeat(24), taskId: "3" })],
      truncated: false,
    }),
    key,
  );
  assert.equal(listed.state, "ready");
  assert.deepEqual(listed.sessions[0], {
    sessionId: "000001a2431a8119c7b05378",
    title: "fix the parser",
    messageCount: 4,
    modifiedAtUnixMs: 1733400000000,
    taskId: null,
  });
  assert.equal(listed.sessions[1].taskId, "3");
  assert.deepEqual(
    decodeSavedSessionList(envelope("workspace_unavailable"), key),
    {
      state: "workspace_unavailable",
    },
  );
  assert.deepEqual(decodeSavedSessionImport(envelope("cancelled"), key), {
    state: "cancelled",
  });
  assert.equal(
    decodeSavedSessionImport(envelope("ready", { session: entry() }), key)
      .session.sessionId,
    "000001a2431a8119c7b05378",
  );

  for (const invalid of [
    // Another request's answer, or another connection's.
    { ...envelope("workspace_unavailable"), requestId: "8" },
    { ...envelope("workspace_unavailable"), generation: "2" },
    // A result only with `ready`, and `ready` only with a result.
    envelope("busy", { sessions: [], truncated: false }),
    envelope("ready"),
    envelope("cancelled"),
    envelope("ready", { sessions: [entry(), entry()], truncated: false }),
    envelope("ready", {
      sessions: [entry({ sessionId: "../../etc/passwd" })],
      truncated: false,
    }),
    envelope("ready", {
      sessions: [entry({ path: "/home/dev/.codex/rollout.jsonl" })],
      truncated: false,
    }),
  ])
    assert.throws(() => decodeSavedSessionList(invalid, key));
  // An import makes a new session, which no Task continues yet.
  assert.throws(() =>
    decodeSavedSessionImport(
      envelope("ready", { session: entry({ taskId: "1" }) }),
      key,
    ),
  );
});

test("a transcript page carries only messages of the range that was asked for", () => {
  const range = { fromIndex: "2", toIndex: "8", before: null };
  const decoded = decodeTranscriptPage(
    page(
      [
        message(4, "user", [block("continue")]),
        message(5, "assistant", [
          block("on it"),
          block('{"command":"ls"}', { kind: "tool_use", name: "Bash" }),
        ]),
      ],
      { total: "8", previousBefore: "4" },
    ),
    key,
    range,
  );
  assert.equal(decoded.state, "ready");
  assert.equal(decoded.previousBefore, "4");
  assert.equal(decoded.messages[1].blocks[1].name, "Bash");
  assert.deepEqual(decodeTranscriptPage(envelope("not_found"), key, range), {
    state: "not_found",
  });

  for (const invalid of [
    // Below the range, at its end, out of order, and above the cursor asked.
    page([message(1, "user", [block("early")])]),
    page([message(8, "user", [block("late")])]),
    page([message(5, "user", [block("b")]), message(4, "user", [block("a")])]),
    // A message is shown for its blocks.
    page([message(4, "user", [])]),
    page([message(4, "system", [block("hidden")])]),
    page([message(4, "user", [block("x", { kind: "thinking" })])]),
    // The cursor moves back inside the range, never past the page.
    page([message(4, "user", [block("a")])], { previousBefore: "2" }),
    page([message(4, "user", [block("a")])], { previousBefore: "5" }),
  ])
    assert.throws(() => decodeTranscriptPage(invalid, key, range));
  assert.throws(() =>
    decodeTranscriptPage(page([message(6, "user", [block("a")])]), key, {
      ...range,
      before: "6",
    }),
  );
});

test("transcript segments are disjoint, ordered, and open only at the end", () => {
  const segments = [
    { beforeRunId: "1", fromIndex: "0", toIndex: "4" },
    { beforeRunId: null, fromIndex: "6", toIndex: null },
  ];
  assert.deepEqual(decodeTranscriptSegments(segments, "$"), segments);
  assert.deepEqual(decodeTranscriptSegments([], "$"), []);
  for (const invalid of [
    [segments[1], segments[0]],
    [segments[0], { beforeRunId: "2", fromIndex: "3", toIndex: "9" }],
    [{ beforeRunId: "1", fromIndex: "4", toIndex: "4" }],
    // A bounded stretch ends at a Run's input, and only the open one at none.
    [{ beforeRunId: null, fromIndex: "0", toIndex: "4" }],
    [{ beforeRunId: "1", fromIndex: "0", toIndex: null }],
    [{ beforeRunId: "0", fromIndex: "0", toIndex: "4" }],
    [{ beforeRunId: null, fromIndex: "0", toIndex: null, extra: true }],
  ])
    assert.throws(() => decodeTranscriptSegments(invalid, "$"));
});

test("the client names its connection, numbers its requests, and creates a Task by session id", async () => {
  const calls = [];
  const client = new BridgeClient({
    bridge: {
      on: () => () => {},
      invoke: async (command, payload) => {
        calls.push([command, payload]);
        if (command === "metawork.events.connect")
          return {
            accepted: true,
            contractId: "metawork.renderer-bridge",
            contractRevision: 1,
            generation: "5",
            error: null,
            attachmentInput: { mode: "native_paths", maxChunkBytes: "131072" },
          };
        if (command === commands.createTask)
          return {
            accepted: true,
            existing: true,
            taskId: "3",
            projectId: "2",
            bindingEpoch: "1",
            mcpAuthority: { kind: "unavailable", selection: null },
            reason: null,
          };
        const answered = {
          generation: payload.generation,
          requestId: payload.requestId,
        };
        if (command === commands.listSavedSessions)
          return {
            ...answered,
            state: "ready",
            result: { sessions: [], truncated: false },
          };
        if (command === commands.importSavedSession)
          return { ...answered, state: "cancelled", result: null };
        return { ...answered, state: "task_unavailable", result: null };
      },
    },
  });
  // Without a connection there is no generation to name.
  await assert.rejects(
    client.listSavedSessions("2", "1"),
    /Host connection is unavailable/,
  );
  assert.equal(await client.connect(), "5");
  const listed = await client.listSavedSessions("2", "1");
  assert.deepEqual(listed, { state: "ready", sessions: [], truncated: false });
  assert.deepEqual(await client.importSavedSession("2", "1", "codex"), {
    state: "cancelled",
  });
  assert.deepEqual(
    await client.readTaskTranscript(
      "3",
      { fromIndex: "0", toIndex: null, before: null },
      24,
    ),
    { state: "task_unavailable" },
  );
  const saved = calls.filter(([command]) =>
    [
      commands.listSavedSessions,
      commands.importSavedSession,
      commands.readTaskTranscript,
    ].includes(command),
  );
  assert.deepEqual(
    saved.map(([, payload]) => [payload.generation, payload.requestId]),
    [
      ["5", "1"],
      ["5", "2"],
      ["5", "3"],
    ],
  );
  assert.deepEqual(saved[1][1], {
    generation: "5",
    requestId: "2",
    workspaceId: "2",
    expectedWorkspaceEpoch: "1",
    source: "codex",
  });
  assert.deepEqual(saved[2][1], {
    generation: "5",
    requestId: "3",
    taskId: "3",
    fromIndex: "0",
    toIndex: null,
    before: null,
    limit: 24,
  });

  const created = await client.createTask(
    { kind: "manual", workspaceId: "2", expectedWorkspaceEpoch: "1" },
    {
      targetModelRef: { sourceId: "metask", modelId: "m" },
      expectedSourceGeneration: "1",
      expectedCatalogGeneration: "1",
    },
    null,
    null,
    "manual",
    null,
    undefined,
    { sessionId: "000001a2431a8119c7b05378", title: "fix the parser" },
  );
  assert.equal(created.existing, true);
  assert.deepEqual(calls.at(-1)[1].savedSession, {
    sessionId: "000001a2431a8119c7b05378",
    title: "fix the parser",
  });
});

const wire = JSON.parse(
  readFileSync(
    new URL(
      "../frontend/src/bridge/__fixtures__/product-view.fixture",
      import.meta.url,
    ),
    "utf8",
  ),
);
const decodedPage = decodeWorkbenchSnapshot(wire).taskPage;
const runView = (id) => ({
  ...structuredClone(decodedPage.task.runs[0]),
  id,
  submission: {
    presentationOrder: null,
    operationId: `op-${id}`,
    receivedAtUnixMs: null,
    anchorRunId: null,
    afterOutputCount: 0,
  },
  input: { kind: "text", text: `own message ${id}`, redacted: false },
});
const taskView = (ids, transcriptSegments) => ({
  ...structuredClone(decodedPage.task),
  id: "1",
  currentRunId: ids.at(-1) ?? null,
  activeOperation: null,
  runs: ids.map(runView),
  ...(transcriptSegments ? { transcriptSegments } : {}),
});
function contentProps(task, extra = {}) {
  return {
    task,
    runManifest: [],
    history: { available: false, loading: false, onLoad() {} },
    revision: "1",
    snapshotReceivedAt: 1,
    synchronized: true,
    requestingStop: false,
    composerHasDraft: false,
    retryAvailable: false,
    responseDisabled: false,
    fileChangesEnabled: false,
    outputsEnabled: false,
    webLink: () => undefined,
    onPrepareRetry() {},
    onPreviewFile() {},
    onReviewFileChanges() {},
    onRespond() {},
    renderPendingUi: () => null,
    ...extra,
  };
}
const ready = (messages, previousBefore = null) => ({
  state: "ready",
  total: "8",
  compactBoundary: "0",
  previousBefore,
  messages,
});
/** The reading order of everything the page shows, by reading id. */
const readingOrder = (container) =>
  [
    ...container.querySelectorAll(
      "[data-reading-id^='transcript:'], [data-run-id]",
    ),
  ].map(
    (node) =>
      node.getAttribute("data-reading-id") ??
      `run:${node.getAttribute("data-run-id")}`,
  );

test("a Task shows its saved session's other messages where they stand in the Conversation", async () => {
  const reads = [];
  const read = async (taskId, range, limit) => {
    reads.push([taskId, range, limit]);
    if (range.fromIndex === "0")
      return ready([
        message(0, "user", [block("imported question")]),
        message(1, "assistant", [
          block("imported **answer**"),
          block('{"command":"ls"}', { kind: "tool_use", name: "Bash" }),
        ]),
        message(2, "user", [
          block("a.txt", { kind: "tool_result" }),
          block("", { kind: "tool_result", isError: true }),
        ]),
      ]);
    return ready([message(6, "user", [block("asked in the CLI")])]);
  };
  const task = taskView(
    ["5"],
    [
      { beforeRunId: "5", fromIndex: "0", toIndex: "4" },
      { beforeRunId: null, fromIndex: "6", toIndex: null },
    ],
  );
  const { container } = render(
    withI18n(
      createElement(TaskContent, contentProps(task, { transcript: { read } })),
    ),
  );
  await waitFor(() => assert.ok(screen.getByText("asked in the CLI")));
  assert.ok(screen.getByText("imported question"));
  // Assistant text is rendered as the reply it was.
  assert.equal(
    container.querySelector(".transcript-assistant strong")?.textContent,
    "answer",
  );
  // A tool call and its results read as activity, closed until opened.
  assert.ok(screen.getByText("Called Bash"));
  assert.ok(screen.getByText("Tool result"));
  assert.ok(screen.getByText("Tool result (failed)"));
  assert.equal(
    container.querySelector("details.transcript-tool")?.hasAttribute("open"),
    false,
  );
  // Each stretch is asked for by its own range, newest page first.
  assert.deepEqual(
    reads.map(([taskId, range]) => [taskId, range]),
    [
      ["1", { fromIndex: "0", toIndex: "4", before: null }],
      ["1", { fromIndex: "6", toIndex: null, before: null }],
    ],
  );
  // What preceded the Run is above it, and the CLI's turn below.
  const own = screen.getByText("own message 5");
  const above = screen.getByText("imported question");
  const below = screen.getByText("asked in the CLI");
  assert.ok(
    above.compareDocumentPosition(own) & Node.DOCUMENT_POSITION_FOLLOWING,
  );
  assert.ok(
    own.compareDocumentPosition(below) & Node.DOCUMENT_POSITION_FOLLOWING,
  );
  assert.ok(readingOrder(container).includes("transcript:0"));
  // The page is not empty, so it does not say the Task is.
  assert.equal(
    container.querySelector(".ai-conversation-empty") === null,
    true,
  );
});

test("the CLI's turn is shown before the next Run's input, wherever the reading plan puts that input", async () => {
  // A later Run's input is shown at its submission anchor, inside the flow
  // of the Run it was sent after. The CLI's turn came before that input.
  const task = taskView(
    ["5", "6"],
    [
      { beforeRunId: "6", fromIndex: "2", toIndex: "4" },
      { beforeRunId: null, fromIndex: "6", toIndex: null },
    ],
  );
  task.runs[1].submission.anchorRunId = "5";
  render(
    withI18n(
      createElement(
        TaskContent,
        contentProps(task, {
          transcript: {
            read: async (_taskId, range) =>
              range.toIndex === null
                ? ready([])
                : ready([
                    message(2, "user", [block("asked in the CLI")]),
                    message(3, "assistant", [block("answered in the CLI")]),
                  ]),
          },
        }),
      ),
    ),
  );
  await waitFor(() => assert.ok(screen.getByText("answered in the CLI")));
  const follows = (first, second) =>
    Boolean(
      first.compareDocumentPosition(second) & Node.DOCUMENT_POSITION_FOLLOWING,
    );
  const firstInput = screen.getByText("own message 5");
  const cliAnswer = screen.getByText("answered in the CLI");
  const secondInput = screen.getByText("own message 6");
  assert.equal(follows(firstInput, cliAnswer), true);
  assert.equal(follows(cliAnswer, secondInput), true);
});

test("a Task with no Run shows the session it was opened on, or says it is empty", async () => {
  const head = [{ beforeRunId: null, fromIndex: "0", toIndex: null }];
  const filled = render(
    withI18n(
      createElement(
        TaskContent,
        contentProps(taskView([], head), {
          transcript: {
            read: async () =>
              ready([message(0, "user", [block("from Claude Code")])]),
          },
        }),
      ),
    ),
  );
  await waitFor(() => assert.ok(screen.getByText("from Claude Code")));
  assert.equal(
    filled.container.querySelector(".ai-conversation-empty") === null,
    true,
  );
  cleanup();

  // A new Task's session holds nothing yet: the page says what any empty
  // Task says, and only once the read has answered.
  const empty = render(
    withI18n(
      createElement(
        TaskContent,
        contentProps(taskView([], head), {
          transcript: { read: async () => ready([]) },
        }),
      ),
    ),
  );
  await waitFor(() =>
    assert.ok(empty.container.querySelector(".ai-conversation-empty")),
  );
  cleanup();

  // A stretch is shown before the input of the Run it precedes. While that
  // Run is among the earlier ones still to be loaded, it is not asked for.
  let asked = 0;
  render(
    withI18n(
      createElement(
        TaskContent,
        contentProps(
          taskView(["5"], [{ beforeRunId: "3", fromIndex: "0", toIndex: "2" }]),
          {
            history: { available: true, loading: false, onLoad() {} },
            transcript: {
              read: async () => {
                asked += 1;
                return ready([]);
              },
            },
          },
        ),
      ),
    ),
  );
  await new Promise((resolve) => setTimeout(resolve, 20));
  assert.equal(asked, 0);
});

test("earlier messages of a long stretch are loaded on request, and a failed read can be retried", async () => {
  const reads = [];
  let fail = true;
  const read = async (_taskId, range) => {
    reads.push(range.before);
    if (fail) return { state: "unavailable" };
    if (range.before === null)
      return ready([message(30, "user", [block("newest")])], "30");
    return ready([message(3, "user", [block("oldest")])]);
  };
  render(
    withI18n(
      createElement(
        TaskContent,
        contentProps(
          taskView([], [{ beforeRunId: null, fromIndex: "0", toIndex: null }]),
          { transcript: { read } },
        ),
      ),
    ),
  );
  await waitFor(() =>
    assert.ok(screen.getByText("These messages could not be loaded.")),
  );
  fail = false;
  fireEvent.click(screen.getByText("Retry"));
  await waitFor(() => assert.ok(screen.getByText("newest")));
  assert.equal(screen.queryByText("oldest") === null, true);
  fireEvent.click(screen.getByText("Show earlier messages"));
  await waitFor(() => assert.ok(screen.getByText("oldest")));
  // The earlier page is asked for from where the first one stopped, and
  // once the start is reached nothing more is offered.
  assert.deepEqual(reads, [null, null, "30"]);
  assert.equal(screen.queryByText("Show earlier messages") === null, true);
  const oldest = screen.getByText("oldest");
  const newest = screen.getByText("newest");
  assert.ok(
    oldest.compareDocumentPosition(newest) & Node.DOCUMENT_POSITION_FOLLOWING,
  );
});

function actionsProps(overrides = {}) {
  return {
    workspace: { id: "2", epoch: "1", name: "parser" },
    disabled: false,
    list: async () => ({ state: "ready", sessions: [], truncated: false }),
    importFrom: async () => ({ state: "cancelled" }),
    open: async () => null,
    ...overrides,
  };
}

test("a CLI conversation is picked from the project folder's list and opened as a Task", async () => {
  const opened = [];
  render(
    withI18n(
      createElement(
        SavedSessionActions,
        actionsProps({
          list: async (workspaceId, epoch) => {
            assert.deepEqual([workspaceId, epoch], ["2", "1"]);
            return {
              state: "ready",
              truncated: false,
              sessions: [
                {
                  sessionId: "c".repeat(24),
                  title: "fix the parser",
                  messageCount: 4,
                  modifiedAtUnixMs: 0,
                  taskId: null,
                },
                {
                  sessionId: "d".repeat(24),
                  title: "",
                  messageCount: 2,
                  modifiedAtUnixMs: 0,
                  taskId: "7",
                },
              ],
            };
          },
          open: async (session) => {
            opened.push(session.sessionId);
            return opened.length === 1
              ? "mutation.reason.saved_session_not_found"
              : null;
          },
        }),
      ),
    ),
  );
  fireEvent.click(screen.getByText("A CLI conversation"));
  await waitFor(() => assert.ok(screen.getByText("fix the parser")));
  assert.equal(
    document.querySelector(".saved-session-dialog[data-open]") !== null,
    true,
  );
  // A session without a title still has a row, and one a Task already
  // continues says so.
  assert.ok(screen.getByText("Untitled conversation"));
  assert.ok(screen.getByText("Already a task"));
  assert.ok(screen.getByText("4 messages"));

  // A refusal stays in the dialog, where the list is.
  fireEvent.click(screen.getByText("fix the parser"));
  await waitFor(() =>
    assert.ok(
      screen.getByText(
        "That conversation is no longer saved in this project folder. Refresh the list and choose again.",
      ),
    ),
  );
  assert.ok(screen.getByText("fix the parser"));
  fireEvent.click(screen.getByText("fix the parser"));
  // Opening the Task closes the dialog; the popup may outlive its exit
  // transition, so what is held is that it is no longer open.
  await waitFor(() =>
    assert.equal(
      document.querySelector(".saved-session-dialog[data-open]") === null,
      true,
    ),
  );
  assert.deepEqual(opened, ["c".repeat(24), "c".repeat(24)]);
});

test("without a project folder there is nothing to list and nowhere to import", () => {
  render(
    withI18n(
      createElement(SavedSessionActions, actionsProps({ workspace: null })),
    ),
  );
  assert.equal(
    screen.getByText("A CLI conversation").closest("button").disabled,
    true,
  );
  assert.equal(
    screen.getByText("Import a conversation").closest("button").disabled,
    true,
  );
  assert.ok(
    screen.getByText(
      "Choose a project folder first: conversations are saved per folder.",
    ),
  );
});

test("an imported conversation is opened as soon as the Host has saved it", async () => {
  const sources = [];
  const opened = [];
  let outcome = { state: "source_rejected" };
  render(
    withI18n(
      createElement(
        SavedSessionActions,
        actionsProps({
          importFrom: async (workspaceId, epoch, source) => {
            sources.push([workspaceId, epoch, source]);
            return outcome;
          },
          open: async (session) => {
            opened.push(session.sessionId);
            return null;
          },
        }),
      ),
    ),
  );
  const chooseCodex = async () => {
    fireEvent.click(screen.getByText("Import a conversation"));
    fireEvent.click(await screen.findByText("From Codex…"));
  };
  await chooseCodex();
  await waitFor(() =>
    assert.ok(
      screen.getByText(
        "That file does not hold a conversation from the chosen app, or it is too large to import.",
      ),
    ),
  );
  assert.deepEqual(opened, []);

  // Closing the file dialog is not a failure.
  outcome = { state: "cancelled" };
  await chooseCodex();
  await waitFor(() => assert.equal(sources.length, 2));
  await waitFor(() => assert.equal(screen.queryByRole("alert") === null, true));

  outcome = {
    state: "ready",
    session: {
      sessionId: "e".repeat(24),
      title: "imported",
      messageCount: 6,
      modifiedAtUnixMs: 0,
      taskId: null,
    },
  };
  await chooseCodex();
  await waitFor(() => assert.deepEqual(opened, ["e".repeat(24)]));
  assert.deepEqual(sources.at(-1), ["2", "1", "codex"]);
});
