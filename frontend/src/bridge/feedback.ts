import type { RunView } from "./contracts.ts";
import {
  booleanValue,
  enumValue,
  fail,
  object,
  stringValue,
  u64WireInteger,
} from "./wire-codec.ts";

export const feedbackKinds = ["suggestion", "error", "bug"] as const;
export type FeedbackKind = (typeof feedbackKinds)[number];

/** Closed identifiers and numbers only; never a message or session text. */
export type FeedbackDiagnostics = {
  source: "run" | "connection";
  category?: string;
  code?: string | null;
  httpStatus?: number | null;
  requestId?: string | null;
  attempts?: string | null;
};

export type FeedbackReport = {
  kind: FeedbackKind;
  description: string;
  key: string;
  model?: string;
  diagnostics?: FeedbackDiagnostics;
  /** The redacted conversation the user chose to attach. */
  transcript?: string;
  /** The previous run's crash summary, sent only automatically. */
  crash?: boolean;
  /**
   * Sent by MetaWork on its own under the automatic reporting setting: the
   * Host adds no account and no logs, and it carries nothing the user wrote.
   */
  automatic?: true;
  /** The Task, and Run, the user reported from. */
  taskId?: string;
  runId?: string;
};

export const feedbackStates = [
  "sent",
  "too_large",
  "rate_limited",
  "rejected",
  "unavailable",
  "saved",
  "cancelled",
  "failed",
] as const;
export type FeedbackState = (typeof feedbackStates)[number];

export type FeedbackResult = {
  requestId: string;
  state: FeedbackState;
  reportId: string | null;
};

export type FeedbackDescription = {
  /** The previous run's crash summary, until a report has taken it. */
  crashBytes: string | null;
  /** Whether the logs a report carries include detailed diagnostics. */
  detailLogs: boolean;
  /** Whether this build sends automatic reports; a development build does not. */
  automaticReports: boolean;
};

const reportIdPattern = /^[A-Za-z0-9._:+@/-]{1,64}$/;

export function decodeFeedbackResult(value: unknown): FeedbackResult {
  const item = object(value, "$", ["requestId", "state", "reportId"]);
  const state = enumValue(item.state, "$.state", feedbackStates);
  const reportId =
    item.reportId === null ? null : stringValue(item.reportId, "$.reportId");
  if (reportId !== null && !reportIdPattern.test(reportId))
    fail("$.reportId", "unexpected report id");
  if ((state === "sent") !== (reportId !== null))
    fail("$.reportId", "a sent report names its id and nothing else does");
  return {
    requestId: stringValue(item.requestId, "$.requestId"),
    state,
    reportId,
  };
}

export function decodeFeedbackDescription(value: unknown): FeedbackDescription {
  const item = object(value, "$", [
    "crashBytes",
    "detailLogs",
    "automaticReports",
  ]);
  const crashBytes =
    item.crashBytes === null
      ? null
      : u64WireInteger(item.crashBytes, "$.crashBytes");
  return {
    crashBytes,
    detailLogs: booleanValue(item.detailLogs, "$.detailLogs"),
    automaticReports: booleanValue(item.automaticReports, "$.automaticReports"),
  };
}

/** Bytes per staged part: escaped, the largest still fits one Bridge message. */
export const feedbackStageBytes = 128 * 1024;

/** UTF-8 parts no longer than `limit`, never splitting a character. */
export function utf8Parts(bytes: Uint8Array, limit = feedbackStageBytes) {
  const parts: Uint8Array[] = [];
  let start = 0;
  while (start < bytes.length) {
    let end = Math.min(bytes.length, start + limit);
    while (end < bytes.length && end > start && (bytes[end]! & 0xc0) === 0x80)
      end--;
    parts.push(bytes.subarray(start, end));
    start = end;
  }
  return parts;
}

export function decodeFeedbackStage(value: unknown) {
  const item = object(value, "$", ["stagedBytes"]);
  return u64WireInteger(item.stagedBytes, "$.stagedBytes");
}

/** One identity per report: a retry of the same report sends it again. */
export function newFeedbackKey() {
  return crypto.randomUUID();
}

/**
 * What the user asked to report. `sessions` are the Tasks whose conversation
 * the user may attach, none of them chosen to begin with; `taskId` and
 * `runId` name what the user reported from.
 */
export type FeedbackRequest = {
  kind: FeedbackKind;
  diagnostics?: FeedbackDiagnostics;
  model?: string;
  sessions?: string[];
  taskId?: string;
  runId?: string;
};

export function runDiagnostics(run: RunView): FeedbackDiagnostics | undefined {
  const error = run.terminal?.modelError;
  if (!error) return undefined;
  return {
    source: "run",
    category: error.category,
    code: error.code,
    httpStatus: error.httpStatus,
    requestId: error.requestId,
    attempts: error.attempts,
  };
}
