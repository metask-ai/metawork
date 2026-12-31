import { useState } from "react";

import { Button } from "../../components/ui/button.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import type { TaskGoalView } from "../../contracts/contracts.ts";
import { useI18n } from "../../i18n/context.ts";

/** What the Task works toward by itself, right above the composer. */
export function GoalLine({
  goal,
  disabled,
  onControl,
}: {
  goal: TaskGoalView;
  disabled: boolean;
  onControl: (action: "resume" | "end") => Promise<boolean>;
}) {
  const { t } = useI18n();
  const [pending, setPending] = useState(false);
  const act = async (action: "resume" | "end") => {
    setPending(true);
    try {
      await onControl(action);
    } finally {
      setPending(false);
    }
  };
  return (
    <section className="composer-goal" aria-label={t("goal.label")}>
      <Icon name="goal" />
      <div className="composer-goal-copy">
        <p className="composer-goal-text" title={goal.objective}>
          <strong>{t("goal.label")}</strong> {goal.objective}
        </p>
        <p className="composer-goal-status" role="status">
          {goal.stopped
            ? t(`goal.stopped.${goal.stopped}`)
            : t("goal.progress", {
                rounds: goal.rounds,
                max: goal.maxRounds,
              })}
        </p>
      </div>
      <div className="composer-goal-actions">
        {goal.resumable && (
          <Button
            type="button"
            size="sm"
            variant="secondary"
            disabled={disabled || pending}
            onClick={() => void act("resume")}
          >
            {t("goal.resume")}
          </Button>
        )}
        <Button
          type="button"
          size="sm"
          variant="ghost"
          disabled={disabled || pending}
          onClick={() => void act("end")}
        >
          {t("goal.end")}
        </Button>
      </div>
    </section>
  );
}
