import type { NativeSdkJson } from "@native-sdk/cli";

import { commands } from "../../contracts/commands.ts";
import type {
  SkillImportEffect,
  SkillImportTarget,
  SkillReader,
  SkillReadScope,
} from "../../contracts/contracts.ts";
import {
  decodeSkillCatalogRefreshResult,
  decodeSkillDetailResult,
  decodeSkillEnablementResult,
  decodeSkillExportResult,
  decodeSkillImportPreview,
  decodeSkillMutationResult,
  decodeSkillScope,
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
 * Commands that wait on the person, a native file dialog, carry no command
 * timeout.
 */
const untimed = 0;

function importTarget(target: SkillImportTarget) {
  return {
    kind: target.kind,
    workspaceId: target.kind === "project" ? target.workspaceId : null,
    expectedWorkspaceEpoch:
      target.kind === "project" ? target.workspaceEpoch : null,
    installId: target.kind === "reimport" ? target.installId : null,
  };
}

/**
 * The requests of the Host's `metawork.skills` namespace (D13): what each
 * one sends and how its reply is decoded, named after its command. The
 * client exposes them as `client.skills`; a feature takes them as
 * `Pick<BridgeClient, "skills">`. Reading a scope is ordered per reader and
 * answers null once the connection it names is gone, so it takes the
 * client's current connection generation.
 */
export class SkillRequests {
  readonly #invoke: HostInvoke;
  readonly #connectionGeneration: () => string | undefined;
  #reads: Partial<Record<SkillReader, Promise<unknown>>> = {};
  constructor(
    invoke: HostInvoke,
    connectionGeneration: () => string | undefined,
  ) {
    this.#invoke = invoke;
    this.#connectionGeneration = connectionGeneration;
  }
  readScope(
    generation: string,
    securityEpoch: string,
    reader: SkillReader,
    scope: SkillReadScope | null,
  ) {
    // Release, switch and acquire in renderer order, including across async SDK invocations.
    const next = (this.#reads[reader] ?? Promise.resolve()).then(async () => {
      if (this.#connectionGeneration() !== generation) return null;
      const result = await this.#invoke(commands.readSkillScope, {
        generation,
        securityEpoch,
        reader,
        scope:
          scope?.kind === "project" ? "workspace" : (scope?.kind ?? "closed"),
        workspaceId: scope?.kind === "project" ? scope.workspaceId : null,
        expectedWorkspaceEpoch:
          scope?.kind === "project" ? scope.workspaceEpoch : null,
      });
      return scope ? decodeSkillScope(result, scope, reader) : null;
    });
    this.#reads[reader] = next.then(
      () => {},
      () => {},
    );
    return next;
  }
  async refreshCatalog() {
    return decodeSkillCatalogRefreshResult(
      await this.#invoke(commands.refreshSkillCatalog, {}),
    );
  }
  async setEnabled(
    target:
      | {
          scope: "personal";
        }
      | {
          scope: "project";
          workspaceId: string;
          expectedWorkspaceEpoch: string;
        },
    skillPolicyKey: string,
    state: "inherit" | "enabled" | "disabled",
    expectedCatalogRevision: string,
    expectedSelectionRevision: string,
  ) {
    return decodeSkillEnablementResult(
      await this.#invoke(commands.setSkillEnabled, {
        scope: target.scope,
        workspaceId: target.scope === "project" ? target.workspaceId : null,
        expectedWorkspaceEpoch:
          target.scope === "project" ? target.expectedWorkspaceEpoch : null,
        skillPolicyKey,
        state,
        expectedCatalogRevision,
        expectedSelectionRevision,
      }),
    );
  }
  async chooseImport(kind: "package" | "directory", target: SkillImportTarget) {
    return decodeSkillImportPreview(
      await this.#invoke(
        commands.chooseSkillImport,
        { kind, target: importTarget(target) },
        untimed,
      ),
    );
  }
  async prepareImport(
    previewId: string,
    preparationRevision: string,
    target: SkillImportTarget | null,
  ) {
    return decodeSkillImportPreview(
      await this.#invoke(commands.prepareSkillImport, {
        previewId,
        preparationRevision,
        target: target === null ? null : importTarget(target),
      }),
    );
  }
  async install(
    previewId: string,
    preparationRevision: string,
    confirmation: SkillImportEffect,
  ) {
    return decodeSkillMutationResult(
      await this.#invoke(commands.installSkill, {
        previewId,
        preparationRevision,
        confirmation,
      }),
    );
  }
  async reimport(
    previewId: string,
    preparationRevision: string,
    confirmation: SkillImportEffect,
  ) {
    return decodeSkillMutationResult(
      await this.#invoke(commands.reimportSkill, {
        previewId,
        preparationRevision,
        confirmation,
      }),
    );
  }
  async uninstall(installId: string) {
    return decodeSkillMutationResult(
      await this.#invoke(commands.uninstallSkill, { installId }),
    );
  }
  async uninstallExternal(skillId: string, expectedCatalogRevision: string) {
    return decodeSkillMutationResult(
      await this.#invoke(commands.uninstallExternalSkill, {
        skillId,
        expectedCatalogRevision,
      }),
    );
  }
  async retry(installId: string) {
    return decodeSkillMutationResult(
      await this.#invoke(commands.retrySkill, { installId }),
    );
  }
  async export(installId: string) {
    return decodeSkillExportResult(
      await this.#invoke(commands.exportSkill, { installId }, untimed),
    );
  }
  async detail(installId: string) {
    return decodeSkillDetailResult(
      await this.#invoke(commands.skillDetail, { installId }),
    );
  }
}
