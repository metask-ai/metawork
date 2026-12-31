import type { FileChangeView } from "../contracts/contracts.ts";

/** A change and the Run that made it. */
export type RunFileChange = { runId: string; change: FileChangeView };

/** What became of a file over the changes that are looked at. */
export type ChangedFileKind = FileChangeView["kind"] | "created_and_deleted";

/** One file, through every change and move, in the order they happened. */
export type ChangedFile = {
  /** The file's first change, which stays the same as more come in. */
  key: string;
  displayPath: string;
  /** Where the file was at first, when that is somewhere else. */
  fromDisplayPath: string | null;
  kind: ChangedFileKind;
  /** Some change may have been applied in part only. */
  partial: boolean;
  changes: RunFileChange[];
};

/** Changes in the order they happened within their Run. */
export function orderedFileChanges(
  changes: readonly FileChangeView[],
): FileChangeView[] {
  return [...changes].sort((left, right) => {
    const difference = BigInt(left.order) - BigInt(right.order);
    return difference < 0n ? -1 : difference > 0n ? 1 : 0;
  });
}

function changedFile(changes: RunFileChange[]): ChangedFile {
  const first = changes[0]!.change;
  const last = changes.at(-1)!.change;
  const origin = first.fromDisplayPath ?? first.displayPath;
  const created = first.kind === "created";
  const deleted = last.kind === "deleted";
  const moved = !created && !deleted && origin !== last.displayPath;
  return {
    key: first.id,
    displayPath: last.displayPath,
    fromDisplayPath: moved ? origin : null,
    kind: created
      ? deleted
        ? "created_and_deleted"
        : "created"
      : deleted
        ? "deleted"
        : moved
          ? "moved"
          : "modified",
    partial: changes.some(({ change }) => change.status === "partial"),
    changes,
  };
}

/**
 * The files some changes are about, by when each first changed. A file that
 * moved stays the same file under its new path; what is at its old path after
 * that is another one.
 */
export function changedFiles(changes: readonly RunFileChange[]): ChangedFile[] {
  const files: RunFileChange[][] = [];
  const at = new Map<string, RunFileChange[]>();
  for (const entry of changes) {
    const { displayPath, fromDisplayPath } = entry.change;
    const from = fromDisplayPath ?? displayPath;
    let file = at.get(from);
    if (file) file.push(entry);
    else files.push((file = [entry]));
    if (from !== displayPath) at.delete(from);
    at.set(displayPath, file);
  }
  return files.map(changedFile);
}
