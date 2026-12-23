import type { NativeSdkJson } from "@native-sdk/cli";

import { commands } from "../../contracts/commands.ts";
import { decodeAccountCommandResult } from "../../contracts/decode-contracts.ts";

/** Sends one Host command through the client's transport and timeout. */
type HostInvoke = (command: string, payload: NativeSdkJson) => Promise<unknown>;

/**
 * The requests of the Host's `metawork.account` namespace: what each
 * one sends and how its reply is decoded, named after its command. The
 * client exposes them as `client.account`; a feature takes them as
 * `Pick<BridgeClient, "account">`.
 */
export class AccountRequests {
  readonly #invoke: HostInvoke;
  constructor(invoke: HostInvoke) {
    this.#invoke = invoke;
  }
  async beginLogin() {
    return decodeAccountCommandResult(
      await this.#invoke(commands.accountBeginLogin, {}),
    );
  }
  async cancelOperation() {
    return decodeAccountCommandResult(
      await this.#invoke(commands.accountCancelOperation, {}),
    );
  }
  async retryRefresh() {
    return decodeAccountCommandResult(
      await this.#invoke(commands.accountRetryRefresh, {}),
    );
  }
  async refreshSummary() {
    return decodeAccountCommandResult(
      await this.#invoke(commands.accountRefreshSummary, {}),
    );
  }
  async openRecharge() {
    return decodeAccountCommandResult(
      await this.#invoke(commands.accountOpenRecharge, {}),
    );
  }
  async openAccountPage() {
    return decodeAccountCommandResult(
      await this.#invoke(commands.accountOpenAccountPage, {}),
    );
  }
  async openMembership() {
    return decodeAccountCommandResult(
      await this.#invoke(commands.accountOpenMembership, {}),
    );
  }
  async logout() {
    return decodeAccountCommandResult(
      await this.#invoke(commands.accountLogout, {}),
    );
  }
}
