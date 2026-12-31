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
  "too_many",
] as const;
const changeOutcomes = ["done", "deleting", "refused", "uncertain"] as const;
const uploadStatuses = [
  "waiting",
  "sending",
  "added",
  "skipped",
  "failed",
  "stopped",
] as const;
const uploadReasons = ["unreadable", "unreached", "uncertain"] as const;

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
  /** Whether a conversation can search it. */
  searchable: boolean;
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

/** What came of a change; `message` is the service's own word for a no. */
export type SpaceChange = {
  outcome: (typeof changeOutcomes)[number];
  message: string | null;
};
/** What deleting a space takes with it, to be confirmed by its number. */
export type SpaceRemoval = {
  confirmation: string;
  files: number;
  subscribers: number;
};
/** `removal` answers a deletion that was not confirmed, and not made. */
export type KnowledgeChange =
  | KnowledgeRefusal
  | Ready<{ change: SpaceChange }>
  | Ready<{ removal: SpaceRemoval }>;
/** A file the user picked; where it is stays with the Host. */
export type PickedFile = { id: string; name: string };
export type KnowledgePicked =
  KnowledgeRefusal | Ready<{ picked: PickedFile[] }>;
/** Why one failed: `message` in the service's own words, else `reason`. */
export type UploadItem = {
  name: string;
  status: (typeof uploadStatuses)[number];
  reason: (typeof uploadReasons)[number] | null;
  message: string | null;
};
export type SpaceUpload = {
  id: string;
  spaceId: string;
  running: boolean;
  items: UploadItem[];
};
/** Null when nothing was added since MetaWork started. */
export type KnowledgeUpload =
  KnowledgeRefusal | Ready<{ upload: SpaceUpload | null }>;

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
        "searchable",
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
        searchable: booleanValue(item.searchable, `${path}.searchable`),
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

function nullable<T>(
  value: unknown,
  path: string,
  decode: (value: unknown, path: string) => T,
) {
  return value === null ? null : decode(value, path);
}

export function decodeKnowledgeChange(value: unknown): KnowledgeChange {
  if (Object.hasOwn(record(value, "$"), "removal"))
    return decodeAnswer(value, ["removal"], (answer) => {
      const path = "$.removal";
      const item = object(answer.removal, path, [
        "confirmation",
        "files",
        "subscribers",
      ]);
      return {
        removal: {
          confirmation: positiveWireId(
            item.confirmation,
            `${path}.confirmation`,
          ),
          files: nonNegativeNumber(item.files, `${path}.files`),
          subscribers: nonNegativeNumber(
            item.subscribers,
            `${path}.subscribers`,
          ),
        },
      };
    });
  return decodeAnswer(value, ["change"], (answer) => {
    const item = object(answer.change, "$.change", ["outcome", "message"]);
    return {
      change: {
        outcome: enumValue(item.outcome, "$.change.outcome", changeOutcomes),
        message: nullable(item.message, "$.change.message", stringValue),
      },
    };
  });
}

export function decodeKnowledgePicked(value: unknown): KnowledgePicked {
  return decodeAnswer(value, ["picked"], (answer) => ({
    picked: arrayValue(answer.picked, "$.picked", (entry, path) => {
      const item = object(entry, path, ["id", "name"]);
      return {
        id: positiveWireId(item.id, `${path}.id`),
        name: stringValue(item.name, `${path}.name`),
      };
    }),
  }));
}

export function decodeKnowledgeUpload(value: unknown): KnowledgeUpload {
  return decodeAnswer(value, ["upload"], (answer) => ({
    upload: nullable(answer.upload, "$.upload", (entry, path) => {
      const item = object(entry, path, ["id", "spaceId", "running", "items"]);
      return {
        id: positiveWireId(item.id, `${path}.id`),
        spaceId: stringValue(item.spaceId, `${path}.spaceId`),
        running: booleanValue(item.running, `${path}.running`),
        items: arrayValue(item.items, `${path}.items`, (file, filePath) => {
          const row = object(file, filePath, [
            "name",
            "status",
            "reason",
            "message",
          ]);
          return {
            name: stringValue(row.name, `${filePath}.name`),
            status: enumValue(row.status, `${filePath}.status`, uploadStatuses),
            reason: nullable(row.reason, `${filePath}.reason`, (value, at) =>
              enumValue(value, at, uploadReasons),
            ),
            message: nullable(row.message, `${filePath}.message`, stringValue),
          };
        }),
      };
    }),
  }));
}

const startOutcomes = ["started", "account_changed", "unavailable"] as const;

export function decodeKnowledgeStart(value: unknown) {
  const item = object(value, "$", ["outcome"]);
  return { outcome: enumValue(item.outcome, "$.outcome", startOutcomes) };
}
