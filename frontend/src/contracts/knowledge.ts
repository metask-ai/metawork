import {
  arrayValue,
  booleanValue,
  enumValue,
  nonNegativeNumber,
  object,
  positiveWireId,
  record,
  stringValue,
} from "./wire-codec.ts";

const spaceStates = [
  "empty",
  "pending",
  "organizing",
  "ready",
  "unavailable",
] as const;
const fileStates = ["ready", "pending", "working", "error"] as const;
const refusals = [
  "signed_out",
  "not_started",
  "unavailable",
  "superseded",
] as const;

export type KnowledgeSpaceState = (typeof spaceStates)[number];
export type ListedSpace = {
  id: string;
  name: string;
  description: string;
  owner: string;
  shared: boolean;
  /** Null when the service did not say. */
  files: number | null;
  state: KnowledgeSpaceState;
};
/** What one space's organized text comes to. */
export type SpaceMeasure = { id: string; pages: number; bytes: number };
export type ListedFile = {
  name: string;
  size: number | null;
  state: (typeof fileStates)[number];
  summary: string;
};

const imageTypes = [
  "image/png",
  "image/jpeg",
  "image/gif",
  "image/webp",
] as const;
/** What can be read of one file; text that is no Markdown is shown as it is. */
export type FileContent =
  | { kind: "text"; text: string; markdown: boolean; truncated: boolean }
  | {
      kind: "image";
      mediaType: (typeof imageTypes)[number];
      dataBase64: string;
    };

/** Why the Host answered without what was asked for. */
export type KnowledgeRefusal = {
  requestId: string;
  state: (typeof refusals)[number];
};
type Ready<T> = { requestId: string; state: "ready" } & T;
export type KnowledgeSpaces =
  KnowledgeRefusal | Ready<{ spaces: ListedSpace[] }>;
export type KnowledgeMeasures =
  KnowledgeRefusal | Ready<{ measures: SpaceMeasure[] }>;
/** `omitted` counts the files that did not fit one answer. */
export type KnowledgeFiles =
  KnowledgeRefusal | Ready<{ files: ListedFile[]; omitted: number }>;

/** Null when nothing of the file can be shown. */
export type KnowledgeFileContent =
  KnowledgeRefusal | Ready<{ content: FileContent | null }>;

function decodeAnswer<T>(
  value: unknown,
  fields: readonly string[],
  decode: (item: Record<string, unknown>) => T,
): KnowledgeRefusal | Ready<T> {
  if (record(value, "$").state !== "ready") {
    const item = object(value, "$", ["requestId", "state"]);
    return {
      requestId: positiveWireId(item.requestId, "$.requestId"),
      state: enumValue(item.state, "$.state", refusals),
    };
  }
  const item = object(value, "$", ["requestId", "state", ...fields]);
  return {
    requestId: positiveWireId(item.requestId, "$.requestId"),
    state: "ready",
    ...decode(item),
  };
}

export function decodeKnowledgeSpaces(value: unknown): KnowledgeSpaces {
  return decodeAnswer(value, ["spaces"], (answer) => ({
    spaces: arrayValue(answer.spaces, "$.spaces", (entry, path) => {
      const item = object(entry, path, [
        "id",
        "name",
        "description",
        "owner",
        "shared",
        "files",
        "state",
      ]);
      return {
        id: stringValue(item.id, `${path}.id`),
        name: stringValue(item.name, `${path}.name`),
        description: stringValue(item.description, `${path}.description`),
        owner: stringValue(item.owner, `${path}.owner`),
        shared: booleanValue(item.shared, `${path}.shared`),
        files:
          item.files === null
            ? null
            : nonNegativeNumber(item.files, `${path}.files`),
        state: enumValue(item.state, `${path}.state`, spaceStates),
      };
    }),
  }));
}

export function decodeKnowledgeMeasures(value: unknown): KnowledgeMeasures {
  return decodeAnswer(value, ["measures"], (answer) => ({
    measures: arrayValue(answer.measures, "$.measures", (entry, path) => {
      const item = object(entry, path, ["id", "pages", "bytes"]);
      return {
        id: stringValue(item.id, `${path}.id`),
        pages: nonNegativeNumber(item.pages, `${path}.pages`),
        bytes: nonNegativeNumber(item.bytes, `${path}.bytes`),
      };
    }),
  }));
}

export function decodeKnowledgeFiles(value: unknown): KnowledgeFiles {
  return decodeAnswer(value, ["files", "omitted"], (answer) => ({
    files: arrayValue(answer.files, "$.files", (entry, path) => {
      const item = object(entry, path, ["name", "size", "state", "summary"]);
      return {
        name: stringValue(item.name, `${path}.name`),
        size:
          item.size === null
            ? null
            : nonNegativeNumber(item.size, `${path}.size`),
        state: enumValue(item.state, `${path}.state`, fileStates),
        summary: stringValue(item.summary, `${path}.summary`),
      };
    }),
    omitted: nonNegativeNumber(answer.omitted, "$.omitted"),
  }));
}

function decodeContent(value: unknown, path: string): FileContent {
  const kind = enumValue(record(value, path).kind, `${path}.kind`, [
    "text",
    "image",
  ] as const);
  if (kind === "image") {
    const item = object(value, path, ["kind", "mediaType", "dataBase64"]);
    return {
      kind,
      mediaType: enumValue(item.mediaType, `${path}.mediaType`, imageTypes),
      dataBase64: stringValue(item.dataBase64, `${path}.dataBase64`),
    };
  }
  const item = object(value, path, ["kind", "text", "markdown", "truncated"]);
  return {
    kind,
    text: stringValue(item.text, `${path}.text`),
    markdown: booleanValue(item.markdown, `${path}.markdown`),
    truncated: booleanValue(item.truncated, `${path}.truncated`),
  };
}

export function decodeKnowledgeFileContent(
  value: unknown,
): KnowledgeFileContent {
  return decodeAnswer(value, ["content"], ({ content }) => ({
    content: content === null ? null : decodeContent(content, "$.content"),
  }));
}

const startOutcomes = ["started", "account_changed", "unavailable"] as const;

export function decodeKnowledgeStart(value: unknown) {
  const item = object(value, "$", ["outcome"]);
  return { outcome: enumValue(item.outcome, "$.outcome", startOutcomes) };
}
