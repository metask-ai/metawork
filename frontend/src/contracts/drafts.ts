import {
  arrayValue,
  booleanValue,
  enumValue,
  fail,
  object,
  record,
  stringValue,
} from "./wire-codec.ts";
import {
  decodeMessageQuotes,
  maxMessageQuotes,
  type MessageQuote,
} from "./message-quotes.ts";

/**
 * Where a draft belongs. Product Control keeps every draft of one history
 * store; Task and Workspace ids are that history's.
 */
export type DraftSlot =
  | { kind: "task"; taskId: string }
  /** `project` is "unscoped" or a Workspace id. */
  | { kind: "new"; project: string }
  | { kind: "new_handoff"; operationId: string }
  | { kind: "handoff"; operationId: string };

/** A Composer draft as the Host keeps it: never with attachments. */
export type WireDraft =
  | {
      kind: "text";
      text: string;
      /** What the draft quotes, empty when nothing. */
      quotes: MessageQuote[];
      attachmentsReloadRequired: boolean;
    }
  | {
      kind: "skill";
      /** Null when the selection must be chosen again. */
      skillPolicyKey: string | null;
      skillId: string;
      invocationName: string;
      displayName: string;
      catalogRevision: string;
      selectionRevision: string;
      argumentNames: string[];
      argumentValues: string[];
      maxValues: number;
      quotes: MessageQuote[];
      attachmentsReloadRequired: boolean;
    };

export type WireDirectory =
  | { kind: "project_default" }
  | { kind: "explicit"; workspaceId: string | null };

/** The inbox message as plain text, and whether the first input quotes it. */
export type WireOriginalMessage = { text: string; included: boolean };

export type WireTaskDraft = { draft: WireDraft };

export type WireNewDraft = {
  directory: WireDirectory;
  draft: WireDraft;
  /** Only a handoff's slot quotes the inbox message. */
  originalMessage: WireOriginalMessage | null;
};

export type WireHandoffRecord = {
  source: { account: string; referenced: string; canonical: string };
  title: string | null;
  aliases: string[];
  model: { sourceId: string; modelId: string } | null;
  pendingWorkspace: string | null;
};

export type DraftValue<S extends DraftSlot> = S extends { kind: "task" }
  ? WireTaskDraft
  : S extends { kind: "new" | "new_handoff" }
    ? WireNewDraft
    : WireHandoffRecord;

export type DraftsDescription = {
  /** False when the Host cannot keep drafts; the Renderer then keeps them only in memory. */
  available: boolean;
  /** The history store's identity, which every handoff record belongs to. */
  store: string | null;
  /** The Tasks that have a draft. */
  tasks: string[];
  /** The New task slots that have a draft: "unscoped" or a Workspace id. */
  projects: string[];
  handoffs: (WireHandoffRecord & { operationId: string })[];
};

export type DraftRead<T> =
  | { state: "ready"; value: T }
  | { state: "missing" | "unavailable"; value: null };

export const draftWriteOutcomes = [
  "saved",
  "removed",
  "superseded",
  "too_large",
  "quota_exceeded",
  "busy",
  "unavailable",
  "failed",
] as const;
export type DraftWriteOutcome = (typeof draftWriteOutcomes)[number];

export const draftImportOutcomes = [
  "imported",
  "present",
  "invalid",
  "unavailable",
  "failed",
] as const;
export type DraftImportOutcome = (typeof draftImportOutcomes)[number];

const decimalId = /^[1-9][0-9]{0,19}$/;
const operationId = /^[0-9a-f]{32}$/;

function idValue(value: unknown, path: string) {
  const text = stringValue(value, path);
  if (!decimalId.test(text) || BigInt(text) > 18446744073709551615n)
    fail(path, "expected a decimal id");
  return text;
}

function optionalId(value: unknown, path: string) {
  return value === null ? null : idValue(value, path);
}

function strings(value: unknown, path: string) {
  return arrayValue(value, path, (item, at) => stringValue(item, at));
}

function draftQuotes(value: unknown, path: string) {
  const quotes = decodeMessageQuotes(value, path);
  if (quotes.length > maxMessageQuotes) fail(path, "too many quotes");
  return quotes;
}

export function decodeWireDraft(value: unknown, path: string): WireDraft {
  const kind = record(value, path).kind;
  if (kind === "text") {
    const item = object(value, path, [
      "kind",
      "text",
      "quotes",
      "attachmentsReloadRequired",
    ]);
    return {
      kind: "text",
      text: stringValue(item.text, `${path}.text`),
      quotes: draftQuotes(item.quotes, `${path}.quotes`),
      attachmentsReloadRequired: booleanValue(
        item.attachmentsReloadRequired,
        `${path}.attachmentsReloadRequired`,
      ),
    };
  }
  if (kind !== "skill") fail(`${path}.kind`, "expected text or skill");
  const item = object(value, path, [
    "kind",
    "skillPolicyKey",
    "skillId",
    "invocationName",
    "displayName",
    "catalogRevision",
    "selectionRevision",
    "argumentNames",
    "argumentValues",
    "maxValues",
    "quotes",
    "attachmentsReloadRequired",
  ]);
  const maxValues = item.maxValues;
  if (
    typeof maxValues !== "number" ||
    !Number.isInteger(maxValues) ||
    maxValues < 0
  )
    fail(`${path}.maxValues`, "expected a count");
  return {
    kind: "skill",
    skillPolicyKey:
      item.skillPolicyKey === null
        ? null
        : stringValue(item.skillPolicyKey, `${path}.skillPolicyKey`),
    skillId: stringValue(item.skillId, `${path}.skillId`),
    invocationName: stringValue(item.invocationName, `${path}.invocationName`),
    displayName: stringValue(item.displayName, `${path}.displayName`),
    catalogRevision: stringValue(
      item.catalogRevision,
      `${path}.catalogRevision`,
    ),
    selectionRevision: stringValue(
      item.selectionRevision,
      `${path}.selectionRevision`,
    ),
    argumentNames: strings(item.argumentNames, `${path}.argumentNames`),
    argumentValues: strings(item.argumentValues, `${path}.argumentValues`),
    maxValues: maxValues as number,
    quotes: draftQuotes(item.quotes, `${path}.quotes`),
    attachmentsReloadRequired: booleanValue(
      item.attachmentsReloadRequired,
      `${path}.attachmentsReloadRequired`,
    ),
  };
}

function decodeTaskDraft(value: unknown, path: string): WireTaskDraft {
  const item = object(value, path, ["draft"]);
  return { draft: decodeWireDraft(item.draft, `${path}.draft`) };
}

function decodeNewDraft(
  value: unknown,
  path: string,
  handoff: boolean,
): WireNewDraft {
  const item = object(value, path, ["directory", "draft", "originalMessage"]);
  const kind = record(item.directory, `${path}.directory`).kind;
  const directory: WireDirectory =
    kind === "project_default"
      ? (object(item.directory, `${path}.directory`, ["kind"]),
        { kind: "project_default" })
      : kind === "explicit"
        ? {
            kind: "explicit",
            workspaceId: optionalId(
              object(item.directory, `${path}.directory`, [
                "kind",
                "workspaceId",
              ]).workspaceId,
              `${path}.directory.workspaceId`,
            ),
          }
        : fail(`${path}.directory.kind`, "expected a directory kind");
  let originalMessage: WireOriginalMessage | null = null;
  if (item.originalMessage !== null) {
    if (!handoff)
      fail(`${path}.originalMessage`, "only a handoff quotes its message");
    const message = object(item.originalMessage, `${path}.originalMessage`, [
      "text",
      "included",
    ]);
    originalMessage = {
      text: stringValue(message.text, `${path}.originalMessage.text`),
      included: booleanValue(
        message.included,
        `${path}.originalMessage.included`,
      ),
    };
  }
  return {
    directory,
    draft: decodeWireDraft(item.draft, `${path}.draft`),
    originalMessage,
  };
}

function handoffFields(item: Record<string, unknown>, path: string) {
  const source = object(item.source, `${path}.source`, [
    "account",
    "referenced",
    "canonical",
  ]);
  const account = stringValue(source.account, `${path}.source.account`);
  if (!/^[0-9a-f]{64}$/.test(account))
    fail(`${path}.source.account`, "expected an account scope");
  let model: WireHandoffRecord["model"] = null;
  if (item.model !== null) {
    const value = object(item.model, `${path}.model`, ["sourceId", "modelId"]);
    model = {
      sourceId: stringValue(value.sourceId, `${path}.model.sourceId`),
      modelId: stringValue(value.modelId, `${path}.model.modelId`),
    };
  }
  return {
    source: {
      account,
      referenced: stringValue(source.referenced, `${path}.source.referenced`),
      canonical: stringValue(source.canonical, `${path}.source.canonical`),
    },
    title:
      item.title === null ? null : stringValue(item.title, `${path}.title`),
    aliases: strings(item.aliases, `${path}.aliases`),
    model,
    pendingWorkspace: optionalId(
      item.pendingWorkspace,
      `${path}.pendingWorkspace`,
    ),
  };
}

const handoffKeys = [
  "source",
  "title",
  "aliases",
  "model",
  "pendingWorkspace",
] as const;

function decodeHandoffRecord(value: unknown, path: string): WireHandoffRecord {
  return handoffFields(object(value, path, handoffKeys), path);
}

export function decodeDraftValue<S extends DraftSlot>(
  slot: S,
  value: unknown,
  path = "$.value",
): DraftValue<S> {
  switch (slot.kind) {
    case "task":
      return decodeTaskDraft(value, path) as DraftValue<S>;
    case "new":
    case "new_handoff":
      return decodeNewDraft(
        value,
        path,
        slot.kind === "new_handoff",
      ) as DraftValue<S>;
    case "handoff":
      return decodeHandoffRecord(value, path) as DraftValue<S>;
  }
}

export function decodeDraftsDescription(value: unknown): DraftsDescription {
  const item = object(value, "$", [
    "available",
    "store",
    "tasks",
    "projects",
    "handoffs",
  ]);
  const available = booleanValue(item.available, "$.available");
  const store = item.store === null ? null : stringValue(item.store, "$.store");
  if (
    available !== (store !== null) ||
    (store !== null && !operationId.test(store))
  )
    fail("$.store", "expected the history store's identity when available");
  return {
    available,
    store,
    tasks: arrayValue(item.tasks, "$.tasks", (id, at) => idValue(id, at)),
    projects: arrayValue(item.projects, "$.projects", (id, at) =>
      id === "unscoped" ? id : idValue(id, at),
    ),
    handoffs: arrayValue(item.handoffs, "$.handoffs", (entry, at) => {
      const fields = object(entry, at, ["operationId", ...handoffKeys]);
      const id = stringValue(fields.operationId, `${at}.operationId`);
      if (!operationId.test(id))
        fail(`${at}.operationId`, "expected an operation id");
      return { operationId: id, ...handoffFields(fields, at) };
    }),
  };
}

export function decodeDraftRead<S extends DraftSlot>(
  slot: S,
  value: unknown,
  requestId: string,
): DraftRead<DraftValue<S>> {
  const item = object(value, "$", ["requestId", "state", "value"]);
  if (item.requestId !== requestId) fail("$.requestId", "another request");
  const state = enumValue(item.state, "$.state", [
    "ready",
    "missing",
    "unavailable",
  ] as const);
  if (state !== "ready") {
    if (item.value !== null) fail("$.value", "expected null");
    return { state, value: null };
  }
  return { state, value: decodeDraftValue(slot, item.value) };
}

export function decodeDraftWrite(
  value: unknown,
  requestId: string,
): DraftWriteOutcome {
  const item = object(value, "$", ["requestId", "outcome"]);
  if (item.requestId !== requestId) fail("$.requestId", "another request");
  return enumValue(item.outcome, "$.outcome", draftWriteOutcomes);
}

export function decodeDraftImport(
  value: unknown,
  requestId: string,
): Map<string, DraftImportOutcome> {
  const item = object(value, "$", ["requestId", "outcomes"]);
  if (item.requestId !== requestId) fail("$.requestId", "another request");
  return new Map(
    arrayValue(item.outcomes, "$.outcomes", (entry, at) => {
      const fields = object(entry, at, ["operationId", "outcome"]);
      return [
        stringValue(fields.operationId, `${at}.operationId`),
        enumValue(fields.outcome, `${at}.outcome`, draftImportOutcomes),
      ] as const;
    }),
  );
}
