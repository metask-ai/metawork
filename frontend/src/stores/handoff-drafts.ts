import type {
  HandoffCreate,
  InboxMessage,
  ModelRef,
} from "../contracts/contracts.ts";
import type {
  WireHandoffRecord,
  WireOriginalMessage,
} from "../contracts/drafts.ts";

/**
 * An inbox handoff that has not created its Task yet. Product Control keeps
 * the record (src/product/drafts.zig); its text and the quoted message are
 * the handoff's New task slot. `pendingWorkspace` is set while a creation
 * was sent and its outcome is not known.
 */
export type HandoffDraft = HandoffCreate & {
  title?: string;
  aliases: string[];
  model: ModelRef | null;
  pendingWorkspace: string | null;
};
export function handoffDraftKey(id: string) {
  return "handoff." + id;
}

export function newHandoffDraft(
  operationId: string,
  source: HandoffCreate["source"],
  storeId: string,
  title: string,
  message?: InboxMessage,
): { draft: HandoffDraft; originalMessage?: WireOriginalMessage } {
  return {
    draft: {
      source,
      storeId,
      title,
      operationId,
      aliases: [...new Set([source.referenced, source.canonical])],
      model: null,
      pendingWorkspace: null,
    },
    originalMessage: message
      ? { text: inboxMessageText(message, source.canonical), included: false }
      : undefined,
  };
}

/** The record the Host keeps; the binding is the connection's, not stored. */
export function handoffRecord(draft: HandoffDraft): WireHandoffRecord {
  return {
    source: {
      account: draft.source.account,
      referenced: draft.source.referenced,
      canonical: draft.source.canonical,
    },
    title: draft.title ?? null,
    aliases: draft.aliases,
    model: draft.model,
    pendingWorkspace: draft.pendingWorkspace,
  };
}

/** A kept record, for the history store whose identity is `storeId`. */
export function restoredHandoffDraft(
  operationId: string,
  storeId: string,
  record: WireHandoffRecord,
): HandoffDraft {
  return {
    source: { binding: "", ...record.source },
    storeId,
    operationId,
    ...(record.title === null ? {} : { title: record.title }),
    aliases: record.aliases,
    model: record.model,
    pendingWorkspace: record.pendingWorkspace,
  };
}

export function matchingDrafts(
  drafts: HandoffDraft[],
  account: string,
  store: string,
  ...ids: string[]
) {
  return drafts.filter(
    (d) =>
      d.source.account === account &&
      d.storeId === store &&
      ids.some((id) => d.aliases.includes(id)),
  );
}

/**
 * What a handoff quotes of its message: a line of who wrote it, when and for
 * which task, then the text.
 */
export function inboxMessageText(message: InboxMessage, taskId: string) {
  const clean = (s: string) =>
    s.replace(/[\r\n\v\f\u001c-\u001e\u0085\u2028\u2029]+/g, " ");
  const sender = clean(message.fromName || message.fromPeerId || "");
  const date = new Date(Number(message.sentAtMs));
  const header = [
    sender,
    message.fromAgent && "Agent " + clean(message.fromAgent),
    Number.isFinite(date.getTime()) && date.toISOString(),
    "#" + clean(taskId),
  ]
    .filter(Boolean)
    .join(" · ");
  return [
    header,
    ...message.text.split(/\r\n|[\r\n\v\f\u001c-\u001e\u0085\u2028\u2029]/),
  ].join("\n");
}

/**
 * The message alone, for the two lines of the draft's card: beside the
 * handoff's task, its first line would fill them.
 */
export function inboxMessageBody(text: string) {
  const body = text.slice(text.indexOf("\n") + 1);
  return body.trim() ? body : text;
}
