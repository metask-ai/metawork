import assert from "node:assert/strict";
import test from "node:test";

import {
  firstInsertableQueuedMessage,
  insertUnavailable,
  interruptUnavailable,
  localSubmissionQueued,
  queuedMessageEdit,
  queuedMessages,
  queuedMessageSummary,
  sendingSummary,
} from "../frontend/src/features/composer/message-queue.ts";
import { submitDelivery } from "../frontend/src/features/composer/useComposerKeyboard.ts";
import { deriveTaskReadingPlan } from "../frontend/src/features/tasks/assistant-output.ts";
import { withToolSummary } from "./test-support/run-tools-fixture.mjs";

const queue = (overrides = {}) => ({
  phase: "queued",
  insertBlocker: null,
  insertNotice: null,
  ...overrides,
});

function record(operationId, input, overrides = {}) {
  return {
    submission: {
      operationId,
      receivedAtUnixMs: "1792390000000",
      anchorRunId: "7",
      afterOutputCount: 0,
      presentationOrder: "3",
    },
    input,
    state: "waiting",
    reason: null,
    queue: queue(),
    ...overrides,
  };
}

const text = (value, redacted = false) => ({
  kind: "text",
  text: value,
  redacted,
});

function task(inputSubmissions, runs = []) {
  return { id: "3", inputSubmissions, runs };
}

const draftOf = (message) =>
  message.input.redacted
    ? null
    : message.input.kind === "text"
      ? { kind: "text", quotes: [], text: message.input.text }
      : { kind: "text", quotes: [], text: "", attachmentsReloadRequired: true };

test("the queue is the Task's waiting messages that are still queued, in its order", () => {
  const failed = record("failed", text("no"), {
    state: "failed",
    reason: "admission_failed",
    queue: null,
  });
  const edited = record("edited", text("rewind"), { queue: null });
  const messages = queuedMessages(
    task([record("a", text("first")), failed, edited, record("b", text("2"))]),
  );
  assert.deepEqual(
    messages.map((message) => message.submission.operationId),
    ["a", "b"],
  );
  assert.deepEqual(queuedMessages(undefined), []);
});

test("a queued message can go in place of the Run unless that Run is ending or gone", () => {
  const unavailable = (insertBlocker, historyUnconfirmed = false) =>
    interruptUnavailable(
      record("a", text("x"), { queue: queue({ insertBlocker }) }),
      historyUnconfirmed,
    );
  // What keeps it out of the Run does not keep it from the next one.
  for (const blocker of [
    null,
    "unsupported_input",
    "skill_run",
    "capacity_reached",
  ]) {
    assert.equal(unavailable(blocker), null);
    // It could not go before that is known: the Run is not stopped for nothing.
    assert.equal(
      unavailable(blocker, true),
      "queue.interrupt_history_unconfirmed",
    );
  }
  for (const blocker of [
    "not_waiting",
    "rewind",
    "no_run",
    "run_finishing",
    "run_stopping",
  ])
    for (const unconfirmed of [false, true])
      assert.equal(
        unavailable(blocker, unconfirmed),
        `queue.insert_blocker.${blocker}`,
      );
});

test("a queue row says what the message carries and why it cannot be inserted", () => {
  const multimodal = record("m", {
    kind: "multimodal",
    text: "look",
    attachments: [{}, {}],
    skill: { displayName: "Review" },
    redacted: false,
  });
  assert.deepEqual(queuedMessageSummary(multimodal), {
    text: "look",
    attachments: 2,
    quotes: 0,
    skill: "Review",
  });
  assert.deepEqual(
    queuedMessageSummary(
      record("q", {
        kind: "text",
        quotes: [
          { source: "assistant", text: "one" },
          { source: "user", text: "two" },
        ],
        text: "why?",
        redacted: false,
      }),
    ),
    { text: "why?", attachments: 0, quotes: 2, skill: null },
  );
  assert.equal(insertUnavailable(record("a", text("x"))), null);
  assert.equal(
    insertUnavailable(
      record("a", text("x"), { queue: queue({ insertBlocker: "skill_run" }) }),
    ),
    "queue.insert_blocker.skill_run",
  );
  // A message already being inserted offers no insert of its own.
  assert.equal(
    insertUnavailable(
      record("a", text("x"), {
        queue: queue({ phase: "inserting", insertBlocker: "no_run" }),
      }),
    ),
    null,
  );
  // FIFO shortcut target skips messages that are already inserting, starting, or blocked.
  const inserting = record("a", text("x"), {
    queue: queue({ phase: "inserting" }),
  });
  const blocked = record("b", text("y"), {
    queue: queue({ insertBlocker: "unsupported_input" }),
  });
  const readyFirst = record("c", text("z"));
  const readySecond = record("d", text("w"));
  assert.equal(
    firstInsertableQueuedMessage([inserting, blocked, readyFirst, readySecond]),
    readyFirst,
  );
  assert.equal(
    firstInsertableQueuedMessage([
      inserting,
      blocked,
      record("s", text("starting"), { queue: queue({ phase: "starting" }) }),
    ]),
    null,
  );
});

test("editing takes a message back only into an empty composer, never merged with a draft", () => {
  const message = record("a", text("queued"));
  assert.deepEqual(
    queuedMessageEdit(message, { kind: "text", quotes: [], text: "" }, draftOf),
    { draft: { kind: "text", quotes: [], text: "queued" } },
  );
  // Whitespace is no content of the user's.
  assert.deepEqual(
    queuedMessageEdit(
      message,
      { kind: "text", quotes: [], text: "  \n" },
      draftOf,
    ),
    { draft: { kind: "text", quotes: [], text: "queued" } },
  );
  // An attachment message comes back whole into an empty composer.
  const attached = record("m", {
    kind: "multimodal",
    text: "look",
    attachments: [{}],
    redacted: false,
  });
  assert.deepEqual(
    queuedMessageEdit(
      attached,
      { kind: "text", quotes: [], text: "" },
      draftOf,
    ),
    {
      draft: {
        kind: "text",
        quotes: [],
        text: "",
        attachmentsReloadRequired: true,
      },
    },
  );
  // The empty text that message leaves still says its files are to be chosen
  // again: taking back another one would drop that (#696).
  const fileOnly = record("f", {
    kind: "multimodal",
    text: null,
    attachments: [{}],
    redacted: false,
  });
  const taken = queuedMessageEdit(
    fileOnly,
    { kind: "text", quotes: [], text: "" },
    draftOf,
  );
  assert.deepEqual(taken.draft, {
    kind: "text",
    quotes: [],
    text: "",
    attachmentsReloadRequired: true,
  });
  for (const next of [message, fileOnly])
    assert.deepEqual(queuedMessageEdit(next, taken.draft, draftOf), {
      blocked: "queue.edit_blocked.draft",
    });
  // Anything the user is writing stays as it is: text is not merged either.
  for (const draft of [
    { kind: "text", quotes: [], text: "typing" },
    { kind: "multimodal", quotes: [], text: "", attachments: [{}] },
    { kind: "multimodal", quotes: [], text: "note", attachments: [] },
    {
      kind: "skill",
      quotes: [],
      skillId: "review",
      argumentNames: [],
      argumentValues: [],
      maxValues: 0,
    },
  ])
    assert.deepEqual(queuedMessageEdit(message, draft, draftOf), {
      blocked: "queue.edit_blocked.draft",
    });
  assert.deepEqual(
    queuedMessageEdit(
      record("a", text("hidden", true)),
      { kind: "text", quotes: [], text: "" },
      draftOf,
    ),
    { blocked: "queue.edit_blocked.redacted" },
  );
  assert.deepEqual(
    queuedMessageEdit(
      record("a", text("x"), { queue: queue({ phase: "starting" }) }),
      { kind: "text", quotes: [], text: "" },
      draftOf,
    ),
    { blocked: "queue.edit_blocked.starting" },
  );
});

test("a queued message a Stop ended leaves the queue and stays in the conversation as stopped", () => {
  const stopped = record("stopped", text("later"), {
    state: "cancelled",
    reason: null,
    queue: null,
    retryAvailable: true,
  });
  const waiting = record("waiting", text("next"));
  const value = task([stopped, waiting]);
  // The queue holds only what will still run; nothing goes to the draft.
  assert.deepEqual(
    queuedMessages(value).map((message) => message.submission.operationId),
    ["waiting"],
  );
  const identities = JSON.stringify(deriveTaskReadingPlan(value));
  assert.ok(identities.includes("submission:stopped"));
  assert.ok(!identities.includes("submission:waiting"));
});

test("Enter queues and Ctrl+Enter (or Cmd+Enter on macOS) inserts", () => {
  const key = (overrides) => ({
    key: "Enter",
    shiftKey: false,
    altKey: false,
    metaKey: false,
    ctrlKey: false,
    ...overrides,
  });
  assert.equal(submitDelivery(key({}), "windows"), "next_run");
  assert.equal(
    submitDelivery(key({ ctrlKey: true }), "windows"),
    "current_run",
  );
  assert.equal(submitDelivery(key({ ctrlKey: true }), "linux"), "current_run");
  assert.equal(submitDelivery(key({ metaKey: true }), "windows"), null);
  assert.equal(submitDelivery(key({ metaKey: true }), "macos"), "current_run");
  assert.equal(submitDelivery(key({ ctrlKey: true }), "macos"), "current_run");
  assert.equal(
    submitDelivery(key({ metaKey: true, ctrlKey: true }), "macos"),
    null,
  );
  assert.equal(submitDelivery(key({ shiftKey: true }), "windows"), null);
  assert.equal(submitDelivery(key({ key: "a" }), "windows"), null);
});

test("a queued message is not in the conversation; a failed one is", () => {
  const run = withToolSummary({
    id: "7",
    submission: null,
    phase: "completed",
    terminal: { outcome: "completed" },
    activity: null,
    tools: [],
    outputs: [],
    additionalInputs: [],
    input: text("root"),
    output: {
      commentary: [],
      response: "done",
      responseKind: "final",
      provisional: "",
      redacted: false,
      provisionalRedacted: false,
    },
  });
  const plan = deriveTaskReadingPlan({
    runs: [run],
    inputSubmissions: [
      record("queued", text("later")),
      record("failed", text("no"), {
        state: "failed",
        reason: "previous_run_ended",
        queue: null,
      }),
    ],
  });
  const identities = JSON.stringify(plan);
  assert.ok(!identities.includes("submission:queued"));
  assert.ok(identities.includes("submission:failed"));
});

test("a retry reads nowhere of its own, except why the last one did not start", () => {
  const run = (id, input, anchorRunId) =>
    withToolSummary({
      id,
      submission: {
        operationId: `op-${id}`,
        receivedAtUnixMs: null,
        presentationOrder: null,
        anchorRunId,
        afterOutputCount: 0,
      },
      phase: "completed",
      terminal: { outcome: "completed" },
      activity: null,
      tools: [],
      outputs: [],
      additionalInputs: [],
      input,
      output: {
        commentary: [],
        response: "done",
        responseKind: "final",
        provisional: "",
        redacted: false,
        provisionalRedacted: false,
      },
    });
  const failed = (operationId, overrides = {}) =>
    record(
      operationId,
      { kind: "retry" },
      {
        state: "failed",
        reason: "session_capacity",
        queue: null,
        ...overrides,
      },
    );
  const source = run("7", text("root"), null);
  const shown = (runs, inputSubmissions) => {
    const plan = deriveTaskReadingPlan({ runs, inputSubmissions });
    return JSON.stringify([plan.before, plan.after, plan.runs]).match(
      /submission:[a-z0-9-]+/g,
    );
  };
  assert.deepEqual(shown([source], [failed("one")]), ["submission:one"]);
  // Only the last one says so, and one the user stopped says nothing.
  assert.deepEqual(shown([source], [failed("one"), failed("two")]), [
    "submission:two",
  ]);
  assert.equal(
    shown([source], [failed("one"), failed("two", { state: "cancelled" })]),
    null,
  );
  // Once the turn is retried its reply is what reads there.
  const retried = run("8", { kind: "retry" }, "7");
  assert.equal(shown([source, retried], [failed("one")]), null);
  const plan = deriveTaskReadingPlan({
    runs: [source, retried],
    inputSubmissions: [],
  });
  assert.deepEqual(
    plan.runs.map((item) => item.showRoot),
    [true, false],
  );
});

test("a message still being sent reads in the queue when the Task has work, and at the end of the conversation when it is idle", () => {
  const sending = { taskId: "3", state: "submitting" };
  const idle = { ...task([]), activeOperation: null };
  const running = { ...idle, activeOperation: { kind: "run", id: "7" } };
  const queued = { ...idle, inputSubmissions: [record("a", text("first"))] };
  assert.equal(localSubmissionQueued(idle, sending), false);
  assert.equal(localSubmissionQueued(running, sending), true);
  assert.equal(localSubmissionQueued(queued, sending), true);
  assert.equal(
    localSubmissionQueued(running, { ...sending, state: "accepted" }),
    true,
  );
  // An answer other than acceptance keeps its reason in the conversation.
  for (const state of ["unknown", "failed", "cancelled"])
    assert.equal(localSubmissionQueued(running, { ...sending, state }), false);
  assert.equal(
    localSubmissionQueued(running, { ...sending, taskId: "4" }),
    false,
  );
  assert.equal(localSubmissionQueued(null, sending), false);
  assert.deepEqual(
    sendingSummary({
      kind: "multimodal",
      quotes: [{ source: "assistant", text: "one" }],
      text: "look",
      attachments: [{}],
    }),
    { text: "look", attachments: 1, quotes: 1 },
  );
});
