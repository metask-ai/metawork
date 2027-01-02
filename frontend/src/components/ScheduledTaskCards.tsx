// ManageScheduledTasks in a Task: the approval card's account of the plan a
// call makes, changes or removes, and the tool card's account of what the
// Host did. Both only show what the Host wrote.
import { Button } from "./ui/button.tsx";
import type {
  ScheduledTaskPreview,
  ScheduledTaskRule,
  ScheduledTasksPermissionPresentation,
  ScheduledTasksToolPresentation,
  SeparateTaskPermissionPresentation,
} from "../contracts/scheduled-tasks-tool.ts";
import { useI18n } from "../i18n/context.ts";

type Translate = ReturnType<typeof useI18n>["t"];

/** The page's own words for a rule's kind and days. */
function recurrence(
  kind: "hourly" | "daily" | "weekly" | "monthly" | "yearly",
  days: number[],
  t: Translate,
) {
  const label = t(`scheduled.recurrence.${kind}`);
  if (kind !== "weekly" && kind !== "monthly") return label;
  return `${label} ${days
    .map((day) =>
      kind === "weekly"
        ? t(`scheduled.weekday.${day as 1 | 2 | 3 | 4 | 5 | 6 | 7}`)
        : t("scheduled.monthday", { day }),
    )
    .join(t("scheduled.day_separator"))}`;
}

function every(seconds: number, t: Translate) {
  if (seconds % 3600 === 0)
    return t("scheduled.tool.every_hours", { n: seconds / 3600 });
  if (seconds % 60 === 0)
    return t("scheduled.tool.every_minutes", { n: seconds / 60 });
  return t("scheduled.tool.every_seconds", { n: seconds });
}

/** A rule as a person reads it: `每周 周一、周三 20:00`. */
export function scheduledRuleText(rule: ScheduledTaskRule, t: Translate) {
  const time = rule.time ?? "";
  switch (rule.kind) {
    case "once":
      return t("scheduled.tool.rule_once", { date: rule.date ?? "", time });
    case "interval":
      return t("scheduled.tool.rule_interval", {
        every: every(rule.everySeconds ?? 0, t),
        start: `${rule.date ?? ""} ${time}`.trim(),
      });
    case "hourly":
      return `${recurrence("hourly", [], t)} ${time.slice(3)}`;
    case "yearly":
      return `${recurrence("yearly", [], t)} ${(rule.date ?? "").slice(5)} ${time}`;
    default:
      return `${recurrence(rule.kind, rule.kind === "weekly" ? rule.weekdays : rule.kind === "monthly" ? rule.days : [], t)} ${time}`;
  }
}

/** `2026-12-17T09:00+08:00` in the plan's own local time. */
function localTime(value: string) {
  return value.slice(0, 16).replace("T", " ");
}

const refusals = [
  "not_available",
  "not_found",
  "changed",
  "too_wide",
  "needs_attention",
  "no_future_run",
  "passed",
  "no_such_time",
  "timezone_unknown",
  "limit_reached",
  "model_unavailable",
  "signed_out",
  "workspace_unavailable",
  "save_failed",
  "busy",
  "cancelled",
  "unavailable",
  "invalid",
] as const;

export function scheduledRefusalText(reason: string, t: Translate) {
  return (refusals as readonly string[]).includes(reason)
    ? t(`scheduled.tool.refusal.${reason as (typeof refusals)[number]}`)
    : t("scheduled.tool.refusal.unavailable");
}

/** The tool card's one line. */
export function scheduledTasksToolSummary(
  presentation: ScheduledTasksToolPresentation,
  t: Translate,
): string | null {
  const result = presentation.result;
  if (!result) return null;
  switch (result.status) {
    case "listed":
      return t("scheduled.tool.listed", { n: result.tasks.length });
    case "created":
    case "updated": {
      const key =
        result.status === "created"
          ? "scheduled.tool.created"
          : presentation.paused === true
            ? "scheduled.tool.paused"
            : presentation.paused === false
              ? "scheduled.tool.resumed"
              : "scheduled.tool.updated";
      const title = t(key, { title: result.task.title });
      return result.task.nextRun && result.task.state === "active"
        ? `${title} · ${t("scheduled.tool.next_run", { time: localTime(result.task.nextRun) })}`
        : title;
    }
    case "deleted":
      return t("scheduled.tool.deleted", { title: result.title });
    case "refused":
      return scheduledRefusalText(result.reason, t);
    case "invalid":
      return scheduledRefusalText("invalid", t);
  }
}

function Fact({ label, value }: { label: string; value: string }) {
  return (
    <p className="scheduled-tool-fact">
      <span>{label}</span> {value}
    </p>
  );
}

function PlanFacts({
  task,
  t,
  nextRunLabel,
}: {
  task: ScheduledTaskPreview;
  t: Translate;
  nextRunLabel: string;
}) {
  return (
    <>
      <Fact label={t("scheduled.tool.field.title")} value={task.title} />
      <Fact
        label={t("scheduled.tool.field.schedule")}
        value={`${scheduledRuleText(task.schedule, t)} (${task.timezone})`}
      />
      {task.nextRun && (
        <Fact label={nextRunLabel} value={localTime(task.nextRun)} />
      )}
      <Fact label={t("scheduled.tool.field.model")} value={task.model} />
      <Fact
        label={t("scheduled.tool.field.approval_mode")}
        value={t(`permission.mode.${task.approvalMode}`)}
      />
    </>
  );
}

/** What an approval card says about the plan a call touches. */
export function ScheduledTaskApprovalDetails({
  presentation,
}: {
  presentation: ScheduledTasksPermissionPresentation;
}) {
  const { t } = useI18n();
  if ("refusal" in presentation)
    return (
      <p className="approval-unavailable" role="note">
        {t("scheduled.tool.will_refuse", {
          reason: scheduledRefusalText(presentation.refusal, t),
        })}
      </p>
    );
  if (presentation.action === "list") return null;
  const task = presentation.task;
  if (presentation.action === "update") {
    const after = presentation.after;
    return (
      <div className="scheduled-tool-card">
        <Fact label={t("scheduled.tool.field.title")} value={task.title} />
        {after.title !== null && (
          <Fact
            label={t("scheduled.tool.field.title_change")}
            value={`${task.title} → ${after.title}`}
          />
        )}
        {after.schedule !== null && (
          <Fact
            label={t("scheduled.tool.field.schedule_change")}
            value={`${scheduledRuleText(task.schedule, t)} → ${scheduledRuleText(after.schedule, t)} (${after.timezone ?? task.timezone})`}
          />
        )}
        {after.nextRun !== null && (
          <Fact
            label={t("scheduled.tool.field.next_run")}
            value={localTime(after.nextRun)}
          />
        )}
        {after.instruction !== null && (
          <>
            <Fact
              label={t("scheduled.tool.field.instruction_before")}
              value={task.instruction}
            />
            <Fact
              label={t("scheduled.tool.field.instruction_after")}
              value={after.instruction}
            />
            {(task.instructionCut || after.instructionCut) && (
              <p className="projection-note">{t("scheduled.tool.note.cut")}</p>
            )}
          </>
        )}
        <Fact label={t("scheduled.tool.field.model")} value={task.model} />
        <Fact
          label={t("scheduled.tool.field.approval_mode")}
          value={t(`permission.mode.${task.approvalMode}`)}
        />
        <p className="approval-unavailable" role="note">
          {t("scheduled.tool.note.workspace")}
        </p>
      </div>
    );
  }
  return (
    <div className="scheduled-tool-card">
      <PlanFacts
        task={task}
        t={t}
        nextRunLabel={
          presentation.action === "create"
            ? t("scheduled.tool.field.first_run")
            : t("scheduled.tool.field.next_run")
        }
      />
      {presentation.action === "create" && (
        <Fact
          label={t("scheduled.tool.field.instruction")}
          value={task.instruction}
        />
      )}
      {task.instructionCut && (
        <p className="projection-note">{t("scheduled.tool.note.cut")}</p>
      )}
      <p className="approval-unavailable" role="note">
        {presentation.action === "delete"
          ? t("scheduled.tool.note.delete")
          : presentation.action === "create"
            ? t("scheduled.tool.note.workspace")
            : t("scheduled.tool.note.mode_kept")}
      </p>
    </div>
  );
}

/** What an approval card says of the separate Task a call starts: all of the
 * brief, for the user allows that and nothing else. */
export function SeparateTaskApprovalDetails({
  presentation,
}: {
  presentation: SeparateTaskPermissionPresentation;
}) {
  const { t } = useI18n();
  return (
    <div className="scheduled-tool-card separate-task-card">
      <Fact
        label={t("scheduled.tool.field.title")}
        value={presentation.title}
      />
      <Fact
        label={t("separate.folder")}
        value={presentation.folder ?? t("separate.new_folder")}
      />
      <div className="separate-task-brief" tabIndex={0}>
        <Fact
          label={t("scheduled.tool.field.instruction")}
          value={presentation.instruction}
        />
      </div>
      <p className="approval-unavailable" role="note">
        {t("separate.note")}
      </p>
    </div>
  );
}

/** The tool card's detail: the plan as the Host left it, and the page. */
export function ScheduledTasksToolDetails({
  presentation,
  onOpenPage,
}: {
  presentation: ScheduledTasksToolPresentation;
  /** Opens the Scheduled Tasks page. */
  onOpenPage: () => void;
}) {
  const { t } = useI18n();
  const result = presentation.result;
  if (!result) return null;
  return (
    <div className="tool-detail-facts">
      {result.status === "listed" &&
        result.tasks.map((task) => (
          <Fact
            key={task.id}
            label={task.title}
            value={scheduledRuleText(task.schedule, t)}
          />
        ))}
      {(result.status === "created" || result.status === "updated") && (
        <>
          <Fact
            label={t("scheduled.tool.field.title")}
            value={result.task.title}
          />
          <Fact
            label={t("scheduled.tool.field.schedule")}
            value={scheduledRuleText(result.task.schedule, t)}
          />
          {result.task.nextRun && (
            <Fact
              label={t("scheduled.tool.field.next_run")}
              value={localTime(result.task.nextRun)}
            />
          )}
          <Fact
            label={t("scheduled.tool.field.approval_mode")}
            value={t(`permission.mode.${result.task.approvalMode}`)}
          />
        </>
      )}
      {result.status !== "refused" && result.status !== "invalid" && (
        <Button variant="secondary" size="sm" onClick={onOpenPage}>
          {t("scheduled.tool.open_page")}
        </Button>
      )}
    </div>
  );
}
