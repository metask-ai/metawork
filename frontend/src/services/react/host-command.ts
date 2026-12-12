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

/** The outcome of one call, judged against the generation it began in. */
async function outcomeOf<T>(
  call: () => Promise<T>,
  began: HostFence,
  options: HostCommandOptions<T>,
  runtime: HostRuntime,
  refresh: HostSession["refresh"],
): Promise<HostCommandOutcome<T>> {
  const current = () => runtime.fence().generation === began.generation;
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
 * began in, and an older one's result never reaches the caller (`stale`);
 * in-flight state is counted by generation, so a new generation starts with
 * none; the committed view is awaited in the same generation; command bar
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
  // state, by the generation each began in, for `pending`.
  const inFlight = useRef(new Map<string, number>());
  const [began, setBegan] = useState<readonly string[]>([]);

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
          ? runtime.isPending(fence.generation, key)
          : (inFlight.current.get(fence.generation) ?? 0) > 0)
      )
        return { kind: "busy" };

      inFlight.current.set(
        fence.generation,
        (inFlight.current.get(fence.generation) ?? 0) + 1,
      );
      setBegan((current) => [...current, fence.generation]);
      if (key) runtime.beginPending(fence.generation, key);
      const port = feedback ? runtime.feedback() : null;
      const settle =
        port && feedback
          ? port.begin(feedback.source, feedback.audience)
          : null;
      try {
        const outcome = await outcomeOf(
          call,
          fence,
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
        const count = inFlight.current.get(fence.generation) ?? 0;
        if (count > 1) inFlight.current.set(fence.generation, count - 1);
        else inFlight.current.delete(fence.generation);
        setBegan((current) => {
          const index = current.indexOf(fence.generation);
          return index < 0
            ? current
            : [...current.slice(0, index), ...current.slice(index + 1)];
        });
        if (key) runtime.endPending(fence.generation, key);
      }
    },
    [runtime],
  );

  return { run, pending: began.includes(session.generation) };
}

/**
 * Whether a registered command is in flight in the current generation, for
 * any feature to observe (TanStack's `useIsMutating({ mutationKey })`). Only
 * `run` with that `key` enters it.
 */
export function useHostCommandPending(key: HostCommandKey): boolean {
  const { generation } = useHostSession();
  return isPending(useHostPendingEntries(), generation, key);
}
