import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

const root = new URL("../", import.meta.url);
const read = (path) => readFileSync(new URL(path, root), "utf8");

function zigFiles(prefix) {
  const found = [];
  const walk = (dir) => {
    for (const entry of readdirSync(new URL(dir, root), {
      withFileTypes: true,
    })) {
      const path = join(dir, entry.name).replaceAll("\\", "/");
      if (entry.isDirectory()) walk(`${path}/`);
      else if (entry.name.endsWith(".zig")) found.push(path);
    }
  };
  walk(prefix);
  return found.sort();
}

/**
 * Every independent Completion a MetaWork owner starts outside AgentCore, and
 * the module that starts it.
 *
 * These are the only places a Metask credential reaches a model without going
 * through a Run, so they are exactly the set the execution split has to place
 * on one side or the other. The set was a prose rule in the architecture and
 * nothing checked it, which is how the approval reviewer stayed off the
 * ownership list through several rounds of review: a sentence that lists four
 * things cannot notice a fifth.
 *
 * A new entry here is a new credential holder and a new renewal point, which
 * is the shape of the gap #175 came from. Adding one should require editing
 * this list and the architecture together.
 */
const expected_sites = [
  // The routes of the auxiliary calls Control runs: permission reviews,
  // automatic titles and whether a goal is reached.
  "src/product/control/runtime.zig",
];

// The scan below is anchored on the consumer's spelling, and a re-wrap of the
// factory under a different field name would be invisible to it. So the
// consumer scan is not the guard -- the producer below is, and the two
// together are what make a new holder hard to add quietly.
test("the independent Completion holders are exactly the recorded set", () => {
  const sites = zigFiles("src/").filter((path) =>
    /completion_factory\.create\(/.test(read(path)),
  );
  assert.deepEqual(
    sites,
    expected_sites,
    "a module started an independent Completion without being recorded in " +
      "scripts/completion-credential-holders.test.mjs; it is a new Metask " +
      "credential holder, so place it in docs/architecture.md section 5 too",
  );
});

test("each holder is named on the execution side by the architecture", () => {
  const architecture = read("docs/architecture.md");
  const ownership = architecture.slice(architecture.indexOf("模块归属上"));
  assert.ok(ownership.length > 0, "the module ownership paragraph is gone");
  // One phrase per credential-bearing model entry. A holder that is not named
  // here has no recorded side, which is the state the approval reviewer was in.
  for (const entry of [
    "Run 本身",
    "compaction",
    "自动标题",
    "自动审批",
    "目标有没有做完",
    "图像",
    "视频",
  ]) {
    assert.ok(
      ownership.includes(entry),
      `the architecture's ownership paragraph does not name ${entry}`,
    );
  }
});

test("the approval reviewer redacts before it builds the request", () => {
  // The reviewer's input carries tool arguments and user history. Today the
  // scrub runs first and the Completion is built from the scrubbed copy; once
  // the model call lives in another process that order is what keeps
  // unredacted history from crossing, so it is pinned rather than remembered.
  const control = read("src/product/control/runtime.zig");
  const scrub = control.indexOf("try self.scrubPermissionArguments(");
  const create = control.indexOf("self.completion_factory.create(");
  assert.ok(scrub !== -1, "the permission argument scrub is gone");
  assert.ok(create !== -1, "the reviewer's Completion creation is gone");
  assert.ok(
    scrub < create,
    "the permission scrub must run before the reviewer's request is built, " +
      "or unredacted user history crosses the process boundary",
  );
});

test("the question about a goal is redacted before anybody is asked", () => {
  // It tells what the user and the assistant said, as Task keeps it in memory.
  const goal = read("src/product/control/goal_job.zig");
  const scrub = goal.indexOf("redactWithKnownCredentialsNoFail(");
  const create = goal.indexOf("auxiliaryCompletion(");
  assert.ok(scrub !== -1, "the question's scrub is gone");
  assert.ok(create !== -1, "the question's Completion is gone");
  assert.ok(scrub < create, "the scrub must run before the question is asked");
});

test("a Run's own credential reaches the model as a bounded copy", () => {
  // The review and the title each take an owned copy of the Task's execution,
  // credential included, when Task prepares them, and release it with the
  // job; neither borrows the attachment's credential while it runs.
  for (const [path, marker] of [
    [
      "src/product/task/permission.zig",
      "pub const PreparedPermissionReview = struct {",
    ],
    ["src/product/task/automatic_title.zig", "pub const Prepared = struct {"],
  ]) {
    const source = read(path);
    assert.match(
      source,
      /owned_task_execution\.OwnedTaskExecution\.clone\(self\.allocator, config\)/,
    );
    const prepared = source.split(marker)[1]?.split("\n};\n")[0];
    assert.ok(prepared, `${path} no longer prepares its request`);
    assert.match(
      prepared,
      /pub fn deinit\([^)]*\) void \{[^}]*self\.execution\.deinit\(\);/,
    );
  }
});

/**
 * The producer side, which is the tighter anchor.
 *
 * Every independent Completion in the product comes from one function, handed
 * to the owners exactly once. A new credential holder therefore needs either a
 * second constructor or a second handover, and both are far harder to spell
 * around than "whatever the factory field is called". These two counts are the
 * reason the consumer scan above does not have to be airtight.
 *
 * Both counts are stand-ins for a property that does not exist yet. Once the
 * execution split lands, the UI half cannot reach the HTTP transport at all,
 * so it cannot construct a Completion, and the module graph says so --
 * an import restriction of the kind the AgentCore archive already has. At that
 * point these assertions should be REPLACED by that restriction rather than
 * kept beside it: an assertion that counts occurrences of a name, sitting next
 * to a property the module graph guarantees, reads as if it were still load
 * bearing when it is not.
 */
test("there is exactly one Completion constructor, handed over exactly once", () => {
  const definitions = zigFiles("src/").flatMap((path) => {
    const matches = read(path).match(/pub fn createCompletion/g) ?? [];
    return matches.map(() => path);
  });
  assert.deepEqual(
    definitions,
    ["src/app/completion_http_transport.zig"],
    "the independent Completion constructor moved or gained a sibling; a " +
      "second constructor is a second Metask credential holder",
  );

  const handovers = zigFiles("src/").flatMap((path) => {
    // The constructor named as a value, which is the only way an owner can
    // receive it. The definition itself is excluded by requiring no `pub fn`.
    const matches = read(path).match(/(?<!pub fn )createCompletion/g) ?? [];
    return matches.map(() => path);
  });
  assert.deepEqual(
    handovers,
    ["src/app.zig"],
    "the independent Completion constructor is handed to someone new; a " +
      "second handover is a second credential holder",
  );
});
