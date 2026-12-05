import { useRef, useState } from "react";
import type { BridgeClient } from "../../bridge/client.ts";
import type {
  OfficeTaskAction,
  OfficeTaskRequest,
} from "../../bridge/office-component.ts";
import { useI18n } from "../../i18n/context.ts";

type Client = Pick<BridgeClient, "changeOfficeTask">;
export function OfficeTaskCard({
  client,
  taskId,
  generation,
  card,
}: {
  client: Client;
  taskId: string;
  generation: string;
  card: OfficeTaskRequest;
}) {
  const { t, locale } = useI18n();
  const [pending, setPending] = useState(false);
  const [failed, setFailed] = useState(false);
  const inFlight = useRef(false);
  const view = card.component;
  const busy = ["downloading", "verifying", "installing"].includes(view.phase);
  const action: OfficeTaskAction = busy
    ? "cancel"
    : view.phase === "ready"
      ? "continue"
      : view.phase === "repair_required"
        ? "repair"
        : "install";
  async function choose(action: OfficeTaskAction) {
    if (inFlight.current) return;
    inFlight.current = true;
    setPending(true);
    let consumed = false;
    setFailed(false);
    try {
      const accepted = await client.changeOfficeTask(
        generation,
        taskId,
        card.requestId,
        view.revision,
        action,
      );
      consumed = accepted && (action === "continue" || action === "decline");
      setFailed(!accepted);
    } catch {
      setFailed(true);
    } finally {
      inFlight.current = consumed;
      setPending(consumed);
    }
  }
  return (
    <section className="task-notice" aria-label={t("components.task.title")}>
      <strong>{t("components.task.title")}</strong>
      <p>
        {t("components.detail", {
          version: view.version,
          python: view.python,
          download: view.bytes.toLocaleString(locale),
          installed: view.installedBytes.toLocaleString(locale),
        })}
      </p>
      <p role="status">
        {failed
          ? t("components.unavailable")
          : view.phase === "ready"
            ? t("components.task.waiting")
            : t(`components.phase.${view.phase}`)}
        {view.reason && ` · ${t(`components.reason.${view.reason}`)}`}
      </p>
      {view.phase === "downloading" && (
        <progress
          aria-label={t("components.phase.downloading")}
          value={view.received}
          max={view.bytes}
        />
      )}
      <button
        type="button"
        disabled={pending || (action === "continue" && !card.canContinue)}
        onClick={() => void choose(action)}
      >
        {action === "install" &&
        (view.phase === "failed" || view.phase === "cancelled")
          ? t("components.task.retry")
          : action === "install" || action === "continue"
            ? t(`components.task.${action}`)
            : t(`components.action.${action}`)}
      </button>
      {!busy && action !== "continue" && (
        <button
          type="button"
          disabled={pending}
          onClick={() => void choose("decline")}
        >
          {t("components.task.decline")}
        </button>
      )}
    </section>
  );
}
