import type { NativeSdkJson } from "@native-sdk/cli";

import { commands } from "../../contracts/commands.ts";
import type {
  FileActionState,
  OutputVersionView,
} from "../../contracts/contracts.ts";
import { decodeOutputVersions } from "../../contracts/decode-contracts.ts";
import type { FileOperation } from "./files.ts";

/** Sends one Host command through the client's transport and timeout. */
type HostInvoke = (command: string, payload: NativeSdkJson) => Promise<unknown>;

/**
 * The requests of the Host's `metawork.outputs` namespace. The client
 * exposes them as `client.outputs`. Registering an output is a file
 * operation: it runs through the same runner as `metawork.files.action`, so
 * it takes its identity from the same sequence and is cancelled through
 * `metawork.files.cancelAction`.
 */
export class OutputRequests {
  readonly #invoke: HostInvoke;
  readonly #operate: FileOperation;
  constructor(invoke: HostInvoke, operate: FileOperation) {
    this.#invoke = invoke;
    this.#operate = operate;
  }
  /**
   * Every version of an output, the first one first; none once the output is
   * gone. The output is named as the conversation's list names it.
   */
  async versions(
    taskId: string,
    runId: string,
    outputId: string,
  ): Promise<OutputVersionView[]> {
    return decodeOutputVersions(
      await this.#invoke(commands.outputVersions, { taskId, runId, outputId }),
    );
  }
  /** Records one applied change of a finished Run as an output. */
  register(
    taskId: string,
    runId: string,
    changeId: string,
    signal: AbortSignal,
  ): Promise<FileActionState> {
    return this.#operate(
      commands.registerOutput,
      { taskId, runId, changeId },
      "register",
      signal,
    );
  }
}
