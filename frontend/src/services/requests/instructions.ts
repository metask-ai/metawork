import type { NativeSdkJson } from "@native-sdk/cli";

import { commands } from "../../contracts/commands.ts";
import {
  decodeGlobalInstructions,
  decodeGlobalInstructionsSaveResult,
} from "../../contracts/decode-contracts.ts";

/** Sends one Host command through the client's transport and timeout. */
type HostInvoke = (command: string, payload: NativeSdkJson) => Promise<unknown>;

/**
 * The requests of the Host's `metawork.instructions` namespace (D13): what
 * each one sends and how its reply is decoded, named after its command. The
 * client exposes them as `client.instructions`; a feature takes them as
 * `Pick<BridgeClient, "instructions">`.
 */
export class InstructionRequests {
  readonly #invoke: HostInvoke;
  constructor(invoke: HostInvoke) {
    this.#invoke = invoke;
  }
  async readGlobal() {
    return decodeGlobalInstructions(
      await this.#invoke(commands.readGlobalInstructions, {}),
    );
  }
  /** Replaces the global instructions file when it still has the revision
   * the editor loaded; an outside change answers `conflict`. */
  async saveGlobal(expectedRevision: string, text: string) {
    return decodeGlobalInstructionsSaveResult(
      await this.#invoke(commands.saveGlobalInstructions, {
        expectedRevision,
        text,
      }),
    );
  }
}
