import {
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type CSSProperties,
} from "react";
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
import type { UiResponsePhase } from "./response-state.ts";
import {
  resolveApprovalLayout,
  type ApprovalLayout,
} from "./approval-layout.ts";

// A literal excerpt of Host-projected request data, never a Shell summary.
function requestPreview(value: string) {
  const characters = Array.from(value);
  const lines = value.split(/\r?\n/);
  if (characters.length <= 240 && lines.length <= 3) return value;
  const nonemptyLines = lines.filter((line) => line.trim().length > 0);
  const head = Array.from(nonemptyLines[0] ?? lines[0])
    .slice(0, 160)
    .join("");
  const tail = Array.from(nonemptyLines.at(-1) ?? lines.at(-1) ?? "")
    .slice(-80)
    .join("");
  return `${head}\n…\n${tail}`;
}

type ApprovalPanelProps = {
  pending: PendingUi;
  task: Pick<
    TaskView,
    | "uiHistory"
    | "restorePermission"
    | "permissionReviewState"
    | "permissionReviewExplanation"
    | "permissionReviewStartedAtUnixMs"
    | "approvalMode"
  >;
  busy: boolean;
  responsePhase: UiResponsePhase;
  respond: (payload: UiResponsePayload) => void;
};

/** Whole seconds since the Host began the review, by the wall clock now. */
export function reviewElapsedSeconds(startedAtUnixMs: string, now: number) {
  return Math.max(0, Math.floor((now - Number(startedAtUnixMs)) / 1000));
}

/**
 * The review under way, with the seconds it has run. The seconds tick for
 * the eye only: a screen reader hears the review start, not every second.
 */
function ReviewingStatus({
  startedAtUnixMs,
}: {
  startedAtUnixMs: string | null;
}) {
  const { t } = useI18n();
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => {
    if (startedAtUnixMs === null) return;
    setNow(Date.now());
    const timer = setInterval(() => setNow(Date.now()), 1000);
    return () => clearInterval(timer);
  }, [startedAtUnixMs]);
  return (
    <p className="approval-reviewing" role="status" aria-live="polite">
      <span className="sr-only">{t("approval.reviewing_status")}</span>
      <span aria-hidden="true">
        {startedAtUnixMs === null
          ? t("approval.reviewing_status")
          : t("approval.reviewing", {
              seconds: reviewElapsedSeconds(startedAtUnixMs, now),
            })}
      </span>
    </p>
  );
}

// Shown while the reviewer holds the request too: a person may decide first.
export function ApprovalPanel({
  pending,
  task,
  busy,
  responsePhase,
  respond,
}: ApprovalPanelProps) {
  const { t, locale } = useI18n();
  const [expandedRequest, setExpandedRequest] = useState<string | null>(null);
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
  const sessionChoiceAvailable =
    choices.has("allow_session") || choices.has("deny_session");
  const fileCandidate =
    pending.candidate?.scope === "file_target" ? pending.candidate : null;
  const allowSessionLabel =
    remember?.kind === "domain"
      ? t("approval.allow_session_host", { host: remember.host })
      : t(
          remember?.kind === "sensitive_read"
            ? "approval.allow_session_place"
            : fileCandidate
              ? "approval.allow_session_file"
              : "approval.allow_session",
        );
  const denySessionLabel =
    remember?.kind === "domain"
      ? t("approval.deny_session_host", { host: remember.host })
      : t(
          remember?.kind === "sensitive_read"
            ? "approval.deny_session_place"
            : fileCandidate
              ? "approval.deny_session_file"
              : "approval.deny_session",
        );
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
  const command =
    presentation?.kind === "command" ? presentation.command : null;
  const description =
    presentation?.kind === "command" ? presentation.description : null;
  const target =
    presentation && presentation.kind !== "command"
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
  const handoffCause =
    !pending.previousPolicy &&
    task.approvalMode === "auto_review" &&
    task.permissionReviewState === "needs_user" &&
    explanation?.cause !== "reviewer_concern"
      ? (explanation?.cause ?? "unavailable")
      : null;
  const showArguments = !presentation && !isCommand;
  const operation = command || (showArguments ? pending.args : null);
  const preview = operation === null ? null : requestPreview(operation);
  const partialPreview = preview !== operation;
  const detailsOpen = expandedRequest === pending.requestId;
  const detailsId = `ui-request-${pending.requestId}-details`;

  const hasExplanation = Boolean(
    pending.previousPolicy ||
    note ||
    shownTarget ||
    description?.trim() ||
    concern ||
    handoffCause ||
    preview ||
    sessionChoiceAvailable,
  );
  const primaryChoice = choices.has("allow_session")
    ? "allow_session"
    : choices.has("allow_once")
      ? "allow_once"
      : null;
  const labels: Record<PermissionChoice, string> = {
    allow_once: t("approval.allow_once"),
    allow_session: allowSessionLabel,
    deny_once: t("approval.deny"),
    deny_session: denySessionLabel,
  };
  const [layout, setLayout] = useState<ApprovalLayout>(
    hasExplanation ? "horizontal" : "compact",
  );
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
        hasExplanation,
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
  }, [
    hasExplanation,
    optionKey,
    pending.requestId,
    task.permissionReviewState,
  ]);

  const order: PermissionChoice[] =
    layout === "compact"
      ? ["allow_once", "deny_once", "deny_session", "allow_session"]
      : ["allow_session", "allow_once", "deny_once", "deny_session"];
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
          "--approval-action-count": orderedChoices.length,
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
            : presentation
              ? t(`approval.action.${presentation.kind}`, {
                  target: targetName ?? "",
                })
              : t("approval.allow_tool", { tool: pending.tool })
        }
        status={status}
      >
        {task.permissionReviewState === "reviewing" && (
          <ReviewingStatus
            // Older test objects may lack it; the Host always sends it.
            startedAtUnixMs={task.permissionReviewStartedAtUnixMs ?? null}
          />
        )}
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
        {preview !== null && (
          <div className="approval-operation">
            <CodeBlock
              className="approval-operation-preview"
              aria-label={t(
                command ? "approval.command" : "approval.arguments",
              )}
              value={preview}
            />
            {partialPreview && (
              <p className="approval-preview-note">
                {t("approval.partial_preview")}
              </p>
            )}
          </div>
        )}
        {sessionChoiceAvailable && (
          <div className="approval-session-scope">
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
              {remember === null && !fileCandidate && partialPreview && (
                <> {t("approval.scope_full_request")}</>
              )}
            </p>
            {remember?.kind === "sensitive_read" &&
              remember.target !== null &&
              remember.target !== shownTarget && <p>{remember.target}</p>}
            {remember === null &&
              fileCandidate &&
              fileCandidate.target !== shownTarget && (
                <p>{fileCandidate.target}</p>
              )}
            <p>{t("approval.session_expiry")}</p>
          </div>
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
              onClick={() => respondPermission(choice)}
            >
              <span className="approval-choice-label">{labels[choice]}</span>
            </Button>
          ))}
        </div>
        <div className="approval-information">
          <button
            type="button"
            className="approval-details-toggle"
            aria-expanded={detailsOpen}
            aria-controls={detailsId}
            onClick={() =>
              setExpandedRequest(detailsOpen ? null : pending.requestId)
            }
          >
            {t(detailsOpen ? "approval.hide_request" : "approval.full_request")}
            <Icon name="chevron" aria-hidden="true" />
          </button>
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
                {task.approvalMode === "manual"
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
            {command && partialPreview && (
              <CodeBlock aria-label={t("approval.command")} value={command} />
            )}
            {(!showArguments || partialPreview) && (
              <CodeBlock
                aria-label={t("approval.arguments")}
                value={pending.args}
              />
            )}
            <p>{t("approval.scope_once")}</p>
            {diagnostic && (
              <aside className="approval-diagnostic" role="note">
                <strong>{t("approval.why_again")}</strong>
                <span>{t(`approval.reason_${diagnostic.reason}`)}</span>
                {diagnostic.restoreRulesInvalidated && (
                  <span>{t("approval.restore_rules_invalidated")}</span>
                )}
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
