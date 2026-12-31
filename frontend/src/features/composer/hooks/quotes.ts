import { useRef, useState, type RefObject } from "react";

import type { MessageQuote } from "../../../contracts/message-quotes.ts";
import { composerDraftText, draftWithQuotes } from "../slash.ts";
import type { ComposerDrafts } from "./drafts.ts";

/** What came of adding quotes, said once by the input. */
export type QuoteNotice = {
  kind: "added" | "too_many" | "too_long";
  /** Tells one answer from the next with the same words. */
  serial: number;
};

/**
 * Quotes from the conversation in the shown Task's draft. They are added all
 * or none, and the input takes the focus.
 */
export function useComposerQuotes({
  drafts,
  textarea,
}: {
  drafts: ComposerDrafts;
  textarea: RefObject<HTMLTextAreaElement | null>;
}) {
  const { composerDraft, composerDraftRef, composerDraftScope } = drafts;
  const serial = useRef(0);
  const [notice, setNotice] = useState<
    (QuoteNotice & { scope: string; text: string; count: number }) | null
  >(null);
  function add(quotes: readonly MessageQuote[]) {
    const draft = composerDraftRef.current;
    const result = draftWithQuotes(draft, quotes);
    if ("draft" in result) {
      composerDraftRef.current = result.draft;
      drafts.updateComposerDraft(result.draft);
    }
    const shown = "draft" in result ? result.draft : draft;
    setNotice({
      kind: "draft" in result ? "added" : result.refused,
      serial: ++serial.current,
      scope: composerDraftScope,
      text: composerDraftText(shown),
      count: shown.quotes.length,
    });
    // After the menu that asked has let go of the focus.
    window.requestAnimationFrame(() =>
      textarea.current?.focus({ preventScroll: true }),
    );
  }
  // The answer is about the draft as it was; an edit moves on from it.
  const current =
    notice &&
    notice.scope === composerDraftScope &&
    notice.count === composerDraft.quotes.length &&
    notice.text === composerDraftText(composerDraft)
      ? notice
      : null;
  return {
    add,
    notice: current && { kind: current.kind, serial: current.serial },
  };
}
