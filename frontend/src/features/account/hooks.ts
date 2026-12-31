import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
} from "react";
import type { PreviewImageResource } from "../../components/PreviewImageView.tsx";
import type {
  AccountCommandResult,
  AccountView,
  MediaThumbnailResult,
} from "../../contracts/contracts.ts";
import type { UpdateStatus } from "../../contracts/update-status.ts";
import type { BridgeClient } from "../../services/client.ts";
import { reportRendererError } from "../../services/renderer-errors.ts";
import {
  useHostCommand,
  type HostCommandKey,
} from "../../services/react/host-command.ts";
import { useHostClient, useHostSession } from "../../services/react/host.tsx";
import { useI18n } from "../../i18n/context.ts";
import { accountReasonMessageId } from "../../i18n/account-error.ts";
import {
  announceFeedback,
  attentionStatus,
  dismissFeedback,
  type FeedbackToken,
  type ShellStatus,
  type ShellStatusState,
  type StatusAudience,
} from "../../stores/feedback-state.ts";
import { feedbackStore } from "../../stores/feedback.ts";
import { signInFailure } from "../../stores/model-setup.ts";
import { useStore } from "../../stores/react/use-store.ts";
import { snapshotStore } from "../../stores/snapshot.ts";
import { desktopPlatform } from "../../platform/keyboard.ts";
import type { UpdateAction, Updates } from "./update-model.ts";

/** The Host requests of the account: the narrow port this feature uses. */
type AccountHost = Pick<BridgeClient, "account">;
/** The account picture's one Host request: the thumbnail tier. */
type AvatarHost = Pick<BridgeClient, "media">;

/**
 * The picture the Host holds for the signed-in account, asked of the
 * thumbnail tier by the revision the Account view names; null for the
 * neutral one. What was delivered belongs to this connection, security
 * epoch, account and revision: when any of them changes it is released, and
 * null is returned until the Host has delivered the next. Another revision
 * names another picture, so nothing is asked again for this one, and a
 * failure leaves null.
 */
export function useAccountAvatarImage(
  account: AccountView,
  /// The connection the picture is delivered on; null while there is none.
  generation: string | null,
  securityEpoch: string,
): PreviewImageResource | null {
  const client: AvatarHost = useHostClient();
  const revision =
    account.state === "authenticated" ? account.avatarRevision : null;
  const key =
    revision !== null && generation !== null
      ? JSON.stringify([generation, securityEpoch, account.accountId, revision])
      : null;
  const [loaded, setLoaded] = useState<{
    key: string;
    image: PreviewImageResource;
  } | null>(null);
  useEffect(() => {
    if (key === null || revision === null) return;
    const controller = new AbortController();
    let release: (() => void) | undefined;
    const settle = (result: MediaThumbnailResult) => {
      if (result.state !== "ready") return;
      if (controller.signal.aborted) {
        result.release();
        return;
      }
      release = result.release;
      setLoaded({ key, image: result.image });
    };
    void client.media
      .thumbnail(
        { kind: "accountAvatar", revision },
        { signal: controller.signal, priority: "interactive" },
      )
      .then(settle, () => undefined);
    return () => {
      controller.abort();
      release?.();
    };
  }, [client, key, revision]);
  return loaded !== null && loaded.key === key ? loaded.image : null;
}

/**
 * The account's feedback, written through the feedback store's writer,
 * which only the app layer holds (R8) and hands in: the result of the
 * person's own operation, which begins pending and settles where the
 * operation began, and what is read out once.
 */
export type AccountFeedback = {
  begin(source: string, audience: StatusAudience): FeedbackToken;
  settle(
    token: FeedbackToken,
    status: ShellStatus | null,
    diagnosticSecurityEpoch?: string,
  ): void;
  update(transition: (current: ShellStatusState) => ShellStatusState): void;
};

/** The Run whose failure card asked for a Metask page; it answers there. */
export type RunPageOrigin = { taskId: string; runId: string };

type PageFeedback = { source: string; audience: StatusAudience };

/** A card asks for one page alone, so its Run is enough to name the result. */
function runPageFeedback(origin: RunPageOrigin): PageFeedback {
  return {
    source: `account:page:run:${origin.runId}`,
    audience: { scope: "task", taskId: origin.taskId },
  };
}

/** The account's operations whose result Account settings shows. */
export const accountResultKeys = [
  "account:logout",
  "account:retry_refresh",
  "account:recharge:settings",
  "account:account_page",
] as const;

/**
 * What the account follows across the snapshots of one generation and
 * security epoch: the attempt the person's latest command named, until it
 * ends, with the result it settles; whether a snapshot was seen yet; and
 * the reason the Host last ended a sign-in for, as last observed.
 */
type AccountRequest = {
  serial: number;
  attempt: { id: string; token: FeedbackToken | null } | null;
  observed: boolean;
  signedOut: string | null;
};

function freshRequest(serial: number): AccountRequest {
  return { serial, attempt: null, observed: false, signedOut: null };
}

/** The account's operations, for any view that offers them. */
export type AccountCommands = {
  beginLogin(): void;
  retryRefresh(): void;
  refreshSummary(): void;
  logout(): void;
  cancel(): void;
  /** Opens the recharge page, for a Run's card or for Account settings. */
  openRecharge(origin?: RunPageOrigin): void;
  /** Opens the Metask account page, where the picture and profile change. */
  openAccountPage(): void;
  /** Opens the VIP levels' page, for a Run's card or for the model menu. */
  openMembership(origin?: RunPageOrigin): void;
  /** Dismisses the account's result `key` in the cycle shown. */
  dismissFeedback(key: string, cycle: number): void;
};

/**
 * The account's operations and what they say. One instance, held by the
 * app layer for every view that offers them: it follows the person's
 * command across snapshots, wherever it was started.
 *
 * What the account is, signed out and why included, renders from the
 * snapshot (stores/model-setup.ts, signInFailure). What is said here is what
 * a snapshot alone cannot: the result of the person's sign-out and sign-in
 * refresh retry, and of opening a Metask page, shown where it was asked for;
 * and, read out once, the person's own sign-in that failed and a sign-in the
 * Host ended. A background renewal that failed while signed in says
 * nothing: the Host keeps the account signed in and logs it. A command
 * that was refused, or whose outcome is unknown, says nothing either: the
 * refreshed account shows where it stands, and an unknown outcome goes to
 * the log.
 *
 * In flight, an operation holds the shared key `account`, and a
 * cancellation `account.cancel`, which other features observe
 * with useHostCommandPending. One of each at a time. Both belong to the
 * security epoch they began in as well as their generation: a new one of
 * either ends them, and the result of one that ended so is not shown.
 */
export function useAccountCommands(feedback: AccountFeedback): AccountCommands {
  const client: AccountHost = useHostClient();
  const { refresh } = useHostSession();
  const { t } = useI18n();
  const command = useHostCommand<unknown>({
    exclusive: true,
    fence: "securityEpoch",
  });
  const cancellable = useStore(
    snapshotStore,
    (snapshot) => snapshot?.account.actions.cancel ?? false,
  );
  const request = useRef(freshRequest(0));
  const port = useRef({ feedback, t });
  useLayoutEffect(() => {
    port.current = { feedback, t };
  });

  const announce = useCallback((status: ShellStatus) => {
    port.current.feedback.update((state) => announceFeedback(state, status));
  }, []);

  // The person's command ends with the attempt its receipt named.
  const settleAttempt = useCallback(
    (account: AccountView) => {
      const pending = request.current.attempt;
      if (!pending) return;
      const attempt =
        account.attempt?.id === pending.id ? account.attempt : null;
      if (!attempt?.outcome) return;
      request.current.attempt = null;
      const failed = attempt.outcome === "failed";
      const reason = failed
        ? accountReasonMessageId(attempt.errorCode, desktopPlatform())
        : null;
      if (attempt.action === "begin_login") {
        if (failed)
          announce(
            reason
              ? attentionStatus(
                  "account.sign_in_incomplete_because",
                  { scope: "account" },
                  { values: { reason: port.current.t(reason) } },
                )
              : attentionStatus("account.sign_in_incomplete", {
                  scope: "account",
                }),
          );
        return;
      }
      if (pending.token)
        port.current.feedback.settle(
          pending.token,
          failed
            ? attentionStatus(
                reason ?? "account.error.generic",
                { scope: "account" },
                { diagnostic: attempt.safeDiagnostic || undefined },
              )
            : null,
          snapshotStore.get()?.securityEpoch,
        );
    },
    [announce],
  );

  // A sign-in the Host ended, read out as its reason first shows; the
  // first snapshot of a generation or security epoch restores what was,
  // and says nothing.
  const observeSignedOut = useCallback(
    (account: AccountView) => {
      const failure = signInFailure(account);
      const signedOut =
        failure && !failure.own ? JSON.stringify([failure.code]) : null;
      const reason =
        failure?.code && !failure.own
          ? accountReasonMessageId(failure.code, desktopPlatform())
          : null;
      if (
        request.current.observed &&
        signedOut !== null &&
        signedOut !== request.current.signedOut &&
        reason
      )
        announce(attentionStatus(reason, { scope: "account" }));
      request.current.signedOut = signedOut;
      request.current.observed = true;
    },
    [announce],
  );

  // The account's step of snapshot acceptance, as a listener of
  // the snapshot store, so it runs where the acceptance hub ran it: right
  // after the snapshot is accepted, synchronously inside the acceptance,
  // before the hub's later steps and before any render, so what it says
  // renders in the batch of the snapshot that caused it. The store is
  // cleared when a new generation begins or the security epoch replaces the
  // Host content; that ends the request this follows, before the next
  // snapshot. The session takes no command until that snapshot is
  // accepted, so nothing begins between the two.
  useLayoutEffect(
    () =>
      snapshotStore.subscribe(() => {
        const accepted = snapshotStore.get();
        if (!accepted) {
          request.current = freshRequest(request.current.serial + 1);
          return;
        }
        settleAttempt(accepted.account);
        observeSignedOut(accepted.account);
      }),
    [settleAttempt, observeSignedOut],
  );

  async function accountCommandCycle(
    invoke: () => Promise<AccountCommandResult>,
    result: "account:logout" | "account:retry_refresh" | null,
  ) {
    const started = ++request.current.serial;
    const epoch = feedbackStore.get().epoch;
    const current = () =>
      started === request.current.serial && epoch === feedbackStore.get().epoch;
    request.current.attempt = null;
    const token = result
      ? port.current.feedback.begin(result, { scope: "account" })
      : null;
    const settle = () => {
      if (token) port.current.feedback.settle(token, null);
    };
    try {
      const receipt = await invoke();
      if (!current()) return false;
      if (!receipt.accepted) {
        settle();
        await refresh().catch(() => undefined);
        return false;
      }
      if (receipt.attemptId === null) settle();
      else {
        request.current.attempt = { id: receipt.attemptId, token };
        // The attempt may have ended in a snapshot accepted before this reply.
        const before = snapshotStore.get();
        if (before) settleAttempt(before.account);
      }
      try {
        await refresh();
        if (!current()) return false;
        const latest = snapshotStore.get();
        if (latest) settleAttempt(latest.account);
      } catch {
        // Acceptance remains acceptance. The connection owns the sync failure.
      }
      return true;
    } catch (error) {
      if (!current()) return false;
      // Whether the Host took it is unknown: the log says so, and the
      // refreshed account shows where it stands.
      reportRendererError("error", error);
      settle();
      await refresh().catch(() => undefined);
      return false;
    }
  }

  function runAccountCommand(
    invoke: () => Promise<AccountCommandResult>,
    result: "account:logout" | "account:retry_refresh" | null = null,
    key: Extract<HostCommandKey, "account" | "account.cancel"> = "account",
  ) {
    void command.run(() => accountCommandCycle(invoke, result), { key });
  }

  function cancelAccountOperation() {
    if (!cancellable) return;
    runAccountCommand(
      () => client.account.cancelOperation(),
      null,
      "account.cancel",
    );
  }

  /// A fixed Metask page the Host opens in the system browser. Nothing
  /// changes in the account; only a page that did not open says so, by the
  /// control that asked for it.
  function openMetaskPage(
    { source, audience }: PageFeedback,
    failure:
      | "account.recharge_open_failed"
      | "account.account_page_open_failed"
      | "account.membership_open_failed",
    invoke: () => Promise<AccountCommandResult>,
  ) {
    void command.run(
      async () => {
        const token = port.current.feedback.begin(source, audience);
        const finish = (failed: boolean) =>
          port.current.feedback.settle(
            token,
            failed ? attentionStatus(failure, audience) : null,
          );
        try {
          const result = await invoke();
          finish(!result.accepted);
        } catch {
          finish(true);
        }
      },
      { key: "account" },
    );
  }

  return {
    beginLogin: () => runAccountCommand(() => client.account.beginLogin()),
    retryRefresh: () =>
      runAccountCommand(
        () => client.account.retryRefresh(),
        "account:retry_refresh",
      ),
    refreshSummary: () =>
      runAccountCommand(() => client.account.refreshSummary()),
    logout: () =>
      runAccountCommand(() => client.account.logout(), "account:logout"),
    cancel: cancelAccountOperation,
    openRecharge: (origin) =>
      openMetaskPage(
        origin
          ? runPageFeedback(origin)
          : {
              source: "account:recharge:settings",
              audience: { scope: "account" },
            },
        "account.recharge_open_failed",
        () => client.account.openRecharge(),
      ),
    openAccountPage: () =>
      openMetaskPage(
        { source: "account:account_page", audience: { scope: "account" } },
        "account.account_page_open_failed",
        () => client.account.openAccountPage(),
      ),
    openMembership: (origin) =>
      openMetaskPage(
        origin
          ? runPageFeedback(origin)
          : {
              source: "account:membership:model-menu",
              audience: { scope: "execution" },
            },
        "account.membership_open_failed",
        () => client.account.openMembership(),
      ),
    dismissFeedback: (key, cycle) =>
      port.current.feedback.update((state) =>
        dismissFeedback(state, key, cycle),
      ),
  };
}

/** The SDK updater's requests: the narrow port this feature uses. */
type UpdateHost = Pick<BridgeClient, "updates">;

/**
 * The updater as the account menu, About and Settings show it: the SDK's
 * latest status (null until the first one arrives, or when this page has no
 * updater), the action in flight, and the last action the SDK refused.
 *
 * One instance, held by the app layer. It also starts the background
 * download: a release that becomes available is downloaded
 * right away, except on a macOS install that needs administrator approval
 * (its status carries `authorization`), where the person starts it, and
 * except a version the person cancelled in this run. A failed download is
 * not retried until the person asks.
 */
export function useUpdates(): Updates {
  const client: UpdateHost = useHostClient();
  const [status, setStatus] = useState<UpdateStatus | null>(null);
  const [pending, setPending] = useState<UpdateAction | null>(null);
  const [refused, setRefused] = useState<UpdateAction | null>(null);
  const inFlight = useRef(false);
  const previous = useRef<UpdateStatus | null>(null);
  const cancelled = useRef(new Set<string>());

  const observe = useCallback(
    (next: UpdateStatus) => {
      const before = previous.current;
      previous.current = next;
      setStatus(next);
      if (next.state !== before?.state) setRefused(null);
      const version = next.version;
      if (
        next.state === "available" &&
        version !== null &&
        next.authorization === null &&
        !cancelled.current.has(version) &&
        (before?.state !== "available" || before.version !== version)
      )
        client.updates.download().catch(() => undefined);
    },
    [client],
  );

  useEffect(() => {
    // Without a Native bridge (a browser preview, a test without one) there
    // is no updater: nothing is subscribed or read, and the status stays
    // null, which shows no update section.
    if (!client.updates.available()) return;
    let live = true;
    const stop = client.updates.onStatus(
      (next) => {
        if (live) observe(next);
      },
      (error) => reportRendererError("error", error),
    );
    // The start-up check may have finished before this page subscribed.
    client.updates.status().then(
      (next) => {
        if (live && previous.current === null) observe(next);
      },
      () => undefined,
    );
    return () => {
      live = false;
      stop();
    };
  }, [client, observe]);

  async function act(action: UpdateAction) {
    if (inFlight.current) return;
    const version = previous.current?.version ?? null;
    inFlight.current = true;
    setPending(action);
    setRefused(null);
    // The status that follows an accepted cancel can arrive before its
    // reply: the version is set aside before the request goes out.
    if (action === "cancel" && version !== null) cancelled.current.add(version);
    try {
      if (action === "check") await client.updates.check();
      else if (action === "download") {
        if (version !== null) cancelled.current.delete(version);
        await client.updates.download();
      } else if (action === "cancel") await client.updates.cancel();
      else await client.updates.restart();
    } catch {
      if (action === "cancel" && version !== null)
        cancelled.current.delete(version);
      setRefused(action);
    } finally {
      inFlight.current = false;
      setPending(null);
    }
  }

  return {
    status,
    pending,
    refused,
    act: (action) => void act(action),
  };
}
