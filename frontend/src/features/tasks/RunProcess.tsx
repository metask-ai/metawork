import {
  useEffect,
  useId,
  useLayoutEffect,
  useRef,
  useState,
  type ReactNode,
} from "react";

import type {
  ProcessToolKind,
  RunFileChanges,
  ToolView,
} from "../../contracts/contracts.ts";
import {
  isConnectorTool,
  toolDisplayName,
  type ConnectorNames,
} from "../../components/connector-tool-name.ts";
import { memoryToolHasDetails } from "../../components/MemoryToolCards.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n, type I18nValue, type MessageId } from "../../i18n/context.ts";
import { formatInteger } from "../../i18n/formatters.ts";
import type { HandledOperation, ProcessSegment } from "./assistant-output.ts";
import { fileName } from "./FileCard.tsx";
import {
  useLiveLine,
  type LiveTarget,
  type ProviderRetry,
} from "./live-line.ts";
import { HandledSteps, StepApproval } from "./PermissionSteps.tsx";
import {
  durationText,
  groupSummary,
  kindOf,
  recordedFile,
  recordWords,
  stepText,
  stepWords,
  summaryText,
  type StepWords,
  type SummaryPart,
} from "./process-words.ts";
import {
  formatElapsedDuration,
  runElapsedSeconds,
} from "./run-presentation.ts";
import { useProcessGroup, type RunToolSource } from "./run-tools.ts";
import { ToolDetailView } from "./ToolDetailView.tsx";
import { stoppedStep, toolFailure } from "./tool-failure.ts";

const stepIcons: Record<ProcessToolKind, Parameters<typeof Icon>[0]["name"]> = {
  read: "instructions",
  write: "edit",
  edit: "edit",
  glob: "search",
  grep: "search",
  bash: "terminal",
  bash_output: "terminal",
  kill_shell: "terminal",
  knowledge: "book",
  web_search: "globe",
  web_fetch: "globe",
  view_image: "image",
  generate_image: "image",
  generate_video: "video",
  generate_audio: "audio",
  deliver_file: "package",
  skill: "skills",
  manage_mcp: "mcp",
  scheduled_tasks: "scheduled-tasks",
  memory: "history",
  mcp: "mcp",
  other: "box",
};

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
    case "knowledge":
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

/** How long a step has run, once that is worth saying. */
const stepElapsedShownMs = 10_000;
function StepElapsed({ startedAtMs }: { startedAtMs: string }) {
  const { locale } = useI18n();
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => {
    const interval = window.setInterval(() => setNow(Date.now()), 1000);
    return () => window.clearInterval(interval);
  }, []);
  const elapsed = now - Number(startedAtMs);
  return elapsed < stepElapsedShownMs ? null : (
    <span className="run-line-elapsed">
      {formatElapsedDuration(locale, BigInt(Math.floor(elapsed / 1000)))}
    </span>
  );
}

const none: ReadonlySet<string> = new Set();

function LineIcon({ children }: { children: ReactNode }) {
  return (
    <span className="run-line-icon" aria-hidden="true">
      {children}
    </span>
  );
}

/** Nothing goes on by itself then: the line rests instead of sweeping. */
const restingStates: ReadonlySet<MessageId> = new Set<MessageId>([
  "run.activity.waiting_user",
  "run.activity.unsynchronized",
]);

function retryText(
  { attempt, max, delayMs }: ProviderRetry,
  locale: I18nValue["locale"],
  t: I18nValue["t"],
): string {
  return t(
    delayMs === "0"
      ? "run.activity.retry_detail_now"
      : "run.activity.retry_detail",
    {
      attempt: formatInteger(locale, BigInt(attempt)),
      max: formatInteger(locale, BigInt(max)),
      delay: formatInteger(locale, BigInt(delayMs)),
    },
  );
}

/**
 * What the Run does now, in one place: each step replaces the last one's
 * words, and a sweep over them says it goes on. Only these words move.
 */
function LiveText({
  target,
  connectorNames,
  cards,
}: {
  target: LiveTarget;
  connectorNames: ConnectorNames;
  cards: ReadonlySet<string>;
}) {
  const { locale, t } = useI18n();
  // A step names its file as the tool was given it, a card by its place.
  const shown = useLiveLine(target, (path) =>
    [...cards].some((card) => fileName(card) === fileName(path)),
  );
  if (shown.kind === "state" || shown.kind === "working") {
    const message =
      shown.kind === "state" ? shown.message : "run.activity.waiting_model";
    return (
      <>
        <LineIcon>
          <span className="run-line-dot" />
        </LineIcon>
        <span
          className="run-line-text"
          data-live={!(shown.kind === "state" && restingStates.has(message))}
          key={message}
        >
          {t(message)}
        </span>
        {shown.kind === "state" && shown.retry && (
          <span className="run-line-elapsed">
            {retryText(shown.retry, locale, t)}
          </span>
        )}
      </>
    );
  }
  const { step } = shown;
  const words = stepWords(step, connectorNames, t);
  if (shown.kind === "failed")
    return (
      <>
        <span className="run-line-icon" data-failed="true" aria-hidden="true">
          <Icon name="close" />
        </span>
        <span
          className="run-line-text"
          data-live="true"
          key={`failed:${step.order}`}
          title={words.full ?? undefined}
        >
          {stepText(words)}{" "}
          <span className="run-step-failed">{t("process.step_failed")}</span>
        </span>
      </>
    );
  return (
    <>
      <LineIcon>
        <Icon name={stepIcons[step.kind]} />
      </LineIcon>
      <span
        className="run-line-text"
        data-live="true"
        key={step.order}
        title={words.full ?? undefined}
      >
        {stepText(words)}
        {shown.others > 0 && t("process.others", { n: shown.others })}
      </span>
      {shown.startedAtMs !== null && (
        <StepElapsed startedAtMs={shown.startedAtMs} />
      )}
    </>
  );
}

/** The live line where no group stands to hold it. */
export function RunStage({
  target,
  connectorNames,
  cards = none,
}: {
  target: LiveTarget;
  connectorNames: ConnectorNames;
  cards?: ReadonlySet<string>;
}) {
  return (
    <div className="run-stage run-line">
      <LiveText target={target} connectorNames={connectorNames} cards={cards} />
    </div>
  );
}

/**
 * What a message in the conversation still waits for, where its Run's own
 * line will be and like it. `children` is what can be done about it.
 */
export function StartingLine({
  message = "queue.starting",
  children,
}: {
  message?: MessageId;
  children?: ReactNode;
}) {
  const { t } = useI18n();
  return (
    <div className="run-line starting-line">
      <LineIcon>
        <span className="run-line-dot" />
      </LineIcon>
      <span className="run-line-text" data-live="true" role="status">
        {t(message)}
      </span>
      {children && <span className="starting-line-actions">{children}</span>}
    </div>
  );
}

/**
 * What the Run is in, for a screen reader: the states a person may act on,
 * and otherwise only that it works. Steps come too fast to be read out.
 */
export function RunStageAnnouncement({ target }: { target: LiveTarget }) {
  const { t } = useI18n();
  return (
    <span className="sr-only" role="status">
      {t(
        target.kind === "state" ? target.message : "run.activity.waiting_model",
      )}
    </span>
  );
}

type ReviewFile = (path: string, opener: HTMLButtonElement) => void;

/** A changed file by its name, which opens what changed in it. */
function ChangedFile({
  path,
  onReview,
}: {
  path: string;
  onReview?: ReviewFile;
}) {
  const { t } = useI18n();
  return onReview ? (
    <button
      type="button"
      className="run-changed-file focus-ring"
      title={path}
      aria-label={t("file_changes.review_file", { path })}
      onClick={(event) => onReview(path, event.currentTarget)}
    >
      {fileName(path)}
    </button>
  ) : (
    <span title={path}>{fileName(path)}</span>
  );
}

function SummaryText({
  parts,
  onReview,
}: {
  parts: readonly SummaryPart[];
  onReview: (path: string) => ReviewFile | undefined;
}) {
  const { t } = useI18n();
  return parts.map(({ text, files }, index) => (
    <span key={index}>
      {index > 0 && " · "}
      {text}
      {files?.map((path, at) => (
        <span key={path}>
          {at === 0 ? " " : t("process.file_separator")}
          <ChangedFile path={path} onReview={onReview(path)} />
        </span>
      ))}
    </span>
  ));
}

/** One step of an opened group. */
function ProcessTool({
  tool: recorded,
  connectorNames,
  approval,
  incomplete,
  expanded,
  onExpandedChange,
  onReview,
}: {
  tool: ToolView;
  connectorNames: ConnectorNames;
  /** Who let it run, when that was not left to a person alone. */
  approval: HandledOperation | null;
  /** Its Run ended before it did. */
  incomplete: boolean;
  expanded: boolean;
  onExpandedChange: (expanded: boolean) => void;
  onReview?: ReviewFile;
}) {
  const { t, locale } = useI18n();
  const detailId = useId();
  const words = recordWords(recorded, connectorNames, t);
  const name = stepText(words);
  const tool = namedFailure(
    recorded,
    toolDisplayName(recorded, connectorNames, t),
  );
  const kind = kindOf(tool);
  const elapsed = BigInt(tool.elapsedMs);
  const recordDetails = toolDetailAvailable(tool);
  const hasDetails = recordDetails || approval !== null;
  const why = toolFailure(tool, kind);
  const stopped = stoppedStep(why);
  const failure =
    why && !stopped
      ? "text" in why
        ? why.text
        : t(why.message, why.values)
      : null;
  const changes =
    (kind === "write" || kind === "edit") && tool.state === "completed"
      ? recordedFile(tool)
      : null;
  const lines =
    tool.presentation?.kind === "edit" ? tool.presentation.lineChanges : null;
  return (
    <li data-state={incomplete ? "unfinished" : tool.state}>
      <div className="run-step run-line">
        {hasDetails && (
          <button
            type="button"
            className="run-line-toggle focus-ring"
            aria-label={t("run.process.toggle_tool", { name })}
            aria-expanded={expanded}
            aria-controls={expanded ? detailId : undefined}
            onClick={() => onExpandedChange(!expanded)}
          />
        )}
        <LineIcon>
          <Icon name={stepIcons[kind]} />
        </LineIcon>
        <span
          className="run-line-text"
          data-live={(tool.state === "running" && !incomplete) || undefined}
          title={changes && onReview ? undefined : (words.full ?? undefined)}
        >
          {changes && onReview ? (
            <>
              {words.verb} <ChangedFile path={changes} onReview={onReview} />
            </>
          ) : (
            name
          )}
        </span>
        {(tool.state === "failed" || incomplete) && (
          <span
            className={
              incomplete || stopped ? "run-step-state" : "run-step-failed"
            }
          >
            {t(
              incomplete
                ? "process.incomplete"
                : stopped
                  ? "process.failure.stopped"
                  : "process.step_failed",
            )}
          </span>
        )}
        <span className="run-step-meta">
          {lines && (
            <span>
              +{lines.added} −{lines.removed}
            </span>
          )}
          {tool.state !== "running" && elapsed >= 1000n && (
            <span>{durationText(locale, elapsed, t)}</span>
          )}
          <LineChevron opens={hasDetails} />
        </span>
      </div>
      {failure && !expanded && (
        <p className="run-step-reason" title={failure}>
          {failure}
        </p>
      )}
      {hasDetails && expanded && (
        <div id={detailId} className="run-step-details">
          {recordDetails && <ToolDetailView tool={tool} name={name} />}
          {approval && (
            <p className="run-step-approval">
              <StepApproval operation={approval} />
            </p>
          )}
        </div>
      )}
    </li>
  );
}

/** Rows that open nothing keep its place, so what is beside it lines up. */
function LineChevron({ opens = true }: { opens?: boolean }) {
  return (
    <span className="run-line-chevron" aria-hidden="true">
      {opens && <Icon name="chevron-right" />}
    </span>
  );
}

/**
 * A stretch of work between two texts, in one line: what it does now while
 * it is the Run's current one, and what it did from then on. The line opens
 * to its steps, and each step to its own details.
 */
export function RunProcess({
  segment,
  connectorNames,
  toolSource,
  live = null,
  active = false,
  stopped = false,
  expanded = false,
  onExpandedChange,
  expandedToolIds,
  onToolExpandedChange,
  onRecordsShown,
  cards = none,
  approvals,
  refused = none,
  handled = [],
  fileChanges = null,
  onReviewFileChanges,
}: {
  segment: ProcessSegment;
  connectorNames: ConnectorNames;
  toolSource: RunToolSource;
  /** What the Run does now, when it does it here. */
  live?: LiveTarget | null;
  /** The Run still works, so a call without a result is in flight. */
  active?: boolean;
  /** The Run ended on this group: why it stopped here shows unasked. */
  stopped?: boolean;
  expanded?: boolean;
  onExpandedChange: (open: boolean) => void;
  expandedToolIds: ReadonlySet<string>;
  onToolExpandedChange: (id: string, open: boolean) => void;
  /** Called with the group once the records it was reading show. */
  onRecordsShown?: (group: Element) => void;
  /** Files whose cards the reply shows: a card is where its name reads. */
  cards?: ReadonlySet<string>;
  /** Every answered request of the Run, by the id a step's record names. */
  approvals: ReadonlyMap<string, HandledOperation>;
  /** The requests whose steps did not run, each told in a line of its own. */
  refused?: ReadonlySet<string>;
  /** Those of the answered ones this group holds. */
  handled?: readonly HandledOperation[];
  fileChanges?: RunFileChanges | null;
  onReviewFileChanges?: ReviewFile;
}) {
  const { t } = useI18n();
  const bodyId = useId();
  const textId = useId();
  // Only an opened group, or the one the Run stopped in, reads its records.
  const reasons =
    stopped && (segment.unfinished > 0 || segment.lastTool?.state === "failed");
  const showDetails = expanded || reasons;
  const { page, retry } = useProcessGroup(toolSource, segment, showDetails);
  const loading = showDetails && (!page || page.status === "loading");
  const lastRecord = page?.entries.find(
    ({ order }) => order === segment.lastTool?.order,
  );
  const summary = live
    ? null
    : groupSummary(
        segment,
        cards,
        connectorNames,
        t,
        reasons && page?.status !== "error",
        // Only its record tells a stopped step from a failed one, and one read
        // before the step ended does not yet.
        reasons &&
          page?.status !== "error" &&
          (lastRecord?.state !== "failed" ||
            stoppedStep(toolFailure(lastRecord, kindOf(lastRecord)))),
      );
  const group = useRef<HTMLElement>(null);
  const wasLoading = useRef(false);
  useLayoutEffect(() => {
    if (wasLoading.current && !loading && group.current)
      onRecordsShown?.(group.current);
    wasLoading.current = loading;
  }, [loading, onRecordsShown]);
  if (!live && !summary && !expanded) return null;
  const reviewed = (path: string) =>
    fileChanges?.changes.some((change) => change.displayPath === path)
      ? onReviewFileChanges
      : undefined;
  const steps = (page?.entries ?? []).filter(
    (tool) =>
      // A file handed over is its card, and a refused step its own line.
      !(kindOf(tool) === "deliver_file" && tool.state === "completed") &&
      !(tool.approvalRequestId !== null && refused.has(tool.approvalRequestId)),
  );
  const shown = expanded
    ? steps
    : steps.filter(
        (tool) =>
          (tool.state === "running" && !active) ||
          (tool.state === "failed" && tool.order === segment.lastTool?.order),
      );
  const linked = new Set(steps.map((tool) => tool.approvalRequestId));
  const loose = handled.filter(
    ({ requestId, order }) =>
      !linked.has(requestId) &&
      // Its step is still to start.
      !(active && BigInt(order) > BigInt(segment.lastOrder)),
  );
  return (
    <section
      ref={group}
      className="run-process run-process-group"
      data-records-loading={loading || undefined}
      data-expanded={expanded}
      data-first-order={segment.firstOrder}
    >
      <div className="run-line">
        <button
          type="button"
          className="run-line-toggle focus-ring"
          aria-labelledby={textId}
          aria-expanded={expanded}
          aria-controls={expanded ? bodyId : undefined}
          onClick={() => onExpandedChange(!expanded)}
        />
        <span id={textId} className="run-line-body">
          {live ? (
            <LiveText
              target={live}
              connectorNames={connectorNames}
              cards={cards}
            />
          ) : (
            summary && (
              <>
                <LineIcon>
                  <Icon name={stepIcons[summary.kind]} />
                </LineIcon>
                <span
                  className="run-line-text"
                  title={summaryText(summary.parts, t)}
                >
                  <SummaryText parts={summary.parts} onReview={reviewed} />
                </span>
              </>
            )
          )}
        </span>
        <LineChevron />
      </div>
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
        ) : (
          (shown.length > 0 || (expanded && loose.length > 0)) && (
            <div id={bodyId} className="run-steps">
              <ul>
                {shown.map((tool) => (
                  <ProcessTool
                    key={tool.order}
                    tool={tool}
                    connectorNames={connectorNames}
                    approval={
                      (tool.approvalRequestId !== null &&
                        approvals.get(tool.approvalRequestId)) ||
                      null
                    }
                    incomplete={!active && tool.state === "running"}
                    expanded={expandedToolIds.has(tool.id)}
                    onExpandedChange={(open) =>
                      onToolExpandedChange(tool.id, open)
                    }
                    onReview={reviewed(recordedFile(tool) ?? "")}
                  />
                ))}
              </ul>
              {expanded && loose.length > 0 && (
                <HandledSteps
                  identity={`${segment.firstOrder}:handled`}
                  handled={loose}
                />
              )}
            </div>
          )
        ))}
    </section>
  );
}
