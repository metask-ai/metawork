import { productStateFixture } from "./test-support/product-view-fixture.mjs";
import assert from "node:assert/strict";
import test from "node:test";

import {
  attentionStatus,
  createFeedbackState,
  observeFeedback,
  quietStatus,
  selectCommandBarFeedback,
  statusVisibleInCommandBar,
} from "../frontend/src/app/command-bar-status.ts";

import {
  clearNewTaskDraft,
  clearTaskDraft,
  newTaskDraftMoveDecision,
  newTaskDraftStorageId,
  unscopedNewTaskDraftId,
  prepareRetryDraft,
  pruneTaskDrafts,
  readNewTaskDraft,
  readNewTaskDraftRecord,
  writeNewTaskDraftRecord,
  readTaskDraft,
  remainingAttachmentFiles,
  writeNewTaskDraft,
  writeTaskDraft,
} from "../frontend/src/features/composer/drafts.ts";
import { composerDraftWithinLimits } from "../frontend/src/features/composer/slash.ts";
import {
  isRunInFlight,
  searchWorkbench,
  boundedSearchQuery,
  taskDisplayState,
  pendingInputContinuation,
  orderedTasks,
} from "../frontend/src/workbench/selectors.ts";

function run(id, text, assistant, outcome, toolContent = "", cause = null) {
  return {
    id,
    conversationCoverage: "included",
    editAdmitted: false,
    phase:
      outcome === null
        ? "running"
        : outcome === "dependency_contract_failure"
          ? "failed"
          : outcome,
    execution: {
      generation: "1",
      protocol: "anthropic_messages",
      model: "fixture-model",
    },
    input: { kind: "text", text, redacted: false },
    additionalInputs: [],
    output: {
      commentary: [],
      response: assistant,
      responseKind: assistant ? "final" : null,
      provisional: "",
      redacted: false,
      provisionalRedacted: false,
    },
    activity: outcome === null ? { kind: "waiting_model" } : null,
    terminal:
      outcome === null
        ? null
        : {
            outcome,
            cause,
            diagnosticDisposition: "absent",
            recordingIncomplete: false,
            feedback: {
              guidance: "none",
              reason: null,
              offerInputPreparation: false,
            },
            environmentFault: null,
            modelError: null,
          },
    usage: { input: "0", output: "0", cacheRead: "0", cacheCreation: "0" },
    tools: toolContent
      ? [
          {
            id: "tool",
            order: "1",
            name: "Read",
            input: "",
            progress: "",
            content: toolContent,
            state: "completed",
            isError: false,
            elapsedMs: "1",
            inputTruncated: false,
            progressTruncated: false,
            contentTruncated: false,
            redacted: false,
            fileRefs: [],
          },
        ]
      : [],
  };
}

function task(overrides) {
  return {
    id: "1",
    title: "Release audit",
    workspaceId: "1",
    lifecycle: "open",
    deletionStatus: "idle",
    continuationAvailable: true,
    archived: false,
    currentRunId: "0",
    currentRunPhase: null,
    recentOrder: "1",
    runs: [],
    compacts: [],
    pendingUi: null,
    uiHistory: [],
    ...overrides,
  };
}

test("continuation is a Task reservation without a fabricated active Run phase", () => {
  const source = run("9", "question", "answer", "completed");
  source.additionalInputs = [{ state: "continuing" }];
  const current = task({ currentRunId: source.id, runs: [source] });
  assert.equal(isRunInFlight(current), false);
  assert.equal(pendingInputContinuation(current), source);
  assert.deepEqual(taskDisplayState(current), {
    kind: "outcome",
    value: "completed",
  });
  source.additionalInputs[0].state = "transferred";
  assert.equal(pendingInputContinuation(current), null);
  assert.deepEqual(taskDisplayState(current), {
    kind: "outcome",
    value: "completed",
  });
});

test("Task list filters archives and orders every phase by recency", () => {
  const tasks = [
    task({ id: "recent-old", recentOrder: "9007199254740993" }),
    task({ id: "queued", currentRunPhase: "queued", recentOrder: "8" }),
    task({ id: "running", currentRunPhase: "running", recentOrder: "9" }),
    task({
      id: "attention-old",
      currentRunPhase: "waiting_ui",
      recentOrder: "10",
    }),
    task({
      id: "attention-new",
      currentRunPhase: "waiting_ui",
      recentOrder: "11",
    }),
    task({ id: "recent-new", recentOrder: "9007199254740994" }),
    task({ id: "archived", archived: true, recentOrder: "12" }),
  ];
  const ordered = orderedTasks(tasks);

  assert.deepEqual(
    ordered.map((item) => item.id),
    [
      "recent-new",
      "recent-old",
      "attention-new",
      "attention-old",
      "running",
      "queued",
    ],
  );
  assert.deepEqual(
    orderedTasks(tasks).map((item) => item.id),
    ordered.map((item) => item.id),
  );
});

test("Tasks with equal recency use numeric identity instead of input order", () => {
  const tasks = [
    task({ id: "9007199254740994", recentOrder: "8" }),
    task({ id: "12", recentOrder: "8", currentRunPhase: "running" }),
    task({ id: "2", recentOrder: "8" }),
  ];
  const expected = ["2", "12", "9007199254740994"];
  assert.deepEqual(
    orderedTasks(tasks).map((item) => item.id),
    expected,
  );
  assert.deepEqual(
    orderedTasks([...tasks].reverse()).map((item) => item.id),
    expected,
  );
});

test("automatic review is processing until the current request needs a user", () => {
  const reviewing = task({
    id: "reviewing",
    approvalMode: "auto_review",
    permissionReviewState: "reviewing",
    currentRunId: "9",
    currentRunPhase: "waiting_ui",
    recentOrder: "10",
  });
  const manual = task({ id: "manual", currentRunPhase: "waiting_ui" });
  const working = task({
    id: "working",
    currentRunPhase: "running",
    recentOrder: "11",
  });
  assert.deepEqual(taskDisplayState(reviewing), { kind: "permission_review" });
  assert.deepEqual(
    orderedTasks([reviewing, working, manual]).map((item) => item.id),
    ["working", "reviewing", "manual"],
  );
  reviewing.permissionReviewState = "needs_user";
  reviewing.recentOrder = "12";
  assert.deepEqual(taskDisplayState(reviewing), {
    kind: "phase",
    value: "waiting_ui",
  });
  assert.deepEqual(
    orderedTasks([working, reviewing]).map((item) => item.id),
    ["reviewing", "working"],
  );
});

test("Task display state preserves Run, lifecycle, archive, and outcome precedence", () => {
  assert.deepEqual(
    taskDisplayState(
      task({
        currentRunId: "9",
        currentRunPhase: "running",
        lifecycle: "closing",
        runs: [run("9", "", "", "failed")],
      }),
    ),
    { kind: "phase", value: "running" },
  );
  assert.deepEqual(
    taskDisplayState(
      task({ lifecycle: "closing", runs: [run("9", "", "", "failed")] }),
    ),
    { kind: "lifecycle", value: "closing" },
  );
  assert.deepEqual(
    taskDisplayState(
      task({ archived: true, runs: [run("9", "", "", "failed")] }),
    ),
    { kind: "archived" },
  );
  assert.deepEqual(
    taskDisplayState(task({ runs: [run("9", "", "", "failed")] })),
    {
      kind: "outcome",
      value: "failed",
    },
  );
  assert.deepEqual(taskDisplayState(task({})), { kind: "ready" });
});

test("manual Compact participates in Task action ordering without becoming a Run", () => {
  const compacting = task({
    activeOperation: { kind: "compact", id: "11" },
    compacts: [
      {
        operationId: "11",
        afterRunId: "9",
        conversationCoverage: "included",
        phase: "compacting",
        cause: null,
        beforeContextTokens: "0",
        afterContextTokens: "0",
        usage: {
          input: "0",
          output: "0",
          cacheRead: "0",
          cacheCreation: "0",
        },
      },
    ],
  });
  assert.equal(isRunInFlight(compacting), false);
  assert.deepEqual(taskDisplayState(compacting), {
    kind: "compact_phase",
    value: "compacting",
  });
  assert.deepEqual(orderedTasks([compacting]), [compacting]);
});

test("Conversation recovery remains visible as Task work without becoming a Run", () => {
  const restoring = task({
    continuationAvailable: false,
    continuationUnavailableReason: "session_recovery_in_progress",
    continuationRecoveryAvailable: false,
    activeOperation: { kind: "restore", id: "12" },
  });
  assert.equal(isRunInFlight(restoring), false);
  assert.deepEqual(taskDisplayState(restoring), { kind: "recovery" });
  assert.deepEqual(orderedTasks([restoring]), [restoring]);
});

test("a new Task draft is not mistaken for an in-flight Run", () => {
  assert.equal(isRunInFlight(null), false);
  assert.equal(isRunInFlight(task({ currentRunPhase: null })), false);
  assert.equal(isRunInFlight(task({ currentRunPhase: "queued" })), true);
});

test("global attention keeps connection and account context while business failures remain local", () => {
  const workspace = attentionStatus("workspace.selection_failed", {
    scope: "workspace",
    workspaceId: "ws-1",
  });
  const taskFailure = attentionStatus("task.archive_failed", {
    scope: "task",
    taskId: "task-a",
  });
  assert.equal(statusVisibleInCommandBar(workspace), false);
  assert.equal(statusVisibleInCommandBar(taskFailure), false);
  assert.equal(
    statusVisibleInCommandBar(
      quietStatus("connection.connected", { scope: "connection" }),
    ),
    false,
  );
  let state = observeFeedback(
    createFeedbackState(),
    "task-archive:task-a",
    "result",
    { ...taskFailure, local: true },
  );
  state = observeFeedback(
    state,
    "account:operation",
    "result",
    attentionStatus("account.command_failed", { scope: "account" }),
  );
  state = observeFeedback(
    state,
    "connection",
    "condition",
    attentionStatus("connection.refresh_failed", { scope: "connection" }),
  );
  assert.deepEqual(
    selectCommandBarFeedback(state).map((entry) => entry.key),
    ["connection", "account:operation"],
  );
  state = observeFeedback(state, "connection", "condition", null);
  assert.deepEqual(
    selectCommandBarFeedback(state).map((entry) => entry.key),
    ["account:operation"],
  );
  assert.equal(state.entries["task-archive:task-a"].id, "task.archive_failed");
});

test("global search consumes only the current Host page and drops stale queries", () => {
  const snapshot = productStateFixture({
    tasks: [
      task({
        runs: [
          run(
            "9",
            "private full input",
            "private full output",
            "completed",
            "tool-only",
          ),
        ],
      }),
    ],
    workspaces: [
      {
        id: "1",
        kind: "manual",
        displayName: "alpha",
        canonicalRoot: "/repo/alpha",
      },
    ],
  });
  snapshot.scope = {
    ...snapshot.scope,
    search: true,
    searchQuery: "audit",
    searchCursor: null,
  };
  snapshot.searchIndex = {
    stale: false,
    results: [
      { taskId: "1", runId: null, part: "0", kind: "task", detail: "Audit" },
    ],
    nextCursor: null,
  };
  assert.equal(searchWorkbench(snapshot, "audit")[0].kind, "task");
  assert.deepEqual(searchWorkbench(snapshot, "private"), []);
  assert.deepEqual(searchWorkbench(snapshot, "tool-only"), []);
  assert.deepEqual(searchWorkbench(snapshot, "new query"), []);
  snapshot.workspaces = [];
  assert.deepEqual(searchWorkbench(snapshot, "audit"), []);
  snapshot.taskIndex[0].archived = true;
  assert.equal(searchWorkbench(snapshot, "audit")[0].archived, true);
  snapshot.searchIndex.stale = true;
  assert.deepEqual(searchWorkbench(snapshot, "audit"), []);
});

test("Composer drafts survive a WebView reload scope and fail safely when storage is unavailable", () => {
  const values = new Map();
  globalThis.window = {
    sessionStorage: {
      get length() {
        return values.size;
      },
      key: (index) => [...values.keys()][index] ?? null,
      getItem: (key) => values.get(key) ?? null,
      setItem: (key, value) => values.set(key, value),
      removeItem: (key) => values.delete(key),
    },
  };
  values.set("metawork.task-draft.legacy", "Preserve this existing draft");
  assert.deepEqual(readTaskDraft("legacy"), {
    kind: "text",
    text: "Preserve this existing draft",
  });
  writeTaskDraft("legacy", {
    kind: "text",
    text: "Preserve this existing draft",
  });
  assert.equal(values.has("metawork.task-draft.legacy"), false);
  assert.match(values.get("metawork.task-draft.v1.legacy"), /^\{/);
  writeTaskDraft("7", {
    kind: "text",
    text: "Follow up after this run",
  });
  writeTaskDraft("8", { kind: "text", text: "Stale draft" });
  const largeDraft = { kind: "text", text: "界\n".repeat(100 * 1024) };
  assert.equal(composerDraftWithinLimits(largeDraft), false);
  writeTaskDraft("7", largeDraft);
  assert.deepEqual(readTaskDraft("7"), largeDraft);
  writeNewTaskDraft("large", largeDraft);
  assert.deepEqual(readNewTaskDraft("large"), largeDraft);
  clearNewTaskDraft("large");
  writeTaskDraft("7", { kind: "text", text: "Follow up after this run" });
  writeTaskDraft("media", {
    kind: "multimodal",
    text: "Keep only this text",
    attachments: [
      {
        token: "a".repeat(48),
        kind: "image",
        format: "png",
        displayName: "secret-name.png",
        sizeBytes: "128",
      },
    ],
  });
  const persistedMedia = values.get("metawork.task-draft.v1.media");
  assert.doesNotMatch(persistedMedia, /secret-name|aaaaaaaa/);
  assert.deepEqual(readTaskDraft("media"), {
    kind: "text",
    text: "Keep only this text",
    attachmentsReloadRequired: true,
  });
  // A selected Skill outlives the reload as its Skill draft, its files to be
  // chosen again.
  const selection = {
    skillId: "builtin.xlsx",
    skillPolicyKey: "xlsx",
    invocationName: "xlsx",
    displayName: "Excel",
    catalogRevision: "17",
    selectionRevision: "3",
    argumentNames: [],
    maxValues: 64,
  };
  writeTaskDraft("media-skill", {
    kind: "multimodal",
    text: "Summarize by month",
    attachments: [
      {
        token: "b".repeat(48),
        kind: "file",
        displayName: "secret-sales.xlsx",
        sizeBytes: "128",
      },
    ],
    skill: selection,
  });
  assert.doesNotMatch(
    values.get("metawork.task-draft.v1.media-skill"),
    /secret-sales|bbbbbbbb/,
  );
  assert.deepEqual(readTaskDraft("media-skill"), {
    kind: "skill",
    ...selection,
    argumentValues: ["Summarize by month"],
    attachmentsReloadRequired: true,
  });
  assert.equal(remainingAttachmentFiles(readTaskDraft("media-skill"), "8"), 8);
  writeNewTaskDraft(unscopedNewTaskDraftId, {
    kind: "text",
    text: "First instruction",
  });
  writeNewTaskDraft("/repo/alpha", { kind: "text", text: "Alpha draft" });
  writeNewTaskDraft("/repo/beta", { kind: "text", text: "Beta draft" });
  assert.deepEqual(readTaskDraft("7"), {
    kind: "text",
    text: "Follow up after this run",
  });
  pruneTaskDrafts(new Set(["7"]));
  assert.deepEqual(readTaskDraft("7"), {
    kind: "text",
    text: "Follow up after this run",
  });
  assert.deepEqual(readTaskDraft("8"), { kind: "text", text: "" });
  assert.deepEqual(readNewTaskDraft(unscopedNewTaskDraftId), {
    kind: "text",
    text: "First instruction",
  });
  assert.deepEqual(readNewTaskDraft("/repo/alpha"), {
    kind: "text",
    text: "Alpha draft",
  });
  assert.deepEqual(readNewTaskDraft("/repo/beta"), {
    kind: "text",
    text: "Beta draft",
  });
  clearTaskDraft("7");
  clearNewTaskDraft(unscopedNewTaskDraftId);
  clearNewTaskDraft("/repo/alpha");
  clearNewTaskDraft("/repo/beta");
  assert.deepEqual(readTaskDraft("7"), { kind: "text", text: "" });
  assert.deepEqual(readNewTaskDraft(unscopedNewTaskDraftId), {
    kind: "text",
    text: "",
  });

  Object.defineProperty(globalThis.window, "sessionStorage", {
    get() {
      throw new Error("storage disabled");
    },
  });
  assert.doesNotThrow(() =>
    writeTaskDraft("7", { kind: "text", text: "still typeable" }),
  );
  assert.doesNotThrow(() =>
    writeNewTaskDraft(unscopedNewTaskDraftId, {
      kind: "text",
      text: "still typeable",
    }),
  );
  assert.deepEqual(readTaskDraft("7"), { kind: "text", text: "" });
  assert.deepEqual(readNewTaskDraft(unscopedNewTaskDraftId), {
    kind: "text",
    text: "",
  });
  delete globalThis.window;
});

test("Skill drafts persist identity, revision, and positional values together", () => {
  const values = new Map();
  globalThis.window = {
    sessionStorage: {
      get length() {
        return values.size;
      },
      key: (index) => [...values.keys()][index] ?? null,
      getItem: (key) => values.get(key) ?? null,
      setItem: (key, value) => values.set(key, value),
      removeItem: (key) => values.delete(key),
    },
  };
  const draft = {
    kind: "skill",
    skillId: "builtin.review",
    skillPolicyKey: "review",
    invocationName: "review",
    displayName: "Review",
    catalogRevision: "17",
    selectionRevision: "3",
    argumentNames: ["target"],
    argumentValues: ["src/main.zig"],
    maxValues: 1,
  };
  writeTaskDraft("7", draft);
  assert.deepEqual(readTaskDraft("7"), draft);

  values.set(
    "metawork.task-draft.v1.7",
    JSON.stringify({ ...draft, argumentValues: ["one", "two"] }),
  );
  assert.deepEqual(readTaskDraft("7"), {
    ...draft,
    argumentValues: ["one", "two"],
  });
  assert.equal(composerDraftWithinLimits(readTaskDraft("7")), false);
  const { skillPolicyKey, ...legacy } = draft;
  values.set("metawork.task-draft.v1.7", JSON.stringify(legacy));
  assert.deepEqual(readTaskDraft("7"), legacy);
  values.set(
    "metawork.task-draft.v1.7",
    JSON.stringify({ ...draft, unexpected: true }),
  );
  assert.deepEqual(readTaskDraft("7"), { kind: "text", text: "" });
  const overRunBudget = {
    ...draft,
    argumentNames: [],
    argumentValues: Array.from({ length: 2 }, () => "界".repeat(12 * 1024)),
    maxValues: 2,
  };
  assert.equal(composerDraftWithinLimits(overRunBudget), false);
  writeTaskDraft("7", overRunBudget);
  assert.deepEqual(readTaskDraft("7"), overRunBudget);
  writeTaskDraft("7", {
    ...draft,
    argumentNames: [],
    argumentValues: Array.from({ length: 4 }, () => "界".repeat(16 * 1024)),
    maxValues: 4,
  });
  assert.deepEqual(readTaskDraft("7"), overRunBudget);
  values.set(
    "metawork.task-draft.v1.7",
    JSON.stringify({
      kind: "text",
      text: "x".repeat(8 * 1024 * 1024 + 1),
    }),
  );
  assert.deepEqual(readTaskDraft("7"), { kind: "text", text: "" });
  delete globalThis.window;
});

test("preparing a retry never overwrites an existing Composer draft", () => {
  assert.deepEqual(
    prepareRetryDraft({ kind: "text", text: "" }, "Run the release checks"),
    {
      draft: { kind: "text", text: "Run the release checks" },
      kind: "prepared",
    },
  );
  assert.deepEqual(
    prepareRetryDraft(
      { kind: "text", text: "Current draft" },
      "Old instruction",
    ),
    {
      draft: { kind: "text", text: "Current draft" },
      kind: "preserved",
    },
  );
  assert.deepEqual(
    prepareRetryDraft({ kind: "text", text: "" }, "x".repeat(256 * 1024 + 1)),
    {
      draft: { kind: "text", text: "" },
      kind: "too_long",
    },
  );
});

test("New task draft identities are isolated by Workspace", () => {
  assert.equal(newTaskDraftStorageId(true, null), unscopedNewTaskDraftId);
  assert.equal(newTaskDraftStorageId(true, "/repo/alpha"), "/repo/alpha");
  assert.equal(newTaskDraftStorageId(true, "/repo/beta"), "/repo/beta");
  assert.equal(newTaskDraftStorageId(false, "/repo/alpha"), null);
});

test("New task draft migration never overwrites an existing Workspace draft", () => {
  assert.equal(
    newTaskDraftMoveDecision(
      { kind: "text", text: "" },
      { kind: "text", text: "Alpha draft" },
    ),
    "preserve_target",
  );
  assert.equal(
    newTaskDraftMoveDecision(
      { kind: "text", text: "Current draft" },
      { kind: "text", text: "" },
    ),
    "move",
  );
  assert.equal(
    newTaskDraftMoveDecision(
      { kind: "text", text: "Current draft" },
      { kind: "text", text: "Alpha draft" },
    ),
    "preserve_both",
  );
});

test("search query byte bound preserves Unicode codepoints", () => {
  const query = boundedSearchQuery("界😀".repeat(100));
  assert.ok(Buffer.byteLength(query) <= 256);
  assert.equal(Buffer.from(query).toString("utf8"), query);
  assert.equal(boundedSearchQuery("x".repeat(300)).length, 256);
});

test("project draft records retain an explicit directory with empty content and ignore retired storage", () => {
  const values = new Map();
  globalThis.window = {
    sessionStorage: {
      getItem: (key) => values.get(key) ?? null,
      setItem: (key, value) => values.set(key, value),
      removeItem: (key) => values.delete(key),
    },
  };
  try {
    values.set(
      "metawork.new-task-draft.v1.1",
      JSON.stringify({ kind: "text", text: "Old directory slot" }),
    );
    assert.equal(readNewTaskDraft("1").text, "");
    writeNewTaskDraftRecord("1", {
      directory: { kind: "explicit", workspaceId: "9" },
      content: { kind: "text", text: "" },
    });
    assert.deepEqual(readNewTaskDraftRecord("1").directory, {
      kind: "explicit",
      workspaceId: "9",
    });
    writeNewTaskDraft("1", {
      kind: "text",
      text: "Keep project 1 in directory 9",
    });
    assert.equal(readNewTaskDraft("1").text, "Keep project 1 in directory 9");
    clearNewTaskDraft("1");
    assert.deepEqual(readNewTaskDraftRecord("1"), {
      directory: { kind: "explicit", workspaceId: "9" },
      content: { kind: "text", text: "" },
    });
    assert.equal(
      newTaskDraftMoveDecision(
        { kind: "text", text: "" },
        { kind: "text", text: "" },
        true,
        true,
      ),
      "preserve_both",
    );
    const persisted = JSON.parse(
      values.get("metawork.new-task-project-draft.v1.1"),
    );
    assert.equal(Object.hasOwn(persisted, "projectId"), false);
  } finally {
    delete globalThis.window;
  }
});
