import { unzipSync } from "fflate";
import { parseDocument } from "yaml";
import type { SkillMutationReason } from "@renderer/bridge/contracts.ts";
import { resolveSkillRoot, validateSkillPackage } from "./uiux-logic.ts";
export type LocalSkillSource = {
  kind: "package" | "directory";
  root: string;
  definition: string;
  invocationName: string;
  description: string;
  fileCount: number;
  totalBytes: number;
};
export class LocalSkillError extends Error {
  constructor(public reason: SkillMutationReason) {
    super(reason);
  }
}
function fail(reason: SkillMutationReason): never {
  throw new LocalSkillError(reason);
}
const MiB = 1024 * 1024;
const encoder = new TextEncoder();
function checkPath(path: string) {
  if (
    !path ||
    path.startsWith("/") ||
    /[\\\0:]/.test(path) ||
    encoder.encode(path).length > 512
  )
    fail("invalid_path");
  if (
    path
      .replace(/\/$/, "")
      .split("/")
      .some(
        (p) =>
          !p ||
          p === "." ||
          p === ".." ||
          /[. ]$/.test(p) ||
          encoder.encode(p).length > 128 ||
          /^(con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)/i.test(p),
      )
  )
    fail("invalid_path");
}
function ignored(path: string) {
  return path
    .split("/")
    .some(
      (p) =>
        [".git", "__MACOSX", ".DS_Store", "Thumbs.db"].includes(p) ||
        p.startsWith("._"),
    );
}
export async function readLocalSkill(
  files: readonly File[],
  kind: "package" | "directory",
): Promise<LocalSkillSource> {
  if (!files.length) fail("source_unavailable");
  const entries: {
    path: string;
    size: number;
    read: () => Promise<Uint8Array>;
  }[] = [];
  const seen = new Set<string>();
  let total = 0,
    count = 0;
  function account(path: string, size: number) {
    checkPath(path);
    const normalized = path.normalize("NFC");
    if (seen.has(normalized)) fail("invalid_path");
    seen.add(normalized);
    if (size > 16 * MiB || size < 0 || !Number.isSafeInteger(size))
      fail("too_large");
    total += size;
    if (total > 64 * MiB || (!path.endsWith("/") && ++count > 512))
      fail("too_large");
  }
  if (kind === "package") {
    if (files.length !== 1) fail("invalid_layout");
    const file = files[0]!;
    try {
      validateSkillPackage(file.name);
    } catch {
      fail("unsupported_entry");
    }
    if (file.size > 32 * MiB) fail("too_large");
    try {
      const definitions = unzipSync(new Uint8Array(await file.arrayBuffer()), {
        filter(entry) {
          account(entry.name, entry.originalSize);
          if (!entry.name.endsWith("/") && !ignored(entry.name))
            entries.push({
              path: entry.name,
              size: entry.originalSize,
              read: async () => definitions[entry.name]!,
            });
          return (
            !ignored(entry.name) &&
            (entry.name === "SKILL.md" || entry.name.endsWith("/SKILL.md"))
          );
        },
      });
    } catch (error) {
      if (error instanceof LocalSkillError) throw error;
      fail("archive_corrupt");
    }
  } else {
    for (const file of files) {
      const path = file.webkitRelativePath || file.name;
      account(path, file.size);
      if (!ignored(path))
        entries.push({
          path,
          size: file.size,
          read: async () => new Uint8Array(await file.arrayBuffer()),
        });
    }
  }
  let root: string;
  try {
    root = resolveSkillRoot(entries.map((e) => e.path));
  } catch (error) {
    fail(
      error instanceof Error && error.message === "SKILL_MULTIPLE_DEFINITIONS"
        ? "multiple_definitions"
        : "definition_missing",
    );
  }
  let definition: string;
  try {
    definition = new TextDecoder("utf-8", { fatal: true }).decode(
      await entries.find((e) => e.path === root + "SKILL.md")!.read(),
    );
  } catch {
    fail("invalid_definition");
  }
  const match = /^\uFEFF?---\r?\n([\s\S]*?)\r?\n---(?:\r?\n|$)/.exec(
    definition,
  );
  if (!match) fail("invalid_definition");
  let meta: unknown;
  try {
    const doc = parseDocument(match[1]!, {
      uniqueKeys: true,
      stringKeys: true,
    });
    if (doc.errors.length || doc.warnings.length) fail("invalid_definition");
    meta = doc.toJS({ maxAliasCount: 0 });
  } catch {
    fail("invalid_definition");
  }
  if (!meta || typeof meta !== "object" || Array.isArray(meta))
    fail("invalid_definition");
  const { name, description } = meta as Record<string, unknown>;
  if (
    typeof name !== "string" ||
    !/^[a-z0-9]+(?:-[a-z0-9]+)*$/.test(name) ||
    name.length > 64 ||
    typeof description !== "string" ||
    !description.trim()
  )
    fail("invalid_definition");
  const selected = entries.filter((e) => e.path.startsWith(root));
  return {
    kind,
    root,
    definition,
    invocationName: name,
    description: description.trim(),
    fileCount: selected.length,
    totalBytes: selected.reduce((n, e) => n + e.size, 0),
  };
}
