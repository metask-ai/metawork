import type { AppSnapshot } from "../contracts/contracts.ts";
import { snapshotSource } from "./snapshot-writer.ts";

/**
 * The Host snapshot the Renderer last accepted, as an external store: the
 * snapshot exactly as the connection delivered it, for the current
 * generation and security epoch, or null before the first one and after
 * either changes. Code that must see the latest value after an await reads
 * `snapshotStore.get()`. Only the app layer writes it, through
 * stores/snapshot-writer.ts (R8).
 */
export const snapshotStore: {
  get(): AppSnapshot | null;
  subscribe(listener: () => void): () => void;
} = snapshotSource;
