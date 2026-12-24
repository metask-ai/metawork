import assert from "node:assert/strict";
import test from "node:test";

import { compactionLine } from "../frontend/src/features/tasks/compaction-line.ts";

const run = (overrides = {}) => ({
  id: "7",
  conversationCoverage: "included",
  contextCompacted: false,
  ...overrides,
});
const compact = (phase, overrides = {}) => ({
  operationId: "1",
  afterRunId: "7",
  conversationCoverage: "included",
  phase,
  cause: null,
  beforeContextTokens: "0",
  afterContextTokens: "0",
  usage: { input: "0", output: "0", cacheRead: "0", cacheCreation: "0" },
  ...overrides,
});

test("a manual compaction says what it is doing or came to, under the turn it followed", () => {
  for (const [phase, overrides, expected] of [
    ["queued", {}, "compacting"],
    ["compacting", {}, "compacting"],
    ["stopping", {}, "compacting"],
    ["compacted", {}, "compacted"],
    // Without a summary the earlier messages are gone all the same.
    ["degraded", {}, "compacted"],
    ["failed", { cause: "agent_failure" }, "failed"],
    ["interrupted", { cause: null }, "failed"],
    ["aborted", { cause: "account_logout" }, "failed"],
    // The user stopped it, or there was nothing to do.
    ["aborted", { cause: "user_cancel" }, null],
    ["no_change", {}, null],
  ]) {
    const value = [compact(phase, overrides)];
    assert.equal(compactionLine(value, run()), expected, phase);
    assert.equal(compactionLine(value, run({ id: "8" })), null, phase);
  }
});

test("only a compaction the Conversation holds reads as done; a failed one always reads", () => {
  const lost = { conversationCoverage: "excluded" };
  assert.equal(compactionLine([compact("compacted", lost)], run()), null);
  assert.equal(compactionLine([compact("degraded", lost)], run()), null);
  assert.equal(compactionLine([compact("interrupted", lost)], run()), "failed");
  assert.equal(
    compactionLine([], run({ contextCompacted: true })),
    "compacted",
  );
  assert.equal(
    compactionLine([], run({ contextCompacted: true, ...lost })),
    null,
  );
});

test("a turn has one line: the last compaction after it that has something to say", () => {
  const compacted = { contextCompacted: true };
  for (const [phases, overrides, expected] of [
    [["failed", "failed", "failed"], {}, "failed"],
    [["failed", "compacted"], {}, "compacted"],
    [["compacted", "no_change"], {}, "compacted"],
    [["compacted", "compacting"], {}, "compacting"],
    // Core compacted during the turn, and the user asked again after it.
    [["no_change"], compacted, "compacted"],
    [["compacting"], compacted, "compacting"],
    [["compacted"], compacted, "compacted"],
    [["failed"], compacted, "failed"],
  ])
    assert.equal(
      compactionLine(
        phases.map((phase, index) =>
          compact(phase, { operationId: String(index + 1) }),
        ),
        run(overrides),
      ),
      expected,
      phases.join(),
    );
});
