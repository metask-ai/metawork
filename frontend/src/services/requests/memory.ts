import type { NativeSdkJson } from "@native-sdk/cli";

import { commands } from "../../contracts/commands.ts";
import {
  decodeMemorySettingsResult,
  decodeMemorySwitch,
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
  /** Whether memory is on; no note crosses. */
  async read() {
    return decodeMemorySwitch(await this.#invoke(commands.readMemory, {}));
  }
  async setEnabled(enabled: boolean) {
    return decodeMemorySettingsResult(
      await this.#invoke(commands.setMemoryEnabled, { enabled }),
    );
  }
}
