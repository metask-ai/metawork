import { Slots, PreviewCapacityError as Capacity } from "./preview-slots.ts";
import {
  PreviewImagePool,
  PreviewImageSecurityError as StaleSecurity,
} from "./preview-image-pool.ts";
import type { NativeSdkJson } from "@native-sdk/cli";
import { maxPreviewPlaybackBytes } from "../contracts/contracts.ts";
import type {
  FileDescriptionResult,
  FilePreview,
  FilePreviewLoadOptions,
  FilePreviewResponse,
  FileTarget,
  MediaTarget,
  MediaThumbnailResult,
  FilePreviewPlayback,
  ThumbnailTarget,
  WorkspaceDirectory,
} from "../contracts/contracts.ts";
import { commands } from "../contracts/commands.ts";
import {
  decodeMediaThumbnail,
  decodeFileDescription,
  decodeFilePreview,
  decodePreviewChunk,
  decodePreviewRelease,
  decodeWorkspaceDirectory,
} from "../contracts/decode-contracts.ts";

const abortError = () => new DOMException("Preview cancelled", "AbortError");
function check(signal: AbortSignal) {
  if (signal.aborted) throw abortError();
}
function delay(ms: number, signal: AbortSignal) {
  return new Promise<void>((resolve, reject) => {
    check(signal);
    const finish = () => {
      signal.removeEventListener("abort", abort);
      resolve();
    };
    const timer = setTimeout(finish, ms);
    const abort = () => {
      clearTimeout(timer);
      signal.removeEventListener("abort", abort);
      reject(abortError());
    };
    signal.addEventListener("abort", abort, { once: true });
  });
}

type Invoke = (command: string, payload: NativeSdkJson) => Promise<unknown>;
type MediaDescriptor = Extract<
  NonNullable<FilePreviewResponse["video" | "audio" | "image"]>,
  { token: string }
>;
/** Loads what an address the Host gave stands for, whole. */
type LoadAddress = (address: string, signal: AbortSignal) => Promise<Blob>;
const loadAddress: LoadAddress = async (address, signal) => {
  const response = await fetch(address, { signal });
  if (!response.ok) throw Error("The preview address is not answered");
  return response.blob();
};
type PreviewKey = { generation: string; previewId: string };
/// A stable per-window key for one target's decoded resource. Its parts are
/// already the identity the Host resolves, so no two targets collide.
function mediaKey(target: ThumbnailTarget): string {
  switch (target.kind) {
    case "draftAttachment":
      return `draft:${target.token}`;
    case "accountAvatar":
      return `avatar:${target.revision}`;
    case "messageAttachment": {
      const { message } = target;
      const id =
        message.kind === "submission" ? message.operationId : message.runId;
      return `message:${target.taskId}:${message.kind}:${id}:${target.index}`;
    }
    case "reference":
      return `reference:${target.taskId}:${target.runId}:${target.fileReferenceId}`;
    case "output":
      return `output:${target.taskId}:${target.runId}:${target.outputId}`;
    case "workspace":
      return `workspace:${target.taskId}:${target.workspaceId}:${target.workspaceEpoch}:${target.path}`;
  }
}

const failed = (reason?: "capacity"): FilePreview => ({
  state: "error",
  content: "",
  truncated: false,
  redacted: false,
  ...(reason ? { reason } : {}),
});

export class FilePreviewLoader {
  private readonly preparations = new Slots(2, 8);
  // Chips arrive by the dozen and each item is tiny, so the thumbnail tier
  // queues instead of competing with the viewer tier's two preparations.
  private readonly thumbnails = new Slots(3, 32);
  private session = new AbortController();
  private nextId = 1n;
  private epoch: string | null = null;
  private readonly epochWaiters = new Set<() => void>();

  private readonly invoke: Invoke;
  private readonly generation: () => string | undefined;
  private readonly images: PreviewImagePool;
  private readonly playbacks = new Map<() => void, string>();
  private playbackBytes = 0;
  private readonly loadAddress: LoadAddress;
  constructor(
    invoke: Invoke,
    generation: () => string | undefined,
    images = new PreviewImagePool(),
    load = loadAddress,
  ) {
    this.images = images;
    this.loadAddress = load;
    this.invoke = invoke;
    this.generation = generation;
  }

  reset() {
    this.session.abort();
    this.session = new AbortController();
    this.epoch = null;
    this.images.clear();
    for (const release of this.playbacks.keys()) release();
    for (const notify of this.epochWaiters) notify();
  }
  observeSecurityEpoch(epoch: string) {
    if (this.epoch !== null && BigInt(epoch) < BigInt(this.epoch)) return;
    if (epoch === this.epoch) return;
    this.epoch = epoch;
    this.images.observeSecurityEpoch(epoch);
    for (const [release, ownerEpoch] of this.playbacks)
      if (ownerEpoch !== epoch) release();
    for (const notify of this.epochWaiters) notify();
  }
  private waitForNewEpoch(previous: string | null, signal: AbortSignal) {
    if (this.epoch !== previous) return Promise.resolve();
    return new Promise<void>((resolve, reject) => {
      const finish = () => {
        this.epochWaiters.delete(notify);
        signal.removeEventListener("abort", abort);
      };
      const notify = () => {
        if (this.epoch !== previous) {
          finish();
          resolve();
        }
      };
      const abort = () => {
        finish();
        reject(abortError());
      };
      check(signal);
      this.epochWaiters.add(notify);
      signal.addEventListener("abort", abort, { once: true });
    });
  }
  load(
    target: FileTarget,
    options: FilePreviewLoadOptions = {},
  ): Promise<FilePreview> {
    return this.loadTarget(commands.previewFile, target, options);
  }
  /// The viewer tier for a registered image: the original, under the same
  /// grant, chunk transfer, capacity and security rules as any other preview.
  loadAttachment(
    target: MediaTarget,
    options: FilePreviewLoadOptions = {},
  ): Promise<FilePreview> {
    return this.loadTarget(commands.mediaPreview, target, options);
  }
  /// The thumbnail tier: one request, one whole answer, no Host grant to
  /// release. A Workspace image's is derived on demand, so a request still
  /// being derived is withdrawn with its caller and asked again while the
  /// Host is busy. The derived pixels register in the same image pool, so
  /// the security epoch and the window's decoded-image budget govern them.
  async loadThumbnail(
    target: ThumbnailTarget,
    options: FilePreviewLoadOptions = {},
  ): Promise<MediaThumbnailResult> {
    const controller = new AbortController();
    const sessionSignal = this.session.signal;
    const abort = () => controller.abort();
    sessionSignal.addEventListener("abort", abort, { once: true });
    options.signal?.addEventListener("abort", abort, { once: true });
    if (sessionSignal.aborted || options.signal?.aborted) abort();
    const timer = setTimeout(abort, 30_000);
    const signal = controller.signal;
    const priority = options.priority === "interactive";
    try {
      const generation = this.generation();
      if (!generation) throw abortError();
      let securityRetry = false;
      let busy = 0;
      let backoff = 0;
      for (;;) {
        // A busy Host is asked again later, without holding a slot meanwhile.
        if (backoff) await delay(backoff, signal);
        check(signal);
        const observed = this.epoch;
        const release = await this.thumbnails.acquire(signal, priority);
        let reservation: { release: () => void } | undefined;
        const previewId = String(this.nextId++);
        // Withdraws a derivation still under way; an answered one has
        // nothing left to release.
        const cancel = () => {
          void this.invoke(commands.releasePreview, {
            generation,
            previewId,
          }).catch(() => {});
        };
        signal.addEventListener("abort", cancel, { once: true });
        try {
          check(signal);
          if (generation !== this.generation()) throw abortError();
          const response = decodeMediaThumbnail(
            await this.invoke(commands.mediaThumbnail, {
              generation,
              previewId,
              target,
            }),
          );
          signal.removeEventListener("abort", cancel);
          check(signal);
          if (response.state === "busy") {
            backoff = Math.min(1000, 100 * 2 ** Math.min(busy++, 4));
            continue;
          }
          backoff = 0;
          if (response.state === "unsupported")
            return response.reason
              ? { state: response.state, reason: response.reason }
              : { state: response.state };
          if (response.state !== "ready") return { state: response.state };
          const descriptor = response.thumbnail;
          if (this.epoch === null) this.epoch = descriptor.securityEpoch;
          if (this.epoch !== descriptor.securityEpoch)
            throw new StaleSecurity();
          const reserved = this.images.reserve(
            { ...descriptor, id: `thumb:${generation}:${mediaKey(target)}` },
            priority,
          );
          reservation = reserved;
          reserved.setSource(
            `data:${descriptor.mediaType};base64,${descriptor.dataBase64}`,
          );
          reservation = undefined;
          return {
            state: "ready",
            image: reserved.image,
            source: descriptor.source,
            release: reserved.release,
          };
        } catch (error) {
          if (error instanceof StaleSecurity && !securityRetry) {
            securityRetry = true;
            await this.waitForNewEpoch(observed, signal);
            continue;
          }
          if (error instanceof Capacity) return { state: "capacity" };
          throw error;
        } finally {
          signal.removeEventListener("abort", cancel);
          reservation?.release();
          release();
        }
      }
    } catch (error) {
      if (error instanceof Capacity) return { state: "capacity" };
      throw error;
    } finally {
      clearTimeout(timer);
      sessionSignal.removeEventListener("abort", abort);
      options.signal?.removeEventListener("abort", abort);
    }
  }
  listDirectory(
    taskId: string,
    workspaceId: string,
    workspaceEpoch: string,
    path: string,
    options: FilePreviewLoadOptions = {},
  ): Promise<WorkspaceDirectory> {
    return this.ask(
      commands.listDirectory,
      { taskId, workspaceId, workspaceEpoch, path },
      (value) => {
        const result = decodeWorkspaceDirectory(value);
        return result.state === "busy" ? null : result;
      },
      { ...options, priority: "interactive" },
    );
  }
  /// What a file is right now. The same request shape, ids and preparation
  /// slots as a preview of it, and nothing to release afterwards.
  describe(
    target: FileTarget,
    options: FilePreviewLoadOptions = {},
  ): Promise<FileDescriptionResult> {
    return this.ask(
      commands.describeFile,
      { target },
      (value) => {
        const result = decodeFileDescription(value);
        return result.state === "busy" ? null : result;
      },
      options,
    );
  }
  /// One answer that holds no Host resource: cancelled with its caller, asked
  /// again while the Host is busy, and over with its own deadline.
  private async ask<Result>(
    command: string,
    request: Record<string, NativeSdkJson>,
    /// Null while the Host is busy.
    decode: (value: unknown) => Result | null,
    options: FilePreviewLoadOptions,
  ): Promise<Result> {
    const controller = new AbortController();
    const session = this.session.signal;
    const abort = () => controller.abort();
    session.addEventListener("abort", abort, { once: true });
    options.signal?.addEventListener("abort", abort, { once: true });
    if (session.aborted || options.signal?.aborted) abort();
    const timer = setTimeout(abort, 30_000);
    const generation = this.generation();
    try {
      if (!generation) throw abortError();
      let busy = 0;
      for (;;) {
        check(controller.signal);
        if (generation !== this.generation()) throw abortError();
        // A full queue in this window reads as a busy Host: ask again later.
        const release = await this.preparations
          .acquire(controller.signal, options.priority === "interactive")
          .catch((error: unknown) => {
            if (error instanceof Capacity) return null;
            throw error;
          });
        if (release) {
          const previewId = String(this.nextId++);
          const cancel = () => {
            void this.invoke(commands.releasePreview, {
              generation,
              previewId,
            }).catch(() => {});
          };
          controller.signal.addEventListener("abort", cancel, { once: true });
          try {
            check(controller.signal);
            const result = decode(
              await this.invoke(command, { generation, previewId, ...request }),
            );
            check(controller.signal);
            if (result !== null) return result;
          } finally {
            release();
            controller.signal.removeEventListener("abort", cancel);
          }
        }
        await delay(
          Math.min(1000, 100 * 2 ** Math.min(busy++, 4)),
          controller.signal,
        );
      }
    } finally {
      clearTimeout(timer);
      session.removeEventListener("abort", abort);
      options.signal?.removeEventListener("abort", abort);
    }
  }
  private async loadTarget(
    command: typeof commands.previewFile | typeof commands.mediaPreview,
    target: FileTarget | MediaTarget,
    options: FilePreviewLoadOptions,
  ): Promise<FilePreview> {
    const controller = new AbortController();
    const sessionSignal = this.session.signal;
    const abort = () => controller.abort();
    sessionSignal.addEventListener("abort", abort, { once: true });
    options.signal?.addEventListener("abort", abort, { once: true });
    if (sessionSignal.aborted || options.signal?.aborted) abort();
    const timer = setTimeout(abort, 30_000);
    const signal = controller.signal;
    const generation = this.generation();
    const priority = options.priority === "interactive";
    try {
      if (!generation) throw abortError();
      let busyCount = 0,
        securityRetry = false;
      for (;;) {
        check(signal);
        if (generation !== this.generation()) throw abortError();
        const releasePreparation = await this.preparations.acquire(
          signal,
          priority,
        );
        if (signal.aborted) {
          releasePreparation();
          check(signal);
        }
        const previewId = String(this.nextId++);
        const key = { generation, previewId };
        const observed = this.epoch;
        let released = false;
        // Handed on to whoever plays it, whose release is the Host's.
        let handedOn = false;
        let releasing: Promise<void> | undefined;
        let disposeReservation: (() => void) | undefined;
        const releaseHost = async () => {
          if (released) return;
          releasing ??= this.invoke(commands.releasePreview, key).then(
            (value) => {
              decodePreviewRelease(value, generation, previewId);
              released = true;
            },
          );
          return releasing.catch((error: unknown) => {
            releasing = undefined;
            throw error;
          });
        };
        const cancelHost = () => {
          void releaseHost().catch(() => {});
        };
        signal.addEventListener("abort", cancelHost, { once: true });
        try {
          const response = decodeFilePreview(
            await this.invoke(command, { ...key, target }),
          );
          releasePreparation();
          check(signal);
          if (response.state === "busy") {
            await releaseHost();
            await delay(
              Math.min(1000, 100 * 2 ** Math.min(busyCount++, 4)),
              signal,
            );
            continue;
          }
          if (response.state === "stale_security") throw new StaleSecurity();
          const played = response.video ?? response.audio;
          const descriptor = played ?? response.image;
          if (!descriptor)
            return {
              state: response.state,
              content: response.content,
              truncated: response.truncated,
              redacted: response.redacted,
              ...(response.reason ? { reason: response.reason } : {}),
            };
          if (this.epoch === null) this.epoch = descriptor.securityEpoch;
          if (this.epoch !== descriptor.securityEpoch)
            throw new StaleSecurity();
          if (played?.address !== undefined) {
            const { address, version } = played;
            const reservation = this.reservePlayback(
              0,
              played.securityEpoch,
              // Nothing else tells the Host, so it is told again if need be.
              () =>
                void releaseHost().catch(() => releaseHost().catch(() => {})),
            );
            handedOn = true;
            reservation.setAddress(address, version);
            return {
              state: "ready",
              content: "",
              truncated: false,
              redacted: false,
              [response.video ? "video" : "audio"]: reservation.playback,
              release: reservation.release,
            };
          }
          if (played) {
            const reservation = this.reservePlayback(
              played.sizeBytes,
              played.securityEpoch,
            );
            disposeReservation = reservation.release;
            const parts: Uint8Array<ArrayBuffer>[] = [];
            const error = await this.readMedia(
              key,
              played,
              signal,
              reservation.playback.valid,
              (base64) => {
                const binary = atob(base64);
                const bytes = new Uint8Array(binary.length);
                for (let index = 0; index < binary.length; index++)
                  bytes[index] = binary.charCodeAt(index);
                parts.push(bytes);
              },
            );
            if (error) return { ...failed(), state: error };
            await releaseHost();
            check(signal);
            if (!reservation.playback.valid()) throw new StaleSecurity();
            reservation.setSource(new Blob(parts, { type: played.mediaType }));
            disposeReservation = undefined;
            return {
              state: "ready",
              content: "",
              truncated: false,
              redacted: false,
              [response.video ? "video" : "audio"]: reservation.playback,
              release: reservation.release,
            };
          }
          const imageDescriptor = response.image!;
          const reservation = this.images.reserve(
            {
              ...imageDescriptor,
              id: `file:${generation}:${previewId}`,
            },
            priority,
          );
          // A fit of an original past the WebView limits says so: the
          // original's size travels with it.
          const { image, release: dispose } = reservation;
          disposeReservation = dispose;
          const releaseReceipt = await this.images.receive(signal, priority);
          try {
            if (imageDescriptor.address !== undefined) {
              const bytes = await this.loadAddress(
                imageDescriptor.address,
                signal,
              ).catch(() => null);
              check(signal);
              await releaseHost();
              check(signal);
              if (
                !image.valid() ||
                this.epoch !== imageDescriptor.securityEpoch
              )
                throw new StaleSecurity();
              if (bytes?.size !== imageDescriptor.sizeBytes) return failed();
              reservation.setSource(bytes);
              disposeReservation = undefined;
              return {
                state: "ready",
                content: "",
                truncated: false,
                redacted: false,
                image,
                release: dispose,
              };
            }
            const parts: string[] = [];
            const error = await this.readMedia(
              key,
              imageDescriptor,
              signal,
              image.valid,
              (data) => parts.push(data),
            );
            if (error) return { ...failed(), state: error };
            await releaseHost();
            check(signal);
            if (!image.valid() || this.epoch !== descriptor.securityEpoch)
              throw new StaleSecurity();
            reservation.setSource(
              `data:${imageDescriptor.mediaType};base64,${parts.join("")}`,
            );
            parts.length = 0;
          } finally {
            releaseReceipt();
          }
          disposeReservation = undefined;
          return {
            state: "ready",
            content: "",
            truncated: false,
            redacted: false,
            image,
            release: dispose,
          };
        } catch (error) {
          if (error instanceof StaleSecurity && !securityRetry) {
            securityRetry = true;
            await releaseHost();
            await this.waitForNewEpoch(observed, signal);
            continue;
          }
          if (error instanceof Capacity) return failed("capacity");
          throw error;
        } finally {
          releasePreparation();
          disposeReservation?.();
          signal.removeEventListener("abort", cancelHost);
          if (!released && !handedOn) await releaseHost().catch(() => {});
        }
      }
    } catch (error) {
      if (error instanceof Capacity) return failed("capacity");
      throw error;
    } finally {
      clearTimeout(timer);
      sessionSignal.removeEventListener("abort", abort);
      options.signal?.removeEventListener("abort", abort);
    }
  }

  private async readMedia(
    key: PreviewKey,
    descriptor: MediaDescriptor,
    signal: AbortSignal,
    valid: () => boolean,
    append: (base64: string) => void,
  ): Promise<"restricted" | "error" | undefined> {
    const command = descriptor.mediaType.startsWith("video/")
      ? commands.readPreviewVideo
      : descriptor.mediaType.startsWith("audio/")
        ? commands.readPreviewAudio
        : commands.readPreviewImage;
    for (let offset = 0; offset < descriptor.sizeBytes;) {
      check(signal);
      if (!valid() || this.epoch !== descriptor.securityEpoch)
        throw new StaleSecurity();
      const chunk = decodePreviewChunk(
        await this.invoke(command, {
          ...key,
          token: descriptor.token,
          securityEpoch: descriptor.securityEpoch,
          offset: String(offset),
        }),
      );
      check(signal);
      if (chunk.state === "stale_security") throw new StaleSecurity();
      if (chunk.state !== "ready")
        return chunk.state === "restricted" ? "restricted" : "error";
      const count = Math.min(
        descriptor.chunkBytes,
        descriptor.sizeBytes - offset,
      );
      if (
        chunk.token !== descriptor.token ||
        chunk.offset !== offset ||
        chunk.bytes !== count ||
        (offset + count < descriptor.sizeBytes &&
          chunk.dataBase64.includes("="))
      )
        throw Error("Invalid preview chunk identity");
      append(chunk.dataBase64);
      offset += count;
    }
  }

  private reservePlayback(
    sizeBytes: number,
    securityEpoch: string,
    onRelease?: () => void,
  ) {
    if (
      this.playbacks.size >= 4 ||
      this.playbackBytes + sizeBytes > maxPreviewPlaybackBytes
    )
      throw new Capacity();
    this.playbackBytes += sizeBytes;
    let valid = true;
    let source = "";
    let bytes: Blob | null = null;
    let version: string | undefined;
    const listeners = new Set<() => void>();
    const release = () => {
      if (!valid) return;
      valid = false;
      this.playbacks.delete(release);
      this.playbackBytes -= sizeBytes;
      if (bytes) URL.revokeObjectURL(source);
      onRelease?.();
      source = "";
      bytes = null;
      for (const notify of listeners) notify();
      listeners.clear();
    };
    this.playbacks.set(release, securityEpoch);
    const playback: FilePreviewPlayback = {
      get src() {
        return source;
      },
      get bytes() {
        return bytes;
      },
      get version() {
        return version;
      },
      valid: () => valid,
      subscribe: (listener) => {
        listeners.add(listener);
        return () => {
          listeners.delete(listener);
        };
      },
    };
    return {
      playback,
      release,
      setAddress: (address: string, of: string) => {
        source = address;
        version = of;
      },
      setSource: (blob: Blob) => {
        if (!valid) return;
        source = URL.createObjectURL(blob);
        bytes = blob;
      },
    };
  }
}
