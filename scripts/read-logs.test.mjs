import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";
import { crc32, deflateRawSync } from "node:zlib";
import {
  findGaps,
  main,
  parseFiles,
  readInputs,
  readZip,
} from "./read-logs.mjs";

const a = "aa".repeat(16);
const b = "bb".repeat(16);
const base = Date.parse("2026-12-10T01:00:00.000Z");

function line(session, proc, pid, seq, offset, event, fields = {}, level) {
  return JSON.stringify({
    ts: new Date(base + offset).toISOString(),
    level: level ?? (event === "log.dropped" ? "warn" : "info"),
    proc,
    pid,
    tid: proc === "renderer" ? 0 : 1,
    session,
    seq,
    event,
    fields,
  });
}

const header = (session, proc, pid, seq, offset) =>
  line(session, proc, pid, seq, offset, "log.header", { version: "0.3.6" });

// One launch (a) with a rotated ui.log, two execution processes and a reused
// execution pid; a later launch (b) appended to the same ui.log.
const files = {
  "ui.1765328400040.100.0.log": [
    header(a, "ui", 100, 1, 0),
    line(a, "ui", 100, 2, 10, "run.started", { task_id: 3, run_id: 7 }),
    line(a, "ui", 100, 3, 30, "input.waiting", {
      task_id: 3,
      input: 5,
      reason: "history_blocked",
    }),
  ],
  "ui.log": [
    header(a, "ui", 100, 4, 40),
    line(a, "renderer", 100, 5, 50, "renderer.error", { kind: "error" }),
    "not json",
    '{"foo":1}',
    line(a, "ui", 100, 9, 60, "log.dropped", { count: 3 }),
    line(
      a,
      "ui",
      100,
      11,
      70,
      "run.finished",
      { task_id: 3, run_id: 7, outcome: "failed" },
      "warn",
    ),
    header(b, "ui", 101, 1, 1000),
    line(b, "ui", 101, 2, 1001, "app.started"),
    '{"ts":"2026-12-10T01:',
  ],
  "execution.200.log": [
    header(a, "execution", 200, 1, 5),
    line(a, "execution", 200, 2, 10, "execution.serving"),
    line(
      a,
      "execution",
      200,
      3,
      20,
      "host_tool.failed",
      { task_id: 3, run_id: 7, origin: "internal" },
      "error",
    ),
  ],
  "execution.300.log": [
    header(a, "execution", 300, 1, 35),
    line(a, "execution", 300, 2, 45, "execution.serving"),
  ],
  "execution.1765328400004.400.0.log": [
    header(a, "execution", 400, 1, 2),
    line(a, "execution", 400, 2, 3, "execution.serving"),
    line(a, "execution", 400, 3, 4, "execution.exiting"),
  ],
  "execution.400.log": [
    header(a, "execution", 400, 1, 80),
    line(a, "execution", 400, 2, 81, "execution.serving"),
  ],
};

function fixture(t) {
  const directory = mkdtempSync(path.join(tmpdir(), "metawork-read-logs-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  for (const [name, lines] of Object.entries(files))
    writeFileSync(path.join(directory, name), `${lines.join("\n")}\n`);
  writeFileSync(path.join(directory, "notes.txt"), "not a log\n");
  return directory;
}

function zip(entries) {
  const locals = [];
  const centrals = [];
  let offset = 0;
  for (const { name, text, stored } of entries) {
    const data = Buffer.from(text);
    const body = stored ? data : deflateRawSync(data);
    const nameBytes = Buffer.from(name);
    const local = Buffer.alloc(30);
    local.writeUInt32LE(0x04034b50, 0);
    local.writeUInt16LE(20, 4);
    local.writeUInt16LE(stored ? 0 : 8, 8);
    local.writeUInt32LE(crc32(data), 14);
    local.writeUInt32LE(body.length, 18);
    local.writeUInt32LE(data.length, 22);
    local.writeUInt16LE(nameBytes.length, 26);
    const central = Buffer.alloc(46);
    central.writeUInt32LE(0x02014b50, 0);
    central.writeUInt16LE(20, 4);
    central.writeUInt16LE(20, 6);
    central.writeUInt16LE(stored ? 0 : 8, 10);
    central.writeUInt32LE(crc32(data), 16);
    central.writeUInt32LE(body.length, 20);
    central.writeUInt32LE(data.length, 24);
    central.writeUInt16LE(nameBytes.length, 28);
    central.writeUInt32LE(offset, 42);
    locals.push(local, nameBytes, body);
    centrals.push(central, nameBytes);
    offset += local.length + nameBytes.length + body.length;
  }
  const directory = Buffer.concat(centrals);
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0);
  end.writeUInt16LE(entries.length, 8);
  end.writeUInt16LE(entries.length, 10);
  end.writeUInt32LE(directory.length, 12);
  end.writeUInt32LE(offset, 16);
  return Buffer.concat([...locals, directory, end]);
}

function run(args) {
  let stdout = "";
  let stderr = "";
  const code = main(
    args,
    { write: (text) => (stdout += text) },
    { write: (text) => (stderr += text) },
  );
  return { code, stdout, stderr, lines: stdout.split("\n").filter(Boolean) };
}

const positions = (lines) =>
  lines
    .filter((text) => !text.startsWith("==") && !text.startsWith("--"))
    .map((text) => {
      const match = / (\w+):(\d+) (?:#(\d+)|seq gap: ([\d.]+))/.exec(text);
      return match[3]
        ? `${match[2]}#${match[3]}`
        : `${match[2]} gap ${match[4]}`;
    });

test("merges one launch's ui, archive and execution files by ts then seq", (t) => {
  const { code, lines } = run([fixture(t), "--session", a]);
  assert.equal(code, 0);
  assert.equal(lines[0], `== session ${a}`);
  assert.deepEqual(positions(lines), [
    "100#1",
    "400#1",
    "400#2",
    "400#3",
    "200#1",
    "100#2",
    "200#2",
    "200#3",
    "100#3",
    "300#1",
    "100#4",
    "300#2",
    "100#5",
    "100 gap 6..8",
    "100#9",
    "100 gap 10",
    "100#11",
    "400#1",
    "400#2",
  ]);
});

test("keeps launches apart and orders them by their first record", (t) => {
  const { lines } = run([fixture(t)]);
  const sessions = lines.filter((text) => text.startsWith("=="));
  assert.deepEqual(sessions, [`== session ${a}`, `== session ${b}`]);
  const later = lines.slice(lines.indexOf(`== session ${b}`) + 1, -1);
  assert.deepEqual(positions(later), ["101#1", "101#2"]);
});

test("marks log.dropped and seq gaps, and a reused pid starts a new count", (t) => {
  const { records } = readInputs([fixture(t)]);
  const gaps = findGaps(records).map(({ pid, first, last, dropped }) => ({
    pid,
    first,
    last,
    dropped,
  }));
  assert.deepEqual(gaps, [
    { pid: 100, first: 6, last: 8, dropped: true },
    { pid: 100, first: 10, last: 10, dropped: false },
  ]);
  const { lines } = run([fixture(t), "--session", a]);
  assert.ok(
    lines.includes(
      "!! 2026-12-10T01:00:00.060Z ui:100 seq gap: 6..8 missing (3), reported by log.dropped",
    ),
  );
  assert.ok(
    lines.includes(
      "!! 2026-12-10T01:00:00.060Z ui:100 #9 warn  log.dropped count=3",
    ),
  );
  assert.ok(
    lines.includes(
      "!! 2026-12-10T01:00:00.070Z ui:100 seq gap: 10 missing (1)",
    ),
  );
});

test("a wall clock that steps back does not invent a gap", () => {
  const text = [
    header(a, "ui", 100, 1, 100),
    line(a, "ui", 100, 2, 101, "app.started"),
    line(a, "ui", 100, 3, 50, "app.timer_gap"),
    line(a, "ui", 100, 4, 51, "app.exited"),
  ].join("\n");
  assert.deepEqual(
    findGaps(parseFiles([{ name: "ui.log", text }]).records),
    [],
  );
});

// The header takes seq 1, and is stamped after the records that waited for
// the file to open.
test("a header stamped after the first records does not invent a gap", () => {
  const launch = (offset, last) =>
    [
      header(a, "execution", 400, 1, offset + 10),
      line(a, "execution", 400, 2, offset, "app.started"),
      line(a, "execution", 400, 3, offset + 5, "execution.serving"),
      line(a, "execution", 400, last, offset + 20, "app.exited"),
    ].join("\n");
  const gaps = (files) =>
    findGaps(parseFiles(files).records).map(({ first, last }) => [first, last]);
  // The same pid twice: each launch counts from 1 on its own.
  assert.deepEqual(
    gaps([
      { name: "execution.400.log", text: launch(100, 4) },
      { name: "execution.1765328400004.400.0.log", text: launch(0, 4) },
    ]),
    [],
  );
  assert.deepEqual(gaps([{ name: "execution.400.log", text: launch(0, 6) }]), [
    [4, 5],
  ]);
});

test("filters by session, process, event, task, run and level", (t) => {
  const directory = fixture(t);
  const events = (args) =>
    run([directory, "--json", ...args]).lines.map((text) => {
      const record = JSON.parse(text);
      return `${record.pid}#${record.seq} ${record.event}`;
    });
  assert.deepEqual(events(["--session", b]), [
    "101#1 log.header",
    "101#2 app.started",
  ]);
  assert.deepEqual(
    events(["--proc", "execution", "--event", "execution.serving"]),
    [
      "400#2 execution.serving",
      "200#2 execution.serving",
      "300#2 execution.serving",
      "400#2 execution.serving",
    ],
  );
  assert.deepEqual(events(["--pid", "300"]), [
    "300#1 log.header",
    "300#2 execution.serving",
  ]);
  assert.deepEqual(events(["--proc", "renderer"]), ["100#5 renderer.error"]);
  // log.dropped follows only the session and process filters.
  assert.deepEqual(events(["--event", "input"]), [
    "100#3 input.waiting",
    "100#9 log.dropped",
  ]);
  assert.deepEqual(events(["--task", "3", "--pid", "200"]), [
    "200#3 host_tool.failed",
  ]);
  assert.deepEqual(events(["--run", "7"]), [
    "100#2 run.started",
    "200#3 host_tool.failed",
    "100#9 log.dropped",
    "100#11 run.finished",
  ]);
  assert.deepEqual(events(["--level", "warn"]), [
    "200#3 host_tool.failed",
    "100#9 log.dropped",
    "100#11 run.finished",
  ]);
  assert.deepEqual(events(["--level", "error", "--session", b]), []);
});

test("--json prints the merged records unchanged", (t) => {
  const { stdout, stderr } = run([fixture(t), "--json", "--session", b]);
  assert.equal(stdout, `${files["ui.log"][6]}\n${files["ui.log"][7]}\n`);
  assert.match(stderr, /3 bad lines skipped/);
});

test("skips lines that are not log records and reports how many", (t) => {
  const { code, lines } = run([fixture(t)]);
  assert.equal(code, 0);
  assert.equal(
    lines.at(-1),
    "-- 19 records, 1 log.dropped, 2 seq gaps (1 reported by log.dropped), 3 bad lines skipped",
  );
});

test("reads a feedback logs.zip like the directory it came from", (t) => {
  const directory = fixture(t);
  const archive = path.join(directory, "logs.zip");
  writeFileSync(
    archive,
    zip(
      Object.entries(files).map(([name, lines], index) => ({
        name,
        text: `${lines.join("\n")}\n`,
        stored: index === 0,
      })),
    ),
  );
  assert.equal(readZip(readFileSync(archive)).length, 6);
  const fromZip = run([archive, "--json"]);
  const fromDirectory = run([directory, "--json"]);
  assert.equal(fromZip.stdout, fromDirectory.stdout);
  assert.equal(fromZip.stderr, fromDirectory.stderr);
  assert.equal(fromZip.lines.length, 19);
});

test("needs an input and rejects unknown filters", () => {
  assert.equal(run([]).code, 2);
  assert.equal(run(["--level", "loud", "logs"]).code, 2);
  assert.equal(run(["--pid", "x", "logs"]).code, 2);
  const missing = run([path.join(tmpdir(), "metawork-read-logs-missing")]);
  assert.equal(missing.code, 1);
});
