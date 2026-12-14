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
