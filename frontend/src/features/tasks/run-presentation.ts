import type {
  RunActivity,
  RunModelError,
  RunPhase,
  RunView,
} from "../../contracts/contracts.ts";
import { translate, type Locale } from "../../i18n/runtime.ts";
import { formatDateTime, formatInteger } from "../../i18n/formatters.ts";

const nonTerminalPhases = new Set<RunPhase>([
  "queued",
  "running",
  "waiting_ui",
  "stopping",
]);

export type RunPresentation = {
  active: boolean;
  activity: RunActivity | null;
  responseVisible: boolean;
  showTerminalNotice: boolean;
};

const alwaysCollapsedModelErrorCategories: ReadonlySet<
  RunModelError["category"]
> = new Set(["connection", "stream_interrupted"]);

export type ModelErrorDetailFieldKey =
  "message" | "code" | "httpStatus" | "requestId" | "attempts";

export type ModelErrorDetailField = {
  key: ModelErrorDetailFieldKey;
  value: string;
};

export type ModelErrorCollapseSource = Pick<
  RunModelError,
  "category" | "httpStatus" | "code" | "type"
>;

export type ModelErrorDetailSource = Pick<
  RunModelError,
  "message" | "hostRedacted" | "code" | "httpStatus" | "requestId" | "attempts"
>;

export function modelErrorTextVisible(
  value: string | null | undefined,
  hostRedacted: boolean,
): boolean {
  const trimmed = value?.trim() ?? "";
  if (trimmed === "") return false;
  return !(hostRedacted && /^[*?\s]+$/.test(trimmed));
}

/** Host-cleaned model error text is shown unless it is empty or fully masked. */
export function modelErrorMessageVisible(
  modelError: Pick<RunModelError, "message" | "hostRedacted">,
): boolean {
  return modelErrorTextVisible(modelError.message, modelError.hostRedacted);
}

/**
 * Core-authored transport/network failures keep technical details behind a
 * collapsed disclosure; business errors and provider-authored explanations
 * (including HTTP 408/504 and in-stream provider timeout errors) stay directly
 * visible.
 */
export function modelErrorDetailsCollapsed(
  modelError: ModelErrorCollapseSource,
  reason: string | null = null,
): boolean {
  if (reason !== null) return false;
  if (alwaysCollapsedModelErrorCategories.has(modelError.category)) {
    return true;
  }
  if (modelError.category !== "timeout") {
    return false;
  }
  const hasProviderHttpError =
    typeof modelError.httpStatus === "number" &&
    Number.isFinite(modelError.httpStatus) &&
    modelError.httpStatus >= 400;
  const hasProviderCode =
    typeof modelError.code === "string" && modelError.code.trim() !== "";
  const hasProviderType =
    typeof modelError.type === "string" && modelError.type.trim() !== "";
  return !(hasProviderHttpError || hasProviderCode || hasProviderType);
}

export function modelErrorDetailFields(
  modelError: ModelErrorDetailSource,
): ModelErrorDetailField[] {
  const fields: ModelErrorDetailField[] = [];
  if (modelErrorMessageVisible(modelError)) {
    fields.push({ key: "message", value: modelError.message });
  }
  if (modelErrorTextVisible(modelError.code, modelError.hostRedacted)) {
    fields.push({ key: "code", value: modelError.code!.trim() });
  }
  if (
    typeof modelError.httpStatus === "number" &&
    Number.isFinite(modelError.httpStatus)
  ) {
    fields.push({ key: "httpStatus", value: String(modelError.httpStatus) });
  }
  if (modelErrorTextVisible(modelError.requestId, modelError.hostRedacted)) {
    fields.push({ key: "requestId", value: modelError.requestId!.trim() });
  }
  if (fields.length === 0) return [];
  const attempts = modelError.attempts?.trim() ?? "";
  if (attempts !== "" && attempts !== "0") {
    fields.push({ key: "attempts", value: attempts });
  }
  return fields;
}

export function formatModelErrorDetailsText(
  fields: readonly ModelErrorDetailField[],
  labels: Record<ModelErrorDetailFieldKey, string>,
): string {
  return fields
    .map((field) => `${labels[field.key]}: ${field.value}`)
    .join("\n");
}

/** A display estimate since a Host sample, never a liveness observation. */
export function runElapsedSeconds(
  elapsedMs: string,
  receivedAt: number,
  now: number,
): bigint {
  return (
    (BigInt(elapsedMs) + BigInt(Math.floor(Math.max(0, now - receivedAt)))) /
    1000n
  );
}

export function formatElapsedDuration(locale: Locale, seconds: bigint): string {
  return `${formatInteger(locale, seconds / 60n)}:${String(seconds % 60n).padStart(2, "0")}`;
}

export type RunTimestamp = {
  absolute: string;
  dateTime: string;
  relative: string;
};

export function formatRunTimestamp(
  locale: Locale,
  unixMs: string | null,
  nowUnixMs: number,
): RunTimestamp | null {
  if (unixMs === null) return null;
  const timestamp = Number(unixMs);
  if (!Number.isFinite(timestamp) || timestamp <= 0) return null;
  const date = new Date(timestamp);
  if (Number.isNaN(date.getTime())) return null;
  const formatterLocale = locale === "pseudo" ? "en-US" : locale;
  const delta = timestamp - nowUnixMs;
  const absoluteDelta = Math.abs(delta);
  let unit: Intl.RelativeTimeFormatUnit = "second";
  let divisor = 1;
  if (absoluteDelta >= 365 * 24 * 60 * 60 * 1000) {
    unit = "year";
    divisor = 365 * 24 * 60 * 60 * 1000;
  } else if (absoluteDelta >= 30 * 24 * 60 * 60 * 1000) {
    unit = "month";
    divisor = 30 * 24 * 60 * 60 * 1000;
  } else if (absoluteDelta >= 24 * 60 * 60 * 1000) {
    unit = "day";
    divisor = 24 * 60 * 60 * 1000;
  } else if (absoluteDelta >= 60 * 60 * 1000) {
    unit = "hour";
    divisor = 60 * 60 * 1000;
  } else if (absoluteDelta >= 60 * 1000) {
    unit = "minute";
    divisor = 60 * 1000;
  }
  const relativeValue =
    unit === "second"
      ? 0
      : delta < 0
        ? Math.ceil(delta / divisor)
        : Math.floor(delta / divisor);
  return {
    absolute: formatDateTime(locale, date),
    dateTime: date.toISOString(),
    relative:
      absoluteDelta < 60 * 1000
        ? translate(locale, "time.just_now")
        : new Intl.RelativeTimeFormat(formatterLocale, {
            numeric: "auto",
            style: "long",
          }).format(relativeValue, unit),
  };
}

export const formatRunFinishedTime = formatRunTimestamp;

function fallbackActivity(phase: RunPhase): RunActivity | null {
  switch (phase) {
    case "queued":
      return { kind: "queued" };
    case "running":
      return { kind: "waiting_model" };
    case "waiting_ui":
      return { kind: "waiting_user" };
    case "stopping":
      return { kind: "stopping" };
    case "completed":
    case "stopped":
    case "cancelled":
    case "interrupted":
    case "failed":
      return null;
  }
}

export function deriveRunPresentation(run: RunView): RunPresentation {
  const active = nonTerminalPhases.has(run.phase);
  const activity = active
    ? (run.activity ?? fallbackActivity(run.phase))
    : null;
  const responseVisible = run.output.response.length > 0;
  // A video or audio shown where it happened is a reply in itself.
  const played = run.outputs.some(
    (output) =>
      (output.kind === "video" || output.kind === "audio") &&
      output.anchor !== null &&
      !output.redacted,
  );

  return {
    active,
    activity,
    responseVisible,
    showTerminalNotice:
      run.terminal !== null &&
      (run.terminal.recordingIncomplete ||
        run.output.responseKind === "partial" ||
        run.terminal.outcome !== "completed" ||
        (!responseVisible && !played)),
  };
}
