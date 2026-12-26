import type { NativeSdkJson } from "@native-sdk/cli";

import { commands } from "../../contracts/commands.ts";
import type {
  FileAction,
  FileActionState,
  FileChangeCursor,
  FilePreviewLoadOptions,
  FileTarget,
} from "../../contracts/contracts.ts";
import {
  decodeFileChangeDiff,
  decodeFileChangesPage,
} from "../../contracts/decode-contracts.ts";
import type { FilePreviewLoader } from "../file-preview.ts";

/** Sends one Host command through the client's transport and timeout. */
type HostInvoke = (command: string, payload: NativeSdkJson) => Promise<unknown>;

/**
 * Runs one file operation on the client's current connection: the client
 * gives it the connection's next operation identity and cancels it through
 * `metawork.files.cancelAction` when its signal aborts. `metawork.files.action`
 * and `metawork.outputs.register` share this one runner, so their operation
 * identities come from one sequence and either can be cancelled.
 */
export type FileOperation = (
  command: string,
  request: Record<string, NativeSdkJson>,
  operation: FileAction | "register",
  signal: AbortSignal,
) => Promise<FileActionState>;

/**
 * The client's preview resources: the preparation slots, the image pool and
 * the security epoch the previews, descriptions and directory listings are
 * read under. Connection-level state, so the client keeps it.
 */
type FilePreviews = Pick<
  FilePreviewLoader,
  "load" | "describe" | "listDirectory"
>;

/**
 * The requests of the Host's `metawork.files` namespace: what each one
 * sends and how its reply is decoded, named after its command. The client
 * exposes them as `client.files`; a feature takes the ones it sends as
 * `{ files: Pick<FileRequests, …> }`. A preview, a description and a
 * directory listing go through the client's preview resources; an action
 * through its file operation runner.
 */
export class FileRequests {
  readonly #invoke: HostInvoke;
  readonly #previews: FilePreviews;
  readonly #operate: FileOperation;
  constructor(
    invoke: HostInvoke,
    previews: FilePreviews,
    operate: FileOperation,
  ) {
    this.#invoke = invoke;
    this.#previews = previews;
    this.#operate = operate;
  }
  action(
    target: FileTarget,
    action: FileAction,
    signal: AbortSignal,
  ): Promise<FileActionState> {
    return this.#operate(
      commands.fileAction,
      { target, action },
      action,
      signal,
    );
  }
  preview(target: FileTarget, options?: FilePreviewLoadOptions) {
    return this.#previews.load(target, options);
  }
  describe(target: FileTarget, options?: FilePreviewLoadOptions) {
    return this.#previews.describe(target, options);
  }
  listDirectory(
    taskId: string,
    workspaceId: string,
    workspaceEpoch: string,
    path: string,
    options?: FilePreviewLoadOptions,
  ) {
    return this.#previews.listDirectory(
      taskId,
      workspaceId,
      workspaceEpoch,
      path,
      options,
    );
  }
  /**
   * One page of what a Task's Runs changed, whether or not their history is
   * loaded: which files, how and how large, not what is in them.
   */
  async changes(taskId: string, after: FileChangeCursor | null) {
    return decodeFileChangesPage(
      await this.#invoke(commands.fileChanges, { taskId, after }),
    );
  }
  async diff(taskId: string, runId: string, fileChangeId: string) {
    return decodeFileChangeDiff(
      await this.#invoke(commands.fileChangeDiff, {
        taskId,
        runId,
        fileChangeId,
      }),
    );
  }
}
