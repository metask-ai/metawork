import type { FileTarget } from "../../contracts/contracts.ts";
import { useI18n } from "../../i18n/context.ts";
import { FileCard, fileName } from "./FileCard.tsx";
import {
  descriptionDetail,
  menuFile,
  type FileDescriber,
} from "./reply-files.ts";
import { useFileDescription } from "./useFileDescription.ts";

/**
 * A file that was to be shown in place and cannot be. It is a card like any
 * other, whose size is asked for here, and never something to preview. An
 * image the Host would not show says why.
 */
export function DescribedFileCard({
  target,
  displayPath,
  openable,
  describe,
  reason,
}: {
  target: FileTarget;
  displayPath: string;
  openable?: boolean;
  describe?: FileDescriber;
  reason?: "image_limit" | "animated_image";
}) {
  const i18n = useI18n();
  const value = useFileDescription(target, describe);
  return (
    <FileCard
      name={fileName(displayPath)}
      detail={[
        ...descriptionDetail(i18n, value),
        ...(reason ? [i18n.t(`file_preview.state.${reason}`)] : []),
      ]}
      menu={menuFile(target, displayPath, {
        openable,
        available: value === null || value.state === "ready",
      })}
    />
  );
}
