import { useCallback, useLayoutEffect, useRef } from "react";
import type {
  AccountCommandResult,
  AppSnapshot,
} from "../../contracts/contracts.ts";
import type { BridgeClient } from "../../services/client.ts";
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
import { accountFeedback } from "./account-feedback.ts";
import type { UpdateControls } from "./update-actions.ts";

/** The Host requests of the account: the narrow port this feature uses. */
type AccountHost = Pick<BridgeClient, "account">;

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
  openRecharge(): Promise<boolean>;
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
      const result = accountFeedback(shown);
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

  async function openAccountRecharge() {
    const outcome = await command.run(
      async () => {
        const begun = beginFeedback(
          feedbackStore.get(),
          "account:recharge",
          quietStatus("account.feedback.sending", { scope: "account" }),
        );
        write.current(() => begun.state);
        const finish = (failed: boolean) =>
          write.current((state) =>
            settleFeedback(
              state,
              begun.token,
              failed
                ? attentionStatus("account.recharge_open_failed", {
                    scope: "account",
                  })
                : null,
            ),
          );
        try {
          const result = await client.account.openRecharge();
          finish(!result.accepted);
          return result.accepted;
        } catch {
          finish(true);
          return false;
        }
      },
      { key: "account" },
    );
    return outcome.kind === "settled" && outcome.value === true;
  }

  return {
    beginLogin: () => runAccountCommand(() => client.account.beginLogin()),
    retryRefresh: () => runAccountCommand(() => client.account.retryRefresh()),
    refreshSummary: () =>
      runAccountCommand(() => client.account.refreshSummary()),
    logout: () => runAccountCommand(() => client.account.logout()),
    cancel: cancelAccountOperation,
    openRecharge: openAccountRecharge,
    dismissFeedback: (key, cycle) =>
      write.current((state) => dismissFeedback(state, key, cycle)),
  };
}

/** The Host requests of updates: the narrow port this feature uses. */
type UpdateHost = Pick<BridgeClient, "updates">;

/**
 * The update commands the account menu and About offer. Each command but
 * the website's awaits the committed view after its result, and a refresh
 * that fails fails the action. The view keeps what is in flight and resets
 * it when `disabled` or `generation` changes.
 */
export function useUpdateControls(): UpdateControls {
  const client: UpdateHost = useHostClient();
  const { unavailable, generation, refresh } = useHostSession();
  return {
    disabled: unavailable,
    generation,
    check: async () => {
      const result = await client.updates.check();
      await refresh();
      return result.outcome === "accepted";
    },
    download: async (version) => {
      const result = await client.updates.openDownload(version);
      await refresh();
      return result.outcome === "accepted";
    },
    install: async (version) => {
      const result = await client.updates.prepareInstall(version);
      await refresh();
      return result.outcome === "accepted";
    },
    cancel: async (version) => {
      const result = await client.updates.cancelInstall(version);
      await refresh();
      return result.outcome === "accepted";
    },
    restart: async (version) => {
      const result = await client.updates.restartToInstall(version);
      await refresh();
      return result.outcome === "accepted";
    },
    website: async () =>
      (await client.updates.openWebsite()).outcome === "opened",
  };
}
