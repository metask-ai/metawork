import assert from "node:assert/strict";
import test from "node:test";

import {
  firstInsertableQueuedMessage,
  insertUnavailable,
  localSubmissionQueued,
  queuedMessageEdit,
  queuedMessages,
  queuedMessageSummary,
  queuedStopPlan,
  returnedQueuedTexts,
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
      ? { kind: "text", text: message.input.text }
      : { kind: "text", text: "", attachmentsReloadRequired: true };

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
    skill: "Review",
  });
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

test("editing takes a message back above the draft, never into a Skill or attachment draft", () => {
  const message = record("a", text("queued"));
  assert.deepEqual(
    queuedMessageEdit(message, { kind: "text", text: "" }, draftOf),
    { draft: { kind: "text", text: "queued" } },
  );
  assert.deepEqual(
    queuedMessageEdit(message, { kind: "text", text: "typing" }, draftOf),
    { draft: { kind: "text", text: "queued\n\ntyping" } },
  );
  assert.deepEqual(
    queuedMessageEdit(
      message,
      { kind: "multimodal", text: "", attachments: [{}] },
      draftOf,
    ),
    { blocked: "queue.edit_blocked.draft" },
  );
  assert.deepEqual(
    queuedMessageEdit(
      record("a", text("hidden", true)),
      { kind: "text", text: "" },
      draftOf,
    ),
    { blocked: "queue.edit_blocked.redacted" },
  );
  assert.deepEqual(
    queuedMessageEdit(
      record("a", text("x"), { queue: queue({ phase: "starting" }) }),
      { kind: "text", text: "" },
      draftOf,
    ),
    { blocked: "queue.edit_blocked.starting" },
  );
});

test("Stop returns the queue to the draft only when all of it fits there as text", () => {
  const queued = task([record("a", text("one")), record("b", text("two"))]);
  const returned = queuedStopPlan(queued, { kind: "text", text: "draft" });
  // The Host takes back these messages, by id, and no other.
  assert.deepEqual(returned.returnToDraft, ["a", "b"]);
  assert.deepEqual(returned.messages, queuedMessages(queued));
  for (const [value, draft] of [
    // An attachment or Skill draft is the user's own composition.
    [queued, { kind: "multimodal", text: "", attachments: [{}] }],
    // Anything but plain text would lose part of the message.
    [
      task([
        record("a", text("one")),
        record("b", { kind: "multimodal", text: "x", attachments: [{}] }),
      ]),
      { kind: "text", text: "" },
    ],
    [task([record("a", text("secret", true))]), { kind: "text", text: "" }],
    // Too much text for the draft would drop some of it.
    [
      task([record("a", text("x".repeat(256 * 1024)))]),
      { kind: "text", text: "draft" },
    ],
    [task([]), { kind: "text", text: "" }],
  ])
    assert.deepEqual(queuedStopPlan(value, draft), {
      returnToDraft: [],
      messages: [],
    });
});

test("the text a Stop gives back is that of the messages the Task no longer has", () => {
  const messages = queuedMessages(
    task([record("gone", text("returned")), record("ran", text("started"))]),
  );
  const after = task(
    [],
    [{ id: "9", submission: { operationId: "ran" }, additionalInputs: [] }],
  );
  assert.deepEqual(returnedQueuedTexts(messages, after), ["returned"]);
  // The Stop never arrived: the messages are still queued, nothing returns.
  assert.deepEqual(
    returnedQueuedTexts(
      messages,
      task([record("gone", text("returned")), record("ran", text("started"))]),
    ),
    [],
  );
  assert.deepEqual(returnedQueuedTexts(messages, undefined), []);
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
    sendingSummary({ kind: "multimodal", text: "look", attachments: [{}] }),
    { text: "look", attachments: 1 },
  );
});
