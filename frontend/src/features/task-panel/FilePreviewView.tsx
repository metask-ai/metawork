import {
  ImageFileActions,
  useFileMenuTrigger,
  type MenuFile,
} from "../../components/FileMenu.tsx";
import { previewImageCopy } from "../../components/preview-image-copy.ts";
import { PreviewImageView } from "../../components/PreviewImageView.tsx";
import {
  useCallback,
  useLayoutEffect,
  useRef,
  useState,
  useSyncExternalStore,
} from "react";
import type {
  FilePreview,
  FilePreviewImage,
  FilePreviewVideo,
  FileReferenceView,
} from "../../bridge/contracts.ts";
import {
  Markdown,
  type MarkdownWebLink,
} from "../../components/ai/Markdown.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { Button } from "../../components/ui/button.tsx";
import { Dialog } from "../../components/ui/dialog.tsx";
import { Tabs } from "../../components/ui/tabs.tsx";
import { useI18n } from "../../i18n/context.ts";
import { ImageLightboxPopup } from "../../components/ImageLightboxPopup.tsx";
import { HighlightedSource } from "./HighlightedSource.tsx";
import type { FilePreviewMode } from "./useTaskPanelViewStates.ts";
export type FilePreviewViewState = {
  selected: FileReferenceView;
  phase: "loading" | "settled";
  preview: FilePreview | null;
};
function PreviewedVideo({ video }: { video: FilePreviewVideo }) {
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
      aria-label={t("video_preview.label")}
      controls
      playsInline
      preload="metadata"
      controlsList="nodownload noremoteplayback"
      disablePictureInPicture
      onError={() => setFailed(true)}
    />
  ) : (
    <p role="status">{t("video_preview.failed")}</p>
  );
}
export function FilePreviewView({
  state,
  file = null,
  expandedFrom = null,
  onDismissExpanded,
  mode,
  scrollTop,
  onModeChange,
  onScrollTopChange,
  onRetry,
  webLink,
}: {
  state: FilePreviewViewState;
  file?: MenuFile | null;
  expandedFrom?: HTMLButtonElement | null;
  onDismissExpanded?: () => void;
  mode: FilePreviewMode;
  scrollTop: number;
  onModeChange: (mode: FilePreviewMode) => void;
  onScrollTopChange: (scrollTop: number) => void;
  onRetry: () => void;
  webLink: MarkdownWebLink;
}) {
  const { t } = useI18n();
  const root = useRef<HTMLDivElement | null>(null);
  const markdown = /\.(?:md|markdown)$/i.test(state.selected.displayPath);
  const ready = state.phase === "settled" && state.preview?.state === "ready";
  const status = state.phase === "loading" ? "loading" : state.preview?.state;
  const failureMessage = state.preview?.reason
    ? (`file_preview.state.${state.preview.reason}` as const)
    : status && status !== "loading" && status !== "ready"
      ? (`file_preview.state.${status}` as const)
      : "file_preview.state.error";
  const image = ready ? state.preview?.image : undefined;
  const [decoded, setDecoded] = useState<FilePreviewImage | null>(null);
  const [expanded, setExpanded] = useState<FilePreviewImage | null>(null);
  const returnTo = useRef<HTMLButtonElement | null>(null);
  useLayoutEffect(() => {
    if (expandedFrom) returnTo.current = expandedFrom;
  }, [expandedFrom]);
  const imageFile = file &&
    image && {
      ...file,
      copyImage: previewImageCopy(image, decoded === image),
    };
  const trigger = useFileMenuTrigger(imageFile ?? null);
  const displayPath = state.selected.displayPath;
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
      aria-busy={state.phase === "loading"}
    >
      {markdown && ready && !state.preview?.image && !state.preview?.video && (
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
          <div className="task-panel-resource-state">
            <span>
              <Icon name="loading" />
              {t("file_preview.loading")}
            </span>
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
            {image ? (
              <div className="task-panel-preview-image">
                <button
                  type="button"
                  aria-haspopup="dialog"
                  aria-expanded={Boolean(expandedFrom || expanded === image)}
                  onClick={(event) => {
                    if (decoded !== image || !image.valid() || !image.current())
                      return;
                    returnTo.current = event.currentTarget;
                    setExpanded(image);
                  }}
                  className="task-panel-preview-image-open focus-ring"
                  aria-label={t("file_preview.enlarge_image", {
                    name: displayPath,
                  })}
                  aria-disabled={decoded !== image || undefined}
                  {...trigger}
                >
                  <PreviewImageView
                    image={image}
                    alt={displayPath}
                    onReady={() => setDecoded(image)}
                    onFailure={() => {
                      setDecoded(null);
                      setExpanded(null);
                      onDismissExpanded?.();
                      state.preview?.release?.();
                    }}
                  />
                </button>
              </div>
            ) : state.preview.video ? (
              <PreviewedVideo
                key={state.preview.video.src}
                video={state.preview.video}
              />
            ) : markdown ? (
              <>
                <Tabs.Panel
                  value="preview"
                  className="task-panel-preview-document"
                  onScroll={(event) =>
                    onScrollTopChange(event.currentTarget.scrollTop)
                  }
                >
                  <Markdown textResourcesOnly webLink={webLink}>
                    {state.preview.content}
                  </Markdown>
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
        ) : (
          <div className="task-panel-resource-state">
            <div>
              <p>{t(failureMessage)}</p>
              {(status === "changing" || status === "error") && (
                <Button
                  type="button"
                  variant="secondary"
                  size="sm"
                  onClick={onRetry}
                >
                  {t("file_preview.retry")}
                </Button>
              )}
            </div>
          </div>
        )}
      </div>
      {(image || expandedFrom) && (
        <Dialog.Root
          open={Boolean(expandedFrom || (image && expanded === image))}
          onOpenChange={(open) => {
            if (!open) {
              setExpanded(null);
              onDismissExpanded?.();
            }
          }}
        >
          <ImageLightboxPopup
            name={displayPath.split("/").at(-1) || displayPath}
            image={image}
            finalFocus={returnTo}
            fileActions={imageFile && <ImageFileActions file={imageFile} />}
          >
            <p className="media-lightbox-state" aria-live="polite">
              {t(
                status === "loading"
                  ? "file_preview.loading"
                  : status === "ready"
                    ? "file_preview.state.unsupported"
                    : failureMessage,
              )}
            </p>
          </ImageLightboxPopup>
        </Dialog.Root>
      )}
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
      disabled={state.phase === "loading"}
      onClick={onRefresh}
    >
      <Icon name="refresh" />
    </button>
  );
}
