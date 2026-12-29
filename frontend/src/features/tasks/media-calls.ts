import type {
  LeftMediaCounts,
  OutputView,
  ProcessToolKind,
  ToolView,
} from "../../contracts/contracts.ts";
import type { MessageId } from "../../i18n/context.ts";

export type MediaKind = "image" | "video" | "audio";
export const mediaKinds: readonly MediaKind[] = ["image", "video", "audio"];

const toolNames: Record<MediaKind, string> = {
  image: "GenerateImage",
  video: "GenerateVideo",
  audio: "GenerateAudio",
};
export const mediaToolKinds: Record<MediaKind, ProcessToolKind> = {
  image: "generate_image",
  video: "generate_video",
  audio: "generate_audio",
};

/** The reasons a generation's result can name that a person can act on. */
const knownReasons = [
  "insufficient_balance",
  "quota_exhausted",
  "content_rejected",
  "timeout",
  "previous_outcome_unknown",
  "shared_sessions_unlocated",
] as const;
type MediaFailureReason = (typeof knownReasons)[number];

/** One call of a tool that generates media, as its Tool record says. */
export type MediaCall = {
  /** When the call started, in the Task's presentation order. */
  order: string;
  state: "generating" | "saved" | "failed" | "stopped";
  /** The files its result referenced: a saved one shows in its place. */
  files: readonly { id: string; path: string }[];
  /** Only for a failed call whose result names a known reason. */
  reason: MediaFailureReason | null;
};

/** The Tool records of one kind of generation, by the record's tool name. */
export function isMediaCall(tool: ToolView, kind: MediaKind): boolean {
  return tool.name === toolNames[kind];
}

function resultFields(content: string): Record<string, unknown> {
  try {
    const value: unknown = JSON.parse(content);
    return value && typeof value === "object" && !Array.isArray(value)
      ? (value as Record<string, unknown>)
      : {};
  } catch {
    // A redacted or truncated result names nothing.
    return {};
  }
}

export function mediaCall(tool: ToolView): MediaCall {
  const files = tool.fileRefs
    .map(({ id, displayPath }) => ({ id, path: displayPath }))
    .filter(({ path }) => path);
  if (tool.state === "running")
    return { order: tool.order, state: "generating", files, reason: null };
  // A failed call's record wraps what the tool answered; the Host unwraps it.
  const result = resultFields(tool.errorDetail ?? tool.content);
  // The Host names why an outcome is unknown, unless the turn was stopped.
  if (
    result.status === "cancelled" ||
    (result.status === "outcome_unknown" && result.reason === undefined)
  )
    return { order: tool.order, state: "stopped", files, reason: null };
  if (tool.state === "completed" && !tool.isError)
    return { order: tool.order, state: "saved", files, reason: null };
  const reason = knownReasons.find((known) => known === result.reason) ?? null;
  return { order: tool.order, state: "failed", files, reason };
}

/**
 * What a failed or stopped call says, in its tile and on its process row:
 * the reason its result names, or the plain failure when it names none or
 * one this version does not know.
 */
export function mediaCallFailure(call: MediaCall, kind: MediaKind): MessageId {
  if (call.state === "stopped") return "media.stopped";
  // What was not repeated is named: each kind is held back on its own.
  if (call.reason === "previous_outcome_unknown" && kind === "audio")
    return "media.reason.previous_audio_unknown";
  return call.reason ? `media.reason.${call.reason}` : "media.failed";
}

/**
 * A file the turn ended without: the gateway still makes it and it joins the
 * turn once it is done, or it will not come.
 */
export type LeftMedia = {
  state: "making" | "lost" | "waitingForWorkspace" | "savedWaitingForWorkspace";
};
export type MediaStatus = MediaCall | LeftMedia;

export function isLeftMedia(call: MediaStatus): call is LeftMedia {
  return (
    call.state === "making" ||
    call.state === "lost" ||
    call.state === "waitingForWorkspace" ||
    call.state === "savedWaitingForWorkspace"
  );
}

export type MediaTile =
  { key: string; output: OutputView } | { key: string; call: MediaStatus };

const leftStates = [
  "making",
  "waitingForWorkspace",
  "savedWaitingForWorkspace",
  "lost",
] as const;
export function leftMedia(counts: LeftMediaCounts | undefined): MediaTile[] {
  return leftStates.flatMap((state) =>
    Array.from({ length: counts?.[state] ?? 0 }, (_, index) => ({
      key: `${state}:${index}`,
      call: { state },
    })),
  );
}

function compareOrder(left: string | null, right: string | null) {
  if (left === right) return 0;
  if (left === null) return 1;
  if (right === null) return -1;
  const a = BigInt(left);
  const b = BigInt(right);
  return a < b ? -1 : a > b ? 1 : 0;
}

/**
 * The tiles of one kind in one turn. Every generation holds its tile from
 * the moment it starts, in the order the calls started, and its file takes
 * that tile once saved. A file no generation made (presented, or written by
 * a script) joins where the Host placed it. Once the turn ended only files
 * remain: a call that failed, stopped or never finished leaves no tile.
 * Without the calls (not read yet, or unreadable) files read where the Host
 * placed them.
 */
export function mediaTiles(
  outputs: readonly OutputView[],
  calls: readonly MediaCall[] | null,
  terminal: boolean,
): MediaTile[] {
  const shown = outputs.filter((output) => !output.redacted);
  const byId = new Map(shown.map((output) => [output.id, output]));
  const byPath = new Map(shown.map((output) => [output.displayPath, output]));
  // A saved file and its output have one identity, which holds when the file
  // is renamed. Older history has only the path in common.
  const outputOf = (call: MediaCall) =>
    call.files
      .map(({ id, path }) => byId.get(id) ?? byPath.get(path))
      .find((found) => found !== undefined);
  // A path saved again keeps one record: it shows where it was saved last.
  const savedBy = new Map<string, string>();
  const ordered = [...(calls ?? [])].sort((a, b) =>
    compareOrder(a.order, b.order),
  );
  for (const call of ordered) {
    if (call.state !== "saved") continue;
    const output = outputOf(call);
    if (output) savedBy.set(output.id, call.order);
  }
  const placed: { order: string | null; tile: MediaTile }[] = [];
  for (const call of ordered) {
    const key = `call:${call.order}`;
    if (call.state === "saved") {
      const output = outputOf(call);
      if (output) {
        if (savedBy.get(output.id) === call.order)
          placed.push({ order: call.order, tile: { key, output } });
        continue;
      }
      // Saved, and its file not registered yet: it is still on its way.
      if (!terminal)
        placed.push({
          order: call.order,
          tile: { key, call: { ...call, state: "generating" } },
        });
      continue;
    }
    if (!terminal) placed.push({ order: call.order, tile: { key, call } });
  }
  for (const output of outputs) {
    if (output.redacted || savedBy.has(output.id)) continue;
    placed.push({
      order: output.anchor?.presentationOrder ?? null,
      tile: { key: `output:${output.id}`, output },
    });
  }
  return placed
    .map((entry, index) => ({ ...entry, index }))
    .sort((a, b) => compareOrder(a.order, b.order) || a.index - b.index)
    .map(({ tile }) => tile);
}
