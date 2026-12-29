import type {
  OutputView,
  RunFileLink,
  RunView,
} from "../contracts/contracts.ts";

/**
 * A reference the Run's page carries. References only on Tool records are
 * not searched; the Host resolves those when they are opened.
 */
export function findRunFileReference(
  run: RunView,
  referenceId: string,
): RunFileLink | undefined {
  for (const reference of run.fileReferences?.links ?? [])
    if (reference.id === referenceId) return reference;
}

/**
 * The output a path in a Run's reply names: the one the reply knew by it,
 * before one that has the name now.
 */
export function replyOutput(
  run: RunView,
  path: string,
): OutputView | undefined {
  return (
    run.outputs.find((output) => output.replyPath === path) ??
    run.outputs.find((output) => output.displayPath === path)
  );
}

/**
 * The path a name in a Run's reply stands for. One that is an output's own path
 * is that output's, though it is another file's short name too.
 */
export function replyFilePath(
  run: RunView,
  name: string,
  reference: RunFileLink,
): string {
  return replyOutput(run, name) === undefined ? reference.path : name;
}

// The names in a reply's text that open a file of the Workspace, each with
// the newest reference to that file. A name that may stand for different
// files is never guessed: a file outside the Workspace opens nothing, and
// still takes its name.
export function runFileReferenceLinks(run: RunView): Map<string, RunFileLink> {
  const candidates = new Map<string, RunFileLink | null>();
  function add(alias: string, reference: RunFileLink) {
    if (!alias) return;
    const previous = candidates.get(alias);
    if (previous === undefined) candidates.set(alias, reference);
    else if (previous?.path !== reference.path) candidates.set(alias, null);
  }
  for (const reference of run.fileReferences?.links ?? []) {
    const { displayPath } = reference;
    add(displayPath, reference);
    add(`./${displayPath}`, reference);
    add(displayPath.split(/[\\/]/).at(-1) ?? "", reference);
  }
  return new Map(
    [...candidates].filter(
      (entry): entry is [string, RunFileLink] => !!entry[1]?.path,
    ),
  );
}
