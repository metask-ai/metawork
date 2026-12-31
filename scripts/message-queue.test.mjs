import assert from "node:assert/strict";
import test from "node:test";

import {
  firstInsertableQueuedMessage,
  insertUnavailable,
  interruptUnavailable,
  placeLocalSubmissions,
  queuedMessageEdit,
  queuedMessages,
  queuedMessageSummary,
  sendingSummary,
} from "../frontend/src/features/composer/message-queue.ts";
import { submitDelivery } from "../frontend/src/features/composer/useComposerKeyboard.ts";
import { deriveTaskReadingPlan } from "../frontend/src/features/tasks/assistant-output.ts";
import { startingInput } from "../frontend/src/stores/selectors.ts";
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

/** A turn that ended with an answer. */
const finishedRun = (id) =>
  withToolSummary({
    id,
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

const text = (value, redacted = false) => ({
  kind: "text",
  text: value,
  redacted,
});

/** A Task in a turn: what waits, waits behind that. */
function task(inputSubmissions, runs = []) {
  return {
    id: "3",
    inputSubmissions,
    runs,
    activeOperation: { kind: "run", id: "7" },
  };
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

test("a waiting message reads in the conversation when nothing is ahead of it, and in the queue otherwise, never in both or neither", () => {
  const a = record("a", text("first"));
  const b = record("b", text("second"));
  const place = (value) => {
    const conversation = JSON.stringify(deriveTaskReadingPlan(value));
    const queued = queuedMessages(value).map(
      (message) => message.submission.operationId,
    );
    return ["a", "b"].map((id) => {
      const reads = conversation.includes(`"submission:${id}"`);
      assert.equal(reads, !queued.includes(id), id);
      return reads ? "conversation" : "queue";
    });
  };
  const run = finishedRun("7");
  const waiting = (activeOperation, runs = [], messages = [a, b]) => ({
    ...task(messages, runs),
    activeOperation,
  });
  // Nothing is ahead of the first one, on a new Task or between two turns.
  // Opening the conversation for it is no turn of its own, nor is anything the
  // Host may come to do for a message later on: only a turn and a compaction
  // are ahead of one.
  for (const runs of [[], [run]])
    for (const operation of [
      null,
      { kind: "restore", id: "1" },
      { kind: "not_thought_of_yet", id: "1" },
    ]) {
      const value = waiting(operation, runs);
      assert.deepEqual(place(value), ["conversation", "queue"]);
      assert.equal(startingInput(value), a);
    }
  // A turn, a compaction or the rest of a turn is.
  const continuing = {
    ...run,
    additionalInputs: [
      {
        id: "1",
        operationId: "more",
        afterOutputCount: 0,
        text: "more",
        redacted: false,
        state: "continuing",
      },
    ],
  };
  for (const value of [
    waiting({ kind: "run", id: "7" }, [run]),
    waiting({ kind: "compact", id: "2" }, [run]),
    waiting(null, [continuing]),
  ]) {
    assert.deepEqual(place(value), ["queue", "queue"]);
    assert.equal(startingInput(value), null);
  }
  // A message that is over is not ahead of anything.
  const failed = record("failed", text("no"), { state: "failed", queue: null });
  assert.equal(startingInput(waiting(null, [], [failed, a, b])), a);
  assert.equal(startingInput(waiting(null, [], [])), null);
  assert.equal(startingInput(null), null);
});

test("a queued message about to begin reads after the last turn, not where it was sent", () => {
  // Sent while turn 7 answered; turn 8 was the message before it.
  const plan = deriveTaskReadingPlan({
    ...task([record("a", text("later"))], [finishedRun("7"), finishedRun("8")]),
    activeOperation: null,
  });
  const submissions = plan.runs.map((item) =>
    item.flow
      .filter((entry) => entry.kind === "submission")
      .map((entry) => entry.input.submission.operationId),
  );
  assert.deepEqual(submissions, [[], ["a"]]);
  assert.equal(plan.runs[1].flow.at(-1).kind, "submission");
});

test("a retry about to begin says so after its turn, where nothing but that can be said of it", () => {
  const retry = record("again", { kind: "retry" });
  const value = { ...task([retry], [finishedRun("7")]), activeOperation: null };
  assert.deepEqual(queuedMessages(value), []);
  assert.equal(
    deriveTaskReadingPlan(value).runs[0].flow.at(-1).identity,
    "submission:again",
  );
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
  // Its Run has not begun, though its Session is being restored.
  assert.deepEqual(
    queuedMessageEdit(
      record("a", text("x"), { queue: queue({ phase: "starting" }) }),
      { kind: "text", quotes: [], text: "" },
      draftOf,
    ),
    { draft: draftOf(record("a", text("x"))) },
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

test("a message queued behind a turn is not in the conversation; a failed one is", () => {
  const plan = deriveTaskReadingPlan({
    activeOperation: { kind: "run", id: "7" },
    runs: [finishedRun("7")],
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

test("a message still being sent reads in the queue behind a turn or another message, and at the end of the conversation otherwise", () => {
  const sending = (operationId, state = "submitting") => ({
    operationId,
    state,
  });
  const places = (value, ...entries) => {
    const { visible, queued } = placeLocalSubmissions(value, entries);
    assert.equal(visible.length + queued.length, entries.length);
    return entries.map((entry) =>
      queued.includes(entry) ? "queue" : "conversation",
    );
  };
  const idle = { ...task([]), activeOperation: null };
  const waiting = { ...idle, inputSubmissions: [record("a", text("first"))] };
  // On a new Task's page there is no Task yet.
  const opening = { ...idle, activeOperation: { kind: "restore", id: "1" } };
  for (const value of [idle, opening, null])
    assert.deepEqual(
      places(value, sending("one"), sending("two", "accepted")),
      ["conversation", "queue"],
    );
  const compacting = {
    ...idle,
    activeOperation: { kind: "compact", id: "2" },
  };
  for (const value of [task([]), compacting, waiting])
    assert.deepEqual(
      places(value, sending("one"), sending("two", "accepted")),
      ["queue", "queue"],
    );
  // An answer other than acceptance keeps its reason in the conversation, and
  // nothing waits behind it.
  for (const state of ["unknown", "failed", "cancelled"]) {
    assert.deepEqual(places(task([]), sending("one", state)), ["conversation"]);
    assert.deepEqual(places(idle, sending("one", state), sending("two")), [
      "conversation",
      "conversation",
    ]);
  }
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
