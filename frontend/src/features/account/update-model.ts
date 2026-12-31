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
  /**
   * The state in a few words: the check dialog's title and About's status
   * line. Null where the state has nothing to say (idle).
   */
  title: Text | null;
  /** What the state says under its title. */
  body: Text | null;
  /**
   * The line naming the installed version, for a surface that does not show
   * it already (the check dialog; About has a version row).
   */
  installed: Text | null;
  /** The small print under it. */
  detail: Text | null;
  /** Whether the SDK is checking: an indeterminate progress indicator. */
  checking: boolean;
  /** Download progress, 0–100, only while downloading. */
  progress: number | null;
  /** The one button the state offers, besides "check for updates". */
  action: { action: UpdateAction; label: MessageId } | null;
  /**
   * Whether to offer downloading from the official website: only where the
   * in-app update cannot do it (an installation that cannot update itself,
   * a failure whose text sends the person there).
   */
  website: boolean;
  /** The check dialog's dismiss button; null where the state's action is the way out. */
  dismiss: MessageId | null;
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
 * The failures a retry may not fix, whose text offers the website: a feed
 * or an archive that did not verify. A network or disk failure is retried.
 */
const failureNeedsWebsite = new Set<MessageId>([
  "updates.error_feed",
  "updates.error_archive",
]);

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
 * The status as a title, text and buttons. `platform` picks the small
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
    title: Text | null,
    {
      body = null,
      installed = null,
      detail = null,
      action = null,
      website = false,
      dismiss = "common.close",
    }: Partial<
      Pick<
        UpdatePresentation,
        "body" | "installed" | "detail" | "action" | "website" | "dismiss"
      >
    > = {},
  ): UpdatePresentation => ({
    title,
    body,
    installed,
    detail,
    checking: status.state === "checking",
    progress: status.state === "downloading" ? (status.percent ?? 0) : null,
    action,
    website,
    dismiss,
    canCheck,
  });
  const ready: Text = { id: "updates.ready", values: { version } };
  if (status.authorization === "pending")
    return shown(status.state === "ready" ? ready : null, {
      body: { id: "updates.authorizing" },
    });
  switch (status.state) {
    case "unsupported":
      return status.reason === "read_only" || status.reason === "not_installed"
        ? shown(
            { id: "updates.cannot_update" },
            {
              body: {
                id:
                  status.reason === "read_only"
                    ? "updates.read_only"
                    : "updates.not_installed",
              },
              website: true,
              dismiss: "updates.ok",
            },
          )
        : shown(null);
    case "idle":
      return shown(null);
    case "checking":
      return shown({ id: "updates.checking" });
    case "up_to_date":
      return shown(
        { id: "updates.latest" },
        {
          installed: {
            id: "updates.latest_detail",
            values: { version: status.installed },
          },
          dismiss: "updates.ok",
        },
      );
    case "available":
      return shown(
        { id: "updates.available", values: { version } },
        {
          installed: {
            id: "updates.current_version",
            values: { version: status.installed },
          },
          detail:
            status.authorization === null
              ? null
              : { id: "updates.available_protected" },
          action:
            status.authorization === null
              ? { action: "download", label: "updates.download" }
              : { action: "download", label: "updates.update" },
          dismiss: "updates.later",
        },
      );
    case "downloading":
      return shown(
        { id: "updates.downloading", values: { version } },
        {
          action: { action: "cancel", label: "updates.cancel" },
          dismiss: null,
        },
      );
    case "ready": {
      if (status.authorization !== null)
        return shown(ready, {
          body: { id: "updates.ready_protected" },
          detail: { id: "updates.ready_protected_detail" },
          action: { action: "restart", label: "updates.restart_and_install" },
          dismiss: "updates.later",
        });
      // The last restart could not switch to this release. A newer release
      // downloaded since has not been tried yet.
      const blocked = status.installFailed?.to === status.version;
      return shown(
        blocked ? { id: "updates.install_failed", values: { version } } : ready,
        {
          body: {
            id: blocked
              ? "updates.install_failed_detail"
              : platform === "macos"
                ? "updates.ready_macos"
                : "updates.ready_windows",
          },
          action: { action: "restart", label: "updates.restart_to_install" },
          dismiss: "updates.later",
        },
      );
    }
    case "error": {
      // A failure that still names a release is a download to retry; a
      // failed check has forgotten its release.
      const message = failureMessage[status.error!];
      const website = failureNeedsWebsite.has(message);
      return shown(
        {
          id:
            status.version === null
              ? "updates.check_failed"
              : "updates.download_failed",
        },
        {
          body: { id: message },
          action: {
            action: status.version === null ? "check" : "download",
            label: "updates.retry",
          },
          website,
          // The website button closes the dialog too; without it, a close.
          dismiss: website ? null : "common.close",
        },
      );
    }
  }
}

/** The line for an action the SDK refused. */
export function refusedMessage(action: UpdateAction): MessageId {
  return action === "restart"
    ? "updates.restart_failed"
    : "updates.command_failed";
}
