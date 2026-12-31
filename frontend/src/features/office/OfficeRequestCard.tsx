import { useEffect, useId, useRef, useState } from "react";
import type {
  OfficeAnswerAction,
  OfficeAnswerResult,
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
) => Promise<OfficeAnswerResult>;

/** The words for a phase; a cancellation says how far it got. */
function phaseMessage(component: OfficeComponentView): MessageId {
  if (component.phase === "cancelled")
    return component.cancelledStage === "downloading"
      ? "office.request.phase.cancelled_download"
      : "office.request.phase.cancelled_install";
  return `office.request.phase.${component.phase}` as MessageId;
}

/** A component action's label, by what it acts on now. */
function actionMessage(
  action: OfficeComponentView["actions"][number],
  component: OfficeComponentView,
): MessageId {
  if (action === "install")
    return component.phase === "not_installed"
      ? "office.request.install"
      : "office.request.retry";
  if (action === "cancel")
    return component.phase === "downloading"
      ? "office.request.cancel_download"
      : "office.request.cancel_install";
  return "office.request.repair";
}

/**
 * A Task's Office request under the Run that raised it: the component's
 * state, and the actions the Host published for it. The card renders what
 * the snapshot says and nothing else; an answer only disables it until the
 * Host's result, and the next snapshot shows what changed. Only a change of
 * phase is announced; progress is a progress bar, read on demand.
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
  const titleId = useId();
  const [pending, setPending] = useState(false);
  const [outcome, setOutcome] = useState<"refused" | "failed" | null>(null);
  // A second click before the first's result sends nothing.
  const inFlight = useRef(false);
  useEffect(() => {
    setOutcome(null);
  }, [component.phase, component.revision, request.runId]);
  async function answer(action: OfficeAnswerAction) {
    if (!onAnswer || disabled || inFlight.current) return;
    inFlight.current = true;
    setPending(true);
    setOutcome(null);
    try {
      // The continuation is the user's message, in the interface language.
      const result = await onAnswer(
        taskId,
        request.runId,
        component.revision,
        action,
        action === "continue" ? t("office.request.continue_text") : null,
      );
      // Not taken: the next snapshot says why, if the Host knows it.
      if (!result.accepted) setOutcome("refused");
    } catch (caught) {
      // A result of an older generation: nothing of it is shown.
      if (isStaleHostCommand(caught)) return;
      setOutcome("failed");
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
  };
  const received = formatFileSize(locale, component.received);
  const busy = disabled || pending || !onAnswer;
  // The Host's word that the shared conversation takes no message now. That
  // passes by itself, so Continue stays where it is and waits.
  const conversationHeld =
    request.continueBlocker === "shared_conversation_unavailable";
  return (
    <section className="office-request-card" aria-labelledby={titleId}>
      <strong id={titleId}>{t("office.request.title")}</strong>
      <p aria-live="polite">{t(phaseMessage(component), sizes)}</p>
      {component.phase === "downloading" && (
        <p
          className="office-request-progress"
          role="progressbar"
          aria-label={t("office.request.progress_label")}
          aria-valuemin={0}
          aria-valuemax={Number(component.bytes)}
          aria-valuenow={Number(component.received)}
          aria-valuetext={t("office.request.progress", {
            received,
            download: sizes.download,
          })}
        >
          {t("office.request.progress", {
            received,
            download: sizes.download,
          })}
        </p>
      )}
      {component.reason && (
        <p className="office-request-note">
          {t(`office.request.reason.${component.reason}` as MessageId)}
        </p>
      )}
      {request.continueBlocker && (
        <p className="office-request-note">
          {t(
            conversationHeld
              ? "office.request.conversation_held"
              : (`mutation.reason.${request.continueBlocker}` as MessageId),
          )}
        </p>
      )}
      {outcome && (
        <p className="office-request-alert" role="alert">
          {t(
            outcome === "refused"
              ? "office.request.refused"
              : "office.request.action_failed",
          )}
        </p>
      )}
      <div className="office-request-actions">
        {component.actions.map((action) => (
          <Button
            key={action}
            variant={action === "cancel" ? "ghost" : "primary"}
            disabled={busy}
            onClick={() => void answer(action)}
          >
            {t(actionMessage(action, component))}
          </Button>
        ))}
        {(request.canContinue || conversationHeld) && (
          <Button
            disabled={busy || conversationHeld}
            onClick={() => void answer("continue")}
          >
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

/** The card with the commands it sends, in one connection generation. */
function HostedOfficeRequestCard(props: {
  component: OfficeComponentView;
  request: OfficeRequestView;
  taskId: string;
  disabled: boolean;
}) {
  const commands = useOfficeRequestCommands();
  return <OfficeRequestCard {...props} onAnswer={commands.answer} />;
}

/**
 * What Office shows under one Run of a Task: the card of the Task's Office
 * request, when that Run raised it. The app composes it into the Task view,
 * which owns the slot. Only that Run's card holds commands, and it belongs
 * to one connection generation: a new one shows a card of its own, so
 * nothing the old one had in flight stays pending.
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
  if (!request || request.runId !== runId) return null;
  return (
    <HostedOfficeRequestCard
      key={`${generation}:${runId}`}
      component={component}
      request={request}
      taskId={taskId}
      disabled={disabled}
    />
  );
}
