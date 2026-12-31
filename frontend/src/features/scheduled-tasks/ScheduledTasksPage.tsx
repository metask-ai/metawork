import { useEffect, useLayoutEffect, useRef, useState } from "react";

import type {
  ApprovalMode,
  ReasoningEffort,
  ScheduledTaskCalendarFrequency,
  ScheduledTaskMutation,
  ScheduledTaskView,
  AppSnapshot,
} from "../../contracts/contracts.ts";
import {
  modelOptionId,
  readyModelOptions,
  vipLockText,
} from "../../stores/new-task-model-selection.ts";
import { metaskAdmission } from "../../stores/model-setup.ts";
import { Icon } from "../../components/ui/Icon.tsx";
import { BrandIcon } from "../../components/ui/BrandIcon.tsx";
import { ConfirmationNotice } from "../../components/ConfirmationNotice.tsx";
import { Button } from "../../components/ui/button.tsx";
import { DateTimePicker } from "../../components/ui/date-time-picker.tsx";
import { Dialog } from "../../components/ui/dialog.tsx";
import { HeaderSearchInput } from "../../components/ui/HeaderSearchInput.tsx";
import { Input } from "../../components/ui/input.tsx";
import { SelectionMenu } from "../../components/ui/SelectionMenu.tsx";
import { Textarea } from "../../components/ui/textarea.tsx";
import { TimePicker } from "../../components/ui/time-picker.tsx";
import { Switch } from "../../components/ui/switch.tsx";
import { cn, controlFocus } from "../../components/ui/utils.ts";
import { type MessageId, useI18n } from "../../i18n/context.ts";
import { persistenceRecoveryErrorMessageId } from "../../i18n/persistence-recovery.ts";
import { BridgeCommandTimeoutError } from "../../services/command-timeout.ts";
import { isStaleHostCommand } from "../../services/react/settled-value.ts";

import {
  ScheduleRecurrencePicker,
  formatRecurrence,
} from "./ScheduleRecurrencePicker.tsx";

import { calendarInstant } from "./calendar-time.ts";

type Draft = {
  modelId: string;
  modelChanged: boolean;
  /** Picked in this form for the draft's model; null leaves it to the Host. */
  effort: ReasoningEffort | null;
  title: string;
  text: string;
  approvalMode: ApprovalMode;
  recurrenceKind: "once" | "interval" | ScheduledTaskCalendarFrequency;
  weekdays: number[];
  monthDays: number[];
  timezone: string;
  originalStart: number | null;
  start: string;
  every: string;
  unit: "minutes" | "hours" | "days";
};

function localDateTime(unixSeconds: number) {
  const date = new Date(unixSeconds * 1000);
  const local = new Date(date.getTime() - date.getTimezoneOffset() * 60_000);
  return local.toISOString().slice(0, 16);
}

function defaultStartUnixSeconds() {
  return Math.floor(Date.now() / 60_000) * 60 + 3600;
}

/** The same marks the Task approval menus use for each mode. */
const approvalModeIcons = {
  manual: "account",
  auto_review: "shield",
  full_access: "shield-alert",
} as const;

function defaultDraft(approvalMode: ApprovalMode): Draft {
  const start = defaultStartUnixSeconds();
  return {
    modelId: "",
    modelChanged: true,
    effort: null,
    title: "",
    text: "",
    approvalMode,
    recurrenceKind: "once",
    weekdays: [new Date(Date.now()).getDay() || 7],
    monthDays: [new Date(Date.now()).getDate()],
    timezone: Intl.DateTimeFormat().resolvedOptions().timeZone,
    originalStart: start,
    start: localDateTime(start),
    every: "1",
    unit: "hours",
  };
}

function draftFromTask(task: ScheduledTaskView): Draft {
  const start =
    task.recurrence.kind === "once"
      ? task.recurrence.atUnixSeconds
      : task.recurrence.startAtUnixSeconds;
  const timezone =
    task.recurrence.kind === "calendar"
      ? task.recurrence.timezone
      : Intl.DateTimeFormat().resolvedOptions().timeZone;
  const startText =
    task.recurrence.kind === "calendar"
      ? task.recurrence.localTime
      : localDateTime(Number(start));
  const everySeconds =
    task.recurrence.kind === "interval"
      ? Number(task.recurrence.everySeconds)
      : 3600;
  const unit =
    everySeconds % 86_400 === 0
      ? "days"
      : everySeconds % 3600 === 0
        ? "hours"
        : "minutes";
  const divisor = unit === "days" ? 86_400 : unit === "hours" ? 3600 : 60;
  return {
    modelId: modelOptionId(task.binding.modelRef),
    // Confirming an invalidated connection must renew its model proof, even
    // when the user keeps the same model, and so must a binding the Host
    // says cannot run as it is. Signed out there is nothing to choose, so
    // that keeps the binding. Ordinary edits retain it too.
    modelChanged:
      (task.health === "needs_attention" &&
        task.failureReason === "execution_changed") ||
      task.admission === "model_unavailable" ||
      task.admission === "source_changed" ||
      task.admission === "other_account",
    effort: null,
    title: task.title,
    text: task.input.text,
    approvalMode: task.approvalMode,
    recurrenceKind:
      task.recurrence.kind === "calendar"
        ? task.recurrence.frequency
        : task.recurrence.kind,
    weekdays:
      task.recurrence.kind === "calendar" &&
      task.recurrence.frequency === "weekly"
        ? (task.recurrence.days ?? [])
        : [new Date(Date.now()).getDay() || 7],
    monthDays:
      task.recurrence.kind === "calendar" &&
      task.recurrence.frequency === "monthly"
        ? (task.recurrence.days ?? [])
        : [new Date(Date.now()).getDate()],
    timezone,
    originalStart: Number(start),
    start: startText,
    every: String(everySeconds / divisor),
    unit,
  };
}

function modelOptions(snapshot: AppSnapshot) {
  return [
    ...snapshot.models.providers,
    ...snapshot.models.customProviders,
  ].flatMap((provider) => readyModelOptions(snapshot.models, provider.id));
}

/**
 * The efforts the draft's model offers, the one picked here, and the one the
 * plan would run with: that pick, or the plan's own while it keeps its model,
 * or what a new Task on the model starts at.
 */
function draftEffort(
  draft: Draft,
  plan: ScheduledTaskView | null,
  option: ReturnType<typeof modelOptions>[number] | undefined,
) {
  const choice = option?.reasoningEffort;
  if (!choice) return null;
  const offered = (effort: ReasoningEffort | null | undefined) =>
    effort && choice.efforts.includes(effort) ? effort : null;
  const picked = offered(draft.effort);
  const own =
    plan && modelOptionId(plan.binding.modelRef) === draft.modelId
      ? offered(plan.binding.reasoningEffort)
      : null;
  return {
    efforts: choice.efforts,
    picked,
    shown: picked ?? own ?? choice.selected,
  };
}

function draftUnixSeconds(draft: Draft): number | null {
  if (draft.originalStart !== null) return draft.originalStart;
  if (draft.recurrenceKind === "interval")
    return calendarInstant(draft.start, draft.timezone);
  if (draft.recurrenceKind === "once")
    return calendarInstant(
      draft.start,
      Intl.DateTimeFormat().resolvedOptions().timeZone,
    );
  return null;
}

function isExpiredOnce(draft: Draft, start: number | null, now: number) {
  return (
    draft.recurrenceKind === "once" &&
    start !== null &&
    start <= Math.floor(now / 1000)
  );
}

function toMutation(
  snapshot: AppSnapshot,
  draft: Draft,
  start: number | null,
  availableModels: ReturnType<typeof modelOptions>,
  reasoningEffort: ReasoningEffort | null,
): ScheduledTaskMutation | null {
  const absolute =
    draft.recurrenceKind === "once" || draft.recurrenceKind === "interval";
  const localTime = draft.start.slice(-5);
  if (!draft.title.trim() || (absolute && start === null)) return null;
  if (!draft.text.trim()) return null;
  if (!snapshot.capabilities.automaticWorkspaces) return null;
  if (
    !snapshot.capabilities.permissionProfiles ||
    !snapshot.permissions.availableModes.includes(draft.approvalMode)
  )
    return null;
  const every = Number(draft.every);
  const unitSeconds =
    draft.unit === "days" ? 86_400 : draft.unit === "hours" ? 3600 : 60;
  if (
    draft.recurrenceKind === "interval" &&
    (!Number.isSafeInteger(every) ||
      every <= 0 ||
      !Number.isSafeInteger(every * unitSeconds))
  )
    return null;
  const option = availableModels.find(
    (candidate) => candidate.selectionId === draft.modelId,
  );
  if (
    draft.modelChanged &&
    (!option ||
      option.vipLock ||
      metaskAdmission(snapshot.newTaskAdmission, option.modelRef))
  )
    return null;
  return {
    title: draft.title.trim(),
    modelSelection:
      draft.modelChanged && option
        ? {
            targetModelRef: option.modelRef,
            expectedSourceGeneration: option.sourceGeneration,
            expectedCatalogGeneration: option.catalogGeneration,
          }
        : null,
    reasoningEffort,
    approvalMode: draft.approvalMode,
    input: { kind: "text", text: draft.text.trim() },
    recurrence:
      draft.recurrenceKind === "once"
        ? { kind: "once", atUnixSeconds: String(start) }
        : draft.recurrenceKind === "interval"
          ? {
              kind: "interval",
              startAtUnixSeconds: String(start),
              everySeconds: String(every * unitSeconds),
            }
          : {
              kind: "calendar",
              ...(start === null
                ? { localTime }
                : { startAtUnixSeconds: String(start) }),
              timezone: draft.timezone,
              frequency: draft.recurrenceKind,
              ...(draft.recurrenceKind === "weekly"
                ? { days: draft.weekdays }
                : draft.recurrenceKind === "monthly"
                  ? { days: draft.monthDays }
                  : {}),
            },
  };
}

function formatTime(
  unixSeconds: string | null,
  locale: string,
  fallback: string,
) {
  if (unixSeconds === null) return fallback;
  return new Intl.DateTimeFormat(locale, {
    month: "short",
    day: "numeric",
    weekday: "short",
    hour: "2-digit",
    minute: "2-digit",
  }).format(new Date(Number(unixSeconds) * 1000));
}

function isActiveOccurrence(
  occurrence?: ScheduledTaskView["occurrences"][number],
) {
  return (
    occurrence?.taskOutcome === null &&
    (occurrence.result === "claimed" || occurrence.result === "submitted")
  );
}

function runNowErrorMessageId(error: unknown): MessageId {
  switch (error instanceof Error ? error.message : error) {
    case "TaskBusy":
      return "scheduled.reason.previous_task_running";
    case "ExecutionUnavailable":
    case "ExecutionGenerationMismatch":
    case "ModelSelectionChanged":
    case "BindingEpochMismatch":
      return "scheduled.reason.execution_changed";
    case "BridgeStopping":
    case "ExecutorShuttingDown":
      return "scheduled.reason.shutting_down";
    case "BridgeCallbackCapacity":
    case "ScheduledOccurrenceCapacity":
    case "TaskCapacity":
    case "WorkspaceCapacity":
    case "SessionCapacity":
    case "RunCapacity":
    case "RunGenerationExhausted":
    case "ProjectionCapacity":
    case "QueueFull":
    case "OutOfMemory":
      return "scheduled.reason.capacity_reached";
    case "ScheduleTimerUnavailable":
      return "scheduled.reason.timer_unavailable";
    case "WorkspaceUnavailable":
    case "InvalidWorkspace":
    case "UnknownWorkspace":
    case "WorkspaceIdentityUntrusted":
    case "WorkspaceRemovalInProgress":
      return "scheduled.reason.workspace_unavailable";
    case "ScheduledTaskPersistenceUnavailable":
    case "ScheduledTaskPersistenceFailed":
    case "TaskPersistenceFailed":
    case "TaskPersistenceUnavailable":
      return "scheduled.reason.persistence_failed";
    default:
      return "scheduled.error";
  }
}

export function ScheduledTasksPage({
  snapshot,
  disabled,
  bridgeUnavailable,
  onCreate,
  onUpdate,
  onSetEnabled,
  onRunNow,
  onDelete,
  onRecover,
  onOpenTask,
}: {
  snapshot: AppSnapshot & { scheduledTasks: ScheduledTaskView[] };
  disabled: boolean;
  bridgeUnavailable: boolean;
  onCreate: (input: ScheduledTaskMutation) => Promise<unknown>;
  onUpdate: (
    id: string,
    epoch: string,
    input: ScheduledTaskMutation,
  ) => Promise<unknown>;
  onSetEnabled: (
    id: string,
    epoch: string,
    enabled: boolean,
  ) => Promise<{ epoch: string }>;
  onRunNow: (id: string, epoch: string) => Promise<{ taskId: string }>;
  onDelete: (id: string, epoch: string) => Promise<void>;
  onRecover: () => Promise<{
    outcome: import("../../contracts/contracts.ts").PersistenceRecoveryOutcome;
  }>;
  onOpenTask: (taskId: string) => void;
}) {
  const { locale, t } = useI18n();
  const [now, setNow] = useState(Date.now);
  const [query, setQuery] = useState("");
  const [selectedId, setSelectedId] = useState<string | null>(null);
  const [editingEpoch, setEditingEpoch] = useState<string | null>(null);
  const [creating, setCreating] = useState(false);
  const [editorView, setEditorView] = useState<"form" | "history">("form");
  const [draft, setDraft] = useState(() =>
    defaultDraft(snapshot.permissions.defaultMode),
  );
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const editorTrigger = useRef<HTMLElement | null>(null);
  const editorHeading = useRef<HTMLHeadingElement | null>(null);
  const editorName = useRef<HTMLInputElement | null>(null);
  const selected =
    snapshot.scheduledTasks.find((task) => task.id === selectedId) ?? null;
  const editorOpen = creating || selected !== null;
  // Whether a schedule's editor or history is open now, for what finishes
  // after an await.
  const editorShown = useRef(editorOpen);
  useLayoutEffect(() => {
    editorShown.current = editorOpen;
  });
  const historyView = editorView === "history";
  const editorStale =
    !historyView &&
    selected !== null &&
    selected.epoch !== editingEpoch &&
    !busy;
  const hasScheduledTasks = snapshot.scheduledTasks.length > 0;
  const nextRuns = snapshot.scheduledTasks
    .map((task) => task.nextRunAtUnixSeconds)
    .filter((next) => next !== null)
    .join();
  // Reads the clock again when the first countdown has a minute less to show.
  // Not every plan falls on a whole minute: "every 10 minutes" counts from
  // the moment it was made.
  useEffect(() => {
    if (!nextRuns) return;
    const dues = nextRuns.split(",").map((next) => Number(next) * 1000);
    let timer = 0;
    const tick = () => {
      const current = Date.now();
      setNow(current);
      const changes = dues
        .filter((due) => due > current)
        .map((due) => (due - current) % 60_000 || 60_000);
      timer = window.setTimeout(tick, Math.min(60_000, ...changes));
    };
    tick();
    return () => window.clearTimeout(timer);
  }, [nextRuns]);
  const isOnce = draft.recurrenceKind === "once";
  const timeLabel = t("scheduled.time");
  const availableModels = modelOptions(snapshot);
  const draftStart = draftUnixSeconds(draft);
  const expiredOnce = isExpiredOnce(draft, draftStart, Date.now());
  const draftModel = availableModels.find(
    (option) => option.selectionId === draft.modelId,
  );
  const effort = draftEffort(draft, selected, draftModel);
  const mutation = expiredOnce
    ? null
    : toMutation(
        snapshot,
        draft,
        draftStart,
        availableModels,
        effort?.picked ?? null,
      );
  const modelHeldBack = !draft.modelChanged
    ? null
    : draftModel?.vipLock
      ? "model_locked"
      : metaskAdmission(snapshot.newTaskAdmission, draftModel?.modelRef);
  const absolute = isOnce || draft.recurrenceKind === "interval";
  const invalidStart = absolute && draftStart === null;
  const timeError = invalidStart
    ? "scheduled.invalid_time"
    : expiredOnce
      ? "scheduled.expired_once"
      : null;
  const timePickerProps = {
    "aria-label": timeLabel,
    "aria-invalid": timeError !== null,
    "aria-describedby": timeError ? "scheduled-time-error" : undefined,
    hourLabel: t("scheduled.hours"),
    minuteLabel: t("scheduled.minutes"),
    className: "min-w-0 flex-1 border-0 bg-transparent px-0",
  };
  const normalizedQuery = query.trim().toLocaleLowerCase(locale);
  const filteredTasks = snapshot.scheduledTasks.filter((task) => {
    if (!normalizedQuery) return true;
    return `${task.title} ${task.input.text}`
      .toLocaleLowerCase(locale)
      .includes(normalizedQuery);
  });
  const groups = [
    {
      key: "attention",
      label: t("scheduled.section.attention"),
      tasks: filteredTasks.filter((task) => task.health === "needs_attention"),
    },
    {
      key: "tasks",
      label: t("scheduled.title"),
      tasks: filteredTasks.filter((task) => task.health !== "needs_attention"),
    },
  ].filter((group) => group.tasks.length > 0);

  useEffect(() => {
    if (!selectedId) return;
    const current = snapshot.scheduledTasks.find(
      (task) => task.id === selectedId,
    );
    if (!current) {
      setSelectedId(null);
      setCreating(false);
    }
  }, [selectedId, snapshot.scheduledTasks]);

  function rememberEditorTrigger() {
    editorTrigger.current =
      document.activeElement instanceof HTMLElement
        ? document.activeElement
        : null;
  }

  function closeEditor(restoreFocus = true) {
    const trigger = editorTrigger.current;
    setCreating(false);
    setSelectedId(null);
    setEditingEpoch(null);
    setError(null);
    if (restoreFocus)
      window.requestAnimationFrame(() => {
        if (trigger?.isConnected) trigger.focus();
      });
  }

  function beginCreate() {
    rememberEditorTrigger();
    setEditorView("form");
    setCreating(true);
    setSelectedId(null);
    setEditingEpoch(null);
    setDraft({
      ...defaultDraft(snapshot.permissions.defaultMode),
      modelId: snapshot.models.defaultSelection
        ? modelOptionId(snapshot.models.defaultSelection)
        : "",
    });
    setError(null);
  }

  function openSchedule(task: ScheduledTaskView, view: "form" | "history") {
    if (!editorOpen) rememberEditorTrigger();
    setEditorView(view);
    setSelectedId(task.id);
    setEditingEpoch(task.epoch);
    setCreating(false);
    setDraft(draftFromTask(task));
    setError(null);
  }

  function changeDraftTime(time: string) {
    setDraft((value) => ({
      ...value,
      start: `${value.start.slice(0, -5)}${time}`,
      originalStart: null,
    }));
  }

  async function submit() {
    if (busy) return;
    if (editorStale) {
      setError(t("scheduled.changed"));
      return;
    }
    const submittedAt = Date.now();
    if (isExpiredOnce(draft, draftStart, submittedAt)) {
      setNow(submittedAt);
      setError(null);
      return;
    }
    if (!mutation) {
      setError(t("scheduled.error"));
      return;
    }
    setBusy(true);
    setError(null);
    try {
      if (selected) await onUpdate(selected.id, editingEpoch!, mutation);
      else await onCreate(mutation);
      closeEditor();
      setQuery("");
    } catch (caught) {
      // A result of an older generation: nothing of it is shown.
      if (isStaleHostCommand(caught)) return;
      setError(
        t(
          caught instanceof BridgeCommandTimeoutError
            ? "scheduled.timeout"
            : "scheduled.error",
        ),
      );
    } finally {
      setBusy(false);
    }
  }

  async function action(
    run: () => Promise<unknown>,
    errorMessageId?: (error: unknown) => MessageId,
  ) {
    setBusy(true);
    setError(null);
    try {
      await run();
    } catch (caught) {
      // A result of an older generation: nothing of it is shown, and
      // nothing after its await ran.
      if (isStaleHostCommand(caught)) return;
      setError(
        t(
          caught instanceof BridgeCommandTimeoutError
            ? "scheduled.timeout"
            : (errorMessageId?.(caught) ?? "scheduled.error"),
        ),
      );
    } finally {
      setBusy(false);
    }
  }

  function recurrenceLabel(task: ScheduledTaskView) {
    if (task.recurrence.kind === "once")
      return `${t("scheduled.recurrence.once")} ${formatTime(task.recurrence.atUnixSeconds, locale, "")}`;
    if (task.recurrence.kind === "calendar")
      return `${formatRecurrence(
        task.recurrence.frequency,
        task.recurrence.days ?? [],
        t,
      )} ${task.recurrence.localTime}`;
    const seconds = Number(task.recurrence.everySeconds);
    const clock = localDateTime(
      Number(task.recurrence.startAtUnixSeconds),
    ).slice(11);
    if (seconds === 3600) return t("scheduled.repeat.hourly");
    if (seconds === 86_400) return `${t("scheduled.repeat.daily")} ${clock}`;
    if (seconds === 604_800) return `${t("scheduled.repeat.weekly")} ${clock}`;
    return `${t("scheduled.every")} ${seconds / 60} ${t("scheduled.minutes")}`;
  }

  // Why an enabled plan will not run as listed, as the Host judged it. A wait
  // that has not reached its time yet says nothing.
  function admissionNote(task: ScheduledTaskView) {
    if (!task.enabled || task.admission === "runnable") return null;
    if (task.admission === "waiting")
      return Number(task.nextRunAtUnixSeconds) * 1000 <= now
        ? t("scheduled.admission.waiting")
        : null;
    if (task.admission === "source_changed")
      return t("scheduled.reason.execution_changed");
    return t(`scheduled.admission.${task.admission}`);
  }

  function nextRunLabel(unixSeconds: string) {
    const remainingMs = Number(unixSeconds) * 1000 - now;
    if (remainingMs <= 0) return t("scheduled.awaiting_run");
    const minutes = Math.ceil(remainingMs / 60_000);
    const [value, unit]: [number, Intl.RelativeTimeFormatUnit] =
      minutes < 60
        ? [minutes, "minute"]
        : minutes < 1440
          ? [Math.floor(minutes / 60), "hour"]
          : [Math.floor(minutes / 1440), "day"];
    return t("scheduled.runs_in", {
      time: new Intl.RelativeTimeFormat(locale, { numeric: "always" }).format(
        value,
        unit,
      ),
    });
  }

  function occurrenceLabel(
    occurrence: ScheduledTaskView["occurrences"][number],
  ) {
    if (occurrence.reason === "permission_required")
      return t("cause.permission_required");
    if (isActiveOccurrence(occurrence))
      return t(
        occurrence.result === "claimed"
          ? "scheduled.occurrence.starting"
          : occurrence.awaitingApproval
            ? "scheduled.occurrence.awaiting_approval"
            : "scheduled.occurrence.running",
      );
    if (occurrence.taskOutcome === "completed")
      return t(
        occurrence.unapprovedSteps
          ? "scheduled.occurrence.completed_unapproved"
          : "scheduled.occurrence.completed",
      );
    if (occurrence.taskOutcome === "unavailable")
      return t("scheduled.occurrence.unavailable");
    if (
      occurrence.taskOutcome === "stopped" ||
      occurrence.taskOutcome === "cancelled"
    )
      return occurrence.taskOutcome === "stopped" &&
        occurrence.taskCause === "tool_failure"
        ? t("run.stopped.tool_loop")
        : t("scheduled.occurrence.stopped");
    if (occurrence.taskOutcome === "interrupted")
      return t("scheduled.occurrence.interrupted");
    if (occurrence.taskOutcome)
      return occurrence.taskCause
        ? t("scheduled.occurrence.failed_with_cause", {
            cause: t(`cause.${occurrence.taskCause}`),
          })
        : t("scheduled.occurrence.failed");
    if (occurrence.result === "skipped")
      return t("scheduled.occurrence.skipped");
    return t("scheduled.occurrence.rejected");
  }

  function occurrenceLinkLabel(
    occurrence: ScheduledTaskView["occurrences"][number],
  ) {
    if (!occurrence.taskOutcome && occurrence.result === "submitted")
      return t("scheduled.open_run");
    return t(
      occurrence.result === "skipped" &&
        occurrence.reason === "previous_task_running"
        ? "scheduled.open_previous_task"
        : "scheduled.open_task",
    );
  }

  return (
    <section className="scheduled-page" aria-labelledby="scheduled-title">
      <div className="scheduled-page-inner">
        <header className="scheduled-header">
          <div className="scheduled-header-copy">
            <h1 id="scheduled-title">{t("scheduled.title")}</h1>
            <p>
              {t(
                snapshot.capabilities.backgroundScheduleWake
                  ? "scheduled.subtitle_background"
                  : "scheduled.subtitle",
              )}
            </p>
          </div>
          <div className="scheduled-header-actions">
            {hasScheduledTasks && (
              <HeaderSearchInput
                label={t("scheduled.search_placeholder")}
                clearLabel={t("scheduled.clear_search")}
                value={query}
                onChange={setQuery}
              />
            )}
            <Button
              className="scheduled-create-button"
              type="button"
              variant="primary"
              size="sm"
              disabled={disabled}
              onClick={() => beginCreate()}
            >
              <Icon name="plus" />
              {t("scheduled.new")}
            </Button>
          </div>
        </header>

        {!editorOpen && error && (
          <p className="scheduled-error" role="alert">
            {error}
          </p>
        )}

        {snapshot.capabilities.scheduledTaskPersistenceHealth !== "ready" && (
          <ConfirmationNotice
            className="scheduled-capability-error"
            message={t(
              `scheduled.persistence.${snapshot.capabilities.scheduledTaskPersistenceHealth}`,
            )}
            detail={t("persistence.recovery.scheduled.hard_cut")}
            actionLabel={t("persistence.recovery.action")}
            dialogTitle={t("persistence.recovery.scheduled.title")}
            dialogDescription={t("persistence.recovery.scheduled.body")}
            cancelLabel={t("persistence.recovery.cancel")}
            confirmLabel={t("persistence.recovery.scheduled.confirm")}
            pendingLabel={t("persistence.recovery.running")}
            failureMessage={t("persistence.recovery.failed")}
            actionAvailable={
              snapshot.capabilities.scheduledTaskRecoveryAvailable
            }
            disabled={bridgeUnavailable}
            onConfirm={async () => {
              let result: Awaited<ReturnType<typeof onRecover>>;
              try {
                result = await onRecover();
              } catch (caught) {
                // A result of an older generation: nothing to show.
                if (isStaleHostCommand(caught)) return undefined;
                throw caught;
              }
              return result.outcome === "recovered"
                ? null
                : t(persistenceRecoveryErrorMessageId(result.outcome));
            }}
          />
        )}

        {!hasScheduledTasks ? (
          <p className="scheduled-empty-state">{t("scheduled.empty")}</p>
        ) : (
          <>
            {groups.length === 0 ? (
              <div className="scheduled-no-results">
                <Icon name="search" />
                <h2>{t("scheduled.no_matches")}</h2>
                <p>{t("scheduled.no_matches_body")}</p>
              </div>
            ) : (
              <div className="scheduled-groups">
                {groups.map((group) => (
                  <section
                    key={group.key}
                    className={
                      group.key === "attention"
                        ? "scheduled-group"
                        : "scheduled-group scheduled-group-unlabelled"
                    }
                    aria-label={group.label}
                  >
                    {group.key === "attention" && (
                      <div className="scheduled-section-heading">
                        <h2 id={`scheduled-group-${group.key}`}>
                          {group.label}
                        </h2>
                        <span>({group.tasks.length})</span>
                      </div>
                    )}
                    <ul className="scheduled-list" aria-label={group.label}>
                      {group.tasks.map((task) => {
                        const latestOccurrence = task.occurrences.at(-1);
                        const previousTaskRunning =
                          isActiveOccurrence(latestOccurrence);
                        const runNowLabel = t(
                          previousTaskRunning
                            ? "scheduled.reason.previous_task_running"
                            : "scheduled.run_now",
                        );
                        // The note replaces a next run that would not happen.
                        const admissionText = admissionNote(task);
                        const nextRun =
                          !admissionText && task.nextRunAtUnixSeconds;
                        return (
                          <li key={task.id} data-health={task.health}>
                            <div className="scheduled-row-main">
                              <span
                                className="scheduled-row-icon"
                                aria-hidden="true"
                              >
                                <Icon name="scheduled-tasks" />
                              </span>
                              <span className="scheduled-row-copy">
                                <button
                                  type="button"
                                  className="scheduled-task-title focus-ring"
                                  onClick={() => openSchedule(task, "form")}
                                  title={task.title}
                                >
                                  <strong>{task.title}</strong>
                                </button>
                                <small title={task.input.text}>
                                  {task.input.text}
                                </small>
                                <span className="scheduled-row-schedule">
                                  <span className="scheduled-row-frequency">
                                    {recurrenceLabel(task)}
                                  </span>
                                  {nextRun && (
                                    <time
                                      className="scheduled-row-next"
                                      dateTime={new Date(
                                        Number(task.nextRunAtUnixSeconds) *
                                          1000,
                                      ).toISOString()}
                                      title={formatTime(
                                        task.nextRunAtUnixSeconds,
                                        locale,
                                        "",
                                      )}
                                    >
                                      <span className="sr-only">
                                        {t("scheduled.next_run")}{" "}
                                      </span>
                                      {nextRunLabel(nextRun)}
                                    </time>
                                  )}
                                </span>
                                {latestOccurrence && (
                                  <span className="scheduled-row-result">
                                    <span>{t("scheduled.latest_run")}</span>
                                    {latestOccurrence.taskId &&
                                    latestOccurrence.taskOutcome !==
                                      "unavailable" ? (
                                      <button
                                        type="button"
                                        className="scheduled-row-result-link focus-ring"
                                        aria-label={occurrenceLinkLabel(
                                          latestOccurrence,
                                        )}
                                        title={occurrenceLinkLabel(
                                          latestOccurrence,
                                        )}
                                        onClick={() =>
                                          onOpenTask(latestOccurrence.taskId!)
                                        }
                                      >
                                        {occurrenceLabel(latestOccurrence)}
                                        <Icon name="external-link" />
                                      </button>
                                    ) : (
                                      <span>
                                        {occurrenceLabel(latestOccurrence)}
                                      </span>
                                    )}
                                  </span>
                                )}
                                {task.failureReason && (
                                  <span className="scheduled-row-reason">
                                    {t(
                                      `scheduled.reason.${task.failureReason}`,
                                    )}
                                  </span>
                                )}
                                {admissionText && (
                                  <span className="scheduled-row-reason">
                                    {admissionText}
                                  </span>
                                )}
                              </span>
                            </div>
                            <div
                              className="scheduled-row-actions"
                              role="group"
                              aria-label={t("scheduled.actions", {
                                title: task.title,
                              })}
                            >
                              <Button
                                type="button"
                                variant="ghost"
                                size="icon"
                                className="size-8 text-base text-(--ui-content-muted) disabled:opacity-50"
                                aria-label={runNowLabel}
                                title={runNowLabel}
                                disabled={
                                  disabled ||
                                  busy ||
                                  previousTaskRunning ||
                                  task.health === "needs_attention"
                                }
                                onClick={() =>
                                  void action(async () => {
                                    const result = await onRunNow(
                                      task.id,
                                      task.epoch,
                                    );
                                    // A schedule opened meanwhile stays open.
                                    if (!editorShown.current)
                                      onOpenTask(result.taskId);
                                  }, runNowErrorMessageId)
                                }
                              >
                                <Icon name="play" />
                              </Button>
                              <Button
                                type="button"
                                variant="ghost"
                                size="icon"
                                className="size-8 text-base text-(--ui-content-muted)"
                                aria-label={t("common.edit")}
                                title={t("common.edit")}
                                onClick={() => openSchedule(task, "form")}
                              >
                                <Icon name="edit" />
                              </Button>
                              <Button
                                type="button"
                                variant="ghost"
                                size="icon"
                                className="size-8 text-base text-(--ui-content-muted)"
                                aria-label={t("scheduled.view_history", {
                                  title: task.title,
                                })}
                                title={t("scheduled.view_history", {
                                  title: task.title,
                                })}
                                onClick={() => openSchedule(task, "history")}
                              >
                                <Icon name="history" />
                              </Button>
                              <Switch.Root
                                checked={task.enabled}
                                className="mx-1 h-4 w-7 data-checked:bg-(--metask-state-complete)"
                                aria-label={t("scheduled.enablement", {
                                  title: task.title,
                                })}
                                title={t(
                                  task.enabled
                                    ? "scheduled.pause"
                                    : "scheduled.resume",
                                )}
                                disabled={
                                  disabled ||
                                  busy ||
                                  task.health === "completed" ||
                                  task.health === "needs_attention"
                                }
                                onCheckedChange={(enabled) =>
                                  void action(() =>
                                    onSetEnabled(task.id, task.epoch, enabled),
                                  )
                                }
                              >
                                <Switch.Thumb className="size-3 data-checked:translate-x-3" />
                              </Switch.Root>
                            </div>
                          </li>
                        );
                      })}
                    </ul>
                  </section>
                ))}
              </div>
            )}
          </>
        )}
      </div>

      <Dialog.Root
        open={editorOpen}
        onOpenChange={(open) => {
          if (!open && !busy) closeEditor();
        }}
      >
        <Dialog.Portal>
          <Dialog.Backdrop />
          <Dialog.Popup
            className={cn(
              "scheduled-editor scheduled-editor-neutral gap-0 overflow-hidden bg-(--ui-surface-panel) p-0",
              historyView
                ? "scheduled-history-dialog w-[min(480px,calc(100vw-32px))]"
                : "w-[min(640px,calc(100vw-32px))]",
            )}
            initialFocus={() =>
              historyView ? editorHeading.current : editorName.current
            }
          >
            <header>
              <div>
                <Dialog.Title
                  id="scheduled-editor-title"
                  ref={editorHeading}
                  tabIndex={-1}
                  aria-label={
                    historyView
                      ? t("scheduled.view_history", {
                          title: selected?.title ?? "",
                        })
                      : undefined
                  }
                >
                  {historyView
                    ? t("scheduled.history_title")
                    : t(creating ? "scheduled.creating" : "scheduled.editing")}
                </Dialog.Title>
                {historyView && (
                  <p className="scheduled-history-title">{selected?.title}</p>
                )}
              </div>
              <button
                type="button"
                className="icon-button focus-ring"
                aria-label={t("common.close")}
                onClick={() => closeEditor()}
              >
                <Icon name="close" />
              </button>
            </header>

            <div className="scheduled-editor-scroll">
              {!historyView && selected?.failureReason && (
                <p className="scheduled-attention" role="status">
                  {t(`scheduled.reason.${selected.failureReason}`)}
                </p>
              )}
              {historyView ? (
                selected && (
                  <>
                    <section className="scheduled-history">
                      {selected.occurrences.length === 0 ? (
                        <p>{t("scheduled.history_empty")}</p>
                      ) : (
                        <ol>
                          {[...selected.occurrences]
                            .reverse()
                            .map((occurrence) => (
                              <li
                                key={`${occurrence.source}:${occurrence.plannedAtUnixSeconds}:${occurrence.triggeredAtUnixSeconds}:${occurrence.taskId ?? "pending"}`}
                                data-result={
                                  occurrence.taskOutcome ?? occurrence.result
                                }
                              >
                                <div className="scheduled-history-entry">
                                  <div className="scheduled-history-line">
                                    <time
                                      dateTime={new Date(
                                        Number(
                                          occurrence.triggeredAtUnixSeconds,
                                        ) * 1000,
                                      ).toISOString()}
                                    >
                                      {formatTime(
                                        occurrence.triggeredAtUnixSeconds,
                                        locale,
                                        t("scheduled.no_next_run"),
                                      )}
                                    </time>
                                    <span className="scheduled-history-state">
                                      <span
                                        className="scheduled-history-dot"
                                        aria-hidden="true"
                                      />
                                      {occurrenceLabel(occurrence)}
                                    </span>
                                  </div>
                                  {occurrence.reason && (
                                    <small className="scheduled-history-reason">
                                      {t(
                                        `scheduled.reason.${occurrence.reason}`,
                                      )}
                                    </small>
                                  )}
                                  {occurrence.source === "timer" &&
                                    BigInt(occurrence.triggeredAtUnixSeconds) >
                                      BigInt(
                                        occurrence.plannedAtUnixSeconds,
                                      ) && (
                                      <small>
                                        {t("scheduled.occurrence.delayed", {
                                          time: formatTime(
                                            occurrence.plannedAtUnixSeconds,
                                            locale,
                                            "",
                                          ),
                                        })}
                                      </small>
                                    )}
                                </div>
                                {occurrence.taskId &&
                                  occurrence.taskOutcome !== "unavailable" && (
                                    <Button
                                      type="button"
                                      variant="ghost"
                                      size="icon"
                                      className="size-8 text-base text-(--ui-content-muted)"
                                      aria-label={occurrenceLinkLabel(
                                        occurrence,
                                      )}
                                      title={occurrenceLinkLabel(occurrence)}
                                      onClick={() =>
                                        onOpenTask(occurrence.taskId!)
                                      }
                                    >
                                      <Icon name="external-link" />
                                    </Button>
                                  )}
                              </li>
                            ))}
                        </ol>
                      )}
                    </section>
                  </>
                )
              ) : (
                <>
                  {editorStale && (
                    <div className="scheduled-stale" role="alert">
                      <p>{t("scheduled.changed")}</p>
                      <Button
                        type="button"
                        size="sm"
                        onClick={() => {
                          setDraft(draftFromTask(selected!));
                          setEditingEpoch(selected!.epoch);
                          setError(null);
                        }}
                      >
                        {t("scheduled.reload")}
                      </Button>
                    </div>
                  )}
                  <label className="scheduled-editor-name">
                    <span className="sr-only">{t("scheduled.name")}</span>
                    <Input
                      ref={editorName}
                      placeholder={t("scheduled.name")}

                      value={draft.title}
                      maxLength={120}
                      onChange={(event) =>
                        setDraft((value) => ({
                          ...value,
                          title: event.target.value,
                        }))
                      }
                    />
                  </label>

                  <section
                    className={cn("scheduled-composer", controlFocus)}
                    aria-label={t("scheduled.what")}
                  >
                    <Textarea
                      aria-label={t("scheduled.instruction")}
                      rows={3}
                      value={draft.text}
                      placeholder={t("scheduled.instruction_placeholder")}
                      onChange={(event) =>
                        setDraft((value) => ({
                          ...value,
                          text: event.target.value,
                        }))
                      }
                    />
                    <div className="ai-composer-toolbar">
                      <div className="composer-context-actions">
                        <SelectionMenu
                          ariaLabel={t("scheduled.permission")}
                          placeholder={t("scheduled.permission")}
                          value={draft.approvalMode}
                          disabled={false}
                          leading={
                            <Icon
                              name={approvalModeIcons[draft.approvalMode]}
                            />
                          }
                          triggerClassName="task-approval-trigger w-auto"
                          contentClassName="scheduled-editor-neutral permission-profile-menu task-approval-menu"
                          options={snapshot.permissions.availableModes.map(
                            (mode) => ({
                              value: mode,
                              label: t(`permission.mode.${mode}`),
                              leading: <Icon name={approvalModeIcons[mode]} />,
                              description: t(
                                `scheduled.permission.${mode}.help`,
                              ),
                              descriptionKind: "text",
                            }),
                          )}
                          onValueChange={(mode) =>
                            setDraft((value) => ({
                              ...value,
                              approvalMode: mode as ApprovalMode,
                            }))
                          }
                        />
                      </div>
                      <div className="composer-model-actions">
                        <SelectionMenu
                          value={draft.modelId}
                          ariaLabel={t("account.model")}
                          placeholder={t("account.choose_model")}
                          disabled={false}
                          leading={<BrandIcon brand={draftModel?.vendor} />}
                          triggerClassName="composer-model-trigger w-auto"
                          compact
                          contentClassName="scheduled-editor-neutral composer-model-menu"
                          options={[
                            ...(!draft.modelChanged &&
                            selected &&
                            !availableModels.some(
                              (option) => option.selectionId === draft.modelId,
                            )
                              ? [
                                  {
                                    value: draft.modelId,
                                    label: selected.binding.modelRef.modelId,
                                  },
                                ]
                              : []),
                            ...availableModels.map((option) => ({
                              value: option.selectionId,
                              label: option.displayName,
                              leading: <BrandIcon brand={option.vendor} />,
                              disabled: Boolean(option.vipLock),
                              trailing:
                                option.vipLock &&
                                vipLockText(option.vipLock, t),
                            })),
                          ]}
                          onValueChange={(modelId) =>
                            setDraft((value) => ({
                              ...value,
                              modelId,
                              modelChanged: true,
                              effort:
                                modelId === value.modelId ? value.effort : null,
                            }))
                          }
                        />
                        {effort && (
                          <SelectionMenu
                            value={effort.shown}
                            ariaLabel={t("model_picker.reasoning_effort")}
                            placeholder={t("model_picker.reasoning_effort")}
                            title={t("model_picker.reasoning_effort")}
                            helper={t("model_picker.reasoning_effort")}
                            disabled={false}
                            triggerClassName="composer-model-trigger w-auto shrink-0"
                            compact
                            contentClassName="scheduled-editor-neutral composer-model-menu"
                            options={effort.efforts.map((value) => ({
                              value,
                              label: t(`model_picker.effort.${value}`),
                            }))}
                            onValueChange={(value) =>
                              setDraft((current) => ({
                                ...current,
                                effort: value as ReasoningEffort,
                              }))
                            }
                          />
                        )}
                      </div>
                    </div>
                  </section>
                  <section
                    className="scheduled-editor-section"
                    aria-labelledby="scheduled-editor-time-title"
                  >
                    <h3 id="scheduled-editor-time-title" className="sr-only">
                      {t("scheduled.when")}
                    </h3>
                    <div className="scheduled-time-fields">
                      <ScheduleRecurrencePicker
                        value={draft.recurrenceKind}
                        weekdays={draft.weekdays}
                        monthDays={draft.monthDays}
                        legacyKind={
                          selected?.recurrence.kind === "interval"
                            ? "interval"
                            : selected?.recurrence.kind === "calendar" &&
                                selected.recurrence.frequency === "hourly"
                              ? "hourly"
                              : undefined
                        }
                        onKindChange={(kind) =>
                          setDraft((value) =>
                            value.recurrenceKind === kind
                              ? value
                              : {
                                  ...value,
                                  recurrenceKind: kind,
                                  originalStart: null,
                                  ...(kind === "once" &&
                                  value.start.length === 5
                                    ? {
                                        start: `${localDateTime(defaultStartUnixSeconds()).slice(0, -5)}${value.start}`,
                                      }
                                    : {}),
                                  ...(kind === "weekly"
                                    ? {
                                        weekdays: [
                                          new Date(Date.now()).getDay() || 7,
                                        ],
                                      }
                                    : kind === "monthly"
                                      ? {
                                          monthDays: [
                                            new Date(Date.now()).getDate(),
                                          ],
                                        }
                                      : {}),
                                },
                          )
                        }
                        onDaysChange={(kind, days) =>
                          setDraft((value) => ({
                            ...value,
                            recurrenceKind: kind,
                            originalStart: null,
                            ...(kind === "weekly"
                              ? { weekdays: days }
                              : { monthDays: days }),
                          }))
                        }
                      />
                      <div
                        className={cn(
                          "scheduled-inline-input scheduled-start",
                          controlFocus,
                        )}
                      >
                        <span>{timeLabel}:</span>
                        {isOnce ? (
                          <DateTimePicker
                            {...timePickerProps}
                            date={draft.start.slice(0, -6)}
                            time={draft.start.slice(-5)}
                            locale={locale}
                            today={localDateTime(
                              Math.floor(Date.now() / 1000),
                            ).slice(0, 10)}
                            dateLabel={t("scheduled.date")}
                            timeLabel={timeLabel}
                            closeLabel={t("common.close")}
                            popupClassName="scheduled-editor-neutral"
                            previousMonthLabel={t("date_picker.previous_month")}
                            nextMonthLabel={t("date_picker.next_month")}
                            todayLabel={t("date_picker.today")}
                            onDateChange={(date) =>
                              setDraft((value) => ({
                                ...value,
                                start: `${date}T${value.start.slice(-5)}`,
                                originalStart: null,
                              }))
                            }
                            onTimeChange={changeDraftTime}
                          />
                        ) : (
                          <TimePicker
                            {...timePickerProps}
                            value={draft.start.slice(-5)}
                            onValueChange={changeDraftTime}
                          />
                        )}
                      </div>
                      {draft.recurrenceKind === "interval" && (
                        <div
                          className={cn(
                            "scheduled-inline-input scheduled-interval",
                            controlFocus,
                          )}
                          role="group"
                          aria-label={t("scheduled.recurrence.interval")}
                        >
                          <span>{t("scheduled.every")}:</span>
                          <Input
                            type="number"
                            aria-label={t("scheduled.every")}
                            min="1"
                            step="1"
                            value={draft.every}
                            onChange={(event) =>
                              setDraft((value) => ({
                                ...value,
                                every: event.target.value,
                              }))
                            }
                          />
                          <SelectionMenu
                            ariaLabel={t("scheduled.interval_unit")}
                            placeholder={t("scheduled.interval_unit")}
                            disabled={false}
                            triggerClassName="scheduled-unit-select h-9 w-auto flex-1 px-0 text-sm"
                            contentClassName="scheduled-editor-neutral"
                            value={draft.unit}
                            onValueChange={(unit) =>
                              setDraft((value) => ({
                                ...value,
                                unit: unit as Draft["unit"],
                              }))
                            }
                            options={[
                              {
                                value: "minutes",
                                label: t("scheduled.minutes"),
                              },
                              { value: "hours", label: t("scheduled.hours") },
                              { value: "days", label: t("scheduled.days") },
                            ]}
                          />
                        </div>
                      )}
                    </div>
                    {timeError && (
                      <small id="scheduled-time-error" role="alert">
                        {t(timeError)}
                      </small>
                    )}
                  </section>
                </>
              )}

              {!historyView && modelHeldBack && (
                <p className="scheduled-attention" role="status">
                  {t(`model_setup.${modelHeldBack}`)}
                </p>
              )}
              {error && (
                <p className="scheduled-error" role="alert">
                  {error}
                </p>
              )}
            </div>

            {!historyView && (
              <footer>
                {selected && (
                  <Button
                    type="button"
                    variant="ghost"
                    size="icon"
                    className="scheduled-editor-delete"
                    aria-label={t("scheduled.delete")}
                    title={t("scheduled.delete")}
                    disabled={
                      bridgeUnavailable ||
                      !snapshot.capabilities.scheduledTaskPersistence ||
                      busy ||
                      editorStale
                    }
                    onClick={() =>
                      void action(async () => {
                        await onDelete(selected.id, selected.epoch);
                        closeEditor();
                      })
                    }
                  >
                    <Icon name="trash" />
                  </Button>
                )}
                <Button
                  type="button"
                  variant="secondary"
                  size="sm"
                  className="min-w-24"
                  disabled={busy}
                  onClick={() => closeEditor()}
                >
                  {t("common.cancel")}
                </Button>
                <Button
                  type="button"
                  variant="primary"
                  size="sm"
                  className="min-w-24"
                  disabled={
                    disabled || busy || editorStale || mutation === null
                  }
                  onClick={() => void submit()}
                >
                  {t(busy ? "scheduled.saving" : "scheduled.confirm")}
                </Button>
              </footer>
            )}
          </Dialog.Popup>
        </Dialog.Portal>
      </Dialog.Root>
    </section>
  );
}
