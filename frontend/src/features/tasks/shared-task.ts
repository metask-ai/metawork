import type {
  AppSnapshot,
  SharedChangeRefusal,
  SharedCopyView,
  SharedMessage,
  SharedSegment,
  SharedSegments,
  SharedTaskAction,
  TaskSharing,
  TaskSharingRow,
  TaskView,
} from "../../contracts/contracts.ts";
import type { MessageId } from "../../i18n/context.ts";

/** What a banner offers: the Host's own actions, and two of the Task list. */
export type SharedBannerAction = SharedTaskAction | "keep_unshared" | "delete";

/** One line about a shared conversation, and what can be done about it. */
export type SharedBanner = {
  id: MessageId;
  /** A second line. */
  detail?: MessageId;
  tone: "info" | "warning";
  /** Values the line takes besides the application's name. */
  values?: Record<string, string | number>;
  /** How long it has gone on, by the wall clock. */
  sinceMs?: number;
  actions: { action: SharedBannerAction; id: MessageId; disabled?: boolean }[];
  /** Said under "Continue here". */
  takeOverNote?: true;
};

export const sharedProductMessage = {
  metacodes: "shared.product.metacodes",
  metawork: "shared.product.metawork",
  other: "shared.product.other",
} as const satisfies Record<TaskSharing["product"], MessageId>;

const refusals = {
  run: "shared.busy.run",
  compact: "shared.busy.compact",
  awaiting_user: "shared.busy.awaiting_user",
  background_job: "shared.busy.background_job",
  migrating: "shared.busy.migrating",
  host_queue: "shared.refused.host_queue",
  host_busy: "shared.refused.host_busy",
  share_copy_unsaved: "shared.refused.host_busy",
  no_response: "shared.refused.no_response",
  unsupported: "shared.unsupported",
  request_pending: "shared.handing_over",
  syncing: "shared.busy.syncing",
  failed: "shared.refused.failed",
} as const satisfies Record<NonNullable<TaskSharing["refusal"]>, MessageId>;

const roots = {
  unavailable: {
    id: "shared.root.unavailable",
    detail: "shared.root.unavailable_detail",
  },
  moved: { id: "shared.root.moved", detail: "shared.root.moved_detail" },
  emptied: { id: "shared.root.emptied", detail: undefined },
} as const satisfies Record<
  NonNullable<TaskSharing["root"]>,
  { id: MessageId; detail: MessageId | undefined }
>;

/** When it is MetaWork that is not using the folder yet, or this time: trying
 * again would change nothing. */
const folders = {
  confirming: {
    id: "shared.root.confirming",
    detail: "shared.root.confirming_detail",
    tone: "info",
  },
  not_this_run: {
    id: "shared.root.not_this_run",
    detail: "shared.root.not_this_run_detail",
    tone: "warning",
  },
} as const satisfies Record<
  NonNullable<AppSnapshot["sharedFolder"]>,
  { id: MessageId; detail: MessageId; tone: SharedBanner["tone"] }
>;

/** What the banner over a conversation says; null when there is nothing. */
export function sharedBanner(
  sharing: TaskSharing,
  folder?: AppSnapshot["sharedFolder"],
): SharedBanner | null {
  const { state } = sharing;
  const say = (
    id: MessageId,
    actions: SharedBanner["actions"] = [],
    tone: SharedBanner["tone"] = "info",
  ): SharedBanner => ({ id, tone, actions });
  const retry = { action: "retry", id: "shared.retry" } as const;
  if (sharing.takeover === "asking" || sharing.takeover === "requesting")
    return say("shared.requesting", [
      { action: "cancel", id: "common.cancel" },
    ]);
  if (sharing.root === "unavailable" && folder !== undefined)
    return {
      ...folders[folder],
      actions: [],
      values: { folder: sharing.folder ?? "" },
    };
  if (sharing.root !== null)
    return {
      ...say(
        roots[sharing.root].id,
        sharing.root === "moved" ? [] : [retry],
        "warning",
      ),
      ...(roots[sharing.root].detail
        ? { detail: roots[sharing.root].detail }
        : {}),
      values: { folder: sharing.folder ?? "" },
    };
  if (sharing.newerFormat) return say("shared.newer_format", [], "warning");
  switch (state) {
    case "deleted":
      // The Host says so only when it is not the folder that is broken: then
      // the state is another one, and nothing would let go of the copy.
      return say(
        "shared.deleted",
        [
          { action: "keep_unshared", id: "shared.keep_unshared" },
          { action: "delete", id: "shared.delete_too" },
        ],
        "warning",
      );
    case "too_large":
      return sharing.canKeep
        ? say(
            "shared.too_large",
            [{ action: "keep_unshared", id: "shared.keep_unshared" }],
            "warning",
          )
        : say("shared.too_large_no_point", [], "warning");
    case "syncing":
      return say("shared.syncing");
    case "closed":
    case "idle":
    case "busy":
    case "yielding":
      return null;
  }
  if (sharing.checking) return say("shared.checking");
  const takeOver: SharedBanner["actions"] =
    sharing.controls.takeOver === null
      ? []
      : [
          {
            action: "take_over",
            id: "shared.continue_here",
            disabled: !sharing.controls.takeOver,
          },
        ];
  const values = { pid: sharing.pid ?? 0 };
  switch (state) {
    case "handing_over":
      return say("shared.handing_over");
    case "held_unsupported":
      return {
        ...say(
          sharing.previousExecution
            ? "shared.previous_execution"
            : "shared.unsupported",
        ),
        values,
      };
    case "held_idle":
    case "held_busy": {
      if (sharing.takeover === "refused" && sharing.refusal !== null)
        return {
          ...say(refusals[sharing.refusal], takeOver, "warning"),
          values,
        };
      if (state === "held_idle")
        return { ...say("shared.held", takeOver), takeOverNote: true };
      if (sharing.reason === null) return say("shared.busy.syncing", takeOver);
      return {
        ...say(refusals[sharing.reason], takeOver),
        ...(sharing.reason === "run" && sharing.sinceMs !== null
          ? { sinceMs: sharing.sinceMs }
          : {}),
      };
    }
    case "free":
      break;
    default:
      return null;
  }
  if (sharing.notice === "checkpoint_unusable")
    return say(
      "shared.checkpoint_unusable",
      [{ action: "open_from_copy", id: "shared.open_from_copy" }],
      "warning",
    );
  if (sharing.loadFailed || sharing.notice === "load_failed")
    return say("shared.load_failed", [retry], "warning");
  if (sharing.notice === "copy_unwritable")
    return say("shared.copy_unwritable", [], "warning");
  if (sharing.loading) return say("shared.loading");
  switch (sharing.notice) {
    case "now_free":
      return sharing.loaded > 0
        ? {
            ...say("shared.now_free_loaded"),
            values: { count: sharing.loaded },
          }
        : say("shared.now_free");
    case "not_taken_over":
      return say("shared.not_taken_over");
    case "already_free":
      return say("shared.already_free");
    case "lost_race":
      return say("shared.lost_race", [], "warning");
    case "message_returned":
      return say(returnedMessage(sharing), [], "warning");
    case "none":
      return null;
  }
}

/** Why a message came back unsent: MetaCodes wrote, when it did so last. Else
 * only that the conversation is another one now. An edit of MetaWork's own
 * that came to nothing may have made it so. */
function returnedMessage(sharing: TaskSharing): MessageId {
  return sharing.content?.writer === "metacodes"
    ? "shared.message_returned"
    : "shared.message_returned_changed";
}

/** What is said besides the banner until it is dismissed. */
export function sharedNotes(sharing: TaskSharing): MessageId[] {
  return [
    ...(sharing.messageReturned ? [returnedMessage(sharing)] : []),
    ...(sharing.editReturned ? (["shared.edit_returned"] as const) : []),
    ...(sharing.fromCopy ? (["shared.from_copy"] as const) : []),
    ...(sharing.wakeupsEnded > 0 ? (["shared.wakeups_ended"] as const) : []),
  ];
}

const archiveRefusals: Partial<Record<SharedChangeRefusal, MessageId>> = {
  in_use: "shared.archive_refused.in_use",
  handing_over: "shared.archive_refused.handing_over",
  newer_format: "shared.archive_refused.newer_format",
  busy: "shared.archive_refused.busy",
  root_unavailable: "shared.archive_refused.folder",
  root_moved: "shared.archive_refused.folder",
  root_emptied: "shared.archive_refused.folder",
  workspace_missing: "shared.archive_refused.workspace_missing",
};

/** Whether the last deletion of a Task came to nothing. */
export function sharedDeletionRefused(copy: SharedCopyView | undefined) {
  return copy?.refused?.change === "delete";
}

/** Why archiving or restoring a Task came to nothing; null when it did not. */
export function sharedArchiveRefusal(
  copy: SharedCopyView | undefined,
): MessageId | null {
  if (copy?.refused?.change !== "archive") return null;
  return archiveRefusals[copy.refused.why] ?? "shared.archive_refused.failed";
}

/**
 * What the empty input says while a message cannot be sent; else null.
 * `attention`: whether MetaWork is what the user has in front.
 */
export function sharedPlaceholder(
  sharing: TaskSharing,
  attention: boolean,
): MessageId | null {
  if (sharing.controls.send) return null;
  if (sharing.root !== null) return "shared.placeholder.root";
  switch (sharing.state) {
    case "deleted":
      return "shared.placeholder.deleted";
    case "too_large":
      return "shared.placeholder.too_large";
    case "syncing":
      return "shared.placeholder.syncing";
    case "idle":
    case "busy":
      // MetaWork has it, and closes what it had open there.
      return "shared.placeholder.closing";
    case "free":
      // It was let go while MetaWork was about to ask for it.
      if (sharing.takeover === "asking") return "shared.requesting";
      if (sharing.loadFailed) return "shared.placeholder.load_failed";
      // Too long since anybody looked: that says nothing of new messages.
      if (sharing.checking) return "shared.checking";
      if (sharing.loading) return "shared.loading";
      // Nobody has it and everything new is on screen. In front it is being
      // opened then. Behind another application MetaWork looks less often, and
      // every last look is for a while too old to send by: said each time, that
      // would come and go. Nobody types there.
      return attention ? "shared.placeholder.syncing" : null;
    case "unavailable":
      return "shared.checking";
    case "held_unsupported":
      // Refused, and nobody looked yet who has it: maybe nobody.
      return sharing.checking ? "shared.checking" : "shared.placeholder.held";
    default:
      return "shared.placeholder.held";
  }
}

/**
 * Whether a message for the Task `taskId` has to wait, because the Task shown
 * cannot send now: another application has its conversation, or its news is not
 * here yet. Null: its Task is not made yet, and nobody has that conversation.
 */
export function sharedSendHeld(
  taskId: string | null,
  shown: Pick<TaskView, "id" | "sharing"> | null,
): boolean {
  return (
    taskId !== null &&
    shown?.id === taskId &&
    shown.sharing?.controls.send === false
  );
}

/** The mark of a Task's row; null when nothing has to be said. */
export function sharedRowMark(
  row: TaskSharingRow | undefined,
): { mark: "open" | "busy" | "deleted" | "folder"; label: MessageId } | null {
  switch (row?.state) {
    case "held_busy":
      return { mark: "busy", label: "shared.row.running" };
    case "held_idle":
    case "held_unsupported":
    case "handing_over":
    case "requesting":
      return { mark: "open", label: "shared.row.open" };
    case "deleted":
      return { mark: "deleted", label: "shared.row.deleted" };
    case "too_large":
      return { mark: "folder", label: "shared.row.too_large" };
    case "unavailable":
      return { mark: "folder", label: "shared.row.folder" };
    default:
      return null;
  }
}

/** Whether another application has the Task's conversation: then it can be
 * neither renamed, archived nor deleted here. */
export function sharedElsewhere(row: TaskSharingRow | undefined): boolean {
  const mark = sharedRowMark(row)?.mark;
  return mark === "open" || mark === "busy";
}

export const sharedMessagesHeading = {
  metacodes: "shared.messages.metacodes",
  metawork: "shared.messages.metawork",
  other: "shared.messages.other",
} as const satisfies Record<TaskSharing["product"], MessageId>;
const segmentHeadings = {
  interrupted_run: sharedMessagesHeading.metawork,
  metacodes: sharedMessagesHeading.metacodes,
  other: sharedMessagesHeading.other,
} as const satisfies Record<SharedSegment["kind"], MessageId>;

/**
 * One part of the history that others wrote, as it can be shown now. `text`
 * is what was read of all of them, and `arrived` whether nothing more is on
 * its way. Null while there is nothing to say yet.
 */
export function sharedSegmentShown(
  { state, omitted, items }: SharedSegments,
  index: number,
  text: { messages: readonly SharedMessage[] } | null,
  arrived: boolean,
): { heading: MessageId; note?: MessageId; messages: SharedMessage[] } | null {
  const { first, last, kind } = items[index];
  const heading = segmentHeadings[kind];
  if (state === "gone")
    return {
      heading,
      note:
        kind === "metacodes"
          ? "shared.messages.gone"
          : "shared.messages.unknown",
      messages: [],
    };
  const messages =
    text?.messages.filter(
      (message) => message.index >= first && message.index <= last,
    ) ?? [];
  if (messages.length === 0)
    return state === "failed" || arrived
      ? { heading, note: "shared.messages.unavailable", messages }
      : null;
  const cut = messages[0].index > first || (index === 0 && omitted > 0);
  return cut
    ? { heading, note: "shared.messages.earlier", messages }
    : { heading, messages };
}

/**
 * Where among the loaded Runs each part goes: behind the Run it follows, or
 * the last one before it that is there. The key is that Run, null for the
 * top. What belongs to Runs that are not loaded yet is left out.
 */
export function placeAmongRuns<Part extends { afterRunId: string | null }>(
  parts: readonly Part[],
  runIds: readonly string[],
  hasEarlier: boolean,
): Map<string | null, Part[]> {
  const placed = new Map<string | null, Part[]>();
  for (const part of parts) {
    const { afterRunId } = part;
    const after =
      afterRunId === null
        ? undefined
        : [...runIds].reverse().find((id) => BigInt(id) <= BigInt(afterRunId));
    if (after === undefined && hasEarlier) continue;
    const at = after ?? null;
    placed.set(at, [...(placed.get(at) ?? []), part]);
  }
  return placed;
}
