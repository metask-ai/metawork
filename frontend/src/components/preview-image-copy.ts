import {
  imageClipboardAvailable,
  writeImageClipboard,
} from "../platform/clipboard.ts";
import type { FileMenuOutcome, MenuFile } from "./FileMenu.tsx";
import type { PreviewImageResource } from "./PreviewImageView.tsx";

/** An image that also knows whether what it was checked under still holds. */
export interface CopyableImage extends PreviewImageResource {
  current: () => boolean;
  /** What `src` is of, where its release revokes that. */
  readonly bytes?: Blob | null;
}

/** What a file menu says about copying an image. */
export type ImageCopy = Pick<MenuFile, "copyImage" | "copyImageNote">;

const tooLarge: ImageCopy = {
  copyImage: null,
  copyImageNote: "outputs.copy_image_too_large",
};

/** The WebView limits an original is delivered within (Bridge contract). */
export function withinWebView(size: { width: number; height: number }) {
  return (
    Math.max(size.width, size.height) <= 8192 &&
    size.width * size.height <= 16777216
  );
}

/**
 * Copies a displayed image: what the Host checked and handed over, as the
 * WebView decodes it, in its own resolution. A copy is of the original's
 * resolution, so the Host's fit of an original past the WebView limits is
 * not copied; it says why instead. Undefined where the runtime has no such
 * clipboard, null while there is no decoded image.
 */
export function previewImageCopy(
  image: CopyableImage | null | undefined,
  decoded: boolean,
): ImageCopy {
  if (!imageClipboardAvailable()) return { copyImage: undefined };
  if (image?.original) return tooLarge;
  if (!image || !decoded) return { copyImage: null };
  return { copyImage: (signal) => copyPreviewImage(image, signal) };
}

/**
 * The same while a smaller picture stands in for the original: the copy waits
 * for that, unless it will not be one to copy.
 */
export function pendingImageCopy(original: {
  width: number;
  height: number;
}): ImageCopy {
  if (!imageClipboardAvailable()) return { copyImage: undefined };
  return withinWebView(original)
    ? { copyImage: null, copyImageNote: "outputs.copy_image_loading" }
    : tooLarge;
}

/** The viewer tier's answer for one image, as the copy below reads it. */
export type OriginalRead = (signal: AbortSignal) => Promise<{
  state: string;
  image?: CopyableImage;
  release?: () => void;
}>;

/**
 * Copies the original of a picture shown reduced: the shown pixels are not
 * the original's, so the original is read through the viewer tier within the
 * click and copied at its own resolution. An original known to be past the
 * WebView limits is not offered, and one found to be past them says so.
 * `source` is the original's size where the reduced answer gave it.
 */
export function originalImageCopy(
  read: OriginalRead | undefined,
  decoded: boolean,
  source: { width: number; height: number } | null | undefined,
): ImageCopy {
  if (!imageClipboardAvailable()) return { copyImage: undefined };
  if (source && !withinWebView(source)) return tooLarge;
  if (!read || !decoded) return { copyImage: null };
  return { copyImage: (signal) => copyOriginalImage(read, signal) };
}

async function copyOriginalImage(
  read: OriginalRead,
  signal: AbortSignal,
): Promise<FileMenuOutcome> {
  let release: (() => void) | undefined;
  let image: CopyableImage | undefined;
  let fitted = false;
  try {
    await writeImageClipboard(async () => {
      const original = await read(signal);
      release = original.release;
      if (original.state !== "ready" || !original.image)
        throw new Error("The original is not available");
      if (original.image.original) {
        fitted = true;
        throw new Error("The original is past the WebView limits");
      }
      image = original.image;
      const png = await encodePng(image.src);
      signal.throwIfAborted();
      if (!image.current())
        throw new Error("The image is not authorized any more");
      return png;
    });
    return null;
  } catch {
    if (signal.aborted) return null;
    if (fitted) return { message: "outputs.copy_image_too_large" };
    return {
      message:
        !image || image.current()
          ? "outputs.state.copy_failed"
          : "outputs.state.stale_security",
    };
  } finally {
    release?.();
  }
}

async function copyPreviewImage(
  image: CopyableImage,
  signal: AbortSignal,
): Promise<FileMenuOutcome> {
  // Its release once it is out of view does not take the pixels back; a change
  // of what it was checked under does.
  const held = image.bytes ? URL.createObjectURL(image.bytes) : null;
  const source = held ?? image.src;
  try {
    await writeImageClipboard(async () => {
      const png = await encodePng(source);
      signal.throwIfAborted();
      if (!image.current())
        throw new Error("The image is not authorized any more");
      return png;
    });
    return null;
  } catch {
    if (signal.aborted) return null;
    return {
      message: image.current()
        ? "outputs.state.copy_failed"
        : "outputs.state.stale_security",
    };
  } finally {
    if (held) URL.revokeObjectURL(held);
  }
}

async function encodePng(source: string): Promise<Blob> {
  const element = new Image();
  element.src = source;
  await element.decode();
  const canvas = document.createElement("canvas");
  try {
    canvas.width = element.naturalWidth;
    canvas.height = element.naturalHeight;
    const context = canvas.getContext("2d");
    if (!context) throw new Error("No canvas to encode the image on");
    context.drawImage(element, 0, 0);
    return await new Promise<Blob>((resolve, reject) =>
      canvas.toBlob(
        (blob) =>
          blob ? resolve(blob) : reject(new Error("The image is not encoded")),
        "image/png",
      ),
    );
  } finally {
    // Its pixels are freed here and not whenever the element is collected.
    canvas.width = 0;
    canvas.height = 0;
  }
}
