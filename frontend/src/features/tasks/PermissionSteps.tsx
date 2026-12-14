import { useId, useState } from "react";
import { Icon } from "../../components/ui/Icon.tsx";
import type {
  PermissionReview,
  PermissionReviewCause,
} from "../../contracts/contracts.ts";
import { useI18n } from "../../i18n/context.ts";
import type { DeniedOperation, HandledOperation } from "./assistant-output.ts";

/** Review failures: the review made no judgment, which is no verdict. */
const failureCauses = new Set<PermissionReviewCause>([
  "unavailable",
  "context_incomplete",
  "timeout",
  "call_failed",
  "invalid_response",
  "capacity",
]);

function numberLocale(locale: string) {
  return locale === "pseudo" ? "en-US" : locale;
}

/** Seconds a review took: tenths under ten seconds, whole ones after. */
export function reviewSeconds(locale: string, durationMs: string) {
  const milliseconds = Number(durationMs);
  return new Intl.NumberFormat(numberLocale(locale), {
    maximumFractionDigits: milliseconds < 10_000 ? 1 : 0,
  }).format(milliseconds / 1000);
}

/** Every token the reviewer's model reported, in short form. */
export function reviewTokens(
  locale: string,
  usage: NonNullable<PermissionReview["usage"]>,
) {
  const total =
    BigInt(usage.input) +
    BigInt(usage.output) +
    BigInt(usage.cacheRead) +
    BigInt(usage.cacheCreation);
  return new Intl.NumberFormat(numberLocale(locale), {
    notation: "compact",
    maximumFractionDigits: 1,
  }).format(Number(total));
}

/**
 * What the review said about a step, as its record keeps it: the reviewer's
 * reason for its decision, its concern when it handed the step over, a
 * failure that made no judgment, or a person deciding first. Then how long
 * it took and what it used, when it ran at all.
 */
function ReviewLines({
  review,
  reviewReason,
  answeredBy,
}: {
  review: PermissionReview | null;
  reviewReason: string | null;
  answeredBy: DeniedOperation["answeredBy"];
}) {
  const { t, locale } = useI18n();
  // A record kept before reviews were audited has the reviewer's reason only.
  if (review === null)
    return answeredBy === "reviewer" && reviewReason ? (
      <span className="permission-step-review">
        {t("approval.review.reason", { reason: reviewReason })}
      </span>
    ) : null;
  if (review.outcome === "not_started") return null;
  const lines: string[] = [];
  if (review.outcome === "allow_once" || review.outcome === "deny") {
    if (review.reason)
      lines.push(t("approval.review.reason", { reason: review.reason }));
  } else if (review.outcome === "needs_user") {
    if (review.cause === "rejection_limit")
      lines.push(t("approval.review.rejection_limit"));
    if (review.reason)
      lines.push(t("approval.review.concern", { reason: review.reason }));
  } else if (review.outcome === "failed") {
    lines.push(
      t(
        `approval.review.failed.${
          review.cause !== null && failureCauses.has(review.cause)
            ? (review.cause as
                | "unavailable"
                | "context_incomplete"
                | "timeout"
                | "call_failed"
                | "invalid_response"
                | "capacity")
            : "unavailable"
        }`,
      ),
    );
  } else if (review.outcome === "superseded" && answeredBy === "user")
    lines.push(t("approval.review.superseded"));
  // Older test objects may lack these; the Host always sends them.
  const durationMs = review.durationMs ?? null;
  const usage = review.usage ?? null;
  if (durationMs !== null)
    lines.push(
      usage === null
        ? t("approval.review.meta_no_cost", {
            seconds: reviewSeconds(locale, durationMs),
          })
        : t("approval.review.meta", {
            seconds: reviewSeconds(locale, durationMs),
            tokens: reviewTokens(locale, usage),
          }),
    );
  return (
    <>
      {lines.map((line, index) => (
        <span key={index} className="permission-step-review">
          {line}
        </span>
      ))}
    </>
  );
}

/** A step that did not run, on its own line, with what its review said. */
export function DeniedStep({
  identity,
  denial,
}: {
  identity: string;
  denial: DeniedOperation;
}) {
  const { t } = useI18n();
  const tool = denial.toolName;
  const headline = denial.unanswered
    ? tool
      ? t("approval.tool_unanswered", { tool })
      : t("approval.operation_unanswered")
    : denial.answeredBy === "reviewer"
      ? tool
        ? t("approval.review.denied", { tool })
        : t("approval.review.denied_operation")
      : denial.answeredBy === "policy"
        ? // Only a hard limit and a remembered denial deny (the decoder holds it).
          denial.policyBasis === "hard_limit"
          ? tool
            ? t("approval.policy.hard_limit", { tool })
            : t("approval.policy.hard_limit_operation")
          : tool
            ? t("approval.policy.denied_grant", { tool })
            : t("approval.policy.denied_grant_operation")
        : tool
          ? t("approval.tool_not_run", { tool })
          : t("approval.operation_not_run");
  return (
    <p
      className="projection-notice permission-step"
      data-reading-id={identity}
      data-answered-by={denial.answeredBy ?? "nobody"}
      role="note"
    >
      <span>{headline}</span>
      <ReviewLines
        review={denial.review}
        reviewReason={denial.reviewReason}
        answeredBy={denial.answeredBy}
      />
    </p>
  );
}

const targetFields = ["command", "file_path", "path", "url", "pattern"];

/**
 * What a handled step acted on, from the arguments the Host kept for it
 * (already scrubbed): a command's first line, or the file, path, address or
 * pattern it named; else those arguments as the Host kept them.
 */
export function handledTarget(detail: string): string {
  try {
    const value: unknown = JSON.parse(detail);
    if (value && typeof value === "object" && !Array.isArray(value))
      for (const field of targetFields) {
        const target = (value as Record<string, unknown>)[field];
        if (typeof target === "string" && target.trim())
          return field === "command"
            ? (target.split(/\r?\n/).find((line) => line.trim()) ?? target)
            : target;
      }
  } catch {
    // Kept arguments cut short do not parse: show them as they are.
  }
  return detail;
}

/** Who let a handled step run. */
function handledBy(
  operation: HandledOperation,
  t: ReturnType<typeof useI18n>["t"],
) {
  if (operation.answeredBy === "reviewer")
    return t("approval.handled.reviewer");
  // Only a remembered allow and a host the user wrote allow.
  if (operation.answeredBy === "policy")
    return t(
      operation.policyBasis === "user_named_host"
        ? "approval.handled.user_named_host"
        : "approval.handled.grant",
    );
  return t(
    operation.state === "allowed_always"
      ? "approval.handled.user_always"
      : "approval.handled.user_once",
  );
}

/**
 * The steps that ran after the reviewer, MetaWork's rules, or a person
 * after review let them through: one line under their process group,
 * opened on request to show each step, who allowed it and what the review
 * said.
 */
export function HandledSteps({
  identity,
  handled,
}: {
  identity: string;
  handled: readonly HandledOperation[];
}) {
  const { t } = useI18n();
  const [open, setOpen] = useState(false);
  const listId = useId();
  return (
    <section
      className="permission-handled"
      data-reading-id={identity}
      aria-label={t("approval.auto_handled", { count: handled.length })}
    >
      <button
        type="button"
        className="permission-handled-toggle focus-ring"
        aria-expanded={open}
        aria-controls={listId}
        onClick={() => setOpen(!open)}
      >
        <Icon name="chevron" aria-hidden="true" />
        {t("approval.auto_handled", { count: handled.length })}
      </button>
      {open && (
        <ul id={listId} className="permission-handled-list">
          {handled.map((operation) => (
            <li key={operation.requestId} className="permission-step">
              <span className="permission-handled-operation">
                {operation.toolName && <strong>{operation.toolName}</strong>}
                {operation.redacted ? (
                  <span>{t("privacy.sensitive_hidden")}</span>
                ) : (
                  operation.detail && (
                    <code dir="auto">
                      {handledTarget(operation.detail)}
                      {operation.detailTruncated && "…"}
                    </code>
                  )
                )}
              </span>
              <span className="permission-step-review">
                {handledBy(operation, t)}
              </span>
              <ReviewLines
                review={operation.review}
                reviewReason={operation.reviewReason}
                answeredBy={operation.answeredBy}
              />
            </li>
          ))}
        </ul>
      )}
    </section>
  );
}
