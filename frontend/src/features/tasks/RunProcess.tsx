import {
  useEffect,
  useId,
  useLayoutEffect,
  useRef,
  useState,
  type ReactNode,
} from "react";

import type {
  RunActivity,
  RunFileChanges,
  ProcessStep,
  ProcessToolKind,
  ToolView,
} from "../../contracts/contracts.ts";
import {
  connectorToolName,
  isConnectorTool,
  toolDisplayName,
  type ConnectorNames,
} from "../../components/connector-tool-name.ts";
import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n, type I18nValue, type MessageId } from "../../i18n/context.ts";
import { formatInteger } from "../../i18n/formatters.ts";
import { scheduledTasksToolSummary } from "../../components/ScheduledTaskCards.tsx";
import {
  memoryToolHasDetails,
  memoryToolSummary,
} from "../../components/MemoryToolCards.tsx";
import { runElapsedSeconds, type RunPresentation } from "./run-presentation.ts";
import { useProcessGroup, type RunToolSource } from "./run-tools.ts";
import type { ProcessSegment } from "./assistant-output.ts";
import { processToolKinds } from "../../contracts/contracts.ts";
import { ToolDetailView } from "./ToolDetailView.tsx";
import { toolFailure } from "./tool-failure.ts";

function toolActivityMessage(name: string | null): MessageId | null {
  switch (name) {
    case "read":
    case "glob":
    case "grep":
    case "web_search":
    case "web_fetch":
      return "run.activity.inspecting_workspace";
    case "write":
    case "edit":
      return "run.activity.updating_content";
    case "bash":
    case "bash_output":
    case "kill_shell":
      return "run.activity.running_operation";
    default:
      return null;
  }
}

function activityMessage(
  activity: RunActivity,
  runningToolName: string | null,
): MessageId {
  switch (activity.kind) {
    case "queued":
      return "run.activity.queued";
    case "starting":
      return "run.activity.starting";
    case "waiting_model":
      return "run.activity.waiting_model";
    case "thinking":
      return "run.activity.thinking";
    case "writing_response":
      return "run.activity.writing_response";
    case "executing_tools":
      return (
        (activity.inFlight === "1" && toolActivityMessage(runningToolName)) ||
        (activity.inFlight === null
          ? "run.activity.executing_tools"
          : activity.inFlight === "1"
            ? "run.activity.tool_running_one"
            : "run.activity.tool_running_many")
      );
    case "retrying_provider":
      return "run.activity.retrying_provider";
    case "waiting_user":
      return "task.phase.waiting_ui";
    case "compacting_context":
      return "run.activity.compacting_context";
    case "finalizing":
      return "run.activity.finishing";
    case "stopping":
      return "task.phase.stopping";
  }
}

function activityDetail(
  activity: RunActivity,
  locale: I18nValue["locale"],
  t: I18nValue["t"],
): string | null {
  if (
    activity.kind === "retrying_provider" &&
    activity.attempt &&
    activity.max &&
    activity.delayMs
  ) {
    const values = {
      attempt: formatInteger(locale, BigInt(activity.attempt)),
      max: formatInteger(locale, BigInt(activity.max)),
      delay: formatInteger(locale, BigInt(activity.delayMs)),
    };
    return t(
      activity.delayMs === "0"
        ? "run.activity.retry_detail_now"
        : "run.activity.retry_detail",
      values,
    );
  }
  return null;
}

function toolDetailAvailable(tool: ToolView): boolean {
  if (tool.errorDetail || tool.isError)
    return Boolean(
      tool.errorDetail ||
      tool.content ||
      tool.contentTruncated ||
      tool.redacted,
    );
  switch (tool.presentation?.kind) {
    case "write":
    case "edit":
    case "kill_shell":
    case "web_search":
      return false;
    case "read":
    case "glob":
    case "grep":
      return Boolean(
        tool.content ||
        tool.contentTruncated ||
        tool.redacted ||
        (tool.presentation.kind === "read" &&
          (tool.presentation.offset || tool.presentation.limit)),
      );
    case "bash_output":
      return Boolean(
        tool.presentation.result || tool.contentTruncated || tool.redacted,
      );
    case "web_fetch":
      return Boolean(
        tool.presentation.result ||
        tool.presentation.prompt ||
        tool.contentTruncated ||
        tool.redacted,
      );
    case "scheduled_tasks":
      return tool.presentation.result !== null;
    case "memory":
      // Only a write opens: the note's text as the store wrote it.
      return memoryToolHasDetails(tool.presentation);
  }
  if (tool.name === "Edit" || tool.name === "Write") return false;
  return Boolean(
    tool.bash?.command != null ||
    tool.bash?.result != null ||
    tool.input ||
    tool.content ||
    tool.inputTruncated ||
    tool.contentTruncated ||
    tool.redacted,
  );
}

function toolPresentationSummary(tool: ToolView): string | null {
  const presentation = tool.presentation;
  if (!presentation) return null;
  switch (presentation.kind) {
    case "read":
    case "write":
    case "edit":
      return presentation.target;
    case "glob":
    case "grep":
      return presentation.pattern;
    case "bash_output":
    case "kill_shell":
      return presentation.jobId;
    case "web_search":
      return presentation.query;
    case "web_fetch":
      return presentation.url;
    case "scheduled_tasks":
    case "memory":
      return null;
  }
}

function fileMutationAuditPath(
  tool: ToolView,
  fileChanges: RunFileChanges | null,
): string | null {
  if ((tool.name !== "Edit" && tool.name !== "Write") || !fileChanges)
    return null;
  const referencePaths = new Set(
    tool.fileRefs.map((reference) => reference.displayPath),
  );
  if (referencePaths.size !== 1) return null;
  const matchingPaths = new Set(
    fileChanges.changes
      .map((change) => change.displayPath)
      .filter((path) => referencePaths.has(path)),
  );
  return matchingPaths.size === 1 ? [...matchingPaths][0]! : null;
}

function toolSummary(
  tool: ToolView,
  name: string,
  t: I18nValue["t"],
): string | null {
  const fileNames = tool.fileRefs
    .map((reference) => reference.displayPath)
    .join(", ");
  const summary =
    (isConnectorTool(tool) &&
      [name, tool.progress].filter(Boolean).join(" · ")) ||
    (tool.presentation?.kind === "scheduled_tasks" &&
      scheduledTasksToolSummary(tool.presentation, t)) ||
    (tool.presentation?.kind === "memory" &&
      memoryToolSummary(tool.presentation, t)) ||
    (tool.name === "ViewImage" && tool.progress) ||
    tool.bash?.description ||
    tool.bash?.command ||
    fileNames ||
    toolPresentationSummary(tool) ||
    tool.progress;
  if (!summary) return null;
  return summary.length > 160 ? `${summary.slice(0, 160)}…` : summary;
}

function ProcessHeader({
  active,
  title,
  detail,
  expanded = false,
  controls,
  onToggle,
}: {
  active: boolean;
  title: ReactNode;
  detail?: ReactNode;
  expanded?: boolean;
  controls?: string;
  onToggle?: () => void;
}) {
  const content = (
    <>
      <span className="run-process-mark" aria-hidden="true" />
      <span
        className="run-process-heading"
        aria-live={active ? "polite" : undefined}
        aria-atomic={active ? "true" : undefined}
      >
        <strong>{title}</strong>
        {detail && <small>{detail}</small>}
      </span>
      {onToggle && (
        <span className="run-process-chevron" aria-hidden="true">
          <Icon name="chevron" />
        </span>
      )}
    </>
  );
  return onToggle ? (
    <button
      type="button"
      className="run-process-header focus-ring"
      aria-expanded={expanded}
      aria-controls={expanded ? controls : undefined}
      onClick={onToggle}
    >
      {content}
    </button>
  ) : (
    <div className="run-process-header">{content}</div>
  );
}

export function RunElapsed({
  elapsedMs,
  receivedAt,
  synchronized,
}: {
  elapsedMs: string;
  receivedAt: number;
  synchronized: boolean;
}) {
  const { locale, t } = useI18n();
  const [now, setNow] = useState(() =>
    synchronized ? performance.now() : receivedAt,
  );
  useEffect(() => {
    if (!synchronized) return;
    const interval = window.setInterval(() => setNow(performance.now()), 1000);
    return () => window.clearInterval(interval);
  }, [synchronized]);
  const duration = formatElapsedDuration(
    locale,
    runElapsedSeconds(elapsedMs, receivedAt, now),
  );
  // Outside the live region: elapsed seconds are not progress.
  return (
    <small className="run-process-elapsed" aria-live="off">
      {t("run.elapsed", { duration })}
    </small>
  );
}

export function formatElapsedDuration(
  locale: I18nValue["locale"],
  seconds: bigint,
): string {
  return `${formatInteger(locale, seconds / 60n)}:${String(seconds % 60n).padStart(2, "0")}`;
}

/** A failed call of a connector's tool, with its own alias in the reason
 * replaced by the name it is shown under. Text it sent or got back may hold
 * other aliases, which are the user's data. */
function namedFailure(tool: ToolView, name: string): ToolView {
  if (tool.state !== "failed" || !isConnectorTool(tool)) return tool;
  const named = (text: string) => text.replaceAll(tool.name, () => name);
  return {
    ...tool,
    errorDetail: tool.errorDetail && named(tool.errorDetail),
    content: named(tool.content),
  };
}

function ProcessTool({
  tool: recorded,
  connectorNames,
  terminal,
  auditPath,
  expanded,
  onExpandedChange,
  onReviewFileChanges,
}: {
  tool: ToolView;
  connectorNames: ConnectorNames;
  terminal: boolean;
  auditPath: string | null;
  expanded: boolean;
  onExpandedChange: (expanded: boolean) => void;
  onReviewFileChanges?: (
    displayPath: string,
    opener: HTMLButtonElement,
  ) => void;
}) {
  const { t } = useI18n();
  const detailId = useId();
  const name = toolDisplayName(recorded, connectorNames, t);
  const tool = namedFailure(recorded, name);
  const elapsed = BigInt(tool.elapsedMs);
  const hasDetails = toolDetailAvailable(tool);
  const summary = toolSummary(tool, name, t);
  const kind = tool.presentation?.kind ?? kindOf(tool);
  const incomplete = terminal && tool.state === "running";
  const verb = incomplete
    ? t("process.incomplete")
    : t(keyFor(kind, tool.state));
  const why = toolFailure(tool, kind);
  const failure =
    why && ("text" in why ? why.text : t(why.message, why.values));
  const content = (
    <>
      <span className="run-process-tool-mark" aria-hidden="true" />
      <span className="run-process-tool-label">
        <span className="run-process-tool-name">{verb}</span>
        {auditPath && onReviewFileChanges && !hasDetails ? (
          <button
            type="button"
            className="run-process-tool-audit-link focus-ring"
            aria-label={t("file_changes.review_file", { path: auditPath })}
            onClick={(event) =>
              onReviewFileChanges(auditPath, event.currentTarget)
            }
          >
            {auditPath}
          </button>
        ) : summary ? (
          <span className="run-process-tool-description" title={summary}>
            {summary}
          </span>
        ) : null}
      </span>
      <span className="run-process-tool-meta">
        {tool.presentation?.kind === "edit" &&
          tool.presentation.lineChanges && (
            <span>
              +{tool.presentation.lineChanges.added} −
              {tool.presentation.lineChanges.removed}
            </span>
          )}
        {failure && !expanded && (
          <span className="run-process-tool-failure" title={failure}>
            {failure}
          </span>
        )}
        {tool.state !== "running" &&
          elapsed > 0n &&
          (kind === "bash" || elapsed >= 1000n) && (
            <span>{durationLabel(elapsed, t)}</span>
          )}
        {hasDetails && (
          <span className="run-process-tool-chevron" aria-hidden="true">
            <Icon name="chevron" />
          </span>
        )}
      </span>
    </>
  );

  return (
    <li data-state={incomplete ? "unfinished" : tool.state}>
      {hasDetails ? (
        <button
          type="button"
          className="run-process-tool focus-ring"
          aria-label={t("run.process.toggle_tool", { name })}
          aria-expanded={expanded}
          aria-controls={expanded ? detailId : undefined}
          onClick={() => onExpandedChange(!expanded)}
        >
          {content}
        </button>
      ) : (
        <div className="run-process-tool">{content}</div>
      )}
      {hasDetails && expanded && (
        <ToolDetailView id={detailId} tool={tool} name={name} />
      )}
    </li>
  );
}

function kindOf(tool: ToolView): ProcessToolKind {
  if (isConnectorTool(tool)) return "mcp";
  const normalized = tool.name
    .replace(/([a-z])([A-Z])/g, "$1_$2")
    .toLowerCase();
  return processToolKinds.find((kind) => kind === normalized) ?? "other";
}
function keyFor(
  kind: ProcessToolKind,
  state: "completed" | "failed" | "running" | "count" | "one",
): MessageId {
  return `process.${kind}.${state}`;
}
/** What a process line says after its verb. */
function targetLabel(
  {
    kind,
    target,
    connectorNamespace,
  }: Pick<ProcessStep, "kind" | "target" | "connectorNamespace">,
  names: ConnectorNames,
  t: I18nValue["t"],
) {
  if (kind === "mcp")
    return connectorToolName(target, connectorNamespace, names, t);
  if (kind === "web_fetch" && target) {
    try {
      return new URL(target).hostname || target;
    } catch {
      return target;
    }
  }
  return target;
}
function durationLabel(ms: bigint, t: I18nValue["t"]) {
  const n = ms / 1000n;
  if (n === 0n) return t("process.less_second");
  if (n === 1n) return t("process.one_second");
  return t("process.seconds", { n: String(n) });
}
function groupTitle(
  s: ProcessSegment,
  names: ConnectorNames,
  t: I18nValue["t"],
) {
  const kinds = Object.keys(s.tools) as ProcessToolKind[];
  const count = Object.values(s.tools).reduce((a, b) => a + b, 0);
  if (s.failed || s.unfinished || s.runningCount)
    return [
      t(count === 1 ? "process.one_call" : "process.calls", { n: count }),
      s.failed && t("process.failed", { n: s.failed }),
      s.unfinished && t("process.unfinished", { n: s.unfinished }),
      s.runningCount && t("process.parallel", { n: s.runningCount }),
    ]
      .filter(Boolean)
      .join(" · ");
  if (count === 1 && s.lastTool)
    return [
      t(keyFor(s.lastTool.kind, "completed")),
      targetLabel(s.lastTool, names, t),
    ]
      .filter(Boolean)
      .join(" ");
  if (kinds.length > 2) return t("process.kinds", { n: kinds.length });
  return kinds
    .map((kind) =>
      t(keyFor(kind, s.tools[kind] === 1 ? "one" : "count"), {
        n: s.tools[kind]!,
      }),
    )
    .join(" · ");
}

export function RunStage({
  presentation,
  synchronized,
  requestingStop,
  reviewingPermission,
  runningTool,
  connectorNames,
}: {
  presentation: RunPresentation;
  synchronized: boolean;
  requestingStop: boolean;
  reviewingPermission: boolean;
  runningTool?: ProcessSegment["running"];
  connectorNames: ConnectorNames;
}) {
  const { t, locale } = useI18n();
  const activity = presentation.activity;
  if (!activity) return null;
  // Streaming text shows its own progress. Background review needs no prompt.
  if (
    synchronized &&
    !requestingStop &&
    (activity.kind === "writing_response" ||
      (activity.kind === "waiting_user" && reviewingPermission))
  )
    return null;
  const title = !synchronized
    ? t("run.activity.unsynchronized")
    : requestingStop && activity.kind !== "stopping"
      ? t("run.activity.requesting_stop")
      : activity.kind === "executing_tools" && runningTool
        ? [
            t(keyFor(runningTool.kind, "running")),
            targetLabel(runningTool, connectorNames, t),
          ]
            .filter(Boolean)
            .join(" ")
        : t(
            activityMessage(activity, presentation.runningToolName),
            activity.kind === "executing_tools" && activity.inFlight !== null
              ? { count: formatInteger(locale, BigInt(activity.inFlight)) }
              : undefined,
          );
  return (
    <section className="run-process run-stage" data-active={synchronized}>
      <ProcessHeader
        active={synchronized}
        title={title}
        detail={
          synchronized && !requestingStop && activityDetail(activity, locale, t)
        }
      />
    </section>
  );
}

export function RunProcess({
  segment,
  connectorNames,
  toolSource,
  terminal = false,
  expanded = false,
  onExpandedChange,
  expandedToolIds,
  onToolExpandedChange,
  onRecordsShown,
  fileChanges = null,
  onReviewFileChanges,
}: {
  segment: ProcessSegment;
  connectorNames: ConnectorNames;
  toolSource: RunToolSource;
  terminal?: boolean;
  /**
   * Given while the Run is active: the summary row opens the group to show
   * every call. Only an open group, or one with failed, unfinished or
   * reviewable calls, reads its records.
   */
  expanded?: boolean;
  onExpandedChange?: (open: boolean) => void;
  expandedToolIds: ReadonlySet<string>;
  onToolExpandedChange: (id: string, open: boolean) => void;
  /** Called with the group once the records it was reading show. */
  onRecordsShown?: (group: Element) => void;
  fileChanges?: RunFileChanges | null;
  onReviewFileChanges?: (path: string, opener: HTMLButtonElement) => void;
}) {
  const { t } = useI18n();
  const bodyId = useId();
  const open = onExpandedChange !== undefined && expanded;
  const hasFileAudit = Boolean(
    onReviewFileChanges &&
    fileChanges?.changes.length &&
    (segment.tools.edit || segment.tools.write),
  );
  const showDetails =
    open || hasFileAudit || segment.failed > 0 || segment.unfinished > 0;
  const { page, retry } = useProcessGroup(toolSource, segment, showDetails);
  const loading = showDetails && (!page || page.status === "loading");
  const group = useRef<HTMLElement>(null);
  const wasLoading = useRef(false);
  useLayoutEffect(() => {
    if (wasLoading.current && !loading && group.current)
      onRecordsShown?.(group.current);
    wasLoading.current = loading;
  }, [loading, onRecordsShown]);
  const details = page?.entries.flatMap((entry) => {
    if (!("id" in entry)) return [];
    const auditPath = hasFileAudit
      ? fileMutationAuditPath(entry, fileChanges)
      : null;
    if (
      !open &&
      !auditPath &&
      entry.state !== "failed" &&
      !(terminal && entry.state === "running")
    )
      return [];
    return [{ tool: entry, auditPath }];
  });
  return (
    <section
      ref={group}
      className="run-process run-process-group"
      data-records-loading={loading || undefined}
      data-expanded={onExpandedChange ? open : undefined}
      data-first-order={segment.firstOrder}
    >
      <ProcessHeader
        title={groupTitle(segment, connectorNames, t)}
        active={false}
        expanded={open}
        controls={bodyId}
        onToggle={onExpandedChange && (() => onExpandedChange(!open))}
      />
      {showDetails &&
        (!page || loading ? (
          <p id={bodyId} className="run-process-tools-status" role="status">
            {t("run.process.tools_loading")}
          </p>
        ) : page.status === "error" ? (
          <p id={bodyId} className="run-process-tools-status" role="alert">
            {t("run.process.tools_failed")}{" "}
            <button
              type="button"
              className="run-process-tools-action"
              aria-controls={bodyId}
              onClick={retry}
            >
              {t("run.process.tools_retry")}
            </button>
          </p>
        ) : details && details.length > 0 ? (
          <ul id={bodyId} className="run-process-tools">
            {details.map(({ tool, auditPath }) => (
              <ProcessTool
                key={tool.order}
                tool={tool}
                connectorNames={connectorNames}
                terminal={terminal}
                auditPath={auditPath}
                expanded={expandedToolIds.has(tool.id)}
                onExpandedChange={(open) => onToolExpandedChange(tool.id, open)}
                onReviewFileChanges={onReviewFileChanges}
              />
            ))}
          </ul>
        ) : null)}
    </section>
  );
}
