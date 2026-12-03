import type { RunView, TaskView } from "./contracts.ts";
import {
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
  /** The session the user chose to attach; the Host adds the checkpoint. */
  session?: { taskId: string; transcript: string };
  crash?: boolean;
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
  crashBytes: string | null;
  checkpointBytes: string | null;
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
  const item = object(value, "$", ["crashBytes", "checkpointBytes"]);
  const bytes = (field: unknown, path: string) =>
    field === null ? null : String(u64WireInteger(field, path));
  return {
    crashBytes: bytes(item.crashBytes, "$.crashBytes"),
    checkpointBytes: bytes(item.checkpointBytes, "$.checkpointBytes"),
  };
}

/** One identity per report: a retry of the same report sends it again. */
export function newFeedbackKey() {
  return crypto.randomUUID();
}

/** What the user asked to report, and the Task whose session may go along. */
export type FeedbackRequest = {
  kind: FeedbackKind;
  diagnostics?: FeedbackDiagnostics;
  model?: string;
  task?: TaskView;
  crash?: boolean;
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
