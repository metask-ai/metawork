import type {
  ConversationOutputView,
  FileActionHandler,
  FileActionState,
  FileDescriptionResult,
  FilePreview,
  FilePreviewLoadOptions,
  FileTarget,
  FileVersion,
  MediaThumbnailResult,
  OutputVersionView,
  TaskView,
  WorkspaceView,
} from "../../contracts/contracts.ts";
import type {
  FileMenuAction,
  FileMenuOutcome,
  MenuFile,
} from "../../components/FileMenu.tsx";
import type { I18nValue, MessageId } from "../../i18n/context.ts";
import { formatFileSize } from "../../i18n/formatters.ts";
import { findRunFileReference } from "../../stores/run-file-references.ts";
/** `edit_reported`: it failed, and the Composer already says why. */
export type FileReferenceResult =
  "edit_prepared" | "cancelled" | "edit_reported" | "edit_unavailable";

export type FilePreviewLoader = (
  target: FileTarget,
  options?: FilePreviewLoadOptions,
) => Promise<FilePreview>;

/** The reduced image a picture shows in place, derived by the Host. */
export type FileThumbnailLoader = (
  target: FileTarget,
  options?: FilePreviewLoadOptions,
) => Promise<MediaThumbnailResult>;

export type FileDescriber = (
  target: FileTarget,
  options?: FilePreviewLoadOptions,
) => Promise<FileDescriptionResult>;

export type OutputVersionTarget = Extract<
  FileTarget,
  { kind: "outputVersion" }
>;

/** Lists an output's versions, the first one first; none once it is gone. */
export type OutputVersionsLoader = (
  taskId: string,
  runId: string,
  outputId: string,
) => Promise<OutputVersionView[]>;

/**
 * How many rows the outputs list has for one output: each picture or video a
 * turn left is one, and a file is one with its versions under it.
 */
export function outputRows(output: ConversationOutputView): number {
  return output.kind === "image" || output.kind === "video"
    ? (output.versionCount ?? 1)
    : 1;
}

/** The outputs of one Run whose files hold other content by now. */
export type EarlierOutputs = {
  has: (outputId: string) => boolean;
  /** Both are absent while the Workspace cannot be browsed. */
  open?: (
    target: OutputVersionTarget,
    version: FileVersion,
    opener: HTMLButtonElement,
  ) => void;
  openLatest?: (outputId: string, opener: HTMLButtonElement | null) => void;
};

/**
 * What a Run's reply shows of its output: the file as it is, or what the Run
 * left in it once the file holds other content.
 */
export function runOutputTarget(
  taskId: string,
  runId: string,
  outputId: string,
  earlier: EarlierOutputs | undefined,
): Extract<FileTarget, { kind: "output" | "outputVersion" }> {
  const kind = earlier?.has(outputId) ? "outputVersion" : "output";
  return { kind, taskId, runId, outputId };
}

/**
 * The menu of one file, whose target only the handler above it reads back. An
 * earlier version is the Host's own copy, which can only be saved elsewhere;
 * without a copy it has no menu.
 */
export function menuFile(
  target: Exclude<FileTarget, { kind: "outputVersion" }>,
  displayPath: string,
  facts?: Pick<MenuFile, "available" | "openable">,
): MenuFile;
export function menuFile(
  target: FileTarget,
  displayPath: string,
  facts?: Pick<MenuFile, "available" | "openable">,
): MenuFile | null;
export function menuFile(
  target: FileTarget,
  displayPath: string,
  facts: Pick<MenuFile, "available" | "openable"> = {},
): MenuFile | null {
  if (target.kind !== "outputVersion") return { target, displayPath, ...facts };
  return facts.available === false
    ? null
    : { target, displayPath, keptCopy: target.runId };
}

export function menuFileTarget(file: MenuFile): FileTarget {
  return file.target as FileTarget;
}

export async function performFileMenuAction(
  file: MenuFile,
  action: FileMenuAction,
  signal: AbortSignal,
  runAction: FileActionHandler,
  reference: (
    target: FileTarget,
    path: string,
    signal: AbortSignal,
  ) => Promise<FileReferenceResult>,
): Promise<FileMenuOutcome> {
  const target = menuFileTarget(file);
  try {
    const state = await runAction(
      target,
      action === "reference" ? "check_current" : action,
      signal,
    );
    if (action === "reference" && state === "ready")
      return signal.aborted
        ? null
        : fileMenuOutcome(await reference(target, file.displayPath, signal));
    // The copy was there when it was offered.
    if (target.kind === "outputVersion" && state === "missing")
      return { message: "outputs.version.cleared" };
    return fileMenuOutcome(state, action);
  } catch {
    if (action === "save") return { message: "outputs.state.save_unknown" };
    return signal.aborted ? null : { message: "outputs.state.failed" };
  }
}

export function fileMenuOutcome(
  state: FileActionState | FileReferenceResult,
  action?: FileMenuAction,
): FileMenuOutcome {
  switch (state) {
    case "opened":
    case "revealed":
    case "saved":
    case "path_copied":
    case "edit_prepared":
    case "edit_reported":
    case "cancelled":
      return null;
    case "changed":
      return {
        message:
          action === "check"
            ? "outputs.state.changed"
            : "outputs.state.file_changed",
      };
    default:
      return { message: `outputs.state.${state}` };
  }
}

/** Whether the interface still shows the file a target names. */
export function fileTargetShown(
  task: TaskView,
  workspaces: readonly WorkspaceView[],
  target: FileTarget,
): boolean {
  if (task.id !== target.taskId) return false;
  if (target.kind === "workspace")
    return (
      task.workspaceId === target.workspaceId &&
      workspaces.some(
        (workspace) =>
          workspace.id === target.workspaceId &&
          workspace.epoch === target.workspaceEpoch,
      )
    );
  const run = task.runs.find((candidate) => candidate.id === target.runId);
  if (target.kind === "reference")
    return Boolean(run && findRunFileReference(run, target.fileReferenceId));
  // The Host's output list names outputs of Runs outside the loaded history
  // as well.
  const output =
    run?.outputs.find((record) => record.id === target.outputId) ??
    task.conversationOutputs?.find(
      (record) =>
        record.id === target.outputId && record.runId === target.runId,
    );
  return Boolean(output && !output.redacted);
}

/**
 * What a card says of its file: which version it is when that is not the
 * latest, and its size or why there is none.
 */
export function descriptionDetail(
  { locale, t }: Pick<I18nValue, "locale" | "t">,
  result: FileDescriptionResult | null | undefined,
): string[] {
  if (!result) return [];
  const { version } = result;
  const failure = (): MessageId =>
    version?.unavailable
      ? `outputs.version.${version.unavailable}`
      : `file_card.state.${result.state as Exclude<typeof result.state, "ready">}`;
  return [
    ...(version ? [t("outputs.version", { number: version.number })] : []),
    result.state === "ready"
      ? formatFileSize(locale, result.file.sizeBytes)
      : t(failure()),
  ];
}

/**
 * The outcomes that say the file is not shown in place, whatever it is. A
 * version with no copy says why as a card.
 */
export function previewNotInline(
  target: FileTarget,
  preview: FilePreview,
): boolean {
  return (
    preview.state === "unsupported" ||
    (preview.state === "missing" && target.kind === "outputVersion") ||
    (preview.state === "ready" &&
      !preview.image &&
      !preview.video &&
      !preview.audio)
  );
}
