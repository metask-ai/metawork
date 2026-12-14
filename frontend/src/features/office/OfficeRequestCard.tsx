import { useEffect, useRef, useState } from "react";
import type {
  OfficeAnswerAction,
  OfficeComponentView,
  OfficeRequestView,
} from "../../contracts/contracts.ts";
import { Button } from "../../components/ui/button.tsx";
import { formatFileSize } from "../../i18n/formatters.ts";
import { useI18n, type MessageId } from "../../i18n/context.ts";
import { isStaleHostCommand } from "../../services/react/settled-value.ts";
import { useHostSession } from "../../services/react/host.tsx";
import { useOfficeRequestCommands } from "./hooks.ts";

export type OfficeAnswer = (
  taskId: string,
  runId: string,
  revision: number,
  action: OfficeAnswerAction,
  text: string | null,
) => Promise<unknown>;

/**
 * A Task's Office request under the Run that raised it: the component's
 * state, and the actions the Host published for it. The card renders what
 * the snapshot says and nothing else; an answer only disables it until
 * the Host's result, and the next snapshot shows what changed.
 */
export function OfficeRequestCard({
  component,
  request,
  taskId,
  disabled = false,
  onAnswer,
}: {
  component: OfficeComponentView;
  request: OfficeRequestView;
  taskId: string;
  disabled?: boolean;
  onAnswer?: OfficeAnswer;
}) {
  const { t, locale } = useI18n();
  const [pending, setPending] = useState(false);
  const [failed, setFailed] = useState(false);
  // A second click before the first's result sends nothing.
  const inFlight = useRef(false);
  useEffect(() => {
    setFailed(false);
  }, [component.phase, component.revision, request.runId]);
  async function answer(action: OfficeAnswerAction) {
    if (!onAnswer || disabled || inFlight.current) return;
    inFlight.current = true;
    setPending(true);
    setFailed(false);
    try {
      // The continuation is the user's message, in the interface language.
      await onAnswer(
        taskId,
        request.runId,
        component.revision,
        action,
        action === "continue" ? t("office.request.continue_text") : null,
      );
    } catch (caught) {
      // A result of an older generation: nothing of it is shown.
      if (isStaleHostCommand(caught)) return;
      setFailed(true);
    } finally {
      inFlight.current = false;
      setPending(false);
    }
  }
  const sizes = {
    version: component.version,
    python: component.python,
    download: formatFileSize(locale, component.bytes),
    installed: formatFileSize(locale, component.installedBytes),
    received: formatFileSize(locale, component.received),
  };
  const busy = disabled || pending || !onAnswer;
  return (
    <section
      className="office-request-card"
      aria-label={t("office.request.title")}
      aria-live="polite"
    >
      <strong>{t("office.request.title")}</strong>
      <p>{t(`office.request.phase.${component.phase}` as MessageId, sizes)}</p>
      {component.reason && (
        <p>{t(`office.request.reason.${component.reason}` as MessageId)}</p>
      )}
      {failed && <p role="alert">{t("office.request.action_failed")}</p>}
      <div className="office-request-actions">
        {component.actions.map((action) => (
          <Button
            key={action}
            variant={action === "cancel" ? "ghost" : "primary"}
            disabled={busy}
            onClick={() => void answer(action)}
          >
            {t(
              action === "install" && component.phase !== "not_installed"
                ? "office.request.retry"
                : `office.request.${action}`,
            )}
          </Button>
        ))}
        {request.canContinue && (
          <Button disabled={busy} onClick={() => void answer("continue")}>
            {t("office.request.continue")}
          </Button>
        )}
        {request.canDecline && (
          <Button
            variant="ghost"
            disabled={busy}
            onClick={() => void answer("decline")}
          >
            {t("office.request.decline")}
          </Button>
        )}
      </div>
    </section>
  );
}

/**
 * What Office shows under one Run of a Task: the card of the Task's Office
 * request, when that Run raised it. The app composes it into the Task view,
 * which owns the slot. A card belongs to one connection generation: a new
 * one shows a card of its own, so nothing the old one had in flight stays
 * pending.
 */
export function OfficeRunRequest({
  component,
  request,
  taskId,
  runId,
  disabled,
}: {
  component: OfficeComponentView;
  request: OfficeRequestView | null;
  taskId: string;
  runId: string;
  disabled: boolean;
}) {
  const { generation } = useHostSession();
  const commands = useOfficeRequestCommands();
  if (!request || request.runId !== runId) return null;
  return (
    <OfficeRequestCard
      key={`${generation}:${runId}`}
      component={component}
      request={request}
      taskId={taskId}
      disabled={disabled}
      onAnswer={commands.answer}
    />
  );
}
