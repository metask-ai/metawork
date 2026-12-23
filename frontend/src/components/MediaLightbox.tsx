import { useEffect, useState, type ReactNode } from "react";
import { ImageFileActions, type MenuFile } from "./FileMenu.tsx";
import { previewImageCopy, type CopyableImage } from "./preview-image-copy.ts";
import { Dialog } from "./ui/dialog.tsx";
import { MediaLightboxPopup } from "./MediaLightboxPopup.tsx";
import { useI18n, type MessageId } from "../i18n/context.ts";

// The view only needs a displayable state, the resource and its release handle.
type PreviewState<Id> = Id extends `file_preview.state.${infer State}`
  ? State
  : never;
type OriginalPreview = {
  state: "ready" | PreviewState<MessageId>;
  reason?: PreviewState<MessageId>;
  image?: CopyableImage;
  release?: () => void;
};
export type MediaViewerTarget<T> = {
  media: T;
  name: string;
};

/** Reads and owns the original independently of thumbnails and panel tabs. */
export function MediaLightbox<T>({
  target,
  load,
  securityEpoch,
  file,
  note,
  unavailable,
  navigation,
  finalFocus,
  animateFromTrigger,
  onClose,
}: {
  target: MediaViewerTarget<T> | null;
  load?: (
    target: T,
    options: { signal: AbortSignal; priority: "interactive" },
  ) => Promise<OriginalPreview>;
  file?: MenuFile;
  note?: ReactNode;
  /** Why there is no original at all; said in place of the read's failure. */
  unavailable?: string;
  navigation?: ReactNode;
  finalFocus?: React.RefObject<HTMLElement | null>;
  animateFromTrigger?: boolean;
  /// The security epoch the original is shown under. A newer one revokes it,
  /// so the viewer asks for it again in place.
  securityEpoch?: string;
  onClose: () => void;
}) {
  const { t } = useI18n();
  const [result, setResult] = useState<{
    key: string;
    value: OriginalPreview;
  } | null>(null);
  const key = target ? JSON.stringify(target.media) : null;
  const preview = result?.key === key ? result.value : null;
  const [closing, setClosing] = useState(false);

  useEffect(() => {
    let current = true;
    let owned: OriginalPreview | undefined;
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
  const reason = preview?.reason ?? failure;
  return (
    <Dialog.Root
      open={target !== null && !closing}
      onOpenChange={(open) => {
        if (open || closing) return;
        // Keep the selected original alive until the dialog finishes fading.
        if (animateFromTrigger && image) setClosing(true);
        else onClose();
      }}
      onOpenChangeComplete={(open) => {
        if (!open && closing) onClose();
      }}
    >
      <MediaLightboxPopup
        name={target?.name ?? ""}
        image={image}
        finalFocus={finalFocus}
        motion={animateFromTrigger ? (closing ? "close" : "open") : undefined}
        note={note}
        navigation={navigation}
        fileActions={
          file &&
          image && (
            <ImageFileActions
              file={{ ...file, ...previewImageCopy(image, true) }}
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
                  },
                }
              : null,
          )
        }
      >
        {!image && (
          // The original opens quickly: while it is read the viewer stays
          // dark and only screen readers hear that it is loading. The same
          // live region then shows why it cannot be shown.
          <p
            className={
              unavailable || reason ? "media-lightbox-state" : "sr-only"
            }
            aria-live="polite"
          >
            {unavailable ??
              (reason
                ? t(`file_preview.state.${reason}`)
                : t("file_preview.loading"))}
          </p>
        )}
      </MediaLightboxPopup>
    </Dialog.Root>
  );
}
