import type { NativeSdkJson } from "@native-sdk/cli";

import { commands } from "../../contracts/commands.ts";
import type {
  ApprovalMode,
  UiResponsePayload,
} from "../../contracts/contracts.ts";
import {
  assertUiResponseAccepted,
  decodeTaskApprovalModeResult,
  decodeTaskCompletionSeenResult,
} from "../../contracts/decode-contracts.ts";

/** Sends one Host command through the client's transport and timeout. */
type HostInvoke = (command: string, payload: NativeSdkJson) => Promise<unknown>;

/**
 * The requests of the Host's `metawork.tasks` namespace (D13): what each one
 * sends and how its reply is decoded, named after its command. The client
 * exposes them as `client.tasks`; a feature takes the ones it sends as
 * `{ tasks: Pick<TaskRequests, …> }`.
 *
 * The namespace moves here in parts, with the features that send its
 * commands: the approvals' two first, then the completion receipt's. The
 * Task list, the Run and the Composer bring theirs from client.ts as they
 * move (plan §10.1).
 */
export class TaskRequests {
  readonly #invoke: HostInvoke;
  constructor(invoke: HostInvoke) {
    this.#invoke = invoke;
  }
  async setApprovalMode(
    taskId: string,
    targetMode: ApprovalMode,
    expectedBindingEpoch: string,
    expectedApprovalRevision: string,
  ) {
    return decodeTaskApprovalModeResult(
      await this.#invoke(commands.setApprovalMode, {
        taskId,
        targetMode,
        expectedBindingEpoch,
        expectedApprovalRevision,
      }),
      taskId,
    );
  }
  async markCompletionSeen(taskId: string, runId: string) {
    return decodeTaskCompletionSeenResult(
      await this.#invoke(commands.markTaskCompletionSeen, { taskId, runId }),
      taskId,
      runId,
    );
  }
  async respondUi(
    taskId: string,
    runId: string,
    requestId: string,
    response: UiResponsePayload,
  ) {
    assertUiResponseAccepted(
      await this.#invoke(commands.respondUi, {
        taskId,
        runId,
        requestId,
        ...response,
      }),
      taskId,
      runId,
      requestId,
    );
  }
}
