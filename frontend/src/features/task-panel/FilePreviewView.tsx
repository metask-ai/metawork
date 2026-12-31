import {
  ImageFileActions,
  useFileMenuTrigger,
  type MenuFile,
} from "../../components/FileMenu.tsx";
import { AudioPlayer } from "../../components/AudioPlayer.tsx";
import { previewImageCopy } from "../../components/preview-image-copy.ts";
import { PreviewImageView } from "../../components/PreviewImageView.tsx";
import {
  useCallback,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
} from "react";
import type {
  FilePreview,
  FilePreviewImage,
  FilePreviewPlayback,
  FileReferenceView,
} from "../../contracts/contracts.ts";
import {
  Markdown,
  type MarkdownWebLink,
} from "../../components/ai/Markdown.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { Button } from "../../components/ui/button.tsx";
import { Dialog } from "../../components/ui/dialog.tsx";
import { Tabs } from "../../components/ui/tabs.tsx";
import { useI18n } from "../../i18n/context.ts";
import { MediaLightboxPopup } from "../../components/MediaLightboxPopup.tsx";
import { HighlightedSource } from "./HighlightedSource.tsx";
import { DelimitedTable, parseDelimitedTable } from "./DelimitedTable.tsx";
import type { OfficePosition } from "./office-document.ts";
import { OfficeDocumentView } from "./OfficeDocumentView.tsx";
import { UnshownFile } from "./UnshownFile.tsx";
import type { FilePreviewMode } from "./useTaskPanelViewStates.ts";
export type FilePreviewViewState = {
  selected: FileReferenceView;
  /** `rereading` keeps showing the last read until the new one settles. */
  phase: "loading" | "rereading" | "settled";
  preview: FilePreview | null;
  /** A picture just read: decoded out of sight before it takes over. */
  next?: FilePreview;
};
function PreviewedVideo({
  video,
  name,
  file,
  onFailure,
}: {
  video: FilePreviewPlayback;
  name: string;
  file: MenuFile | null;
  onFailure: () => void;
}) {
  const { t } = useI18n();
  const valid = useSyncExternalStore(video.subscribe, video.valid, video.valid);
  const [failed, setFailed] = useState(false);
  const player = useRef<HTMLVideoElement | null>(null);
  const attach = useCallback((element: HTMLVideoElement | null) => {
    if (!element) player.current?.pause();
    player.current = element;
  }, []);
  return valid && !failed ? (
    <video
      className="task-panel-preview-video"
      src={video.src}
      ref={attach}
      aria-label={name}
      controls
      playsInline
      preload="metadata"
      controlsList="nodownload noremoteplayback"
      disablePictureInPicture
      onError={() => {
        setFailed(true);
        onFailure();
      }}
    />
  ) : file ? (
    <UnshownFile file={file} reason="video_preview.failed" />
  ) : (
    <p role="status">{t("video_preview.failed")}</p>
  );
}
function PreviewedAudio({
  audio,
  name,
  file,
  onFailure,
}: {
  audio: FilePreviewPlayback;
  name: string;
  file: MenuFile | null;
  onFailure: () => void;
}) {
  const valid = useSyncExternalStore(audio.subscribe, audio.valid, audio.valid);
  const [failed, setFailed] = useState(false);
  const trigger = useFileMenuTrigger(file);
  return (
    <div className="task-panel-preview-audio" {...trigger}>
      <AudioPlayer
        name={name}
        audio={valid && !failed ? audio : undefined}
        failed={!valid || failed}
        onFailure={() => {
          setFailed(true);
          onFailure();
        }}
      />
    </div>
  );
}
function PreviewedImage({
  image,
  displayPath,
  file,
  hidden,
  onReady,
  onFailure,
}: {
  image: FilePreviewImage;
  displayPath: string;
  file: MenuFile | null;
  hidden: boolean;
  onReady?: () => void;
  onFailure: () => void;
}) {
  const { t } = useI18n();
  const [decoded, setDecoded] = useState(false);
  const [expanded, setExpanded] = useState(false);
  const imageFile = file && {
    ...file,
    ...previewImageCopy(image, decoded),
  };
  const trigger = useFileMenuTrigger(imageFile);
  return (
    <Dialog.Root
      open={expanded}
      onOpenChange={(open) => {
        if (!open || (decoded && image.valid() && image.current()))
          setExpanded(open);
      }}
    >
      <div className="task-panel-preview-image" hidden={hidden}>
        <Dialog.Trigger
          className="task-panel-preview-image-open"
          aria-label={t("file_preview.enlarge_image", { name: displayPath })}
          aria-disabled={!decoded || undefined}
          {...trigger}
        >
          <PreviewImageView
            image={image}
            alt={displayPath}
            onReady={() => {
              setDecoded(true);
              onReady?.();
            }}
            onFailure={() => {
              setDecoded(false);
              setExpanded(false);
              onFailure();
            }}
          />
        </Dialog.Trigger>
        {image.original && (
          <p className="task-panel-preview-image-note">
            {t("file_preview.reduced", {
              width: image.original.width,
              height: image.original.height,
            })}
          </p>
        )}
      </div>
      <MediaLightboxPopup
        fileActions={imageFile && <ImageFileActions file={imageFile} />}
        name={displayPath.split("/").at(-1) || displayPath}
        identity={image.id}
        image={image}
      />
    </Dialog.Root>
  );
}

export function FilePreviewView({
  state,
  file = null,
  mode,
  scrollTop,
  documentPosition,
  onModeChange,
  onScrollTopChange,
  onRetry,
  onNextSettled,
  webLink,
  onOpenInBrowser,
}: {
  state: FilePreviewViewState;
  file?: MenuFile | null;
  mode: FilePreviewMode;
  scrollTop: number;
  /** Where the reader is in an Office document, kept with the tab. */
  documentPosition: { current: OfficePosition | null };
  onModeChange: (mode: FilePreviewMode) => void;
  onScrollTopChange: (scrollTop: number) => void;
  onRetry: () => void;
  /** The next picture is decoded, or cannot be. */
  onNextSettled?: (next: FilePreview) => void;
  webLink: MarkdownWebLink;
  /** Opens a web address in the system browser; false when it could not. */
  onOpenInBrowser: (address: string) => Promise<boolean>;
}) {
  const { t } = useI18n();
  const root = useRef<HTMLDivElement | null>(null);
  const markdown = /\.(?:md|markdown)$/i.test(state.selected.displayPath);
  const ready = state.phase !== "loading" && state.preview?.state === "ready";
  const rows = useMemo(() => {
    const preview = state.preview;
    if (
      !ready ||
      !preview ||
      preview.truncated ||
      preview.redacted ||
      preview.image ||
      preview.video ||
      preview.audio ||
      preview.document
    )
      return null;
    return parseDelimitedTable(state.selected.displayPath, preview.content);
  }, [ready, state.preview, state.selected.displayPath]);
  const rendered = markdown || rows !== null;
  const name =
    state.selected.displayPath.split("/").at(-1) || state.selected.displayPath;
  const shownInPlace =
    state.preview?.image ??
    state.preview?.video ??
    state.preview?.audio ??
    state.preview?.document;
  const status = state.phase === "loading" ? "loading" : state.preview?.state;
  const failureMessage = state.preview?.reason
    ? (`file_preview.state.${state.preview.reason}` as const)
    : status && status !== "loading" && status !== "ready"
      ? (`file_preview.state.${status}` as const)
      : "file_preview.state.error";
  useLayoutEffect(() => {
    if (mode !== "preview") return;
    const document = root.current?.querySelector<HTMLElement>(
      ".task-panel-preview-document",
    );
    if (document) document.scrollTop = scrollTop;
  }, [mode, scrollTop, state.selected.id, status]);
  return (
    <Tabs.Root
      ref={root}
      render={<section />}
      value={mode}
      onValueChange={(value) => onModeChange(String(value) as FilePreviewMode)}
      className="task-panel-resource-view"
      aria-live="polite"
      aria-busy={state.phase !== "settled"}
    >
      {rendered && ready && !shownInPlace && (
        <Tabs.List
          className="task-panel-preview-modes"
          aria-label={t("file_preview.mode")}
        >
          <Tabs.Tab value="preview">{t("file_preview.rendered")}</Tabs.Tab>
          <Tabs.Tab value="source">{t("file_preview.source")}</Tabs.Tab>
        </Tabs.List>
      )}

      <div className="task-panel-resource-body">
        {status === "loading" ? (
          // Loading shows nothing: only screen readers hear it.
          <div className="task-panel-resource-state">
            <span className="sr-only">{t("file_preview.loading")}</span>
          </div>
        ) : ready && state.preview ? (
          <>
            {(state.preview.truncated || state.preview.redacted) && (
              <div className="task-panel-resource-flags">
                {state.preview.truncated && (
                  <span>{t("file_preview.state.truncated")}</span>
                )}
                {state.preview.redacted && (
                  <span>{t("file_preview.state.redacted")}</span>
                )}
              </div>
            )}
            {state.preview.image ? (
              // The next picture keeps its element when it takes over, so
              // nothing blank shows between the two.
              [state.preview, state.next].map((preview, index) => {
                if (!preview?.image) return null;
                const settled =
                  index === 1 ? () => onNextSettled?.(preview) : undefined;
                return (
                  <PreviewedImage
                    key={JSON.stringify([state.selected.id, preview.image.id])}
                    image={preview.image}
                    displayPath={state.selected.displayPath}
                    file={file}
                    hidden={index === 1}
                    onReady={settled}
                    onFailure={() => {
                      preview.release?.();
                      settled?.();
                    }}
                  />
                );
              })
            ) : state.preview.video ? (
              <PreviewedVideo
                key={state.preview.video.src}
                video={state.preview.video}
                name={name}
                file={file}
                onFailure={() => state.preview?.release?.()}
              />
            ) : state.preview.audio ? (
              <PreviewedAudio
                key={state.preview.audio.src}
                audio={state.preview.audio}
                name={name}
                file={file}
                onFailure={() => state.preview?.release?.()}
              />
            ) : state.preview.document ? (
              <OfficeDocumentView
                key={JSON.stringify([
                  state.selected.id,
                  state.preview.document.version,
                ])}
                document={state.preview.document}
                displayPath={state.selected.displayPath}
                file={file}
                position={documentPosition}
                onOpenLink={onOpenInBrowser}
                onRetry={onRetry}
              />
            ) : rendered ? (
              <>
                <Tabs.Panel
                  value="preview"
                  className="task-panel-preview-document"
                  onScroll={(event) =>
                    onScrollTopChange(event.currentTarget.scrollTop)
                  }
                >
                  {rows ? (
                    <DelimitedTable rows={rows} />
                  ) : (
                    <Markdown textResourcesOnly webLink={webLink}>
                      {state.preview.content}
                    </Markdown>
                  )}
                </Tabs.Panel>
                <Tabs.Panel
                  value="source"
                  className="task-panel-preview-source"
                >
                  <HighlightedSource
                    displayPath={state.selected.displayPath}
                    content={state.preview.content}
                    scrollTop={scrollTop}
                    onScrollTopChange={onScrollTopChange}
                  />
                </Tabs.Panel>
              </>
            ) : (
              <HighlightedSource
                displayPath={state.selected.displayPath}
                content={state.preview.content}
                scrollTop={scrollTop}
                onScrollTopChange={onScrollTopChange}
              />
            )}
          </>
        ) : status === "unsupported" &&
          file &&
          (!state.preview?.reason ||
            state.preview.reason === "document_limit") ? (
          <UnshownFile file={file} reason={failureMessage} />
        ) : (
          <div className="task-panel-resource-state">
            <div>
              <p>{t(failureMessage)}</p>
              {(status === "changing" || status === "error") && (
                <Button
                  type="button"
                  variant="secondary"
                  size="sm"
                  disabled={state.phase === "rereading"}
                  onClick={onRetry}
                >
                  {t("file_preview.retry")}
                </Button>
              )}
            </div>
          </div>
        )}
      </div>
    </Tabs.Root>
  );
}
export function FilePreviewRefreshAction({
  state,
  onRefresh,
}: {
  state: FilePreviewViewState;
  onRefresh: () => void;
}) {
  const { t } = useI18n();
  return (
    <button
      type="button"
      className="task-panel-header-action focus-ring"
      aria-label={t("file_preview.refresh")}
      title={t("file_preview.refresh")}
      disabled={state.phase !== "settled"}
      onClick={onRefresh}
    >
      <Icon name="refresh" />
    </button>
  );
}
