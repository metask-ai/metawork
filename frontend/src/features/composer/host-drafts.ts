import type {
  DraftRead,
  DraftSlot,
  DraftsDescription,
  DraftValue,
  DraftWriteOutcome,
  WireHandoffRecord,
} from "../../contracts/drafts.ts";

/** The Host commands the store uses (BridgeClient implements them). */
export type DraftHost = {
  describeDrafts(): Promise<DraftsDescription>;
  readDraft<S extends DraftSlot>(slot: S): Promise<DraftRead<DraftValue<S>>>;
  writeDraft<S extends DraftSlot>(
    slot: S,
    value: DraftValue<S> | null,
  ): Promise<DraftWriteOutcome>;
};

export type DraftTiming = {
  /** A change waits this long for the next one before it is written. */
  debounceMs: number;
  /** Continuous editing still writes at least this often. */
  maxWaitMs: number;
  /** A write the Host could not record is retried from this delay, doubling. */
  minRetryMs: number;
  maxRetryMs: number;
};

export const draftTiming: DraftTiming = {
  debounceMs: 500,
  maxWaitMs: 2000,
  minRetryMs: 1000,
  maxRetryMs: 30000,
};

type AnyValue = DraftValue<DraftSlot>;

type Entry = {
  slot: DraftSlot;
  /** What the Host holds, as far as this page knows: undefined until read. */
  stored: AnyValue | null | undefined;
  loading: boolean;
  /** The value still to be written; undefined when there is none. */
  pending: AnyValue | null | undefined;
  firstChangeAt: number;
  timer: ReturnType<typeof setTimeout> | undefined;
  writing: boolean;
  retryMs: number;
  /**
   * A submission took this slot's text: the Composer shows it empty, but the
   * Host keeps the text until the submission is accepted.
   */
  held: boolean;
  lastOutcome: DraftWriteOutcome | "rejected" | undefined;
};

export function draftSlotKey(slot: DraftSlot) {
  switch (slot.kind) {
    case "task":
      return `task:${slot.taskId}`;
    case "new":
      return `new:${slot.project}`;
    case "new_handoff":
      return `new_handoff:${slot.operationId}`;
    case "handoff":
      return `handoff:${slot.operationId}`;
  }
}

/**
 * The Renderer's view of the drafts the Host keeps. Reads happen once per
 * slot and connection; writes are debounced, one per slot at a time, the
 * newest value replacing one not sent yet. When the Host cannot keep drafts
 * the store keeps them in memory only, and the Composer works as before.
 */
export class HostDraftStore {
  /**
   * "connecting" only until the first connection answered; a later
   * reconnection keeps what is shown editable and only holds writes back.
   */
  state: "connecting" | "host" | "memory" = "connecting";
  /** Whether writes may go out on the current connection. */
  private sending = false;
  /** The page is gone: nothing more is scheduled or retried. */
  private closed = false;
  /** Changes whenever anything a reader could see changed. */
  version = 0;
  /** The history store's identity, while the Host keeps drafts. */
  storeIdentity: string | null = null;
  private readonly entries = new Map<string, Entry>();
  private known = new Set<string>();
  private connection = 0;
  private readonly listeners = new Set<() => void>();

  private host: DraftHost;
  private readonly timing: DraftTiming;
  private readonly now: () => number;

  constructor(
    host: DraftHost,
    timing: DraftTiming = draftTiming,
    now: () => number = () => Date.now(),
  ) {
    this.host = host;
    this.timing = timing;
    this.now = now;
  }

  subscribe(listener: () => void) {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  }

  private changed() {
    this.version++;
    for (const listener of this.listeners) listener();
  }

  /**
   * A new Host connection: learns which drafts exist, reads them, and sends
   * whatever this page still had to write. Values already shown stay.
   */
  async connect(host: DraftHost = this.host) {
    this.host = host;
    if (this.closed) return;
    const connection = ++this.connection;
    this.sending = false;
    let description: DraftsDescription;
    try {
      description = await host.describeDrafts();
    } catch {
      description = {
        available: false,
        store: null,
        tasks: [],
        projects: [],
        handoffs: [],
      };
    }
    if (connection !== this.connection) return;
    this.storeIdentity = description.store;
    if (!description.available) {
      this.state = "memory";
      for (const entry of this.entries.values()) this.cancel(entry);
      this.changed();
      return;
    }
    this.sending = true;
    this.known = new Set([
      ...description.tasks.map((taskId) =>
        draftSlotKey({ kind: "task", taskId }),
      ),
      ...description.projects.map((project) =>
        draftSlotKey({ kind: "new", project }),
      ),
      ...description.handoffs.flatMap(({ operationId }) => [
        draftSlotKey({ kind: "handoff", operationId }),
        draftSlotKey({ kind: "new_handoff", operationId }),
      ]),
    ]);
    for (const { operationId, ...record } of description.handoffs) {
      const entry = this.entry({ kind: "handoff", operationId });
      if (entry.pending === undefined) entry.stored = record;
    }
    this.state = "host";
    this.changed();
    // Writes this page could not finish go out on the new connection.
    for (const entry of this.entries.values())
      if (entry.pending !== undefined) this.schedule(entry, 0);
    // Every draft is read now, so a decision about one never meets a value
    // that is still on its way. There are few, and each is small.
    await Promise.all(
      [...this.known]
        .filter((key) => !key.startsWith("handoff:"))
        .map((key) => this.load(slotFromKey(key))),
    );
  }

  /**
   * The connection ended. What is shown stays editable; nothing is sent
   * until the next connection, which sends it.
   */
  disconnect() {
    this.connection++;
    this.sending = false;
    for (const entry of this.entries.values()) {
      if (entry.timer !== undefined) clearTimeout(entry.timer);
      entry.timer = undefined;
    }
  }

  private entry(slot: DraftSlot) {
    const key = draftSlotKey(slot);
    let entry = this.entries.get(key);
    if (!entry) {
      entry = {
        slot,
        stored: undefined,
        loading: false,
        pending: undefined,
        firstChangeAt: 0,
        timer: undefined,
        writing: false,
        retryMs: this.timing.minRetryMs,
        held: false,
        lastOutcome: undefined,
      };
      this.entries.set(key, entry);
    }
    return entry;
  }

  /** Whether the slot's stored value is known, so it can be shown and edited. */
  ready(slot: DraftSlot) {
    if (this.state === "memory") return true;
    if (this.state === "connecting") return false;
    const key = draftSlotKey(slot);
    const entry = this.entries.get(key);
    return (
      !this.known.has(key) ||
      entry?.pending !== undefined ||
      (entry !== undefined && entry.stored !== undefined)
    );
  }

  /**
   * The value to show: the newest one this page set, else what the Host
   * holds. Starts a read the first time a stored slot is asked for.
   */
  peek<S extends DraftSlot>(slot: S): DraftValue<S> | null {
    const key = draftSlotKey(slot);
    const entry = this.entries.get(key);
    if (entry?.pending !== undefined)
      return entry.held ? null : (entry.pending as DraftValue<S> | null);
    if (entry?.held) return null;
    if (entry && entry.stored !== undefined)
      return entry.stored as DraftValue<S> | null;
    if (this.state === "host" && this.known.has(key)) void this.load(slot);
    return null;
  }

  /** Resolves once the slot's stored value is known. */
  async load<S extends DraftSlot>(slot: S): Promise<DraftValue<S> | null> {
    const entry = this.entry(slot);
    const key = draftSlotKey(slot);
    if (
      this.state !== "host" ||
      !this.known.has(key) ||
      entry.stored !== undefined
    )
      return this.peek(slot);
    if (entry.loading) {
      await new Promise<void>((resolve) => {
        const stop = this.subscribe(() => {
          if (!entry.loading) {
            stop();
            resolve();
          }
        });
      });
      return this.peek(slot);
    }
    entry.loading = true;
    const connection = this.connection;
    try {
      const result = await this.host.readDraft(slot);
      if (connection === this.connection && entry.stored === undefined)
        entry.stored = result.state === "ready" ? result.value : null;
    } catch {
      // Unreadable now: shown as empty; a later connection reads it again.
      if (connection === this.connection && entry.stored === undefined)
        entry.stored = null;
    } finally {
      entry.loading = false;
      this.changed();
    }
    return this.peek(slot);
  }

  /**
   * Records the slot's new value; null removes it. An empty value is sent
   * at once, anything else after the debounce.
   */
  set<S extends DraftSlot>(slot: S, value: DraftValue<S> | null) {
    const entry = this.entry(slot);
    entry.held = false;
    if (entry.pending === undefined) entry.firstChangeAt = this.now();
    entry.pending = value;
    if (this.state === "memory") {
      entry.stored = value;
      entry.pending = undefined;
      this.changed();
      return;
    }
    this.changed();
    if (value === null) {
      this.schedule(entry, 0);
      return;
    }
    const waited = this.now() - entry.firstChangeAt;
    this.schedule(
      entry,
      Math.max(
        0,
        Math.min(this.timing.debounceMs, this.timing.maxWaitMs - waited),
      ),
    );
  }

  /**
   * The page is going away: whatever is still pending is sent at once, and
   * nothing is scheduled or retried after that.
   */
  close() {
    for (const entry of this.entries.values()) {
      if (entry.timer !== undefined) clearTimeout(entry.timer);
      entry.timer = undefined;
      if (entry.pending !== undefined && !entry.writing) void this.write(entry);
    }
    this.closed = true;
    this.sending = false;
  }

  /** Undoes `close` for a page that stays (React may remount effects). */
  reopen() {
    this.closed = false;
  }

  /** Sends the slot's pending value now, if it has one. */
  flush(slot?: DraftSlot) {
    const entries = slot ? [this.entry(slot)] : [...this.entries.values()];
    for (const entry of entries)
      if (entry.pending !== undefined && !entry.writing)
        this.schedule(entry, 0);
  }

  /**
   * Writes the slot's value now, past the debounce, and resolves with
   * whether the Host recorded it. Without a Host that keeps drafts the value
   * is kept in memory and counts as recorded.
   */
  async persist<S extends DraftSlot>(
    slot: S,
    value: DraftValue<S> | null,
  ): Promise<boolean> {
    if (this.state === "memory") {
      this.set(slot, value);
      return true;
    }
    if (!this.sending) return false;
    const entry = this.entry(slot);
    entry.held = false;
    entry.pending = value;
    entry.firstChangeAt = this.now();
    if (entry.timer !== undefined) clearTimeout(entry.timer);
    entry.timer = undefined;
    this.changed();
    while (entry.writing) await this.nextChange();
    if (entry.pending !== value) return false;
    await this.write(entry);
    return entry.lastOutcome === "saved" || entry.lastOutcome === "removed";
  }

  private nextChange() {
    return new Promise<void>((resolve) => {
      const stop = this.subscribe(() => {
        stop();
        resolve();
      });
    });
  }

  /**
   * A submission took the slot's content. The Composer shows it empty; the
   * Host keeps the text until `release`.
   */
  hold(slot: DraftSlot) {
    const entry = this.entry(slot);
    if (entry.timer !== undefined) clearTimeout(entry.timer);
    entry.timer = undefined;
    // Whatever was waiting is what the submission took: it is written as is.
    if (entry.pending !== null && entry.pending !== undefined)
      this.schedule(entry, 0);
    entry.held = true;
    this.changed();
  }

  /**
   * The submission ended. When it was accepted and nothing new was typed,
   * the stored text goes; otherwise the Host keeps it.
   */
  release(slot: DraftSlot, accepted: boolean) {
    const entry = this.entries.get(draftSlotKey(slot));
    if (!entry?.held) return;
    entry.held = false;
    if (accepted) this.set(slot, null);
    else this.changed();
  }

  /** Every handoff record, as this page last set it or the Host keeps it. */
  handoffRecords() {
    const records: { operationId: string; record: WireHandoffRecord }[] = [];
    for (const entry of this.entries.values()) {
      if (entry.slot.kind !== "handoff") continue;
      const value = entry.pending !== undefined ? entry.pending : entry.stored;
      if (value)
        records.push({
          operationId: entry.slot.operationId,
          record: value as WireHandoffRecord,
        });
    }
    return records;
  }

  private cancel(entry: Entry) {
    if (entry.timer !== undefined) clearTimeout(entry.timer);
    entry.timer = undefined;
    if (entry.pending !== undefined) entry.stored = entry.pending;
    entry.pending = undefined;
  }

  private schedule(entry: Entry, delayMs: number) {
    if (!this.sending || this.closed || entry.writing) return;
    if (entry.timer !== undefined) clearTimeout(entry.timer);
    entry.timer = setTimeout(() => {
      entry.timer = undefined;
      void this.write(entry);
    }, delayMs);
  }

  private async write(entry: Entry) {
    if (!this.sending || entry.writing || entry.pending === undefined) return;
    const value = entry.pending;
    const connection = this.connection;
    entry.writing = true;
    let outcome: DraftWriteOutcome | "rejected";
    try {
      outcome = await this.host.writeDraft(entry.slot, value);
    } catch {
      outcome = "rejected";
    }
    entry.writing = false;
    entry.lastOutcome = outcome;
    try {
      if (connection === this.connection) this.settle(entry, value, outcome);
    } finally {
      // Anyone waiting for this write learns it ended.
      this.changed();
    }
  }

  private settle(
    entry: Entry,
    value: AnyValue | null,
    outcome: DraftWriteOutcome | "rejected",
  ) {
    const key = draftSlotKey(entry.slot);
    if (outcome === "saved" || outcome === "removed") {
      entry.stored = value;
      if (value === null) this.known.delete(key);
      else this.known.add(key);
      entry.retryMs = this.timing.minRetryMs;
      if (entry.pending === value) entry.pending = undefined;
      else this.schedule(entry, 0);
      return;
    }
    if (outcome === "superseded") return;
    if (outcome === "busy" || outcome === "failed" || outcome === "rejected") {
      // Retry while this value is still the newest; a newer one goes sooner.
      const delay = entry.pending === value ? entry.retryMs : 0;
      entry.retryMs = Math.min(entry.retryMs * 2, this.timing.maxRetryMs);
      this.schedule(entry, delay);
      return;
    }
    // too_large, quota_exceeded or unavailable: the Host keeps what it had;
    // the Composer keeps the value in memory. A later change tries again.
    if (entry.pending === value) {
      entry.pending = undefined;
      entry.stored = value;
    } else this.schedule(entry, 0);
  }
}

function slotFromKey(key: string): DraftSlot {
  const split = key.indexOf(":");
  const kind = key.slice(0, split);
  const id = key.slice(split + 1);
  switch (kind) {
    case "task":
      return { kind: "task", taskId: id };
    case "new":
      return { kind: "new", project: id };
    case "new_handoff":
      return { kind: "new_handoff", operationId: id };
    default:
      return { kind: "handoff", operationId: id };
  }
}
