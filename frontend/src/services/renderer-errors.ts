import {
  rendererLocationFiles,
  rendererStandardErrorNames,
  type rendererErrorKinds,
} from "../contracts/generated-wire.ts";
import { commands } from "../contracts/commands.ts";
import { TaskDetailContractError } from "../contracts/contract-error.ts";
import {
  MetaWorkError,
  type OwnedErrorName,
} from "../contracts/metawork-error.ts";

type Kind = (typeof rendererErrorKinds)[number];
type Name = OwnedErrorName | (typeof rendererStandardErrorNames)[number];
type Position = { file: string; line: number; column: number };
type Report = {
  kind: Kind;
  name: Name;
  location: Position | null;
  messageBytes: number;
  message: string | null;
  taskId: string | null;
};

const pending: Report[] = [];
const encoder = new TextEncoder();
let sending = false;
let retry: number | undefined;

function coordinate(value: number) {
  return Number.isInteger(value) && value >= 0 && value <= 0xffffffff
    ? value
    : 0;
}

export function rendererChunkFile(path: string) {
  const match = /^\/assets\/([^/]+)-[\w-]{8}\.js$/.exec(path);
  return rendererLocationFiles.find((name) => name === match?.[1]);
}

function position(
  filename: string,
  line: number,
  column: number,
): Position | null {
  if (!filename) return null;
  let url: URL;
  try {
    url = new URL(filename);
  } catch {
    return null;
  }
  // Some WebViews serialize custom-scheme origins as "null".
  if (
    url.protocol !== window.location.protocol ||
    url.host !== window.location.host
  )
    return null;
  const file =
    rendererChunkFile(url.pathname) ??
    (
      {
        "/src/bootstrap.ts": "bootstrap.ts",
        "/src/main.tsx": "main.tsx",
        "/src/app/App.tsx": "App.tsx",
      } as Record<string, string>
    )[url.pathname];
  return file
    ? { file, line: coordinate(line), column: coordinate(column) }
    : null;
}

function stackPosition(error: unknown) {
  if (!(error instanceof Error) || typeof error.stack !== "string") return null;
  for (const frame of error.stack.split("\n")) {
    // Safari's function@URL and Chromium's 'at function (URL)' / 'at URL'.
    const match =
      /(?:@|^\s*at\s+(?:.*?\s+\()?)([^\s()@]+):([0-9]+):([0-9]+)\)?$/.exec(
        frame,
      );
    if (match) {
      const location = position(match[1], Number(match[2]), Number(match[3]));
      if (location) return location;
    }
  }
  return null;
}

function describe(
  kind: Kind,
  error: unknown,
  location: Position | null,
  fallback: string,
): Report {
  const owned = MetaWorkError.diagnostic(error);
  const description =
    error && typeof error === "object" && "message" in error
      ? error.message
      : error;
  const message =
    owned?.message ??
    (typeof description === "string" ? description : fallback);
  const errorName =
    error && typeof error === "object" && "name" in error ? error.name : null;
  const name =
    owned?.name ??
    rendererStandardErrorNames.find((n) => n === errorName) ??
    "Unknown";
  const approved = owned?.message;
  let publicMessage: string | null = null;
  if (approved != null && !/[\u0000-\u001f\u007f-\u009f]/u.test(approved)) {
    const prefix = new Uint8Array(512);
    const { written } = encoder.encodeInto(approved, prefix);
    publicMessage = new TextDecoder("utf-8", { ignoreBOM: true }).decode(
      prefix.subarray(0, written),
    );
  }
  return {
    kind,
    name,
    location:
      location ??
      stackPosition(error) ??
      (kind === "module" ? { file: "main", line: 0, column: 0 } : null),
    messageBytes: encoder.encode(message).length,
    message: publicMessage,
    taskId: error instanceof TaskDetailContractError ? error.taskId : null,
  };
}

// The SDK transport can become available even if React never mounted and the
// App handshake never ran. Keep only bounded, already redacted reports.
async function deliver() {
  if (sending || retry !== undefined || !pending.length) return;
  sending = true;
  try {
    while (pending.length && window.zero) {
      try {
        await window.zero.invoke(commands.reportRendererError, pending[0]);
      } catch (error) {
        // SDK post() can run before its native transport is installed. Host
        // refusals have a wire code and are final for this particular report.
        if (
          error instanceof Error &&
          !("code" in error) &&
          error.message === "native-sdk bridge transport is unavailable"
        )
          break;
      }
      pending.shift();
    }
  } finally {
    sending = false;
    if (pending.length)
      retry = window.setTimeout(() => {
        retry = undefined;
        void deliver();
      }, 1000);
  }
}

export function reportRendererError(
  kind: Kind,
  error: unknown,
  location: Position | null = null,
  fallback = "",
) {
  if (pending.length >= 128) return;
  try {
    pending.push(describe(kind, error, location, fallback));
  } catch {
    // A thrown object may itself have a throwing diagnostic accessor.
    pending.push({
      kind,
      name: "Unknown",
      location,
      messageBytes: 0,
      message: null,
      taskId: null,
    });
  }
  void deliver();
}

export function installRendererErrorCapture() {
  window.addEventListener("error", (event) => {
    if (event instanceof ErrorEvent)
      reportRendererError(
        "error",
        event.error,
        position(event.filename, event.lineno, event.colno),
        event.message,
      );
  });
  window.addEventListener("unhandledrejection", (event) =>
    reportRendererError("unhandledrejection", event.reason),
  );
}
