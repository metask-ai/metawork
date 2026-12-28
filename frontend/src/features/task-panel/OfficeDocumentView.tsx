import { useLayoutEffect, useRef, useState, useSyncExternalStore } from "react";
import type { MenuFile } from "../../components/FileMenu.tsx";
import { Button } from "../../components/ui/button.tsx";
import { useEventCallback } from "../../components/ui/useEventCallback.ts";
import type { FilePreviewDocument } from "../../contracts/contracts.ts";
import { useI18n, type MessageId } from "../../i18n/context.ts";
import {
  openOfficeDocument,
  type OfficeFailure,
  type OfficeNotice,
  type OfficePosition,
} from "./office-document.ts";
import { UnshownFile } from "./UnshownFile.tsx";

const failureMessages = {
  encrypted: "file_preview.document.encrypted",
  too_large: "file_preview.state.document_limit",
  damaged: "file_preview.document.damaged",
} as const satisfies Record<OfficeFailure, MessageId>;

const noticeMessages = {
  formulas: "file_preview.document.formulas",
  cell_pictures: "file_preview.document.cell_pictures",
  pictures: "file_preview.document.pictures",
  equations: "file_preview.document.equations",
  damaged_part: "file_preview.document.damaged_part",
} as const satisfies Record<OfficeNotice, MessageId>;

/**
 * An Office document, drawn from the bytes the Host handed over. What is
 * missing from it is said in the row above it. The caller gives each content
 * a key of its own: `position` carries the place from one to the next, and
 * from this mount to the next one of the tab.
 */
export function OfficeDocumentView({
  document: content,
  displayPath,
  file,
  position,
  onOpenLink,
  onRetry,
}: {
  document: FilePreviewDocument;
  displayPath: string;
  file: MenuFile | null;
  position: { current: OfficePosition | null };
  /** Opens a web address of the document; false when it could not. */
  onOpenLink: (address: string) => Promise<boolean>;
  onRetry: () => void;
}) {
  const { t } = useI18n();
  const host = useRef<HTMLDivElement>(null);
  const valid = useSyncExternalStore(
    content.subscribe,
    content.valid,
    content.valid,
  );
  const [shown, setShown] = useState(false);
  const [failure, setFailure] = useState<OfficeFailure | null>(null);
  const [notices, setNotices] = useState<readonly OfficeNotice[]>([]);
  const [linkFailed, setLinkFailed] = useState(false);
  const damagedPart = t("file_preview.document.damaged_part");
  const words = useRef({ damagedPart });
  words.current = { damagedPart };
  const openLink = useEventCallback((address: string) => {
    setLinkFailed(false);
    onOpenLink(address).then(
      (opened) => setLinkFailed(!opened),
      () => setLinkFailed(true),
    );
  });

  // Ended while it is still in the page: out of it, nothing is scrolled.
  useLayoutEffect(() => {
    const element = host.current;
    const { bytes, format } = content;
    if (!element || !bytes || !valid) return;
    const opened = openOfficeDocument(
      element,
      { format, bytes },
      position.current,
      words.current,
      {
        onShown: () => setShown(true),
        onNotices: setNotices,
        onFailure: setFailure,
        onWebLink: openLink,
      },
    );
    return () => {
      position.current = opened.close() ?? position.current;
    };
  }, [content, valid, position, openLink]);

  if (!valid)
    return (
      <div className="task-panel-resource-state">
        <div>
          <p>{t("file_preview.state.error")}</p>
          <Button type="button" variant="secondary" size="sm" onClick={onRetry}>
            {t("file_preview.retry")}
          </Button>
        </div>
      </div>
    );
  if (failure)
    return file ? (
      <UnshownFile file={file} reason={failureMessages[failure]} />
    ) : (
      <div className="task-panel-resource-state">
        <p>{t(failureMessages[failure])}</p>
      </div>
    );
  return (
    <>
      {(notices.length > 0 || linkFailed) && (
        <div className="task-panel-resource-flags">
          {notices.map((notice) => (
            <span key={notice}>{t(noticeMessages[notice])}</span>
          ))}
          {linkFailed && <span role="alert">{t("link.open_failed")}</span>}
        </div>
      )}
      {!shown && <span className="sr-only">{t("file_preview.loading")}</span>}
      {/* The text over the drawn pages comes and goes with scrolling: it is
          there to be read and selected, not announced. */}
      <div
        ref={host}
        className="task-panel-office-document"
        role="region"
        aria-label={displayPath}
        aria-busy={!shown}
        aria-live="off"
      />
    </>
  );
}
