import { isInputMethodKey } from "../../platform/keyboard.ts";
import { useEventCallback } from "../../components/ui/useEventCallback.ts";
import {
  runDiagnostics,
  type FeedbackRequest,
} from "../../contracts/feedback.ts";
import { RunFiles } from "./RunFiles.tsx";
import { RunMedia } from "./RunMedia.tsx";
import {
  currentContents,
  menuFile,
  withCurrentContents,
  type FileDescriber,
  type FilePreviewLoader,
  type FileThumbnailLoader,
} from "./reply-files.ts";
import {
  ReplyMarkdown,
  type ReplyFileLink,
  type ReplyLocalLinks,
} from "./ReplyMarkdown.tsx";
import { useSelectionQuoteMenu } from "./SelectionQuoteMenu.tsx";
import {
  SentText,
  SkillMessageBody,
  UserInputMessage,
} from "./UserInputMessage.tsx";
import { AdditionalInput } from "./AdditionalInput.tsx";
import { MessageInfoBar } from "./MessageInfoBar.tsx";
import {
  AttachmentThumbnail,
  type AttachmentThumbnailLoader,
} from "../../components/AttachmentThumbnail.tsx";
import {
  replyFilePath,
  replyOutput,
  runFileReferenceLinks,
} from "../../stores/run-file-references.ts";
import { runMessage } from "../../stores/run-input.ts";
import { resolveWorkspaceFileLink } from "../../stores/workspace-file-links.ts";
import {
  Fragment,
  memo,
  useCallback,
  useEffect,
  useId,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from "react";
import { maxDerivedSourceBytes } from "../../contracts/contracts.ts";
import {
  goalNoteMessageId,
  sentGoal,
  sentTextDraft,
  parseGoalCommand,
} from "../../contracts/goal-command.ts";
import type { MessageQuote } from "../../contracts/message-quotes.ts";
import { ConversationRail } from "./ConversationRail.tsx";
import { TurnStartCard } from "./TurnStartCard.tsx";
import {
  createRailPosition,
  pendingRailJumpValid,
  railCurrentRun,
  railEntries,
  railLoadedFrom,
  railScrollBehavior,
  railVisible,
  runMessageReadingId,
} from "./conversation-rail.ts";
import type {
  WaitingInputView,
  RunFileLink,
  MediaTarget,
  MessageIdentity,
  PendingUi,
  RunInputView,
  SentInputView,
  RunEnvironmentFault,
  ExecutionStatus,
  RunManifest,
  RunOutcome,
  RunView,
  TaskView,
  TurnStartView,
  UiResponsePayload,
} from "../../contracts/contracts.ts";
import {
  Activity,
  Composer,
  Conversation,
  type MarkdownWebLink,
  Message,
} from "../../components/ai/index.ts";
import {
  noConnectorNames,
  type ConnectorNames,
} from "../../components/connector-tool-name.ts";
import { FileMenuScope } from "../../components/FileMenu.tsx";
import { DraftQuoteCard, MessageQuotes } from "../../components/QuoteCard.tsx";
import { CopyButton } from "../../components/ui/CopyButton.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { Menu } from "../../components/ui/menu.tsx";
import { Button } from "../../components/ui/button.tsx";
import { useAutosizeTextarea } from "../../components/ui/textarea.tsx";
import { writePlainClipboard } from "../../platform/clipboard.ts";
import { useI18n, type I18nValue, type MessageId } from "../../i18n/context.ts";
import { formatInteger } from "../../i18n/formatters.ts";
import { isRunInFlight, startingInput } from "../../stores/selectors.ts";
import {
  RunProcess,
  RunStage,
  RunStageAnnouncement,
  RunElapsed,
  StartingLine,
} from "./RunProcess.tsx";
import { liveTarget } from "./live-line.ts";
import {
  RunToolsCache,
  type RunToolSource,
  type RunToolsLoader,
} from "./run-tools.ts";
import { RunFileChangesSummary } from "./RunFileChanges.tsx";
import {
  deriveTaskReadingPlan,
  readingInputRun,
  type LocalReadingInput,
  type ReadingSubmission,
  type ReadingPlanCache,
  type RunReadingPlan,
  type ProcessFold,
  type RunReadingEntry,
  type HandledOperation,
  hasVisibleFileChanges,
} from "./assistant-output.ts";
import {
  goalStretches,
  goalStretchStart,
  type GoalStretch,
  type GoalStretchCache,
} from "./goal-stretch.ts";
import { compactionLine, type CompactionLine } from "./compaction-line.ts";
import {
  formatElapsedDuration,
  formatModelErrorDetailsText,
  formatRunTimestamp,
  modelErrorDetailFields,
  modelErrorMessageVisible,
  type ModelErrorDetailField,
  type ModelErrorDetailFieldKey,
} from "./run-presentation.ts";
import { DeniedStep, HandledSteps } from "./PermissionSteps.tsx";
import { placeAmongRuns } from "./shared-task.ts";
import {
  copyCodeText,
  copyResponseMarkdown,
  responseCopyEligible,
  runInputCopyAction,
} from "./response-copy.ts";
const interactiveEnterSelector =
  'button, a[href], summary, input, textarea, select, audio[controls], video[controls], [contenteditable=""], [contenteditable="true"], [contenteditable="plaintext-only"], [role="button"], [role="link"], [role="menuitem"], [role="option"], [role="tab"], [role="switch"], [role="checkbox"], [role="radio"], [role="combobox"], [role="listbox"], [role="textbox"], [role="searchbox"], [role="treeitem"], [role="dialog"], [role="menu"], [role="alertdialog"]';

type ReadingState = {
  scrollTop: number;
  followingLatest: boolean;
  anchor?: {
    runId: string;
    offset: number;
    entryId?: string;
    neighbors?: { id: string; offset: number }[];
  };
};
/** An input the user sent to a Task that its conversation has not shown yet. */
type SentInput = {
  operationId: string;
  /**
   * Sent into the Run that was going. Should that Run not take it, it waits
   * in the queue and later starts a turn by itself, which is not the user
   * sending it.
   */
  intoRun: boolean;
};
/** Whether an input the user sent reads at the end of the conversation now. */
function sentInputShown(
  task: TaskView,
  local: readonly LocalReadingInput[] | undefined,
  { operationId, intoRun }: SentInput,
) {
  const latest = task.runs.at(-1);
  if (intoRun)
    return latest?.additionalInputs.some(
      (input) => input.operationId === operationId,
    );
  return (
    latest?.submission?.operationId === operationId ||
    local?.some((input) => input.operationId === operationId)
  );
}
/** What opens, closes or reloads content in place; a menu opens elsewhere. */
const disclosureSelector =
  "summary, [aria-expanded]:not([aria-haspopup]), [aria-controls]:not([aria-haspopup])";
function disclosureOpen(control: Element) {
  return control.matches("summary")
    ? control.parentElement?.hasAttribute("open") === true
    : control.getAttribute("aria-expanded") === "true";
}
/** Whether records shown in `root` are still being read: it will grow. */
function recordsLoading(root: Element) {
  const loading = "[data-records-loading]";
  return root.matches(loading) || root.querySelector(loading) !== null;
}
function viewportOffset(viewport: Element, element: Element) {
  return (
    element.getBoundingClientRect().top - viewport.getBoundingClientRect().top
  );
}
function readingAnchor(viewport: HTMLDivElement): ReadingState["anchor"] {
  const bounds = viewport.getBoundingClientRect();
  const entries = [
    ...viewport.querySelectorAll<HTMLElement>("[data-reading-id]"),
  ];
  for (let index = 0; index < entries.length; index++) {
    const entry = entries[index]!;
    const rect = entry.getBoundingClientRect();
    if (rect.bottom <= bounds.top || rect.top >= bounds.bottom) continue;
    return {
      // What an earlier turn handed over may read under a later one.
      runId:
        entry.dataset.readingRun ??
        entry.closest<HTMLElement>("[data-run-id]")?.dataset.runId ??
        "",
      entryId: entry.dataset.readingId!,
      offset: rect.top - bounds.top,
      neighbors: entries
        .slice(Math.max(0, index - 1), index + 3)
        .filter((item) => item !== entry)
        .map((item) => ({
          id: item.dataset.readingId!,
          offset: item.getBoundingClientRect().top - bounds.top,
        })),
    };
  }
  for (const run of viewport.querySelectorAll<HTMLElement>("[data-run-id]")) {
    const rect = run.getBoundingClientRect();
    if (rect.bottom > bounds.top && rect.top < bounds.bottom)
      return { runId: run.dataset.runId!, offset: rect.top - bounds.top };
  }
  return undefined;
}
function restoreReadingAnchor(viewport: HTMLDivElement, saved: ReadingState) {
  const anchor = saved.anchor;
  if (!anchor) return false;
  const entries = [
    ...viewport.querySelectorAll<HTMLElement>("[data-reading-id]"),
  ];
  for (const candidate of [
    { id: anchor.entryId, offset: anchor.offset },
    ...(anchor.neighbors ?? []),
  ]) {
    if (!candidate.id) continue;
    const entry = entries.find(
      (item) => item.dataset.readingId === candidate.id,
    );
    if (entry) {
      viewport.scrollTop +=
        entry.getBoundingClientRect().top -
        viewport.getBoundingClientRect().top -
        candidate.offset;
      return true;
    }
  }
  const run = Array.from(
    viewport.querySelectorAll<HTMLElement>("[data-run-id]"),
  ).find((node) => node.dataset.runId === anchor.runId);
  if (!run) return false;
  viewport.scrollTop +=
    run.getBoundingClientRect().top -
    viewport.getBoundingClientRect().top -
    anchor.offset;
  return true;
}
/** An edit as the user wrote it. The Host may show less of it. */
type SentEdit = {
  operationId: string;
  runId: string;
  text: string;
  quotes: readonly MessageQuote[];
};
export function createTaskReadingMemory() {
  const memory = {
    reading: new Map<string, ReadingState>(),
    /** The last input the user sent to each Task, until it shows there. */
    sent: new Map<string, SentInput>(),
    /** The last edit each Task took, for its editor should it be stopped. */
    edits: new Map<string, SentEdit>(),
    processDisclosure: new Map<string, boolean>(),
    toolDisclosure: new Map<string, ReadonlySet<string>>(),
  };
  return {
    ...memory,
    prune(
      taskIds: ReadonlySet<string>,
      manifest?: {
        taskId: string;
        runIds: ReadonlySet<string>;
      },
    ) {
      for (const entries of [memory.reading, memory.sent, memory.edits])
        for (const taskId of entries.keys())
          if (!taskIds.has(taskId)) entries.delete(taskId);
      for (const entries of [memory.processDisclosure, memory.toolDisclosure]) {
        for (const key of entries.keys()) {
          const [taskId, runId] = key.split(":");
          if (
            !taskIds.has(taskId!) ||
            (manifest?.taskId === taskId && !manifest.runIds.has(runId!))
          )
            entries.delete(key);
        }
      }
    },
  };
}
export type TaskReadingMemory = ReturnType<typeof createTaskReadingMemory>;
const emptyToolDisclosure: ReadonlySet<string> = new Set();
const emptyManifest: readonly RunManifest[] = [];
/** Space left above a message a rail jump lands on. */
const railJumpOffset = 16;
/** A rail jump that waits for its Run to join the loaded interval. */
type PendingJump = {
  taskId: string;
  runId: string;
  /** Oldest loaded Run when the jump started; cancelling keeps history here. */
  keepFrom: string;
};
const viewportScrollKeys = new Set([
  "ArrowUp",
  "ArrowDown",
  "PageUp",
  "PageDown",
  "Home",
  "End",
  " ",
]);
/** Within this distance of the bottom the conversation follows the latest output. */
const followDistance = 24;
/** The reader's scrolling changes following once it has paused this long or ended. */
const readerScrollSettleMs = 500;
function scrollFloor(viewport: HTMLElement) {
  return Math.max(0, viewport.scrollHeight - viewport.clientHeight);
}
function formatAttachmentSize(value: string) {
  const bytes = Number(value);
  if (!Number.isSafeInteger(bytes) || bytes <= 0) return value;
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${Math.ceil(bytes / 1024)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}
function outcomeMessage(outcome: RunOutcome): MessageId {
  switch (outcome) {
    case "completed":
      return "run.terminal.completed";
    case "stopped":
    case "cancelled":
      return "run.terminal.stopped";
    case "interrupted":
      return "run.terminal.interrupted";
    case "failed":
    case "dependency_contract_failure":
      return "run.terminal.failed";
  }
}
function terminalMessage(
  responseKind: RunView["output"]["responseKind"],
  outcome: RunOutcome,
): MessageId {
  if (responseKind !== "partial") return outcomeMessage(outcome);
  switch (outcome) {
    case "completed":
      return "run.terminal.partial_completed";
    case "stopped":
    case "cancelled":
      return "run.terminal.partial_stopped";
    case "interrupted":
      return "run.terminal.partial_interrupted";
    case "failed":
    case "dependency_contract_failure":
      return "run.terminal.partial_failed";
  }
}
/** The connector a Run's environment fault names: its display name when the
 * Connectors page still knows its namespace, else the namespace itself. */
function faultConnectorName(
  fault: RunEnvironmentFault,
  connectorNames: ConnectorNames,
): string {
  const namespace = fault.connectorNamespace ?? fault.tool;
  return connectorNames.get(namespace) ?? namespace;
}
function environmentFaultLabel(
  fault: RunEnvironmentFault,
  t: I18nValue["t"],
  connectorNames: ConnectorNames,
): string {
  switch (fault.kind) {
    case "connector":
      return t("run.environment_fault.connector", {
        name: faultConnectorName(fault, connectorNames),
      });
    case "working_directory":
      return t("run.environment_fault.working_directory");
    case "command_start":
      return t("run.environment_fault.command_start");
    case "other":
      return t("run.environment_fault.other", {
        tool: fault.tool,
        code: fault.code,
      });
  }
}
/** A text another sentence follows: what joins them closes it, so one that
 * brings its own full stop does not end twice. */
function openSentence(text: string): string {
  return text.replace(/[.。]$/u, "");
}
function ModelErrorTechnicalDetails({
  fields,
}: {
  fields: readonly ModelErrorDetailField[];
}) {
  const { t } = useI18n();
  const [expanded, setExpanded] = useState(false);
  const labels: Record<ModelErrorDetailFieldKey, string> = {
    message: t("run.model_error.detail.message"),
    code: t("run.model_error.detail.code"),
    httpStatus: t("run.model_error.detail.http_status"),
    requestId: t("run.model_error.detail.request_id"),
    attempts: t("run.model_error.detail.attempts"),
  };
  const copyText = formatModelErrorDetailsText(fields, labels);

  return (
    <details
      className="run-error-details mt-1.5 min-w-0"
      onToggle={(event) => setExpanded(event.currentTarget.open)}
    >
      <summary className="focus-ring inline-flex min-h-11 cursor-pointer select-none items-center gap-1.5 rounded-md py-2.5 pr-2 font-medium text-(--ui-content-muted) hover:text-(--ui-content-primary)">
        <span
          className="run-error-details-chevron inline-flex size-3.5 items-center justify-center"
          aria-hidden="true"
        >
          <Icon name="chevron-right" />
        </span>
        <span>{t("run.model_error.details")}</span>
      </summary>
      {expanded && (
        <div className="run-error-details-panel mt-1.5 grid min-w-0 gap-2 rounded-lg border border-(--ui-border) bg-(--ui-surface-panel-2) px-3 py-2.5">
          <dl className="m-0 grid min-w-0 gap-1.5">
            {fields.map((field) => (
              <div key={field.key} className="grid min-w-0 gap-0.5">
                <dt className="text-[length:var(--text-micro)] font-medium text-(--ui-content-muted)">
                  {labels[field.key]}
                </dt>
                <dd className="m-0 min-w-0 select-text font-mono text-(--ui-content-primary) [overflow-wrap:anywhere]">
                  {field.key === "message" ? (
                    <span className="run-service-message">{field.value}</span>
                  ) : (
                    <code className="whitespace-pre-wrap">{field.value}</code>
                  )}
                </dd>
              </div>
            ))}
          </dl>
          <CopyButton
            variant="secondary"
            size="lg"
            className="run-error-details-copy justify-self-start px-3 text-[length:var(--text-label)]"
            copyLabel={t("run.model_error.copy_details")}
            copiedLabel={t("copy.copied")}
            failedLabel={t("copy.failed")}
            onCopy={() => writePlainClipboard(copyText)}
          />
        </div>
      )}
    </details>
  );
}

function terminalNoticeLabel(
  run: RunView,
  t: I18nValue["t"],
  connectorNames: ConnectorNames = noConnectorNames,
): string {
  const terminal = run.terminal;
  if (!terminal) return "";
  const { modelError, feedback, environmentFault } = terminal;
  const reason = run.refusedInput
    ? t(`run.refused_input.${run.refusedInput.kind}`)
    : terminal.cause === "provider_failure"
      ? t(
          feedback.reason
            ? `run.model_error.reason.${feedback.reason}`
            : modelError
              ? `run.model_error.category.${modelError.category}`
              : "run.provider_failure.title",
        )
      : terminal.cause === "environment_unavailable" && environmentFault
        ? environmentFaultLabel(environmentFault, t, connectorNames)
        : terminal.outcome === "stopped" && terminal.cause === "tool_failure"
          ? t("run.stopped.tool_loop")
          : terminal.cause === "session_close"
            ? // Why its process went, as recorded for this turn when the
              // loss was noticed, never the process's state now. A Session
              // that closed otherwise is no reason the user can use: the
              // outcome says it (#694).
              terminal.executionLoss
              ? t(`run.execution_loss.${terminal.executionLoss}`)
              : null
            : terminal.cause
              ? t(`cause.${terminal.cause}`)
              : null;
  const outcomeLabel = reason
    ? run.output.responseKind === "partial"
      ? t("run.terminal.partial_reason", { reason: openSentence(reason) })
      : reason
    : terminal.outcome === "completed" && run.output.responseKind !== "partial"
      ? t("run.no_final_response")
      : t(terminalMessage(run.output.responseKind, terminal.outcome));
  // An interrupted turn already says it did not finish.
  const terminalLabel =
    terminal.recordingIncomplete && terminal.outcome !== "interrupted"
      ? terminal.outcome === "completed"
        ? t("run.recording_incomplete")
        : t("run.terminal.with_reason", {
            outcome: openSentence(outcomeLabel),
            reason: t("run.recording_incomplete"),
          })
      : outcomeLabel;
  return terminal.outcome === "stopped" && reason
    ? t("run.terminal.with_reason", {
        outcome: t("run.terminal.stopped"),
        reason: terminalLabel,
      })
    : terminalLabel;
}

/** Capture the target when the dialog opens. Never reach past a newer Run. */
export function taskProblemRequest(
  task: TaskView,
  t: I18nValue["t"],
  connectorNames: ConnectorNames = noConnectorNames,
): FeedbackRequest {
  const currentRunId =
    task.currentRunId !== "0" ? task.currentRunId : undefined;
  const last = currentRunId ? undefined : task.runs.at(-1);
  const target = {
    sessions: [task.id],
    taskId: task.id,
    runId: currentRunId ?? last?.id,
  };
  if (last?.phase !== "failed" || !last.terminal)
    return { ...target, kind: "bug", model: task.binding.model };
  return {
    ...target,
    ...runErrorRequest(last, terminalNoticeLabel(last, t, connectorNames)),
  };
}

function runErrorRequest(run: RunView, summary: string): FeedbackRequest {
  // A supplemental model error must not replace the primary failure.
  const cause = run.terminal?.cause;
  const modelDiagnostics =
    cause === "provider_failure" ? runDiagnostics(run) : undefined;
  return {
    kind: "error",
    runId: run.id,
    errorSummary: summary,
    model: run.execution.model,
    diagnostics: modelDiagnostics ?? {
      source: "run",
      category: cause ?? undefined,
    },
  };
}

function outcomeState(
  outcome: RunOutcome,
): "completed" | "stopped" | "failed" | "interrupted" {
  switch (outcome) {
    case "completed":
      return "completed";
    case "stopped":
    case "cancelled":
      return "stopped";
    case "interrupted":
      return "interrupted";
    case "failed":
    case "dependency_contract_failure":
      return "failed";
  }
}
/// Addresses the attachments of one sent message, by the identity it keeps
/// while it waits, once a Run took it, and wherever the transcript shows it.
type SentInputMedia = { taskId: string; message: MessageIdentity };

/**
 * The text of a run's own input, when there is text of ours to edit. A Skill
 * invocation is not free text, a message with attachments cannot have them
 * reattached from history, and redacted text is not the message the user
 * wrote, so none of those offers an edit entry. What this returns is always
 * Product's own record: Core stores a user message wrapped in its Host
 * context block, so the message at a conversation position is not what
 * MetaWork sent, and nothing reads it back from there.
 */
function editableRunText(input: RunInputView): string | null {
  return input.kind === "text" && !input.redacted
    ? sentTextDraft(input.text)
    : null;
}

/** Cancels a message that waits. One that begins within a second shows none. */
function CancelWaiting({
  disabled,
  onCancel,
}: {
  disabled: boolean;
  onCancel: () => void;
}) {
  const { t } = useI18n();
  const [waited, setWaited] = useState(false);
  useEffect(() => {
    const timer = setTimeout(() => setWaited(true), 1000);
    return () => clearTimeout(timer);
  }, []);
  return (
    waited && (
      <Button
        type="button"
        size="sm"
        variant="ghost"
        className="starting-line-cancel"
        disabled={disabled}
        onClick={onCancel}
      >
        {t("turn_start.cancel")}
      </Button>
    )
  );
}

function RunInputEditor({
  readingId,
  text,
  quotes,
  disabled,
  sendDisabled,
  onChange,
  onRemoveQuote,
  onCancel,
  onSend,
}: {
  readingId: string;
  text: string;
  /** What the message quotes, less what the user took off. */
  quotes: readonly MessageQuote[];
  disabled: boolean;
  /** Only sending has to wait. */
  sendDisabled: boolean;
  onChange: (text: string) => void;
  onRemoveQuote: (index: number) => void;
  onCancel: () => void;
  onSend: (text: string) => Promise<void>;
}) {
  const { t } = useI18n();
  const [sending, setSending] = useState(false);
  const editInput = useRef<HTMLTextAreaElement>(null);
  const focusEditInput = useCallback((input: HTMLTextAreaElement | null) => {
    editInput.current = input;
    if (!input) return;
    const end = input.value.length;
    input.focus({ preventScroll: true });
    input.setSelectionRange(end, end);
    input.scrollTop = input.scrollHeight;
  }, []);
  const noticeId = useId();
  useAutosizeTextarea(editInput, text);
  const trimmed = text.trim();
  // `/goal` is no command here, but a message that sets one reads the same.
  const goal = parseGoalCommand(trimmed);
  const message = goal?.kind === "set" ? goal.text : goal ? "" : trimmed;
  const locked = disabled || sending;
  return (
    <form
      className="run-input-edit"
      data-reading-id={readingId}
      onSubmit={async (event) => {
        event.preventDefault();
        if (locked || sendDisabled || !message) return;
        setSending(true);
        try {
          await onSend(message);
        } finally {
          setSending(false);
        }
      }}
    >
      <Composer>
        {quotes.length > 0 && (
          <div
            className="composer-attachments"
            role="list"
            aria-label={t("quote.list")}
          >
            {quotes.map((quote, index) => (
              <DraftQuoteCard
                key={index}
                quote={quote}
                disabled={locked}
                onRemove={() => {
                  onRemoveQuote(index);
                  editInput.current?.focus({ preventScroll: true });
                }}
              />
            ))}
          </div>
        )}
        <textarea
          ref={focusEditInput}
          value={text}
          readOnly={locked}
          rows={1}
          aria-label={t("input.edit")}
          aria-describedby={noticeId}
          onChange={(event) => onChange(event.target.value)}
        />
        <div className="run-input-edit-actions">
          <Button type="button" size="sm" variant="ghost" onClick={onCancel}>
            {t("input.edit_cancel")}
          </Button>
          <Button
            type="submit"
            size="sm"
            variant="primary"
            className="run-input-edit-send"
            disabled={locked || sendDisabled || !message}
          >
            {t("run.submit")}
          </Button>
        </div>
      </Composer>
      <p id={noticeId} className="run-input-edit-notice">
        {t(
          goal && goal.kind !== "set"
            ? goalNoteMessageId(goal.kind)
            : "input.edit_notice",
        )}
      </p>
    </form>
  );
}

function TaskInput({
  input,
  media,
  loadThumbnail,
  onOpenAttachment,
}: {
  input: Exclude<SentInputView, { kind: "retry" }>;
  /// Absent for a message Product cannot address media for, which keeps every
  /// chip in it at the metadata form it has always had.
  media?: SentInputMedia;
  loadThumbnail?: AttachmentThumbnailLoader<MediaTarget>;
  onOpenAttachment?: (
    target: MediaTarget,
    name: string,
    opener: HTMLButtonElement,
  ) => void;
}) {
  const { t } = useI18n();
  const content =
    input.kind === "text" ? (
      <SentText goal={sentGoal(input.text)}>{input.text}</SentText>
    ) : input.kind === "skill" ? (
      <SkillMessageBody skill={input} />
    ) : (
      <div className="task-multimodal-input">
        {input.skill ? (
          <SkillMessageBody
            skill={{
              ...input.skill,
              argumentValues: input.text ? [input.text] : [],
            }}
          />
        ) : (
          input.text && (
            <SentText goal={sentGoal(input.text)}>{input.text}</SentText>
          )
        )}
        <div className="task-input-attachments" role="list">
          {input.attachments.map((attachment, index) => {
            // A chip becomes interactive only where the Host still has media
            // for it: a file attachment, a redacted record and an image sent
            // before its identity was recorded all keep the static chip rather
            // than offering an entry that cannot answer.
            const target: MediaTarget | null =
              attachment.kind === "image" &&
              attachment.media &&
              !attachment.redacted &&
              media
                ? { kind: "messageAttachment", ...media, index }
                : null;
            return (
              <span
                className="task-input-attachment"
                role="listitem"
                key={`${attachment.displayName}:${index}`}
              >
                {target && attachment.kind === "image" ? (
                  <AttachmentThumbnail
                    target={target}
                    label={attachment.displayName}
                    formatLabel={attachment.format.toUpperCase()}
                    load={loadThumbnail}
                    onOpen={
                      onOpenAttachment &&
                      BigInt(attachment.sizeBytes) <=
                        BigInt(maxDerivedSourceBytes)
                        ? (opener) =>
                            onOpenAttachment(
                              target,
                              attachment.displayName,
                              opener,
                            )
                        : undefined
                    }
                  />
                ) : (
                  <span aria-hidden="true">
                    {attachment.kind === "image" ? (
                      attachment.format.toUpperCase()
                    ) : (
                      <Icon name="skill-file" />
                    )}
                  </span>
                )}
                <strong dir="auto">{attachment.displayName}</strong>
                <small>
                  {attachment.kind === "image"
                    ? `${t("attachment.type.image")} · ${attachment.format.toUpperCase()}`
                    : t("attachment.type.file")}
                  {` · ${formatAttachmentSize(attachment.sizeBytes)}`}
                </small>
              </span>
            );
          })}
        </div>
      </div>
    );
  return (
    <>
      <MessageQuotes quotes={input.quotes} />
      {content}
      {input.redacted && (
        <p className="projection-note">{t("privacy.sensitive_hidden")}</p>
      )}
    </>
  );
}
type TaskContentProps = {
  /** Opens a feedback report; the Task's session may go along. */
  onReport?: (request: FeedbackRequest) => void;
  /** A Run of this Task ended with a model error. */
  onRunError?: (task: TaskView, run: RunView) => void;
  task: TaskView | null;
  turnStart?: TurnStartView | null;
  onAnswerTurnStart?: (
    operationId: string,
    revision: string,
    answer: "retry" | "continue_without",
  ) => Promise<boolean>;
  onCancelTurnStart?: (operationId: string) => void;
  /** Every projected Run of `task`, loaded or not, in Run order. */
  runManifest?: readonly RunManifest[];
  /**
   * What other features show under a Run, above its reply's status bar.
   * Returns null for a Run they show nothing under: the status bar then
   * stays in the reply's last message.
   */
  renderRunSupplement?: (props: {
    taskId: string;
    runId: string;
    disabled: boolean;
  }) => ReactNode;
  memory?: TaskReadingMemory;
  history?: {
    available: boolean;
    loading: boolean;
    onLoad: () => void;
    /** Keeps loading contiguous history until this Run is included. */
    onRequest?: (runId: string) => void;
    /** Stops a request: history is kept down to `runId` and no further. */
    onRelease?: (taskId: string, runId: string) => void;
  };
  localSubmissions?: readonly (LocalReadingInput & { content: ReactNode })[];
  /** What other applications wrote, in order, and the Run each part follows. */
  writtenElsewhere?: readonly {
    key: string;
    afterRunId: string | null;
    content: ReactNode;
  }[];
  snapshotReceivedAt: number | null;
  synchronized: boolean;
  requestingStop: boolean;
  revision: string;
  responseDisabled: boolean;
  /** What starting the execution process meets now (#701). */
  execution?: ExecutionStatus;
  /** Nobody can tell yet whether the last change of the history was saved: no
   * message begins a turn before that. */
  historyUnconfirmed?: boolean;
  fileChangesEnabled: boolean;
  outputsEnabled: boolean;
  webLink: MarkdownWebLink;
  onCompact?: () => void;
  onInspectDraft?: () => void;
  /** Sends the failed request of an ended turn again, with no message. */
  onRetryRun?: (taskId: string, runId: string) => void;
  /**
   * Continues an ended turn the Host offers to continue (#701); `text` is
   * the message the user sees.
   */
  onContinueRun?: (taskId: string, runId: string, text: string) => void;
  /** Lets the execution process start again after its losses paused it. */
  onRestartExecution?: (taskId: string) => void;
  onRetryInput?: (taskId: string, operationId: string) => void;
  onDiscardInputRetry?: (taskId: string, operationId: string) => void;
  /** Deletes a message the user stopped before it started. */
  onDeleteInput?: (taskId: string, operationId: string) => void;
  /** What can be done about a message that waits for the history. */
  renderWaitingActions?: (input: WaitingInputView) => ReactNode;
  /**
   * Replaces one earlier message and reruns the conversation from it. The
   * text is this run's own recorded input as the user edited it; nothing here
   * reads the conversation back from Core.
   */
  onEditInput?: (
    taskId: string,
    runId: string,
    text: string,
    quotes: readonly MessageQuote[],
  ) => Promise<boolean>;
  /** Whether the Composer takes a quote of this conversation now. */
  quotesAvailable?: boolean;
  /** Adds selected text to the message being written. */
  onAddQuotes?: (quotes: MessageQuote[]) => void;
  onOpenSettings?: (target: "account" | "models") => void;
  /** Opens the Connectors page, for a Run a connector fault ended. */
  onOpenConnectors?: () => void;
  /** The connectors' display names, by MCP namespace. */
  connectorNames?: ConnectorNames;
  /**
   * The Metask pages a failed Run's card may open, by the current Account's
   * eligibility, never one inherited from Run history. A page opens for the
   * Run whose card asked; one that did not open says so on that card.
   */
  metaskPages?: {
    available: boolean;
    busy: boolean;
    onOpen: (page: MetaskPage, runId: string) => void;
    failedRunId: string | null;
  };
  loadFilePreview?: FilePreviewLoader;
  /** The Host's reduced image of a picture a reply shows in place. */
  loadFileThumbnail?: FileThumbnailLoader;
  describeFile?: FileDescriber;
  loadAttachmentThumbnail?: AttachmentThumbnailLoader<MediaTarget>;
  /** Opens the image a message was sent with in the media viewer. */
  onOpenSentAttachment?: (
    target: MediaTarget,
    name: string,
    opener: HTMLButtonElement,
  ) => void;
  /** Reads a Run's Tool records page by page for its execution details. */
  loadRunTools?: RunToolsLoader;
  /** The snapshot's security epoch; Tool pages from another one are dropped. */
  securityEpoch?: string;
  /** Pages already read; this view owns a fresh one when none is given. */
  runToolsCache?: RunToolsCache;
  /** Publishable canonical root of the Task Workspace, for absolute links. */
  workspaceRoot?: string | null;
  /** Present only while the Task Workspace files can be browsed, as is the next. */
  workspaceIdentity?: { workspaceId: string; workspaceEpoch: string } | null;
  onPreviewWorkspaceFile?: (
    taskId: string,
    path: string,
    opener: HTMLButtonElement,
  ) => void;
  onShowOutputs?: (taskId: string, opener: HTMLButtonElement) => void;
  onReviewFileChanges: (
    taskId: string,
    runId: string,
    opener: HTMLButtonElement,
    displayPath?: string,
  ) => void;
  onRespond: (payload: UiResponsePayload) => void;
  renderPendingUi: (props: {
    taskId: string;
    task: TaskView;
    pending: PendingUi;
    busy: boolean;
    respond: (payload: UiResponsePayload) => void;
  }) => ReactNode;
};

export function TaskContent({
  onReport,
  onRunError,
  task,
  turnStart,
  onAnswerTurnStart,
  onCancelTurnStart: onCancelTurnStartProp,
  renderRunSupplement,
  snapshotReceivedAt,
  synchronized = true,
  requestingStop,
  revision,
  responseDisabled,
  execution,
  historyUnconfirmed = false,
  fileChangesEnabled,
  outputsEnabled,
  onShowOutputs: onShowOutputsProp,
  webLink,
  onCompact,
  onInspectDraft,
  onRetryRun: onRetryRunProp,
  onContinueRun: onContinueRunProp,
  onRestartExecution: onRestartExecutionProp,
  writtenElsewhere,
  onRetryInput: onRetryInputProp,
  onDiscardInputRetry: onDiscardInputRetryProp,
  onDeleteInput: onDeleteInputProp,
  onEditInput: onEditInputProp,
  quotesAvailable = false,
  onAddQuotes,
  onOpenSettings: onOpenSettingsProp,
  onOpenConnectors: onOpenConnectorsProp,
  connectorNames = noConnectorNames,
  metaskPages,
  loadRunTools,
  securityEpoch,
  runToolsCache,
  workspaceRoot = null,
  workspaceIdentity: workspace = null,
  onPreviewWorkspaceFile: onPreviewWorkspaceFileProp,
  loadFilePreview,
  loadFileThumbnail,
  describeFile,
  loadAttachmentThumbnail,
  onOpenSentAttachment: onOpenSentAttachmentProp,
  onReviewFileChanges: onReviewFileChangesProp,
  onRespond,
  renderPendingUi,
  renderWaitingActions,
  localSubmissions,
  history,
  runManifest = emptyManifest,
  memory,
}: TaskContentProps) {
  const { locale, t } = useI18n();
  const onRetryRun = useEventCallback(onRetryRunProp);
  const onContinueRun = useEventCallback(onContinueRunProp);
  const onRestartExecution = useEventCallback(onRestartExecutionProp);
  const onRetryInput = useEventCallback(onRetryInputProp);
  const onDiscardInputRetry = useEventCallback(onDiscardInputRetryProp);
  const onDeleteInput = useEventCallback(onDeleteInputProp);
  const onCancelTurnStart = useEventCallback(onCancelTurnStartProp);
  const onEditInput = useEventCallback(onEditInputProp);
  const onOpenSettings = useEventCallback(onOpenSettingsProp);
  const onOpenConnectors = useEventCallback(onOpenConnectorsProp);
  const onShowOutputs = useEventCallback(onShowOutputsProp);
  const onPreviewWorkspaceFile = useEventCallback(onPreviewWorkspaceFileProp);
  const onOpenSentAttachment = useEventCallback(onOpenSentAttachmentProp);
  const onReviewFileChanges = useEventCallback(onReviewFileChangesProp);
  const report = useEventCallback(
    onReport && task
      ? (request: FeedbackRequest) =>
          onReport({ ...request, sessions: [task.id], taskId: task.id })
      : undefined,
  );
  const onOpenMetaskPage = useEventCallback(metaskPages?.onOpen);
  const workspaceIdentity = useMemo(
    () =>
      workspace && {
        workspaceId: workspace.workspaceId,
        workspaceEpoch: workspace.workspaceEpoch,
      },
    [workspace?.workspaceId, workspace?.workspaceEpoch],
  );
  useEffect(() => {
    if (!task || !onRunError) return;
    for (const run of task.runs)
      if (run.terminal?.modelError) onRunError(task, run);
  }, [task, onRunError]);
  const [toolsCache] = useState(() => runToolsCache ?? new RunToolsCache());
  // Run ids restart in every Task: pages of another Task or security epoch
  // are dropped as soon as this view shows a different one.
  useEffect(() => {
    toolsCache.retain(task?.id, securityEpoch);
  }, [toolsCache, task?.id, securityEpoch]);
  const viewport = useRef<HTMLDivElement>(null);
  const selectionMenu = useSelectionQuoteMenu({
    viewport,
    available: quotesAvailable,
    onAddQuotes,
  });
  const [localMemory] = useState(createTaskReadingMemory);
  const { reading, sent, edits, processDisclosure, toolDisclosure } =
    memory ?? localMemory;
  const restoringTask = useRef<string | null>(null);
  /**
   * Where this view last put the scroll position or saw it settle. A scroll
   * event that lands anywhere else is the reader scrolling.
   */
  const placedTop = useRef<number | null>(null);
  /** Runs while the reader's scrolling waits to settle. */
  const readerScroll = useRef<ReturnType<typeof setTimeout> | null>(null);
  /**
   * Where the reader's latest scroll event left them, and how far above the
   * bottom. Output that arrives while their scrolling settles moves the
   * bottom away, and that distance is not theirs.
   */
  const readerAt = useRef<{ top: number; distance: number } | null>(null);
  /** Destination of a smooth scroll this view started, until it ends. */
  const smoothTarget = useRef<number | null>(null);
  /**
   * What the user is opening or closing, and where it was, until the
   * conversation shows it so. `part` is the content the control belongs to.
   */
  const toggled = useRef<{
    control: Element;
    controlTop: number;
    part: Element;
    partTop: number;
    wasOpen: boolean;
  } | null>(null);
  /** Parts the user opened whose records are still being read. */
  const opening = useRef(new Set<Element>());
  const [toggles, setToggles] = useState(0);
  /** Records a position this view set; it replaces any smooth scroll. */
  function placed(node: HTMLDivElement) {
    placedTop.current = node.scrollTop;
    smoothTarget.current = null;
  }
  function cancelReaderScroll() {
    if (readerScroll.current !== null) clearTimeout(readerScroll.current);
    readerScroll.current = null;
    readerAt.current = null;
  }

  const previousTaskId = useRef<string | null>(null);
  const historyRequestPending = useRef(false);
  const previousLayout = useRef<{
    taskId: string;
    firstRunId: string | null;
    height: number;
    /** The Run in flight then. */
    activeRunId: string | null;
  } | null>(null);
  const [showJumpLatest, setShowJumpLatest] = useState(false);
  const [railPosition] = useState(createRailPosition);
  const [pendingJump, setPendingJump] = useState<PendingJump | null>(null);
  const [scrollable, setScrollable] = useState(false);
  const rail = useMemo(() => railEntries(runManifest), [runManifest]);
  const [editing, setEditing] = useState<{
    taskId: string;
    runId: string;
    text: string;
    quotes: readonly MessageQuote[];
    /** The stopped message this is, which the Host keeps meanwhile. */
    stopped?: string;
  } | null>(null);
  const [nowUnixMs, setNowUnixMs] = useState(() => Date.now());
  const hasRunTimes =
    task?.runs.some(
      (run) => run.submittedAtUnixMs !== null || run.finishedAtUnixMs !== null,
    ) ?? false;
  const currentRun = task
    ? (task.runs.find((run) => run.id === task.currentRunId) ??
      task.runs.at(-1) ??
      null)
    : null;
  const [planCache] = useState<ReadingPlanCache>(() => new WeakMap());
  const plan = task
    ? deriveTaskReadingPlan(task, localSubmissions, planCache)
    : null;
  const taskId = task?.id;
  const taskTitle = task?.title ?? "";
  const elsewhere = placeAmongRuns(
    task ? (writtenElsewhere ?? []) : [],
    plan?.runs.map(({ run }) => run.id) ?? [],
    Boolean(history?.available),
  );
  const stretchStart = goalStretchStart(runManifest, task?.runs[0]);
  const [stretchCache] = useState<GoalStretchCache>(() => new WeakMap());
  const stretches = goalStretches(plan?.runs ?? [], {
    parted: (runId) => elsewhere.has(runId),
    partial: stretchStart !== null,
    inUse:
      viewport.current
        ?.querySelector("[data-media-in-use]")
        ?.closest<HTMLElement>("[data-run-id]")?.dataset.runId ?? null,
    cache: stretchCache,
  });
  const openStretches = new Set(
    [...new Set(stretches.values())].filter(({ plans }) =>
      plans.some(keepsOpen),
    ),
  );
  const [, setStretchRevision] = useState(0);
  const retryDisabled =
    !synchronized ||
    Boolean(task?.sessionCloseRetryAvailable) ||
    task?.lifecycle === "closing";
  // Another application has the conversation, or its news is not here yet: a
  // message sent again now would only come back again.
  const resendDisabled =
    retryDisabled || task?.sharing?.controls.send === false;
  // The Host says whether the conversation can be changed now: retried, gone
  // on with, or edited. Only a shared one ever cannot for that.
  const changeHeld = task?.sharing?.controls.change === false;
  const canEdit =
    !retryDisabled &&
    task?.activeOperation === null &&
    task?.approvalChange === null;
  // No recovery is offered while anything else holds the Task (#701).
  const taskIdle =
    canEdit &&
    !task?.inputSubmissions.some((record) => record.state === "waiting");
  const localNodes = new Map(
    localSubmissions?.map((item) => [item.operationId, item.content]),
  );
  /**
   * Whether a turn of a stretch keeps it open. What the user did with the line
   * counts for the turns it folded then. Of any other it is where they opened
   * its work, or read its reply as it folds: what is on screen for them is not
   * taken away.
   */
  function keepsOpen(
    { run, presentation }: RunReadingPlan,
    index: number,
    plans: readonly RunReadingPlan[],
  ) {
    const disclosure = (part: string) =>
      processDisclosure.get(`${taskId}:${run.id}:${part}`);
    const chosen = disclosure("stretch");
    if (chosen !== undefined) return chosen;
    if (presentation.active) return false;
    if (disclosure(`fold:${run.id}`) ?? disclosure("opened")) return true;
    const saved = taskId ? reading.get(taskId) : undefined;
    return (
      index < plans.length - 1 &&
      saved?.followingLatest === false &&
      Boolean(saved.anchor?.entryId?.startsWith(`${run.id}:output:`))
    );
  }
  function setStretchOpen({ plans, completed }: GoalStretch, open: boolean) {
    for (const { run } of completed ? plans : plans.slice(0, -1))
      processDisclosure.set(`${taskId}:${run.id}:stretch`, open);
  }
  // It stays open once it was, wherever the reader goes from there.
  useLayoutEffect(() => {
    for (const stretch of openStretches) setStretchOpen(stretch, true);
  });
  const onToggleStretch = useEventCallback((runId: string) => {
    const stretch = stretches.get(runId);
    if (!stretch) return;
    setStretchOpen(stretch, !openStretches.has(stretch));
    setStretchRevision((value) => value + 1);
  });
  /** The Run a stretch was last loaded down to, until the user goes further. */
  const stretchLoad = useRef<{ taskId: string; runId: string } | null>(null);
  const firstRunId = task?.runs[0]?.id;
  // A stretch is read whole: a page cuts it anywhere. What the last page of it
  // brought along is not: that could go on through all of the history.
  useEffect(() => {
    if (!taskId || !firstRunId || !stretchStart) return;
    if (!synchronized || history?.loading) return;
    const last = stretchLoad.current;
    if (last?.taskId === taskId && BigInt(firstRunId) <= BigInt(last.runId))
      return;
    stretchLoad.current = { taskId, runId: stretchStart };
    history?.onRequest?.(stretchStart);
  }, [taskId, firstRunId, stretchStart, synchronized, history?.loading]);
  function renderOutside(entry: RunReadingEntry) {
    return entry.kind === "submission" ? (
      renderSubmission(entry.input)
    ) : entry.kind === "local" ? (
      <Fragment key={entry.identity}>
        {localNodes.get(entry.operationId)}
      </Fragment>
    ) : null;
  }
  const latestRunInfoId = task?.runs
    .filter(
      (run) =>
        run.terminal &&
        (run.execution.model ||
          responseCopyEligible(run) ||
          formatRunTimestamp(locale, run.finishedAtUnixMs, nowUnixMs)),
    )
    .at(-1)?.id;
  const latestInputId =
    task?.runs
      .filter(
        (run) =>
          run.additionalInputs.length > 0 ||
          (run.input.kind !== "retry" &&
            run.input.kind !== "goal" &&
            !plan?.transferred.has(run.id)),
      )
      .at(-1)?.id ?? null;
  /** The message in the way may be on a page that is not loaded, or hold what
   * cannot be edited here; then the notice alone says what to do. */
  const editEarlier = (refused: RunView) => {
    const id = refused.refusedInput?.goBackTo;
    const earlier = id ? task?.runs.find((run) => run.id === id) : undefined;
    const text =
      taskId && onEditInput && canEdit && earlier?.editAdmitted
        ? editableRunText(earlier.input)
        : null;
    if (!taskId || !earlier || text === null) return undefined;
    return () => {
      // The editor takes the focus where it is; it may be far above.
      scrollToRun(earlier.id);
      setEditing({
        taskId,
        runId: earlier.id,
        text,
        quotes:
          earlier.input.kind === "text" ? (earlier.input.quotes ?? []) : [],
      });
    };
  };
  /** The turn, if its message reads here: one that went on with insertions
   * reads as those. */
  const readableRun = (runId: string) =>
    task?.runs.find(
      (run) => run.id === runId && !plan?.transferred.has(run.id),
    );
  // An edit stopped before it began opens its editor again, once: not over
  // what is being written, nor for a turn that is not here to be replaced.
  useEffect(() => {
    const written = task && edits.get(task.id);
    if (
      !written ||
      !task.inputSubmissions.some(
        ({ submission, state }) =>
          submission.operationId === written.operationId &&
          state === "cancelled",
      )
    )
      return;
    edits.delete(task.id);
    const { operationId, ...edit } = written;
    if (editing || !readableRun(edit.runId)?.editAdmitted) return;
    scrollToRun(edit.runId);
    setEditing({ ...edit, taskId: task.id, stopped: operationId });
  });
  const inEditor =
    editing?.taskId === taskId && editing && readableRun(editing.runId)
      ? editing.stopped
      : undefined;
  const renderRunInput = useCallback(
    (run: ReturnType<typeof readingInputRun>, anchoredOperationId?: string) => {
      // A retry has no message: its reply follows the turn it retried.
      if (!taskId || run.input.kind === "retry") return null;
      const readingId = runMessageReadingId(run);
      if (run.input.kind === "goal")
        return (
          <p
            className="conversation-goal-round"
            tabIndex={-1}
            data-reading-id={readingId}
          >
            <Icon name="goal" />
            <span>{t("goal.round")}</span>
          </p>
        );
      const editText =
        onEditInput && run.editAdmitted && canEdit
          ? editableRunText(run.input)
          : null;

      if (editing?.taskId === taskId && editing.runId === run.id) {
        const close = () => {
          setEditing((current) => (current === editing ? null : current));
          if (editing.stopped) onDeleteInput?.(taskId, editing.stopped);
        };
        return (
          <RunInputEditor
            key={anchoredOperationId}
            readingId={readingId}
            text={editing.text}
            quotes={editing.quotes}
            disabled={editText === null}
            sendDisabled={changeHeld}
            onChange={(text) => setEditing({ ...editing, text })}
            onRemoveQuote={(index) =>
              setEditing({
                ...editing,
                quotes: editing.quotes.filter((_, at) => at !== index),
              })
            }
            onCancel={close}
            onSend={async (text) => {
              if (await onEditInput?.(taskId, run.id, text, editing.quotes))
                close();
            }}
          />
        );
      }

      const footer = (
        <MessageInfoBar
          role="user"
          time={formatRunTimestamp(
            locale,
            run.submission?.receivedAtUnixMs ?? run.submittedAtUnixMs,
            nowUnixMs,
          )}
          latest={run.id === latestInputId && !run.hasAdditionalInputs}
          onCopy={runInputCopyAction(run.input)}
          onEdit={
            editText === null
              ? undefined
              : () =>
                  setEditing({
                    taskId,
                    runId: run.id,
                    text: editText,
                    quotes:
                      run.input.kind === "text" ? (run.input.quotes ?? []) : [],
                  })
          }
          editDisabled={changeHeld}
        />
      );
      const input = (
        <TaskInput
          input={run.input}
          media={{ taskId, message: runMessage(run) }}
          loadThumbnail={loadAttachmentThumbnail}
          onOpenAttachment={onOpenSentAttachment}
        />
      );
      return anchoredOperationId ? (
        <UserInputMessage
          key={anchoredOperationId}
          operationId={anchoredOperationId}
          footer={footer}
        >
          {input}
        </UserInputMessage>
      ) : (
        <>
          <Message
            role="user"
            tabIndex={-1}
            className="focus-ring"
            data-reading-id={readingId}
          >
            {input}
          </Message>
          {footer}
        </>
      );
    },
    [
      taskId,
      onEditInput,
      onDeleteInput,
      canEdit,
      changeHeld,
      editing,
      locale,
      nowUnixMs,
      latestInputId,
      loadAttachmentThumbnail,
      onOpenSentAttachment,
    ],
  );

  const waitsForHistory = historyUnconfirmed && !isRunInFlight(task);
  const turnStartCardVisible = Boolean(
    turnStart &&
    onAnswerTurnStart &&
    onCancelTurnStart &&
    !(waitsForHistory && turnStart.state === "reading"),
  );
  // They change with every draft: only a message that has them is drawn again
  // for that.
  const waitingActions =
    waitsForHistory && startingInput(task) ? renderWaitingActions : undefined;
  const renderSubmission = useCallback(
    (record: ReadingSubmission) => {
      // The reading plan places later Run inputs at their submission anchors.
      if (record.executed)
        return renderRunInput(record.executed, record.submission.operationId);
      if (record.submission.operationId === inEditor) return null;

      const time = formatRunTimestamp(
        locale,
        record.submission.receivedAtUnixMs,
        nowUnixMs,
      );
      const turnStartReplacesLine =
        turnStartCardVisible &&
        turnStart !== null &&
        turnStart !== undefined &&
        (turnStart.state === "reading" || turnStart.state === "question") &&
        turnStart.operationId === record.submission.operationId;
      return (
        <UserInputMessage
          key={record.submission.operationId}
          operationId={record.submission.operationId}
          footer={
            record.input.kind !== "retry" && (
              <MessageInfoBar
                role="user"
                time={time}
                onCopy={runInputCopyAction(record.input)}
              />
            )
          }
          notice={
            <>
              {record.state === "waiting" ? (
                turnStartReplacesLine ? null : (
                  <StartingLine
                    message={
                      waitsForHistory ? "input.waiting_for_history" : undefined
                    }
                  >
                    {waitingActions?.(record) ??
                      (onCancelTurnStart && (
                        <CancelWaiting
                          disabled={responseDisabled}
                          onCancel={() =>
                            onCancelTurnStart(record.submission.operationId)
                          }
                        />
                      ))}
                  </StartingLine>
                )
              ) : (
                <p className="projection-note">
                  {t(
                    record.state === "cancelled"
                      ? "input.cancelled"
                      : "input.unexecuted",
                  )}
                </p>
              )}
              {record.reason && record.state === "failed" && (
                <p className="projection-note">
                  {t(`mutation.reason.${record.reason}` as MessageId, {
                    task:
                      record.blockingTaskId === taskId
                        ? taskTitle
                        : (record.blockingTaskId ?? ""),
                  })}
                </p>
              )}
              {record.inputSize && (
                <p className="projection-note">
                  {t("input.size_limit", record.inputSize)}
                </p>
              )}
              {record.state === "failed" &&
                record.reason === "checkpoint_budget_required" &&
                task?.compactBlocker === null &&
                onCompact && (
                  <Button
                    type="button"
                    size="sm"
                    variant="secondary"
                    disabled={!synchronized || responseDisabled}
                    onClick={onCompact}
                  >
                    {t("run.compact_conversation")}
                  </Button>
                )}
              {record.state === "failed" &&
                record.reason === "combined_input_too_large" &&
                onInspectDraft && (
                  <Button
                    type="button"
                    size="sm"
                    variant="ghost"
                    onClick={onInspectDraft}
                  >
                    {t("run.review_draft")}
                  </Button>
                )}
              {taskId && record.state === "cancelled" && onDeleteInput && (
                // A message the user stopped before it started: sent again
                // on its own while its copy is kept, or deleted (#701).
                <div className="flex flex-wrap gap-2">
                  {record.retryAvailable && onRetryInput && (
                    <Button
                      type="button"
                      size="sm"
                      variant="secondary"
                      disabled={resendDisabled}
                      onClick={() =>
                        onRetryInput(taskId, record.submission.operationId)
                      }
                    >
                      {t("input.resend")}
                    </Button>
                  )}
                  <Button
                    type="button"
                    size="sm"
                    variant="ghost"
                    disabled={!synchronized}
                    onClick={() =>
                      onDeleteInput(taskId, record.submission.operationId)
                    }
                  >
                    {t("input.delete")}
                  </Button>
                </div>
              )}
              {taskId &&
                record.state === "failed" &&
                record.retryAvailable &&
                onRetryInput &&
                onDiscardInputRetry && (
                  <>
                    <Button
                      type="button"
                      size="sm"
                      variant="secondary"
                      disabled={resendDisabled}
                      onClick={() =>
                        onRetryInput(taskId, record.submission.operationId)
                      }
                    >
                      {t("input.retry_original")}
                    </Button>
                    <Button
                      type="button"
                      size="sm"
                      variant="ghost"
                      disabled={!synchronized}
                      onClick={() =>
                        onDiscardInputRetry(
                          taskId,
                          record.submission.operationId,
                        )
                      }
                    >
                      {t("input.discard_retry")}
                    </Button>
                  </>
                )}
            </>
          }
        >
          {record.input.kind !== "retry" && (
            <TaskInput
              input={record.input}
              media={
                taskId
                  ? {
                      taskId,
                      message: {
                        kind: "submission",
                        operationId: record.submission.operationId,
                      },
                    }
                  : undefined
              }
              loadThumbnail={loadAttachmentThumbnail}
              onOpenAttachment={onOpenSentAttachment}
            />
          )}
        </UserInputMessage>
      );
    },
    [
      renderRunInput,
      locale,
      nowUnixMs,
      t,
      taskId,
      taskTitle,
      task?.compactBlocker,
      waitsForHistory,
      waitingActions,
      turnStartCardVisible,
      turnStart?.state,
      turnStart?.operationId,
      onCancelTurnStart,
      inEditor,
      onCompact,
      onInspectDraft,
      responseDisabled,
      resendDisabled,
      synchronized,
      onRetryInput,
      onDiscardInputRetry,
      onDeleteInput,
      loadAttachmentThumbnail,
      onOpenSentAttachment,
    ],
  );

  useEffect(() => {
    if (!hasRunTimes) return;
    setNowUnixMs(Date.now());
    const interval = window.setInterval(() => setNowUnixMs(Date.now()), 60000);
    return () => window.clearInterval(interval);
  }, [hasRunTimes, task?.id]);
  useLayoutEffect(() => {
    const node = viewport.current;
    if (!node) return;
    const taskId = task?.id ?? null;
    const before = previousLayout.current;
    const firstRunId = task?.runs[0]?.id ?? null;
    const activeRunId = task && isRunInFlight(task) ? task.currentRunId : null;
    previousLayout.current = taskId
      ? { taskId, firstRunId, height: node.scrollHeight, activeRunId }
      : null;
    // The turn on screen ended with this commit, whether or not a queued
    // message started the next one in it.
    const turnEnded =
      before?.taskId === taskId &&
      before.activeRunId !== null &&
      before.activeRunId !== activeRunId;
    // Scrolling and opening in the Task shown before do not carry over to
    // this one.
    if (previousTaskId.current !== taskId) {
      cancelReaderScroll();
      opening.current.clear();
    }
    if (!task || !taskId) {
      // Only a message whose Task is still to be made reads here.
      node.scrollTop = node.scrollHeight;
      placed(node);
      setShowJumpLatest(false);
      previousTaskId.current = null;
      return;
    }
    const intervalShrank =
      before?.taskId === taskId &&
      firstRunId &&
      before.firstRunId &&
      BigInt(firstRunId) > BigInt(before.firstRunId);
    if (
      history?.loading &&
      (previousTaskId.current !== taskId || intervalShrank)
    )
      restoringTask.current = taskId;
    if (restoringTask.current === taskId && history?.loading) return;
    if (previousTaskId.current !== taskId || restoringTask.current === taskId) {
      restoringTask.current = null;
      cancelReaderScroll();
      const saved = reading.get(taskId);
      if (!saved || saved.followingLatest) node.scrollTop = node.scrollHeight;
      else if (!restoreReadingAnchor(node, saved))
        node.scrollTop = saved.scrollTop;
      placed(node);
      if (saved) reading.set(taskId, { ...saved, scrollTop: node.scrollTop });
      settlePosition(node, task);
      previousTaskId.current = taskId;
      return;
    }
    const prepended =
      before?.taskId === taskId &&
      firstRunId &&
      before.firstRunId &&
      BigInt(firstRunId) < BigInt(before.firstRunId);
    // While the reader's scrolling settles, new output leaves the position to
    // them; only history added above them is compensated.
    if (readerScroll.current !== null && !prepended) return;
    const saved = reading.get(taskId);
    if (saved && !saved.followingLatest && restoreReadingAnchor(node, saved)) {
      placed(node);
      reading.set(taskId, { ...saved, scrollTop: node.scrollTop });
      settlePosition(node, task, turnEnded);
      return;
    }
    // Earlier history leaves a view that follows at the bottom.
    if (
      prepended &&
      (readerScroll.current !== null || saved?.followingLatest === false)
    ) {
      node.scrollTop =
        (saved?.scrollTop ?? node.scrollTop) +
        node.scrollHeight -
        before.height;
      placed(node);
      reading.set(taskId, {
        scrollTop: node.scrollTop,
        followingLatest: false,
      });
      settlePosition(node, task, turnEnded);
      return;
    }
    if (!saved || saved.followingLatest) {
      node.scrollTop = node.scrollHeight;
      placed(node);
      follow(node, taskId);
    } else settlePosition(node, task, turnEnded);
  }, [task?.id, task?.runs, revision, history?.loading]);
  useLayoutEffect(() => {
    historyRequestPending.current = history?.loading ?? false;
  }, [task?.id, task?.runs[0]?.id, history?.loading, synchronized]);
  // Runs after the reading position above is restored for this commit: a
  // waiting jump lands once its Run is in the loaded interval, and ends when
  // its Task or its Run is gone.
  useLayoutEffect(() => {
    if (!pendingJump) return;
    if (!pendingRailJumpValid(pendingJump, task?.id ?? null, runManifest)) {
      setPendingJump(null);
      history?.onRelease?.(pendingJump.taskId, pendingJump.keepFrom);
      return;
    }
    if (restoringTask.current !== null) return;
    if (scrollToRun(pendingJump.runId)) setPendingJump(null);
  });
  // What the user sent themselves brings the view to the latest once it
  // reads in the conversation, from wherever they were and before any
  // position still waiting for history is restored.
  useLayoutEffect(() => {
    const node = viewport.current;
    const input = task && sent.get(task.id);
    if (!node || !input || !sentInputShown(task, localSubmissions, input))
      return;
    sent.delete(task.id);
    cancelPendingJump();
    cancelReaderScroll();
    opening.current.clear();
    restoringTask.current = null;
    previousTaskId.current = task.id;
    node.scrollTop = node.scrollHeight;
    placed(node);
    follow(node, task.id);
  });
  useLayoutEffect(() => {
    settleToggle();
  });
  // The click has been handled and rendered: a control that shows no change
  // by now opened nothing. The browser opens a details element after that.
  useLayoutEffect(() => {
    if (!toggled.current?.control.matches("summary")) toggled.current = null;
  }, [toggles]);
  // The rail follows the reading position without re-rendering the
  // conversation; only a change of overflow re-renders this component.
  useLayoutEffect(() => {
    const node = viewport.current;
    if (!task || !node) {
      railPosition.set(null);
      return;
    }
    const saved = reading.get(task.id);
    const following = saved?.followingLatest ?? true;
    // The saved anchor is the reading position this commit restored; only a
    // position saved without one is measured again.
    railPosition.set(
      railCurrentRun(
        rail,
        following
          ? null
          : (saved?.anchor?.runId ?? readingAnchor(node)?.runId ?? null),
        following,
      ),
    );
    const overflow = node.scrollHeight > node.clientHeight + 1;
    if (overflow !== scrollable) setScrollable(overflow);
  });
  /** The latest output is followed from where this view is, or is going. */
  function follow(node: HTMLDivElement, taskId: string) {
    reading.set(taskId, {
      scrollTop: smoothTarget.current ?? node.scrollTop,
      followingLatest: true,
    });
    railPosition.set(railCurrentRun(rail, null, true));
    setShowJumpLatest(false);
  }
  /** The reader stays where they are; the latest output is not followed. */
  function keepPlace(node: HTMLDivElement, taskId: string) {
    const anchor = readingAnchor(node);
    reading.set(taskId, {
      scrollTop: node.scrollTop,
      followingLatest: false,
      anchor,
    });
    railPosition.set(railCurrentRun(rail, anchor?.runId ?? null, false));
  }
  /**
   * What the position means once this view or the layout, not the reader,
   * has moved it. Between turns, and as one ends, the very bottom is the
   * latest, so following goes on from there. During a turn it is not: a step
   * folding away brings the bottom up to someone reading above it, and the
   * next output would take them along. Nor is it while records are still
   * being read, which move the bottom away again. The jump shows only while
   * something lies below.
   */
  function settlePosition(
    node: HTMLDivElement,
    shown: TaskView,
    turnEnded = false,
  ) {
    const following = reading.get(shown.id)?.followingLatest ?? true;
    const below =
      scrollFloor(node) - (smoothTarget.current ?? node.scrollTop) >= 1;
    if (
      !following &&
      !below &&
      (turnEnded || !isRunInFlight(shown)) &&
      !recordsLoading(node)
    )
      follow(node, shown.id);
    else setShowJumpLatest(!following && below);
  }
  /**
   * The user opens or closes content in the conversation. Every such control
   * says so to assistive technology, and the keyboard clicks it too, so no
   * part of the conversation has to deal with scrolling.
   *
   * This only notes where the control is, before anything handles the click.
   * A real click renders what a capturing handler changes before the control
   * handles it, so rendering is asked for on the way up (`onViewportClick`),
   * together with the control's own update.
   */
  function noteToggle(target: EventTarget) {
    const node = viewport.current;
    const control =
      target instanceof Element ? target.closest(disclosureSelector) : null;
    if (!node || !control) return;
    stopSmoothScroll();
    const part = control.closest("section, li, details") ?? control;
    toggled.current = {
      control,
      controlTop: viewportOffset(node, control),
      part,
      partTop: viewportOffset(node, part),
      wasOpen: disclosureOpen(control),
    };
  }
  /**
   * Once what the user opened or closed shows so, its control is put back
   * where they clicked it. Returns whether that was now.
   */
  function settleToggle() {
    const node = viewport.current;
    const toggle = toggled.current;
    if (!node || !toggle) return false;
    const { control, part } = toggle;
    // The control may be gone with what it did, such as reading again.
    const stays = control.isConnected;
    if (!task || !part.isConnected || restoringTask.current !== null) {
      toggled.current = null;
      return false;
    }
    if (stays && disclosureOpen(control) === toggle.wasOpen) return false;
    toggled.current = null;
    cancelReaderScroll();
    node.scrollTop += stays
      ? viewportOffset(node, control) - toggle.controlTop
      : viewportOffset(node, part) - toggle.partTop;
    placed(node);
    settleOpened(node, task, stays && toggle.wasOpen);
    if (recordsLoading(part)) opening.current.add(part);
    return true;
  }
  /**
   * What the user opened leaves the reader where they are: following goes on
   * only while the latest still shows. Closing content down to the very
   * bottom follows, also during a turn, since the user did it themselves.
   */
  function settleOpened(node: HTMLDivElement, shown: TaskView, closed = false) {
    const following = reading.get(shown.id)?.followingLatest ?? true;
    const below = scrollFloor(node) - node.scrollTop >= 1;
    if (!below && (following || (closed && !recordsLoading(node)))) {
      follow(node, shown.id);
      return;
    }
    keepPlace(node, shown.id);
    settlePosition(node, shown);
  }
  /**
   * Whether the reader is scrolling is read from the position alone: a
   * scroll event that does not land where this view last put the position
   * is theirs, so scrolling inside a nested code or tool area is not. Their
   * scrolling changes following only once it settles, except that reaching
   * the very bottom follows again at once.
   */
  function updateReadingState() {
    const node = viewport.current;
    if (!node || !task || restoringTask.current !== null) return;
    const floor = scrollFloor(node);
    const target = smoothTarget.current;
    if (target !== null) {
      // This view's own smooth scroll is still on its way.
      if (Math.abs(node.scrollTop - Math.min(target, floor)) <= 0.5)
        placed(node);
      return;
    }
    // Content shrinking under the position moves it only to the new bottom.
    // Until the reader's scrolling settles, every scroll event is theirs.
    const placedAt = Math.min(placedTop.current ?? node.scrollTop, floor);
    if (
      readerScroll.current === null &&
      Math.abs(node.scrollTop - placedAt) <= 0.5
    ) {
      placedTop.current = node.scrollTop;
      settlePosition(node, task);
      return;
    }
    if (floor - node.scrollTop < 1) {
      const reader = readerAt.current;
      if (reader && node.scrollTop < reader.top && isRunInFlight(task)) {
        // Content shrank under a reader still scrolling: the bottom came up
        // to them, they did not reach it.
        reader.top = node.scrollTop;
        settlePosition(node, task);
        return;
      }
      cancelReaderScroll();
      opening.current.clear();
      placedTop.current = node.scrollTop;
      follow(node, task.id);
      return;
    }
    readerAt.current = {
      top: node.scrollTop,
      distance: floor - node.scrollTop,
    };
    readerScroll.current ??= setTimeout(
      settleReaderScroll,
      readerScrollSettleMs,
    );
    const saved = reading.get(task.id);
    if (!saved || saved.followingLatest) return;
    // The reading position moves with the reader, so history added above
    // keeps their place.
    keepPlace(node, task.id);
    settlePosition(node, task);
    if (node.scrollTop < saved.scrollTop) loadEarlierHistory();
  }
  const settleReaderScroll = useEventCallback(() => {
    if (readerScroll.current === null) return;
    const distance = readerAt.current?.distance;
    cancelReaderScroll();
    const node = viewport.current;
    if (node && task && restoringTask.current === null)
      settleReading(node, task, distance);
  });
  /**
   * How far above the bottom scrolling stopped decides following: near the
   * bottom it goes on and the view returns to the bottom, further up it
   * stops and the reading place is kept.
   */
  function settleReading(
    node: HTMLDivElement,
    shown: TaskView,
    distance = scrollFloor(node) - node.scrollTop,
  ) {
    if (distance <= followDistance) {
      node.scrollTop = node.scrollHeight;
      placed(node);
      follow(node, shown.id);
      return;
    }
    const scrolledUp = node.scrollTop < (placedTop.current ?? node.scrollTop);
    placedTop.current = node.scrollTop;
    keepPlace(node, shown.id);
    settlePosition(node, shown);
    if (scrolledUp) loadEarlierHistory();
  }
  /** A smooth scroll this view started has ended; short of its target, the reader stopped it. */
  function endSmoothScroll(node: HTMLDivElement, target: number) {
    smoothTarget.current = null;
    if (
      task &&
      Math.abs(node.scrollTop - Math.min(target, scrollFloor(node))) >
        followDistance
    )
      settleReading(node, task);
    else placedTop.current = node.scrollTop;
  }
  function onViewportScrollEnd() {
    const node = viewport.current;
    const target = smoothTarget.current;
    if (node && target !== null) endSmoothScroll(node, target);
    else settleReaderScroll();
  }
  /** The reader acts during a smooth scroll this view started: it stops where it is. */
  function stopSmoothScroll() {
    const node = viewport.current;
    const target = smoothTarget.current;
    if (!node || target === null) return;
    node.scrollTo({ top: node.scrollTop, behavior: "instant" });
    endSmoothScroll(node, target);
  }
  function loadEarlierHistory() {
    const node = viewport.current;
    if (
      !node ||
      node.scrollTop >= 100 ||
      !task ||
      !history?.available ||
      history.loading ||
      !synchronized ||
      historyRequestPending.current
    )
      return;
    historyRequestPending.current = true;
    stretchLoad.current = null;
    reading.set(task.id, {
      scrollTop: node.scrollTop,
      followingLatest: false,
      anchor: readingAnchor(node),
    });
    history.onLoad();
  }
  function canScrollHistoryAtTop(target: EventTarget | null) {
    const node = viewport.current;
    if (!node || node.scrollTop > 0) return false;
    // Let nested code/tool viewports consume their own upward scrolling first.
    for (
      let element = target instanceof Element ? target : null;
      element && element !== node;
      element = element.parentElement
    ) {
      if (element.scrollTop > 0 && element.scrollHeight > element.clientHeight)
        return false;
    }
    return true;
  }
  function jumpToLatest() {
    const node = viewport.current;
    if (!node || !task) return;
    cancelPendingJump();
    cancelReaderScroll();
    opening.current.clear();
    const floor = scrollFloor(node);
    if (floor - node.scrollTop < 1) placed(node);
    else {
      smoothTarget.current = floor;
      node.scrollTo({ top: node.scrollHeight, behavior: "smooth" });
    }
    follow(node, task.id);
  }
  /** Ends a waiting rail jump and stops the history it asked for. */
  function cancelPendingJump() {
    if (!pendingJump) return;
    setPendingJump(null);
    history?.onRelease?.(pendingJump.taskId, pendingJump.keepFrom);
  }
  /**
   * Scrolls a loaded Run's own message to the top of the viewport and saves
   * that as the reading position, so a re-render or resize during a smooth
   * scroll restores the destination instead of the place it started from.
   */
  function scrollToRun(runId: string) {
    const node = viewport.current;
    const run = task?.runs.find((candidate) => candidate.id === runId);
    if (!node || !task || !run) return false;
    const readingId = runMessageReadingId(run);
    const target =
      node.querySelector<HTMLElement>(
        `[data-reading-id="${CSS.escape(readingId)}"]`,
      ) ??
      node.querySelector<HTMLElement>(`[data-run-id="${CSS.escape(runId)}"]`);
    if (!target) return false;
    const distance =
      target.getBoundingClientRect().top -
      node.getBoundingClientRect().top -
      railJumpOffset;
    const top = Math.max(
      0,
      Math.min(
        node.scrollTop + distance,
        node.scrollHeight - node.clientHeight,
      ),
    );
    const followingLatest =
      node.scrollHeight - top - node.clientHeight <= followDistance;
    cancelReaderScroll();
    opening.current.clear();
    reading.set(task.id, {
      scrollTop: top,
      followingLatest,
      anchor: followingLatest
        ? undefined
        : {
            runId,
            entryId: target.dataset.readingId,
            offset: railJumpOffset,
          },
    });
    railPosition.set(railCurrentRun(rail, runId, followingLatest));
    setShowJumpLatest(!followingLatest);
    const behavior = railScrollBehavior(
      distance,
      node.clientHeight,
      window.matchMedia?.("(prefers-reduced-motion: reduce)").matches ?? false,
    );
    node.scrollTo({ top, behavior });
    if (behavior === "smooth" && Math.abs(node.scrollTop - top) > 0.5)
      smoothTarget.current = top;
    else placed(node);
    // The landing message takes focus so assistive technology reads where
    // the jump went; it is already a programmatic focus target.
    const message = target.matches("[tabindex]")
      ? target
      : target.querySelector<HTMLElement>("[tabindex='-1']");
    message?.focus({ preventScroll: true });
    return true;
  }
  function jumpToRun(runId: string) {
    const node = viewport.current;
    if (!task || !node) return;
    if (scrollToRun(runId)) {
      // A loaded choice replaces any jump still waiting for history.
      cancelPendingJump();
      return;
    }
    const keepFrom = task.runs[0]?.id;
    if (!synchronized || !history?.onRequest || !keepFrom) return;
    const earlier = pendingJump?.taskId === task.id ? pendingJump : null;
    // A new target replaces the waiting one: release its request first so a
    // later target does not keep loading toward the earlier one.
    if (earlier) history.onRelease?.(task.id, earlier.keepFrom);
    // Loading prepends pages above the reader; hold the current place until
    // the target arrives instead of following the latest output.
    reading.set(task.id, {
      scrollTop: node.scrollTop,
      followingLatest: false,
      anchor: readingAnchor(node),
    });
    setShowJumpLatest(scrollFloor(node) - node.scrollTop >= 1);
    stretchLoad.current = null;
    setPendingJump({
      taskId: task.id,
      runId,
      keepFrom: earlier ? earlier.keepFrom : keepFrom,
    });
    history.onRequest(runId);
  }
  const jumpRef = useRef(jumpToRun);
  jumpRef.current = jumpToRun;
  const onRailJump = useCallback((runId: string) => jumpRef.current(runId), []);
  const followDeferredOutput = useCallback(() => {
    const node = viewport.current;
    const taskId = task?.id;
    if (!node || !taskId || readerScroll.current !== null) return;
    const saved = reading.get(taskId);
    if (saved && !saved.followingLatest) return;
    node.scrollTop = node.scrollHeight;
    placed(node);
    reading.set(taskId, {
      scrollTop: node.scrollTop,
      followingLatest: true,
    });
    setShowJumpLatest(false);
  }, [task?.id]);
  const onLayoutResize = useEventCallback(() => {
    if (settleToggle()) return;
    const node = viewport.current;
    // While the reader's scrolling settles, the position stays theirs.
    if (
      !node ||
      !task ||
      restoringTask.current !== null ||
      readerScroll.current !== null
    )
      return;
    const saved = reading.get(task.id);
    if (!saved || saved.followingLatest) {
      node.scrollTop = node.scrollHeight;
      placed(node);
      return;
    }
    if (restoreReadingAnchor(node, saved)) placed(node);
    reading.set(task.id, { ...saved, scrollTop: node.scrollTop });
    settlePosition(node, task);
  });
  /**
   * Records that were being read show now. In content the user opened they
   * belong to that same action; anywhere else they are a change of layout.
   */
  const onRecordsShown = useEventCallback((group: Element) => {
    const node = viewport.current;
    const part = [...opening.current].find((item) => item.contains(group));
    if (!part) {
      onLayoutResize();
      return;
    }
    if (!recordsLoading(part)) opening.current.delete(part);
    // While the reader's scrolling settles, the position stays theirs.
    if (
      node &&
      task &&
      restoringTask.current === null &&
      readerScroll.current === null
    )
      settleOpened(node, task);
  });
  useEffect(() => {
    const node = viewport.current;
    const content = node?.firstElementChild;
    if (!node || !content || !task || typeof ResizeObserver === "undefined")
      return;
    const observer = new ResizeObserver(onLayoutResize);
    // What lies below also changes with the height of the viewport.
    observer.observe(node);
    observer.observe(content);
    return () => observer.disconnect();
  }, [task?.id, reading]);
  useEffect(() => () => cancelReaderScroll(), []);
  const renderElsewhere = (afterRunId: string | null) =>
    elsewhere
      .get(afterRunId)
      ?.map(({ key, content }) => <Fragment key={key}>{content}</Fragment>);
  return (
    <>
      <Conversation
        aria-label={task?.title}
        viewportRef={viewport}
        onViewportScroll={updateReadingState}
        onViewportScrollEnd={onViewportScrollEnd}
        onViewportWheel={(event) => {
          stopSmoothScroll();
          // Scrolling by hand ends a rail jump that is still waiting.
          if (event.deltaY !== 0) cancelPendingJump();
          if (
            !event.defaultPrevented &&
            event.deltaY < 0 &&
            canScrollHistoryAtTop(event.target)
          )
            loadEarlierHistory();
        }}
        onViewportPointerDown={(event) => {
          stopSmoothScroll();
          // A press on the viewport itself is its scrollbar.
          if (event.target === event.currentTarget) cancelPendingJump();
        }}
        onViewportTouchStart={stopSmoothScroll}
        onViewportClickCapture={(event) => noteToggle(event.target)}
        onViewportMouseDownCapture={selectionMenu.onMouseDownCapture}
        onViewportContextMenu={selectionMenu.onContextMenu}
        onViewportClick={() => {
          if (toggled.current) setToggles((value) => value + 1);
        }}
        onViewportKeyDown={(event) => {
          const visiblePendingApproval =
            task?.pendingUi &&
            plan?.runs.some(
              (runPlan) =>
                runPlan.run.id === currentRun?.id &&
                runPlan.pendingOrder !== null,
            )
              ? task.pendingUi
              : null;
          if (
            !event.defaultPrevented &&
            event.key === "Enter" &&
            !event.repeat &&
            !event.altKey &&
            !event.ctrlKey &&
            !event.metaKey &&
            !event.shiftKey &&
            !isInputMethodKey(event.nativeEvent) &&
            visiblePendingApproval?.kind === "permission" &&
            visiblePendingApproval.availableChoices.includes("allow_once") &&
            !responseDisabled &&
            !(
              event.target instanceof Element &&
              event.target.closest(interactiveEnterSelector)
            )
          ) {
            const requestNode = document.getElementById(
              `ui-request-${visiblePendingApproval.requestId}`,
            );
            const mountedCard =
              requestNode && viewport.current?.contains(requestNode)
                ? requestNode
                : null;
            const allowOnceButton =
              mountedCard?.querySelector<HTMLButtonElement>(
                'button[data-choice="allow_once"]',
              );
            const cardBusy =
              mountedCard?.getAttribute("aria-busy") === "true" ||
              allowOnceButton?.disabled === true;
            if (mountedCard && allowOnceButton && !cardBusy) {
              event.preventDefault();
              if (document.activeElement === mountedCard) mountedCard.blur();
              onRespond({ kind: "permission", permission: "allow_once" });
              return;
            }
          }
          const editable =
            event.target instanceof Element &&
            event.target.closest(
              "input, textarea, select, [contenteditable=true]",
            );
          if (!editable && viewportScrollKeys.has(event.key)) {
            stopSmoothScroll();
            cancelPendingJump();
          }
          if (
            !event.defaultPrevented &&
            ["ArrowUp", "PageUp", "Home"].includes(event.key) &&
            !editable &&
            canScrollHistoryAtTop(event.target)
          )
            loadEarlierHistory();
        }}
        rail={
          task &&
          railVisible({
            runCount: rail.length,
            olderHistory: Boolean(history?.available),
            scrollable,
          }) ? (
            <ConversationRail
              entries={rail}
              position={railPosition}
              loadedFrom={railLoadedFrom(rail, task.runs[0]?.id)}
              canLoad={synchronized && Boolean(history?.onRequest)}
              pendingRunId={
                pendingJump?.taskId === task.id ? pendingJump.runId : null
              }
              onJump={onRailJump}
            />
          ) : undefined
        }
        jumpToLatest={
          showJumpLatest
            ? { label: t("task.jump_latest"), onClick: jumpToLatest }
            : undefined
        }
      >
        {history?.loading && synchronized && (
          <p className="conversation-history-loading" role="status">
            <span className="conversation-history-spinner">
              <Icon name="loading" />
            </span>
            <span className="sr-only">{t("common.loading")}</span>
          </p>
        )}
        {plan?.before.map(renderOutside)}
        {renderElsewhere(null)}
        {task &&
          plan?.runs.map((runPlan) => {
            const { run } = runPlan;
            const isCurrent = run.id === currentRun?.id;
            const stretch = stretches.get(run.id);
            const lastOfStretch = stretch?.plans.at(-1) === runPlan;
            const exchange = (
              <RunExchange
                key={`${task.id}:${run.id}`}
                taskId={task.id}
                plan={runPlan}
                stretch={lastOfStretch ? stretch : undefined}
                folds={stretch !== undefined && !lastOfStretch}
                keptMedia={
                  stretch?.kept?.runId === run.id
                    ? stretch.kept.media
                    : undefined
                }
                foldOpen={stretch && openStretches.has(stretch)}
                foldCompleted={stretch?.completed}
                foldElapsedMs={
                  stretch?.plans[0] === runPlan
                    ? (stretch.elapsedMs?.toString() ?? null)
                    : undefined
                }
                onToggleFold={onToggleStretch}
                isCurrent={isCurrent}
                latestRunInfo={run.id === latestRunInfoId}
                latestInput={run.id === latestInputId}
                onEditEarlier={editEarlier(run)}
                pendingUi={
                  isCurrent &&
                  runPlan.pendingOrder !== null &&
                  task.pendingUi &&
                  renderPendingUi({
                    taskId: task.id,
                    task,
                    pending: task.pendingUi,
                    busy: responseDisabled,
                    respond: onRespond,
                  })
                }
                reviewingPermission={
                  // Something else may wait on the user beside the review.
                  isCurrent &&
                  task.permissionReviewState === "reviewing" &&
                  task.signal !== "attention"
                }
                snapshotReceivedAt={
                  runPlan.presentation.active ? snapshotReceivedAt : null
                }
                metaskPageAvailable={metaskPages?.available}
                metaskPageBusy={metaskPages?.busy}
                metaskPageFailed={metaskPages?.failedRunId === run.id}
                onReport={report}
                localNodes={runPlan.local.length ? localNodes : undefined}
                compaction={compactionLine(task.compacts, run)}
                synchronized={synchronized}
                requestingStop={requestingStop}
                execution={execution}
                taskIdle={taskIdle}
                responseDisabled={responseDisabled}
                fileChangesEnabled={fileChangesEnabled}
                outputsEnabled={outputsEnabled}
                outputsCount={task.conversationOutputs?.length ?? 0}
                onShowOutputs={onShowOutputsProp ? onShowOutputs : undefined}
                webLink={webLink}
                workspaceIdentity={workspaceIdentity}
                workspaceRoot={workspaceRoot}
                onPreviewWorkspaceFile={onPreviewWorkspaceFile}
                outputContents={currentContents(
                  task,
                  ...(stretch && (lastOfStretch || stretch.kept)
                    ? stretch.plans.map((member) => member.run)
                    : [run]),
                )}
                onCompact={task.compactBlocker === null ? onCompact : undefined}
                onRetryRun={onRetryRunProp ? onRetryRun : undefined}
                onContinueRun={onContinueRunProp ? onContinueRun : undefined}
                onRestartExecution={
                  onRestartExecutionProp ? onRestartExecution : undefined
                }
                onRetryInput={onRetryInput}
                onDiscardInputRetry={onDiscardInputRetry}
                onOpenSettings={onOpenSettings}
                onOpenConnectors={onOpenConnectors}
                connectorNames={connectorNames}
                onReviewFileChanges={onReviewFileChanges}
                loadFilePreview={loadFilePreview}
                loadFileThumbnail={loadFileThumbnail}
                describeFile={describeFile}
                loadRunTools={loadRunTools}
                securityEpoch={securityEpoch}
                renderRunSupplement={renderRunSupplement}
                retryDisabled={retryDisabled}
                resendDisabled={resendDisabled}
                changeHeld={changeHeld}
                onOpenMetaskPage={onOpenMetaskPage}
                renderRunInput={renderRunInput}
                renderSubmission={renderSubmission}
                toolsCache={toolsCache}
                processDisclosure={processDisclosure}
                toolDisclosure={toolDisclosure}
                nowUnixMs={nowUnixMs}
                followDeferredOutput={followDeferredOutput}
                onRecordsShown={onRecordsShown}
              />
            );
            return elsewhere.has(run.id) ? (
              <Fragment key={`${task.id}:${run.id}`}>
                {exchange}
                {renderElsewhere(run.id)}
              </Fragment>
            ) : (
              exchange
            );
          })}
        {task &&
          task.runs.length === 0 &&
          elsewhere.size === 0 &&
          (plan?.before.length ?? 0) === 0 &&
          (plan?.after.length ?? 0) === 0 &&
          !localSubmissions?.length && (
            <div className="ai-conversation-empty">
              <h2>{t("task.empty_title")}</h2>
              <p>{t("task.created_empty_body")}</p>
            </div>
          )}
        {task?.checkpointLimitAtRun !== undefined && (
          <p role="status" className="projection-note">
            {task.checkpointLimitAtRun === null
              ? t("run.save_limit_no_point")
              : t("run.save_limit", { run: task.checkpointLimitAtRun })}
          </p>
        )}
        {plan?.after.map(renderOutside)}
        {turnStartCardVisible &&
          turnStart &&
          onAnswerTurnStart &&
          onCancelTurnStart && (
            <TurnStartCard
              key={`${turnStart.operationId}:${turnStart.revision}:${turnStart.state}`}
              view={turnStart}
              disabled={responseDisabled}
              onAnswer={onAnswerTurnStart}
              onCancel={onCancelTurnStart}
            />
          )}
        {!task &&
          localSubmissions?.map((entry) => (
            <Fragment key={`submission:${entry.operationId}`}>
              {entry.content}
            </Fragment>
          ))}
      </Conversation>
      {selectionMenu.element}
    </>
  );
}
type RunExchangeProps = Pick<
  TaskContentProps,
  | "synchronized"
  | "requestingStop"
  | "execution"
  | "responseDisabled"
  | "fileChangesEnabled"
  | "outputsEnabled"
  | "onShowOutputs"
  | "webLink"
  | "workspaceIdentity"
  | "workspaceRoot"
  | "onPreviewWorkspaceFile"
  | "onCompact"
  | "onRetryRun"
  | "onContinueRun"
  | "onRestartExecution"
  | "onRetryInput"
  | "onDiscardInputRetry"
  | "onOpenSettings"
  | "onOpenConnectors"
  | "connectorNames"
  | "onReviewFileChanges"
  | "loadFilePreview"
  | "loadFileThumbnail"
  | "describeFile"
  | "loadRunTools"
  | "securityEpoch"
  | "renderRunSupplement"
  | "onReport"
  | "snapshotReceivedAt"
> & {
  taskId: string;
  outputsCount: number;
  /** What the files the Run shows hold by now (`currentContents`). */
  outputContents: string;
  plan: RunReadingPlan;
  /** The turns this one reads as the last of (`goal-stretch.ts`). */
  stretch?: GoalStretch;
  /** It reads as one of the turns before that: its work folds with theirs. */
  folds: boolean;
  /** Pictures and media in use, which do not move to the last turn yet. */
  keptMedia?: RunReadingPlan["flow"];
  foldOpen?: boolean;
  foldCompleted?: boolean;
  /** Only of the first of them, which has the line: what they took, or null. */
  foldElapsedMs?: string | null;
  onToggleFold: (runId: string) => void;
  isCurrent: boolean;
  latestRunInfo: boolean;
  latestInput: boolean;
  /** Opens the earlier message that keeps this one from being sent. */
  onEditEarlier?: () => void;
  pendingUi?: ReactNode;
  reviewingPermission: boolean;
  retryDisabled: boolean;
  resendDisabled: boolean;
  changeHeld: boolean;
  /** No operation, approval change or queued message holds the Task. */
  taskIdle: boolean;
  metaskPageAvailable?: boolean;
  metaskPageBusy?: boolean;
  /** The Metask page this card asked for did not open. */
  metaskPageFailed?: boolean;
  onOpenMetaskPage?: (page: MetaskPage, runId: string) => void;
  renderRunInput: (run: ReturnType<typeof readingInputRun>) => ReactNode;
  renderSubmission: (record: ReadingSubmission) => ReactNode;
  localNodes?: ReadonlyMap<string, ReactNode>;
  /** What the line under this turn says of a compaction. */
  compaction: CompactionLine | null;
  toolsCache: RunToolsCache;
  processDisclosure: TaskReadingMemory["processDisclosure"];
  toolDisclosure: TaskReadingMemory["toolDisclosure"];
  nowUnixMs: number;
  followDeferredOutput: () => void;
  onRecordsShown: (group: Element) => void;
};

type DisplayEntry = RunReadingEntry | ProcessFold;

/** One turn's work where the line over several is open. */
function FoldedTurn({ children }: { children: ReactNode }) {
  return (
    <section className="run-process run-process-fold run-folded-turn">
      <div className="run-process-body">{children}</div>
    </section>
  );
}

/** The Metask pages a failed Run's guidance may name, and their words. */
type MetaskPage = "recharge" | "membership";
const metaskPageMessages = {
  recharge: {
    label: "settings.account_recharge",
    hint: "settings.account_recharge_browser_hint",
    failed: "account.recharge_open_failed",
  },
  membership: {
    label: "account.view_membership",
    hint: "account.membership_browser_hint",
    failed: "account.membership_open_failed",
  },
} as const satisfies Record<MetaskPage, Record<string, MessageId>>;

const RunExchange = memo(function RunExchange({
  synchronized,
  requestingStop,
  execution,
  taskIdle,
  responseDisabled,
  fileChangesEnabled,
  outputsEnabled,
  outputsCount,
  onShowOutputs,
  webLink,
  workspaceIdentity,
  workspaceRoot,
  onPreviewWorkspaceFile,
  outputContents,
  onCompact,
  onRetryRun,
  onContinueRun,
  onRestartExecution,
  onRetryInput,
  onDiscardInputRetry,
  onOpenSettings,
  onOpenConnectors,
  connectorNames = noConnectorNames,
  onReviewFileChanges,
  loadFilePreview,
  loadFileThumbnail,
  describeFile,
  loadRunTools,
  securityEpoch,
  renderRunSupplement,
  taskId,
  plan,
  stretch,
  folds,
  keptMedia,
  foldOpen,
  foldCompleted,
  foldElapsedMs,
  onToggleFold,
  isCurrent,
  latestRunInfo,
  latestInput,
  onEditEarlier,
  pendingUi,
  reviewingPermission,
  retryDisabled,
  resendDisabled,
  changeHeld,
  metaskPageAvailable,
  metaskPageBusy,
  metaskPageFailed,
  onOpenMetaskPage,
  onReport,
  snapshotReceivedAt,
  renderRunInput,
  renderSubmission,
  localNodes,
  compaction,
  toolsCache,
  processDisclosure,
  toolDisclosure,
  nowUnixMs,
  followDeferredOutput,
  onRecordsShown,
}: RunExchangeProps) {
  const { run, presentation, showRoot, lastWork } = plan;
  const readingFlow = stretch?.flow ?? plan.flow;
  const { locale, t } = useI18n();
  const [, setDisclosureRevision] = useState(0);
  const terminal = run.terminal;
  const wasActive = useRef(false);
  const announceTerminal = isCurrent && terminal !== null && wasActive.current;
  useEffect(() => {
    wasActive.current = terminal === null;
  }, [terminal]);
  const guidance = terminal?.feedback.guidance;
  const compact = isCurrent && guidance === "compact_conversation" && onCompact;
  const unsent = terminal?.feedback.retryUnsent && run.submission;
  const metaskPage =
    guidance === "recharge" || guidance === "membership" ? guidance : null;
  const metaskPageAction =
    metaskPage && metaskPageAvailable && onOpenMetaskPage
      ? {
          ...metaskPageMessages[metaskPage],
          open: () => onOpenMetaskPage(metaskPage, run.id),
        }
      : null;
  const settingsTarget =
    guidance === "account_settings" || (metaskPage && !metaskPageAction)
      ? "account"
      : guidance === "model_settings"
        ? "models"
        : null;
  const connectorAction =
    guidance === "review_connector" && onOpenConnectors !== undefined;
  const primarySettingsAction =
    metaskPageAction !== null ||
    (settingsTarget !== null && onOpenSettings !== undefined) ||
    connectorAction;
  // The Host decided, on the whole Task, whether this ended turn may be
  // retried or continued (#701); the Task is idle when the card offers it.
  const offered =
    isCurrent && synchronized && taskIdle ? run.recovery?.action : null;
  const recovery =
    offered === "retry" && onRetryRun
      ? {
          label: t("run.retry"),
          help: t("run.retry_help"),
          start: () => onRetryRun(taskId, run.id),
        }
      : offered === "continue" && onContinueRun
        ? {
            label: t("run.continue"),
            help: t("run.continue_help"),
            start: () =>
              onContinueRun(taskId, run.id, t("run.continue_message")),
          }
        : null;
  const recoveryInMenu = primarySettingsAction ? recovery : null;
  const recoveryBlocker = isCurrent ? (run.recovery?.blocker ?? null) : null;
  // At most one sentence about a turn the Conversation left out (#694): why it
  // cannot go on, how it can, or that the model has lost it, with how it left
  // the shared conversation when that is why.
  const lostTurnNote: MessageId | null = recoveryBlocker
    ? `run.recovery_blocker.${recoveryBlocker}`
    : run.conversationCoverage === "excluded" &&
        recovery &&
        offered === "continue"
      ? "run.lost_turn.continue"
      : run.leftConversation
        ? `run.lost_turn.${run.leftConversation}`
        : run.forgotten
          ? "run.lost_turn.forgotten"
          : null;
  // The turn's own record of why its process went; a paused start policy
  // is lifted from here, which starts nothing by itself.
  const restartExecution =
    isCurrent &&
    terminal?.executionLoss != null &&
    execution?.availability === "paused" &&
    execution.restartAvailable &&
    // Said over the conversation, with what has to be put right first.
    execution.refusal === undefined &&
    onRestartExecution !== undefined;
  // Stop does not hold back the tools of a batch that had not started yet:
  // they may still have run, so the card says to look before continuing.
  const stoppedWithTools =
    terminal?.outcome === "cancelled" &&
    terminal.cause === "user_cancel" &&
    run.toolLog.count !== "0";
  const modelError =
    terminal?.cause === "provider_failure" ? terminal.modelError : null;
  const guidanceText = run.refusedInput
    ? t(
        run.refusedInput.replacedTurnGone &&
          run.refusedInput.kind === "message_too_long"
          ? "run.refused_input.shorten"
          : `run.refused_input.${run.refusedInput.kind}_help`,
      )
    : guidance &&
        guidance !== "none" &&
        guidance !== "account_settings" &&
        guidance !== "model_settings" &&
        guidance !== "recharge" &&
        guidance !== "membership"
      ? guidance === "review_connector" && terminal?.environmentFault
        ? t("run.guidance.review_connector", {
            name: faultConnectorName(terminal.environmentFault, connectorNames),
          })
        : terminal?.outcome === "stopped" &&
            terminal.cause === "tool_failure" &&
            guidance === "review_changes"
          ? t("run.guidance.tool_loop")
          : t(`run.guidance.${guidance}`)
      : undefined;
  const summary = terminalNoticeLabel(run, t, connectorNames);
  const collapsedModelError =
    modelError !== null && terminal?.feedback.collapseDetails === true
      ? modelError
      : null;
  const collapsedDetailFields = collapsedModelError
    ? modelErrorDetailFields(collapsedModelError)
    : [];
  const terminalDetail = collapsedModelError ? (
    guidanceText || run.refusedInput?.replacedTurnGone ? (
      <>
        {guidanceText && <span>{guidanceText}</span>}
        {run.refusedInput?.replacedTurnGone && (
          <span>{t("run.refused_input.replaced_turn_gone")}</span>
        )}
      </>
    ) : undefined
  ) : modelError && modelErrorMessageVisible(modelError) ? (
    <>
      <span className="run-service-message">{modelError.message}</span>
      {guidanceText && <span>{guidanceText}</span>}
      {run.refusedInput?.replacedTurnGone && (
        <span>{t("run.refused_input.replaced_turn_gone")}</span>
      )}
    </>
  ) : (
    guidanceText
  );
  const terminalDetails =
    collapsedModelError && collapsedDetailFields.length > 0 ? (
      <ModelErrorTechnicalDetails fields={collapsedDetailFields} />
    ) : undefined;
  const reportError =
    onReport && terminal && (run.phase === "failed" || terminal.modelError)
      ? () => onReport(runErrorRequest(run, summary))
      : undefined;
  const responseCopyable = responseCopyEligible(run);
  const finishedTime = formatRunTimestamp(
    locale,
    run.finishedAtUnixMs,
    nowUnixMs,
  );
  const finishedElapsed =
    run.terminal && run.elapsedMs != null
      ? formatElapsedDuration(locale, BigInt(run.elapsedMs) / 1000n)
      : null;
  const responseIndex = responseCopyable
    ? readingFlow.findIndex(
        (entry) =>
          entry.kind === "assistant" &&
          entry.parts.some(
            (part) =>
              part.disposition === "final" || part.disposition === "partial",
          ),
      )
    : -1;
  const visibleChanges =
    fileChangesEnabled && hasVisibleFileChanges(run.fileChanges)
      ? run.fileChanges.changes
      : null;
  const processFold = readingFlow.find((entry) => entry.kind === "fold");
  const changeFoldId = processFold?.identity ?? `run-changes:${run.id}`;
  // A step names a file only where no card of the reply does.
  const cards = useMemo(
    () =>
      new Set(
        outputsEnabled
          ? run.outputs
              .filter((output) => !output.redacted)
              .map((output) => output.displayPath)
          : [],
      ),
    [run.outputs, outputsEnabled],
  );
  const approvals = useMemo(
    () =>
      new Map<string, HandledOperation>(
        plan.handled.map((operation) => [operation.requestId, operation]),
      ),
    [plan.handled],
  );
  const refused = useMemo(
    () => new Set(plan.denials.map((denial) => denial.requestId)),
    [plan.denials],
  );
  const changeSummary = visibleChanges && (
    <RunFileChangesSummary
      changes={visibleChanges}
      onReview={(opener) => onReviewFileChanges(taskId, run.id, opener)}
    />
  );
  function isDelivery(entry: DisplayEntry) {
    return entry.kind === "outputs" || entry.kind === "media";
  }
  function isVisibleDelivery(entry: DisplayEntry) {
    return isDelivery(entry) && outputsEnabled;
  }
  let responseInfoAt: string | undefined = readingFlow[responseIndex]?.identity;
  if (responseInfoAt) {
    for (const entry of readingFlow.slice(responseIndex + 1)) {
      if (isVisibleDelivery(entry)) responseInfoAt = entry.identity;
      else if (!isDelivery(entry)) break;
    }
  } else if (!presentation.showTerminalNotice) {
    responseInfoAt = readingFlow.filter(isVisibleDelivery).at(-1)?.identity;
  }
  const lastDeliveryEntry = [...readingFlow]
    .reverse()
    .find(isDelivery)?.identity;
  const outputsEntry = outputsEnabled &&
    !folds &&
    run.terminal !== null &&
    (stretch?.plans ?? [plan]).some((one) => one.run.outputs.length > 0) &&
    outputsCount > 0 &&
    onShowOutputs && (
      <button
        type="button"
        className="run-outputs-link focus-ring"
        disabled={!synchronized || responseDisabled}
        onClick={(event) => onShowOutputs(taskId, event.currentTarget)}
      >
        <span>{t("outputs.view_all", { count: outputsCount })}</span>
        <Icon name="chevron-right" />
      </button>
    );
  const responseFooter = run.terminal &&
    (responseCopyable || finishedTime || run.execution.model) && (
      <MessageInfoBar
        role="assistant"
        time={finishedTime}
        model={run.execution.model}
        latest={latestRunInfo}
        onCopy={
          responseCopyable
            ? () => copyResponseMarkdown(run.output.response)
            : undefined
        }
      />
    );
  const runLinks = runFileReferenceLinks(run);
  /**
   * Opens the reply's output of that path, which a later turn may have renamed,
   * or else the path. The menu acts on that output, on the Run's reference to
   * the path if it has one, or on the path.
   */
  const fileLink = (name: string, reference?: RunFileLink): ReplyFileLink => {
    if (!onPreviewWorkspaceFile || !workspaceIdentity)
      return {
        unavailable: t("file_preview.link_unavailable.workspace_unavailable"),
      };
    const output = replyOutput(run, name);
    const path = output?.displayPath ?? name;
    const file = output
      ? menuFile(
          { kind: "output", taskId, runId: run.id, outputId: output.id },
          path,
          { openable: output.open !== undefined },
        )
      : menuFile(
          reference?.path === name
            ? {
                kind: "reference",
                taskId,
                runId: run.id,
                fileReferenceId: reference.id,
              }
            : { kind: "workspace", taskId, ...workspaceIdentity, path },
          path,
        );
    return {
      label: t("file_preview.open", { path }),
      onOpen: (opener) => onPreviewWorkspaceFile(taskId, path, opener),
      file,
    };
  };
  const references = new Map(
    [...runLinks].map(([text, reference]) => [
      text,
      fileLink(replyFilePath(run, text, reference), reference),
    ]),
  );
  const localLinks: ReplyLocalLinks = (destination) => {
    const link = resolveWorkspaceFileLink(destination, workspaceRoot ?? null);
    if (link.kind === "unavailable")
      return {
        unavailable: t(`file_preview.link_unavailable.${link.reason}`),
      };
    return fileLink(link.path, runLinks.get(link.path));
  };
  const disclosureKey = `${taskId}:${run.id}`;
  const expandedToolIds =
    toolDisclosure.get(disclosureKey) ?? emptyToolDisclosure;
  const touchedKey = disclosureKey + ":opened";
  function setToolExpanded(toolId: string, expanded: boolean) {
    const next = new Set(expandedToolIds);
    if (expanded) next.add(toolId);
    else next.delete(toolId);
    if (expanded && presentation.active)
      processDisclosure.set(touchedKey, true);
    toolDisclosure.set(disclosureKey, next);
    setDisclosureRevision((value) => value + 1);
  }
  function toggle(key: string, open: boolean) {
    processDisclosure.set(disclosureKey + ":" + key, open);
    if (open && presentation.active) processDisclosure.set(touchedKey, true);
    setDisclosureRevision((value) => value + 1);
  }
  const toolSourceOf = (of: RunView): RunToolSource => ({
    loader: loadRunTools,
    cache: toolsCache,
    taskId,
    runId: of.id,
    securityEpoch,
    revision: of.process.revision,
  });
  const toolSource = toolSourceOf(run);
  const lastGroup = lastWork?.kind === "group" ? lastWork : null;
  const live = liveTarget({
    presentation,
    synchronized,
    requestingStop,
    reviewingPermission,
    segments: run.process.segments,
    current: lastGroup?.segment ?? null,
  });
  const completed = run.phase === "completed";
  const supplementSlot = renderRunSupplement?.({
    taskId,
    runId: run.id,
    disabled: !synchronized || requestingStop,
  });
  const terminalNotice = presentation.showTerminalNotice && terminal !== null;
  const runOptions = Boolean(recoveryInMenu || reportError);
  // The status bar is the reply's last line: when the supplement shows
  // something, the bar leaves the reply's last message to read below it.
  // Folded with others, it reads under the reply alone.
  const footerAt = folds
    ? readingFlow[responseIndex]?.identity
    : (supplementSlot != null && supplementSlot !== false) ||
        terminalNotice ||
        runOptions ||
        lostTurnNote
      ? undefined
      : responseInfoAt;
  // Hovering the message it left still shows the bar, as it did inside it.
  const footerLeft =
    !folds && !footerAt && responseFooter ? responseInfoAt : undefined;
  const heading = (name: MessageId, elapsed: string | null) => (
    <span className="run-terminal-heading">
      {t(name)}
      {elapsed !== null && (
        <>
          {" "}
          <span aria-hidden="true">· </span>
          {elapsed}
        </>
      )}
    </span>
  );
  const terminalHeading =
    !presentation.active &&
    heading(`task.phase.${run.phase}` as MessageId, finishedElapsed);
  const compactionRow = compaction && (
    <p
      key="compaction"
      className="conversation-compaction"
      data-state={compaction}
      role={isCurrent ? "status" : undefined}
    >
      <Icon name={compaction === "failed" ? "warning" : "compact"} />
      <span>{t(`compact.line.${compaction}`)}</span>
    </p>
  );
  // The line reads right after the reply: above what the Run does now while
  // it works, and the last of its turn once it ended. It is the same element
  // in both places.
  const supplement = [
    <Fragment key="slot">{supplementSlot}</Fragment>,
    presentation.active && compactionRow,
    !folds && (
      <Fragment key="run">
        {live && !lastGroup && (
          <RunStage
            target={live}
            connectorNames={connectorNames}
            cards={cards}
          />
        )}
        {live && isCurrent && <RunStageAnnouncement target={live} />}
        <div className="run-terminal-feedback">
          {presentation.showTerminalNotice && terminal && (
            <Activity
              className={
                terminal.cause === "provider_failure"
                  ? "run-terminal-activity"
                  : undefined
              }
              state={outcomeState(terminal.outcome)}
              label={summary}
              detail={terminalDetail}
              details={terminalDetails}
              announce={announceTerminal}
              action={
                primarySettingsAction ||
                recovery ||
                restartExecution ||
                compact ||
                onEditEarlier ||
                unsent ? (
                  <div className="run-terminal-actions">
                    {onEditEarlier && (
                      <button
                        className="ai-activity-retry focus-ring"
                        data-primary="true"
                        disabled={
                          responseDisabled || !synchronized || changeHeld
                        }
                        onClick={onEditEarlier}
                      >
                        {t("run.refused_input.edit_earlier")}
                      </button>
                    )}
                    {compact && (
                      <button
                        className="ai-activity-retry focus-ring"
                        disabled={responseDisabled || !synchronized}
                        onClick={compact}
                      >
                        {t("run.compact_conversation")}
                      </button>
                    )}
                    {unsent && onRetryInput && (
                      <button
                        className="ai-activity-retry focus-ring"
                        disabled={resendDisabled || !synchronized}
                        onClick={() => onRetryInput(taskId, unsent.operationId)}
                      >
                        {t("input.retry_original")}
                      </button>
                    )}
                    {unsent && onDiscardInputRetry && (
                      <button
                        className="ai-activity-retry focus-ring"
                        disabled={retryDisabled || !synchronized}
                        onClick={() =>
                          onDiscardInputRetry(taskId, unsent.operationId)
                        }
                      >
                        {t("input.discard_retry")}
                      </button>
                    )}
                    {metaskPageAction ? (
                      <button
                        className="ai-activity-retry ai-activity-external focus-ring"
                        data-primary="true"
                        disabled={
                          responseDisabled || !synchronized || metaskPageBusy
                        }
                        title={t(metaskPageAction.hint)}
                        onClick={metaskPageAction.open}
                      >
                        <Icon name="external-link" />
                        {t(metaskPageAction.label)}
                      </button>
                    ) : connectorAction ? (
                      <button
                        className="ai-activity-retry focus-ring"
                        data-primary="true"
                        disabled={responseDisabled || !synchronized}
                        onClick={onOpenConnectors}
                      >
                        {t("inbox.open_connectors")}
                      </button>
                    ) : settingsTarget && onOpenSettings ? (
                      <button
                        className="ai-activity-retry focus-ring"
                        data-primary="true"
                        disabled={responseDisabled || !synchronized}
                        onClick={() => onOpenSettings(settingsTarget)}
                      >
                        {t(
                          settingsTarget === "account"
                            ? "run.model_error.open_account"
                            : "run.model_error.open_models",
                        )}
                      </button>
                    ) : recovery ? (
                      <button
                        className="ai-activity-retry focus-ring"
                        data-primary="true"
                        title={recovery.help}
                        disabled={responseDisabled || changeHeld}
                        onClick={recovery.start}
                      >
                        {recovery.label}
                      </button>
                    ) : null}
                    {restartExecution && (
                      <button
                        className="ai-activity-retry focus-ring"
                        title={t("run.restart_execution_help")}
                        disabled={responseDisabled || !synchronized}
                        onClick={() => onRestartExecution?.(taskId)}
                      >
                        {t("run.restart_execution")}
                      </button>
                    )}
                    {metaskPageAction && metaskPageFailed && (
                      <span className="run-terminal-action-result">
                        {t(metaskPageAction.failed)}
                      </span>
                    )}
                  </div>
                ) : undefined
              }
            />
          )}
          {runOptions && (
            <Menu.Root>
              <Menu.Trigger
                className="icon-button run-options"
                aria-label={t("run.actions")}
                title={t("run.actions")}
              >
                <Icon name="more" />
              </Menu.Trigger>
              <Menu.Portal>
                <Menu.Positioner>
                  <Menu.Popup>
                    {recoveryInMenu && (
                      <Menu.Item
                        disabled={changeHeld}
                        onClick={recoveryInMenu.start}
                      >
                        {recoveryInMenu.label}
                      </Menu.Item>
                    )}
                    {reportError && (
                      <Menu.Item className="min-h-11" onClick={reportError}>
                        {t("report.report_error")}
                      </Menu.Item>
                    )}
                  </Menu.Popup>
                </Menu.Positioner>
              </Menu.Portal>
            </Menu.Root>
          )}
        </div>
        {lostTurnNote && (
          <p
            className="projection-notice run-conversation-coverage-notice"
            role="note"
          >
            {t(lostTurnNote)}
          </p>
        )}
        {isCurrent && stoppedWithTools && (
          <p className="projection-notice" role="note">
            {t("run.stopped_tools_may_have_run")}
          </p>
        )}
        {!footerAt && responseFooter}
      </Fragment>
    ),
    !folds && !presentation.active && compactionRow,
  ];
  /** What the turn did, without a line of its own over it. */
  const foldedWork = (fold: ProcessFold | undefined) => (
    <>
      {fold?.entries.map(renderEntry)}
      {changeSummary}
    </>
  );
  function renderEntry(entry: DisplayEntry): ReactNode {
    if (entry.kind === "fold" && foldCompleted)
      return (
        foldOpen && (
          <FoldedTurn key={entry.identity}>{foldedWork(entry)}</FoldedTurn>
        )
      );
    if (entry.kind === "fold") {
      const open =
        processDisclosure.get(disclosureKey + ":" + entry.identity) ??
        processDisclosure.get(touchedKey) ??
        false;
      return (
        <section
          className="run-process run-process-fold"
          key={entry.identity}
          data-expanded={open}
          data-change-details={
            visibleChanges && entry.identity === changeFoldId ? true : undefined
          }
        >
          <button
            type="button"
            className="run-process-header focus-ring"
            aria-expanded={open}
            onClick={() => toggle(entry.identity, !open)}
          >
            <Icon name="chevron" />
            {terminalHeading}
          </button>
          {open && (
            <div className="run-process-body">
              {entry.entries.map(renderEntry)}
              {entry.identity === changeFoldId && changeSummary}
            </div>
          )}
        </section>
      );
    }
    if (entry.kind === "group") {
      const last = entry.identity === lastGroup?.identity;
      return (
        <RunProcess
          key={entry.identity}
          segment={entry.segment}
          connectorNames={connectorNames}
          live={last ? live : null}
          active={presentation.active}
          stopped={last && !presentation.active}
          // What the user opened stays open, whatever the Run does next.
          expanded={
            processDisclosure.get(disclosureKey + ":" + entry.identity) ?? false
          }
          onExpandedChange={(open) => toggle(entry.identity, open)}
          toolSource={toolSource}
          cards={cards}
          approvals={approvals}
          refused={refused}
          handled={entry.handled}
          fileChanges={fileChangesEnabled ? run.fileChanges : null}
          expandedToolIds={expandedToolIds}
          onToolExpandedChange={setToolExpanded}
          onRecordsShown={onRecordsShown}
          onReviewFileChanges={(path, opener) =>
            onReviewFileChanges(taskId, run.id, opener, path)
          }
        />
      );
    }
    if (entry.kind === "changes")
      return changeSummary ? (
        <div key={entry.identity} className="run-changes">
          {changeSummary}
        </div>
      ) : null;
    if (entry.kind === "permission-denied")
      return (
        <DeniedStep
          key={entry.identity}
          identity={entry.identity}
          denial={entry.denial}
        />
      );
    if (entry.kind === "permission-handled")
      return (
        <HandledSteps
          key={entry.identity}
          identity={entry.identity}
          handled={entry.handled}
        />
      );
    if (entry.kind === "pending")
      return (
        pendingUi && (
          <div key={entry.identity} className="ai-exchange-intervention">
            {pendingUi}
          </div>
        )
      );
    return entry.kind === "submission" ? (
      renderSubmission(entry.input)
    ) : entry.kind === "input" ? (
      <AdditionalInput
        key={entry.identity}
        input={entry.input}
        submittedTime={formatRunTimestamp(
          locale,
          entry.input.submission?.receivedAtUnixMs ?? null,
          nowUnixMs,
        )}
        latest={
          latestInput && entry.input.id === run.additionalInputs.at(-1)?.id
        }
        resend={
          entry.input.retryAvailable && onRetryInput && onDiscardInputRetry
            ? {
                retryDisabled: resendDisabled,
                discardDisabled: !synchronized,
                onRetry: () => onRetryInput(taskId, entry.input.operationId),
                onDiscard: () =>
                  onDiscardInputRetry(taskId, entry.input.operationId),
              }
            : undefined
        }
      />
    ) : entry.kind === "local" ? (
      <Fragment key={entry.identity}>
        {localNodes?.get(entry.operationId)}
      </Fragment>
    ) : entry.kind === "outputs" ? (
      outputsEnabled && (
        <Message
          role="assistant"
          key={entry.identity}
          data-reading-id={entry.identity}
          data-reading-run={entry.outputs[0]?.runId}
          data-response-info={
            entry.identity === footerLeft ? "below" : undefined
          }
        >
          <section
            className="run-deliverables"
            aria-label={t("process.deliverables")}
          >
            <RunFiles
              key={securityEpoch}
              taskId={taskId}
              runId={run.id}
              outputs={withCurrentContents(entry.outputs, outputContents)}
              enabled={Boolean(synchronized && !responseDisabled)}
              describe={describeFile}
              load={loadFilePreview}
              loadThumbnail={loadFileThumbnail}
              onOpen={
                onPreviewWorkspaceFile &&
                ((path, opener) => onPreviewWorkspaceFile(taskId, path, opener))
              }
            />
          </section>
          {entry.identity === lastDeliveryEntry && outputsEntry}
          {entry.identity === footerAt && responseFooter}
        </Message>
      )
    ) : entry.kind === "media" ? (
      outputsEnabled && (
        <Message
          role="assistant"
          key={entry.identity}
          data-reading-id={entry.identity}
          data-reading-run={entry.run?.id}
          data-response-info={
            entry.identity === footerLeft ? "below" : undefined
          }
        >
          <section
            className="run-deliverables"
            aria-label={t("process.deliverables")}
          >
            <RunMedia
              key={securityEpoch}
              kind={entry.media}
              taskId={taskId}
              runId={(entry.run ?? run).id}
              outputs={withCurrentContents(entry.outputs, outputContents)}
              left={entry.left}
              segments={(entry.run ?? run).process.segments}
              toolSource={entry.run ? toolSourceOf(entry.run) : toolSource}
              active={presentation.active && !entry.run}
              enabled={Boolean(synchronized && !responseDisabled)}
              describe={describeFile}
              load={loadFilePreview}
              loadThumbnail={loadFileThumbnail}
            />
          </section>
          {entry.identity === lastDeliveryEntry && outputsEntry}
          {entry.identity === footerAt && responseFooter}
        </Message>
      )
    ) : entry.kind === "supplement" ? (
      <Fragment key={entry.identity}>{supplement}</Fragment>
    ) : entry.parts.some((part) => part.content) || entry.redacted ? (
      <Fragment key={entry.identity}>
        <Message
          role="assistant"
          className="run-assistant-output"
          data-response-info={
            entry.identity === footerLeft ? "below" : undefined
          }
        >
          <FileMenuScope resetKey={`${taskId}:${entry.identity}`}>
            {entry.parts
              .filter((part) => part.content)
              .map((part) => {
                const streaming = part.disposition === "provisional";
                const response =
                  part.disposition === "final" ||
                  part.disposition === "partial";
                return (
                  <ReplyMarkdown
                    className={`assistant-output-part ${
                      part.disposition === "commentary"
                        ? "run-commentary-item"
                        : "agent-response"
                    }`}
                    data-reading-id={part.identity}
                    data-output-identity={part.identity}
                    data-output-disposition={part.disposition}
                    data-quote-source="assistant"
                    key={part.identity}
                    references={streaming ? undefined : references}
                    localLinks={streaming ? undefined : localLinks}
                    interactive={!streaming}
                    webLink={streaming ? undefined : webLink}
                    streaming={streaming}
                    onStreamingCommit={followDeferredOutput}
                    codeCopy={
                      response && responseCopyable
                        ? {
                            label: t("copy.code"),
                            copiedLabel: t("copy.copied"),
                            failedLabel: t("copy.failed"),
                            onCopy: copyCodeText,
                          }
                        : undefined
                    }
                  >
                    {part.content}
                  </ReplyMarkdown>
                );
              })}
          </FileMenuScope>
          {entry.redacted && (
            <p className="projection-note">{t("privacy.sensitive_hidden")}</p>
          )}
          {entry.identity === footerAt && responseFooter}
        </Message>
      </Fragment>
    ) : null;
  }
  const first = foldElapsedMs !== undefined;
  const foldLine = first && (
    <section className="run-process run-process-fold" data-expanded={foldOpen}>
      <button
        type="button"
        className="run-process-header focus-ring"
        aria-expanded={foldOpen}
        onClick={() => onToggleFold(run.id)}
      >
        <Icon name="chevron" />
        {heading(
          foldCompleted ? "task.phase.completed" : "goal.earlier",
          foldElapsedMs &&
            formatElapsedDuration(locale, BigInt(foldElapsedMs) / 1000n),
        )}
      </button>
    </section>
  );
  const foldedTurn = folds && foldOpen && (
    <FoldedTurn>
      {readingFlow.map((entry) =>
        entry.kind === "fold" ? (
          <Fragment key={entry.identity}>{foldedWork(entry)}</Fragment>
        ) : entry.kind === "supplement" || isDelivery(entry) ? null : (
          renderEntry(entry)
        ),
      )}
      {!processFold && changeSummary}
      {compactionRow}
    </FoldedTurn>
  );
  // Folded with others, what does not fold keeps its place among the entries,
  // so a card and media in use go on: no step that was denied is hidden, as in
  // a turn of its own.
  const entries: DisplayEntry[] = folds
    ? [
        ...readingFlow.filter(
          (entry) => entry.kind === "permission-denied" && !foldOpen,
        ),
        ...(keptMedia ?? []),
        ...readingFlow.filter((entry) => entry.kind === "supplement"),
      ]
    : readingFlow;
  const detailsBefore =
    readingFlow.find(
      (entry) =>
        entry.kind === "assistant" &&
        entry.parts.some(
          (part) =>
            part.disposition === "final" || part.disposition === "partial",
        ),
    )?.identity ?? readingFlow[0]?.identity;
  return (
    <section
      className="ai-exchange"
      data-run-id={run.id}
      data-reads-on={stretch || (folds && !first) ? true : undefined}
    >
      {showRoot &&
        !stretch &&
        (!folds || first) &&
        renderRunInput(readingInputRun(run))}
      <div className="run-reading-flow" data-active={presentation.active}>
        {foldLine}
        {foldedTurn}
        {presentation.active &&
          run.elapsedMs != null &&
          snapshotReceivedAt != null && (
            <RunElapsed
              elapsedMs={run.elapsedMs}
              receivedAt={snapshotReceivedAt}
              synchronized={synchronized}
            />
          )}
        {!completed && terminalHeading}
        {entries.map((entry) => (
          <Fragment key={entry.identity}>
            {completed &&
              !folds &&
              !processFold &&
              entry.identity === detailsBefore &&
              (visibleChanges
                ? renderEntry({
                    kind: "fold",
                    identity: changeFoldId,
                    entries: [],
                  })
                : !stretch && terminalHeading)}
            {renderEntry(entry)}
          </Fragment>
        ))}
      </div>
    </section>
  );
});
