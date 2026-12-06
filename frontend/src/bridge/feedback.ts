import type { RunView, TaskView } from "./contracts.ts";
import {
  arrayValue,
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
  /** Attach the session export the Host staged under `key`. */
  session?: boolean;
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

export type FeedbackDescription = { crashBytes: string | null };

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
  const item = object(value, "$", ["crashBytes"]);
  return {
    crashBytes:
      item.crashBytes === null
        ? null
        : u64WireInteger(item.crashBytes, "$.crashBytes"),
  };
}

/** The files AgentCore writes of a saved session. */
export const feedbackSessionFiles = [
  "transcript.jsonl",
  "meta.json",
  "spans.jsonl",
] as const;

/**
 * What became of exporting a Task's saved session. `none` is a Task that
 * has no saved session, whose transcript is projected instead; `missing` is
 * a saved session that holds nothing yet.
 */
export const feedbackSessionStates = [
  "ready",
  "none",
  "missing",
  "too_large",
  "unavailable",
] as const;

export type FeedbackSessionFile = {
  name: (typeof feedbackSessionFiles)[number];
  bytes: string;
  /** Lines in which AgentCore masked what looked like a secret. */
  maskedLines: string;
};

export type FeedbackSession = {
  requestId: string;
  state: (typeof feedbackSessionStates)[number];
  files: FeedbackSessionFile[];
};

export function decodeFeedbackSession(value: unknown): FeedbackSession {
  const item = object(value, "$", ["requestId", "state", "files"]);
  const state = enumValue(item.state, "$.state", feedbackSessionStates);
  const files = arrayValue(item.files, "$.files", (entry, path) => {
    const file = object(entry, path, ["name", "bytes", "maskedLines"]);
    return {
      name: enumValue(file.name, `${path}.name`, feedbackSessionFiles),
      bytes: u64WireInteger(file.bytes, `${path}.bytes`),
      maskedLines: u64WireInteger(file.maskedLines, `${path}.maskedLines`),
    };
  });
  if ((state === "ready") !== files.length > 0)
    fail("$.files", "only a ready session names its files");
  if (new Set(files.map((file) => file.name)).size !== files.length)
    fail("$.files", "duplicate session file");
  return {
    requestId: stringValue(item.requestId, "$.requestId"),
    state,
    files,
  };
}

/** The start of one staged session file, as it will be uploaded. */
export type FeedbackSessionPreview = { text: string; truncated: boolean };

export function decodeFeedbackSessionPreview(
  value: unknown,
): FeedbackSessionPreview {
  const item = object(value, "$", ["text", "truncated"]);
  return {
    text: stringValue(item.text, "$.text"),
    truncated: booleanValue(item.truncated, "$.truncated"),
  };
}

/** A report id as the service issues it. */
export const feedbackReportIdPattern = /^FB-[A-Z0-9-]{1,61}$/;

/**
 * What became of reproducing a report. `no_token` is a launch that was given
 * no admin token; `no_session` is a report that attached no session;
 * `invalid` is a report whose attachment is not a session.
 */
export const feedbackReproductionStates = [
  "imported",
  "no_token",
  "workspace_unavailable",
  "token_refused",
  "not_found",
  "no_session",
  "invalid",
  "too_large",
  "unavailable",
] as const;

export type FeedbackOriginFact = { name: string; value: string };

/** What the reproduced report says of where it came from. */
export type FeedbackOrigin = {
  reportId: string;
  kind: FeedbackKind;
  createdAt: string;
  version: string;
  model: string | null;
  client: FeedbackOriginFact[];
  diagnostics: FeedbackOriginFact[];
};

export type FeedbackReproduction =
  | {
      requestId: string;
      state: "imported";
      /** The saved session AgentCore made of the report's session. */
      sessionId: string;
      messageCount: string;
      report: FeedbackOrigin;
    }
  | {
      requestId: string;
      state: Exclude<(typeof feedbackReproductionStates)[number], "imported">;
      sessionId: null;
      messageCount: null;
      report: null;
    };

function decodeFacts(value: unknown, path: string) {
  return arrayValue(value, path, (entry, at) => {
    const fact = object(entry, at, ["name", "value"]);
    return {
      name: stringValue(fact.name, `${at}.name`),
      value: stringValue(fact.value, `${at}.value`),
    };
  });
}

export function decodeFeedbackReproduction(
  value: unknown,
): FeedbackReproduction {
  const item = object(value, "$", [
    "requestId",
    "state",
    "sessionId",
    "messageCount",
    "report",
  ]);
  const requestId = stringValue(item.requestId, "$.requestId");
  const state = enumValue(item.state, "$.state", feedbackReproductionStates);
  if (state !== "imported") {
    if (
      item.sessionId !== null ||
      item.messageCount !== null ||
      item.report !== null
    )
      fail("$.state", "only an imported report names a session");
    return {
      requestId,
      state,
      sessionId: null,
      messageCount: null,
      report: null,
    };
  }
  const sessionId = stringValue(item.sessionId, "$.sessionId");
  if (!/^[0-9a-f]{24}$/.test(sessionId))
    fail("$.sessionId", "unexpected session id");
  const report = object(item.report, "$.report", [
    "reportId",
    "kind",
    "createdAt",
    "version",
    "model",
    "client",
    "diagnostics",
  ]);
  const reportId = stringValue(report.reportId, "$.report.reportId");
  if (!feedbackReportIdPattern.test(reportId))
    fail("$.report.reportId", "unexpected report id");
  return {
    requestId,
    state,
    sessionId,
    messageCount: u64WireInteger(item.messageCount, "$.messageCount"),
    report: {
      reportId,
      kind: enumValue(report.kind, "$.report.kind", feedbackKinds),
      createdAt: stringValue(report.createdAt, "$.report.createdAt"),
      version: stringValue(report.version, "$.report.version"),
      model:
        report.model === null
          ? null
          : stringValue(report.model, "$.report.model"),
      client: decodeFacts(report.client, "$.report.client"),
      diagnostics: decodeFacts(report.diagnostics, "$.report.diagnostics"),
    },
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
