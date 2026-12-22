import type { ConversationContext } from "../../contracts/contracts.ts";
import { Tooltip } from "../../components/ui/tooltip.tsx";
import { useI18n } from "../../i18n/context.ts";
import { formatPercent, formatTokens } from "../../i18n/formatters.ts";

/**
 * How much of the model's window the Task's conversation takes up. Nothing
 * shows without a reading that still holds. The ring opens nothing: it is a
 * picture that hovering or focusing puts into numbers.
 */
export function ContextUsage({ context }: { context: ConversationContext }) {
  const { t, locale } = useI18n();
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
    <Tooltip.Root>
      <Tooltip.Trigger
        closeOnClick={false}
        className="context-usage focus-ring"
        render={
          <span
            role="img"
            tabIndex={0}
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
  );
}
