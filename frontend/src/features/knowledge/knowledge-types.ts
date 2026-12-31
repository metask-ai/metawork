export type KnowledgeFile = {
  name: string;
  size: string;
  kind?: "file" | "image" | "video" | "presentation" | "archive" | "web";
  status: "ready" | "pending" | "working" | "error" | "deleted";
  summary?: string;
  body?: string;
};
export type KnowledgeDocument = {
  title: string;
  body: string;
  topic?: string;
  parent?: string;
  references?: string[];
};
export type KnowledgeSpace = {
  id: string;
  name: string;
  description: string;
  shared: boolean;
  owner: string;
  files: KnowledgeFile[];
  pages: KnowledgeDocument[];
  points?: { term: string; pages: string[] }[];
  links?: [string, string][];
  metrics?: {
    calls: number;
    visits: number;
    visitors: number;
    members: number;
  };
  members?: { name: string; type: string; at: string }[];
  activity?: { name: string; via: string; at: string }[];
  agent?: string;
  sharePhrase?: string;
  shareLink?: string;
  agentInstructions?: { name: string; instructions: string }[];
  shareEnabled?: boolean;
  chatEnabled?: boolean;
  /**
   * What the service says of a space whose contents are not all here; a
   * figure it did not give is undefined. Without `counts` and `state`, the
   * contents above are all there is.
   */
  counts?: { files?: number; pages?: number; bytes?: number };
  state?: "empty" | "pending" | "organizing" | "ready" | "unavailable";
  /** Tabs whose contents the caller cannot supply yet. */
  unsupplied?: readonly ("wiki" | "graph")[];
  /** Files the space has beyond `files`. */
  omittedFiles?: number;
};
/** These are view inputs and user intents. Only a caller can supply data or enable an action. */
export type KnowledgeMaterial =
  { name: string; file: File } | { name: string; url: string };
export type MaterialSelection = {
  items: KnowledgeMaterial[];
  organizer: string;
  organize: boolean;
};
export type KnowledgeActions = {
  create?: (name: string, description: string) => void;
  edit?: (id: string, name: string, description: string) => void;
  remove?: (id: string) => void;
  receive?: (sharingText: string) => void;
  refreshShared?: () => void;
  useInChat?: (id: string) => void;
  addMaterials?: (id: string, selection: MaterialSelection) => void;
  removeMaterials?: (id: string, names: string[]) => void;
  setSharing?: (id: string, enabled: boolean) => void;
  setChat?: (id: string, enabled: boolean) => void;
  resetSharing?: (id: string) => void;
  removeMember?: (
    id: string,
    member: NonNullable<KnowledgeSpace["members"]>[number],
  ) => void;
};

export function knowledgeCounts(
  space: KnowledgeSpace,
): NonNullable<KnowledgeSpace["counts"]> {
  return (
    space.counts ?? {
      files: space.files.filter((file) => file.status !== "deleted").length,
      pages: space.pages.length,
      bytes: space.pages.reduce(
        (bytes, page) => bytes + new TextEncoder().encode(page.body).byteLength,
        0,
      ),
    }
  );
}

/**
 * The figure over all `spaces`, or undefined when one of them has none. A
 * space that cannot be read is passed over, unless none is left.
 */
export function knowledgeTotal(
  spaces: readonly KnowledgeSpace[],
  figure: "files" | "pages" | "bytes",
) {
  let total = 0;
  let passed = 0;
  for (const space of spaces) {
    const value = knowledgeCounts(space)[figure];
    if (value !== undefined) total += value;
    else if (space.state === "unavailable") passed += 1;
    else return undefined;
  }
  return passed > 0 && passed === spaces.length ? undefined : total;
}

export function knowledgeState(
  space: KnowledgeSpace,
): NonNullable<KnowledgeSpace["state"]> {
  if (space.state) return space.state;
  if (!space.files.length && !space.pages.length) return "empty";
  return space.pages.length &&
    !space.files.some((file) => file.status === "pending")
    ? "ready"
    : "pending";
}

export const knowledgeStateLabel = {
  empty: "knowledge.empty_status",
  pending: "knowledge.pending",
  organizing: "knowledge.status_working",
  ready: "knowledge.ready",
  unavailable: "knowledge.space_unavailable",
} as const;

export function knowledgeFileKind(file: KnowledgeFile) {
  if (file.kind) return file.kind;
  if (/^https?:\/\//i.test(file.name)) return "web";
  if (/\.(png|jpe?g|gif|svg|webp)$/i.test(file.name)) return "image";
  if (/\.(mp4|mov|webm|mkv)$/i.test(file.name)) return "video";
  if (/\.(pptx?|key|odp)$/i.test(file.name)) return "presentation";
  if (/\.(zip|rar|7z|tar|gz)$/i.test(file.name)) return "archive";
  return "file";
}

/** Keep user-selected files in the dialog until explicit submission. */
export async function knowledgeDroppedFiles(
  data: DataTransfer,
): Promise<KnowledgeMaterial[]> {
  const output: KnowledgeMaterial[] = [];
  const record = (file: File, name: string) => output.push({ file, name });
  async function visit(entry: FileSystemEntry, prefix: string): Promise<void> {
    if (entry.isFile) {
      const file = await new Promise<File>((resolve, reject) =>
        (entry as FileSystemFileEntry).file(resolve, reject),
      );
      record(file, prefix + file.name);
    } else if (entry.isDirectory) {
      const reader = (entry as FileSystemDirectoryEntry).createReader();
      for (;;) {
        const batch = await new Promise<FileSystemEntry[]>((resolve, reject) =>
          reader.readEntries(resolve, reject),
        );
        if (!batch.length) break;
        for (const child of batch)
          await visit(child, `${prefix}${entry.name}/`);
      }
    }
  }
  const entries = Array.from(data.items ?? [])
    .map((item) => item.webkitGetAsEntry?.())
    .filter((entry): entry is FileSystemEntry => Boolean(entry));
  if (entries.length) for (const entry of entries) await visit(entry, "");
  else
    for (const file of Array.from(data.files))
      record(file, file.webkitRelativePath || file.name);
  return output;
}
