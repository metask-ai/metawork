import { useEffect, useState, type RefObject } from "react";
import type { FilePreview, FileTarget } from "../../contracts/contracts.ts";
import { previewNotInline, type FilePreviewLoader } from "./reply-files.ts";

/** One read of a video or audio file: the file, where it is, and the content. */
export function playbackId(item: {
  target: FileTarget;
  displayPath: string;
  contentVersion?: string | null;
}): string {
  return JSON.stringify([
    item.target,
    item.displayPath,
    item.contentVersion ?? null,
  ]);
}

export function useVisible(
  root: RefObject<HTMLElement | null>,
  margin: string,
) {
  const [visible, setVisible] = useState(
    typeof IntersectionObserver === "undefined",
  );
  useEffect(() => {
    if (!root.current || typeof IntersectionObserver === "undefined") return;
    const observer = new IntersectionObserver(
      (entries) => setVisible(entries.some((entry) => entry.isIntersecting)),
      { rootMargin: margin },
    );
    observer.observe(root.current);
    return () => observer.disconnect();
  }, [root, margin]);
  return visible;
}

/**
 * One lease on what a file plays from: held while `load` is given for this
 * `identity`, and returned with it. A video's cover and its player share it; a
 * thumbnail drops its own as soon as its small first frame is available.
 */
export function usePlaybackSource(
  kind: "video" | "audio",
  identity: string,
  load: FilePreviewLoader | undefined,
  interactive = false,
) {
  const [answer, setAnswer] = useState<{
    id: string;
    preview?: FilePreview;
    asCard?: boolean;
    fail?: () => void;
  } | null>(null);
  const result = load && answer?.id === identity ? answer : null;
  const preview = result?.preview;
  useEffect(() => {
    setAnswer(null);
    if (!load) return;
    const controller = new AbortController();
    const { signal } = controller;
    let release: (() => void) | undefined;
    let unsubscribe: (() => void) | undefined;
    function dispose() {
      unsubscribe?.();
      unsubscribe = undefined;
      release?.();
      release = undefined;
    }
    const reject = () => {
      dispose();
      if (!signal.aborted) setAnswer({ id: identity });
    };
    const [target] = JSON.parse(identity) as [FileTarget];
    async function read(from: FilePreviewLoader) {
      // Asked to play audio, what else held a file lets it go: there is room
      // in a moment.
      const patience = kind === "audio" && interactive ? 10 : 0;
      for (let left = patience; ; left--) {
        const value = await from(target, {
          signal,
          priority: interactive ? "interactive" : "prefetch",
        });
        if (value.reason !== "capacity" || !left || signal.aborted)
          return value;
        await new Promise((resolve) => window.setTimeout(resolve, 200));
      }
    }
    void read(load).then((value) => {
      if (signal.aborted) return value.release?.();
      const media = value[kind];
      if (!media?.valid()) {
        value.release?.();
        setAnswer({
          id: identity,
          preview: value,
          asCard: previewNotInline(value),
        });
        return;
      }
      release = value.release;
      unsubscribe = media.subscribe(reject);
      setAnswer({ id: identity, preview: value, fail: reject });
    }, reject);
    return () => {
      controller.abort();
      dispose();
    };
    // Opening the viewer should not restart an existing cover request.
  }, [kind, identity, load]);

  const held = preview?.[kind];
  const media = held?.valid() ? held : undefined;
  return {
    media,
    asCard: !!result?.asCard,
    failed: !!result && !media,
    /** It was not read because the window holds all it may at once. */
    crowded: preview?.reason === "capacity",
    fail: result?.fail,
  };
}
