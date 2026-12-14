import { useCallback, useLayoutEffect, useRef, useState } from "react";
import { useHostSession, type HostFence, type HostSession } from "./host.tsx";
import { isPending } from "./pending-registry.ts";
import {
  useHostPendingEntries,
  useHostRuntime,
  type HostRuntime,
} from "./runtime.ts";

/**
 * The commands other features must see in flight (plan §6, D4): a closed
 * list, so what blocks another feature is named here, where review sees it.
 * Everything else a feature keeps to itself, in `pending`.
 */
export type HostCommandKey =
  | "account"
  | "account.cancel"
  | "models.configuration"
  | "workspace.choose"
  | `task:${string}`;

/**
 * The feedback store's types, registered by the app layer that wires the
 * command bar port (TanStack's `Register` pattern). services/react imports
 * no store, so app/provider.tsx declares them:
 *
 *     declare module "../services/react/host-command.ts" {
 *       interface HostFeedbackRegister {
 *         audience: StatusAudience;
 *         status: ShellStatus;
 *       }
 *     }
 *
 * Unregistered, they are `never`: no feedback can be asked for.
 */
export interface HostFeedbackRegister {}
type Registered<K extends string> =
  HostFeedbackRegister extends Record<K, infer T> ? T : never;
export type HostFeedbackAudience = Registered<"audience">;
export type HostFeedbackStatus = Registered<"status">;

/**
 * The command bar, as the app layer hands it to HostProvider. `begin` shows
 * an operation pending and returns how to show its result; the diagnostic
 * of that result shows only while the security epoch is still the one given.
 */
export type HostFeedbackPort = {
  begin(
    source: string,
    audience: HostFeedbackAudience,
  ): (status: HostFeedbackStatus | null, securityEpoch: string) => void;
};

export type HostCommandOptions<T> = {
  /**
   * While a call is in flight in this generation, another returns `busy`
   * without running: a call with a `key` checks that key in the shared
   * registry, one without checks this instance.
   */
  exclusive?: boolean;
  /** After a result, wait for the next committed view (always, or when). */
  refresh?: boolean | ((result: T) => boolean);
  /** After a failure, wait for the next committed view too. */
  refreshOnError?: boolean;
  /**
   * What this instance's calls belong to. Every call belongs to the
   * generation it began in; with "securityEpoch", to the security epoch it
   * began in as well, for commands about the Host content one epoch shows
   * (the account's own). When either moves, the call's result is `stale`
   * and what it holds in flight (`pending`, its key) stops counting at once,
   * as a new generation does for every call.
   */
  fence?: "generation" | "securityEpoch";
};

/** A result the caller may show: the command's own, in its generation. */
export type HostCommandResult<T> =
  | { kind: "settled"; value: T }
  | {
      kind: "failed";
      error: unknown;
      /** The security epoch moved while it ran: show no Host diagnostic. */
      securityEpochChanged: boolean;
    };

export type HostCommandOutcome<T> =
  | HostCommandResult<T>
  /** The generation changed: the caller must not touch what it shows. */
  | { kind: "stale" }
  /** `exclusive`, and one was already in flight: it did not run. */
  | { kind: "busy" }
  /** The session was unavailable: it did not run. */
  | { kind: "unavailable" };

export type HostCommandCall<T> = {
  /** Enters the shared registry while in flight (plan §6). */
  key?: HostCommandKey;
  /**
   * Command bar feedback: shown pending from the start, and settled with
   * what `settle` returns for a result. A stale outcome is not settled: the
   * generation change already reset the feedback. Busy and unavailable never
   * begin.
   */
  feedback?: {
    source: string;
    audience: HostFeedbackAudience;
    settle(result: HostCommandResult<T>): HostFeedbackStatus | null;
  };
};

export type HostCommand<T> = {
  /**
   * Runs one call. `T` bounds what this instance's calls return, as its
   * options see it; each call keeps its own result type `R`, so one instance
   * can serve several commands (a feature's `pending`, one `exclusive`).
   */
  run<R extends T>(
    call: () => Promise<R>,
    each?: HostCommandCall<R>,
  ): Promise<HostCommandOutcome<R>>;
  /** This instance has a call in flight in the current generation. */
  pending: boolean;
};

function wantsRefresh<T>(
  refresh: HostCommandOptions<T>["refresh"],
  value: T,
): boolean {
  return typeof refresh === "function" ? refresh(value) : refresh === true;
}

/**
 * Where a call counts as in flight: its generation, and the security epoch
 * when its instance is fenced by it (null otherwise).
 */
type CallFence = { generation: string; securityEpoch: string | null };

function callFence<T>(options: HostCommandOptions<T>, now: HostFence) {
  return {
    generation: now.generation,
    securityEpoch: options.fence === "securityEpoch" ? now.securityEpoch : null,
  };
}

/** Whether a call that began at `call` still belongs to the fence `now`. */
function stillCurrent(call: CallFence, now: HostFence): boolean {
  return (
    call.generation === now.generation &&
    (call.securityEpoch === null || call.securityEpoch === now.securityEpoch)
  );
}

/** The outcome of one call, judged against the fence it began in. */
async function outcomeOf<T>(
  call: () => Promise<T>,
  began: HostFence,
  fenced: CallFence,
  options: HostCommandOptions<T>,
  runtime: HostRuntime,
  refresh: HostSession["refresh"],
): Promise<HostCommandOutcome<T>> {
  const current = () => stillCurrent(fenced, runtime.fence());
  let value: T;
  try {
    value = await call();
  } catch (error) {
    if (!current()) return { kind: "stale" };
    if (options.refreshOnError) {
      await refresh().catch(() => undefined);
      if (!current()) return { kind: "stale" };
    }
    return {
      kind: "failed",
      error,
      securityEpochChanged:
        runtime.fence().securityEpoch !== began.securityEpoch,
    };
  }
  if (!current()) return { kind: "stale" };
  if (wantsRefresh(options.refresh, value)) {
    // The result is committed already: a failed refresh is the
    // connection's to report, not this command's.
    await refresh().catch(() => undefined);
    if (!current()) return { kind: "stale" };
  }
  return { kind: "settled", value };
}

/**
 * Runs Host commands for a UI, owning what every one of them needs
 * (plan §5.3): the continuation after an await belongs to the generation it
 * began in (and, `fence: "securityEpoch"`, its security epoch), and an
 * older one's result never reaches the caller (`stale`); in-flight state is
 * counted by that fence, so a new generation starts with none; the
 * committed view is awaited in the same generation; command bar
 * feedback begins and settles in pairs. It does not retry and passes the
 * Host's rejection on as `failed`.
 *
 * `run` calls `call` synchronously, so the command leaves in the same turn
 * as the event that asked for it. After the component unmounts, a running
 * call still ends its registry entry, feedback and refresh; only this
 * instance's `pending` stops updating.
 */
export function useHostCommand<T>(
  options: HostCommandOptions<T> = {},
): HostCommand<T> {
  const session = useHostSession();
  const runtime = useHostRuntime();
  const latest = useRef({ options, session });
  useLayoutEffect(() => {
    latest.current = { options, session };
  });
  // This instance's calls in flight: counted now for `exclusive`, and as
  // state, by the fence each began in, for `pending`.
  const inFlight = useRef(new Set<CallFence>());
  const [began, setBegan] = useState<readonly CallFence[]>([]);

  const run = useCallback(
    async <R extends T>(
      call: () => Promise<R>,
      each: HostCommandCall<R> = {},
    ): Promise<HostCommandOutcome<R>> => {
      const { options, session } = latest.current;
      if (session.unavailable) return { kind: "unavailable" };
      const fence = runtime.fence();
      const { key, feedback } = each;
      if (
        options.exclusive &&
        (key
          ? runtime.isPending(fence, key)
          : [...inFlight.current].some((entry) => stillCurrent(entry, fence)))
      )
        return { kind: "busy" };

      const fenced: CallFence = callFence(options, fence);
      inFlight.current.add(fenced);
      setBegan((current) => [...current, fenced]);
      if (key)
        runtime.beginPending(fenced.generation, key, fenced.securityEpoch);
      const port = feedback ? runtime.feedback() : null;
      const settle =
        port && feedback
          ? port.begin(feedback.source, feedback.audience)
          : null;
      try {
        const outcome = await outcomeOf(
          call,
          fence,
          fenced,
          options,
          runtime,
          session.refresh,
        );
        if (
          settle &&
          feedback &&
          (outcome.kind === "settled" || outcome.kind === "failed")
        )
          settle(feedback.settle(outcome), fence.securityEpoch);
        return outcome;
      } finally {
        inFlight.current.delete(fenced);
        setBegan((current) => current.filter((entry) => entry !== fenced));
        if (key)
          runtime.endPending(fenced.generation, key, fenced.securityEpoch);
      }
    },
    [runtime],
  );

  return {
    run,
    pending: began.some((entry) => stillCurrent(entry, session)),
  };
}

/**
 * Whether a registered command is in flight now, for any feature to observe
 * (TanStack's `useIsMutating({ mutationKey })`): in the current generation,
 * and for a call fenced by the security epoch, in the current one. Only
 * `run` with that `key` enters it.
 */
export function useHostCommandPending(key: HostCommandKey): boolean {
  const { generation, securityEpoch } = useHostSession();
  return isPending(useHostPendingEntries(), generation, key, securityEpoch);
}

/**
 * The same observation for a view that asks about keys it chooses as it
 * renders, many of one kind: a list of Tasks, each `task:<id>` (TanStack's
 * `useMutationState` filtered by a mutation key). The test answers for a
 * key what useHostCommandPending answers for it, and a new test comes
 * whenever what is in flight, the generation or the security epoch
 * changes, so its observer renders then.
 */
export function useHostCommandsPending(): (key: HostCommandKey) => boolean {
  const { generation, securityEpoch } = useHostSession();
  const entries = useHostPendingEntries();
  return useCallback(
    (key: HostCommandKey) => isPending(entries, generation, key, securityEpoch),
    [entries, generation, securityEpoch],
  );
}
