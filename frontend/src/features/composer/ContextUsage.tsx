import { useState } from "react";
import { Button } from "../../components/ui/button.tsx";
import { Popover } from "../../components/ui/popover.tsx";
import { Tooltip } from "../../components/ui/tooltip.tsx";
import type { ConversationContext } from "../../contracts/contracts.ts";
import { useI18n } from "../../i18n/context.ts";
import { formatPercent, formatTokens } from "../../i18n/formatters.ts";
import type { SlashCommandState } from "./slash.ts";

/**
 * How much of the model's window the Task's conversation takes up. Nothing
 * shows without a reading that still holds. Hovering or focusing the ring
 * puts it into numbers; it opens a panel with them and the compaction, which
 * is the same action as `/compact` and held back for the same reasons.
 */
export function ContextUsage({
  context,
  compact,
  onCompact,
}: {
  context: ConversationContext;
  compact: Pick<SlashCommandState, "enabled" | "disabledReason">;
  onCompact: () => void;
}) {
  const { t, locale } = useI18n();
  const [open, setOpen] = useState(false);
  const { usage, pressure } = context;
  if (!usage) return null;
  const share = Number(usage.usedTokens) / Number(usage.windowTokens);
  const summary = t("conversation.context_usage_summary", {
    percent: formatPercent(locale, share),
    used: formatTokens(usage.usedTokens),
    total: formatTokens(usage.windowTokens),
  });
  const name = t(
    pressure ? "inspector.context_warning" : "conversation.context_usage",
  );
  return (
    <Popover.Root open={open} onOpenChange={setOpen}>
      <Tooltip.Root disabled={open}>
        <Tooltip.Trigger
          render={
            <Popover.Trigger
              className="context-usage focus-ring"
              aria-label={`${name} ${summary}`}
              data-pressure={pressure?.severity}
            />
          }
        >
          <svg viewBox="0 0 16 16" aria-hidden="true">
            <circle cx="8" cy="8" r="6.5" />
            <circle
              cx="8"
              cy="8"
              r="6.5"
              pathLength="100"
              strokeDasharray={`${Math.min(share, 1) * 100} 100`}
            />
          </svg>
        </Tooltip.Trigger>
        <Tooltip.Portal>
          <Tooltip.Positioner side="top">
            <Tooltip.Popup>{summary}</Tooltip.Popup>
          </Tooltip.Positioner>
        </Tooltip.Portal>
      </Tooltip.Root>
      <Popover.Portal>
        <Popover.Positioner side="top" align="end">
          <Popover.Popup className="context-usage-panel">
            <Popover.Title>{name}</Popover.Title>
            <Popover.Description>{summary}</Popover.Description>
            <Button
              type="button"
              size="sm"
              variant="secondary"
              disabled={!compact.enabled}
              onClick={() => {
                setOpen(false);
                onCompact();
              }}
            >
              {t("slash.command.compact")}
            </Button>
            {compact.disabledReason && (
              <p className="context-usage-reason">
                {t(`slash.disabled_${compact.disabledReason}`)}
              </p>
            )}
          </Popover.Popup>
        </Popover.Positioner>
      </Popover.Portal>
    </Popover.Root>
  );
}
