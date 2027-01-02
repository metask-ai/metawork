import { useEffect, useState } from "react";

import { Button } from "../../components/ui/button.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import type { TaskGoalView, TaskView } from "../../contracts/contracts.ts";
import { useI18n } from "../../i18n/context.ts";

export type GoalAction = "pause" | "resume" | "end";

/**
 * How the goal goes on when the user says so: at once, or by taking up the
 * last turn, which its own card offers as well. Null where it cannot.
 */
export function goalContinuation(
  task: TaskView,
): "round" | { runId: string; action: "retry" | "continue" } | null {
  const goal = task.goal;
  if (!goal) return null;
  if (goal.resumable) return "round";
  if (goal.state !== "unfinished" && !paused(goal)) return null;
  const last = task.runs.at(-1);
  const action = last?.recovery?.action;
  return last && action ? { runId: last.id, action } : null;
}

function paused(goal: TaskGoalView): boolean {
  return goal.state === "paused" || goal.state === "restarted";
}

/** Whole minutes, and more of them while a turn goes on. */
function useMinutes(elapsedMs: string, since: number | null): number {
  const [now, setNow] = useState(() => performance.now());
  useEffect(() => {
    if (since === null) return;
    const timer = window.setInterval(() => setNow(performance.now()), 10_000);
    return () => window.clearInterval(timer);
  }, [since]);
  const running = since === null ? 0 : Math.max(0, now - since);
  return Math.floor((Number(elapsedMs) + running) / 60_000);
}

/** What the Task works toward by itself, right above the composer. */
export function GoalLine({
  goal,
  since,
  canContinue,
  disabled,
  onControl,
}: {
  goal: TaskGoalView;
  /** When the time was read, while a turn goes on and it still grows. */
  since: number | null;
  canContinue: boolean;
  disabled: boolean;
  onControl: (action: GoalAction) => Promise<boolean>;
}) {
  const { t } = useI18n();
  const [pending, setPending] = useState(false);
  const minutes = useMinutes(goal.elapsedMs, since);
  const working = goal.state === "active" || goal.state === "files";
  const act = (action: GoalAction, icon: "pause" | "play" | "close") => (
    <Button
      type="button"
      variant="ghost"
      size="icon"
      aria-label={t(`goal.${action}`)}
      title={t(`goal.${action}`)}
      disabled={disabled || pending}
      onClick={async () => {
        setPending(true);
        try {
          await onControl(action);
        } finally {
          setPending(false);
        }
      }}
    >
      <Icon name={icon} />
    </Button>
  );
  const status = goal.pausing
    ? t("goal.pausing")
    : goal.state === "ask" || goal.state === "blocked"
      ? t(`goal.state.${goal.state}`, { reason: goal.reason ?? "" })
      : t(`goal.state.${goal.state}`);
  const time =
    minutes > 0 && goal.state === "active" && !goal.pausing
      ? t("goal.minutes", { minutes })
      : minutes > 0 && goal.state === "done"
        ? t("goal.took", { minutes })
        : null;
  return (
    <section
      className="composer-goal"
      data-state={goal.state}
      aria-label={t("goal.label")}
    >
      <Icon name={goal.state === "done" ? "check" : "goal"} />
      <div className="composer-goal-copy">
        <p className="composer-goal-text" title={goal.objective}>
          {goal.objective}
        </p>
        <p className="composer-goal-status">
          <span role="status">{status}</span>
          {/* Passing time is no progress to read out. */}
          {time && <span aria-live="off"> · {time}</span>}
        </p>
      </div>
      {goal.state !== "done" && (
        <div className="composer-goal-actions">
          {canContinue
            ? act("resume", "play")
            : (working || goal.state === "ask" || goal.state === "declined") &&
              act("pause", "pause")}
          {act("end", "close")}
        </div>
      )}
    </section>
  );
}
