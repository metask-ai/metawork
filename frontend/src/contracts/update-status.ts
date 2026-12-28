import { fail } from "./wire-codec.ts";

/**
 * The Native SDK updater's status record, as `native-sdk.updates.status`
 * answers it and the `updates:status` event carries it: UTF-8 lines of
 * `name value` (sdk:updater/engine.zig). The SDK owns these words; the
 * build pins the SDK, so a word outside these lists is a contract failure,
 * not a new state to guess at.
 */
export const updateStates = [
  "unsupported",
  "idle",
  "checking",
  "up_to_date",
  "available",
  "downloading",
  "ready",
  "error",
] as const;
export type UpdateState = (typeof updateStates)[number];

/** Why a state is `unsupported`. */
export const updateUnsupportedReasons = [
  "not_configured",
  "platform",
  "not_installed",
  "read_only",
] as const;
export type UpdateUnsupportedReason = (typeof updateUnsupportedReasons)[number];

/** The failure behind state `error`. */
export const updateFailures = [
  "network",
  "http_status",
  "feed_invalid",
  "signature_invalid",
  "wrong_app",
  "wrong_target",
  "archive_size",
  "archive_digest",
  "archive_invalid",
  "disk",
] as const;
export type UpdateFailure = (typeof updateFailures)[number];

export type UpdateStatus = {
  state: UpdateState;
  installed: string;
  /** The release a check found or a download staged. */
  version: string | null;
  /** Download progress, only while downloading. */
  percent: number | null;
  reason: UpdateUnsupportedReason | null;
  error: UpdateFailure | null;
  /**
   * Present on a macOS install that needs administrator approval to
   * replace: `pending` while that approval is being asked for.
   */
  authorization: "required" | "pending" | null;
  /** The release the launcher or helper switched to, in the launch it did. */
  lastUpdated: { from: string; to: string } | null;
  /**
   * The release the Windows launcher could not switch to because a file was
   * held open, in the launch that went back to the installed version. The
   * release stays `ready`.
   */
  installFailed: { from: string; to: string } | null;
};

const path = "$.updates";
const maxStatusBytes = 1024;
const versionPattern = /^[0-9][0-9A-Za-z.+-]{0,63}$/;

function word<T extends string>(
  value: string,
  allowed: readonly T[],
  name: "state" | "reason" | "error" | "authorization",
): T {
  if (!(allowed as readonly string[]).includes(value))
    fail(path, `unknown ${name}`);
  return value as T;
}

function version(
  value: string,
  name: `${"installed" | "release" | "previous" | "updated" | "failed"} version`,
) {
  if (!versionPattern.test(value)) fail(path, `invalid ${name}`);
  return value;
}

/** Reads one status record. Anything the SDK does not write fails. */
export function decodeUpdateStatus(value: unknown): UpdateStatus {
  if (typeof value !== "string") fail(path, "expected a status record");
  if (value.length > maxStatusBytes) fail(path, "status record too long");
  const lines = value.split("\n");
  if (lines.at(-1) !== "") fail(path, "unterminated status record");
  lines.pop();
  const seen = new Set<string>();
  const status: UpdateStatus = {
    state: "unsupported",
    installed: "",
    version: null,
    percent: null,
    reason: null,
    error: null,
    authorization: null,
    lastUpdated: null,
    installFailed: null,
  };
  for (const line of lines) {
    const space = line.indexOf(" ");
    const name = space < 0 ? line : line.slice(0, space);
    const text = space < 0 ? "" : line.slice(space + 1);
    if (seen.has(name)) fail(path, "repeated field");
    seen.add(name);
    switch (name) {
      case "state":
        status.state = word(text, updateStates, "state");
        break;
      case "installed":
        status.installed = version(text, "installed version");
        break;
      case "channel":
      case "downgrade":
      case "size":
      case "received":
        // MetaWork has one channel, never signs a downgrade, and shows
        // progress as a percentage.
        break;
      case "version":
        status.version = version(text, "release version");
        break;
      case "percent": {
        const percent = /^(0|[1-9][0-9]?|100)$/.test(text) ? Number(text) : -1;
        if (percent < 0) fail(path, "invalid percent");
        status.percent = percent;
        break;
      }
      case "reason":
        status.reason = word(text, updateUnsupportedReasons, "reason");
        break;
      case "error":
        status.error = word(text, updateFailures, "error");
        break;
      case "authorization":
        status.authorization = word(
          text,
          ["required", "pending"] as const,
          "authorization",
        );
        break;
      case "last": {
        const pair = /^updated (\S+) (\S+)$/.exec(text);
        if (!pair) fail(path, "invalid last update");
        status.lastUpdated = {
          from: version(pair[1]!, "previous version"),
          to: version(pair[2]!, "updated version"),
        };
        break;
      }
      case "install": {
        const pair = /^failed (\S+) (\S+)$/.exec(text);
        if (!pair) fail(path, "invalid failed install");
        status.installFailed = {
          from: version(pair[1]!, "installed version"),
          to: version(pair[2]!, "failed version"),
        };
        break;
      }
      default:
        fail(path, "unknown status line");
    }
  }
  if (!seen.has("state") || !seen.has("installed"))
    fail(path, "incomplete status record");
  if ((status.state === "unsupported") !== (status.reason !== null))
    fail(path, "inconsistent unsupported reason");
  if ((status.state === "error") !== (status.error !== null))
    fail(path, "inconsistent failure");
  if ((status.state === "downloading") !== (status.percent !== null))
    fail(path, "inconsistent progress");
  if (status.lastUpdated !== null && status.installFailed !== null)
    fail(path, "inconsistent switch result");
  if (
    (status.state === "available" ||
      status.state === "downloading" ||
      status.state === "ready") &&
    status.version === null
  )
    fail(path, "release state without a version");
  return status;
}
