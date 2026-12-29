import { useState } from "react";
import type { TurnStartView } from "../../contracts/contracts.ts";
import { useI18n } from "../../i18n/context.ts";

const reasonKeys = {
  access_denied: "turn_start.reason.access_denied",
  not_regular_file: "turn_start.reason.not_regular_file",
  outside_workspace: "turn_start.reason.outside_workspace",
  not_utf8: "turn_start.reason.not_utf8",
  invalid_path: "turn_start.reason.invalid_path",
  io_error: "turn_start.reason.io_error",
} as const;

export function TurnStartCard({
  view,
  disabled,
  onAnswer,
  onCancel,
}: {
  view: TurnStartView;
  disabled: boolean;
  onAnswer: (
    operationId: string,
    revision: string,
    answer: "retry" | "continue_without",
  ) => Promise<boolean>;
  onCancel: (operationId: string) => void;
}) {
  const { t } = useI18n();
  const [busy, setBusy] = useState(false);
  const [stale, setStale] = useState(false);
  const operationId = view.operationId;
  async function answer(choice: "retry" | "continue_without") {
    if (!operationId) return;
    setBusy(true);
    try {
      setStale(!(await onAnswer(operationId, view.revision, choice)));
    } catch {
      setStale(true);
    } finally {
      setBusy(false);
    }
  }
  const projectReason = view.projectReason
    ? t(reasonKeys[view.projectReason])
    : null;
  const globalReason = view.globalReason
    ? t(reasonKeys[view.globalReason])
    : null;
  const skipped = (
    <>
      {projectReason && (
        <p className="projection-note">
          {t("turn_start.project_skipped", {
            reason: view.projectUnreadable
              ? t("turn_start.reason.unavailable_now")
              : projectReason,
          })}
        </p>
      )}
      {globalReason && (
        <p className="projection-note">
          {t("turn_start.global_skipped", { reason: globalReason })}
        </p>
      )}
      {view.skillSkipped && (
        <p className="projection-note">{t("turn_start.skill_skipped")}</p>
      )}
    </>
  );
  if (view.state === "reading")
    return (
      <div className="turn-start-reading" role="status">
        <span>{t("turn_start.reading")}</span>
        {operationId && (
          <button
            type="button"
            disabled={disabled || busy}
            onClick={() => onCancel(operationId)}
          >
            {t("turn_start.cancel")}
          </button>
        )}
      </div>
    );
  if (view.state === "returned")
    return (
      <p className="projection-note" role="status">
        {t("turn_start.file_missing")}
      </p>
    );
  if (view.state === "notice") return <div role="status">{skipped}</div>;
  return (
    <section className="ai-intervention turn-start-card" aria-live="polite">
      <div className="ai-intervention-header">
        <h3>{t("turn_start.question_title")}</h3>
      </div>
      <div className="ai-intervention-content">
        <p>
          {t(
            view.projectUnreadable && view.referencesUnresolved
              ? "turn_start.body_both"
              : view.projectUnreadable
                ? "turn_start.body_project"
                : "turn_start.body_reference",
          )}
        </p>
        {view.previousUnreturned && (
          <p className="projection-note">
            {t("turn_start.previous_unreturned")}
          </p>
        )}
        {stale && <p className="projection-note">{t("turn_start.stale")}</p>}
        {view.projectUnreadable && (
          <p className="projection-note">{t("turn_start.continue_project")}</p>
        )}
        {view.referencesUnresolved && (
          <p className="projection-note">
            {t("turn_start.continue_reference")}
          </p>
        )}
        <div className="ai-intervention-actions">
          <button
            type="button"
            disabled={disabled || busy}
            onClick={() => void answer("retry")}
          >
            {t("turn_start.retry")}
          </button>
          <button
            type="button"
            disabled={disabled || busy}
            onClick={() => void answer("continue_without")}
          >
            {t("turn_start.continue")}
          </button>
          <button
            type="button"
            disabled={disabled || busy || operationId === null}
            onClick={() => operationId && onCancel(operationId)}
          >
            {t("turn_start.cancel")}
          </button>
        </div>
      </div>
    </section>
  );
}
