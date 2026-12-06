import {
  arrayValue,
  booleanValue,
  enumValue,
  fail,
  object,
  positiveWireId,
  stringValue,
  u64WireInteger,
} from "./wire-codec.ts";

/**
 * AgentCore saved sessions as the Host answers for them: the sessions of a
 * project directory, a session imported from another agent, and the messages
 * of a Task's session that no Run of the Task produced.
 */

/** A stretch of a Task's saved session that Product history has no Run for. */
export type TranscriptSegment = {
  /**
   * The Run whose input follows the stretch, which is where it is shown.
   * Null exactly for the stretch that runs to the end of the session.
   */
  beforeRunId: string | null;
  /** Message indexes counted from zero: `[fromIndex, toIndex)`. */
  fromIndex: string;
  /** Null for the end of the session, wherever it is by now. */
  toIndex: string | null;
};

export const savedSessionSources = [
  "claude-code",
  "codex",
  "workbuddy",
  "dsh",
] as const;
export type SavedSessionSource = (typeof savedSessionSources)[number];

const savedSessionFailures = [
  "busy",
  "workspace_unavailable",
  "task_unavailable",
  "not_found",
  "store_unavailable",
  "source_rejected",
  "source_unreadable",
  "unavailable",
  "failed",
] as const;
export type SavedSessionFailure = (typeof savedSessionFailures)[number];

export type SavedSessionEntry = {
  sessionId: string;
  title: string;
  messageCount: number;
  /** Zero when AgentCore reported no time. */
  modifiedAtUnixMs: number;
  /** The Task that already continues the session. */
  taskId: string | null;
};
export type SavedSessionList =
  | { state: "ready"; sessions: SavedSessionEntry[]; truncated: boolean }
  | { state: SavedSessionFailure };
export type SavedSessionImport =
  | { state: "ready"; session: SavedSessionEntry }
  | { state: "cancelled" }
  | { state: SavedSessionFailure };

const transcriptBlockKinds = [
  "text",
  "tool_use",
  "tool_result",
  "image",
] as const;
export type TranscriptBlock = {
  kind: (typeof transcriptBlockKinds)[number];
  /** Text; a tool call's input; a tool result's content. */
  text: string;
  /** The tool a `tool_use` calls. */
  name: string;
  isError: boolean;
  /** `text` was cut by the Host. */
  truncated: boolean;
};
export type TranscriptMessage = {
  index: string;
  role: "user" | "assistant";
  /** The message has more blocks than the Host sent. */
  truncated: boolean;
  blocks: TranscriptBlock[];
};
export type TranscriptPage =
  | {
      state: "ready";
      total: string;
      compactBoundary: string;
      /** Where an earlier page of the same range ends; null at its start. */
      previousBefore: string | null;
      messages: TranscriptMessage[];
    }
  | { state: SavedSessionFailure };

export type SavedSessionRequestKey = { generation: string; requestId: string };

/** Every saved-session answer: who asked, how it went, and what came back. */
function envelope<const S extends readonly string[]>(
  value: unknown,
  key: SavedSessionRequestKey,
  states: S,
) {
  const item = object(value, "$", [
    "generation",
    "requestId",
    "state",
    "result",
  ]);
  if (
    positiveWireId(item.generation, "$.generation") !== key.generation ||
    positiveWireId(item.requestId, "$.requestId") !== key.requestId
  )
    fail("$", "response identity mismatch");
  const state = enumValue(item.state, "$.state", states);
  if ((state === "ready") !== (item.result !== null))
    fail("$.result", "only a ready answer carries a result");
  return { state, result: item.result };
}

function safeCount(value: unknown, path: string) {
  const count = Number(u64WireInteger(value, path));
  if (!Number.isSafeInteger(count)) fail(path, "expected safe integer");
  return count;
}

function decodeSessionId(value: unknown, path: string) {
  const id = stringValue(value, path);
  if (!/^[0-9a-f]{24}$/.test(id)) fail(path, "expected saved session id");
  return id;
}

function decodeEntry(value: unknown, path: string): SavedSessionEntry {
  const item = object(value, path, [
    "sessionId",
    "title",
    "messageCount",
    "modifiedAtUnixMs",
    "taskId",
  ]);
  return {
    sessionId: decodeSessionId(item.sessionId, `${path}.sessionId`),
    title: stringValue(item.title, `${path}.title`),
    messageCount: safeCount(item.messageCount, `${path}.messageCount`),
    modifiedAtUnixMs: safeCount(
      item.modifiedAtUnixMs,
      `${path}.modifiedAtUnixMs`,
    ),
    taskId:
      item.taskId === null
        ? null
        : positiveWireId(item.taskId, `${path}.taskId`),
  };
}

export function decodeSavedSessionList(
  value: unknown,
  key: SavedSessionRequestKey,
): SavedSessionList {
  const { state, result } = envelope(value, key, [
    "ready",
    ...savedSessionFailures,
  ]);
  if (state !== "ready") return { state };
  const item = object(result, "$.result", ["sessions", "truncated"]);
  const sessions = arrayValue(item.sessions, "$.result.sessions", decodeEntry);
  if (
    new Set(sessions.map(({ sessionId }) => sessionId)).size !== sessions.length
  )
    fail("$.result.sessions", "duplicate saved session");
  return {
    state,
    sessions,
    truncated: booleanValue(item.truncated, "$.result.truncated"),
  };
}

export function decodeSavedSessionImport(
  value: unknown,
  key: SavedSessionRequestKey,
): SavedSessionImport {
  const { state, result } = envelope(value, key, [
    "ready",
    "cancelled",
    ...savedSessionFailures,
  ]);
  if (state !== "ready") return { state };
  const item = object(result, "$.result", ["session"]);
  const session = decodeEntry(item.session, "$.result.session");
  // An import always makes a new session, which no Task continues yet.
  if (session.taskId !== null)
    fail("$.result.session.taskId", "an imported session has no Task");
  return { state, session };
}

function decodeBlock(value: unknown, path: string): TranscriptBlock {
  const item = object(value, path, [
    "kind",
    "isError",
    "truncated",
    "name",
    "text",
  ]);
  return {
    kind: enumValue(item.kind, `${path}.kind`, transcriptBlockKinds),
    isError: booleanValue(item.isError, `${path}.isError`),
    truncated: booleanValue(item.truncated, `${path}.truncated`),
    name: stringValue(item.name, `${path}.name`),
    text: stringValue(item.text, `${path}.text`),
  };
}

function decodeMessage(value: unknown, path: string): TranscriptMessage {
  const item = object(value, path, ["index", "role", "truncated", "blocks"]);
  const blocks = arrayValue(item.blocks, `${path}.blocks`, decodeBlock);
  if (blocks.length === 0) fail(`${path}.blocks`, "expected a shown block");
  return {
    index: u64WireInteger(item.index, `${path}.index`),
    role: enumValue(item.role, `${path}.role`, ["user", "assistant"] as const),
    truncated: booleanValue(item.truncated, `${path}.truncated`),
    blocks,
  };
}

/**
 * `range` is what was asked for: every message has to lie in it, in order,
 * and the cursor for an earlier page has to move back within it.
 */
export function decodeTranscriptPage(
  value: unknown,
  key: SavedSessionRequestKey,
  range: { fromIndex: string; toIndex: string | null; before: string | null },
): TranscriptPage {
  const { state, result } = envelope(value, key, [
    "ready",
    ...savedSessionFailures,
  ]);
  if (state !== "ready") return { state };
  const item = object(result, "$.result", [
    "total",
    "compactBoundary",
    "previousBefore",
    "messages",
  ]);
  const messages = arrayValue(
    item.messages,
    "$.result.messages",
    decodeMessage,
  );
  const from = BigInt(range.fromIndex);
  const ends = [range.toIndex, range.before]
    .filter((end) => end !== null)
    .map(BigInt);
  let previous = from - 1n;
  for (const message of messages) {
    const index = BigInt(message.index);
    if (index <= previous || ends.some((end) => index >= end))
      fail("$.result.messages", "message outside the requested range");
    previous = index;
  }
  const previousBefore =
    item.previousBefore === null
      ? null
      : u64WireInteger(item.previousBefore, "$.result.previousBefore");
  if (
    previousBefore !== null &&
    (BigInt(previousBefore) <= from ||
      ends.some((end) => BigInt(previousBefore) >= end) ||
      (messages.length !== 0 &&
        BigInt(previousBefore) > BigInt(messages[0]!.index)))
  )
    fail("$.result.previousBefore", "cursor outside the requested range");
  return {
    state,
    total: u64WireInteger(item.total, "$.result.total"),
    compactBoundary: u64WireInteger(
      item.compactBoundary,
      "$.result.compactBoundary",
    ),
    previousBefore,
    messages,
  };
}

export function decodeTranscriptSegments(
  value: unknown,
  path: string,
): TranscriptSegment[] {
  let cursor = 0n;
  return arrayValue(value, path, (entry, entryPath) => {
    const item = object(entry, entryPath, [
      "beforeRunId",
      "fromIndex",
      "toIndex",
    ]);
    const segment: TranscriptSegment = {
      beforeRunId:
        item.beforeRunId === null
          ? null
          : positiveWireId(item.beforeRunId, `${entryPath}.beforeRunId`),
      fromIndex: u64WireInteger(item.fromIndex, `${entryPath}.fromIndex`),
      toIndex:
        item.toIndex === null
          ? null
          : u64WireInteger(item.toIndex, `${entryPath}.toIndex`),
    };
    // A bounded stretch ends at a Run's input; the open one ends nowhere yet.
    if ((segment.beforeRunId === null) !== (segment.toIndex === null))
      fail(entryPath, "a transcript segment ends at a Run or at the end");
    // Segments are disjoint and in Conversation order; only the last is open.
    const from = BigInt(segment.fromIndex);
    if (cursor < 0n || from < cursor)
      fail(entryPath, "transcript segments overlap or are out of order");
    if (segment.toIndex === null) cursor = -1n;
    else {
      const to = BigInt(segment.toIndex);
      if (to <= from) fail(entryPath, "empty transcript segment");
      cursor = to;
    }
    return segment;
  });
}
