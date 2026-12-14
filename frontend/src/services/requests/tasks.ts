import type { NativeSdkJson } from "@native-sdk/cli";

import { commands } from "../../contracts/commands.ts";
import { RendererBridgeContractError } from "../../contracts/contract-error.ts";
import type {
  ApprovalMode,
  RunProcessPage,
  TaskRunInput,
  UiResponsePayload,
} from "../../contracts/contracts.ts";
import {
  assertTaskArchived,
  assertTaskFlag,
  assertUiResponseAccepted,
  decodePersistenceRecoveryResult,
  decodeTaskApprovalModeResult,
  decodeTaskCompletionSeenResult,
  decodeRunProcessPage,
  decodeSendInputResult,
  decodeTaskCompactResult,
  decodeTaskModelSelectionResult,
  decodeTaskPinnedResult,
  decodeTaskProjectResult,
} from "../../contracts/decode-contracts.ts";
import { object } from "../../contracts/wire-codec.ts";

/** Sends one Host command through the client's transport and timeout. */
type HostInvoke = (command: string, payload: NativeSdkJson) => Promise<unknown>;

/**
 * The identity of a Run process page request: this connection's generation
 * and the next request number of it. The client keeps the count, which a
 * new connection starts again, and throws when there is no connection.
 */
type ProcessRequestIdentity = () => { generation: string; requestId: string };

/**
 * The requests of the Host's `metawork.tasks` namespace (D13): what each one
 * sends and how its reply is decoded, named after its command. The client
 * exposes them as `client.tasks`; a feature takes the ones it sends as
 * `{ tasks: Pick<TaskRequests, …> }`.
 *
 * The namespace moves here in parts, with the features that send its
 * commands: the approvals' two first, then the completion receipt's, then
 * the Task list's six, then the Run's six, then the Composer's model choice.
 * The submission brings the rest from client.ts as it moves (plan §10.19). The Task panel sends none of them:
 * its requests are `metawork.files` and `metawork.outputs` (files.ts,
 * outputs.ts).
 */
export class TaskRequests {
  readonly #invoke: HostInvoke;
  readonly #processIdentity: ProcessRequestIdentity;
  constructor(invoke: HostInvoke, processIdentity: ProcessRequestIdentity) {
    this.#invoke = invoke;
    this.#processIdentity = processIdentity;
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
  async rename(taskId: string, title: string) {
    assertTaskFlag(
      await this.#invoke(commands.renameTask, { taskId, title }),
      taskId,
      "renamed",
    );
  }
  async archive(taskId: string, archived: boolean) {
    assertTaskArchived(
      await this.#invoke(commands.archiveTask, { taskId, archived }),
      taskId,
      archived,
    );
  }
  async delete(taskId: string) {
    assertTaskFlag(
      await this.#invoke(commands.deleteTask, { taskId }),
      taskId,
      "deleting",
    );
  }
  async setPinned(taskId: string, pinned: boolean) {
    return decodeTaskPinnedResult(
      await this.#invoke(commands.setTaskPinned, { taskId, pinned }),
      taskId,
    );
  }
  async setProject(taskId: string, projectId: string | null) {
    return decodeTaskProjectResult(
      await this.#invoke(commands.setTaskProject, { taskId, projectId }),
      taskId,
    );
  }
  async recoverHistory(expectedRevision: string) {
    return decodePersistenceRecoveryResult(
      await this.#invoke(commands.recoverTaskHistory, { expectedRevision }),
    );
  }
  /**
   * One page of a Run's Tool records after `afterOrder`, ending at
   * `throughOrder` when given. The response must answer this connection and
   * request; the caller compares its security epoch.
   */
  async process(
    taskId: string,
    runId: string,
    afterOrder: string,
    throughOrder?: string,
  ): Promise<RunProcessPage> {
    const key = this.#processIdentity();
    const page = decodeRunProcessPage(
      await this.#invoke(commands.readRunProcess, {
        ...key,
        taskId,
        runId,
        afterOrder,
        ...(throughOrder === undefined ? {} : { throughOrder }),
      }),
      afterOrder,
    );
    if (page.generation !== key.generation || page.requestId !== key.requestId)
      throw new RendererBridgeContractError(
        "invalid_response",
        "Tool page identity mismatch",
      );
    return page;
  }
  /**
   * Replaces one earlier message and reruns the conversation from it. The
   * text is Product's own record of that input as the user edited it: Core
   * stores a user message wrapped in the Host context block, so the message
   * at a conversation position is not what MetaWork sent, and the Renderer
   * never reads it back.
   */
  async editInput(
    operationId: string,
    taskId: string,
    runId: string,
    input: TaskRunInput,
  ) {
    return decodeSendInputResult(
      await this.#invoke(commands.editInput, {
        operationId,
        taskId,
        runId,
        input,
      }),
      taskId,
      operationId,
    );
  }
  async retryInput(
    taskId: string,
    originalOperationId: string,
    operationId: string,
  ) {
    return decodeSendInputResult(
      await this.#invoke(commands.retryInput, {
        taskId,
        originalOperationId,
        operationId,
      }),
      taskId,
    );
  }
  async discardInputRetry(taskId: string, originalOperationId: string) {
    const item = object(
      await this.#invoke(commands.discardInputRetry, {
        taskId,
        originalOperationId,
      }),
      "$",
      ["discarded"],
    );
    if (typeof item.discarded !== "boolean")
      throw new RendererBridgeContractError(
        "invalid_response",
        "Invalid input discard result",
      );
    return item.discarded;
  }
  async retrySessionClose(taskId: string, expectedBindingEpoch: string) {
    const item = object(
      await this.#invoke(commands.retrySessionClose, {
        taskId,
        expectedBindingEpoch,
      }),
      "$",
      ["accepted"],
    );
    if (typeof item.accepted !== "boolean")
      throw new RendererBridgeContractError(
        "invalid_response",
        "Invalid Session close retry result",
      );
    return item.accepted;
  }
  async compact(taskId: string, expectedBindingEpoch: string) {
    return decodeTaskCompactResult(
      await this.#invoke(commands.compact, { taskId, expectedBindingEpoch }),
      taskId,
    );
  }
  /** The model the shown Task's next Run uses, chosen in the Composer. */
  async selectModel(
    taskId: string,
    expectedSelectionRevision: string,
    targetModelRef: {
      sourceId: string;
      modelId: string;
    },
    expectedSourceGeneration: string,
    expectedCatalogGeneration: string,
  ) {
    return decodeTaskModelSelectionResult(
      await this.#invoke(commands.selectTaskModel, {
        taskId,
        expectedSelectionRevision,
        targetModelRef,
        expectedSourceGeneration,
        expectedCatalogGeneration,
      }),
      taskId,
    );
  }
}
