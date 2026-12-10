import {
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from "react";

import type { BridgeClient } from "../../bridge/client.ts";
import type { RunView, TaskSummary, TaskView } from "../../bridge/contracts.ts";
import {
  newFeedbackKey,
  runDiagnostics,
  type FeedbackDiagnostics,
  type FeedbackKind,
  type FeedbackRequest,
  type FeedbackReport,
  type FeedbackResult,
} from "../../bridge/feedback.ts";
import { AlertDialog } from "../../components/ui/alert-dialog.tsx";
import { Button } from "../../components/ui/button.tsx";
import { Checkbox } from "../../components/ui/checkbox.tsx";
import { Dialog } from "../../components/ui/dialog.tsx";
import { FeedbackNotice } from "../../components/ui/FeedbackNotice.tsx";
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
import { buildTranscript } from "./transcript.ts";

export type FeedbackControls = {
  open: (request: FeedbackRequest) => void;
  /** Opens "send feedback" with the recent Tasks to attach a session from. */
  suggest: () => void;
  /**
   * Sends a Run's model error without asking, unless turned off, and offers
   * once per Task to send its session too.
   */
  reportRunError: (task: TaskView, run: RunView) => void;
  automaticErrorReports: boolean;
  setAutomaticErrorReports: (enabled: boolean) => void;
  sessionPrompts: boolean;
  setSessionPrompts: (enabled: boolean) => void;
  /** The offer to send this Task's session, while it stands. */
  sessionPrompt: (taskId: string) => ReactNode;
};

const automaticPreference = "metawork.feedback.automatic-error-reports";
const promptsPreference = "metawork.feedback.session-prompts";
const reportedPreference = "metawork.feedback.reported-runs";
const promptedPreference = "metawork.feedback.prompted-tasks";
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

type SessionPrompt = {
  taskId: string;
  model: string;
  diagnostics: FeedbackDiagnostics;
};

/**
 * The feedback controls App hands to each entry point, and the one dialog
 * they open. Silent error reports and the crash prompt start here too.
 */
export function useFeedbackReports(
  client: BridgeClient,
  connected: boolean,
  tasks: TaskSummary[],
) {
  const { t } = useI18n();
  const [request, setRequest] = useState<FeedbackRequest | null>(null);
  const [automatic, setAutomatic] = useState(
    () => readLocalPreference(automaticPreference) !== "false",
  );
  const [prompts, setPrompts] = useState(
    () => readLocalPreference(promptsPreference) !== "false",
  );
  const [prompt, setPrompt] = useState<SessionPrompt | null>(null);
  const reported = useRef(readRemembered(reportedPreference));
  const prompted = useRef(readRemembered(promptedPreference));
  const crashOffered = useRef(false);

  useEffect(() => {
    if (!connected || crashOffered.current) return;
    crashOffered.current = true;
    client
      .describeFeedback()
      .then((description) => {
        if (description.crashBytes !== null)
          setRequest(
            (current) =>
              current ?? {
                kind: "error",
                crash: true,
                sessions: description.crashTaskId
                  ? [description.crashTaskId]
                  : [],
              },
          );
      })
      .catch(() => {});
  }, [client, connected]);

  const reportRunError = useCallback(
    (task: TaskView, run: RunView) => {
      const diagnostics = runDiagnostics(run);
      const finished = Number(run.finishedAtUnixMs ?? 0);
      if (!diagnostics || finished < launchedAt) return;
      const id = `${task.id}:${run.id}`;
      if (reported.current.has(id)) return;
      remember(reportedPreference, reported.current, id);
      if (automatic)
        void client
          .submitFeedback({
            kind: "error",
            description: "",
            key: newFeedbackKey(),
            model: run.execution.model,
            diagnostics,
          })
          .catch(() => {});
      if (!prompts || prompted.current.has(task.id)) return;
      remember(promptedPreference, prompted.current, task.id);
      setPrompt({ taskId: task.id, model: run.execution.model, diagnostics });
    },
    [automatic, prompts, client],
  );

  const setSessionPrompts = useCallback((enabled: boolean) => {
    setPrompts(enabled);
    writeLocalPreference(promptsPreference, String(enabled));
    if (!enabled) setPrompt(null);
  }, []);

  const sessionPrompt = useCallback(
    (taskId: string) =>
      prompt?.taskId === taskId ? (
        <FeedbackNotice
          key={taskId}
          title={t("report.session_prompt.title")}
          message={t("report.session_prompt.message")}
          detailsLabel={t("feedback.details")}
          dismissLabel={t("report.session_prompt.dismiss")}
          onDismiss={() => setPrompt(null)}
          actions={
            <>
              <Button
                type="button"
                size="sm"
                onClick={() => {
                  setPrompt(null);
                  setRequest({
                    kind: "error",
                    model: prompt.model,
                    diagnostics: prompt.diagnostics,
                    sessions: [taskId],
                    attach: true,
                  });
                }}
              >
                {t("report.session_prompt.attach")}
              </Button>
              <Button
                type="button"
                size="sm"
                variant="ghost"
                onClick={() => setSessionPrompts(false)}
              >
                {t("report.session_prompt.never")}
              </Button>
            </>
          }
        />
      ) : null,
    [prompt, setSessionPrompts, t],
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
      automaticErrorReports: automatic,
      setAutomaticErrorReports: (enabled) => {
        setAutomatic(enabled);
        writeLocalPreference(automaticPreference, String(enabled));
      },
      sessionPrompts: prompts,
      setSessionPrompts,
      sessionPrompt,
    }),
    [
      automatic,
      prompts,
      reportRunError,
      setSessionPrompts,
      sessionPrompt,
      tasks,
    ],
  );

  const dialog = request && (
    <FeedbackDialog
      key={`${request.kind}-${request.sessions?.join(",") ?? ""}-${request.crash ?? false}`}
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
  transcript: string | null;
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
    request.attach ? (sessions[0] ?? null) : null,
  );
  const [step, setStep] = useState<Step>({ kind: "compose" });
  const [confirming, setConfirming] = useState(false);
  const key = useRef(newFeedbackKey());
  const descriptionRequired = request.kind !== "error";
  const ready = !descriptionRequired || description.trim().length > 0;

  async function prepare() {
    setStep({ kind: "preparing" });
    try {
      const transcript =
        session !== null
          ? await buildTranscript(
              session,
              (scope) => client.fetchSnapshot(scope),
              (taskId, runId, after) =>
                client.readRunProcess(taskId, runId, after),
            )
          : null;
      const report: FeedbackReport = {
        kind: request.kind,
        description,
        key: key.current,
        model: request.model,
        diagnostics: request.diagnostics,
        transcript: transcript ?? undefined,
        crash: request.crash,
      };
      const crashBytes = request.crash
        ? (await client.describeFeedback()).crashBytes
        : null;
      const files = [
        ...(transcript !== null
          ? [
              {
                name: "transcript.jsonl",
                bytes: String(utf8.encode(transcript).length),
              },
            ]
          : []),
        ...(crashBytes !== null
          ? [{ name: "crash.txt", bytes: crashBytes }]
          : []),
      ];
      const preview = { report, files, transcript };
      if (transcript === null) await send(preview, "upload");
      else setStep({ kind: "preview", preview });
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
              {t(request.crash ? "report.title.crash" : titles[request.kind])}
            </Dialog.Title>
            <Dialog.Close
              className="icon-button"
              aria-label={t("common.close")}
              disabled={busy}
            >
              <Icon name="close" />
            </Dialog.Close>
          </div>
          {(step.kind === "compose" || step.kind === "preparing") && (
            <>
              <Dialog.Description>
                {t(
                  request.crash
                    ? "report.crash_description"
                    : "report.privacy_note",
                )}
              </Dialog.Description>
              <Textarea
                aria-label={t("report.description_label")}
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
                    request.crash
                      ? "report.attach_crash_session"
                      : "report.attach_session",
                    { title: taskTitle(sessions[0]!) },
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
              <div className="flex justify-end gap-2">
                <Button variant="secondary" disabled={busy} onClick={onClose}>
                  {t("common.cancel")}
                </Button>
                <Button
                  disabled={!ready || busy}
                  onClick={() => void prepare()}
                >
                  {t(
                    step.kind === "preparing"
                      ? "report.preparing"
                      : session !== null
                        ? "report.preview"
                        : "report.send",
                  )}
                </Button>
              </div>
            </>
          )}
          {preview?.transcript != null &&
            (step.kind === "preview" || step.kind === "sending") && (
              <>
                <Dialog.Description>
                  {t("report.preview_description")}
                </Dialog.Description>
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
                {preview.transcript !== null && (
                  <TranscriptPreview transcript={preview.transcript} />
                )}
                <div className="flex justify-end gap-2">
                  <Button
                    variant="secondary"
                    disabled={busy}
                    onClick={() => setStep({ kind: "compose" })}
                  >
                    {t("report.back")}
                  </Button>
                  <Button disabled={busy} onClick={() => setConfirming(true)}>
                    {t(
                      step.kind === "sending"
                        ? "report.sending"
                        : "report.upload_session",
                    )}
                  </Button>
                </div>
              </>
            )}
          {step.kind === "sending" && !preview?.transcript && (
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

/** How much of a session the preview shows; the upload carries all of it. */
export const transcriptPreviewCharacters = 200_000;

/** The session as it will be uploaded, and, when the preview cuts it, how much it shows. */
export function TranscriptPreview({ transcript }: { transcript: string }) {
  const { locale, t } = useI18n();
  const truncated = transcript.length > transcriptPreviewCharacters;
  return (
    <>
      {truncated && (
        <p className="text-sm text-(--ui-content-muted)">
          {t("report.preview_truncated", {
            shown: formatInteger(locale, transcriptPreviewCharacters),
            total: formatInteger(locale, transcript.length),
          })}
        </p>
      )}
      <details>
        <summary>{t("report.preview_transcript")}</summary>
        <pre className="feedback-transcript">
          {truncated
            ? transcript.slice(0, transcriptPreviewCharacters)
            : transcript}
        </pre>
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
