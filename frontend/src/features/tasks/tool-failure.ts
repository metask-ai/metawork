import type { ProcessToolKind, ToolView } from "../../contracts/contracts.ts";
import type { MessageId } from "../../i18n/context.ts";
import {
  mediaCall,
  mediaCallFailure,
  mediaKinds,
  mediaToolKinds,
} from "./media-calls.ts";

/**
 * What a failed step's row says after its verb: a sentence a person can
 * read, or the first line of a plain-text error. Never a result's JSON: that
 * stays in the step's details, where it can still be examined.
 */
export type ToolFailure =
  | { message: MessageId; values?: Record<string, string | number> }
  | { text: string }
  | null;

/** Whether the step was stopped with its turn, which is no failure. */
export function stoppedStep(failure: ToolFailure): boolean {
  return (
    failure !== null &&
    "message" in failure &&
    (failure.message === "media.stopped" ||
      failure.message === "process.failure.stopped")
  );
}

/** ViewImage's statuses a person can act on; any other is a plain failure. */
const viewImageStatuses = [
  "size_limit",
  "unsupported_format",
  "missing",
  "path_denied",
  "vision_unavailable",
] as const;

/**
 * A result the Host wrote as JSON, with the status it names if any; null
 * when it only looks like JSON (cut short, say). Undefined for plain text.
 */
function structured(source: string): { status: unknown } | null | undefined {
  if (!source.startsWith("{") && !source.startsWith("[")) return undefined;
  try {
    const value: unknown = JSON.parse(source);
    return value && typeof value === "object" && !Array.isArray(value)
      ? { status: (value as Record<string, unknown>).status }
      : { status: undefined };
  } catch {
    // An object that does not parse is still JSON to a reader; a line in
    // brackets is a plain message.
    return source.startsWith("{") ? null : undefined;
  }
}

function statusFailure(kind: ProcessToolKind, status: unknown): MessageId {
  if (status === "cancelled") return "process.failure.stopped";
  if (kind === "view_image") {
    const known = viewImageStatuses.find((value) => value === status);
    return known
      ? `process.failure.view_image.${known}`
      : "process.failure.view_image.failed";
  }
  return "process.failure.failed";
}

/**
 * A refusal the Host already put into the step's own summary line
 * (ManageScheduledTasks, ManageMemory): saying it twice adds nothing.
 */
function summarized(tool: ToolView) {
  const presentation = tool.presentation;
  if (
    presentation?.kind !== "scheduled_tasks" &&
    presentation?.kind !== "memory"
  )
    return false;
  const status = presentation.result?.status;
  return status === "refused" || status === "invalid";
}

export function toolFailure(
  tool: ToolView,
  kind: ProcessToolKind,
): ToolFailure {
  if (tool.state !== "failed") return null;
  const media = mediaKinds.find((entry) => mediaToolKinds[entry] === kind);
  if (media) return { message: mediaCallFailure(mediaCall(tool), media) };
  if (summarized(tool)) return null;
  const result = tool.bash?.result;
  const source =
    result?.stderr.trim() || tool.errorDetail?.trim() || tool.content.trim();
  if (!source)
    return result
      ? { message: "process.exit", values: { code: result.exitCode } }
      : null;
  const json = structured(source);
  if (json === undefined) return { text: source.split(/\r?\n/, 1)[0]! };
  return { message: statusFailure(kind, json?.status) };
}
