import { Button } from "../../components/ui/button.tsx";
import { CopyButton } from "../../components/ui/CopyButton.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { Tooltip } from "../../components/ui/tooltip.tsx";
import { useI18n } from "../../i18n/context.ts";
import type { RunTimestamp } from "./run-presentation.ts";

export function MessageInfoBar({
  role,
  time,
  model,
  note,
  latest = false,
  onCopy,
  onEdit,
  editDisabled = false,
}: {
  role: "user" | "assistant";
  time?: RunTimestamp | null;
  model?: string;
  /** A short fact about how the message was sent, beside its time. */
  note?: string;
  latest?: boolean;
  onCopy?: () => void | Promise<unknown>;
  /** Opens this message for editing, which reruns the conversation from it. */
  onEdit?: () => void;
  /** It can be edited, but not now. */
  editDisabled?: boolean;
}) {
  const { t } = useI18n();
  const editLabel = t("input.edit");
  const copy = (
    <>
      {onCopy && (
        <CopyButton
          className="message-info-copy"
          copyLabel={t(role === "user" ? "copy.input" : "copy.response")}
          copiedLabel={t("copy.copied")}
          failedLabel={t("copy.failed")}
          onCopy={onCopy}
        />
      )}
      {onEdit && (
        <Tooltip.Root>
          <Tooltip.Trigger
            render={
              <Button
                type="button"
                variant="ghost"
                size="icon"
                className="message-info-edit"
                aria-label={editLabel}
                disabled={editDisabled}
                onClick={onEdit}
              />
            }
          >
            <Icon name="edit" />
          </Tooltip.Trigger>
          <Tooltip.Portal>
            <Tooltip.Positioner side="top">
              <Tooltip.Popup>{editLabel}</Tooltip.Popup>
            </Tooltip.Positioner>
          </Tooltip.Portal>
        </Tooltip.Root>
      )}
    </>
  );
  const metadata =
    time || model || note ? (
      <span
        className="message-info-metadata"
        tabIndex={time || onCopy || onEdit ? undefined : 0}
      >
        {time && (
          <Tooltip.Root>
            <Tooltip.Trigger
              render={
                <time
                  dateTime={time.dateTime}
                  aria-label={time.absolute}
                  tabIndex={0}
                />
              }
            >
              {time.relative}
            </Tooltip.Trigger>
            <Tooltip.Portal>
              <Tooltip.Positioner side="top">
                <Tooltip.Popup>{time.absolute}</Tooltip.Popup>
              </Tooltip.Positioner>
            </Tooltip.Portal>
          </Tooltip.Root>
        )}
        {time && note && <span aria-hidden="true">·</span>}
        {note && <span className="message-info-note">{note}</span>}
        {(time || note) && model && <span aria-hidden="true">·</span>}
        {model && (
          <span className="message-info-model" dir="auto">
            {model}
          </span>
        )}
      </span>
    ) : null;
  return (
    <div className="message-info-bar" data-role={role} data-latest={latest}>
      {role === "user" ? metadata : copy}
      {role === "user" ? copy : metadata}
    </div>
  );
}
