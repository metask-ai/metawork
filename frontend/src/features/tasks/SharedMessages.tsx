import type { ComponentProps } from "react";
import type {
  SharedMessage,
  SharedMessagePart,
} from "../../contracts/contracts.ts";
import { useI18n, type MessageId } from "../../i18n/context.ts";
import { ReplyMarkdown } from "./ReplyMarkdown.tsx";

/**
 * What another application wrote into the conversation this Task shares. It
 * is not a Run of the Task: it is read, never kept, and can only be copied.
 */
export function SharedMessages({
  label,
  heading = label,
  note,
  messages,
  webLink,
}: {
  /** Names the part for assistive technology. */
  label: MessageId;
  heading?: MessageId;
  /** Said above the messages, or instead of them. */
  note?: MessageId;
  messages: readonly SharedMessage[];
  webLink?: ComponentProps<typeof ReplyMarkdown>["webLink"];
}) {
  const { t } = useI18n();
  const results = new Map<
    string,
    SharedMessagePart & { kind: "tool_result" }
  >();
  for (const { parts } of messages)
    for (const part of parts)
      if (part.kind === "tool_result") results.set(part.id, part);
  return (
    <section className="shared-messages" aria-label={t(label)}>
      <h3>{t(heading)}</h3>
      {note && <p className="projection-note">{t(note)}</p>}
      {messages.map((message) => {
        const parts = message.parts.filter(
          (part) => part.kind !== "tool_result",
        );
        if (parts.length === 0 && !message.truncated) return null;
        return (
          <div
            key={message.index}
            className="shared-message"
            data-role={message.role}
          >
            {parts.map((part, index) => {
              switch (part.kind) {
                case "text":
                  return message.role === "assistant" ? (
                    <ReplyMarkdown
                      key={index}
                      className="assistant-output-part agent-response"
                      interactive
                      webLink={webLink}
                    >
                      {part.text}
                    </ReplyMarkdown>
                  ) : (
                    <p key={index} className="shared-message-text">
                      {part.text}
                    </p>
                  );
                case "tool_use": {
                  const result = results.get(part.id);
                  return (
                    <details key={index} className="shared-message-tool">
                      <summary>
                        {part.name} <code>{part.input}</code>
                      </summary>
                      {result?.content && <pre>{result.content}</pre>}
                    </details>
                  );
                }
                case "image":
                  return <p key={index}>{t("shared.messages.image")}</p>;
                default:
                  return <p key={index}>{t("shared.messages.unknown")}</p>;
              }
            })}
            {message.truncated && (
              <p className="projection-note">
                {t("shared.messages.truncated")}
              </p>
            )}
          </div>
        );
      })}
    </section>
  );
}
