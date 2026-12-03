import type {
  SkillImportPreview,
  SkillImportTarget,
  SkillImportEffect,
} from "@renderer/bridge/contracts.ts";
import {
  LocalSkillError,
  readLocalSkill,
  type LocalSkillSource,
} from "./local-skill-import.ts";
export type StagedSkill = LocalSkillSource & {
  installId: string | null;
  effect: SkillImportEffect;
};
let sequence = 0;
let choosing = false;
const sources = new Map<string, StagedSkill>();
export const getLocalSkillSource = (id: string) => sources.get(id);
export const discardLocalSkillSource = (id: string) => sources.delete(id);
export async function stageLocalSkillImport(
  files: readonly File[],
  kind: "package" | "directory",
  target: SkillImportTarget,
  existingInstallId: (name: string) => string | null,
): Promise<SkillImportPreview> {
  try {
    const source = await readLocalSkill(files, kind);
    const installId =
      target.kind === "reimport"
        ? target.installId
        : existingInstallId(source.invocationName);
    const effect = installId ? "update" : "create";
    const previewId = String(++sequence);
    sources.set(previewId, { ...source, installId, effect });
    return {
      status: "prepared",
      operationId: previewId,
      previewId,
      preparationRevision: "1",
      scope: { kind: "personal", workspaceId: null, workspaceEpoch: null },
      effect,
      installId,
      definition: source.definition,
      blocker: null,
      sourceKind: kind === "package" ? "local_package" : "local_directory",
      invocationName: source.invocationName,
      displayName: source.invocationName,
      description: source.description,
      fileCount: source.fileCount,
      totalBytes: source.totalBytes,
    };
  } catch (error) {
    return {
      status: "rejected",
      reason:
        error instanceof LocalSkillError ? error.reason : "source_unavailable",
    };
  }
}
export function chooseLocalSkillImport(
  kind: "package" | "directory",
  target: SkillImportTarget,
  existingInstallId: (name: string) => string | null,
): Promise<SkillImportPreview> {
  if (choosing) return Promise.resolve({ status: "cancelled" });
  choosing = true;
  return new Promise((resolve) => {
    const input = document.createElement("input");
    input.type = "file";
    input.hidden = true;
    input.dataset.skillImport = kind;
    if (kind === "directory") {
      input.multiple = true;
      input.setAttribute("webkitdirectory", "");
    } else input.accept = ".skill,.zip";
    const finish = (value: SkillImportPreview) => {
      choosing = false;
      input.remove();
      resolve(value);
    };
    input.oncancel = () => finish({ status: "cancelled" });
    input.onchange = async () => {
      const files = Array.from(input.files ?? []);
      if (!files.length) {
        finish({ status: "cancelled" });
        return;
      }
      input.remove();
      finish(
        await stageLocalSkillImport(files, kind, target, existingInstallId),
      );
    };
    document.body.append(input);
    try {
      input.click();
    } catch {
      finish({ status: "rejected", reason: "source_unavailable" });
    }
  });
}
