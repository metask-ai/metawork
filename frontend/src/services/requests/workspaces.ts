import type { NativeSdkJson } from "@native-sdk/cli";

import { commands } from "../../contracts/commands.ts";
import type { WorkspaceChoice } from "../../contracts/contracts.ts";
import {
  decodeAutomaticWorkspaceRootMutationResult,
  decodeCatalogRefreshResult,
  decodeProjectPinResult,
  decodeWorkspaceChoice,
  decodeWorkspaceOpenResult,
  decodeWorkspaceRemovalResult,
} from "../../contracts/decode-contracts.ts";

/**
 * Sends one Host command through the client's transport, with its command
 * timeout, or with none when `timeoutMs` is 0.
 */
type HostInvoke = (
  command: string,
  payload: NativeSdkJson,
  timeoutMs?: number,
) => Promise<unknown>;

/**
 * Native file dialogs are user-controlled modal interactions, not bounded
 * Host work: their lifetime must not be mistaken for a wedged command, so
 * the commands that open one carry no command timeout.
 */
const untimed = 0;

/**
 * The requests of the Host's `metawork.workspaces` namespace (D13): what
 * each one sends and how its reply is decoded, named after its command. The
 * client exposes them as `client.workspaces`; a feature takes them as
 * `Pick<BridgeClient, "workspaces">`.
 */
export class WorkspaceRequests {
  readonly #invoke: HostInvoke;
  constructor(invoke: HostInvoke) {
    this.#invoke = invoke;
  }
  /** Asks for a directory in a native dialog and records it as trusted. */
  async choose(): Promise<WorkspaceChoice> {
    return decodeWorkspaceChoice(
      await this.#invoke(commands.chooseWorkspace, {}, untimed),
    );
  }
  /** Asks for a directory in a native dialog and lists it as a project. */
  async addProject(): Promise<WorkspaceChoice> {
    return decodeWorkspaceChoice(
      await this.#invoke(commands.addProject, {}, untimed),
    );
  }
  async open(workspaceId: string, expectedWorkspaceEpoch: string) {
    return decodeWorkspaceOpenResult(
      await this.#invoke(commands.openWorkspace, {
        workspaceId,
        expectedWorkspaceEpoch,
      }),
    );
  }
  async remove(workspaceId: string, expectedWorkspaceEpoch: string) {
    return decodeWorkspaceRemovalResult(
      await this.#invoke(commands.removeWorkspace, {
        workspaceId,
        expectedWorkspaceEpoch,
      }),
      workspaceId,
    );
  }
  async removeProject(workspaceId: string, expectedWorkspaceEpoch: string) {
    return decodeWorkspaceRemovalResult(
      await this.#invoke(commands.removeProject, {
        workspaceId,
        expectedWorkspaceEpoch,
      }),
      workspaceId,
    );
  }
  async setProjectPinned(
    workspaceId: string,
    expectedWorkspaceEpoch: string,
    pinned: boolean,
  ) {
    return decodeProjectPinResult(
      await this.#invoke(commands.setProjectPinned, {
        workspaceId,
        expectedWorkspaceEpoch,
        pinned,
      }),
      workspaceId,
    );
  }
  /** Asks for the automatic root in a native directory picker. */
  async chooseAutomaticRoot(expectedGeneration: string) {
    return decodeAutomaticWorkspaceRootMutationResult(
      await this.#invoke(
        commands.chooseAutomaticWorkspaceRoot,
        { expectedGeneration },
        untimed,
      ),
    );
  }
  async resetAutomaticRoot(expectedGeneration: string) {
    return decodeAutomaticWorkspaceRootMutationResult(
      await this.#invoke(commands.resetAutomaticWorkspaceRoot, {
        expectedGeneration,
      }),
    );
  }
  async retryAutomaticRoot(expectedGeneration: string) {
    return decodeAutomaticWorkspaceRootMutationResult(
      await this.#invoke(commands.retryAutomaticWorkspaceRoot, {
        expectedGeneration,
      }),
    );
  }
  async refreshSkillCatalog(
    workspaceId: string,
    expectedWorkspaceEpoch: string,
  ) {
    return decodeCatalogRefreshResult(
      await this.#invoke(commands.refreshWorkspaceSkillCatalog, {
        workspaceId,
        expectedWorkspaceEpoch,
      }),
      "workspaceId",
      workspaceId,
    );
  }
}
