import { useI18n } from "../../i18n/context.ts";
import {
  mediaCallFailure,
  type MediaKind,
  type MediaStatus,
} from "./media-calls.ts";

/**
 * The tile of a generation with no file to show: while it works, a quiet
 * placeholder that says it is generating, with no progress or time; once
 * it failed or stopped, why; once its turn ended without it, whether it
 * still comes.
 */
export function MediaStatusTile({
  kind,
  call,
}: {
  kind: MediaKind;
  call: MediaStatus;
}) {
  const { t } = useI18n();
  if (
    call.state === "making" ||
    call.state === "lost" ||
    call.state === "waitingForWorkspace" ||
    call.state === "savedWaitingForWorkspace"
  )
    return (
      <div className="reply-media-status" data-state={call.state}>
        {t(`media.${call.state}`)}
      </div>
    );
  if (call.state === "generating" || call.state === "saved")
    return (
      <div
        className="reply-media-status"
        data-state="generating"
        aria-busy="true"
      >
        <span className="sr-only">{t(`media.generating_${kind}`)}</span>
        <span aria-hidden="true">{t("media.generating")}</span>
      </div>
    );
  const reason = mediaCallFailure(call, kind);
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
