import { useLayoutEffect, useRef, useState, type Ref } from "react";

import type { MessageQuote } from "../contracts/message-quotes.ts";
import { useI18n, type MessageId } from "../i18n/context.ts";
import { Button } from "./ui/button.tsx";
import { Icon } from "./ui/Icon.tsx";

function sourceMessage(quote: MessageQuote): MessageId {
  return `quote.from.${quote.source}`;
}

/** What a quote card holds, read out as a quote and whose words it is. */
function QuoteLabel({ quote }: { quote: MessageQuote }) {
  const { t } = useI18n();
  return (
    <span className="sr-only">
      {t("quote.label", { source: t(sourceMessage(quote)) })}
    </span>
  );
}

/** A quote in an unsent message, among its attachments and shaped as one. */
export function DraftQuoteCard({
  quote,
  disabled = false,
  removeRef,
  onRemove,
}: {
  quote: MessageQuote;
  disabled?: boolean;
  removeRef?: Ref<HTMLButtonElement>;
  onRemove?: () => void;
}) {
  const { t } = useI18n();
  return (
    <div className="composer-attachment composer-quote" role="listitem">
      <span className="composer-attachment-kind" aria-hidden="true">
        <Icon name="quote" />
      </span>
      <div className="composer-attachment-copy">
        <QuoteLabel quote={quote} />
        <span className="quote-card-text" dir="auto">
          {quote.text}
        </span>
        <small aria-hidden="true">{t(sourceMessage(quote))}</small>
      </div>
      {onRemove && (
        <Button
          type="button"
          variant="ghost"
          size="icon"
          ref={removeRef}
          className="composer-attachment-remove"
          aria-label={t("quote.remove")}
          title={t("quote.remove")}
          disabled={disabled}
          onClick={onRemove}
        >
          <Icon name="close" />
        </Button>
      )}
    </div>
  );
}

function SentQuoteCard({ quote }: { quote: MessageQuote }) {
  const { t } = useI18n();
  const text = useRef<HTMLDivElement>(null);
  const [expanded, setExpanded] = useState(false);
  const [cut, setCut] = useState(false);
  // Only a quote its two lines cannot show offers to open.
  useLayoutEffect(() => {
    const element = text.current;
    if (!element || expanded) return;
    const measure = () => setCut(element.scrollHeight > element.clientHeight);
    measure();
    if (typeof ResizeObserver === "undefined") return;
    const observer = new ResizeObserver(measure);
    observer.observe(element);
    return () => observer.disconnect();
  }, [expanded, quote.text]);
  return (
    <div
      className="message-quote"
      role="listitem"
      data-expanded={expanded || undefined}
    >
      <Icon name="quote" />
      <div className="message-quote-copy">
        <QuoteLabel quote={quote} />
        <div
          ref={text}
          className="quote-card-text"
          dir="auto"
          tabIndex={expanded ? 0 : undefined}
          data-quote-source={quote.source}
          data-quote-card=""
          data-quote-verbatim=""
        >
          {quote.text}
        </div>
        <div className="message-quote-foot">
          <small aria-hidden="true">{t(sourceMessage(quote))}</small>
          {(cut || expanded) && (
            <button
              type="button"
              className="message-quote-toggle focus-ring"
              aria-expanded={expanded}
              onClick={() => setExpanded(!expanded)}
            >
              {t(expanded ? "quote.collapse" : "quote.expand")}
              <Icon name="chevron" />
            </button>
          )}
        </div>
      </div>
    </div>
  );
}

/** What a sent message quotes, above its words. */
export function MessageQuotes({
  quotes,
}: {
  quotes: readonly MessageQuote[] | undefined;
}) {
  const { t } = useI18n();
  if (!quotes?.length) return null;
  return (
    <div className="message-quotes" role="list" aria-label={t("quote.list")}>
      {quotes.map((quote, index) => (
        <SentQuoteCard key={index} quote={quote} />
      ))}
    </div>
  );
}
