import { MetaWorkError } from "../contracts/metawork-error.ts";
import {
  initialViewScope,
  cloneViewScope,
  sameViewScope,
  sameViewPageScope,
  type ViewScope,
  type AppSnapshot,
} from "../contracts/contracts.ts";
import { BridgeClient } from "./client.ts";
import {
  RendererBridgeContractError,
  TaskDetailContractError,
  type RendererBridgeContractErrorCode,
} from "../contracts/contract-error.ts";

export class AppScopeSupersededError extends MetaWorkError {
  constructor() {
    super("AppScopeSupersededError", "Product consumer scope changed", true);
    this.name = "AppScopeSupersededError";
  }
}

export type AppConnectionCallbacks = {
  onSnapshot: (snapshot: AppSnapshot, generation: string) => void;
  onStatus: (status: AppConnectionStatus) => void;
  onReady: (ready: boolean) => void;
  onViewSyncFailed: (failed: boolean) => void;
  onTaskFailure?: (failure: TaskFailure | null) => void;
  onGeneration?: (generation: string) => void;
  /**
   * A fault for the log, which the window does not detail: the one that
   * began an outage of a trusted view (once per outage), a contract failure,
   * and each time the content of a Task was refused, which is once when it is
   * opened and once for every retry.
   */
  onFault?: (fault: unknown) => void;
  onSecurityInvalidated?: (securityEpoch: string, generation: string) => void;
};

export type TaskFailure = {
  taskId: string;
  phase: "recovering" | "failed" | "retrying";
};

export type AppConnectionFailure =
  | "bootstrap_failed"
  | "connection_unavailable"
  | "snapshot_sync_failed"
  | "snapshot_contract_failed";

export type AppConnectionStatus =
  | { kind: "connected"; recovered: boolean }
  | { kind: "recovering" }
  | {
      kind: "refresh_failed";
      failure: "snapshot_sync_failed";
      diagnostic: string;
    }
  | {
      kind: "connection_failed";
      failure: "bootstrap_failed" | "connection_unavailable";
      diagnostic: string;
    }
  | {
      kind: "contract_failed";
      failure:
        | "bootstrap_failed"
        | "connection_unavailable"
        | "snapshot_contract_failed";
      source:
        | "bootstrap"
        | "snapshot"
        | "revision"
        | "host_signal_ack"
        | "host_signal";
      code: RendererBridgeContractErrorCode;
      diagnostic: string;
    };

function errorText(error: unknown) {
  return error instanceof Error ? error.message : String(error);
}

type RefreshWaiter = {
  scopeBound: boolean;
  afterAttempt: number;
  resolve: () => void;
  reject: (error: unknown) => void;
};

type ConnectionReadState = {
  generation: string;
  latest: bigint;
  requested: bigint;
  attempt: number;
  failures: number;
  fault: unknown;
  confirmed: boolean;
  taskFailure: TaskFailure | null;
  isolatedTasks: Set<string>;
  timer: { id: number; retry: boolean } | null;
  waiters: Set<RefreshWaiter>;
};

const retryDelays = [100, 250, 500, 1000];
/**
 * Once a trusted view's sync failed, the connection recovers on its own:
 * after these waits, then every last one. Coming back to the window, or a
 * Host notification, tries again sooner. Renderer tests that drive a lost
 * sync by hand empty the list, which leaves an outage to explicit retries.
 */
export const outageRetryDelays: number[] = [2000, 5000, 10000, 30000];

export class AppConnection {
  private scope: ViewScope = { ...initialViewScope };
  private scopeGeneration = 0;
  private state: ConnectionReadState | null = null;
  private reading: Promise<void> | null = null;
  private recovery: Promise<void> | null = null;
  private operation = 0;
  private stopped = false;
  // Until one confirmed view exists, every failure leaves nothing trustworthy to show.
  private trusted = false;
  private contractFault: RendererBridgeContractError | null = null;
  private pendingRevision = 0n;
  private securityEpoch = 0n;
  private removeApp: (() => void) | null = null;
  private removeHostSignal: (() => void) | null = null;
  // A trusted view that lost its sync, until a recovery confirms it again.
  private outage: {
    step: number;
    timer: number | null;
    startedAt: number;
  } | null = null;

  private readonly client: BridgeClient;
  private readonly callbacks: AppConnectionCallbacks;

  constructor(client: BridgeClient, callbacks: AppConnectionCallbacks) {
    this.client = client;
    this.callbacks = callbacks;
  }

  setScope(scope: ViewScope): Promise<void> {
    if (sameViewScope(this.scope, scope)) return Promise.resolve();
    const pageChanged = !sameViewPageScope(this.scope, scope);
    this.scope = cloneViewScope(scope);
    this.scopeGeneration++;
    if (!this.state) return Promise.resolve();
    if (
      this.state.taskFailure &&
      this.scope.taskId !== this.state.taskFailure.taskId
    )
      this.setTaskFailure(this.state, null);
    if (pageChanged) {
      for (const waiter of this.state.waiters) {
        if (!waiter.scopeBound) continue;
        waiter.reject(new AppScopeSupersededError());
        this.state.waiters.delete(waiter);
      }
    }
    return this.refreshView(true);
  }

  async start() {
    if (this.stopped) throw new Error("App connection is stopped");
    if (!this.client.available()) {
      const error = new Error("App connection is unavailable");
      this.failConnection("bootstrap_failed", error);
      throw error;
    }
    this.removeApp ??= this.client.onAppRevision(
      (revision, securityEpoch) => this.notify(revision, securityEpoch),
      (error) => this.failContract("revision", error),
      // Adjunct reads (receipts, history) can see revocation before an event.
      (epoch) => {
        if (this.state && this.observeSecurityEpoch(epoch))
          this.schedule(this.state);
      },
    );
    this.removeHostSignal ??= this.client.onHostSignal(
      (signal) => {
        if (this.stopped || this.contractFault || !this.state) return;
        const state = this.state;
        const operation = this.operation;
        void this.client.acknowledgeSignal(signal.sequence).catch((error) => {
          if (operation === this.operation && state === this.state)
            this.failContract("host_signal_ack", error);
        });
      },
      (error) => this.failContract("host_signal", error),
    );
    try {
      await this.recover(false, false);
    } catch (error) {
      // Unmount during bootstrap is cleanup, not a new visible failure.
      if (!this.stopped) throw error;
    }
  }

  retry(options: { replaceConnection?: boolean } = {}) {
    return this.recover(true, options.replaceConnection ?? false);
  }

  /**
   * The person is back, or the Host spoke: an outage tries again now rather
   * than at its next wait, unless an attempt began within the first wait.
   */
  resume() {
    const outage = this.outage;
    if (
      !outage ||
      !outageRetryDelays.length ||
      this.stopped ||
      this.contractFault ||
      this.recovery
    )
      return;
    if (Date.now() - outage.startedAt < outageRetryDelays[0]) return;
    if (outage.timer !== null) window.clearTimeout(outage.timer);
    outage.timer = null;
    outage.step = 0;
    this.recoverQuietly();
  }

  retryTask(taskId: string) {
    const state = this.state;
    if (
      !state ||
      !this.active(state) ||
      this.recovery ||
      state.taskFailure?.taskId !== taskId ||
      state.taskFailure.phase !== "failed"
    )
      return;
    // Fence a reduced read already in flight, keeping the same consumer scope.
    this.scopeGeneration++;
    this.setTaskFailure(state, { taskId, phase: "retrying" });
    this.schedule(state);
  }

  /** Leaving a failed page clears its UI, but must not restart background reads. */
  isTaskIsolated(taskId: string) {
    return this.state?.isolatedTasks.has(taskId) ?? false;
  }

  private setTaskFailure(
    state: ConnectionReadState,
    failure: TaskFailure | null,
  ) {
    if (state.taskFailure === failure) return;
    state.taskFailure = failure;
    this.callbacks.onTaskFailure?.(failure);
  }

  // Command reconciliation waits for a fresh installed view of the current
  // consumer scope. Paging/navigation may replace that scope while it waits.
  refresh(): Promise<void> {
    return this.refreshView(false);
  }

  private refreshView(scopeBound: boolean): Promise<void> {
    if (this.stopped)
      return Promise.reject(new Error("App connection is stopped"));
    if (this.contractFault) return Promise.reject(this.contractFault);
    const state = this.state;
    if (!state)
      return Promise.reject(new Error("App connection is disconnected"));
    if (state.fault) return Promise.reject(state.fault);
    return this.requestView(state, scopeBound);
  }

  private requestView(
    state: ConnectionReadState,
    scopeBound: boolean,
  ): Promise<void> {
    const pending = new Promise<void>((resolve, reject) => {
      state.waiters.add({
        scopeBound,
        afterAttempt: state.attempt,
        resolve,
        reject,
      });
    });
    // An explicit refresh can skip notification coalescing, but shares backoff.
    if (state.timer && !state.timer.retry) this.clearTimer(state);
    this.schedule(state);
    return pending;
  }

  async stop() {
    if (this.stopped) return;
    this.stopped = true;
    this.operation++;
    this.endOutage();
    this.removeApp?.();
    this.removeHostSignal?.();
    this.removeApp = this.removeHostSignal = null;
    await this.disconnectCurrent(new Error("App connection is stopped"));
  }

  private active(state: ConnectionReadState) {
    return (
      !this.stopped &&
      this.state === state &&
      !state.fault &&
      !this.contractFault
    );
  }

  private observeSecurityEpoch(securityEpoch: string) {
    if (this.stopped || BigInt(securityEpoch) <= this.securityEpoch)
      return false;
    this.securityEpoch = BigInt(securityEpoch);
    const state = this.state;
    if (!state) return true;
    if (state.latest > state.requested) state.requested = state.latest;
    state.latest = -1n;
    this.callbacks.onReady(false);
    state.isolatedTasks.clear();
    this.setTaskFailure(state, null);
    this.callbacks.onSecurityInvalidated?.(securityEpoch, state.generation);
    return true;
  }

  private notify(revision: string, securityEpoch: string) {
    if (this.stopped) return;
    const epoch = BigInt(securityEpoch);
    if (epoch < this.securityEpoch) return;
    this.observeSecurityEpoch(securityEpoch);
    if (this.contractFault) return;
    const value = BigInt(revision);
    if (value > this.pendingRevision) this.pendingRevision = value;
    if (this.outage) this.resume();
    const state = this.state;
    if (!state) return;
    if (value > state.requested) state.requested = value;
    this.schedule(state, 32);
  }

  private needsRead(state: ConnectionReadState) {
    return (
      state.waiters.size > 0 ||
      state.requested > state.latest ||
      state.taskFailure?.phase === "recovering" ||
      state.taskFailure?.phase === "retrying"
    );
  }

  private schedule(state: ConnectionReadState, delay = 0, retry = false) {
    if (
      !this.active(state) ||
      !this.needsRead(state) ||
      state.timer ||
      this.reading
    )
      return;
    if (delay > 0) {
      state.timer = {
        retry,
        id: window.setTimeout(() => {
          state.timer = null;
          this.schedule(state);
        }, delay),
      };
      return;
    }
    // Register before any client/callback can synchronously finish or re-enter.
    const reading = Promise.resolve().then(() => this.read(state));
    this.reading = reading;
    void reading.finally(() => {
      if (this.reading !== reading) return;
      this.reading = null;
      const current = this.state;
      if (current) this.schedule(current);
    });
  }

  private async read(state: ConnectionReadState) {
    if (!this.active(state)) return;
    const target =
      state.requested > state.latest ? state.requested : state.latest;
    const scopeGeneration = this.scopeGeneration;
    const securityAtStart = this.securityEpoch;
    let readEpoch = securityAtStart;
    // Check the generation before consuming any evidence from this read.
    // Even a superseded page can revoke content in the current generation.
    const observeEpoch = (epoch: string) => {
      if (this.state !== state) return;
      readEpoch = BigInt(epoch);
      this.observeSecurityEpoch(epoch);
    };
    const scope = cloneViewScope(this.scope);
    const failure = state.taskFailure;
    if (failure && failure.phase !== "retrying") {
      scope.taskId = null;
      scope.beforeRunId = null;
    }
    const attempt = ++state.attempt;
    try {
      const next = await this.client.fetchSnapshot(scope, observeEpoch);
      observeEpoch(next.securityEpoch);
      if (!this.active(state) || scopeGeneration !== this.scopeGeneration)
        return;
      if (readEpoch < this.securityEpoch) {
        if (securityAtStart !== this.securityEpoch) return;
        throw new RendererBridgeContractError(
          "invalid_response",
          "Host returned a revoked Product security epoch",
        );
      }
      const revision = BigInt(next.revision);
      if (revision < target)
        throw new Error("Host returned a stale App revision");
      if (failure && failure !== state.taskFailure) return;
      state.latest = revision;
      state.failures = 0;
      if (scope.taskId !== null) state.isolatedTasks.delete(scope.taskId);
      if (state.isolatedTasks.size) {
        const listed = new Set(next.taskIndex.map((task) => task.id));
        for (const id of state.isolatedTasks)
          if (!listed.has(id)) state.isolatedTasks.delete(id);
      }
      this.callbacks.onSnapshot(next, state.generation);
      if (!this.active(state) || scopeGeneration !== this.scopeGeneration)
        return;
      if (failure?.phase === "recovering")
        this.setTaskFailure(state, { taskId: failure.taskId, phase: "failed" });
      else if (failure?.phase === "retrying") this.setTaskFailure(state, null);
      for (const waiter of state.waiters) {
        if (waiter.afterAttempt < attempt) {
          state.waiters.delete(waiter);
          waiter.resolve();
        }
      }
      if (state.confirmed) {
        this.callbacks.onViewSyncFailed(false);
        this.callbacks.onReady(true);
      }
    } catch (error) {
      if (error instanceof TaskDetailContractError)
        observeEpoch(error.securityEpoch);
      if (
        !this.active(state) ||
        scopeGeneration !== this.scopeGeneration ||
        (securityAtStart !== this.securityEpoch &&
          readEpoch !== this.securityEpoch)
      )
        return;
      this.callbacks.onReady(false);
      if (
        error instanceof TaskDetailContractError &&
        state.confirmed &&
        !this.recovery &&
        scope.taskId === error.taskId &&
        BigInt(error.securityEpoch) === securityAtStart &&
        BigInt(error.revision) >= target
      ) {
        this.callbacks.onFault?.(error);
        // No part of this read committed. A fresh global read must stand on
        // its own and cannot acknowledge waiters for the rejected scope.
        if (BigInt(error.revision) > state.requested)
          state.requested = BigInt(error.revision);
        this.rejectWaiters(state, error);
        state.isolatedTasks.add(error.taskId);
        this.setTaskFailure(state, {
          taskId: error.taskId,
          phase: "recovering",
        });
        return;
      }
      if (error instanceof RendererBridgeContractError) {
        this.failContract("snapshot", error);
        return;
      }
      const delay =
        failure?.phase === "recovering"
          ? undefined
          : retryDelays[state.failures++];
      if (delay === undefined) {
        state.fault = error;
        this.rejectWaiters(state, error);
        if (!this.recovery) this.failRefresh(error);
      } else {
        // Keep a demand even if a malformed/stale response had no newer notification.
        // The timer belongs to this shared retry chain, not to any single waiter.
        state.timer = {
          retry: true,
          id: window.setTimeout(() => {
            state.timer = null;
            this.schedule(state);
          }, delay),
        };
      }
    }
  }

  private recover(
    recovered: boolean,
    replace: boolean,
    quiet = false,
  ): Promise<void> {
    if (this.stopped)
      return Promise.reject(new Error("App connection is stopped"));
    if (this.recovery) return this.recovery;
    const operation = ++this.operation;
    const pending = Promise.resolve().then(async () => {
      this.checkOperation(operation);
      // Startup is connecting, not recovering an existing view; an outage's
      // own attempts say nothing until they succeed.
      if (recovered && !quiet) this.callbacks.onStatus({ kind: "recovering" });
      this.callbacks.onReady(false);
      if (!replace && this.state && !this.contractFault) {
        const state = this.state;
        state.fault = null;
        state.failures = 0;
        try {
          await this.requestView(state, false);
          this.checkOperation(operation);
          // A retained generation is already confirmed; an unconfirmed one needs ping.
          if (!state.confirmed) await this.confirm(state, operation, recovered);
          else {
            this.endOutage();
            this.callbacks.onViewSyncFailed(false);
            this.callbacks.onReady(true);
            this.callbacks.onStatus({ kind: "connected", recovered });
          }
          return;
        } catch (error) {
          this.checkOperation(operation);
          if (error instanceof RendererBridgeContractError) throw error;
        }
      }
      await this.disconnectCurrent(
        new Error("App connection generation was replaced"),
      );
      this.checkOperation(operation);
      this.contractFault = null;
      let generation: string;
      this.securityEpoch = 0n;
      try {
        generation = await this.client.connect();
      } catch (error) {
        this.checkOperation(operation);
        if (error instanceof RendererBridgeContractError)
          this.failContract("bootstrap", error);
        else
          this.failConnection(
            recovered ? "connection_unavailable" : "bootstrap_failed",
            error,
          );
        throw error;
      }
      if (this.stopped || operation !== this.operation || this.contractFault) {
        await this.client.disconnect(generation).catch(() => undefined);
        this.checkOperation(operation);
        throw this.contractFault;
      }
      const state: ConnectionReadState = {
        generation,
        latest: 0n,
        requested: this.pendingRevision,
        attempt: 0,
        failures: 0,
        fault: null,
        confirmed: false,
        taskFailure: null,
        isolatedTasks: new Set(),
        timer: null,
        waiters: new Set(),
      };
      this.state = state;
      this.callbacks.onGeneration?.(generation);
      try {
        await this.requestView(state, false);
        await this.confirm(state, operation, recovered);
      } catch (error) {
        if (operation !== this.operation || this.stopped) throw error;
        if (!(error instanceof RendererBridgeContractError))
          this.failConnection(
            recovered ? "connection_unavailable" : "bootstrap_failed",
            error,
          );
        await this.disconnectCurrent(error);
        throw error;
      }
    });
    this.recovery = pending;
    void pending
      .finally(() => {
        if (this.recovery === pending) this.recovery = null;
        // A recovery that failed, the person's or the outage's own, leaves
        // the outage waiting for its next attempt.
        if (this.outage) this.scheduleOutageRetry();
      })
      .catch(() => undefined);
    return pending;
  }

  /** A trusted view lost its sync: it recovers on its own from now on. */
  private beginOutage(fault: unknown) {
    if (this.stopped || this.contractFault || !this.trusted) return;
    if (!this.outage) {
      this.outage = { step: 0, timer: null, startedAt: Date.now() };
      this.callbacks.onFault?.(fault);
    }
    this.scheduleOutageRetry();
  }

  private scheduleOutageRetry() {
    const outage = this.outage;
    if (
      !outage ||
      !outageRetryDelays.length ||
      outage.timer !== null ||
      this.recovery ||
      this.stopped ||
      this.contractFault
    )
      return;
    const delay =
      outageRetryDelays[Math.min(outage.step, outageRetryDelays.length - 1)];
    outage.step++;
    outage.timer = window.setTimeout(() => {
      outage.timer = null;
      if (this.outage === outage) this.recoverQuietly();
    }, delay);
  }

  private recoverQuietly() {
    if (this.outage) this.outage.startedAt = Date.now();
    void this.recover(true, false, true).catch(() => undefined);
  }

  private endOutage() {
    if (this.outage?.timer != null) window.clearTimeout(this.outage.timer);
    this.outage = null;
  }

  private checkOperation(operation: number) {
    if (this.stopped) throw new Error("App connection is stopped");
    if (this.operation !== operation)
      throw new Error("App connection generation was replaced");
  }

  private async confirm(
    state: ConnectionReadState,
    operation: number,
    recovered: boolean,
  ) {
    try {
      await this.client.ping();
    } catch (error) {
      this.checkOperation(operation);
      if (this.state === state && error instanceof RendererBridgeContractError)
        this.failContract("bootstrap", error);
      throw error;
    }
    this.checkOperation(operation);
    if (!this.active(state))
      throw (
        this.contractFault ??
        state.fault ??
        new Error("App connection generation was replaced")
      );
    state.confirmed = true;
    this.trusted = true;
    this.endOutage();
    this.callbacks.onViewSyncFailed(false);
    this.callbacks.onReady(true);
    this.callbacks.onStatus({ kind: "connected", recovered });
  }

  private clearTimer(state: ConnectionReadState) {
    if (state.timer) window.clearTimeout(state.timer.id);
    state.timer = null;
  }

  private rejectWaiters(state: ConnectionReadState, error: unknown) {
    this.clearTimer(state);
    for (const waiter of state.waiters) waiter.reject(error);
    state.waiters.clear();
  }

  private async disconnectCurrent(error: unknown) {
    const state = this.state;
    if (!state) return;
    this.state = null;
    this.pendingRevision = 0n;
    this.setTaskFailure(state, null);
    this.rejectWaiters(state, error);
    this.callbacks.onGeneration?.("0");
    this.callbacks.onReady(false);
    await this.client.disconnect(state.generation).catch(() => undefined);
  }

  private failContract(
    source: Extract<AppConnectionStatus, { kind: "contract_failed" }>["source"],
    error: unknown,
  ) {
    if (this.stopped || this.contractFault) return;
    const fault =
      error instanceof RendererBridgeContractError
        ? error
        : new RendererBridgeContractError("invalid_response", errorText(error));
    this.contractFault = fault;
    this.endOutage();
    this.callbacks.onFault?.(fault);
    if (this.state) {
      this.state.fault = fault;
      this.rejectWaiters(this.state, fault);
    }
    this.callbacks.onViewSyncFailed(true);
    this.callbacks.onReady(false);
    this.callbacks.onStatus({
      kind: "contract_failed",
      source,
      code: fault.code,
      diagnostic: errorText(fault),
      failure:
        source === "bootstrap" || !this.trusted
          ? "bootstrap_failed"
          : source === "snapshot"
            ? "snapshot_contract_failed"
            : "connection_unavailable",
    });
  }

  private failRefresh(error: unknown) {
    this.callbacks.onViewSyncFailed(true);
    this.callbacks.onStatus({
      kind: "refresh_failed",
      failure: "snapshot_sync_failed",
      diagnostic: errorText(error),
    });
    this.beginOutage(error);
  }

  private failConnection(
    failure: "bootstrap_failed" | "connection_unavailable",
    error: unknown,
  ) {
    if (this.stopped) return;
    this.callbacks.onViewSyncFailed(true);
    this.callbacks.onReady(false);
    this.callbacks.onStatus({
      kind: "connection_failed",
      failure,
      diagnostic: errorText(error),
    });
    if (failure === "connection_unavailable") this.beginOutage(error);
  }
}
