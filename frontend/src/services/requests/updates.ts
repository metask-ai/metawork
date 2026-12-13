import type { NativeSdkJson } from "@native-sdk/cli";

import { commands } from "../../contracts/commands.ts";
import {
  decodeUpdateCommandResult,
  decodeUpdateWebsiteResult,
} from "../../contracts/decode-contracts.ts";

/** Sends one Host command through the client's transport and timeout. */
type HostInvoke = (command: string, payload: NativeSdkJson) => Promise<unknown>;

/**
 * The requests of the Host's `metawork.updates` namespace (D13): what each
 * one sends and how its reply is decoded, named after its command. The
 * client exposes them as `client.updates`; a feature takes them as
 * `Pick<BridgeClient, "updates">`.
 */
export class UpdateRequests {
  readonly #invoke: HostInvoke;
  constructor(invoke: HostInvoke) {
    this.#invoke = invoke;
  }
  async check() {
    return decodeUpdateCommandResult(
      await this.#invoke(commands.updatesCheck, {}),
    );
  }
  async openDownload(expectedVersion: string) {
    return decodeUpdateCommandResult(
      await this.#invoke(commands.updatesOpenDownload, { expectedVersion }),
    );
  }
  async prepareInstall(expectedVersion: string) {
    return decodeUpdateCommandResult(
      await this.#invoke(commands.updatesPrepareInstall, { expectedVersion }),
    );
  }
  async cancelInstall(expectedVersion: string) {
    return decodeUpdateCommandResult(
      await this.#invoke(commands.updatesCancelInstall, { expectedVersion }),
    );
  }
  async restartToInstall(expectedVersion: string) {
    return decodeUpdateCommandResult(
      await this.#invoke(commands.updatesRestartToInstall, {
        expectedVersion,
      }),
    );
  }
  async openWebsite() {
    return decodeUpdateWebsiteResult(
      await this.#invoke(commands.updatesOpenWebsite, {}),
    );
  }
}
