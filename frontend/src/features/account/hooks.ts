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
  AppSnapshot,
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
import {
  attentionStatus,
  beginFeedback,
  dismissFeedback,
  observeFeedback,
  quietStatus,
  settleFeedback,
  type FeedbackToken,
  type ShellStatus,
  type ShellStatusState,
} from "../../stores/feedback-state.ts";
import { feedbackStore } from "../../stores/feedback.ts";
import { useStore } from "../../stores/react/use-store.ts";
import { snapshotStore } from "../../stores/snapshot.ts";
import { desktopPlatform } from "../../platform/keyboard.ts";
import { accountFeedback } from "./account-feedback.ts";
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
 * Writes the command bar's feedback. The account's entries are the
 * account's to write; the feedback store's `update`, which only the app
 * layer holds (R8), is handed in to write them.
 */
export type AccountFeedbackWrite = (
  transition: (current: ShellStatusState) => ShellStatusState,
) => void;

/**
 * What the account's own command answers through, across the snapshots
 * that follow it: the request it is, whether its committed view is still
 * awaited, an unconfirmed outcome, whether the first snapshot of this
 * generation and security epoch was seen, the attempt its receipt named,
 * and the last recent result reported.
 */
type AccountFeedbackRequest = {
  serial: number;
  awaitingSync: boolean;
  unknown: { observation: string | null } | null;
  observed: boolean;
  attemptId: string | null;
  lastObservation: string | null;
};

function freshRequest(serial: number): AccountFeedbackRequest {
  return {
    serial,
    awaitingSync: false,
    unknown: null,
    observed: false,
    attemptId: null,
    lastObservation: null,
  };
}

/** The account's operations, for any view that offers them. */
export type AccountCommands = {
  beginLogin(): void;
  retryRefresh(): void;
  refreshSummary(): void;
  logout(): void;
  cancel(): void;
  openRecharge(): void;
  /** Opens the Metask account page, where the picture and profile change. */
  openAccountPage(): void;
  /** Dismisses the account's feedback entry `key` in the cycle shown. */
  dismissFeedback(key: string, cycle: number): void;
};

/**
 * The account's operations and their command bar feedback. One instance,
 * held by the app layer for every view that offers them: the feedback
 * follows the person's command across snapshots, wherever it was started.
 *
 * In flight, an operation holds the shared key `account`, and a
 * cancellation `account.cancel` (plan §6), which other features observe
 * with useHostCommandPending. One of each at a time. Both belong to the
 * security epoch they began in as well as their generation: a new one of
 * either ends them, and the result of one that ended so is not shown.
 */
export function useAccountCommands(
  writeFeedback: AccountFeedbackWrite,
): AccountCommands {
  const client: AccountHost = useHostClient();
  const { refresh } = useHostSession();
  const command = useHostCommand<unknown>({
    exclusive: true,
    fence: "securityEpoch",
  });
  const cancellable = useStore(
    snapshotStore,
    (snapshot) => snapshot?.account.actions.cancel ?? false,
  );
  const request = useRef(freshRequest(0));
  const write = useRef(writeFeedback);
  useLayoutEffect(() => {
    write.current = writeFeedback;
  });

  const observeAccountFeedback = useCallback(
    (account: AppSnapshot["account"], announce: boolean, force = false) => {
      if (request.current.awaitingSync) return;
      // The person's own command answers through the attempt its receipt
      // names: nothing is its result until that attempt ends, and once it
      // has ended its result is reported even when it is the failure shown
      // before.
      let shown = account;
      const requested = request.current.attemptId;
      if (requested !== null) {
        const attempt =
          account.attempt?.id === requested ? account.attempt : null;
        if (!attempt?.outcome) {
          if (announce) return;
        } else {
          request.current.attemptId = null;
          shown = {
            ...account,
            errorCode: attempt.errorCode,
            safeDiagnostic: attempt.safeDiagnostic,
          };
          force = true;
        }
      }
      const observation = JSON.stringify([
        shown.errorCode,
        shown.safeDiagnostic,
      ]);
      const unknown = request.current.unknown;
      if (unknown) {
        if (unknown.observation === null) {
          unknown.observation = observation;
          return;
        }
        if (unknown.observation === observation) return;
        // A changed recent fact is observable without attributing it to this request.
        request.current.unknown = null;
        force = true;
      }
      if (!force && request.current.lastObservation === observation) return;
      request.current.lastObservation = observation;
      const result = accountFeedback(shown, desktopPlatform());
      write.current((current) =>
        observeFeedback(
          current,
          "account:operation",
          "result",
          result
            ? attentionStatus(
                result.id,
                { scope: "account" },
                { diagnostic: result.diagnostic },
              )
            : null,
          announce,
        ),
      );
    },
    [],
  );

  // The account's step of snapshot acceptance (plan §7), as a listener of
  // the snapshot store, so it runs where the acceptance hub ran it:
  // - right after the snapshot is accepted: the store already holds it,
  //   which a command awaiting its committed view reads next;
  // - synchronously inside the acceptance, before the hub's later steps and
  //   before any render, so its feedback renders in the batch of the
  //   snapshot that caused it;
  // - the first snapshot of a generation or security epoch is observed
  //   without announcing it.
  // The store is cleared when a new generation begins or the security epoch
  // replaces the Host content; that ends the request this follows, before
  // the next snapshot. The session takes no command until that snapshot is
  // accepted, so nothing begins between the two.
  useLayoutEffect(
    () =>
      snapshotStore.subscribe(() => {
        const accepted = snapshotStore.get();
        if (!accepted) {
          request.current = freshRequest(request.current.serial + 1);
          return;
        }
        observeAccountFeedback(accepted.account, request.current.observed);
        request.current.observed = true;
      }),
    [observeAccountFeedback],
  );

  async function accountCommandCycle(
    invoke: () => Promise<AccountCommandResult>,
  ) {
    const started = ++request.current.serial;
    const epoch = feedbackStore.get().epoch;
    const current = () =>
      started === request.current.serial && epoch === feedbackStore.get().epoch;
    request.current.awaitingSync = true;
    request.current.unknown = null;
    request.current.attemptId = null;
    let token: FeedbackToken;
    function startCycle(id: ShellStatus["id"]) {
      const begun = beginFeedback(
        feedbackStore.get(),
        "account:operation",
        quietStatus(id, { scope: "account" }),
      );
      token = begun.token;
      write.current(() => begun.state);
    }
    startCycle("account.feedback.sending");
    try {
      const result = await invoke();
      if (!current()) return false;
      if (!result.accepted) {
        await refresh().catch(() => undefined);
        if (!current()) return false;
        request.current.awaitingSync = false;
        const latest = snapshotStore.get();
        if (latest) observeAccountFeedback(latest.account, false, true);
        startCycle("account.feedback.sending");
        write.current((state) =>
          settleFeedback(
            state,
            token,
            attentionStatus(
              result.errorCode === "generation_mismatch"
                ? "account.options_updated"
                : "account.command_rejected",
              { scope: "account" },
            ),
          ),
        );
        return false;
      }
      request.current.attemptId = result.attemptId;
      request.current.lastObservation = null;
      startCycle("account.feedback.received");
      try {
        await refresh();
        if (!current()) return false;
        request.current.awaitingSync = false;
        const latest = snapshotStore.get();
        if (latest) observeAccountFeedback(latest.account, true, true);
      } catch {
        // Acceptance remains acceptance. The connection owns the sync failure.
        if (current()) request.current.awaitingSync = false;
      }
      return true;
    } catch {
      if (!current()) return false;
      request.current.awaitingSync = false;
      const observedAccount = snapshotStore.get()?.account;
      request.current.unknown = {
        observation: observedAccount
          ? JSON.stringify([
              observedAccount.errorCode,
              observedAccount.safeDiagnostic,
            ])
          : request.current.lastObservation,
      };
      write.current((state) =>
        settleFeedback(
          state,
          token,
          attentionStatus("account.feedback.unknown", { scope: "account" }),
        ),
      );
      await refresh().catch(() => undefined);
      return false;
    }
  }

  function runAccountCommand(
    invoke: () => Promise<AccountCommandResult>,
    key: Extract<HostCommandKey, "account" | "account.cancel"> = "account",
  ) {
    void command.run(() => accountCommandCycle(invoke), { key });
  }

  function cancelAccountOperation() {
    if (!cancellable) return;
    runAccountCommand(() => client.account.cancelOperation(), "account.cancel");
  }

  /// A fixed Metask page the Host opens in the system browser. Nothing
  /// changes in the account; only a page that did not open says so.
  function openMetaskPage(
    page: "recharge" | "account_page",
    invoke: () => Promise<AccountCommandResult>,
  ) {
    void command.run(
      async () => {
        const begun = beginFeedback(
          feedbackStore.get(),
          `account:${page}`,
          quietStatus("account.feedback.sending", { scope: "account" }),
        );
        write.current(() => begun.state);
        const finish = (failed: boolean) =>
          write.current((state) =>
            settleFeedback(
              state,
              begun.token,
              failed
                ? attentionStatus(
                    page === "recharge"
                      ? "account.recharge_open_failed"
                      : "account.account_page_open_failed",
                    { scope: "account" },
                  )
                : null,
            ),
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
    retryRefresh: () => runAccountCommand(() => client.account.retryRefresh()),
    refreshSummary: () =>
      runAccountCommand(() => client.account.refreshSummary()),
    logout: () => runAccountCommand(() => client.account.logout()),
    cancel: cancelAccountOperation,
    openRecharge: () =>
      openMetaskPage("recharge", () => client.account.openRecharge()),
    openAccountPage: () =>
      openMetaskPage("account_page", () => client.account.openAccountPage()),
    dismissFeedback: (key, cycle) =>
      write.current((state) => dismissFeedback(state, key, cycle)),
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
