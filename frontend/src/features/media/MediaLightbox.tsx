import { useEffect, useState } from "react";
import type {
  FilePreview,
  FilePreviewLoadOptions,
  MediaTarget,
  FileTarget,
} from "../../bridge/contracts.ts";
import { ImageFileActions, type MenuFile } from "../../components/FileMenu.tsx";
import { previewImageCopy } from "../../components/preview-image-copy.ts";
import { Dialog } from "../../components/ui/dialog.tsx";
import { ImageLightboxPopup } from "../../components/ImageLightboxPopup.tsx";
import { useI18n } from "../../i18n/context.ts";

type ImageTarget = MediaTarget | FileTarget;
export type MediaViewerTarget<T extends ImageTarget = MediaTarget> = {
  media: T;
  name: string;
};

/** Reads and owns the original independently of thumbnails and panel tabs. */
export function MediaLightbox<T extends ImageTarget>({
  target,
  load,
  securityEpoch,
  file,
  finalFocus,
  onClose,
}: {
  target: MediaViewerTarget<T> | null;
  load?: (target: T, options?: FilePreviewLoadOptions) => Promise<FilePreview>;
  file?: MenuFile;
  finalFocus?: React.RefObject<HTMLElement | null>;
  /// The security epoch the original is shown under. A newer one revokes it,
  /// so the viewer asks for it again in place.
  securityEpoch?: string;
  onClose: () => void;
}) {
  const { t } = useI18n();
  const [result, setResult] = useState<{
    key: string;
    value: FilePreview;
  } | null>(null);
  const key = target ? JSON.stringify(target.media) : null;
  const preview = result?.key === key ? result.value : null;

  useEffect(() => {
    let current = true;
    let owned: FilePreview | undefined;
    const controller = new AbortController();
    setResult(null);
    if (!key || !load) return;
    void load(JSON.parse(key) as T, {
      signal: controller.signal,
      priority: "interactive",
    }).then(
      (value) => {
        if (!current) {
          value.release?.();
          return;
        }
        owned = value;
        setResult({ key, value });
      },
      () => {
        if (current)
          setResult({
            key,
            value: {
              state: "error",
              content: "",
              truncated: false,
              redacted: false,
            },
          });
      },
    );
    return () => {
      current = false;
      controller.abort();
      owned?.release?.();
    };
  }, [key, load, securityEpoch]);

  const image = preview?.state === "ready" ? preview.image : undefined;
  const failure = preview?.state === "ready" ? "unsupported" : preview?.state;
  return (
    <Dialog.Root
      open={target !== null}
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
    >
      <ImageLightboxPopup
        name={target?.name ?? ""}
        image={image}
        finalFocus={finalFocus}
        fileActions={
          file &&
          image && (
            <ImageFileActions
              file={{ ...file, copyImage: previewImageCopy(image, true) }}
            />
          )
        }
        onFailure={() =>
          setResult(
            key
              ? {
                  key,
                  value: {
                    state: "error",
                    content: "",
                    truncated: false,
                    redacted: false,
                  },
                }
              : null,
          )
        }
      >
        {!image && (
          <p className="media-lightbox-state" aria-live="polite">
            {preview?.reason
              ? t(`file_preview.state.${preview.reason}`)
              : failure
                ? t(`file_preview.state.${failure}`)
                : t("file_preview.loading")}
          </p>
        )}
      </ImageLightboxPopup>
    </Dialog.Root>
  );
}
