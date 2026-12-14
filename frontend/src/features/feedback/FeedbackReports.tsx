import { useCallback, useEffect, useMemo, useRef, useState } from "react";

import type { BridgeClient } from "../../services/client.ts";
import type {
  RunView,
  TaskSummary,
  TaskView,
} from "../../contracts/contracts.ts";
import {
  newFeedbackKey,
  runDiagnostics,
  type FeedbackKind,
  type FeedbackRequest,
  type FeedbackReport,
  type FeedbackResult,
} from "../../contracts/feedback.ts";
import { AlertDialog } from "../../components/ui/alert-dialog.tsx";
import { Button } from "../../components/ui/button.tsx";
import { Checkbox } from "../../components/ui/checkbox.tsx";
import { Dialog } from "../../components/ui/dialog.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { SelectField } from "../../components/ui/select.tsx";
import { Textarea } from "../../components/ui/textarea.tsx";
import { useI18n, type MessageId } from "../../i18n/context.ts";
import { formatFileSize, formatInteger } from "../../i18n/formatters.ts";
import { writePlainClipboard } from "../../platform/clipboard.ts";
import {
  readLocalPreference,
  writeLocalPreference,
} from "../../platform/local-preferences.ts";
import {
  buildTranscript,
  transcriptPreviewCharacters,
  type TranscriptExcerpt,
  type TranscriptRow,
} from "./transcript.ts";

/**
 * The one setting feedback depends on: whether Run errors go out without
 * asking. The Host keeps it; App hands it in from the Host settings.
 */
export type AutomaticErrorReportsSetting = {
  /** The user's choice as the Host keeps it; null until the Host answers. */
  enabled: boolean | null;
  /** Records a new choice; false when the Host could not record it. */
  record: (enabled: boolean) => Promise<boolean>;
};

export type FeedbackControls = {
  open: (request: FeedbackRequest) => void;
  /** Opens "send feedback" with the recent Tasks to attach a session from. */
  suggest: () => void;
  /** Sends a Run's model error without asking, unless turned off. */
  reportRunError: (task: TaskView, run: RunView) => void;
  automaticErrorReports: boolean;
  setAutomaticErrorReports: (enabled: boolean) => void;
};

const reportedPreference = "metawork.feedback.reported-runs";
const rememberedLimit = 200;
const recentSessionLimit = 10;
const launchedAt = Date.now();

function readRemembered(preference: string): Set<string> {
  try {
    const value: unknown = JSON.parse(readLocalPreference(preference) ?? "[]");
    return new Set(
      Array.isArray(value)
        ? value.filter((item) => typeof item === "string")
        : [],
    );
  } catch {
    return new Set();
  }
}

function remember(preference: string, items: Set<string>, item: string) {
  items.add(item);
  writeLocalPreference(
    preference,
    JSON.stringify([...items].slice(-rememberedLimit)),
  );
}

function recentSessions(tasks: TaskSummary[]) {
  return tasks
    .filter((task) => !task.archived && task.deletionStatus === "idle")
    .sort((a, b) => Number(BigInt(b.recentOrder) - BigInt(a.recentOrder)))
    .slice(0, recentSessionLimit)
    .map((task) => task.id);
}

/**
 * The feedback controls App hands to each entry point, and the one dialog
 * they open. Silent reports of run errors and of a previous run that did not
 * exit cleanly start here too.
 */
export function useFeedbackReports(
  client: BridgeClient,
  connected: boolean,
  tasks: TaskSummary[],
  automaticErrorReports: AutomaticErrorReportsSetting,
) {
  const { t } = useI18n();
  const [request, setRequest] = useState<FeedbackRequest | null>(null);
  // The user's choice, as the Host keeps it; unknown until it answers, and
  // nothing goes out automatically before then. The Host refuses what the
  // setting does not allow as well.
  const automatic = automaticErrorReports.enabled;
  const recordAutomatic = automaticErrorReports.record;
  // Whether this build sends automatic reports; unknown until the Host
  // says. A development build sends none.
  const [hostAutomatic, setHostAutomatic] = useState<boolean | null>(null);
  const reported = useRef(readRemembered(reportedPreference));
  const crashOffered = useRef(false);

  // A previous run that did not exit cleanly is reported once, silently,
  // like a run error. The Host hands its summary to one report only.
  useEffect(() => {
    if (!connected || automatic === null || crashOffered.current) return;
    crashOffered.current = true;
    client
      .describeFeedback()
      .then((description) => {
        setHostAutomatic(description.automaticReports);
        if (
          !automatic ||
          !description.automaticReports ||
          description.crashBytes === null
        )
          return;
        return client.submitFeedback({
          kind: "error",
          description: "",
          key: newFeedbackKey(),
          crash: true,
          automatic: true,
        });
      })
      .catch(() => {});
  }, [automatic, client, connected]);

  const reportRunError = useCallback(
    (task: TaskView, run: RunView) => {
      const diagnostics = runDiagnostics(run);
      const finished = Number(run.finishedAtUnixMs ?? 0);
      if (!diagnostics || finished < launchedAt) return;
      // Decided once the Host has said whether this build reports at all,
      // and what the user chose.
      if (hostAutomatic === null || automatic === null) return;
      const id = `${task.id}:${run.id}`;
      if (reported.current.has(id)) return;
      remember(reportedPreference, reported.current, id);
      if (automatic && hostAutomatic)
        void client
          .submitFeedback({
            kind: "error",
            description: "",
            key: newFeedbackKey(),
            model: run.execution.model,
            diagnostics,
            automatic: true,
          })
          .catch(() => {});
    },
    [automatic, client, hostAutomatic],
  );

  const controls = useMemo<FeedbackControls>(
    () => ({
      open: setRequest,
      suggest: () =>
        setRequest({
          kind: "suggestion",
          sessions: recentSessions(tasks),
        }),
      reportRunError,
      automaticErrorReports: automatic === true,
      setAutomaticErrorReports: (enabled) => {
        void recordAutomatic(enabled).catch(() => {});
      },
    }),
    [automatic, recordAutomatic, reportRunError, tasks],
  );

  const dialog = request && (
    <FeedbackDialog
      key={`${request.kind}-${request.sessions?.join(",") ?? ""}`}
      client={client}
      request={request}
      taskTitle={(taskId) =>
        tasks.find((task) => task.id === taskId)?.title ||
        t("report.session_task", { id: taskId })
      }
      onClose={() => setRequest(null)}
    />
  );
  return { controls, dialog };
}

type Preview = {
  report: FeedbackReport;
  files: { name: string; bytes: string }[];
  excerpt?: TranscriptExcerpt;
};

type Step =
  | { kind: "compose" }
  | { kind: "preparing" }
  | { kind: "preview"; preview: Preview }
  | { kind: "sending"; preview: Preview }
  | { kind: "done"; preview: Preview; result: FeedbackResult }
  | { kind: "failed"; preview: Preview | null };

const titles: Record<FeedbackKind, MessageId> = {
  suggestion: "report.title.suggestion",
  error: "report.title.error",
  bug: "report.title.bug",
};

const resultMessages: Record<FeedbackResult["state"], MessageId> = {
  sent: "report.result.sent",
  too_large: "report.result.too_large",
  rate_limited: "report.result.rate_limited",
  rejected: "report.result.rejected",
  unavailable: "report.result.unavailable",
  saved: "report.result.saved",
  cancelled: "report.result.cancelled",
  failed: "report.result.failed",
};

const utf8 = new TextEncoder();

function FeedbackDialog({
  client,
  request,
  taskTitle,
  onClose,
}: {
  client: BridgeClient;
  request: FeedbackRequest;
  taskTitle: (taskId: string) => string;
  onClose: () => void;
}) {
  const { locale, t } = useI18n();
  const sessions = request.sessions ?? [];
  const [description, setDescription] = useState("");
  const [session, setSession] = useState<string | null>(
    request.kind === "error" &&
      request.taskId &&
      sessions.includes(request.taskId)
      ? request.taskId
      : null,
  );
  const [detailLogs, setDetailLogs] = useState(false);
  const [step, setStep] = useState<Step>({ kind: "compose" });
  const [confirming, setConfirming] = useState(false);
  const key = useRef(newFeedbackKey());
  const descriptionRequired = request.kind !== "error";
  const taskError = request.kind === "error" && sessions.length === 1;
  const previewRequired = session !== null && !taskError;
  const ready = !descriptionRequired || description.trim().length > 0;

  useEffect(() => {
    let current = true;
    client
      .describeFeedback()
      .then((description) => {
        if (current) setDetailLogs(description.detailLogs);
      })
      .catch(() => {});
    return () => {
      current = false;
    };
  }, [client]);

  async function prepare(action: "preview" | "send") {
    setStep({ kind: "preparing" });
    try {
      const transcript =
        session !== null
          ? await buildTranscript(
              session,
              (scope) => client.fetchSnapshot(scope),
              (taskId, runId, after) =>
                client.readRunProcess(taskId, runId, after),
              action === "preview" && taskError ? request.runId : undefined,
            )
          : null;
      const report: FeedbackReport = {
        kind: request.kind,
        description,
        key: key.current,
        model: request.model,
        diagnostics: request.diagnostics,
        transcript: transcript?.text,
        taskId: request.taskId,
        runId: request.runId,
      };
      // The Host packs the logs when it sends, so their size is not known here.
      const files = [
        ...(action === "preview" && transcript !== null
          ? [
              {
                name: "transcript.jsonl",
                bytes: String(utf8.encode(transcript.text).length),
              },
            ]
          : []),
        { name: "logs.zip", bytes: "" },
      ];
      const preview = { report, files, excerpt: transcript?.excerpt };
      if (action === "preview") setStep({ kind: "preview", preview });
      else await send(preview, "upload");
    } catch {
      setStep({ kind: "failed", preview: null });
    }
  }

  async function send(preview: Preview, delivery: "upload" | "archive") {
    setStep({ kind: "sending", preview });
    try {
      const result = await client.submitFeedback(preview.report, delivery);
      setStep({ kind: "done", preview, result });
    } catch {
      setStep({ kind: "failed", preview });
    }
  }

  const busy = step.kind === "preparing" || step.kind === "sending";
  const preview = "preview" in step ? step.preview : null;
  const composing = step.kind === "compose" || step.kind === "preparing";
  const reportPreview = taskError && step.kind === "preview";

  return (
    <Dialog.Root
      open
      onOpenChange={(open) => {
        if (!open && !busy) onClose();
      }}
    >
      <Dialog.Portal>
        <Dialog.Backdrop />
        <Dialog.Popup className="feedback-dialog">
          <div className="flex items-center justify-between gap-3">
            <Dialog.Title>
              {t(reportPreview ? "report.preview_title" : titles[request.kind])}
            </Dialog.Title>
            <Dialog.Close
              className="icon-button"
              aria-label={t("common.close")}
              disabled={busy}
            >
              <Icon name="close" />
            </Dialog.Close>
          </div>
          {(composing || reportPreview) && (
            <>
              <Dialog.Description>
                {request.errorSummary && (
                  <span className="mb-2 block text-(--ui-content-primary)">
                    {request.errorSummary}
                  </span>
                )}
                {t(
                  taskError
                    ? "report.error_privacy_note"
                    : "report.privacy_note",
                )}
                {previewRequired && (
                  <span className="block">{t("report.session_note")}</span>
                )}
              </Dialog.Description>
              {detailLogs && (
                <p className="text-sm text-(--ui-content-muted)">
                  {t("report.detail_logs_note")}
                </p>
              )}
            </>
          )}
          {composing && (
            <>
              <Textarea
                aria-label={t("report.description_label")}
                required={descriptionRequired}
                placeholder={t(
                  descriptionRequired
                    ? "report.description_placeholder"
                    : "report.description_optional",
                )}
                value={description}
                maxLength={60000}
                disabled={busy}
                onChange={(event) => setDescription(event.target.value)}
              />
              {sessions.length === 1 && (
                <label className="flex items-center gap-2 text-sm">
                  <Checkbox.Root
                    checked={session !== null}
                    disabled={busy}
                    onCheckedChange={(checked) =>
                      setSession(checked ? sessions[0]! : null)
                    }
                  >
                    <Checkbox.Indicator>✓</Checkbox.Indicator>
                  </Checkbox.Root>
                  {t(
                    taskError
                      ? "report.attach_error_session"
                      : "report.attach_session",
                    {
                      title: taskTitle(sessions[0]!),
                    },
                  )}
                </label>
              )}
              {sessions.length > 1 && (
                <label className="flex flex-col gap-1 text-sm">
                  {t("report.attach_recent_session")}
                  <SelectField
                    aria-label={t("report.attach_recent_session")}
                    value={session ?? ""}
                    disabled={busy}
                    options={[
                      { value: "", label: t("report.no_session") },
                      ...sessions.map((taskId) => ({
                        value: taskId,
                        label: taskTitle(taskId),
                      })),
                    ]}
                    onValueChange={(value) => setSession(value || null)}
                  />
                </label>
              )}
              <div className="flex flex-wrap justify-end gap-2">
                {taskError && (
                  <Button
                    variant="ghost"
                    className="mr-auto"
                    disabled={busy}
                    onClick={() => void prepare("preview")}
                  >
                    {t("report.preview_report")}
                  </Button>
                )}
                <Button variant="secondary" disabled={busy} onClick={onClose}>
                  {t("common.cancel")}
                </Button>
                <Button
                  className="disabled:opacity-50"
                  disabled={!ready || busy}
                  onClick={() =>
                    void prepare(previewRequired ? "preview" : "send")
                  }
                >
                  {t(
                    step.kind === "preparing"
                      ? "report.preparing"
                      : taskError
                        ? "report.send_report"
                        : previewRequired
                          ? "report.preview"
                          : "report.send",
                  )}
                </Button>
              </div>
            </>
          )}
          {preview &&
            (step.kind === "preview" ||
              (previewRequired && step.kind === "sending")) && (
              <>
                {taskError ? (
                  <>
                    {preview.report.model && (
                      <p className="text-sm">
                        {t("report.preview_model", {
                          model: preview.report.model,
                        })}
                      </p>
                    )}
                    {preview.report.description.trim() && (
                      <div className="text-sm">
                        <p className="text-(--ui-content-muted)">
                          {t("report.description_label")}
                        </p>
                        <p className="max-h-32 overflow-auto whitespace-pre-wrap select-text">
                          {preview.report.description}
                        </p>
                      </div>
                    )}
                  </>
                ) : (
                  <Dialog.Description>
                    {t("report.preview_description")}
                  </Dialog.Description>
                )}
                <ul className="feedback-files">
                  {preview.files.map((file) => (
                    <li key={file.name}>
                      <code>{file.name}</code>
                      {file.bytes && (
                        <span>{formatFileSize(locale, file.bytes)}</span>
                      )}
                    </li>
                  ))}
                </ul>
                {preview.excerpt && (
                  <TranscriptPreview excerpt={preview.excerpt} />
                )}
                <div className="flex justify-end gap-2">
                  <Button
                    variant="secondary"
                    disabled={busy}
                    onClick={() => setStep({ kind: "compose" })}
                  >
                    {t("report.back")}
                  </Button>
                  <Button
                    disabled={busy}
                    onClick={() =>
                      taskError
                        ? void send(preview, "upload")
                        : setConfirming(true)
                    }
                  >
                    {t(
                      taskError
                        ? "report.send_report"
                        : busy
                          ? "report.sending"
                          : "report.upload_session",
                    )}
                  </Button>
                </div>
              </>
            )}
          {step.kind === "sending" && !previewRequired && (
            <Dialog.Description>{t("report.sending")}</Dialog.Description>
          )}
          {step.kind === "done" && (
            <ResultView
              result={step.result}
              onArchive={() => void send(step.preview, "archive")}
              onRetry={() => void send(step.preview, "upload")}
              onClose={onClose}
            />
          )}
          {step.kind === "failed" && (
            <>
              <Dialog.Description>
                {t("report.result.failed")}
              </Dialog.Description>
              <div className="flex justify-end gap-2">
                <Button variant="secondary" onClick={onClose}>
                  {t("common.close")}
                </Button>
                {step.preview && (
                  <>
                    <Button
                      variant="secondary"
                      onClick={() => void send(step.preview!, "archive")}
                    >
                      {t("report.export_zip")}
                    </Button>
                    <Button onClick={() => void send(step.preview!, "upload")}>
                      {t("report.retry")}
                    </Button>
                  </>
                )}
              </div>
            </>
          )}
        </Dialog.Popup>
      </Dialog.Portal>
      <AlertDialog.Root open={confirming} onOpenChange={setConfirming}>
        <AlertDialog.Portal>
          <AlertDialog.Backdrop />
          <AlertDialog.Popup>
            <AlertDialog.Title>{t("report.confirm_title")}</AlertDialog.Title>
            <AlertDialog.Description>
              {t("report.confirm_description")}
            </AlertDialog.Description>
            <div className="flex justify-end gap-2">
              <AlertDialog.Close render={<Button variant="secondary" />}>
                {t("common.cancel")}
              </AlertDialog.Close>
              <AlertDialog.Close
                render={<Button />}
                onClick={() => preview && void send(preview, "upload")}
              >
                {t("report.confirm_upload")}
              </AlertDialog.Close>
            </div>
          </AlertDialog.Popup>
        </AlertDialog.Portal>
      </AlertDialog.Root>
    </Dialog.Root>
  );
}

// Keep messages together when possible. Split oversized messages without losing the speaker.
function transcriptPages(turns: TranscriptRow[][]) {
  const pages: TranscriptRow[][] = [[]];
  let used = 0;
  for (const row of turns.flat()) {
    let text = row.text;
    if (used && used + text.length > transcriptPreviewCharacters) {
      pages.push([]);
      used = 0;
    }
    while (text.length > transcriptPreviewCharacters) {
      const chunk = text
        .slice(0, transcriptPreviewCharacters)
        .replace(/[\uD800-\uDBFF]$/, "");
      pages.at(-1)!.push({ ...row, text: chunk });
      pages.push([]);
      text = text.slice(chunk.length);
    }
    pages.at(-1)!.push(text === row.text ? row : { ...row, text });
    used += text.length;
  }
  return pages;
}

export function TranscriptPreview({ excerpt }: { excerpt: TranscriptExcerpt }) {
  const { locale, t } = useI18n();
  const [full, setFull] = useState<{
    pages: TranscriptRow[][];
    index: number;
  } | null>(null);
  const { first, last, turns } = excerpt;
  const total = turns.length;
  const count = last - first + 1;
  const format = (n: number) => formatInteger(locale, n);
  const initial = useMemo(
    () => transcriptPages(turns.slice(first - 1, last)),
    [turns, first, last],
  );
  const visible = full ? full.pages[full.index]! : initial[0]!;
  function showMore() {
    const pages = transcriptPages(turns);
    const index =
      first === 1 && pages.length > 1 && pages[0]!.length <= visible.length
        ? 1
        : 0;
    setFull({ pages, index });
  }

  let note;
  if (full) {
    if (full.pages.length > 1)
      note = t("report.preview_page", {
        page: format(full.index + 1),
        pages: format(full.pages.length),
      });
  } else if (initial.length > 1) {
    note = t("report.preview_truncated", {
      turn: format(last),
      shown: format(visible.reduce((sum, row) => sum + row.text.length, 0)),
      total: format(total),
    });
  } else if (count === 1 && total > 1) {
    note = t("report.preview_single", {
      turn: format(last),
      total: format(total),
    });
  } else if (count < total) {
    note =
      last === total
        ? t("report.preview_recent", {
            shown: format(count),
            total: format(total),
          })
        : t("report.preview_range", {
            range: `${format(first)}–${format(last)}`,
            total: format(total),
          });
  }
  return (
    <>
      {note && <p className="text-sm text-(--ui-content-muted)">{note}</p>}
      <details
        onToggle={(event) => {
          if (!event.currentTarget.open) setFull(null);
        }}
      >
        <summary>{t("report.preview_transcript")}</summary>
        <div key={full?.index ?? "initial"} className="feedback-transcript">
          {visible.map((row, index) =>
            "name" in row ? (
              <details key={index} className="feedback-tool">
                <summary>{t(`report.${row.role}`, { name: row.name })}</summary>
                <pre>{row.text}</pre>
              </details>
            ) : (
              <div key={index} data-speaker={row.role}>
                <span>{t(`report.${row.role}`)}</span>
                <p>{row.text}</p>
              </div>
            ),
          )}
        </div>
        {!full && (initial.length > 1 || count < total) && (
          <Button
            variant="secondary"
            size="sm"
            className="mt-2 w-full border-(--ui-action-primary-border) text-(--ui-action-primary)"
            onClick={showMore}
          >
            {t("report.preview_more")}
            <Icon name="chevron" />
          </Button>
        )}
        {full && full.pages.length > 1 && (
          <div className="flex justify-between">
            <Button
              variant="ghost"
              size="sm"
              disabled={full.index === 0}
              onClick={() => setFull({ ...full, index: full.index - 1 })}
            >
              {t("report.preview_previous_page")}
            </Button>
            <Button
              variant="ghost"
              size="sm"
              disabled={full.index === full.pages.length - 1}
              onClick={() => setFull({ ...full, index: full.index + 1 })}
            >
              {t("report.preview_next_page")}
            </Button>
          </div>
        )}
      </details>
    </>
  );
}

function ResultView({
  result,
  onArchive,
  onRetry,
  onClose,
}: {
  result: FeedbackResult;
  onArchive: () => void;
  onRetry: () => void;
  onClose: () => void;
}) {
  const { t } = useI18n();
  const retryable =
    result.state === "unavailable" || result.state === "rate_limited";
  const archivable = result.state !== "sent" && result.state !== "saved";
  return (
    <>
      <Dialog.Description>
        {t(resultMessages[result.state], { id: result.reportId ?? "" })}
      </Dialog.Description>
      <div className="flex flex-wrap justify-end gap-2">
        {result.reportId && (
          <Button
            variant="secondary"
            onClick={() => void writePlainClipboard(result.reportId!)}
          >
            {t("report.copy_id")}
          </Button>
        )}
        {archivable && (
          <Button variant="secondary" onClick={onArchive}>
            {t("report.export_zip")}
          </Button>
        )}
        {retryable && (
          <Button variant="secondary" onClick={onRetry}>
            {t("report.retry")}
          </Button>
        )}
        <Button onClick={onClose}>{t("common.close")}</Button>
      </div>
    </>
  );
}
