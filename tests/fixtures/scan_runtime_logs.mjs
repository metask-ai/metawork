import assert from "node:assert/strict";
import { readFile, readdir } from "node:fs/promises";
import path from "node:path";

async function records(role, filename) {
  const file = await readFile(path.join(process.argv[2], filename), "utf8");
  assert(file.endsWith("\n"));
  const rows = file
    .trimEnd()
    .split("\n")
    .map((line) => {
      assert(Buffer.byteLength(line) + 1 <= 4096);
      const row = JSON.parse(line);
      assert.equal(row.proc, role);
      if (role === "execution")
        assert.equal(filename, `execution.${row.pid}.log`);
      assert.equal(new Date(row.ts).toISOString(), row.ts);
      assert.match(row.session, /^[0-9a-f]{32}$/);
      assert(Number.isInteger(row.pid) && row.pid > 0);
      assert(Number.isInteger(row.tid) && row.tid > 0);
      assert(["info", "warn", "error"].includes(row.level));
      let privacyInput = line;
      if (row.event === "log.header") {
        assert(!Object.hasOwn(row.fields, "build_number"));
        assert.equal(row.fields.ui_language, process.argv[3]);
        // WebView2's four-part runtime version may look like an IPv4 address.
        // Validate its own grammar before scanning the rest of the record.
        if (role === "ui" && process.platform === "darwin")
          assert.equal(typeof row.fields.webview_version, "string");
        if (row.fields.webview_version != null) {
          assert.match(row.fields.webview_version, /^\d+(?:\.\d+)+$/);
          const fields = { ...row.fields, webview_version: null };
          privacyInput = JSON.stringify({ ...row, fields });
        }
      }
      assert.doesNotMatch(
        privacyInput,
        /private-log-sentinel|typed event|Say something else|https?:[/][/]|[\w.-]+@[\w.-]+|(?:[a-z0-9-]+\.)+(?:invalid|test|com|net|org)\b|(?:\b\d{1,3}\.){3}\d{1,3}\b|(?:[A-Za-z]:\\|\/(?:Users|home|tmp|private)\/)|\+?\b1\d{10}\b|\bBearer\s+|\bsk-[\w-]+/i,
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
assert(
  execution.some(
    (r) =>
      r.fields.message?.includes("http id=") &&
      r.fields.message.includes("cause="),
  ),
);
assert(execution.some((r) => r.event === "execution.serving"));
assert.equal(
  new Set(execution.filter((r) => r.event === "log.header").map((r) => r.pid))
    .size,
  2,
);
assert.equal(new Set([...ui, ...execution].map((r) => r.session)).size, 1);
