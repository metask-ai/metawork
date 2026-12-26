import { useEffect, useState, type ReactNode } from "react";
import { ImageFileActions, type MenuFile } from "./FileMenu.tsx";
import {
  pendingImageCopy,
  previewImageCopy,
  type CopyableImage,
} from "./preview-image-copy.ts";
import { Dialog } from "./ui/dialog.tsx";
import { MediaLightboxPopup, type StandIn } from "./MediaLightboxPopup.tsx";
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
  standIn,
  securityEpoch,
  file,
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
  /** The smaller picture the target is already shown as, if it is of the
   * same content: it is viewed at once, until the original is decoded. */
  standIn?: StandIn;
  file?: MenuFile;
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
    decoded?: boolean;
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
  const reason = image ? undefined : (preview?.reason ?? failure);
  // It never stands in for an original that cannot be shown.
  const first = reason ? undefined : standIn;
  const waiting = !image || (!!first && !result?.decoded);
  return (
    <Dialog.Root
      open={target !== null && !closing}
      onOpenChange={(open) => {
        if (open || closing) return;
        // Keep the selected picture alive until the dialog finishes fading.
        if (animateFromTrigger && (image || first)) setClosing(true);
        else onClose();
      }}
      onOpenChangeComplete={(open) => {
        if (!open && closing) onClose();
      }}
    >
      <MediaLightboxPopup
        name={target?.name ?? ""}
        identity={JSON.stringify([key, securityEpoch])}
        image={image}
        standIn={first}
        finalFocus={finalFocus}
        motion={animateFromTrigger ? (closing ? "close" : "open") : undefined}
        navigation={navigation}
        fileActions={
          file &&
          (image || first) && (
            // The Host acts on the file itself, whichever picture is shown;
            // only the copy is of what is shown.
            <ImageFileActions
              file={{
                ...file,
                ...(first && waiting
                  ? pendingImageCopy(first.original)
                  : previewImageCopy(image, true)),
              }}
            />
          )
        }
        onReady={() =>
          setResult((current) => current && { ...current, decoded: true })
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
        {waiting && (
          // While the original is read the viewer shows its stand-in, or
          // stays dark, and only screen readers hear that it is loading. The
          // same live region then shows why it cannot be shown.
          <p
            className={reason ? "media-lightbox-state" : "sr-only"}
            aria-live="polite"
          >
            {reason
              ? t(`file_preview.state.${reason}`)
              : t("file_preview.loading")}
          </p>
        )}
      </MediaLightboxPopup>
    </Dialog.Root>
  );
}
