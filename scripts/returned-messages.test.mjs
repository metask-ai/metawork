import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";

import {
  draftWithReturned as returnedWithFront,
  returnedMessages,
} from "../frontend/src/features/composer/returned-messages.ts";

/** The draft, and what it holds; `front` is for the next that comes back. */
function draftWithReturned(...given) {
  const next = returnedWithFront(...given);
  if (next) delete next.front;
  return next;
}

const record = (operationId, input, overrides = {}) => ({
  submission: { operationId },
  input,
  state: "failed",
  reason: "conversation_moved_on",
  queue: null,
  ...overrides,
});
const text = (value, redacted = false) => ({
  kind: "text",
  text: value,
  redacted,
});
const draft = (value, quotes = []) => ({ kind: "text", text: value, quotes });
const quote = (text, source = "assistant") => ({ source, text });

test("only messages the conversation went on without come back, edits with nothing to replace, and those whose model was not taken", () => {
  const back = record("a", text("one"));
  const edit = record("e", text("five"), {
    reason: "edit_continued_elsewhere",
  });
  const model = record("m", text("six"), { reason: "model_not_changed" });
  const modelEdit = record("n", text("seven"), {
    reason: "edit_model_not_changed",
  });
  const task = {
    inputSubmissions: [
      back,
      record("b", text("two"), { state: "waiting" }),
      record("c", text("three"), { reason: "shared_conversation_unavailable" }),
      record("d", text("four"), { state: "cancelled", reason: null }),
      edit,
      model,
      modelEdit,
    ],
  };
  assert.deepEqual(returnedMessages(task), [back, edit, model, modelEdit]);
  assert.deepEqual(returnedMessages(null), []);
});

test("only the stopped message named by a missing reference returns before an existing draft", () => {
  const stopped = record("file-1", text("open the file"), {
    state: "cancelled",
    reason: null,
  });
  const other = record("file-2", text("keep queued"), {
    state: "cancelled",
    reason: null,
  });
  const task = { inputSubmissions: [stopped, other], runs: [] };
  const turnStart = { state: "returned", operationId: "file-1" };
  const selected = returnedMessages(task, turnStart);
  assert.deepEqual(selected, [stopped]);
  assert.deepEqual(draftWithReturned(selected, draft("new thought")), {
    draft: draft("open the file\n\nnew thought"),
    operationIds: ["file-1"],
  });
});

test("a stopped file reference returns its text and asks for files again, while an unrelated failed file stays put", () => {
  const input = {
    kind: "multimodal",
    text: "read this",
    redacted: false,
    skill: null,
    attachments: [{ displayName: "note.txt" }],
  };
  const stopped = record("missing", input, {
    state: "cancelled",
    reason: null,
  });
  const failed = record("model", input, { reason: "model_not_changed" });
  const selected = returnedMessages(
    { inputSubmissions: [stopped, failed], runs: [] },
    { state: "returned", operationId: "missing" },
  );
  assert.equal(selected.length, 2);
  assert.deepEqual(draftWithReturned(selected, draft("")), {
    draft: { ...draft("read this"), attachmentsReloadRequired: true },
    operationIds: ["missing"],
  });
});

test("messages come back in order, before what was typed since, whole", () => {
  const returned = [record("a", text(" one\n")), record("b", text("two"))];
  assert.deepEqual(draftWithReturned(returned, draft("")), {
    draft: draft(" one\n\n\ntwo"),
    operationIds: ["a", "b"],
  });
  assert.deepEqual(draftWithReturned(returned, draft(" typed ")), {
    draft: draft(" one\n\n\ntwo\n\n typed "),
    operationIds: ["a", "b"],
  });
  const files = {
    kind: "multimodal",
    text: "typed",
    attachments: [{ id: 1 }],
    quotes: [],
  };
  assert.deepEqual(draftWithReturned([returned[1]], files).draft, {
    ...files,
    text: "two\n\ntyped",
  });
});

const refused = (operationId, input, overrides = {}) => ({
  id: operationId,
  submission: { operationId },
  input,
  refusedInput: {
    kind: "message_too_long",
    returned: true,
    replacedTurnGone: false,
    goBackTo: null,
    ...overrides,
  },
});

test("a message the model has no room for comes back once, whatever was typed since", () => {
  const long = refused("a", text("far too long"));
  const task = {
    inputSubmissions: [],
    runs: [
      { id: "1", submission: { operationId: "x" }, input: text("said") },
      long,
      refused("b", text("back already"), { returned: false }),
      { ...refused("c", text("no way back")), submission: null },
    ],
  };
  const { id: _run, ...message } = long;
  assert.deepEqual(returnedMessages(task), [message]);
  assert.deepEqual(draftWithReturned([long], draft("typed")), {
    draft: draft("far too long\n\ntyped"),
    operationIds: ["a"],
  });
  // What cannot be put into the input whole stays where it is.
  for (const input of [
    text("****", true),
    { kind: "skill", redacted: false, argumentValues: ["x"] },
    {
      kind: "multimodal",
      text: "x",
      redacted: false,
      skill: { displayName: "PDF" },
      attachments: [],
    },
  ])
    assert.equal(
      draftWithReturned([refused("d", input)], draft("typed")),
      null,
    );
});

test("a refused message with files comes back with its text, and says the files are to be chosen again", () => {
  const files = (value) =>
    refused("a", {
      kind: "multimodal",
      text: value,
      redacted: false,
      skill: null,
      attachments: [{ displayName: "plan.png" }],
    });
  assert.deepEqual(draftWithReturned([files("look")], draft("")).draft, {
    ...draft("look"),
    attachmentsReloadRequired: true,
  });
  assert.deepEqual(draftWithReturned([files(null)], draft("typed")).draft, {
    ...draft("typed"),
    attachmentsReloadRequired: true,
  });
});

test("a refused message comes back with what it quotes, with files or without", () => {
  const files = {
    kind: "multimodal",
    text: "look",
    redacted: false,
    skill: null,
    attachments: [{ displayName: "plan.png" }],
  };
  for (const [input, expected] of [
    [text("far too long"), draft("far too long\n\ntyped")],
    [files, { ...draft("look\n\ntyped"), attachmentsReloadRequired: true }],
    [
      { ...files, text: null },
      { ...draft("typed"), attachmentsReloadRequired: true },
    ],
  ]) {
    const back = refused("a", { ...input, quotes: [quote("p")] });
    const first = draftWithReturned([back], draft("typed", [quote("r")]));
    assert.deepEqual(first, {
      draft: { ...expected, quotes: [quote("p"), quote("r")] },
      operationIds: ["a"],
    });
    // The Host still has its copy: nothing is put in twice.
    assert.deepEqual(draftWithReturned([back], first.draft), first);
    // More quotes than one message may have: it stays where it is, whole.
    const many = Array.from({ length: 8 }, (_, index) => quote(String(index)));
    assert.equal(
      draftWithReturned(
        [refused("a", { ...input, quotes: many })],
        draft("typed", [quote("r")]),
      ),
      null,
    );
  }
});

test("a message that came back already is not put in twice", () => {
  const returned = [record("a", text("one"))];
  for (const value of ["one", "one\n\ntyped"])
    assert.deepEqual(draftWithReturned(returned, draft(value)), {
      draft: draft(value),
      operationIds: ["a"],
    });
  assert.equal(
    draftWithReturned(returned, draft("one more")).draft.text,
    "one\n\none more",
  );
});

test("what a message quotes comes back with it, once, before what was quoted since", () => {
  const quoting = (operationId, value, ...quotes) =>
    record(operationId, { ...text(value), quotes });
  const returned = [
    quoting("a", "one", quote("p")),
    record("b", text("two")),
    quoting("c", "three", quote("q", "user")),
  ];
  const expected = {
    draft: draft("one\n\ntwo\n\nthree\n\ntyped", [
      quote("p"),
      quote("q", "user"),
      quote("r"),
    ]),
    operationIds: ["a", "b", "c"],
  };
  const first = draftWithReturned(returned, draft("typed", [quote("r")]));
  assert.deepEqual(first, expected);
  // The Host still has its copy: nothing is put in twice.
  assert.deepEqual(draftWithReturned(returned, first.draft), expected);
  // Only the text is back: what it quotes still comes.
  assert.deepEqual(
    draftWithReturned([returned[0]], draft("one")).draft,
    draft("one", [quote("p")]),
  );
  // With more quotes than one message may have, it stays where it is, whole.
  const many = Array.from({ length: 8 }, (_, index) => quote(String(index)));
  assert.deepEqual(
    draftWithReturned(
      [quoting("a", "one", ...many), returned[1]],
      draft("typed", [quote("r")]),
    ),
    { draft: draft("two\n\ntyped", [quote("r")]), operationIds: ["b"] },
  );
  assert.equal(
    draftWithReturned(
      [quoting("a", "one", ...many)],
      draft("typed", [quote("r")]),
    ),
    null,
  );
});

test("a message the input cannot hold stays in the conversation", () => {
  const skill = record("s", { kind: "skill", argumentValues: ["x"] });
  const files = record("m", { kind: "multimodal", text: "x" });
  const hidden = record("r", text("***", true));
  assert.equal(draftWithReturned([skill, files, hidden], draft("typed")), null);
  assert.deepEqual(
    draftWithReturned([skill, record("a", text("one"))], draft("typed")),
    { draft: draft("one\n\ntyped"), operationIds: ["a"] },
  );
  assert.equal(
    draftWithReturned([record("a", text("one"))], {
      kind: "skill",
      argumentValues: [],
    }),
    null,
  );
});

test("a message comes back into the input as the Task's own rule puts it there", () => {
  // The same cases hold `restoredDraft` in src/product/task/sharing.zig.
  const cases = JSON.parse(
    readFileSync(
      new URL(
        "../src/product/task/sharing/restored_draft_cases.json",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  assert.ok(cases.length > 0);
  for (const { returned, draft: typed, expected } of cases) {
    const result = draftWithReturned(
      returned.map((value, index) => record(String(index), text(value))),
      draft(typed),
    );
    assert.equal(result?.draft.text ?? typed, expected);
  }
});

test("what came back earlier stays ahead of what comes back now, unless it was changed since", () => {
  const back = (value, held, given) =>
    returnedWithFront([record("n", text(value))], draft(given), held);
  const first = returnedWithFront([record("a", text("one"))], draft("typed"));
  assert.equal(first.draft.text, "one\n\ntyped");
  const second = back("two", first.front, first.draft.text);
  assert.equal(second.draft.text, "one\n\ntwo\n\ntyped");
  assert.equal(
    back("three", second.front, second.draft.text).draft.text,
    "one\n\ntwo\n\nthree\n\ntyped",
  );
  // Two messages that say the same are two messages.
  assert.equal(
    back("one", first.front, first.draft.text).draft.text,
    "one\n\none\n\ntyped",
  );
  // Changed, or gone with a message sent since, nothing is known to be ahead.
  for (const [given, expected] of [
    ["ones\n\ntyped", "two\n\nones\n\ntyped"],
    ["", "two"],
  ])
    assert.equal(back("two", first.front, given).draft.text, expected);
});
