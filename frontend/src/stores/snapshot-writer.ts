import type { AppSnapshot } from "../contracts/contracts.ts";

/**
 * The write side of the snapshot store, and the store itself: the module that
 * holds the value is the only one that can change it. R8 keeps this module to
 * app/; stores/snapshot.ts takes `snapshotSource`, and nothing else, from it
 * and is what every other layer reads.
 */
let accepted: AppSnapshot | null = null;
const listeners = new Set<() => void>();

function publish(next: AppSnapshot | null) {
  if (accepted === next) return;
  accepted = next;
  for (const listener of [...listeners]) listener();
}

/** The read side, for stores/snapshot.ts to export. */
export const snapshotSource = {
  get: (): AppSnapshot | null => accepted,
  subscribe(listener: () => void): () => void {
    listeners.add(listener);
    return () => {
      listeners.delete(listener);
    };
  },
};

/**
 * Called by the app layer's snapshot acceptance hub, at the step where the
 * snapshot is accepted, and on the session events that end its validity.
 */
export const snapshotWriter = {
  /** The Host snapshot the connection just delivered, as it was read. */
  accept(snapshot: AppSnapshot) {
    publish(snapshot);
  },
  /**
   * Nothing is readable: a new generation began, the security epoch replaced
   * the Host content, or the provider that owns the store left.
   */
  clear() {
    publish(null);
  },
};
