// ManageMemory as the Host presents it: the tool card's reading of the
// Host's result. A write's result carries the note as the Memory store
// wrote it, so the card shows what was stored, never the call's arguments.
import {
  arrayValue,
  enumValue,
  exactKeys,
  fail,
  numberValue,
  record,
  stringValue,
} from "./wire-codec.ts";

export const memoryActions = [
  "list",
  "view",
  "save",
  "update",
  "delete",
] as const;
export const memoryScopes = ["global", "project"] as const;
export const memoryNoteTypes = [
  "user",
  "feedback",
  "project",
  "reference",
] as const;

export type MemoryScopeName = (typeof memoryScopes)[number];
export type MemoryNoteType = (typeof memoryNoteTypes)[number];

/** A note's content, as the store holds it. */
export type MemoryNoteContent = {
  type: MemoryNoteType;
  description: string;
  text: string;
};

export type MemoryToolResult =
  | { status: "listed"; scope: MemoryScopeName; count: number }
  | {
      status: "viewed";
      scope: MemoryScopeName;
      id: string;
      description: string;
    }
  | {
      status: "saved" | "updated" | "deleted";
      scope: MemoryScopeName;
      /** The project's name, for a project scope. */
      project: string | null;
      id: string;
      /** Null once deleted. */
      version: string | null;
      /** What the note now says, or what a delete removed; null for a
       * removed file whose content may not be shown. */
      note: MemoryNoteContent | null;
    }
  | { status: "refused"; reason: string; message: string }
  | { status: "invalid"; message: string };

export type MemoryToolPresentation = {
  kind: "memory";
  action: (typeof memoryActions)[number];
  result: MemoryToolResult | null;
};

type JsonObject = Record<string, unknown>;

/** Exactly `required` and any of `optional`, nothing else. */
function fields(
  value: unknown,
  path: string,
  required: readonly string[],
  optional: readonly string[],
): JsonObject {
  const item = record(value, path);
  exactKeys(
    item,
    path,
    required.concat(optional.filter((key) => Object.hasOwn(item, key))),
  );
  return item;
}

function decodeContent(
  item: JsonObject,
  path: string,
): MemoryNoteContent | null {
  if (!Object.hasOwn(item, "description")) return null;
  return {
    type: enumValue(item.type, `${path}.type`, memoryNoteTypes),
    description: stringValue(item.description, `${path}.description`),
    text: stringValue(item.text, `${path}.text`),
  };
}

/** The key a write's result names its note by, for each writing action. */
const writtenKeys = {
  save: "saved",
  update: "updated",
  delete: "deleted",
} as const;

/** The Host's result for a call of `action`, which decides its shape. */
export function decodeMemoryToolResult(
  text: string,
  path: string,
  action: (typeof memoryActions)[number],
): MemoryToolResult | null {
  let value: unknown;
  try {
    value = JSON.parse(text);
  } catch {
    return null;
  }
  const item = record(value, path);
  if (Object.hasOwn(item, "status")) {
    const status = stringValue(item.status, `${path}.status`);
    if (status === "refused") {
      exactKeys(item, path, ["status", "reason", "message"]);
      return {
        status,
        reason: stringValue(item.reason, `${path}.reason`),
        message: stringValue(item.message, `${path}.message`),
      };
    }
    if (status === "invalid") {
      exactKeys(item, path, ["status", "message"]);
      return { status, message: stringValue(item.message, `${path}.message`) };
    }
    return null;
  }
  switch (action) {
    case "list": {
      if (!Object.hasOwn(item, "notes")) return null;
      exactKeys(item, path, ["scope", "notes", "count", "limit"]);
      arrayValue(item.notes, `${path}.notes`, (entry, at) =>
        fields(
          entry,
          at,
          ["id", "type", "description", "updated_at", "version"],
          [],
        ),
      );
      return {
        status: "listed",
        scope: enumValue(item.scope, `${path}.scope`, memoryScopes),
        count: numberValue(item.count, `${path}.count`),
      };
    }
    case "view": {
      if (!Object.hasOwn(item, "text")) return null;
      exactKeys(item, path, [
        "scope",
        "id",
        "type",
        "description",
        "updated_at",
        "version",
        "text",
      ]);
      return {
        status: "viewed",
        scope: enumValue(item.scope, `${path}.scope`, memoryScopes),
        id: stringValue(item.id, `${path}.id`),
        description: stringValue(item.description, `${path}.description`),
      };
    }
    case "save":
    case "update":
    case "delete": {
      const key = writtenKeys[action];
      if (!Object.hasOwn(item, key)) return null;
      const written = fields(
        value,
        path,
        [key, "scope"],
        ["project", "version", "type", "description", "text", "previous"],
      );
      const note = decodeContent(written, path);
      if (note === null && Object.hasOwn(written, "type"))
        fail(path, "a note's content comes whole");
      // What an update replaced: checked, not shown; the card shows the
      // note as it now stands.
      const previous = Object.hasOwn(written, "previous")
        ? decodeContent(
            fields(
              written.previous,
              `${path}.previous`,
              ["type", "description", "text"],
              [],
            ),
            `${path}.previous`,
          )
        : null;
      if (key !== "updated" && previous !== null)
        fail(path, "only an update replaces a note");
      if ((key === "deleted") !== !Object.hasOwn(written, "version"))
        fail(path, "a stored note has a version and a deleted one none");
      return {
        status: key,
        scope: enumValue(written.scope, `${path}.scope`, memoryScopes),
        project: Object.hasOwn(written, "project")
          ? stringValue(written.project, `${path}.project`)
          : null,
        id: stringValue(written[key], `${path}.${key}`),
        version: Object.hasOwn(written, "version")
          ? stringValue(written.version, `${path}.version`)
          : null,
        note,
      };
    }
  }
}

export function decodeMemoryToolPresentation(
  value: unknown,
  path: string,
): MemoryToolPresentation {
  const item = record(value, path);
  exactKeys(item, path, ["kind", "action", "result"]);
  const action = enumValue(item.action, `${path}.action`, memoryActions);
  return {
    kind: "memory",
    action,
    result:
      item.result === null
        ? null
        : decodeMemoryToolResult(
            stringValue(item.result, `${path}.result`),
            `${path}.result`,
            action,
          ),
  };
}

/**
 * What memory a Run carried. Runtime-only: history from before the current
 * Host process reports null rather than a reconstructed answer.
 */
export type RunMemory =
  | { state: "off" }
  | {
      state: "applied";
      global: number;
      project: number;
      omitted: number;
      reinstalled: boolean;
    }
  | { state: "unavailable"; reason: "store" | "not_installed" };
