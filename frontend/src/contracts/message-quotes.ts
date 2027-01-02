import { arrayValue, enumValue, fail, object } from "./wire-codec.ts";

export const messageQuoteSources = [
  "assistant",
  "user",
  "inbox",
  "brief",
] as const;

/**
 * A passage a message quotes: whose words it holds, and the words as plain
 * text. It is what the user's words refer to, never part of them.
 */
export type MessageQuote = {
  source: (typeof messageQuoteSources)[number];
  text: string;
};

/** What one message may quote, as the Host accepts it. */
export const maxMessageQuotes = 8;

export function decodeMessageQuotes(
  value: unknown,
  path: string,
): MessageQuote[] {
  return arrayValue(value, path, (entry, at) => {
    const item = object(entry, at, ["source", "text"]);
    if (typeof item.text !== "string" || !item.text.trim())
      fail(`${at}.text`, "expected the quoted text");
    return {
      source: enumValue(item.source, `${at}.source`, messageQuoteSources),
      text: item.text,
    };
  });
}

/**
 * The `quotes` of a message in a projection: the key is there only when the
 * message quotes something.
 */
export function optionalMessageQuotes(
  item: object,
  path: string,
): { key: ["quotes"] | []; field: { quotes?: MessageQuote[] } } {
  if (!Object.hasOwn(item, "quotes")) return { key: [], field: {} };
  const quotes = decodeMessageQuotes(
    (item as { quotes: unknown }).quotes,
    `${path}.quotes`,
  );
  if (quotes.length === 0) fail(`${path}.quotes`, "expected a quote");
  return { key: ["quotes"], field: { quotes } };
}
