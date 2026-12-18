import type { NativeSdkJson } from "@native-sdk/cli";

import { commands } from "../../contracts/commands.ts";
import {
  decodeMemoryDeleteResult,
  decodeMemoryListing,
  decodeMemoryNote,
  decodeMemorySettingsResult,
  decodeMemoryUpdateResult,
  type MemoryScopeRef,
  type MemoryType,
} from "../../contracts/memory.ts";

/** Sends one Host command through the client's transport and timeout. */
type HostInvoke = (command: string, payload: NativeSdkJson) => Promise<unknown>;

/**
 * The requests of the Host's `metawork.memory` namespace: what each one
 * sends and how its reply is decoded, named after its command. The client
 * exposes them as `client.memory`; a feature takes them as
 * `Pick<BridgeClient, "memory">`.
 */
export class MemoryRequests {
  readonly #invoke: HostInvoke;
  constructor(invoke: HostInvoke) {
    this.#invoke = invoke;
  }
  /** Every scope and its files, without any note's text. */
  async read() {
    return decodeMemoryListing(await this.#invoke(commands.readMemory, {}));
  }
  async view(scope: MemoryScopeRef, file: string) {
    return decodeMemoryNote(
      await this.#invoke(commands.viewMemory, { ...scope, file }),
    );
  }
  /** Replaces a note the editor loaded at `expectedVersion`; a change made
   * since answers `conflict`. */
  async update(
    scope: MemoryScopeRef,
    file: string,
    expectedVersion: string,
    note: { type: MemoryType; description: string; text: string },
  ) {
    return decodeMemoryUpdateResult(
      await this.#invoke(commands.updateMemory, {
        ...scope,
        file,
        expectedVersion,
        ...note,
      }),
    );
  }
  async delete(scope: MemoryScopeRef, file: string, expectedVersion: string) {
    return decodeMemoryDeleteResult(
      await this.#invoke(commands.deleteMemory, {
        ...scope,
        file,
        expectedVersion,
      }),
    );
  }
  async setEnabled(enabled: boolean) {
    return decodeMemorySettingsResult(
      await this.#invoke(commands.setMemoryEnabled, { enabled }),
    );
  }
}
