import { productStateFixture } from "./test-support/product-view-fixture.mjs";
import assert from "node:assert/strict";
import test from "node:test";

import { decodeWireDraft } from "../frontend/src/contracts/drafts.ts";
import {
  newTaskDraftMoveDecision,
  newTaskDraftStorageId,
  unscopedNewTaskDraftId,
  persistedDraft,
  persistedNewTaskDraft,
  restoredDraft,
  restoredNewTaskDraft,
  remainingAttachmentFiles,
} from "../frontend/src/features/composer/drafts.ts";
import { composerDraftWithinLimits } from "../frontend/src/features/composer/slash.ts";
import {
  isRunInFlight,
  searchApp,
  boundedSearchQuery,
  taskDisplayState,
  pendingInputContinuation,
  orderedTasks,
} from "../frontend/src/stores/selectors.ts";

function run(id, text, assistant, outcome, toolContent = "", cause = null) {
  return {
    id,
    conversationCoverage: "included",
    editAdmitted: false,
    recovery: null,
    forgotten: false,
    contextCompacted: false,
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
            },
            environmentFault: null,
            modelError: null,
            executionLoss: null,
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
  assert.deepEqual(taskDisplayState(reviewing), taskDisplayState(working));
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
  assert.equal(searchApp(snapshot, "audit")[0].kind, "task");
  assert.deepEqual(searchApp(snapshot, "private"), []);
  assert.deepEqual(searchApp(snapshot, "tool-only"), []);
  assert.deepEqual(searchApp(snapshot, "new query"), []);
  snapshot.workspaces = [];
  assert.deepEqual(searchApp(snapshot, "audit"), []);
  snapshot.taskIndex[0].archived = true;
  assert.deepEqual(searchApp(snapshot, "audit"), []);
  snapshot.searchIndex.stale = true;
  assert.deepEqual(searchApp(snapshot, "audit"), []);
});

test("Composer drafts keep their text in the Host's shape and leave attachments to be chosen again", () => {
  const roundTrip = (draft) => restoredDraft(persistedDraft(draft));
  assert.deepEqual(
    persistedDraft({ kind: "text", quotes: [], text: "Follow up" }),
    {
      kind: "text",
      quotes: [],
      text: "Follow up",
      attachmentsReloadRequired: false,
    },
  );
  // An oversized draft stays editable across reloads up to the Host's limit.
  const largeDraft = {
    kind: "text",
    quotes: [],
    text: "界\n".repeat(100 * 1024),
  };
  assert.equal(composerDraftWithinLimits(largeDraft), false);
  assert.deepEqual(roundTrip(largeDraft), largeDraft);
  // Past it, it is kept in memory only.
  assert.equal(
    persistedDraft({
      kind: "text",
      quotes: [],
      text: "x".repeat(512 * 1024 + 1),
    }),
    null,
  );
  const media = persistedDraft({
    kind: "multimodal",
    quotes: [],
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
  assert.doesNotMatch(JSON.stringify(media), /secret-name|aaaaaaaa/);
  assert.deepEqual(restoredDraft(media), {
    kind: "text",
    quotes: [],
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
  const mediaSkill = persistedDraft({
    kind: "multimodal",
    quotes: [],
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
  assert.doesNotMatch(JSON.stringify(mediaSkill), /secret-sales|bbbbbbbb/);
  assert.deepEqual(restoredDraft(mediaSkill), {
    kind: "skill",
    ...selection,
    argumentValues: ["Summarize by month"],
    quotes: [],
    attachmentsReloadRequired: true,
  });
  assert.equal(remainingAttachmentFiles(restoredDraft(mediaSkill), "8"), 8);
});

test("a draft's quotes are kept with it, also when nothing else is", () => {
  const quotes = [
    { source: "assistant", text: "1. open it\n2. read it" },
    { source: "inbox", text: "Ana" },
  ];
  const draft = { kind: "text", text: "", quotes };
  const wire = persistedDraft(draft);
  assert.deepEqual(wire, {
    kind: "text",
    text: "",
    quotes,
    attachmentsReloadRequired: false,
  });
  assert.deepEqual(restoredDraft(wire), draft);
  assert.deepEqual(
    persistedNewTaskDraft({
      directory: { kind: "project_default" },
      content: draft,
    }).draft.quotes,
    quotes,
  );
  for (const invalid of [
    Array(9).fill(quotes[0]),
    [{ source: "tool", text: "a" }],
    [{ source: "user", text: "" }],
    null,
  ])
    assert.throws(() => decodeWireDraft({ ...wire, quotes: invalid }, "$"));
  assert.deepEqual(decodeWireDraft(wire, "$"), wire);
});

test("Skill drafts persist identity, revision, and positional values together", () => {
  const draft = {
    kind: "skill",
    quotes: [],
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
  assert.deepEqual(restoredDraft(persistedDraft(draft)), draft);
  // Values past the run budget are still kept for editing.
  const overRunBudget = {
    ...draft,
    argumentNames: [],
    argumentValues: Array.from({ length: 2 }, () => "界".repeat(12 * 1024)),
    maxValues: 2,
  };
  assert.equal(composerDraftWithinLimits(overRunBudget), false);
  assert.deepEqual(restoredDraft(persistedDraft(overRunBudget)), overRunBudget);
  // Past the draft budget they are not.
  assert.equal(
    persistedDraft({
      ...draft,
      argumentNames: [],
      argumentValues: Array.from({ length: 4 }, () => "界".repeat(16 * 1024)),
      maxValues: 4,
    }),
    null,
  );
  // A selection rebuilt from an earlier message may lack its logical key; it
  // is kept as such, to be chosen again.
  const { skillPolicyKey, ...unconfirmed } = draft;
  assert.equal(persistedDraft(unconfirmed).skillPolicyKey, null);
  assert.deepEqual(restoredDraft(persistedDraft(unconfirmed)), unconfirmed);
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
      { kind: "text", quotes: [], text: "" },
      { kind: "text", quotes: [], text: "Alpha draft" },
    ),
    "preserve_target",
  );
  assert.equal(
    newTaskDraftMoveDecision(
      { kind: "text", quotes: [], text: "Current draft" },
      { kind: "text", quotes: [], text: "" },
    ),
    "move",
  );
  assert.equal(
    newTaskDraftMoveDecision(
      { kind: "text", quotes: [], text: "Current draft" },
      { kind: "text", quotes: [], text: "Alpha draft" },
    ),
    "preserve_both",
  );
  // The note that files are to be chosen again is a draft of its own (#696).
  const note = {
    kind: "text",
    quotes: [],
    text: "",
    attachmentsReloadRequired: true,
  };
  const empty = { kind: "text", quotes: [], text: "" };
  assert.equal(newTaskDraftMoveDecision(note, empty), "move");
  assert.equal(newTaskDraftMoveDecision(empty, note), "preserve_target");
  assert.equal(
    newTaskDraftMoveDecision(
      { kind: "text", quotes: [], text: "Current draft" },
      note,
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

test("project draft records retain an explicit directory with empty content", () => {
  const empty = { kind: "text", quotes: [], text: "" };
  // Nothing to keep: the Host removes the slot.
  assert.equal(
    persistedNewTaskDraft({
      directory: { kind: "project_default" },
      content: empty,
    }),
    null,
  );
  const explicit = persistedNewTaskDraft({
    directory: { kind: "explicit", workspaceId: "9" },
    content: empty,
  });
  assert.deepEqual(explicit, {
    directory: { kind: "explicit", workspaceId: "9" },
    draft: {
      kind: "text",
      quotes: [],
      text: "",
      attachmentsReloadRequired: false,
    },
    originalMessage: null,
  });
  assert.deepEqual(restoredNewTaskDraft(explicit), {
    directory: { kind: "explicit", workspaceId: "9" },
    content: empty,
  });
  assert.deepEqual(restoredNewTaskDraft(null), {
    directory: { kind: "project_default" },
    content: empty,
  });
  assert.equal(
    newTaskDraftMoveDecision(empty, empty, true, true),
    "preserve_both",
  );
  // Files to be chosen again are something to keep, in either directory.
  const note = { ...empty, attachmentsReloadRequired: true };
  for (const directory of [
    { kind: "project_default" },
    { kind: "explicit", workspaceId: "9" },
  ]) {
    const kept = persistedNewTaskDraft({ directory, content: note });
    assert.deepEqual(kept, { directory, draft: note, originalMessage: null });
    assert.deepEqual(restoredNewTaskDraft(kept), { directory, content: note });
  }
  // A handoff's slot keeps the quoted message with its text.
  const quoted = persistedNewTaskDraft({
    directory: { kind: "project_default" },
    content: { kind: "text", quotes: [], text: "Continue #T-1" },
    originalMessage: { text: "hi", included: true },
  });
  assert.deepEqual(restoredNewTaskDraft(quoted).originalMessage, {
    text: "hi",
    included: true,
  });
});
