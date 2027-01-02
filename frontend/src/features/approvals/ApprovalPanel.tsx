import { useLayoutEffect, useRef, useState, type CSSProperties } from "react";
import { CodeBlock, Intervention } from "../../components/ai/index.ts";
import { Button } from "../../components/ui/button.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import type {
  PendingUi,
  PermissionChoice,
  TaskView,
  UiResponsePayload,
} from "../../contracts/contracts.ts";
import { useI18n } from "../../i18n/context.ts";
import { diagnoseRepeatedPermission } from "./permission-diagnostics.ts";
import {
  ScheduledTaskApprovalDetails,
  SeparateTaskApprovalDetails,
} from "../../components/ScheduledTaskCards.tsx";
import type { UiResponsePhase } from "./response-state.ts";
import {
  resolveApprovalLayout,
  type ApprovalLayout,
} from "./approval-layout.ts";

/** A longer command shows its first lines until the person opens it. */
const commandPreviewLines = 4;
const commandPreviewCharacters = 300;

function commandPreview(command: string): string | null {
  const lines = command.split(/\r?\n/);
  const characters = Array.from(command);
  if (
    lines.length <= commandPreviewLines &&
    characters.length <= commandPreviewCharacters
  )
    return null;
  const head = Array.from(lines.slice(0, commandPreviewLines).join("\n"));
  return head.slice(0, commandPreviewCharacters).join("").trimEnd() + " …";
}

type ApprovalPanelProps = {
  pending: PendingUi;
  task: Pick<
    TaskView,
    | "uiHistory"
    | "permissionReviewState"
    | "permissionReviewExplanation"
    | "approvalMode"
  >;
  busy: boolean;
  responsePhase: UiResponsePhase;
  respond: (payload: UiResponsePayload) => void;
};

export function ApprovalPanel({
  pending,
  task,
  busy,
  responsePhase,
  respond,
}: ApprovalPanelProps) {
  const { t, locale } = useI18n();
  const [expandedRequest, setExpandedRequest] = useState<string | null>(null);
  const [expandedCommand, setExpandedCommand] = useState<string | null>(null);
  // Older test objects may lack it; the Host always sends it.
  const unattendedDeadline = pending.unattendedDeadlineUnixMs ?? null;

  const responseInFlight =
    responsePhase === "sending" || responsePhase === "awaiting_snapshot";
  const actionDisabled = busy || responseInFlight;
  // Older test objects may lack these; the Host always sends them.
  const remember = pending.remember ?? null;
  const reason = pending.reason ?? null;
  // The Host decides what may be remembered (it hides a remembered allow
  // the card cannot state in full); the card shows exactly what it offers.
  const choices = new Set(pending.availableChoices);
  const sessionChoiceAvailable = choices.has("allow_session");
  // Older test objects may lack it; the Host always sends it.
  const onceOnly = sessionChoiceAvailable ? null : (pending.onceOnly ?? null);
  const fileCandidate =
    pending.candidate?.scope === "file_target" ? pending.candidate : null;
  const searchTool =
    pending.toolNamespace === "builtin" &&
    (pending.tool === "Grep" || pending.tool === "Glob");
  const note =
    reason === null
      ? null
      : reason.kind === "sensitive_location"
        ? t(
            searchTool
              ? "approval.note.sensitive_search"
              : "approval.note.sensitive_location",
            { place: t(`approval.place.${reason.place}`) },
          )
        : reason.kind === "sensitive_command"
          ? t("approval.note.sensitive_command", {
              place: t(`approval.place.${reason.place}`),
            })
          : t(`approval.note.${reason.kind}`);
  const diagnostic = diagnoseRepeatedPermission(task, pending);
  const presentation = pending.presentation;
  const isCommand =
    pending.toolNamespace === "builtin" && pending.tool === "Bash";
  // The command as the Host projected it, known credentials already hidden.
  const command =
    presentation?.kind === "command" ? presentation.command : null;
  const preview = command ? commandPreview(command) : null;
  const commandOpen = expandedCommand === pending.requestId;
  const commandId = `ui-request-${pending.requestId}-command`;
  const description =
    presentation?.kind === "command" ? presentation.description : null;
  const scheduled =
    presentation?.kind === "scheduled_tasks" ? presentation : null;
  const separate = presentation?.kind === "separate_task" ? presentation : null;
  const target =
    presentation &&
    presentation.kind !== "command" &&
    presentation.kind !== "scheduled_tasks" &&
    presentation.kind !== "separate_task"
      ? presentation.target
      : null;
  const explanation = task.permissionReviewExplanation;
  const shownTarget = target ?? fileCandidate?.target ?? null;
  const targetName = shownTarget?.split(/[\\/]/).at(-1) || shownTarget;
  const concern =
    task.approvalMode !== "manual" &&
    task.permissionReviewState === "needs_user" &&
    (explanation?.cause === "reviewer_concern" ||
      explanation?.cause === "rejection_limit")
      ? explanation.reason
      : null;
  // Only a person is ever asked to start a Task: nothing was handed over.
  const handoffCause =
    !pending.previousPolicy &&
    !separate &&
    task.approvalMode === "auto_review" &&
    task.permissionReviewState === "needs_user" &&
    explanation?.cause !== "reviewer_concern"
      ? (explanation?.cause ?? "unavailable")
      : null;
  const detailsOpen = expandedRequest === pending.requestId;
  const detailsId = `ui-request-${pending.requestId}-details`;
  const scopeId = `ui-request-${pending.requestId}-scope`;
  const detailsLabel = t(
    detailsOpen ? "approval.hide_request" : "approval.full_request",
  );
  const primaryChoice = choices.has("allow_session")
    ? "allow_session"
    : choices.has("allow_once")
      ? "allow_once"
      : null;
  const labels: Record<PermissionChoice, string> = {
    allow_once: t("approval.allow_once"),
    allow_session: t("approval.allow_session"),
    deny_once: t("approval.deny"),
  };
  const [layout, setLayout] = useState<ApprovalLayout>("compact");
  const [optionWidth, setOptionWidth] = useState(220);
  const frameRef = useRef<HTMLDivElement>(null);
  const actionsRef = useRef<HTMLDivElement>(null);
  const measureRef = useRef<HTMLDivElement>(null);
  const optionKey = JSON.stringify(
    [...choices].map((choice) => labels[choice]),
  );
  useLayoutEffect(() => {
    const frame = frameRef.current;
    const actions = actionsRef.current;
    const measure = measureRef.current;
    if (!frame || !actions || !measure) return;
    const update = () => {
      const optionWidths = Array.from(
        measure.children,
        (element) => element.getBoundingClientRect().width,
      );
      const next = resolveApprovalLayout({
        availableWidth: actions.clientWidth,
        optionWidths,
        gap: Number.parseFloat(getComputedStyle(actions).columnGap) || 0,
      });
      const nextWidth = Math.max(220, ...optionWidths.map(Math.ceil));
      setOptionWidth((previous) =>
        previous === nextWidth ? previous : nextWidth,
      );
      setLayout((previous) => (previous === next ? previous : next));
    };
    update();
    if (typeof ResizeObserver === "undefined") return;
    const observer = new ResizeObserver(update);
    observer.observe(frame);
    observer.observe(measure);
    return () => observer.disconnect();
  }, [optionKey, pending.requestId]);

  const order: PermissionChoice[] =
    layout === "compact"
      ? ["allow_once", "deny_once", "allow_session"]
      : ["allow_session", "allow_once", "deny_once"];
  const orderedChoices = order.filter((choice) => choices.has(choice));

  const respondPermission = (permission: PermissionChoice) =>
    respond({ kind: "permission", permission });

  const status =
    responsePhase === "idle" ? null : (
      <p
        data-phase={responsePhase}
        role={responsePhase === "failed" ? "alert" : "status"}
        aria-live={responsePhase === "failed" ? "assertive" : "polite"}
      >
        {responsePhase === "sending"
          ? t("approval.sending")
          : responsePhase === "awaiting_snapshot"
            ? t("approval.awaiting_snapshot")
            : t("approval.retry_response")}
      </p>
    );

  return (
    <div
      className="approval-frame"
      ref={frameRef}
      data-layout={layout}
      style={
        {
          "--approval-option-width": optionWidth + "px",
        } as CSSProperties
      }
    >
      <Intervention
        id={`ui-request-${pending.requestId}`}
        tabIndex={-1}
        kind="permission"
        busy={responseInFlight}
        className="approval-panel"
        label={null}
        title={
          isCommand
            ? t("approval.action.command")
            : scheduled
              ? t(
                  `approval.action.scheduled_tasks.${"refusal" in scheduled ? "refused" : scheduled.action}`,
                )
              : separate
                ? t("separate.start")
                : presentation &&
                    presentation.kind !== "scheduled_tasks" &&
                    presentation.kind !== "separate_task"
                  ? t(`approval.action.${presentation.kind}`, {
                      target: targetName ?? "",
                    })
                  : t("approval.allow_tool", { tool: pending.tool })
        }
        status={status}
      >
        <button
          type="button"
          className="approval-details-toggle"
          aria-label={detailsLabel}
          title={detailsLabel}
          aria-expanded={detailsOpen}
          aria-controls={detailsId}
          onClick={() =>
            setExpandedRequest(detailsOpen ? null : pending.requestId)
          }
        >
          <Icon name="info" aria-hidden="true" />
        </button>
        {pending.previousPolicy && (
          <p role="status">{t("approval.previous_policy")}</p>
        )}
        {unattendedDeadline !== null && (
          <p className="approval-unavailable" role="note">
            {t("approval.unattended_deadline", {
              time: new Intl.DateTimeFormat(locale, {
                month: "short",
                day: "numeric",
                hour: "2-digit",
                minute: "2-digit",
              }).format(new Date(Number(unattendedDeadline))),
            })}
          </p>
        )}
        {shownTarget !== null && (
          <p className="approval-target">{shownTarget}</p>
        )}
        {isCommand && command && (
          <div className="approval-command">
            <CodeBlock
              id={commandId}
              aria-label={t("approval.command")}
              data-collapsed={preview !== null && !commandOpen}
              value={preview !== null && !commandOpen ? preview : command}
            />
            {preview !== null && (
              <button
                type="button"
                className="approval-command-toggle"
                aria-expanded={commandOpen}
                aria-controls={commandId}
                onClick={() =>
                  setExpandedCommand(commandOpen ? null : pending.requestId)
                }
              >
                {t(
                  commandOpen
                    ? "approval.command_collapse"
                    : "approval.command_expand",
                )}
              </button>
            )}
          </div>
        )}
        {scheduled && <ScheduledTaskApprovalDetails presentation={scheduled} />}
        {separate && <SeparateTaskApprovalDetails presentation={separate} />}
        {note !== null && (
          <p className="approval-unavailable" role="note">
            {note}
          </p>
        )}
        {isCommand && description?.trim() && (
          <p className="approval-purpose">
            <span>{t("approval.agent_purpose")}</span> {description}
          </p>
        )}
        {isCommand && !command && (
          <p className="approval-unavailable">
            {t("approval.command_unavailable")}
          </p>
        )}
        {concern && (
          <p className="approval-concern" role="status" aria-live="polite">
            <span>{t("approval.reviewer_note")}</span> {concern}
          </p>
        )}
        {handoffCause && (
          <p className="approval-unavailable" role="status" aria-live="polite">
            {t(`approval.handoff.${handoffCause}`)}
          </p>
        )}
        {sessionChoiceAvailable && (
          <div className="approval-session-scope" id={scopeId}>
            <p>
              {remember?.kind === "domain"
                ? t("approval.scope_host_session", { host: remember.host })
                : remember?.kind === "sensitive_read"
                  ? t(`approval.scope_place_${remember.access}`)
                  : fileCandidate
                    ? t("approval.scope_file_session", { tool: pending.tool })
                    : isCommand
                      ? t("approval.scope_command_session")
                      : t("approval.scope_session_available")}
            </p>
            {remember?.kind === "sensitive_read" &&
              remember.target !== null &&
              remember.target !== shownTarget && <p>{remember.target}</p>}
            {remember === null &&
              fileCandidate &&
              fileCandidate.target !== shownTarget && (
                <p>{fileCandidate.target}</p>
              )}
          </div>
        )}
        {onceOnly !== null && (
          <p className="approval-once-only" role="note">
            {t(`approval.once_only.${onceOnly}`)}
          </p>
        )}
        <div className="approval-actions" ref={actionsRef}>
          {orderedChoices.map((choice) => (
            <Button
              key={choice}
              data-choice={choice}
              className={
                "approval-choice" +
                (choice === primaryChoice ? " approval-primary" : "")
              }
              variant={choice === primaryChoice ? "primary" : "secondary"}
              size="lg"
              disabled={actionDisabled}
              title={labels[choice]}
              aria-describedby={
                choice === "allow_session" ? scopeId : undefined
              }
              onClick={() => respondPermission(choice)}
            >
              <span className="approval-choice-label">{labels[choice]}</span>
            </Button>
          ))}
        </div>
        {detailsOpen && (
          <div
            id={detailsId}
            className="approval-request-details"
            role="region"
            aria-label={t("approval.full_request")}
          >
            {pending.redacted && <p>{t("privacy.sensitive_hidden")}</p>}
            {!pending.previousPolicy && !concern && !handoffCause && (
              <p>
                {task.approvalMode === "manual" || separate
                  ? t("approval.manual_mode")
                  : task.permissionReviewState === "needs_user"
                    ? t(
                        `approval.handoff.${explanation?.cause ?? "unavailable"}`,
                      )
                    : t("approval.confirm_request")}
              </p>
            )}
            {explanation?.reason && !concern && (
              <p>
                {t("approval.reviewer_note")} {explanation.reason}
              </p>
            )}
            {isCommand && <p>{t("approval.command_effects")}</p>}
            {pending.args && pending.args !== command && (
              <CodeBlock
                aria-label={t("approval.arguments")}
                value={pending.args}
              />
            )}
            {diagnostic && (
              <aside className="approval-diagnostic" role="note">
                <strong>{t("approval.why_again")}</strong>
                <span>{t(`approval.reason_${diagnostic.reason}`)}</span>
              </aside>
            )}
          </div>
        )}
      </Intervention>
      <div className="approval-measure-host" aria-hidden="true">
        <div className="approval-measure" ref={measureRef}>
          {orderedChoices.map((choice) => (
            <span
              key={choice}
              className="approval-choice"
              data-primary={choice === primaryChoice}
            >
              {labels[choice]}
            </span>
          ))}
        </div>
      </div>
    </div>
  );
}
