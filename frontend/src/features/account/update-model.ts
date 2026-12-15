import type { UpdateStatus } from "../../contracts/update-status.ts";
import type { MessageId } from "../../i18n/context.ts";

/** What the person can ask the SDK updater to do. */
export type UpdateAction = "check" | "download" | "cancel" | "restart";

/** The updater as the app layer holds it (useUpdates). */
export type Updates = {
  /** The SDK's latest status; null until one arrives, or without an updater. */
  status: UpdateStatus | null;
  /** The action in flight. */
  pending: UpdateAction | null;
  /** The last action the SDK refused, until the next action or state. */
  refused: UpdateAction | null;
  act(action: UpdateAction): void;
};

type Text = { id: MessageId; values?: Record<string, string> };

export type UpdatePresentation = {
  /** The main line; null where the state has nothing to say (idle). */
  message: Text | null;
  /** The small print under it. */
  detail: Text | null;
  /** The one button the state offers, besides "check for updates". */
  action: { action: UpdateAction; label: MessageId } | null;
  /** Whether "check for updates" can be asked now. */
  canCheck: boolean;
};

const failureMessage: Record<NonNullable<UpdateStatus["error"]>, MessageId> = {
  network: "updates.error_network",
  http_status: "updates.error_network",
  feed_invalid: "updates.error_feed",
  signature_invalid: "updates.error_feed",
  wrong_app: "updates.error_feed",
  wrong_target: "updates.error_feed",
  archive_size: "updates.error_archive",
  archive_digest: "updates.error_archive",
  archive_invalid: "updates.error_archive",
  disk: "updates.error_disk",
};

/**
 * Whether this installation shows an update section at all: not when the
 * updater is not configured (development builds) or the platform has no
 * backend.
 */
export function updatesShown(status: UpdateStatus | null) {
  return (
    status !== null &&
    !(
      status.state === "unsupported" &&
      (status.reason === "not_configured" || status.reason === "platform")
    )
  );
}

/** The account menu's marker for this status, if any. */
export function updateMarker(
  status: UpdateStatus | null,
): "available" | "ready" | null {
  if (status?.state === "available" || status?.state === "downloading")
    return "available";
  return status?.state === "ready" ? "ready" : null;
}

/**
 * The status as text and buttons (plan §3). `platform` picks the small
 * print of a ready release: Windows switches at the next launch, a macOS
 * install the person can write replaces itself when MetaWork quits.
 */
export function presentUpdate(
  status: UpdateStatus,
  platform: "macos" | "windows" | "linux",
): UpdatePresentation {
  const version = status.version ?? "";
  const busy = status.state === "checking" || status.state === "downloading";
  const canCheck =
    status.state !== "unsupported" &&
    status.state !== "ready" &&
    !busy &&
    status.authorization !== "pending";
  const shown = (
    message: Text | null,
    action: UpdatePresentation["action"] = null,
    detail: Text | null = null,
  ): UpdatePresentation => ({ message, detail, action, canCheck });
  if (status.authorization === "pending")
    return shown({ id: "updates.authorizing" });
  switch (status.state) {
    case "unsupported":
      return shown(
        status.reason === "read_only"
          ? { id: "updates.read_only" }
          : status.reason === "not_installed"
            ? { id: "updates.not_installed" }
            : null,
      );
    case "idle":
      return shown(null);
    case "checking":
      return shown({ id: "updates.checking" });
    case "up_to_date":
      return shown({ id: "updates.latest" });
    case "available":
      return status.authorization === null
        ? shown(
            { id: "updates.available", values: { version } },
            { action: "download", label: "updates.download" },
          )
        : shown(
            { id: "updates.available_protected", values: { version } },
            { action: "download", label: "updates.update" },
          );
    case "downloading":
      return shown(
        {
          id: "updates.downloading",
          values: { version, percent: String(status.percent ?? 0) },
        },
        { action: "cancel", label: "updates.cancel" },
      );
    case "ready":
      return status.authorization === null
        ? shown(
            { id: "updates.ready", values: { version } },
            { action: "restart", label: "updates.restart_to_install" },
            {
              id:
                platform === "macos"
                  ? "updates.ready_macos"
                  : "updates.ready_windows",
            },
          )
        : shown(
            { id: "updates.ready_protected", values: { version } },
            { action: "restart", label: "updates.restart_and_install" },
            { id: "updates.ready_protected_detail" },
          );
    case "error":
      // A failure that still names a release is a download to retry; a
      // failed check has forgotten its release.
      return shown(
        { id: failureMessage[status.error!] },
        {
          action: status.version === null ? "check" : "download",
          label: "updates.retry",
        },
      );
  }
}

/** The line for an action the SDK refused. */
export function refusedMessage(action: UpdateAction): MessageId {
  return action === "restart"
    ? "updates.restart_failed"
    : "updates.command_failed";
}
