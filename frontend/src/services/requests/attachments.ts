import type { NativeSdkJson } from "@native-sdk/cli";

import { commands } from "../../contracts/commands.ts";
import {
  decodeAttachmentAddAcceptance,
  decodeAttachmentAddBegin,
  decodeAttachmentAddResult,
  decodeAttachmentCancelResult,
  decodeAttachmentReleaseResult,
} from "../../contracts/decode-contracts.ts";
import { AttachmentAddOperation } from "../attachment-receive.ts";

/** Sends one Host command through the client's transport and timeout. */
type HostInvoke = (command: string, payload: NativeSdkJson) => Promise<unknown>;

/** The attachment input the current connection admitted, if any. */
type AttachmentConnection = {
  generation: string;
  mode: "native_paths" | "file_bytes";
  maxChunkBytes: number;
};

/**
 * What the client gives these requests: its transport with and without the
 * command timeout (a whole begin or finish may run long), the current
 * connection's attachment input, and the next batch identity on it, which
 * the client counts per connection and refuses once exhausted.
 */
type AttachmentChannel = {
  invoke: HostInvoke;
  invokeUntimed: HostInvoke;
  connection(): AttachmentConnection | undefined;
  nextBatchId(): string;
};

/**
 * The requests of the Host's `metawork.attachments` namespace (D13): adding
 * files to a draft batch by batch, and releasing an attachment a draft no
 * longer holds. The client exposes them as `client.attachments`.
 */
export class AttachmentRequests {
  readonly #channel: AttachmentChannel;
  constructor(channel: AttachmentChannel) {
    this.#channel = channel;
  }
  /** How this connection takes files: native paths or file bytes. */
  get inputMode() {
    return this.#channel.connection()?.mode;
  }
  /**
   * One add of files to a draft, on this connection's next batch identity.
   * `recover` runs when the Host asks the Renderer to read its view again.
   */
  add(recover: () => Promise<void>, remainingFiles?: number) {
    const connection = this.#channel.connection();
    if (!connection) throw new Error("Attachment input is unavailable");
    const key = {
      generation: connection.generation,
      batchId: this.#channel.nextBatchId(),
    };
    return new AttachmentAddOperation(
      {
        begin: async (source) => {
          if (
            source.kind === "native_paths" &&
            connection.mode !== "native_paths"
          )
            throw new Error("Attachment source does not match the connection");
          return decodeAttachmentAddBegin(
            await this.#channel.invokeUntimed(commands.beginAttachmentAdd, {
              ...key,
              ...(remainingFiles === undefined ? {} : { remainingFiles }),
              source,
            }),
          );
        },
        append: async (fileIndex, offset, dataBase64) =>
          decodeAttachmentAddAcceptance(
            await this.#channel.invoke(commands.appendAttachmentAdd, {
              ...key,
              fileIndex,
              offset,
              dataBase64,
            }),
          ),
        finish: async () =>
          decodeAttachmentAddResult(
            await this.#channel.invokeUntimed(
              commands.finishAttachmentAdd,
              key,
            ),
          ),
        cancel: async () =>
          decodeAttachmentCancelResult(
            await this.#channel.invoke(commands.cancelAttachmentAdd, key),
          ),
        recover,
      },
      connection.maxChunkBytes,
    );
  }
  async release(token: string) {
    return decodeAttachmentReleaseResult(
      await this.#channel.invoke(commands.releaseAttachment, { token }),
    );
  }
}
