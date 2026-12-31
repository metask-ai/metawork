// Reads MetaWork run logs (docs/logging.md §13): a log directory or the
// logs.zip a feedback report carries. It reads only the paths it is given.
import { readdirSync, readFileSync, statSync } from "node:fs";
import path from "node:path";
import process from "node:process";
import { pathToFileURL } from "node:url";
import { parseArgs } from "node:util";
import { inflateRawSync } from "node:zlib";

const levels = ["debug", "info", "warn", "error"];

const usage = `Usage: node scripts/read-logs.mjs <log directory | logs.zip>... [filters] [--json]

Merges each launch's ui.log and execution.<pid>.log files, archives included,
into one timeline ordered by ts and seq. Marks log.dropped records and seq gaps.

Filters (repeat a flag to allow several values):
  --session <id>   launch session
  --proc <name>    ui, execution, launch or renderer
  --pid <n>        process id
  --event <name>   event name, or an owner prefix such as "input"
  --task <id>      fields.task_id
  --run <id>       fields.run_id
  --level <level>  this level and above: debug, info, warn, error
  --json           print the merged records unchanged, one per line

log.dropped records and seq gaps follow the session, proc and pid filters only.`;

/** Reads the .log files of a directory or of a zip archive. */
export function readInputs(inputs) {
  const files = [];
  for (const input of inputs) {
    if (statSync(input).isDirectory()) {
      for (const name of readdirSync(input).sort()) {
        const file = path.join(input, name);
        if (name.endsWith(".log") && statSync(file).isFile())
          files.push({ name, text: readFileSync(file, "utf8") });
      }
    } else {
      for (const entry of readZip(readFileSync(input)))
        if (entry.name.endsWith(".log"))
          files.push({
            name: entry.name,
            text: entry.bytes.toString("utf8"),
          });
    }
  }
  return parseFiles(files);
}

/** Lists the stored and deflated members of a zip, without zip64. */
export function readZip(buffer) {
  const end = buffer.lastIndexOf(Buffer.from([0x50, 0x4b, 0x05, 0x06]));
  if (end < 0 || end + 22 > buffer.length) throw new Error("not a zip archive");
  const count = buffer.readUInt16LE(end + 10);
  let offset = buffer.readUInt32LE(end + 16);
  const entries = [];
  for (let index = 0; index < count; index++) {
    if (buffer.readUInt32LE(offset) !== 0x02014b50)
      throw new Error("corrupt zip central directory");
    const method = buffer.readUInt16LE(offset + 10);
    const compressed = buffer.readUInt32LE(offset + 20);
    const nameLength = buffer.readUInt16LE(offset + 28);
    const extraLength = buffer.readUInt16LE(offset + 30);
    const commentLength = buffer.readUInt16LE(offset + 32);
    const local = buffer.readUInt32LE(offset + 42);
    const name = buffer.toString("utf8", offset + 46, offset + 46 + nameLength);
    offset += 46 + nameLength + extraLength + commentLength;
    if (name.endsWith("/")) continue;
    if (buffer.readUInt32LE(local) !== 0x04034b50)
      throw new Error(`corrupt zip entry ${name}`);
    const start =
      local +
      30 +
      buffer.readUInt16LE(local + 26) +
      buffer.readUInt16LE(local + 28);
    const data = buffer.subarray(start, start + compressed);
    if (method === 0) entries.push({ name, bytes: data });
    else if (method === 8) entries.push({ name, bytes: inflateRawSync(data) });
    else throw new Error(`unsupported zip compression ${method} in ${name}`);
  }
  return entries;
}

/** Parses JSON Lines. A line that is not a log record is counted, not fatal. */
export function parseFiles(files) {
  const records = [];
  let badLines = 0;
  for (const file of files) {
    for (const raw of file.text.split("\n")) {
      const line = raw.endsWith("\r") ? raw.slice(0, -1) : raw;
      if (line.length === 0) continue;
      let record;
      try {
        record = JSON.parse(line);
      } catch {
        badLines++;
        continue;
      }
      const time =
        record && typeof record.ts === "string" ? Date.parse(record.ts) : NaN;
      if (
        Number.isNaN(time) ||
        !Number.isInteger(record.seq) ||
        !Number.isInteger(record.pid) ||
        typeof record.session !== "string" ||
        typeof record.event !== "string"
      ) {
        badLines++;
        continue;
      }
      records.push({ record, line, time, file: file.name });
    }
  }
  return { records, badLines };
}

/**
 * A stream's records as they were written. One process writes a file, so its
 * lines are in order; their ts is not, because the header takes seq 1 and is
 * stamped after records already waiting for the file to open.
 */
function writtenOrder(stream) {
  const files = new Map();
  for (const entry of stream) {
    if (!files.has(entry.file)) files.set(entry.file, []);
    files.get(entry.file).push(entry);
  }
  const start = (entries) =>
    entries.reduce((least, { time }) => Math.min(least, time), Infinity);
  return [...files.values()].sort((a, b) => start(a) - start(b)).flat();
}

/**
 * Finds missing sequence numbers. Each writer process numbers its records
 * from 1, so a stream is one session and pid; seq 1 starts a new instance
 * when the system reused the pid. Rotated archives continue the count.
 */
export function findGaps(records) {
  const streams = new Map();
  for (const entry of records) {
    const key = `${entry.record.session}\0${entry.record.pid}`;
    if (!streams.has(key)) streams.set(key, []);
    streams.get(key).push(entry);
  }
  const gaps = [];
  for (const stream of streams.values()) {
    const written = writtenOrder(stream);
    const writer =
      written.find((entry) => entry.record.proc !== "renderer")?.record.proc ??
      written[0].record.proc;
    const instances = [];
    for (const entry of written) {
      if (instances.length === 0 || entry.record.seq === 1) instances.push([]);
      instances.at(-1).push(entry);
    }
    // Within one instance seq, not a wall clock that may step back, is order.
    for (const instance of instances) {
      instance.sort((x, y) => x.record.seq - y.record.seq);
      for (let index = 1; index < instance.length; index++) {
        const previous = instance[index - 1].record.seq;
        const { record, time } = instance[index];
        if (record.seq <= previous + 1) continue;
        gaps.push({
          session: record.session,
          proc: writer,
          pid: record.pid,
          first: previous + 1,
          last: record.seq - 1,
          time,
          ts: record.ts,
          dropped:
            record.event === "log.dropped" &&
            record.fields?.count === record.seq - previous - 1,
        });
      }
    }
  }
  return gaps;
}

function streamMatches(filters, session, proc, pid) {
  return (
    (filters.session.length === 0 || filters.session.includes(session)) &&
    (filters.proc.length === 0 || filters.proc.includes(proc)) &&
    (filters.pid.length === 0 || filters.pid.includes(pid))
  );
}

function recordMatches(filters, record) {
  const id = (value) => (Number.isInteger(value) ? value : null);
  return (
    (filters.event.length === 0 ||
      filters.event.some(
        (name) => record.event === name || record.event.startsWith(`${name}.`),
      )) &&
    (filters.task.length === 0 ||
      filters.task.includes(id(record.fields?.task_id))) &&
    (filters.run.length === 0 ||
      filters.run.includes(id(record.fields?.run_id))) &&
    (filters.level === null ||
      levels.indexOf(record.level) >= levels.indexOf(filters.level))
  );
}

/**
 * Merges and filters the records. Sessions come in order of their first
 * record; within a session the timeline follows ts, then seq.
 */
export function timeline(records, gaps, filters) {
  const first = new Map();
  for (const entry of records) {
    const session = entry.record.session;
    if (!first.has(session) || entry.time < first.get(session))
      first.set(session, entry.time);
  }
  const items = [];
  for (const entry of records) {
    const { record } = entry;
    if (!streamMatches(filters, record.session, record.proc, record.pid))
      continue;
    if (record.event !== "log.dropped" && !recordMatches(filters, record))
      continue;
    items.push({ kind: "record", ...entry });
  }
  for (const gap of gaps)
    if (streamMatches(filters, gap.session, gap.proc, gap.pid))
      items.push({ kind: "gap", gap, time: gap.time });
  const order = (item) =>
    item.kind === "gap"
      ? [item.gap.session, item.gap.pid, item.gap.first - 0.5]
      : [item.record.session, item.record.pid, item.record.seq];
  return items.sort((a, b) => {
    const [sessionA, pidA, seqA] = order(a);
    const [sessionB, pidB, seqB] = order(b);
    if (sessionA !== sessionB)
      return (
        first.get(sessionA) - first.get(sessionB) ||
        (sessionA < sessionB ? -1 : 1)
      );
    return a.time - b.time || pidA - pidB || seqA - seqB;
  });
}

function formatValue(value) {
  if (typeof value === "string" && /^[\w.:/@+-]+$/.test(value)) return value;
  return JSON.stringify(value);
}

export function formatRecord(record) {
  const fields = Object.entries(record.fields ?? {})
    .map(([key, value]) => `${key}=${formatValue(value)}`)
    .join(" ");
  const mark = record.event === "log.dropped" ? "!! " : "";
  return `${mark}${record.ts} ${record.proc}:${record.pid} #${record.seq} ${(record.level ?? "?").padEnd(5)} ${record.event}${fields ? ` ${fields}` : ""}`;
}

export function formatGap(gap) {
  const count = gap.last - gap.first + 1;
  const range =
    gap.first === gap.last ? `${gap.first}` : `${gap.first}..${gap.last}`;
  return `!! ${gap.ts} ${gap.proc}:${gap.pid} seq gap: ${range} missing (${count})${gap.dropped ? ", reported by log.dropped" : ""}`;
}

function summary(result, gaps) {
  const explained = gaps.filter((gap) => gap.dropped).length;
  const dropped = result.records.filter(
    (entry) => entry.record.event === "log.dropped",
  ).length;
  return `${result.records.length} records, ${dropped} log.dropped, ${gaps.length} seq gaps (${explained} reported by log.dropped), ${result.badLines} bad lines skipped`;
}

export function parseFilters(values) {
  const integers = (list, name) =>
    (list ?? []).map((value) => {
      if (!/^\d+$/.test(value)) throw new Error(`--${name} needs a number`);
      return Number(value);
    });
  if (values.level !== undefined && !levels.includes(values.level))
    throw new Error(`--level must be one of ${levels.join(", ")}`);
  return {
    session: values.session ?? [],
    proc: values.proc ?? [],
    pid: integers(values.pid, "pid"),
    event: values.event ?? [],
    task: integers(values.task, "task"),
    run: integers(values.run, "run"),
    level: values.level ?? null,
  };
}

export function main(argv, out = process.stdout, err = process.stderr) {
  let parsed;
  try {
    parsed = parseArgs({
      args: argv,
      allowPositionals: true,
      options: {
        session: { type: "string", multiple: true },
        proc: { type: "string", multiple: true },
        pid: { type: "string", multiple: true },
        event: { type: "string", multiple: true },
        task: { type: "string", multiple: true },
        run: { type: "string", multiple: true },
        level: { type: "string" },
        json: { type: "boolean" },
        help: { type: "boolean", short: "h" },
      },
    });
  } catch (error) {
    err.write(`${error.message}\n\n${usage}\n`);
    return 2;
  }
  if (parsed.values.help || parsed.positionals.length === 0) {
    (parsed.values.help ? out : err).write(`${usage}\n`);
    return parsed.values.help ? 0 : 2;
  }
  let filters;
  try {
    filters = parseFilters(parsed.values);
  } catch (error) {
    err.write(`${error.message}\n`);
    return 2;
  }
  let result;
  try {
    result = readInputs(parsed.positionals);
  } catch (error) {
    err.write(`${error.message}\n`);
    return 1;
  }
  const gaps = findGaps(result.records);
  const items = timeline(result.records, gaps, filters);
  if (parsed.values.json) {
    for (const item of items)
      if (item.kind === "record") out.write(`${item.line}\n`);
    err.write(`${summary(result, gaps)}\n`);
    for (const gap of gaps) err.write(`${formatGap(gap)}\n`);
    return 0;
  }
  let session = null;
  for (const item of items) {
    const current =
      item.kind === "gap" ? item.gap.session : item.record.session;
    if (current !== session) {
      session = current;
      out.write(`== session ${session}\n`);
    }
    out.write(
      `${item.kind === "gap" ? formatGap(item.gap) : formatRecord(item.record)}\n`,
    );
  }
  out.write(`-- ${summary(result, gaps)}\n`);
  return 0;
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href)
  process.exitCode = main(process.argv.slice(2));
