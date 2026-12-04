import { useEffect, useId, useRef, useState, type ReactNode } from "react";

import type {
  RunActivity,
  RunFileChanges,
  ProcessToolKind,
  RunProcess as ProcessView,
  ThinkingView,
  ToolView,
} from "../../bridge/contracts.ts";
import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n, type I18nValue, type MessageId } from "../../i18n/context.ts";
import { formatInteger } from "../../i18n/formatters.ts";
import { runElapsedSeconds, type RunPresentation } from "./run-presentation.ts";
import { useProcessGroup, type RunToolSource } from "./run-tools.ts";
import type { ProcessSegment } from "./assistant-output.ts";
import { processToolKinds } from "../../bridge/contracts.ts";
import { ToolDetailView } from "./ToolDetailView.tsx";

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

function toolSummary(tool: ToolView): string | null {
  const fileNames = tool.fileRefs
    .map((reference) => reference.displayPath)
    .join(", ");
  const summary =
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
  elapsed,
  collapsible,
  expanded,
  controls,
  onToggle,
}: {
  active: boolean;
  title: ReactNode;
  detail: ReactNode;
  elapsed: ReactNode;
  collapsible: boolean;
  expanded: boolean;
  controls: string;
  onToggle: () => void;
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
      {elapsed}
      {collapsible && (
        <span className="run-process-chevron">
          <Icon name="chevron" />
        </span>
      )}
    </>
  );

  return collapsible ? (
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

function ProcessTool({
  tool,
  terminal,
  fileChanges,
  expanded,
  onExpandedChange,
  onReviewFileChanges,
}: {
  tool: ToolView;
  terminal: boolean;
  fileChanges: RunFileChanges | null;
  expanded: boolean;
  onExpandedChange: (expanded: boolean) => void;
  onReviewFileChanges?: (
    displayPath: string,
    opener: HTMLButtonElement,
  ) => void;
}) {
  const { t } = useI18n();
  const detailId = useId();
  const elapsed = BigInt(tool.elapsedMs);
  const hasDetails = toolDetailAvailable(tool);
  const auditPath = fileMutationAuditPath(tool, fileChanges);
  const summary = toolSummary(tool);
  const kind = tool.presentation?.kind ?? kindForName(tool.name);
  const incomplete = terminal && tool.state === "running";
  const verb = incomplete
    ? t("process.incomplete")
    : t(keyFor(kind, tool.state));
  const failure =
    tool.state === "failed"
      ? tool.bash?.result
        ? t("process.exit", { code: tool.bash.result.exitCode })
        : tool.errorDetail?.split(/\r?\n/)[0]
      : null;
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
        {failure && !expanded && <span>{failure}</span>}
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
          aria-label={t("run.process.toggle_tool", { name: tool.name })}
          aria-expanded={expanded}
          aria-controls={expanded ? detailId : undefined}
          onClick={() => onExpandedChange(!expanded)}
        >
          {content}
        </button>
      ) : (
        <div className="run-process-tool">{content}</div>
      )}
      {hasDetails && expanded && <ToolDetailView id={detailId} tool={tool} />}
    </li>
  );
}

function kindForName(name: string): ProcessToolKind {
  if (name.startsWith("mcp__")) return "mcp";
  const normalized = name.replace(/([a-z])([A-Z])/g, "$1_$2").toLowerCase();
  return processToolKinds.find((kind) => kind === normalized) ?? "other";
}
function keyFor(
  kind: ProcessToolKind,
  state: "completed" | "failed" | "running" | "count" | "one",
): MessageId {
  return `process.${kind}.${state}`;
}
function targetLabel(kind: ProcessToolKind, target: string | null) {
  if (kind === "web_fetch" && target) {
    try {
      return new URL(target).hostname || target;
    } catch {
      return target;
    }
  }
  if (kind === "mcp")
    return target?.replace(/^mcp__/, "").replaceAll("__", " · ");
  return target;
}
function thoughtLabel(ms: string | null, t: I18nValue["t"]) {
  if (ms === null) return t("process.thought_unknown");
  return t("process.thought", { time: durationLabel(BigInt(ms), t) });
}
function durationLabel(ms: bigint, t: I18nValue["t"]) {
  const n = ms / 1000n;
  if (n === 0n) return t("process.less_second");
  if (n === 1n) return t("process.one_second");
  return t("process.seconds", { n: String(n) });
}
function RunningToolTime({
  startedAtMs,
  kind,
}: {
  startedAtMs: string;
  kind: ProcessToolKind;
}) {
  const { t } = useI18n();
  const [now, setNow] = useState(Date.now);
  useEffect(() => {
    const timer = window.setInterval(() => setNow(Date.now()), 1000);
    return () => window.clearInterval(timer);
  }, []);
  const elapsed = BigInt(now) - BigInt(startedAtMs);
  if (elapsed < 0n || (kind !== "bash" && elapsed < 1000n)) return null;
  return (
    <small className="run-process-elapsed" aria-live="off">
      {durationLabel(elapsed, t)}
    </small>
  );
}
function groupTitle(s: ProcessSegment, current: boolean, t: I18nValue["t"]) {
  const kinds = Object.keys(s.tools) as ProcessToolKind[];
  const count = Object.values(s.tools).reduce((a, b) => a + b, 0);
  if (!count) return thoughtLabel(s.thinkingElapsedMs, t);
  if (current && s.running)
    return [
      t(keyFor(s.running.kind, "running")),
      targetLabel(s.running.kind, s.running.target),
      s.runningCount > 1 && t("process.parallel", { n: s.runningCount }),
    ]
      .filter(Boolean)
      .join(" ");
  if (s.failed || s.unfinished || s.runningCount)
    return [
      t(count === 1 ? "process.one_call" : "process.calls", { n: count }),
      s.failed && t("process.failed", { n: s.failed }),
      s.unfinished && t("process.unfinished", { n: s.unfinished }),
      s.runningCount && t("process.parallel", { n: s.runningCount }),
    ]
      .filter(Boolean)
      .join(" · ");
  if (count === 1 && s.firstTool?.target)
    return [
      t(keyFor(s.firstTool.kind, "completed")),
      targetLabel(s.firstTool.kind, s.firstTool.target),
    ].join(" ");
  if (count === 1) return t("process.one_call");
  if (kinds.length > 2) return t("process.kinds", { n: kinds.length });
  return kinds
    .map((kind) =>
      t(keyFor(kind, s.tools[kind] === 1 ? "one" : "count"), {
        n: s.tools[kind]!,
      }),
    )
    .join(" · ");
}
function ThinkingText({ entry }: { entry: ThinkingView }) {
  const { t } = useI18n();
  return (
    <>
      <pre className="run-thinking-text">{entry.text}</pre>
      {(entry.truncated || entry.transportTruncated) && (
        <small>{t("process.truncated")}</small>
      )}
    </>
  );
}
function LiveThinking({ tail }: { tail: string }) {
  const { t } = useI18n();
  const ref = useRef<HTMLPreElement>(null);
  useEffect(() => {
    const node = ref.current;
    if (node) node.scrollTop = node.scrollHeight;
  }, [tail]);
  return (
    <div className="run-live-thinking">
      <strong>{t("process.thinking")}</strong>
      <pre className="run-thinking-text" ref={ref}>
        {tail}
      </pre>
    </div>
  );
}
export function RunStage({
  presentation,
  synchronized,
  requestingStop,
  reviewingPermission,
}: {
  presentation: RunPresentation;
  synchronized: boolean;
  requestingStop: boolean;
  reviewingPermission: boolean;
}) {
  const { t, locale } = useI18n();
  const activity = presentation.activity;
  if (!activity) return null;
  const title = !synchronized
    ? t("run.activity.unsynchronized")
    : requestingStop && activity.kind !== "stopping"
      ? t("run.activity.requesting_stop")
      : activity.kind === "waiting_user" && reviewingPermission
        ? t("task.phase.reviewing")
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
        elapsed={null}
        collapsible={false}
        expanded={false}
        controls=""
        onToggle={() => {}}
      />
    </section>
  );
}
export function RunProcess({
  segment,
  toolSource,
  current = false,
  synchronized = true,
  terminal = false,
  live,
  expanded,
  onExpandedChange,
  expandedToolIds,
  onToolExpandedChange,
  fileChanges = null,
  onReviewFileChanges,
}: {
  segment: ProcessSegment;
  toolSource: RunToolSource;
  current?: boolean;
  synchronized?: boolean;
  terminal?: boolean;
  live?: ProcessView["thinkingLive"];
  expanded: boolean;
  onExpandedChange: (open: boolean) => void;
  expandedToolIds: ReadonlySet<string>;
  onToolExpandedChange: (id: string, open: boolean) => void;
  fileChanges?: RunFileChanges | null;
  onReviewFileChanges?: (path: string, opener: HTMLButtonElement) => void;
}) {
  const { t } = useI18n();
  const bodyId = useId();
  const onlyLive = !!live && !segment.firstTool && segment.thinking === 1;
  const { page, retry } = useProcessGroup(
    toolSource,
    segment,
    expanded && !onlyLive,
  );
  if (onlyLive) return <LiveThinking tail={live.tail} />;
  return (
    <section
      className="run-process run-process-group"
      data-active={current}
      data-expanded={expanded}
      data-first-order={segment.firstOrder}
    >
      <ProcessHeader
        title={groupTitle(segment, current, t)}
        detail={null}
        elapsed={
          current && synchronized && segment.running?.startedAtMs ? (
            <RunningToolTime
              startedAtMs={segment.running.startedAtMs}
              kind={segment.running.kind}
            />
          ) : null
        }
        active={current}
        collapsible
        expanded={expanded}
        controls={bodyId}
        onToggle={() => onExpandedChange(!expanded)}
      />
      {expanded && (
        <div id={bodyId} className="run-process-body">
          {!page || page.status === "loading" ? (
            <p role="status">{t("run.process.tools_loading")}</p>
          ) : page.status === "error" ? (
            <p role="alert">
              {t("run.process.tools_failed")}{" "}
              <button type="button" onClick={retry}>
                {t("run.process.tools_retry")}
              </button>
            </p>
          ) : (
            <ul className="run-process-tools">
              {page.entries.map((entry) =>
                "id" in entry ? (
                  <ProcessTool
                    key={entry.order}
                    tool={entry}
                    terminal={terminal}
                    fileChanges={fileChanges}
                    expanded={expandedToolIds.has(entry.id)}
                    onExpandedChange={(open) =>
                      onToolExpandedChange(entry.id, open)
                    }
                    onReviewFileChanges={onReviewFileChanges}
                  />
                ) : entry.order === live?.order ? null : (
                  <li key={entry.order}>
                    {segment.thinking === 1 && !segment.firstTool ? (
                      <ThinkingText entry={entry} />
                    ) : (
                      <>
                        <button
                          type="button"
                          className="run-process-tool run-process-thought-toggle focus-ring"
                          aria-expanded={expandedToolIds.has(
                            "thought:" + entry.order,
                          )}
                          onClick={() =>
                            onToolExpandedChange(
                              "thought:" + entry.order,
                              !expandedToolIds.has("thought:" + entry.order),
                            )
                          }
                        >
                          {thoughtLabel(entry.elapsedMs, t)}
                        </button>
                        {expandedToolIds.has("thought:" + entry.order) && (
                          <ThinkingText entry={entry} />
                        )}
                      </>
                    )}
                  </li>
                ),
              )}
            </ul>
          )}
        </div>
      )}
      {live && <LiveThinking tail={live.tail} />}
    </section>
  );
}
