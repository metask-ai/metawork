import { useI18n } from "../../i18n/context.ts";
import {
  mediaCallFailure,
  type MediaCall,
  type MediaKind,
} from "./media-calls.ts";

/**
 * The tile of a generation with no file to show: while it works, a quiet
 * placeholder that says it is generating, with no progress or time; once
 * it failed or stopped, why.
 */
export function MediaStatusTile({
  kind,
  call,
}: {
  kind: MediaKind;
  call: MediaCall;
}) {
  const { t } = useI18n();
  if (call.state === "generating" || call.state === "saved")
    return (
      <div
        className="reply-media-status"
        data-state="generating"
        aria-busy="true"
      >
        <span className="sr-only">
          {t(
            kind === "image"
              ? "media.generating_image"
              : "media.generating_video",
          )}
        </span>
        <span aria-hidden="true">{t("media.generating")}</span>
      </div>
    );
  const reason = mediaCallFailure(call);
  return (
    <div className="reply-media-status" data-state={call.state}>
      {reason === "media.failed" || reason === "media.stopped" ? (
        <strong>{t(reason)}</strong>
      ) : (
        <>
          <strong>{t("media.failed")}</strong>
          <span>{t(reason)}</span>
        </>
      )}
    </div>
  );
}
