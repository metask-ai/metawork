import { readFileSync } from "node:fs";
// Renderer fixtures still describe a Run's Tool records as `tools`. The task
// page carries only their summary and file references, and the records arrive
// in pages. These helpers derive both the way the Host does.
import {
  RunToolsCache,
  runToolsKey,
} from "../../frontend/src/features/tasks/run-tools.ts";

const revisions = new Map();
/** Grows with each new state of the listed records, like the Host's revision:
 * the Renderer reads again only for a newer one. */
function recordsRevision(tools) {
  const records = JSON.stringify(tools);
  if (!revisions.has(records)) revisions.set(records, revisions.size + 1);
  return String(revisions.get(records));
}

function byOrder(left, right) {
  const a = BigInt(left.order ?? "0");
  const b = BigInt(right.order ?? "0");
  return a < b ? -1 : a > b ? 1 : 0;
}

// Product checks these names against toolKind. Inferring them from the
// Renderer catalog would disguise a missing wire kind as "other".
export const processToolsFixture = JSON.parse(
  readFileSync(
    new URL(
      "../../frontend/src/contracts/__fixtures__/process-tools.fixture",
      import.meta.url,
    ),
    "utf8",
  ),
);
/** What the record of a failed Host tool holds: the tool's answer in
 * AgentCore's envelope, and beside it the answer as the Host unwraps it. */
export function failedAnswer(detail) {
  const envelope = JSON.parse(processToolsFixture.stoppedTool.content);
  envelope.error.detail = detail;
  return { content: JSON.stringify(envelope), errorDetail: detail };
}
const hostKinds = new Map(Object.entries(processToolsFixture.kinds));

function fixtureKind(name = "") {
  if (name.startsWith("mcp__")) return "mcp";
  return hostKinds.get(name) ?? "other";
}

const fileKinds = new Set(["read", "write", "edit"]);
const changes = (kind) => kind === "write" || kind === "edit";
/** The one file a record names, as the Host reads it from its references. */
function stepFile(tool) {
  const paths = new Set(
    (tool.fileRefs ?? []).map((reference) => reference.displayPath),
  );
  return paths.size === 1 ? [...paths][0] : null;
}
/** What a group's calls achieved, a file once under its first call. */
function completedSteps(group) {
  const completed = {};
  const changedFiles = [];
  const seen = new Set();
  let named = true;
  for (const tool of group) {
    if (tool.state !== "completed") continue;
    const kind = fixtureKind(tool.name);
    const path = fileKinds.has(kind) ? stepFile(tool) : null;
    if (path !== null) {
      const key = `${changes(kind)}:${path}`;
      if (seen.has(key)) continue;
      seen.add(key);
    }
    completed[kind] = (completed[kind] ?? 0) + 1;
    if (!changes(kind)) continue;
    if (path === null) named = false;
    else changedFiles.push({ kind, path });
  }
  return {
    completed,
    changedFiles: named && changedFiles.length <= 2 ? changedFiles : [],
  };
}

/** The Run as a task page carries it: summary and references, no records. */
export function withToolSummary(run) {
  const tools = (run.tools ?? [])
    .map((tool, i) => ({ ...tool, order: tool.order ?? String(i + 1) }))
    .sort(byOrder);
  const segments = [];
  // Calls after the same text are one group, however many they are.
  const textOf = (tool) => tool.afterOutputCount ?? 0;
  for (const text of new Set(tools.map(textOf))) {
    const group = tools.filter((tool) => textOf(tool) === text);
    const counts = {};
    for (const tool of group) {
      const kind = fixtureKind(tool.name);
      counts[kind] = (counts[kind] ?? 0) + 1;
    }
    const open = group.filter((tool) => tool.state === "running");
    const running = run.terminal ? [] : open;
    const describe = (tool) => ({
      order: tool.order,
      kind: fixtureKind(tool.name),
      connectorNamespace: tool.connectorNamespace ?? null,
      target:
        tool.mcpToolName ??
        tool.presentation?.target ??
        tool.presentation?.query ??
        tool.bash?.description ??
        tool.bash?.command ??
        null,
    });
    segments.push({
      afterOutputCount: text,
      firstOrder: group[0].order,
      lastOrder: group.at(-1).order,
      tools: counts,
      ...completedSteps(group),
      lastTool: { ...describe(group.at(-1)), state: group.at(-1).state },
      failed: group.filter((tool) => tool.state === "failed").length,
      unfinished: run.terminal ? open.length : 0,
      thinking: 0,
      thinkingElapsedMs: "0",
      runningCount: running.length,
      running: running.length
        ? {
            ...describe(running[0]),
            startedAtMs: null,
          }
        : null,
    });
  }
  const candidates = [];
  for (const tool of tools)
    tool.fileRefs.forEach((reference, index) => {
      if (reference.displayPath)
        candidates.push({ order: BigInt(tool.order ?? "0"), index, reference });
    });
  candidates.sort((left, right) =>
    left.order === right.order
      ? right.index - left.index
      : left.order > right.order
        ? -1
        : 1,
  );
  const seen = new Set();
  const links = [];
  for (const { reference } of candidates) {
    if (seen.has(reference.displayPath)) continue;
    seen.add(reference.displayPath);
    links.push({ ...reference, path: reference.path ?? reference.displayPath });
  }
  // Records listed by the fixture decide the summary; otherwise keep the
  // Host's. The listed records stay on the object for the page cache.
  const derived = run.tools !== undefined || !run.toolLog;
  return {
    elapsedMs: null,
    ...run,
    process: derived
      ? {
          revision: recordsRevision(tools),
          segments,
        }
      : (run.process ?? { revision: "0", segments: [] }),
    toolLog: derived
      ? {
          count: String(tools.length),
          revision: recordsRevision(tools),
        }
      : run.toolLog,
    fileReferences:
      derived || !run.fileReferences
        ? { links, linksComplete: true }
        : run.fileReferences,
  };
}

/** The Run as the wire carries it: task-page shape without listed records. */
export function wireRunWithToolSummary(run) {
  const { tools: _records, ...wire } = withToolSummary(run);
  return wire;
}

/** A Task whose Runs are in task-page shape. */
export function withToolSummaries(task) {
  return { ...task, runs: task.runs.map(withToolSummary) };
}

/**
 * Pages already read for each Run of a Task that lists records, as the view
 * caches them under that Task and security epoch.
 */
export function runToolsCacheFor(task, securityEpoch) {
  const cache = new RunToolsCache();
  for (const run of task?.runs ?? []) {
    if (!run.tools?.length) continue;
    const { process } = withToolSummary(run);
    for (const segment of process.segments) {
      cache.set(
        runToolsKey(task.id, run.id, securityEpoch) + ":" + segment.firstOrder,
        {
          revision: process.revision,
          status: "ready",
          entries: [...run.tools]
            .sort(byOrder)
            .filter(
              (tool) =>
                BigInt(tool.order) >= BigInt(segment.firstOrder) &&
                BigInt(tool.order) <= BigInt(segment.lastOrder),
            ),
        },
      );
    }
  }
  return cache;
}

/** A Tool page loader answering from the fixture's records. */
export function runToolsLoaderFor(runs, securityEpoch = "1") {
  return async (taskId, runId, afterOrder) => {
    const run = runs.find((entry) => entry.id === runId);
    const tools = [...(run?.tools ?? [])]
      .sort(byOrder)
      .filter((tool) => BigInt(tool.order) > BigInt(afterOrder));
    return {
      generation: "1",
      requestId: "1",
      state: run ? "ready" : "missing",
      securityEpoch,
      revision: run ? withToolSummary(run).process.revision : "0",
      total: String(run?.tools?.length ?? 0),
      entries: tools,
      nextAfterOrder: null,
    };
  };
}
