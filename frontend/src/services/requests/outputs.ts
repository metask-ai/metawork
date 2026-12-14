import { commands } from "../../contracts/commands.ts";
import type { FileActionState } from "../../contracts/contracts.ts";
import type { FileOperation } from "./files.ts";

/**
 * The requests of the Host's `metawork.outputs` namespace (D13). The client
 * exposes them as `client.outputs`. Registering an output is a file
 * operation: it runs through the same runner as `metawork.files.action`, so
 * it takes its identity from the same sequence and is cancelled through
 * `metawork.files.cancelAction`.
 */
export class OutputRequests {
  readonly #operate: FileOperation;
  constructor(operate: FileOperation) {
    this.#operate = operate;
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
