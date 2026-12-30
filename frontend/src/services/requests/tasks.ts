import type { NativeSdkJson } from "@native-sdk/cli";

import { commands } from "../../contracts/commands.ts";
import { RendererBridgeContractError } from "../../contracts/contract-error.ts";
import type {
  ApprovalMode,
  HandoffCreate,
  HandoffSource,
  InputDelivery,
  ModelRef,
  NewTaskModelSelectionIntent,
  ReasoningEffort,
  RunProcessPage,
  SharedMessagesPage,
  SharedTaskAction,
  TaskRunInput,
  TaskWorkspaceIntent,
  UiResponsePayload,
} from "../../contracts/contracts.ts";
import {
  assertHandoffSaved,
  assertTaskArchived,
  assertTaskFlag,
  assertUiResponseAccepted,
  decodeHandoffReceipt,
  decodeHandoffSessions,
  decodeInsertInputResult,
  decodeInterruptInputResult,
  decodePersistenceRecoveryResult,
  decodeTaskApprovalModeResult,
  decodeTaskCompletionSeenResult,
  decodeRunProcessPage,
  decodeSharedMessagesPage,
  decodeSharedTaskActionResult,
  decodeSendInputResult,
  decodeTaskCompactResult,
  decodeTaskCreateResult,
  decodeTaskModelSelectionResult,
  decodeTaskReasoningEffortResult,
  decodeTaskPinnedResult,
  decodeTaskProjectResult,
  decodeWithdrawInputResult,
  decodeStopInputResult,
  decodeTurnStartAnswerResult,
  decodeDeleteInputResult,
  decodeExecutionRestartResult,
} from "../../contracts/decode-contracts.ts";
import { object } from "../../contracts/wire-codec.ts";

/** Sends one Host command through the client's transport and timeout. */
type HostInvoke = (
  command: string,
  payload: NativeSdkJson,
  /** Waits this long for the answer where a command's usual limit is less. */
  atLeastMs?: number,
) => Promise<unknown>;

/**
 * Host keeps a model or effort choice for up to 10 seconds until the history can
 * take it (src/product/control/model_choices.zig), and answers it then.
 */
const modelChoiceTimeoutMs = 20_000;

/**
 * The identity of a Run process page request: this connection's generation
 * and the next request number of it. The client keeps the count, which a
 * new connection starts again, and throws when there is no connection.
 */
type ProcessRequestIdentity = () => { generation: string; requestId: string };

/**
 * The requests of the Host's `metawork.tasks` namespace: what each one
 * sends and how its reply is decoded, named after its command. The client
 * exposes them as `client.tasks`; a feature takes the ones it sends as
 * `{ tasks: Pick<TaskRequests, …> }`.
 *
 * The namespace moved here in parts, with the features that send its
 * commands: the approvals' two first, then the completion receipt's, then
 * the Task list's six, then the Run's six, then the Composer's model choice,
 * then the submission's: the creation, the input, the stop and the inbox
 * handoff's three. The Task panel sends none of them: its
 * requests are `metawork.files` and `metawork.outputs` (files.ts,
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
  /** Which shared conversations are in sight: the Host watches those. */
  async watchShared(taskId: string | null, rows: string[]) {
    await this.#invoke(commands.watchSharedTasks, { taskId, rows });
  }
  /** False when the Task shares no conversation any more. */
  async actOnShared(taskId: string, action: SharedTaskAction) {
    return decodeSharedTaskActionResult(
      await this.#invoke(commands.actOnSharedTask, { taskId, action }),
      taskId,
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
  async retrySharedDeletion(taskId: string) {
    assertTaskFlag(
      await this.#invoke(commands.retrySharedDeletion, { taskId }),
      taskId,
      "retried",
    );
  }
  async keepUnshared(taskId: string) {
    assertTaskFlag(
      await this.#invoke(commands.keepTaskUnshared, { taskId }),
      taskId,
      "kept",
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
  /** One page of what others wrote, of the version the view names. */
  async sharedMessages(
    taskId: string,
    version: number,
    from: number,
  ): Promise<SharedMessagesPage> {
    const key = this.#processIdentity();
    const page = decodeSharedMessagesPage(
      await this.#invoke(commands.readSharedMessages, {
        ...key,
        taskId,
        version,
        from,
      }),
      from,
    );
    if (page.generation !== key.generation || page.requestId !== key.requestId)
      throw new RendererBridgeContractError(
        "invalid_response",
        "Shared messages page identity mismatch",
      );
    return page;
  }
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
      await this.#invoke(
        commands.selectTaskModel,
        {
          taskId,
          expectedSelectionRevision,
          targetModelRef,
          expectedSourceGeneration,
          expectedCatalogGeneration,
        },
        modelChoiceTimeoutMs,
      ),
      taskId,
    );
  }
  /**
   * The effort of the shown Task's next Run, chosen for `modelRef`: Host
   * refuses it once that Run uses another model.
   */
  async setReasoningEffort(
    taskId: string,
    modelRef: ModelRef,
    reasoningEffort: ReasoningEffort,
  ) {
    return decodeTaskReasoningEffortResult(
      await this.#invoke(
        commands.setTaskReasoningEffort,
        {
          taskId,
          modelRef,
          reasoningEffort,
        },
        modelChoiceTimeoutMs,
      ),
      taskId,
    );
  }
  /**
   * Creates a Task for the new task's draft; an inbox handoff's creation
   * carries its source and the record it was kept under.
   */
  async create(
    workspace: TaskWorkspaceIntent,
    modelSelection: NewTaskModelSelectionIntent,
    expectedSkillCatalogRevision: string | null,
    expectedSkillSelectionRevision: string | null,
    approvalMode: ApprovalMode,
    projectId: string | null,
    handoff?: HandoffCreate,
  ) {
    return decodeTaskCreateResult(
      await this.#invoke(commands.createTask, {
        ...(handoff ? { handoff } : {}),
        workspace,
        projectId,
        modelSelection,
        expectedSkillCatalogRevision,
        expectedSkillSelectionRevision,
        approvalMode,
      }),
    );
  }
  /**
   * `delivery` is the user's choice while a Run is running: wait for the
   * next Run, or be inserted into this one.
   */
  async sendInput(
    operationId: string,
    taskId: string,
    input: TaskRunInput,
    delivery: InputDelivery,
  ) {
    return decodeSendInputResult(
      await this.#invoke(commands.sendInput, {
        operationId,
        taskId,
        input,
        delivery,
      }),
      taskId,
      operationId,
    );
  }
  /** Asks for a queued message to join the Run in flight. */
  async insertInput(taskId: string, operationId: string) {
    return decodeInsertInputResult(
      await this.#invoke(commands.insertInput, { taskId, operationId }),
      taskId,
      operationId,
    );
  }
  /** Asks for a queued message to go next, in place of `runId`. */
  async interruptWithInput(taskId: string, runId: string, operationId: string) {
    return decodeInterruptInputResult(
      await this.#invoke(commands.interruptWithInput, {
        taskId,
        runId,
        operationId,
      }),
      taskId,
      operationId,
    );
  }
  /**
   * Takes a queued message back to edit it: the Host keeps it as stopped,
   * with its one resend, until the composer has it (#701).
   */
  async stopInput(taskId: string, operationId: string) {
    return decodeStopInputResult(
      await this.#invoke(commands.stopInput, { taskId, operationId }),
      taskId,
      operationId,
    );
  }
  async answerTurnStart(
    taskId: string,
    operationId: string,
    revision: string,
    answer: "retry" | "continue_without",
  ) {
    return decodeTurnStartAnswerResult(
      await this.#invoke(commands.answerTurnStart, {
        taskId,
        operationId,
        revision,
        answer,
      }),
      taskId,
      operationId,
    );
  }
  /** Deletes a queued message. */
  async withdrawInput(taskId: string, operationId: string) {
    return decodeWithdrawInputResult(
      await this.#invoke(commands.withdrawInput, { taskId, operationId }),
      taskId,
      operationId,
    );
  }
  /** Deletes a message the user stopped before it started (#701). */
  async deleteInput(
    taskId: string,
    operationId: string,
    options?: { returnedToDraft?: boolean },
  ) {
    return decodeDeleteInputResult(
      await this.#invoke(commands.deleteInput, {
        taskId,
        operationId,
        ...(options?.returnedToDraft ? { returnedToDraft: true } : {}),
      }),
      taskId,
      operationId,
    );
  }
  /**
   * Retries or continues the ended turn `sourceRunId` (#701). A retry sends
   * its failed request again, and its `text` is null; a continue's `text` is
   * the message the user sees, in the interface language. The same action
   * repeated for the same turn is answered with the one it already started.
   */
  async recover(
    operationId: string,
    taskId: string,
    sourceRunId: string,
    request:
      { action: "retry"; text: null } | { action: "continue"; text: string },
  ) {
    return decodeSendInputResult(
      await this.#invoke(commands.recoverRun, {
        operationId,
        taskId,
        sourceRunId,
        ...request,
      }),
      taskId,
    );
  }
  /** Lets the execution process start again; continues no Task. */
  async restartExecution() {
    return decodeExecutionRestartResult(
      await this.#invoke(commands.restartExecution, {}),
    );
  }
  /**
   * Stops `taskId`. Every queued message stays in the record as stopped,
   * each with its own resend; none goes back to a draft.
   */
  async stop(taskId: string) {
    const item = object(await this.#invoke(commands.stop, { taskId }), "$", [
      "taskId",
      "stopRequested",
    ]);
    if (item.taskId !== taskId || item.stopRequested !== true)
      throw new RendererBridgeContractError(
        "invalid_response",
        "Invalid task stop result",
      );
  }
  /** Whether the goal goes on, or is gone; false when that was not offered. */
  async controlGoal(
    taskId: string,
    action: "resume" | "end",
  ): Promise<boolean> {
    const item = object(
      await this.#invoke(commands.controlGoal, { taskId, action }),
      "$",
      ["taskId", "accepted"],
    );
    if (item.taskId !== taskId || typeof item.accepted !== "boolean")
      throw new RendererBridgeContractError(
        "invalid_response",
        "Invalid goal result",
      );
    return item.accepted;
  }
  /** The work sessions an inbox Task is linked to. */
  async handoffSessions(binding: string, account: string, referenced: string) {
    return decodeHandoffSessions(
      await this.#invoke(commands.taskHandoff, {
        action: "list",
        binding,
        account,
        referenced,
      }),
    );
  }
  /** The Task a handoff's creation made, if the Host made one. */
  async reconcileHandoff({ source, operationId, storeId }: HandoffCreate) {
    const { binding, account, referenced } = source;
    return decodeHandoffReceipt(
      await this.#invoke(commands.taskHandoff, {
        action: "reconcile",
        binding,
        account,
        referenced,
        operationId,
        storeId,
      }),
    );
  }
  async changeHandoff(
    source: HandoffSource,
    storeId: string,
    action: "link" | "prefer" | "unlink",
    taskId: string,
  ) {
    assertHandoffSaved(
      await this.#invoke(commands.taskHandoff, {
        ...source,
        storeId,
        action,
        taskId,
      }),
    );
  }
}
