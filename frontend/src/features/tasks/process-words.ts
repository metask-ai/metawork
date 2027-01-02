import type {
  ProcessStep,
  ProcessToolKind,
  ToolView,
} from "../../contracts/contracts.ts";
import { processToolKinds } from "../../contracts/contracts.ts";
import {
  connectorToolName,
  isConnectorTool,
  type ConnectorNames,
} from "../../components/connector-tool-name.ts";
import { memoryToolSummary } from "../../components/MemoryToolCards.tsx";
import { scheduledTasksToolSummary } from "../../components/ScheduledTaskCards.tsx";
import type { I18nValue } from "../../i18n/context.ts";
import type { ProcessSegment } from "./assistant-output.ts";
import { fileName } from "./FileCard.tsx";
import { formatElapsedDuration } from "./run-presentation.ts";

type Translate = I18nValue["t"];

/**
 * What a step does, said the same way while it runs and once it ended: only
 * its motion and what became of it change, so a row never rewords itself.
 */
export type StepWords = {
  verb: string;
  /** What it does it to; a file by its name alone. */
  object: string | null;
  /** The file's whole path, or the whole text of an object cut short. */
  full: string | null;
};

export function stepText({ verb, object }: StepWords): string {
  return [verb, object].filter(Boolean).join(" ");
}

/** A line shows this much of an object, and its hint this much more. */
const shownObjectLength = 160;
const hintedObjectLength = 1024;
function cut(text: string, length: number): string {
  return text.length > length ? `${text.slice(0, length)}…` : text;
}

function firstLine(text: string): string {
  return text.split(/\r?\n/).find((line) => line.trim()) ?? text;
}

function hostOf(url: string): string {
  try {
    return new URL(url).hostname || url;
  } catch {
    return url;
  }
}

function said(verb: string, object: string, full = object): StepWords {
  return {
    verb,
    object: cut(object, shownObjectLength),
    full: cut(full, hintedObjectLength),
  };
}

function words(
  kind: ProcessToolKind,
  target: string | null,
  t: Translate,
): StepWords {
  const verb = t(`process.${kind}.step`);
  if (!target) return { verb, object: null, full: null };
  if (kind === "knowledge")
    return said(verb, t("knowledge.quoted", { name: target }));
  switch (kind) {
    // A command reads as the model described it, or as it is: another verb
    // before it would say the same thing twice.
    case "bash":
      return said("", firstLine(target), target);
    case "read":
    case "write":
    case "edit":
    case "view_image":
    case "deliver_file":
      return said(verb, fileName(target), target);
    case "web_fetch":
      return said(verb, hostOf(target), target);
    // These name an internal id, which tells a reader nothing.
    case "bash_output":
    case "kill_shell":
    case "memory":
      return { verb, object: null, full: null };
    default:
      // The tool waits for as long as the component takes: its card's name.
      if (kind === "other" && target === "LoadPythonRuntime")
        return said(verb, t("office.request.title"));
      // Reading one starts none, so it is not called what its card is.
      if (kind === "other" && target === "SeparateTask")
        return said(verb, t("separate.step"));
      return said(verb, target);
  }
}

/** A step the Host names in a group's summary. */
export function stepWords(
  step: Pick<ProcessStep, "kind" | "target" | "connectorNamespace">,
  names: ConnectorNames,
  t: Translate,
): StepWords {
  return words(
    step.kind,
    step.kind === "mcp"
      ? connectorToolName(step.target, step.connectorNamespace, names, t)
      : step.target,
    t,
  );
}

export function kindOf(tool: ToolView): ProcessToolKind {
  if (isConnectorTool(tool)) return "mcp";
  if (tool.name === "PresentFiles") return "deliver_file";
  if (tool.name === "ManageScheduledTasks") return "scheduled_tasks";
  if (tool.name === "ManageMemory") return "memory";
  if (tool.name === "SearchKnowledge") return "knowledge";
  const normalized = tool.name
    .replace(/([a-z])([A-Z])/g, "$1_$2")
    .toLowerCase();
  return processToolKinds.find((kind) => kind === normalized) ?? "other";
}

/** The one file a record names, by the path the reply names files with. */
export function recordedFile(tool: ToolView): string | null {
  const paths = new Set(
    tool.fileRefs.map((reference) => reference.displayPath),
  );
  return paths.size === 1 ? [...paths][0]! : null;
}

function presentationTarget(tool: ToolView): string | null {
  const presentation = tool.presentation;
  switch (presentation?.kind) {
    case "read":
    case "write":
    case "edit":
    case "skill":
      return presentation.target;
    case "glob":
    case "grep":
      return presentation.pattern;
    case "web_search":
      return presentation.query;
    case "web_fetch":
      return presentation.url;
    case "knowledge":
      return presentation.result?.space ?? null;
    default:
      return null;
  }
}

/** A step from its own record, which may say more than its summary does. */
export function recordWords(
  tool: ToolView,
  names: ConnectorNames,
  t: Translate,
): StepWords {
  const kind = kindOf(tool);
  // The result says what was done, in words of its own.
  const done =
    tool.presentation?.kind === "scheduled_tasks"
      ? scheduledTasksToolSummary(tool.presentation, t)
      : tool.presentation?.kind === "memory"
        ? memoryToolSummary(tool.presentation, t)
        : null;
  if (done) return said("", done);
  if (kind === "mcp") {
    const name = connectorToolName(
      tool.mcpToolName,
      tool.connectorNamespace,
      names,
      t,
    );
    return words(kind, [name, tool.progress].filter(Boolean).join(" · "), t);
  }
  if (kind === "view_image" && tool.progress)
    return said(t("process.view_image.step"), tool.progress);
  if (kind === "skill") return words(kind, presentationTarget(tool), t);
  if (kind === "other") return words(kind, tool.name, t);
  return words(
    kind,
    tool.bash?.description ||
      tool.bash?.command ||
      recordedFile(tool) ||
      presentationTarget(tool) ||
      tool.progress ||
      null,
    t,
  );
}

/** What a group's line says first: what it changed, then what it ran, then
 * what it looked up. The order never moves as steps add up. */
const summaryOrder = [
  "write",
  "edit",
  "generate_image",
  "generate_video",
  "generate_audio",
  "scheduled_tasks",
  "memory",
  "manage_mcp",
  "bash",
  "mcp",
  "skill",
  "knowledge",
  "web_search",
  "web_fetch",
  "read",
  "view_image",
  "glob",
  "grep",
  "bash_output",
  "kill_shell",
  "other",
  // Handing a file over is its card, so no line counts it.
] as const satisfies readonly Exclude<ProcessToolKind, "deliver_file">[];

/** Part of a group's line; the files it names open their changes. */
export type SummaryPart = { text: string; files?: readonly string[] };

/**
 * What a stretch of work did, once it ended. A failure is said only when the
 * work stopped on it: one it went on from needs nobody. Null when all it did
 * reads elsewhere (a file handed over is its card).
 */
export function groupSummary(
  segment: ProcessSegment,
  cards: ReadonlySet<string>,
  names: ConnectorNames,
  t: Translate,
  /** The steps it stopped on read right below, each with its reason. */
  stoppedBelow = false,
  /** Whether the last step failed or was stopped is told below alone. */
  toldBelow = false,
): { kind: ProcessToolKind; parts: SummaryPart[] } | null {
  const { completed, changedFiles, lastTool } = segment;
  if (!lastTool) return null;
  const parts: SummaryPart[] = [];
  const count = (kind: ProcessToolKind, n: number): SummaryPart => ({
    text: t(`process.${kind}.${n === 1 ? "one" : "count"}`, { n }),
  });
  let lead: ProcessToolKind | null = null;
  // One call reads as what it did, once that is known.
  const last = stepWords(lastTool, names, t);
  const alone =
    last.object !== null &&
    Object.values(segment.tools).reduce((sum, n) => sum + n, 0) === 1;
  for (const kind of summaryOrder) {
    const n = completed[kind];
    if (!n) continue;
    lead ??= kind;
    const files = changedFiles.filter((file) => file.kind === kind);
    // A file whose card reads below is named there.
    if (files.length && !files.some((file) => cards.has(file.path)))
      parts.push({
        text: t(`process.${kind}.step`),
        files: files.map((file) => file.path),
      });
    else if (alone && kind !== "write" && kind !== "edit")
      parts.push({ text: stepText(last) });
    else parts.push(count(kind, n));
  }
  if (segment.runningCount)
    parts.push({
      text: t("process.still_running", { n: segment.runningCount }),
    });
  if (stoppedBelow && lead) return { kind: lead, parts };
  if (segment.unfinished)
    parts.push({ text: t("process.unfinished", { n: segment.unfinished }) });
  if (lastTool.state === "failed")
    parts.push({
      text: toldBelow
        ? stepText(last)
        : t("process.stopped_on_failure", { step: stepText(last) }),
    });
  else if (!parts.length && segment.failed)
    parts.push({ text: t("process.failed", { n: segment.failed }) });
  return parts.length ? { kind: lead ?? lastTool.kind, parts } : null;
}

export function summaryText(parts: readonly SummaryPart[], t: Translate) {
  return parts
    .map(({ text, files }) =>
      files
        ? `${text} ${files.map(fileName).join(t("process.file_separator"))}`
        : text,
    )
    .join(" · ");
}

export function durationText(
  locale: I18nValue["locale"],
  milliseconds: bigint,
  t: Translate,
): string {
  const seconds = milliseconds / 1000n;
  if (seconds === 0n) return t("process.less_second");
  if (seconds === 1n) return t("process.one_second");
  return seconds < 60n
    ? t("process.seconds", { n: String(seconds) })
    : formatElapsedDuration(locale, seconds);
}
