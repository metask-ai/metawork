import { useEffect, useRef, useState } from "react";
import type { BridgeClient } from "../../bridge/client.ts";
import type { OfficeTaskAction } from "../../bridge/office-component.ts";
import { useI18n } from "../../i18n/context.ts";

type Client = Pick<BridgeClient, "describeOfficeTask" | "changeOfficeTask">;
type Card = Awaited<ReturnType<Client["describeOfficeTask"]>>;
export function OfficeTaskCard({
  client,
  taskId,
  generation,
  runId,
  running,
}: {
  client: Client;
  taskId: string;
  generation: string;
  runId: string | null;
  running: boolean;
}) {
  const { t, locale } = useI18n();
  const [card, setCard] = useState<Card>(null);
  const [pending, setPending] = useState(false);
  const [failed, setFailed] = useState(false);
  const [refresh, setRefresh] = useState(0);
  const inFlight = useRef(false);
  useEffect(() => {
    let live = true;
    let timer: ReturnType<typeof setTimeout>;
    async function read() {
      try {
        const next = await client.describeOfficeTask(taskId);
        if (!live) return;
        setCard(next);
        setFailed(false);
        if (running || next) timer = setTimeout(read, 400);
      } catch {
        if (live) setFailed(true);
      }
    }
    void read();
    return () => {
      live = false;
      clearTimeout(timer);
    };
  }, [client, taskId, generation, runId, running, refresh]);

  if (!card) return null;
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
    if (!card || inFlight.current) return;
    inFlight.current = true;
    setPending(true);
    try {
      const accepted = await client.changeOfficeTask(
        generation,
        taskId,
        card.requestId,
        view.revision,
        action,
      );
      if (accepted && (action === "continue" || action === "decline"))
        setCard(null);
      setRefresh((n) => n + 1);
    } catch {
      setFailed(true);
    } finally {
      inFlight.current = false;
      setPending(false);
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
