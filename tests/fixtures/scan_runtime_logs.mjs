import assert from "node:assert/strict";
import { readFile, readdir } from "node:fs/promises";
import path from "node:path";

const contract = await readFile(
  new URL("../../src/foundation/log/contract.zig", import.meta.url),
  "utf8",
);
const registry = contract.match(/pub const Event = enum \{([\s\S]*?)^\};/m);
assert.ok(registry, "missing log event registry");
const events = new Set(
  [...registry[1].matchAll(/^\s*@"([^"]+)",/gm)].map((entry) => entry[1]),
);

async function records(role, filename) {
  const file = await readFile(path.join(process.argv[2], filename), "utf8");
  assert(file.endsWith("\n"));
  const rows = file
    .trimEnd()
    .split("\n")
    .map((line) => {
      assert(Buffer.byteLength(line) + 1 <= 4096);
      const row = JSON.parse(line);
      const renderer = row.event === "renderer.error";
      assert.ok(events.has(row.event), "unregistered log event");
      if (renderer) assert.equal(role, "ui");
      else
        assert.ok(
          !Object.hasOwn(row.fields, "message"),
          "unexpected message field",
        );
      assert.equal(row.proc, renderer ? "renderer" : role);
      if (role === "execution")
        assert.equal(filename, `execution.${row.pid}.log`);
      assert.equal(new Date(row.ts).toISOString(), row.ts);
      assert.match(row.session, /^[0-9a-f]{32}$/);
      assert(Number.isInteger(row.pid) && row.pid > 0);
      if (renderer) assert.equal(row.tid, 0);
      else assert(Number.isInteger(row.tid) && row.tid > 0);
      assert(["info", "warn", "error"].includes(row.level));
      let privacyInput = line;
      if (row.event === "log.header") {
        assert(!Object.hasOwn(row.fields, "build_number"));
        assert.ok(
          ["Debug", "ReleaseSafe", "ReleaseFast", "ReleaseSmall"].includes(
            row.fields.optimize,
          ),
        );
        assert(!Object.hasOwn(row.fields, "ui_language"));
        assert(!Object.hasOwn(row.fields, "webview_version"));
      }
      // WebView2's four-part runtime version may look like an IPv4 address.
      // Validate its own grammar before scanning the rest of the record.
      if (row.event === "app.webview_engine" && row.fields.version != null) {
        assert.match(row.fields.version, /^\d+(?:\.\d+)+$/);
        const fields = { ...row.fields, version: null };
        privacyInput = JSON.stringify({ ...row, fields });
      }
      assert.doesNotMatch(
        privacyInput,
        /private-log-sentinel|maximum-task-|typed event|Say something else|https?:[/][/]|[\w.-]+@[\w.-]+|(?:[a-z0-9-]+\.)+(?:invalid|test|com|net|org)\b|(?:\b\d{1,3}\.){3}\d{1,3}\b|(?:[A-Za-z]:\\|\/(?:Users|home|tmp|private)\/)|\+?\b1\d{10}\b|\bBearer\s+|\bsk-[\w-]+/i,
      );
      return row;
    });
  assert.equal(rows[0].event, "log.header");
  const sequences = new Map();
  for (const row of rows) {
    if (!sequences.has(row.pid)) assert.equal(row.event, "log.header");
    assert.equal(row.seq, (sequences.get(row.pid) ?? 0) + 1);
    sequences.set(row.pid, row.seq);
  }
  return rows;
}

const ui = await records("ui", "ui.log");
if (process.argv[3] === "--renderer") {
  const errors = ui.filter((row) => row.event === "renderer.error");
  assert.equal(errors.length, 27);
  for (const row of errors) {
    assert.equal(row.level, "error");
    assert.equal(row.fields.origin, "internal");
  }
  assert.equal(errors[0].fields.repeat_count, 0);
  assert.equal(errors[20].fields.repeat_count, 99);
  assert.deepEqual(errors[20].fields.location, errors[0].fields.location);
  assert.deepEqual(errors[21].fields, {
    origin: "internal",
    overflow_count: 3,
  });
  assert.deepEqual(errors[0].fields.location, {
    file: "main",
    line: 12,
    column: 4,
  });
  assert(errors.slice(0, 20).every((row) => row.fields.message === null));
  assert.equal(errors[22].fields.message, "a".repeat(511));
  assert.equal(errors[22].fields.message_bytes, 514);
  assert.equal(errors[22].fields.truncated, true);
  assert.deepEqual(
    errors.slice(23, 25).map(({ fields }) => [fields.task_id, fields.message]),
    [
      [160, "$.taskPage.task: rule"],
      [137, "$.taskPage.task: rule"],
    ],
  );
  const repeated = { origin: "internal", location: null, repeat_count: 1 };
  assert.deepEqual(
    errors.slice(25).map(({ fields }) => fields),
    [
      { ...repeated, task_id: null, kind: "unhandledrejection" },
      { ...repeated, task_id: 160, kind: "error" },
    ],
  );
  process.exit(0);
}
if (process.argv[3] === "--bridge") {
  const actual = ui
    .slice(1)
    .map(({ event, level, fields }) => [event, level, fields]);
  const connection = (outcome, generation) => [
    outcome === "disconnected" ? "bridge.disconnected" : "bridge.connected",
    generation === null ? "error" : "info",
    {
      ...(generation === null && { origin: "internal" }),
      window_id: 1,
      generation,
      outcome,
    },
  ];
  const failed = (command, error, origin = "internal") => [
    "bridge.command_failed",
    "error",
    { origin, command, error },
  ];
  const workspace = (reason, error, path) => [
    "workspace.open_failed",
    "error",
    { origin: "environment", reason, error, path },
  ];
  assert.deepEqual(actual, [
    ["app.started", "info", {}],
    connection("identity_mismatch", null),
    connection("revision_mismatch", null),
    connection("connected", 1),
    connection("disconnected", 1),
    connection("connected", 2),
    failed("metawork.workspaces.open", "InvalidBridgeId"),
    workspace("system_open_failed", "InjectedOpenFailure", {
      bytes: Buffer.byteLength("/tmp/metawork-test"),
      non_ascii: false,
      spaces: false,
      location: "workspace",
      over_limit: false,
    }),
    failed("metawork.feedback.submit", "InvalidBridgePayload"),
    failed("metawork.workspaces.choose", "AccessDenied", "environment"),
    [
      "bridge.wake_schedule_failed",
      "error",
      { origin: "internal", error: "InjectedWakeFailure" },
    ],
    connection("disconnected", 2),
  ]);
  process.exit(0);
}
const executionFiles = (await readdir(process.argv[2])).filter((name) =>
  /^execution\.\d+\.log$/.test(name),
);
assert.equal(executionFiles.length, 2);
const execution = (
  await Promise.all(executionFiles.map((name) => records("execution", name)))
).flat();
assert(ui.some((r) => r.event === "app.started"));
assert(ui.some((r) => r.event === "app.exited"));
const losses = ui.filter((row) => row.event === "execution.lost");
assert.equal(losses.length, 2);
for (const [index, loss] of losses.entries()) {
  assert.equal(loss.fields.process_number, index + 1);
  assert.equal(loss.level, index === 0 ? "error" : "info");
  assert.equal(loss.fields.reason, "link_closed");
  assert.equal(loss.fields.origin, index === 0 ? "unknown" : null);
  const header = execution.find(
    (r) => r.pid === loss.fields.pid && r.event === "log.header",
  );
  assert.equal(header.fields.process_number, loss.fields.process_number);
  const forProcess = (event) =>
    ui.filter(
      (r) =>
        r.event === event &&
        r.fields.process_number === loss.fields.process_number,
    );
  const [started] = forProcess("execution.started");
  assert.equal(forProcess("execution.started").length, 1);
  assert.equal(started.level, "info");
  assert(started.seq < loss.seq);
  assert.equal(started.fields.pid, loss.fields.pid);
  assert(started.fields.startup_ms >= 0);
  const [reaped] = forProcess("execution.reaped");
  assert.equal(forProcess("execution.reaped").length, 1);
  assert.equal(reaped.level, "info");
  assert(loss.seq < reaped.seq);
  assert.equal(reaped.fields.terminated_by_us, false, JSON.stringify(reaped));
  assert.equal(
    reaped.fields.exit_kind,
    index === 0 && process.platform !== "win32" ? "signal" : "exited",
  );
  assert.equal(
    reaped.fields.exit_status,
    index === 0 ? (process.platform === "win32" ? 1 : 9) : 0,
  );
}
const completed = ui.find(
  (r) => r.event === "run.finished" && r.fields.outcome === "completed",
);
assert(completed);
const started = ui.find(
  (r) =>
    r.event === "run.started" &&
    r.fields.task_id === completed.fields.task_id &&
    r.fields.run_id === completed.fields.run_id,
);
assert(started && started.seq < completed.seq);
assert.equal(started.fields.process_number, 1);
for (const header of execution.filter((row) => row.event === "log.header")) {
  const failures = execution.filter(
    (row) => row.pid === header.pid && row.event === "http.request_failed",
  );
  assert.equal(failures.length, 1);
  const [{ level, fields }] = failures;
  assert.equal(level, "info");
  assert.equal(fields.summary.phase, "connect");
  assert.equal(fields.summary.cause, "connect_failed");
  assert.equal(fields.origin, "environment");
  assert(!Object.hasOwn(fields, "message"));
}
assert(execution.some((r) => r.event === "execution.serving"));
assert.equal(
  new Set(execution.filter((r) => r.event === "log.header").map((r) => r.pid))
    .size,
  2,
);
assert.equal(new Set([...ui, ...execution].map((r) => r.session)).size, 1);
