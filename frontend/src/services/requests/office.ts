import type { NativeSdkJson } from "@native-sdk/cli";

import { commands } from "../../contracts/commands.ts";
import type { OfficeAnswerAction } from "../../contracts/contracts.ts";
import { decodeOfficeAnswerResult } from "../../contracts/decode-contracts.ts";

/** Sends one Host command through the client's transport. */
type HostInvoke = (command: string, payload: NativeSdkJson) => Promise<unknown>;

/**
 * The requests of the Host's `metawork.office` namespace: what each one
 * sends and how its reply is decoded. The client exposes them as
 * `client.office`; a feature takes them as `Pick<BridgeClient, "office">`.
 */
export class OfficeRequests {
  readonly #invoke: HostInvoke;
  constructor(invoke: HostInvoke) {
    this.#invoke = invoke;
  }
  /**
   * The user's answer on a Task's Office card, for the component revision
   * the card showed. `text` comes with `continue` only.
   */
  async answerRequest(
    taskId: string,
    runId: string,
    revision: number,
    action: OfficeAnswerAction,
    text: string | null,
  ) {
    return decodeOfficeAnswerResult(
      await this.#invoke(commands.officeAnswerRequest, {
        taskId,
        runId,
        revision,
        action,
        text,
      }),
    );
  }
}
