import type { NativeSdkJson } from "@native-sdk/cli";

import { commands } from "../../contracts/commands.ts";
import type { ScheduledTaskMutation } from "../../contracts/contracts.ts";
import {
  assertScheduledTaskDeleted,
  decodePersistenceRecoveryResult,
  decodeScheduledTaskEnabledResult,
  decodeScheduledTaskMutationResult,
  decodeScheduledTaskRunResult,
} from "../../contracts/decode-contracts.ts";

/** Sends one Host command through the client's transport and timeout. */
type HostInvoke = (command: string, payload: NativeSdkJson) => Promise<unknown>;

/**
 * The requests of the Host's `metawork.scheduledTasks` namespace (D13): what
 * each one sends and how its reply is decoded, named after its command. The
 * client exposes them as `client.scheduledTasks`; a feature takes them as
 * `Pick<BridgeClient, "scheduledTasks">`.
 */
export class ScheduledTaskRequests {
  readonly #invoke: HostInvoke;
  constructor(invoke: HostInvoke) {
    this.#invoke = invoke;
  }
  async create(input: ScheduledTaskMutation) {
    return decodeScheduledTaskMutationResult(
      await this.#invoke(commands.createScheduledTask, input),
    );
  }
  async update(
    scheduledTaskId: string,
    expectedEpoch: string,
    input: ScheduledTaskMutation,
  ) {
    return decodeScheduledTaskMutationResult(
      await this.#invoke(commands.updateScheduledTask, {
        scheduledTaskId,
        expectedEpoch,
        ...input,
      }),
      scheduledTaskId,
    );
  }
  async setEnabled(
    scheduledTaskId: string,
    expectedEpoch: string,
    enabled: boolean,
  ) {
    return decodeScheduledTaskEnabledResult(
      await this.#invoke(commands.setScheduledTaskEnabled, {
        scheduledTaskId,
        expectedEpoch,
        enabled,
      }),
      scheduledTaskId,
    );
  }
  async runNow(scheduledTaskId: string, expectedEpoch: string) {
    return decodeScheduledTaskRunResult(
      await this.#invoke(commands.runScheduledTaskNow, {
        scheduledTaskId,
        expectedEpoch,
      }),
      scheduledTaskId,
    );
  }
  async delete(scheduledTaskId: string, expectedEpoch: string) {
    assertScheduledTaskDeleted(
      await this.#invoke(commands.deleteScheduledTask, {
        scheduledTaskId,
        expectedEpoch,
      }),
      scheduledTaskId,
    );
  }
  async recoverStore(expectedRevision: string) {
    return decodePersistenceRecoveryResult(
      await this.#invoke(commands.recoverScheduledTaskStore, {
        expectedRevision,
      }),
    );
  }
}
