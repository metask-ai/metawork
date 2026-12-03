import { useRef, useState } from "react";
import type { RunView } from "../../bridge/contracts.ts";
import { runDiagnostics, type FeedbackRequest } from "../../bridge/feedback.ts";
import { Button } from "../../components/ui/button.tsx";
import { useI18n, type MessageId } from "../../i18n/context.ts";
import { CopyButton } from "../../components/ui/CopyButton.tsx";
import { DiagnosticDisclosure } from "../../components/ui/DiagnosticDisclosure.tsx";
import { writePlainClipboard } from "../../platform/clipboard.ts";
import { Menu } from "../../components/ui/menu.tsx";
import { Dialog } from "../../components/ui/dialog.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { modelErrorMessageVisible } from "./run-presentation.ts";

export function RunDiagnostics({
  run,
  summary,
  finishedTime,
  onPrepareRetry,
  composerHasDraft = false,
  onReport,
}: {
  /** Opens a report about this Run; its Task's session may go along. */
  onReport?: (request: FeedbackRequest) => void;
  run: RunView;
  summary: string;
  finishedTime?: string;
  onPrepareRetry?: () => void;
  composerHasDraft?: boolean;
}) {
  const { t } = useI18n();
  const [expanded, setExpanded] = useState(false);
  const trigger = useRef<HTMLButtonElement>(null);
  const terminal = run.terminal;
  const modelError = terminal?.modelError;
  const diagnosticAvailable =
    terminal && (terminal.cause === "provider_failure" || modelError);
  const reportable = onReport !== undefined;
  if (!terminal || (!diagnosticAvailable && !onPrepareRetry && !reportable))
    return null;
  return (
    <>
      <Menu.Root>
        <Menu.Trigger
          ref={trigger}
          className="icon-button run-options"
          aria-label={t("run.actions")}
          title={t("run.actions")}
        >
          <Icon name="more" />
        </Menu.Trigger>
        <Menu.Portal>
          <Menu.Positioner>
            <Menu.Popup>
              {onPrepareRetry && (
                <Menu.Item onClick={onPrepareRetry}>
                  {t(
                    composerHasDraft ? "run.review_draft" : "run.prepare_retry",
                  )}
                </Menu.Item>
              )}
              {diagnosticAvailable && (
                <Menu.Item
                  className="min-h-11"
                  onClick={() => setExpanded(true)}
                >
                  {t("run.view_diagnostics")}
                </Menu.Item>
              )}
              {reportable && (
                <Menu.Item
                  onClick={() =>
                    onReport({ kind: "bug", model: run.execution.model })
                  }
                >
                  {t("report.report_problem")}
                </Menu.Item>
              )}
            </Menu.Popup>
          </Menu.Positioner>
        </Menu.Portal>
      </Menu.Root>
      <Dialog.Root open={expanded} onOpenChange={setExpanded}>
        <Dialog.Portal>
          <Dialog.Backdrop />
          <Dialog.Popup className="run-diagnostics" finalFocus={trigger}>
            <div className="flex items-center justify-between gap-3">
              <Dialog.Title>{t("run.view_diagnostics")}</Dialog.Title>
              <Dialog.Close
                className="icon-button"
                aria-label={t("common.close")}
              >
                <Icon name="close" />
              </Dialog.Close>
            </div>
            <Dialog.Description>{summary}</Dialog.Description>
            <DiagnosticBody
              run={run}
              terminal={terminal}
              finishedTime={finishedTime}
            />
            {onReport && modelError && (
              <div className="flex justify-end">
                <Button
                  variant="secondary"
                  onClick={() => {
                    setExpanded(false);
                    onReport({
                      kind: "error",
                      model: run.execution.model,
                      diagnostics: runDiagnostics(run),
                    });
                  }}
                >
                  {t("report.report_error")}
                </Button>
              </div>
            )}
          </Dialog.Popup>
        </Dialog.Portal>
      </Dialog.Root>
    </>
  );
}

type Fact = [label: MessageId, value: string];

function DiagnosticBody({
  run,
  terminal,
  finishedTime,
}: {
  run: RunView;
  terminal: NonNullable<RunView["terminal"]>;
  finishedTime?: string;
}) {
  const { t } = useI18n();
  const error = terminal.modelError;
  const keyFacts: Fact[] = [
    ["inspector.diagnostic_model", run.execution.model],
    [
      "run.diagnostics.finished",
      finishedTime ?? t("run.diagnostics.unrecorded"),
    ],
  ];
  if (error?.requestId)
    keyFacts.push(["run.model_error.requestId", error.requestId]);
  const technical: Fact[] = [];
  if (error) {
    technical.push([
      "run.diagnostics.message",
      modelErrorMessageVisible(error)
        ? error.message
        : t("run.model_error.message_hidden"),
    ]);
    technical.push([
      "run.model_error.category_label",
      t(`run.model_error.kind.${error.category}`),
    ]);
    if (error.httpStatus !== null)
      technical.push(["run.diagnostics.http", String(error.httpStatus)]);
    for (const field of ["code", "type"] as const) {
      if (error[field] !== null)
        technical.push([
          `run.model_error.${field}`,
          error[field] || t("run.model_error.empty"),
        ]);
    }
    technical.push(
      ["run.model_error.attempts", error.attempts],
      [
        "run.model_error.retry_label",
        t(`run.model_error.retry.${error.retry}`),
      ],
    );
    if (error.retryAfterMs !== null)
      technical.push([
        "run.model_error.retry_after",
        `${error.retryAfterMs} ms`,
      ]);
  }
  technical.push(
    [
      "inspector.diagnostic_protocol",
      t(`settings.custom_provider_protocol.${run.execution.protocol}`),
    ],
    ["inspector.diagnostic_run", run.id],
    ["inspector.diagnostic_code", terminal.cause ?? terminal.outcome],
  );
  const notes: string[] = [];
  if (error?.truncated) notes.push(t("run.model_error.upstream_truncated"));
  if (error?.hostRedacted) notes.push(t("run.model_error.host_redacted"));
  if (error?.hostTruncated) notes.push(t("run.model_error.host_truncated"));
  if (terminal.diagnosticDisposition === "withheld")
    notes.push(
      t(
        error
          ? "run.model_error.diagnostic_withheld"
          : "run.provider_failure.diagnostic_withheld",
      ),
    );
  if (error && terminal.cause !== "provider_failure")
    notes.push(t("run.model_error.supplemental"));

  function facts(rows: Fact[]) {
    return (
      <dl className="task-facts">
        {rows.map(([label, value]) => {
          const requestId = label === "run.model_error.requestId";
          const block = requestId || label === "run.diagnostics.message";
          return (
            <div key={label} className={block ? "diagnostic-block" : undefined}>
              <dt>{t(label)}</dt>
              <dd dir="auto">{requestId ? <code>{value}</code> : value}</dd>
            </div>
          );
        })}
      </dl>
    );
  }

  function copy() {
    const rows: Fact[] = [...keyFacts, ...technical];
    for (const note of notes) rows.push(["run.diagnostics.note", note]);
    const lines = rows.flatMap(([label, value]) =>
      value
        .split(/\r\n|[\r\n]/)
        .map((line) =>
          t("run.diagnostics.line", { label: t(label), value: line }),
        ),
    );
    return writePlainClipboard(lines.join("\n"));
  }

  return (
    <>
      {facts(keyFacts)}
      <CopyButton
        size="lg"
        variant="secondary"
        className="self-start"
        copyLabel={t("run.diagnostics.copy")}
        copiedLabel={t("copy.copied")}
        failedLabel={t("copy.failed")}
        onCopy={copy}
      />
      <DiagnosticDisclosure label={t("run.diagnostics.technical")}>
        {facts(technical)}
        {notes.map((note) => (
          <p className="mt-2" key={note}>
            {note}
          </p>
        ))}
      </DiagnosticDisclosure>
    </>
  );
}
