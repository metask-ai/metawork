import {
  arrayValue,
  booleanValue,
  enumValue,
  fail,
  numberValue,
  object,
  record,
  stringValue,
} from "./wire-codec.ts";

/** What a note is about (docs/requirements.md, 记忆). */
export const memoryTypes = [
  "user",
  "feedback",
  "project",
  "reference",
] as const;
export type MemoryType = (typeof memoryTypes)[number];

/** Why a file in a memory scope is not a note. */
export const memoryUnreadableReasons = [
  "invalid_name",
  "invalid_format",
  "too_large",
  "read_failed",
] as const;
export type MemoryUnreadableReason = (typeof memoryUnreadableReasons)[number];

/** A memory scope as the Host names it in requests. */
export type MemoryScopeRef =
  | { scope: "global"; projectKey: null }
  | { scope: "project"; projectKey: string };

/**
 * One file of a scope. A note's text never comes in the listing; Settings
 * asks for one note at a time.
 */
export type MemoryEntry = { file: string; version: string } & (
  | {
      state: "ready";
      id: string;
      type: MemoryType;
      description: string;
      updated: string;
    }
  /** Holds a credential: shown only as such, and only deletable. */
  | { state: "contains_credential" }
  | { state: "unreadable"; reason: MemoryUnreadableReason }
);

export type MemoryScopeView = MemoryScopeRef & {
  /** The user no longer has an entry for this project. */
  projectRemoved: boolean;
  /** A project's name and folder from its `scope.json`, when readable. */
  name: string | null;
  root: string | null;
  entries: MemoryEntry[];
};

export type MemoryListing =
  | { state: "unavailable" }
  | {
      state: "ready";
      enabled: boolean;
      /** `default` and `unreadable` apply the product default. */
      settings: "saved" | "default" | "unreadable";
      limits: { descriptionBytes: number; textBytes: number };
      scopes: MemoryScopeView[];
    };

export type MemoryNoteView =
  | {
      outcome: "ready";
      version: string;
      type: MemoryType;
      description: string;
      text: string;
      updated: string;
    }
  | { outcome: "unreadable"; reason: MemoryUnreadableReason }
  | { outcome: "missing" | "contains_credential" | "unavailable" };

export const memoryFieldDefects = [
  "description_empty",
  "description_too_long",
  "description_not_one_line",
  "text_empty",
  "text_too_long",
  "invalid_utf8",
] as const;
export type MemoryFieldDefect = (typeof memoryFieldDefects)[number];

export type MemoryUpdateResult =
  | { outcome: "saved" | "conflict"; version: string }
  | { outcome: "invalid"; field: MemoryFieldDefect }
  | {
      outcome:
        | "missing"
        | "not_editable"
        | "contains_credential"
        | "unavailable"
        | "failed"
        | "outcome_unknown";
    };

export type MemoryDeleteResult =
  | { outcome: "conflict"; version: string }
  | {
      outcome:
        "deleted" | "missing" | "unavailable" | "failed" | "outcome_unknown";
    };

export type MemorySettingsResult = {
  outcome: "saved" | "unavailable" | "failed";
};

function version(value: unknown, path: string) {
  const text = stringValue(value, path);
  if (!/^[0-9a-f]{16}$/.test(text)) fail(path, "expected a note version");
  return text;
}

function projectKey(value: unknown, path: string) {
  const text = stringValue(value, path);
  if (!/^[0-9a-f]{32}$/.test(text)) fail(path, "expected a project key");
  return text;
}

function timestamp(value: unknown, path: string) {
  const text = stringValue(value, path);
  if (!/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/.test(text))
    fail(path, "expected a UTC timestamp");
  return text;
}

function positiveLimit(value: unknown, path: string) {
  const limit = numberValue(value, path);
  if (!Number.isSafeInteger(limit) || limit <= 0)
    fail(path, "expected a positive byte limit");
  return limit;
}

function nullableString(value: unknown, path: string) {
  return value === null ? null : stringValue(value, path);
}

function decodeEntry(value: unknown, path: string): MemoryEntry {
  const state = enumValue(record(value, path).state, `${path}.state`, [
    "ready",
    "contains_credential",
    "unreadable",
  ] as const);
  if (state === "ready") {
    const item = object(value, path, [
      "file",
      "version",
      "state",
      "id",
      "type",
      "description",
      "updated",
    ]);
    return {
      file: stringValue(item.file, `${path}.file`),
      version: version(item.version, `${path}.version`),
      state,
      id: stringValue(item.id, `${path}.id`),
      type: enumValue(item.type, `${path}.type`, memoryTypes),
      description: stringValue(item.description, `${path}.description`),
      updated: timestamp(item.updated, `${path}.updated`),
    };
  }
  if (state === "unreadable") {
    const item = object(value, path, ["file", "version", "state", "reason"]);
    return {
      file: stringValue(item.file, `${path}.file`),
      version: version(item.version, `${path}.version`),
      state,
      reason: enumValue(item.reason, `${path}.reason`, memoryUnreadableReasons),
    };
  }
  const item = object(value, path, ["file", "version", "state"]);
  return {
    file: stringValue(item.file, `${path}.file`),
    version: version(item.version, `${path}.version`),
    state,
  };
}

function decodeScope(value: unknown, path: string): MemoryScopeView {
  const item = object(value, path, [
    "scope",
    "projectKey",
    "projectRemoved",
    "name",
    "root",
    "entries",
  ]);
  const projectRemoved = booleanValue(
    item.projectRemoved,
    `${path}.projectRemoved`,
  );
  const scope = enumValue(item.scope, `${path}.scope`, [
    "global",
    "project",
  ] as const);
  const name = nullableString(item.name, `${path}.name`);
  const root = nullableString(item.root, `${path}.root`);
  const entries = arrayValue(item.entries, `${path}.entries`, decodeEntry);
  if (scope === "global") {
    if (
      item.projectKey !== null ||
      name !== null ||
      root !== null ||
      projectRemoved
    )
      fail(path, "the global scope has no project");
    return { scope, projectKey: null, projectRemoved, name, root, entries };
  }
  if ((name === null) !== (root === null))
    fail(path, "a project's name and folder come together");
  return {
    scope,
    projectKey: projectKey(item.projectKey, `${path}.projectKey`),
    projectRemoved,
    name,
    root,
    entries,
  };
}

export function decodeMemoryListing(value: unknown): MemoryListing {
  const state = enumValue(record(value, "$").state, "$.state", [
    "ready",
    "unavailable",
  ] as const);
  if (state === "unavailable") {
    object(value, "$", ["state"]);
    return { state };
  }
  const item = object(value, "$", [
    "state",
    "enabled",
    "settings",
    "limits",
    "scopes",
  ]);
  const limits = object(item.limits, "$.limits", [
    "descriptionBytes",
    "textBytes",
  ]);
  const scopes = arrayValue(item.scopes, "$.scopes", decodeScope);
  if (scopes[0]?.scope !== "global")
    fail("$.scopes", "the global scope comes first");
  return {
    state,
    enabled: booleanValue(item.enabled, "$.enabled"),
    settings: enumValue(item.settings, "$.settings", [
      "saved",
      "default",
      "unreadable",
    ] as const),
    limits: {
      descriptionBytes: positiveLimit(
        limits.descriptionBytes,
        "$.limits.descriptionBytes",
      ),
      textBytes: positiveLimit(limits.textBytes, "$.limits.textBytes"),
    },
    scopes,
  };
}

export function decodeMemoryNote(value: unknown): MemoryNoteView {
  const outcome = enumValue(record(value, "$").outcome, "$.outcome", [
    "ready",
    "unreadable",
    "missing",
    "contains_credential",
    "unavailable",
  ] as const);
  if (outcome === "ready") {
    const item = object(value, "$", [
      "outcome",
      "version",
      "type",
      "description",
      "text",
      "updated",
    ]);
    return {
      outcome,
      version: version(item.version, "$.version"),
      type: enumValue(item.type, "$.type", memoryTypes),
      description: stringValue(item.description, "$.description"),
      text: stringValue(item.text, "$.text"),
      updated: timestamp(item.updated, "$.updated"),
    };
  }
  if (outcome === "unreadable") {
    const item = object(value, "$", ["outcome", "reason"]);
    return {
      outcome,
      reason: enumValue(item.reason, "$.reason", memoryUnreadableReasons),
    };
  }
  object(value, "$", ["outcome"]);
  return { outcome };
}

export function decodeMemoryUpdateResult(value: unknown): MemoryUpdateResult {
  const outcome = enumValue(record(value, "$").outcome, "$.outcome", [
    "saved",
    "conflict",
    "invalid",
    "missing",
    "not_editable",
    "contains_credential",
    "unavailable",
    "failed",
    "outcome_unknown",
  ] as const);
  if (outcome === "saved" || outcome === "conflict") {
    const item = object(value, "$", ["outcome", "version"]);
    return { outcome, version: version(item.version, "$.version") };
  }
  if (outcome === "invalid") {
    const item = object(value, "$", ["outcome", "field"]);
    return {
      outcome,
      field: enumValue(item.field, "$.field", memoryFieldDefects),
    };
  }
  object(value, "$", ["outcome"]);
  return { outcome };
}

export function decodeMemoryDeleteResult(value: unknown): MemoryDeleteResult {
  const outcome = enumValue(record(value, "$").outcome, "$.outcome", [
    "conflict",
    "deleted",
    "missing",
    "unavailable",
    "failed",
    "outcome_unknown",
  ] as const);
  if (outcome === "conflict") {
    const item = object(value, "$", ["outcome", "version"]);
    return { outcome, version: version(item.version, "$.version") };
  }
  object(value, "$", ["outcome"]);
  return { outcome };
}

export function decodeMemorySettingsResult(
  value: unknown,
): MemorySettingsResult {
  const item = object(value, "$", ["outcome"]);
  return {
    outcome: enumValue(item.outcome, "$.outcome", [
      "saved",
      "unavailable",
      "failed",
    ] as const),
  };
}
