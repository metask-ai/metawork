import type {
  FilePreview,
  FilePreviewLoadOptions,
  MediaTarget,
  MediaThumbnailResult,
  ThumbnailTarget,
} from "../../contracts/contracts.ts";
import type { FilePreviewLoader } from "../file-preview.ts";

/**
 * The requests of the Host's `metawork.media` namespace (D13): the viewer
 * tier of an image a draft holds or a message was sent with, and the
 * thumbnail tier of those and of any Workspace image. They go through the client's preview resources, which hold
 * this connection's preparation slots, image pool and security epoch. The
 * client exposes them as `client.media`.
 */
export class MediaRequests {
  readonly #previews: FilePreviewLoader;
  constructor(previews: FilePreviewLoader) {
    this.#previews = previews;
  }
  /** The viewer tier for a registered image, draft or sent. */
  preview(
    target: MediaTarget,
    options?: FilePreviewLoadOptions,
  ): Promise<FilePreview> {
    return this.#previews.loadAttachment(target, options);
  }
  /** The thumbnail tier: a reduced image of a file or an attachment. */
  thumbnail(
    target: ThumbnailTarget,
    options?: FilePreviewLoadOptions,
  ): Promise<MediaThumbnailResult> {
    return this.#previews.loadThumbnail(target, options);
  }
}
