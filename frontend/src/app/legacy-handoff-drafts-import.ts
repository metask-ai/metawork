/**
 * Transition, registered as 交接草稿的一次性导入 in
 * docs/transition-compatibility.md: the one-time import of the inbox handoff
 * drafts that releases from 0.3.0 up to the one before Host drafts kept in
 * this WebView's localStorage: each handoff's record and its New task slot.
 * Remove when: 90 days have passed since <V>, the release that switches
 * to the release identity, and at least two public releases have shipped
 * after it.
 * Upgrading from 0.3.x after removal: install the last release before the
 * removal and open it once first.
 * Remove together: this file and its call in frontend/src/app/host-drafts.ts;
 * the Host side
 * (src/product/drafts/legacy_handoff_import.zig, whose comment lists the
 * rest); their guard entries and tests; the entry in
 * docs/transition-compatibility.md.
 * Left on users' machines after removal: the old localStorage keys in a
 * WebView profile that never ran an importing release.
 *
 * Only this file names the old keys and reads their old shapes.
 */
import type { BridgeClient } from "../services/client.ts";
import type {
  WireDraft,
  WireHandoffRecord,
  WireNewDraft,
} from "../contracts/drafts.ts";

const recordPrefix = "metawork.handoff.v1.";
const slotPrefix = "metawork.new-task-project-draft.v1.handoff.";
/** One Bridge message holds a batch, with room for its envelope. */
const maxBatchBytes = 768 * 1024;
const maxBatchItems = 128;

type Item = {
  operationId: string;
  record: WireHandoffRecord;
  content: WireNewDraft | null;
};

type Legacy = { item: Item | null; keys: string[]; storeId: string | null };

function storage(): Storage | null {
  try {
    return typeof window === "undefined" ? null : window.localStorage;
  } catch {
    return null;
  }
}

function exactKeys(value: Record<string, unknown>, keys: readonly string[]) {
  const actual = Object.keys(value).sort();
  const expected = [...keys].sort();
  return (
    actual.length === expected.length &&
    actual.every((key, index) => key === expected[index])
  );
}

const isString = (value: unknown): value is string => typeof value === "string";

/** A draft as the old release tagged it; null when it is not one. */
function legacyDraft(value: unknown): WireDraft | null {
  if (!value || typeof value !== "object") return null;
  const draft = value as Record<string, unknown>;
  const reload =
    draft.attachmentsReloadRequired === undefined
      ? false
      : draft.attachmentsReloadRequired === true
        ? true
        : null;
  if (reload === null) return null;
  const marker =
    draft.attachmentsReloadRequired === undefined
      ? []
      : ["attachmentsReloadRequired"];
  const policy = draft.skillPolicyKey === undefined ? [] : ["skillPolicyKey"];
  if (draft.kind === "text") {
    if (!exactKeys(draft, ["kind", "text", ...marker]) || !isString(draft.text))
      return null;
    return {
      kind: "text",
      text: draft.text,
      quotes: [],
      attachmentsReloadRequired: reload,
    };
  }
  if (
    draft.kind !== "skill" ||
    !exactKeys(draft, [
      "kind",
      ...policy,
      "skillId",
      "invocationName",
      "displayName",
      "catalogRevision",
      "selectionRevision",
      "argumentNames",
      "argumentValues",
      "maxValues",
      ...marker,
    ]) ||
    (draft.skillPolicyKey !== undefined && !isString(draft.skillPolicyKey)) ||
    ![
      draft.skillId,
      draft.invocationName,
      draft.displayName,
      draft.catalogRevision,
      draft.selectionRevision,
    ].every(isString) ||
    !Array.isArray(draft.argumentNames) ||
    !draft.argumentNames.every(isString) ||
    !Array.isArray(draft.argumentValues) ||
    !draft.argumentValues.every(isString) ||
    !Number.isInteger(draft.maxValues)
  )
    return null;
  return {
    kind: "skill",
    skillPolicyKey: (draft.skillPolicyKey as string | undefined) ?? null,
    skillId: draft.skillId as string,
    invocationName: draft.invocationName as string,
    displayName: draft.displayName as string,
    catalogRevision: draft.catalogRevision as string,
    selectionRevision: draft.selectionRevision as string,
    argumentNames: draft.argumentNames as string[],
    argumentValues: draft.argumentValues as string[],
    maxValues: draft.maxValues as number,
    quotes: [],
    attachmentsReloadRequired: reload,
  };
}

/** A quoted message was kept with `> ` before each of its lines. */
function withoutQuoteMarks(marked: string) {
  return marked.replace(/^> /gm, "");
}

/** One old handoff: its record and its slot, read as the release that wrote them did. */
function readLegacy(target: Storage, operationId: string): Legacy {
  const keys = [recordPrefix + operationId, slotPrefix + operationId];
  let value: Record<string, unknown>;
  try {
    value = JSON.parse(target.getItem(keys[0]) ?? "null");
  } catch {
    return { item: null, keys, storeId: null };
  }
  if (
    !value ||
    typeof value !== "object" ||
    value.operationId !== operationId ||
    !/^[0-9a-f]{32}$/.test(String(value.storeId)) ||
    !value.source ||
    typeof value.source !== "object"
  )
    return { item: null, keys, storeId: null };
  const source = value.source as Record<string, unknown>;
  const original = value.originalMessage as
    { quote?: unknown; included?: unknown } | undefined;
  const model = value.model as { sourceId?: unknown; modelId?: unknown } | null;
  if (
    !/^[0-9a-f]{64}$/.test(String(source.account)) ||
    !isString(source.referenced) ||
    !isString(source.canonical) ||
    (value.title !== undefined && !isString(value.title)) ||
    (original !== undefined &&
      (!isString(original?.quote) ||
        typeof original?.included !== "boolean")) ||
    !Array.isArray(value.aliases) ||
    !value.aliases.every(isString) ||
    (model !== null &&
      (!isString(model?.sourceId) || !isString(model?.modelId))) ||
    (value.pendingWorkspace !== null && !isString(value.pendingWorkspace))
  )
    return { item: null, keys, storeId: String(value.storeId) };
  const record: WireHandoffRecord = {
    source: {
      account: source.account as string,
      referenced: source.referenced,
      canonical: source.canonical,
    },
    title: (value.title as string | undefined) ?? null,
    aliases: value.aliases as string[],
    model: model && {
      sourceId: model.sourceId as string,
      modelId: model.modelId as string,
    },
    pendingWorkspace: value.pendingWorkspace as string | null,
  };
  let content: WireNewDraft | null = null;
  try {
    const slot = JSON.parse(target.getItem(keys[1]) ?? "null") as Record<
      string,
      unknown
    > | null;
    const directory = slot?.directory as Record<string, unknown> | undefined;
    const draft = slot && legacyDraft(slot.content);
    if (
      slot &&
      exactKeys(slot, ["directory", "content"]) &&
      draft &&
      directory &&
      (directory.kind === "project_default"
        ? exactKeys(directory, ["kind"])
        : directory.kind === "explicit" &&
          exactKeys(directory, ["kind", "workspaceId"]) &&
          (directory.workspaceId === null ||
            /^[1-9][0-9]{0,19}$/.test(String(directory.workspaceId))))
    )
      content = {
        directory:
          directory.kind === "explicit"
            ? {
                kind: "explicit",
                workspaceId: directory.workspaceId as string | null,
              }
            : { kind: "project_default" },
        draft,
        originalMessage: null,
      };
  } catch {
    // The record still goes; its text was lost with the slot.
  }
  // The quoted message now lives with the handoff's text.
  if (original)
    content = {
      directory: content?.directory ?? { kind: "project_default" },
      draft: content?.draft ?? {
        kind: "text",
        text: "",
        quotes: [],
        attachmentsReloadRequired: false,
      },
      originalMessage: {
        text: withoutQuoteMarks(original.quote as string),
        included: original.included as boolean,
      },
    };
  return {
    item: { operationId, record, content },
    keys,
    storeId: String(value.storeId),
  };
}

function forget(target: Storage, keys: readonly string[]) {
  for (const key of keys) {
    try {
      target.removeItem(key);
    } catch {
      // Left for the next connection.
    }
  }
}

/**
 * Hands the old handoff drafts to the Host once. Keys are removed after the
 * Host recorded them or already had them, and at once when they carry
 * nothing usable or belong to another history. A failure leaves them for
 * the next connection.
 */
export async function importLegacyHandoffDrafts(
  client: Pick<BridgeClient, "describeDrafts" | "importLegacyDrafts">,
): Promise<void> {
  const target = storage();
  if (!target) return;
  const operations = new Set<string>();
  for (let index = 0; index < target.length; index += 1) {
    const key = target.key(index);
    if (key?.startsWith(recordPrefix))
      operations.add(key.slice(recordPrefix.length));
    else if (key?.startsWith(slotPrefix))
      operations.add(key.slice(slotPrefix.length));
  }
  if (operations.size === 0) return;
  const description = await client.describeDrafts();
  if (!description.available || description.store === null) return;
  const batches: Legacy[][] = [[]];
  let batchBytes = 0;
  for (const operationId of operations) {
    const legacy = readLegacy(target, operationId);
    // Unreadable, or a draft of another history that could never match.
    if (!legacy.item || legacy.storeId !== description.store) {
      forget(target, legacy.keys);
      continue;
    }
    const bytes = new TextEncoder().encode(JSON.stringify(legacy.item)).length;
    if (bytes > maxBatchBytes) {
      forget(target, legacy.keys);
      continue;
    }
    let batch = batches[batches.length - 1];
    if (batch.length >= maxBatchItems || batchBytes + bytes > maxBatchBytes) {
      batch = [];
      batches.push(batch);
      batchBytes = 0;
    }
    batch.push(legacy);
    batchBytes += bytes;
  }
  for (const batch of batches) {
    if (batch.length === 0) continue;
    const outcomes = await client.importLegacyDrafts(
      batch.map((legacy) => legacy.item!),
    );
    for (const legacy of batch) {
      const outcome = outcomes.get(legacy.item!.operationId) ?? "invalid";
      if (
        outcome === "imported" ||
        outcome === "present" ||
        outcome === "invalid"
      )
        forget(target, legacy.keys);
    }
  }
}
