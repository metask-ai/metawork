import { MetaWorkError } from "../contracts/metawork-error.ts";
import type {
  FilePreviewImage,
  PreviewMediaType,
  PreviewSourceSize,
} from "../contracts/contracts.ts";
import { Slots, PreviewCapacityError } from "./preview-slots.ts";

export class PreviewImageSecurityError extends MetaWorkError {
  constructor() {
    super("PreviewImageSecurityError", "", true);
  }
}

// Shared by ordinary images and document pages in this Renderer connection.
// Owns encoded bytes and explicit DOM decode admission, not browser workers.
export class PreviewImagePool {
  private readonly receipts = new Slots(1, 8);
  receive(signal: AbortSignal, priority = false) {
    return this.receipts.acquire(signal, priority);
  }
  private readonly decodes = new Slots(1, 32);
  private readonly resources = new Map<() => void, string>();
  private epoch: string | null = null;
  private bytes = 0;
  private pixels = 0;

  clear() {
    for (const release of [...this.resources.keys()]) release();
    this.epoch = null;
  }

  observeSecurityEpoch(epoch: string) {
    if (this.epoch !== null && BigInt(epoch) <= BigInt(this.epoch)) return;
    this.epoch = epoch;
    for (const [release, ownerEpoch] of [...this.resources])
      if (ownerEpoch !== epoch) release();
  }

  reserve(
    descriptor: {
      id: string;
      mediaType: PreviewMediaType;
      sizeBytes: number;
      width: number;
      height: number;
      /// The original's size when this is the Host's fit of it.
      original?: PreviewSourceSize | null;
      version?: string;
      securityEpoch: string;
    },
    priority = false,
  ) {
    this.observeSecurityEpoch(descriptor.securityEpoch);
    if (descriptor.securityEpoch !== this.epoch)
      throw new PreviewImageSecurityError();
    const pixels = descriptor.width * descriptor.height;
    if (
      this.resources.size >= 32 ||
      this.bytes + descriptor.sizeBytes > 40 * 1024 * 1024 ||
      this.pixels + pixels > 33554432
    )
      throw new PreviewCapacityError();
    this.bytes += descriptor.sizeBytes;
    this.pixels += pixels;
    let source = "",
      bytes: Blob | null = null,
      valid = true;
    const listeners = new Set<() => void>();
    const release = () => {
      if (!valid) return;
      valid = false;
      if (bytes) URL.revokeObjectURL(source);
      source = "";
      bytes = null;
      this.bytes -= descriptor.sizeBytes;
      this.pixels -= pixels;
      this.resources.delete(release);
      for (const listener of listeners) listener();
    };
    this.resources.set(release, descriptor.securityEpoch);
    const image: FilePreviewImage = {
      id: descriptor.id,
      mediaType: descriptor.mediaType,
      width: descriptor.width,
      height: descriptor.height,
      original: descriptor.original ?? null,
      securityEpoch: descriptor.securityEpoch,
      get src() {
        return source;
      },
      get bytes() {
        return bytes;
      },
      ...(descriptor.version ? { version: descriptor.version } : {}),
      valid: () => valid,
      current: () => this.epoch === descriptor.securityEpoch,
      subscribe: (listener) => {
        listeners.add(listener);
        return () => {
          listeners.delete(listener);
        };
      },
      beginDecode: async (signal) => {
        if (!valid) throw new DOMException("Preview cancelled", "AbortError");
        const done = await this.decodes.acquire(signal, priority);
        if (!valid) {
          done();
          throw new DOMException("Preview cancelled", "AbortError");
        }
        return done;
      },
    };
    return {
      image,
      release,
      setSource: (value: string | Blob) => {
        if (!valid) return;
        bytes = typeof value === "string" ? null : value;
        source = typeof value === "string" ? value : URL.createObjectURL(value);
      },
    };
  }
}
