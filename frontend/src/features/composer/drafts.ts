import type {
  DraftSlot,
  WireDraft,
  WireNewDraft,
  WireOriginalMessage,
} from "../../contracts/drafts.ts";
import {
  composerDraftHasContent,
  draftWithoutAttachments,
  emptyComposerDraft,
  parseSlashInput,
  composerDraftWithinLimits,
  maxComposerCharacters,
  maxSkillArguments,
  maxSkillRunInputBytes,
  type ComposerDraft,
  type ComposerSkillDraft,
} from "./slash.ts";

// Product Control keeps the drafts (src/product/drafts.zig); this module
// converts between the Composer's drafts and the shape the Host keeps.
export const unscopedNewTaskDraftId = "unscoped";
export { maxComposerCharacters };
/** The text the Host keeps for one draft: twice the send limit. */
export const maxPersistedDraftTextBytes = 512 * 1024;
const maxPersistedDraftSemanticBytes =
  maxSkillRunInputBytes + maxSkillRunInputBytes;

/** Per-message allowance; other drafts and shared resource usage do not enter it. */
export function remainingAttachmentFiles(
  draft: ComposerDraft,
  maxFiles: string,
): number {
  const count = draft.kind === "multimodal" ? draft.attachments.length : 0;
  const remaining = BigInt(maxFiles) - BigInt(count);
  if (remaining <= 0n) return 0;
  return Number(remaining > 0xffff_ffffn ? 0xffff_ffffn : remaining);
}

export function newTaskDraftStorageId(
  active: boolean,
  projectId: string | null,
) {
  return active ? projectId || unscopedNewTaskDraftId : null;
}

export function newTaskDraftMoveDecision(
  source: ComposerDraft,
  target: ComposerDraft,
  sourceHasDirectory = false,
  targetHasDirectory = false,
) {
  if (!composerDraftHasContent(source) && !sourceHasDirectory)
    return "preserve_target" as const;
  if (composerDraftHasContent(target) || targetHasDirectory)
    return "preserve_both" as const;
  return "move" as const;
}

export function prepareRetryDraft(
  currentDraft: ComposerDraft,
  instruction: string,
): {
  draft: ComposerDraft;
  kind: "prepared" | "preserved" | "too_long";
} {
  if (composerDraftHasContent(currentDraft))
    return { draft: currentDraft, kind: "preserved" };
  if (!composerDraftWithinLimits({ kind: "text", text: instruction }))
    return { draft: currentDraft, kind: "too_long" };
  return {
    draft: { kind: "text", text: instruction },
    kind: "prepared",
  };
}

// Preserve an Inbox message quote alongside the handoff instruction.
export function appendHandoffQuote(
  currentDraft: ComposerDraft,
  referenceLine: string,
): {
  draft: ComposerDraft;
  kind: "prepared" | "preserved" | "too_long";
} {
  if (
    currentDraft.kind === "skill" ||
    (currentDraft.kind === "text" && parseSlashInput(currentDraft.text))
  )
    return { draft: currentDraft, kind: "preserved" };
  let text = currentDraft.text;
  if (text !== referenceLine && !text.endsWith("\n" + referenceLine))
    text = text ? text + "\n\n" + referenceLine : referenceLine;
  const draft = { ...currentDraft, text };
  if (!composerDraftWithinLimits(draft))
    return { draft: currentDraft, kind: "too_long" };
  return { draft, kind: "prepared" };
}

function utf8ByteLength(value: string) {
  return new TextEncoder().encode(value).byteLength;
}

function boundedNonEmptyString(value: string) {
  return value.length > 0 && value.length <= maxSkillRunInputBytes;
}

function skillDraftPersistable(draft: ComposerSkillDraft) {
  if (
    (draft.skillPolicyKey !== undefined &&
      !boundedNonEmptyString(draft.skillPolicyKey)) ||
    !boundedNonEmptyString(draft.skillId) ||
    !boundedNonEmptyString(draft.invocationName) ||
    !boundedNonEmptyString(draft.displayName) ||
    !boundedNonEmptyString(draft.catalogRevision) ||
    !boundedNonEmptyString(draft.selectionRevision) ||
    !Number.isInteger(draft.maxValues) ||
    draft.maxValues < 0 ||
    draft.maxValues > maxSkillArguments ||
    draft.argumentNames.length > draft.maxValues ||
    draft.argumentValues.length > maxSkillArguments ||
    !draft.argumentNames.every(boundedNonEmptyString) ||
    !draft.argumentValues.every(
      (value) => value.length <= maxComposerCharacters,
    )
  )
    return false;
  let semanticBytes = 0;
  for (const value of [
    draft.skillId,
    draft.skillPolicyKey ?? "",
    draft.invocationName,
    draft.displayName,
    draft.catalogRevision,
    draft.selectionRevision,
    ...draft.argumentNames,
    ...draft.argumentValues,
  ]) {
    semanticBytes += utf8ByteLength(value);
    if (semanticBytes > maxPersistedDraftSemanticBytes) return false;
  }
  return true;
}

/**
 * The draft as the Host keeps it, or null when it cannot be kept. Attachment
 * grants never outlive the connection: a draft with attachments is kept as
 * its text, or its Skill draft, marked for choosing the files again.
 */
export function persistedDraft(draft: ComposerDraft): WireDraft | null {
  const value =
    draft.kind === "multimodal" ? draftWithoutAttachments(draft, true) : draft;
  if (value.kind === "text")
    return utf8ByteLength(value.text) <= maxPersistedDraftTextBytes
      ? {
          kind: "text",
          text: value.text,
          attachmentsReloadRequired: value.attachmentsReloadRequired === true,
        }
      : null;
  if (value.kind !== "skill" || !skillDraftPersistable(value)) return null;
  return {
    kind: "skill",
    skillPolicyKey: value.skillPolicyKey ?? null,
    skillId: value.skillId,
    invocationName: value.invocationName,
    displayName: value.displayName,
    catalogRevision: value.catalogRevision,
    selectionRevision: value.selectionRevision,
    argumentNames: [...value.argumentNames],
    argumentValues: [...value.argumentValues],
    maxValues: value.maxValues,
    attachmentsReloadRequired: value.attachmentsReloadRequired === true,
  };
}

/** The Composer's draft for what the Host keeps. */
export function restoredDraft(wire: WireDraft): ComposerDraft {
  const marker = wire.attachmentsReloadRequired
    ? { attachmentsReloadRequired: true as const }
    : {};
  if (wire.kind === "text") return { kind: "text", text: wire.text, ...marker };
  const draft: ComposerSkillDraft = {
    kind: "skill",
    ...(wire.skillPolicyKey === null
      ? {}
      : { skillPolicyKey: wire.skillPolicyKey }),
    skillId: wire.skillId,
    invocationName: wire.invocationName,
    displayName: wire.displayName,
    catalogRevision: wire.catalogRevision,
    selectionRevision: wire.selectionRevision,
    argumentNames: wire.argumentNames,
    argumentValues: wire.argumentValues,
    maxValues: wire.maxValues,
    ...marker,
  };
  // The Composer's own limits decide what it can edit.
  return skillDraftPersistable(draft) ? draft : emptyComposerDraft();
}

export function newComposerOperationId(): string {
  return Array.from(crypto.getRandomValues(new Uint8Array(16)), (byte) =>
    byte.toString(16).padStart(2, "0"),
  ).join("");
}

export type NewTaskDirectory =
  | { kind: "project_default" }
  | { kind: "explicit"; workspaceId: string | null };
export type NewTaskDraftRecord = {
  directory: NewTaskDirectory;
  content: ComposerDraft;
  /** Only an inbox handoff's slot quotes the message. */
  originalMessage?: WireOriginalMessage;
};

/** The Task draft's slot. */
export function taskDraftSlot(taskId: string): DraftSlot {
  return { kind: "task", taskId };
}

/** A New task slot: "unscoped", a Workspace id, or `handoff.<operation>`. */
export function newTaskDraftSlot(id: string): DraftSlot {
  return id.startsWith("handoff.")
    ? { kind: "new_handoff", operationId: id.slice("handoff.".length) }
    : { kind: "new", project: id };
}

/** What the Host keeps for a New task slot; null when there is nothing. */
export function persistedNewTaskDraft(
  record: NewTaskDraftRecord,
): WireNewDraft | null | undefined {
  const draft = composerDraftHasContent(record.content)
    ? persistedDraft(record.content)
    : ({ kind: "text", text: "", attachmentsReloadRequired: false } as const);
  if (!draft) return undefined;
  if (
    !composerDraftHasContent(record.content) &&
    record.directory.kind === "project_default" &&
    !record.originalMessage
  )
    return null;
  return {
    directory: record.directory,
    draft,
    originalMessage: record.originalMessage ?? null,
  };
}

export function restoredNewTaskDraft(
  wire: WireNewDraft | null,
): NewTaskDraftRecord {
  if (!wire)
    return {
      directory: { kind: "project_default" },
      content: emptyComposerDraft(),
    };
  return {
    directory: wire.directory,
    content: restoredDraft(wire.draft),
    ...(wire.originalMessage ? { originalMessage: wire.originalMessage } : {}),
  };
}
