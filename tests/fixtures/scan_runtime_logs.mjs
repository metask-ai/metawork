import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import path from "node:path";

async function records(role) {
  const file = await readFile(
    path.join(process.argv[2], role + ".log"),
    "utf8",
  );
  assert(file.endsWith("\n"));
  const rows = file
    .trimEnd()
    .split("\n")
    .map((line) => {
      assert(Buffer.byteLength(line) + 1 <= 4096);
      const row = JSON.parse(line);
      assert.equal(row.proc, role);
      assert.equal(new Date(row.ts).toISOString(), row.ts);
      assert.match(row.session, /^[0-9a-f]{32}$/);
      assert(Number.isInteger(row.pid) && row.pid > 0);
      assert(Number.isInteger(row.tid) && row.tid > 0);
      assert(["info", "warn", "error"].includes(row.level));
      assert.doesNotMatch(
        line,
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

const ui = await records("ui");
const execution = await records("execution");
assert(ui.some((r) => r.event === "app.started"));
assert(ui.some((r) => r.event === "app.exited"));
assert(
  execution.some(
    (r) =>
      r.fields.message?.includes("http id=") &&
      r.fields.message.includes("cause="),
  ),
);
assert(
  execution.some((r) => r.fields.message?.includes("serving an Agent Runtime")),
);
assert.equal(
  new Set(execution.filter((r) => r.event === "log.header").map((r) => r.pid))
    .size,
  2,
);
assert.equal(new Set([...ui, ...execution].map((r) => r.session)).size, 1);
