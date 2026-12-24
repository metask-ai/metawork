import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";

import {
  draftWithReturned,
  returnedMessages,
} from "../frontend/src/features/composer/returned-messages.ts";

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
const draft = (value) => ({ kind: "text", text: value });

test("only messages the conversation went on without come back", () => {
  const back = record("a", text("one"));
  const task = {
    inputSubmissions: [
      back,
      record("b", text("two"), { state: "waiting" }),
      record("c", text("three"), { reason: "shared_conversation_unavailable" }),
      record("d", text("four"), { state: "cancelled", reason: null }),
    ],
  };
  assert.deepEqual(returnedMessages(task), [back]);
  assert.deepEqual(returnedMessages(null), []);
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
  const files = { kind: "multimodal", text: "typed", attachments: [{ id: 1 }] };
  assert.deepEqual(draftWithReturned([returned[1]], files).draft, {
    ...files,
    text: "two\n\ntyped",
  });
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
