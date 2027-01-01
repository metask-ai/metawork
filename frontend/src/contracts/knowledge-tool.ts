// SearchKnowledge as the Host presents it: the tool step's reading of what the
// search found, which is the text the model read.
import {
  arrayValue,
  exactKeys,
  numberValue,
  record,
  stringValue,
} from "./wire-codec.ts";

function decodeFound(json: string, path: string) {
  const found = record(JSON.parse(json), path);
  return {
    space: stringValue(found.knowledge_base, path),
    passages: arrayValue(found.passages, path, (entry) => {
      const { file, section, page, text, cut } = record(entry, path);
      return {
        file: stringValue(file, path),
        section: stringValue(section ?? "", path),
        page: numberValue(page ?? 0, path),
        text: stringValue(text, path) + (cut === true ? "…" : ""),
      };
    }),
    rows: arrayValue(found.rows ?? [], path, (entry) => {
      const { table, row } = record(entry, path);
      return {
        table: stringValue(table, path),
        text: Object.entries(record(row, path))
          .map(([column, cell]) => `${column}: ${String(cell)}`)
          .join("\n"),
      };
    }),
    /** Passages and rows found besides these. */
    omitted:
      numberValue(found.more_passages ?? 0, path) +
      numberValue(found.more_rows ?? 0, path),
  };
}

export type KnowledgeToolPresentation = {
  kind: "knowledge";
  /** Null while it runs, when it failed, and for one that cannot be read. */
  result: ReturnType<typeof decodeFound> | null;
};

export function decodeKnowledgeToolPresentation(
  value: unknown,
  path: string,
): KnowledgeToolPresentation {
  const item = record(value, path);
  exactKeys(item, path, ["kind", "result"]);
  if (item.result === null) return { kind: "knowledge", result: null };
  const json = stringValue(item.result, `${path}.result`);
  try {
    return { kind: "knowledge", result: decodeFound(json, path) };
  } catch {
    return { kind: "knowledge", result: null };
  }
}
