import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { Button } from "../components/ui/button.tsx";
import { Icon } from "../components/ui/Icon.tsx";
import { useI18n } from "../i18n/context.ts";
import type { AppConnectionStatus } from "../services/connection.ts";

/**
 * How long a trusted view's lost sync retries on its own (services/
 * connection.ts) before the window says so. A short outage passes unseen.
 * Renderer tests shorten it.
 */
export const connectionNoticeTiming = { delayMs: 10_000 };

/** A trusted view's outage as the App follows it; null while in sync. */
export type ConnectionOutage = {
  /** When the outage began: its first failure, `Date.now()`. */
  since: number;
  /** The Renderer cannot read what the Host sends until MetaWork reopens. */
  reopen: boolean;
} | null;

export type ConnectionNoticeKind = "sync_failed" | "reopen";

/**
 * The outage after `status`. A failure before any trusted view is the root
 * failure screen's, not an outage; a recovery underway changes nothing.
 */
export function nextConnectionOutage(
  previous: ConnectionOutage,
  status: AppConnectionStatus,
  now: number,
): ConnectionOutage {
  if (status.kind === "connected") return null;
  if (status.kind === "recovering") return previous;
  if (status.failure === "bootstrap_failed") return null;
  return {
    since: previous?.since ?? now,
    reopen: status.kind === "contract_failed" || (previous?.reopen ?? false),
  };
}

/**
 * The notice the outage calls for now: a contract failure at once, a lost
 * sync only once it outlasted `connectionNoticeTiming.delayMs`.
 */
export function useConnectionNotice(
  outage: ConnectionOutage,
): ConnectionNoticeKind | null {
  const since = outage?.since ?? null;
  const [due, setDue] = useState<number | null>(null);
  useEffect(() => {
    if (since === null) return;
    const wait = since + connectionNoticeTiming.delayMs - Date.now();
    const timer = window.setTimeout(() => setDue(since), Math.max(wait, 0));
    return () => window.clearTimeout(timer);
  }, [since]);
  if (!outage) return null;
  if (outage.reopen) return "reopen";
  return due === outage.since ? "sync_failed" : null;
}

/**
 * The connection's notice: by the input on the workbench, at the top of a
 * page without one. One line and, for a lost sync, its retry; what failed
 * is in the log. Gone with the focus in it, it hands the focus on.
 */
export function ConnectionNotice({
  kind,
  busy,
  placement,
  onRetry,
  returnFocus,
}: {
  kind: ConnectionNoticeKind;
  busy: boolean;
  placement: "composer" | "page";
  onRetry: () => void;
  returnFocus: () => void;
}) {
  const { t } = useI18n();
  const root = useRef<HTMLDivElement>(null);
  const focusTarget = useRef(returnFocus);
  useLayoutEffect(() => {
    focusTarget.current = returnFocus;
  });
  useLayoutEffect(() => {
    const element = root.current;
    // Runs while the notice is still in the document.
    return () => {
      if (element?.contains(document.activeElement)) {
        const target = focusTarget.current;
        window.requestAnimationFrame(target);
      }
    };
  }, []);
  return (
    <div
      ref={root}
      className="connection-notice"
      data-kind={kind}
      data-placement={placement}
    >
      <Icon name="warning" />
      <span>
        {t(
          kind === "reopen"
            ? "connection.notice.reopen"
            : "connection.notice.sync_failed",
        )}
      </span>
      {kind === "sync_failed" && (
        <Button
          type="button"
          variant="ghost"
          size="sm"
          // Busy, it keeps the focus a plain disabled button would drop.
          disabled={busy}
          focusableWhenDisabled
          aria-busy={busy || undefined}
          onClick={onRetry}
        >
          {t(busy ? "connection.sync_retrying" : "connection.retry_sync")}
        </Button>
      )}
    </div>
  );
}
