import { useState } from "react";

import {
  feedbackReportIdPattern,
  type FeedbackOrigin,
  type FeedbackOriginFact,
  type FeedbackReproduction,
} from "../../bridge/feedback.ts";
import { Button } from "../../components/ui/button.tsx";
import { DetailField } from "../../components/ui/detail-field.tsx";
import { Dialog } from "../../components/ui/dialog.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { Input } from "../../components/ui/input.tsx";
import { SelectField } from "../../components/ui/select.tsx";
import { useI18n, type MessageId } from "../../i18n/context.ts";

/** A project folder the reported session can be saved in. */
export type ReproduceFolder = { id: string; epoch: string; name: string };

type Failure = Exclude<FeedbackReproduction["state"], "imported">;

type Step =
  | { kind: "form" }
  | { kind: "working" }
  | {
      kind: "imported";
      folder: ReproduceFolder;
      sessionId: string;
      messageCount: string;
      report: FeedbackOrigin;
      opening: boolean;
      openFailure: MessageId | null;
    }
  | { kind: "failed"; message: MessageId };

const failures: Record<Failure, MessageId> = {
  no_token: "reproduce.failure.no_token",
  workspace_unavailable: "reproduce.failure.workspace_unavailable",
  token_refused: "reproduce.failure.token_refused",
  not_found: "reproduce.failure.not_found",
  no_session: "reproduce.failure.no_session",
  invalid: "reproduce.failure.invalid",
  too_large: "reproduce.failure.too_large",
  unavailable: "reproduce.failure.unavailable",
};

function Facts({ facts }: { facts: FeedbackOriginFact[] }) {
  return (
    <dl className="reproduce-facts">
      {facts.map((fact) => (
        <div key={fact.name}>
          <dt>{fact.name}</dt>
          <dd>{fact.value}</dd>
        </div>
      ))}
    </dl>
  );
}

/**
 * Settings → About → reproduce a report: the Host downloads the report and
 * saves its session into the chosen project folder, and the session is then
 * opened as a Task like any saved session of that folder.
 */
export function ReproduceFeedbackDialog({
  folders,
  reproduce,
  open,
  onClose,
}: {
  folders: ReproduceFolder[];
  reproduce: (
    reportId: string,
    folder: ReproduceFolder,
  ) => Promise<FeedbackReproduction>;
  /** Opens the Task that continues the session; resolves to why it could not. */
  open: (
    session: { sessionId: string; title: string; messageCount: number },
    folder: ReproduceFolder,
  ) => Promise<MessageId | null>;
  onClose: () => void;
}) {
  const { t } = useI18n();
  const [reportId, setReportId] = useState("");
  const [folderId, setFolderId] = useState(folders[0]?.id ?? "");
  const [step, setStep] = useState<Step>({ kind: "form" });
  const id = reportId.trim();
  const folder = folders.find((item) => item.id === folderId) ?? null;
  const busy =
    step.kind === "working" || (step.kind === "imported" && step.opening);

  async function start() {
    if (!folder) return;
    setStep({ kind: "working" });
    try {
      const result = await reproduce(id, folder);
      setStep(
        result.state === "imported"
          ? {
              kind: "imported",
              folder,
              sessionId: result.sessionId,
              messageCount: result.messageCount,
              report: result.report,
              opening: false,
              openFailure: null,
            }
          : { kind: "failed", message: failures[result.state] },
      );
    } catch {
      setStep({ kind: "failed", message: "reproduce.failure.unavailable" });
    }
  }

  async function openTask(imported: Extract<Step, { kind: "imported" }>) {
    setStep({ ...imported, opening: true, openFailure: null });
    let failure: MessageId | null;
    try {
      failure = await open(
        {
          sessionId: imported.sessionId,
          title: imported.report.reportId,
          messageCount: Number(imported.messageCount),
        },
        imported.folder,
      );
    } catch {
      failure = "reproduce.failure.open";
    }
    if (failure === null) onClose();
    else setStep({ ...imported, opening: false, openFailure: failure });
  }

  return (
    <Dialog.Root
      open
      onOpenChange={(next) => {
        if (!next && !busy) onClose();
      }}
    >
      <Dialog.Portal>
        <Dialog.Backdrop />
        <Dialog.Popup className="feedback-dialog">
          <div className="flex items-center justify-between gap-3">
            <Dialog.Title>{t("reproduce.title")}</Dialog.Title>
            <Dialog.Close
              className="icon-button"
              aria-label={t("common.close")}
              disabled={busy}
            >
              <Icon name="close" />
            </Dialog.Close>
          </div>
          {(step.kind === "form" || step.kind === "working") && (
            <>
              <Dialog.Description>
                {t("reproduce.description")}
              </Dialog.Description>
              <Input
                aria-label={t("reproduce.report_id")}
                placeholder="FB-20261203-XXXXXXXX"
                value={reportId}
                disabled={busy}
                spellCheck={false}
                autoComplete="off"
                onChange={(event) => setReportId(event.target.value)}
              />
              {folders.length === 0 ? (
                <p className="text-sm text-(--ui-content-muted)">
                  {t("reproduce.no_folder")}
                </p>
              ) : (
                <SelectField
                  aria-label={t("reproduce.folder")}
                  value={folderId}
                  disabled={busy}
                  options={folders.map((item) => ({
                    value: item.id,
                    label: item.name,
                  }))}
                  onValueChange={setFolderId}
                />
              )}
              <div className="flex justify-end gap-2">
                <Button variant="secondary" disabled={busy} onClick={onClose}>
                  {t("common.cancel")}
                </Button>
                <Button
                  disabled={
                    busy || !folder || !feedbackReportIdPattern.test(id)
                  }
                  onClick={() => void start()}
                >
                  {t(
                    step.kind === "working"
                      ? "reproduce.working"
                      : "reproduce.start",
                  )}
                </Button>
              </div>
            </>
          )}
          {step.kind === "imported" && (
            <>
              <Dialog.Description>
                {t("reproduce.imported", {
                  id: step.report.reportId,
                  count: step.messageCount,
                  folder: step.folder.name,
                })}
              </Dialog.Description>
              <div className="reproduce-report">
                <DetailField label={t("reproduce.report.version")}>
                  <p>{step.report.version}</p>
                </DetailField>
                <DetailField label={t("reproduce.report.model")}>
                  <p>{step.report.model ?? t("reproduce.report.unknown")}</p>
                </DetailField>
                <DetailField label={t("reproduce.report.created")}>
                  <p>{step.report.createdAt}</p>
                </DetailField>
                <DetailField label={t("reproduce.report.client")}>
                  <Facts facts={step.report.client} />
                </DetailField>
                <DetailField label={t("reproduce.report.diagnostics")}>
                  {step.report.diagnostics.length === 0 ? (
                    <p>{t("reproduce.report.no_diagnostics")}</p>
                  ) : (
                    <Facts facts={step.report.diagnostics} />
                  )}
                </DetailField>
              </div>
              {step.openFailure && <p role="alert">{t(step.openFailure)}</p>}
              <div className="flex justify-end gap-2">
                <Button variant="secondary" disabled={busy} onClick={onClose}>
                  {t("common.close")}
                </Button>
                <Button disabled={busy} onClick={() => void openTask(step)}>
                  {t("reproduce.open_task")}
                </Button>
              </div>
            </>
          )}
          {step.kind === "failed" && (
            <>
              <Dialog.Description>{t(step.message)}</Dialog.Description>
              <div className="flex justify-end gap-2">
                <Button variant="secondary" onClick={onClose}>
                  {t("common.close")}
                </Button>
                <Button onClick={() => setStep({ kind: "form" })}>
                  {t("report.back")}
                </Button>
              </div>
            </>
          )}
        </Dialog.Popup>
      </Dialog.Portal>
    </Dialog.Root>
  );
}
