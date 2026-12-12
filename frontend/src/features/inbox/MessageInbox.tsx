import {
  type ReactNode,
  type RefObject,
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from "react";

import type { BridgeClient } from "../../services/client.ts";
import type {
  InboxConversation,
  InboxFileView,
  InboxMember,
  InboxMessage,
  InboxProjectView,
  InboxTaskDetail,
  InboxTaskView,
  InboxView,
} from "../../contracts/contracts.ts";
import { Composer } from "../../components/ai/index.ts";
import { Badge } from "../../components/ui/badge.tsx";
import { Button } from "../../components/ui/button.tsx";
import { DiagnosticDisclosure } from "../../components/ui/DiagnosticDisclosure.tsx";
import { Dialog } from "../../components/ui/dialog.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import {
  Textarea,
  useAutosizeTextarea,
} from "../../components/ui/textarea.tsx";
import { Tooltip } from "../../components/ui/tooltip.tsx";
import { controlFocus } from "../../components/ui/utils.ts";
import { useI18n } from "../../i18n/context.ts";
import {
  HandoffControls,
  MessageAttachment,
  type AttachmentSummary,
} from "./InboxHandoff.tsx";
import { inboxDiagnosticText } from "./inbox-diagnostics.ts";

export type InboxClient = Pick<
  BridgeClient,
  | "retryInbox"
  | "markInboxRead"
  | "loadEarlierInbox"
  | "readInboxConversation"
  | "readInboxTask"
  | "openInboxFile"
  | "sendInboxMessage"
  | "listInboxPeople"
>;

/**
 * Why a message was not sent. `failed` may have reached MetaTeam: its retry
 * sends the same request again, which MetaTeam takes at most once. A
 * refusal (`rejected`, `forbidden`, `not_found`) is kept by MetaTeam for
 * that request, so only a changed message is sent again.
 */
export type SendFailure =
  | "failed"
  | "busy"
  | "unavailable"
  | "unknown_peer"
  | "rejected"
  | "forbidden"
  | "not_found";

/** The reply being written in the open conversation. */
export type Composer = {
  key: string;
  text: string;
  sending: boolean;
  failure: SendFailure | null;
  /** The identity of the last attempt, kept while its retry may reuse it. */
  requestKey: string | null;
};

function emptyComposer(key: string): Composer {
  return { key, text: "", sending: false, failure: null, requestKey: null };
}

export function sendRetryable(failure: SendFailure) {
  return (
    failure !== "rejected" && failure !== "forbidden" && failure !== "not_found"
  );
}

/** A random UUID; also where `crypto.randomUUID` is not offered. */
function newRequestKey() {
  const bytes = crypto.getRandomValues(new Uint8Array(16));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = Array.from(bytes, (byte) =>
    byte.toString(16).padStart(2, "0"),
  ).join("");
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}

function sendFailure(state: string): SendFailure {
  switch (state) {
    case "busy":
    case "unavailable":
    case "unknown_peer":
    case "rejected":
    case "forbidden":
    case "not_found":
      return state;
    default:
      // No answer, a server error, or an answer that never came back.
      return "failed";
  }
}

/** One read's own outcome; the connection state stays the list's. */
type ConversationFailure = "forbidden" | "not_found" | "failed" | "unavailable";

type Contact = {
  key: string;
  name: string;
  peerId: string;
};

export type OpenedConversation = Contact & {
  /** From the Host's mirror, oldest first. */
  messages: readonly InboxMessage[];
  hasEarlier: boolean;
  loading: boolean;
  failure: ConversationFailure | null;
  /** The mirror revision these messages reflect; `changes` reads from it. */
  revision: string | null;
  /**
   * What arrived unread while this conversation was open: marked New until
   * the Host accepts the read receipt covering it.
   */
  fresh: ReadonlySet<string>;
  /** Sent messages shown before the sync brings them. */
  echoes: readonly InboxMessage[];
  lastSentMessageId?: string;
  /**
   * The latest row seen during this visit, in conversation order: a mark
   * never goes back when the user scrolls up.
   */
  seenUpTo: string | null;
  /** A row seen during this visit was an unread one the user received. */
  seenUnread: boolean;
};

/** Opening a shared file's download, as the Host answered. */
export type DownloadStatus =
  | "idle"
  | "opening"
  | "opened"
  | "not_downloadable"
  | "forbidden"
  | "not_found"
  | "failed";

/**
 * The linked item open in the detail dialog: a task, a shared file or a
 * project. `trail` holds the items it was reached from, for going back.
 */
export type OpenedTask = {
  taskId: string;
  status: "loading" | "ready" | "forbidden" | "not_found" | "failed";
  detail: InboxTaskDetail | null;
  trail: readonly string[];
  download: DownloadStatus;
  message?: InboxMessage;
};

/** In time order; a message seen again replaces the one shown. */
function mergeMessages(
  shown: readonly InboxMessage[],
  arrived: readonly InboxMessage[],
) {
  const byId = new Map(shown.map((message) => [message.id, message]));
  for (const message of arrived) byId.set(message.id, message);
  return [...byId.values()].sort(
    (a, b) => Number(a.sentAtMs) - Number(b.sentAtMs),
  );
}

/** Changes are taken only within what is loaded, or after it. */
function mergeChanges(
  shown: readonly InboxMessage[],
  changed: readonly InboxMessage[],
) {
  const first = shown[0];
  const kept = first
    ? changed.filter(
        (message) =>
          Number(message.sentAtMs) >= Number(first.sentAtMs) ||
          shown.some((item) => item.id === message.id),
      )
    : changed;
  return mergeMessages(shown, kept);
}

/** What arrived unread and is not one of the user's own. */
function newlyUnread(
  fresh: ReadonlySet<string>,
  shown: readonly InboxMessage[],
  arrived: readonly InboxMessage[],
) {
  const seen = new Set(shown.map((message) => message.id));
  let next: Set<string> | null = null;
  for (const message of arrived) {
    if (!message.unread || message.direction === "out") continue;
    if (seen.has(message.id) || fresh.has(message.id)) continue;
    next ??= new Set(fresh);
    next.add(message.id);
  }
  return next ?? fresh;
}

function revisionAfter(next: string, current: string | null) {
  return current === null || BigInt(next) > BigInt(current);
}

/** MetaTeam's conversation of what the user sent to themself. */
export const selfPeerId = "me";

/** Seen rows are marked read this long after they were seen. */
export const markReadDelayMs = 500;

/**
 * Whether one row counts as seen: at least half of it is in view, or it
 * fills at least half of the view, or its bottom edge is in view.
 */
export function rowSeen(row: DOMRect, view: DOMRect) {
  const top = Math.max(row.top, view.top);
  const bottom = Math.min(row.bottom, view.bottom);
  const visible = bottom - top;
  if (visible <= 0) return false;
  return (
    (row.height > 0 && visible / row.height >= 0.5) ||
    visible >= view.height / 2 ||
    (row.bottom > view.top && row.bottom <= view.bottom)
  );
}

/**
 * Reports the rows of the transcript the user can see right now, whenever
 * that may have changed: a row crossing a visibility threshold, the window
 * gaining focus or becoming visible, the app coming to the foreground, or
 * the rows themselves changing. Only while `active`.
 */
function useSeenRows(
  scroll: RefObject<HTMLDivElement | null>,
  active: boolean,
  rows: unknown,
  onSeen: (ids: readonly string[]) => void,
) {
  const report = useRef(onSeen);
  report.current = onSeen;
  useEffect(() => {
    const root = scroll.current;
    if (!root || !active) return;
    const check = () => {
      if (document.visibilityState !== "visible") return;
      const view = root.getBoundingClientRect();
      const seen: string[] = [];
      for (const row of root.querySelectorAll<HTMLElement>("[data-seen-id]"))
        if (rowSeen(row.getBoundingClientRect(), view))
          seen.push(row.dataset.seenId!);
      if (seen.length) report.current(seen);
    };
    const observer =
      typeof IntersectionObserver === "undefined"
        ? null
        : new IntersectionObserver(check, {
            root,
            threshold: [0, 0.5, 1],
          });
    for (const row of root.querySelectorAll("[data-seen-id]"))
      observer?.observe(row);
    window.addEventListener("focus", check);
    document.addEventListener("visibilitychange", check);
    root.addEventListener("scroll", check, { passive: true });
    check();
    return () => {
      observer?.disconnect();
      window.removeEventListener("focus", check);
      document.removeEventListener("visibilitychange", check);
      root.removeEventListener("scroll", check);
    };
  }, [scroll, active, rows]);
}

function conversationName(
  peerId: string,
  name: string,
  t: ReturnType<typeof useI18n>["t"],
) {
  return peerId === selfPeerId ? t("inbox.self_conversation") : name;
}

function unavailableText(reason: "invalid" | "credential" | null) {
  return reason === "credential"
    ? "inbox.message_unavailable_credential"
    : "inbox.message_unavailable_invalid";
}

function storageText(storage: "full" | "failed") {
  switch (storage) {
    case "full":
      return "inbox.storage_full";
    case "failed":
      return "inbox.storage_failed";
  }
}

function countLabel(value: string) {
  const count = Number(value);
  return count > 99 ? "99+" : String(count);
}

type PageRequest = Parameters<InboxClient["readInboxConversation"]>[2];

/**
 * The inbox page state shared by the conversation list and the reading area.
 * The Host owns the conversation list and the mirror of every message; this
 * keeps only what is on screen: the selected member, that conversation's
 * loaded messages and an open task.
 */
export function useInbox(
  client: InboxClient,
  inbox: InboxView,
  open: boolean,
  disabled: boolean,
) {
  const binding = inbox.binding;
  const [conversation, setConversation] = useState<OpenedConversation | null>(
    null,
  );
  const [task, setTask] = useState<OpenedTask | null>(null);
  const [attachmentSummaries, setAttachmentSummaries] = useState<
    ReadonlyMap<string, AttachmentSummary | null>
  >(() => new Map());
  const [failedTitles, setFailedTitles] = useState<ReadonlySet<string>>(
    () => new Set(),
  );
  const detailSequence = useRef(0);
  // The Host has one detail slot. A click on the item being read can use
  // that same response; clicking another item takes precedence.
  const readDetail = useMemo(() => {
    let pending: {
      id: string;
      result: Promise<InboxTaskDetail | null>;
    } | null = null;
    return (id: string) => {
      if (pending?.id === id) return pending.result;
      const result = client.readInboxTask(binding, id).catch(() => null);
      pending = { id, result };
      void result.then(() => {
        if (pending?.result === result) pending = null;
      });
      return result;
    };
  }, [client, binding, inbox.accountScope]);
  // One reply box per conversation: leaving one while it sends keeps it,
  // and an answer only ever lands in the attempt that asked.
  const [composers, setComposers] = useState<
    Readonly<Record<string, Composer>>
  >({});
  const composer = conversation
    ? (composers[conversation.key] ?? emptyComposer(conversation.key))
    : null;
  // Set at once, before any render: a second submit in the same frame
  // still sees the first one on its way.
  const sending = useRef(false);
  const conversationRef = useRef(conversation);
  conversationRef.current = conversation;
  const bindingRef = useRef(binding);
  bindingRef.current = binding;
  const accountScopeRef = useRef(inbox.accountScope);
  accountScopeRef.current = inbox.accountScope;
  const updateComposer = (
    key: string,
    change: (current: Composer) => Composer,
  ) =>
    setComposers((all) => {
      const current = all[key] ?? emptyComposer(key);
      const next = change(current);
      return next === current ? all : { ...all, [key]: next };
    });
  const usable =
    open &&
    !disabled &&
    (inbox.state === "ready" || inbox.state === "unreachable");
  const [directory, setDirectory] = useState<{
    binding: string;
    members: readonly InboxMember[];
    phase: PeoplePhase;
  } | null>(null);
  const [directoryAttempt, retryDirectory] = useState(0);
  useEffect(() => {
    if (!usable) return;
    let active = true;
    setDirectory((current) => ({
      binding,
      members: current?.binding === binding ? current.members : [],
      phase: "loading",
    }));
    void client
      .listInboxPeople(binding)
      .catch(() => null)
      .then((answer) => {
        if (!active) return;
        setDirectory((current) => ({
          binding,
          members:
            answer?.state === "ready"
              ? answer.people
              : (current?.members ?? []),
          phase:
            answer?.state === "ready"
              ? "ready"
              : answer?.state === "forbidden"
                ? "forbidden"
                : "failed",
        }));
      });
    return () => {
      active = false;
    };
  }, [client, binding, usable, directoryAttempt]);

  const readEpoch = useRef(0);

  // A different MetaTeam connection or member is a different inbox.
  useEffect(() => {
    conversationRef.current = null;
    setConversation(null);
    setTask(null);
    detailSequence.current++;
    setAttachmentSummaries(new Map());
    setFailedTitles(new Set());
    setComposers({});
    readEpoch.current++;
  }, [binding, inbox.accountScope]);

  const read = useCallback(
    async (contact: Contact, page: PageRequest) => {
      const epoch = ++readEpoch.current;
      setConversation((current) =>
        current?.key === contact.key ? { ...current, loading: true } : current,
      );
      let answer: Awaited<
        ReturnType<InboxClient["readInboxConversation"]>
      > | null = null;
      try {
        answer = await client.readInboxConversation(
          binding,
          contact.peerId,
          page,
        );
      } catch {
        answer = null;
      }
      if (epoch !== readEpoch.current || binding !== bindingRef.current)
        return "dropped" as const;
      // The mirror started over since what is shown: read it anew.
      const restart = answer?.state === "ready" && !answer.complete;
      setConversation((current) => {
        if (current?.key !== contact.key) return current;
        if (answer === null)
          return { ...current, loading: false, failure: "failed" };
        switch (answer.state) {
          case "superseded":
          case "stale_binding":
            return { ...current, loading: false };
          case "ready":
            break;
          case "unknown_peer":
            return { ...current, loading: false, failure: "unavailable" };
          default:
            return { ...current, loading: false, failure: answer.state };
        }
        if (!answer.complete) return { ...current, loading: false };
        const fresh = newlyUnread(
          current.fresh,
          current.messages,
          answer.messages,
        );
        const messages =
          page.kind === "latest"
            ? answer.messages
            : page.kind === "before"
              ? mergeMessages(answer.messages, current.messages)
              : mergeChanges(current.messages, answer.messages);
        const kept = new Set(messages.map((message) => message.id));
        return {
          ...current,
          messages,
          hasEarlier:
            page.kind === "changes" ? current.hasEarlier : answer.hasEarlier,
          revision:
            page.kind === "before"
              ? current.revision
              : revisionAfter(answer.revision, current.revision)
                ? answer.revision
                : current.revision,
          fresh,
          // An echo goes once the mirror has the message.
          echoes: current.echoes.filter((echo) => !kept.has(echo.id)),
          loading: false,
          failure: null,
        };
      });
      return restart ? ("restart" as const) : ("done" as const);
    },
    [client, binding],
  );

  // The open conversation follows its row: whenever the mirror changed
  // anything shown there, the changes are read until caught up.
  const openKey = conversation?.key;
  const openPeer = conversation?.peerId;
  const rowRevision = inbox.conversations.find(
    (row) => row.peerId === openPeer,
  )?.revision;
  const heldRevision = conversation?.revision ?? null;
  const settled = !!conversation && !conversation.loading;
  const failed = !!conversation?.failure;
  useEffect(() => {
    const current = conversationRef.current;
    if (!current || !settled || failed || rowRevision === undefined) return;
    if (current.key !== openKey || heldRevision === null) return;
    if (!revisionAfter(rowRevision, heldRevision)) return;
    void read(current, { kind: "changes", sinceRevision: heldRevision }).then(
      (outcome) => {
        if (outcome === "restart") void read(current, { kind: "latest" });
      },
    );
  }, [openKey, rowRevision, heldRevision, settled, failed, read]);

  function select(contact: Contact) {
    setTask(null);
    setFailedTitles(new Set());
    const opened: OpenedConversation = {
      ...contact,
      messages: [],
      hasEarlier: false,
      loading: true,
      failure: null,
      revision: null,
      fresh: new Set(),
      echoes: [],
      seenUpTo: null,
      seenUnread: false,
    };
    conversationRef.current = opened;
    setConversation(opened);
    void read(contact, { kind: "latest" });
  }

  /** Rows the user can see now; only the latest in order is kept. */
  const markSeen = useCallback((ids: readonly string[]) => {
    setConversation((current) => {
      if (!current) return current;
      const position = new Map(
        current.messages.map((message, index) => [message.id, index]),
      );
      let latest = current.seenUpTo;
      let unread = current.seenUnread;
      for (const id of ids) {
        const index = position.get(id);
        if (index === undefined) continue;
        const message = current.messages[index];
        if (message.unread && message.direction !== "out") unread = true;
        if (latest === null || index > (position.get(latest) ?? -1))
          latest = id;
      }
      return latest === current.seenUpTo && unread === current.seenUnread
        ? current
        : { ...current, seenUpTo: latest, seenUnread: unread };
    });
  }, []);

  // What shows counts as seen only with the page open and the app in front.
  const seeing = open && !disabled && inbox.foreground;
  // What was seen is marked read, a little after it was seen and while it
  // still shows: when a seen row was unread, or MetaTeam still counts this
  // conversation unread. The same mark goes again only while MetaTeam's
  // count says it did not take.
  const seenUpTo = conversation?.seenUpTo ?? null;
  const seenUnread = conversation?.seenUnread ?? false;
  const seenPeer = conversation?.peerId;
  const rowUnread =
    inbox.conversations.find((row) => row.peerId === seenPeer)?.unread ?? "0";
  const sent = useRef<{ key: string; unread: string } | null>(null);
  useEffect(() => {
    if (!seeing || !seenPeer || seenUpTo === null) return;
    if (!seenUnread && rowUnread === "0") return;
    const key = seenPeer + "\u0000" + seenUpTo;
    if (
      sent.current?.key === key &&
      (rowUnread === "0" || sent.current.unread === rowUnread)
    )
      return;
    const timer = window.setTimeout(() => {
      const mark = { key, unread: rowUnread };
      const accountScope = accountScopeRef.current;
      sent.current = mark;
      // Not taken: the next time it shows, it goes again.
      const forget = () => {
        if (sent.current === mark) sent.current = null;
      };
      client.markInboxRead(binding, seenPeer, seenUpTo).then((result) => {
        if (result.outcome !== "accepted") {
          forget();
          return;
        }
        if (
          bindingRef.current !== binding ||
          accountScopeRef.current !== accountScope
        )
          return;
        setConversation((current) => {
          if (!current || current.peerId !== seenPeer) return current;
          const through = current.messages.findIndex(
            (message) => message.id === seenUpTo,
          );
          if (through < 0) return current;
          const fresh = new Set(current.fresh);
          for (const message of current.messages.slice(0, through + 1))
            fresh.delete(message.id);
          return fresh.size === current.fresh.size
            ? current
            : { ...current, fresh };
        });
      }, forget);
    }, markReadDelayMs);
    return () => window.clearTimeout(timer);
  }, [client, binding, seeing, seenPeer, seenUpTo, seenUnread, rowUnread]);

  const rememberTitle = useCallback(
    (taskId: string, detail: InboxTaskDetail | null) => {
      if (
        detail?.state === "ready" ||
        detail?.state === "forbidden" ||
        detail?.state === "not_found"
      ) {
        const item = detail.task ?? detail.file ?? detail.project;
        const summary: AttachmentSummary | null =
          detail.state === "ready" && item
            ? {
                kind: detail.task ? "task" : detail.file ? "file" : "project",
                id: item.id || taskId,
                name: item.name,
              }
            : null;
        setAttachmentSummaries((current) => {
          const next = new Map(current);
          const previousId = current.get(taskId)?.id ?? taskId;
          for (const [alias, known] of current)
            if (
              known?.id === previousId ||
              (summary && known?.id === summary.id)
            )
              next.set(alias, summary);
          next.set(taskId, summary);
          if (summary) next.set(summary.id, summary);
          return next;
        });
        return true;
      }
      return false;
    },
    [],
  );

  // Fill one missing title at a time, starting at the newest message.
  const messages = conversation?.messages;
  const missingTitle = useMemo(() => {
    if (!messages) return;
    for (let i = messages.length - 1; i >= 0; i--) {
      const id = messages[i].taskIds.find(
        (id) => !attachmentSummaries.has(id) && !failedTitles.has(id),
      );
      if (id) return id;
    }
  }, [messages, attachmentSummaries, failedTitles]);
  const conversationKey = conversation?.key;
  const loadTitles =
    usable && inbox.state === "ready" && !task && !conversation?.failure;
  useEffect(() => {
    if (!loadTitles || !missingTitle) return;
    let current = true;
    let started = false;
    const sequence = detailSequence.current;
    const load = async () => {
      if (
        started ||
        document.visibilityState !== "visible" ||
        sequence !== detailSequence.current ||
        conversationRef.current?.key !== conversationKey
      )
        return;
      started = true;
      const detail = await readDetail(missingTitle);
      if (!current || sequence !== detailSequence.current) return;
      if (!rememberTitle(missingTitle, detail))
        setFailedTitles((failed) => new Set(failed).add(missingTitle));
    };
    void load();
    document.addEventListener("visibilitychange", load);
    return () => {
      current = false;
      document.removeEventListener("visibilitychange", load);
    };
  }, [loadTitles, missingTitle, conversationKey, readDetail, rememberTitle]);

  async function openTask(
    taskId: string,
    trail: readonly string[] = [],
    message?: InboxMessage,
  ) {
    const sequence = ++detailSequence.current;
    setTask({
      taskId,
      status: "loading",
      detail: null,
      trail,
      message,
      download: "idle",
    });
    const detail = await readDetail(taskId);
    if (sequence !== detailSequence.current || detail?.state === "superseded")
      return;
    rememberTitle(taskId, detail);
    setTask((current) => {
      if (current?.taskId !== taskId || sequence !== detailSequence.current)
        return current;
      if (detail?.state === "ready")
        return { ...current, status: "ready", detail };
      const status =
        detail?.state === "forbidden" || detail?.state === "not_found"
          ? detail.state
          : "failed";
      return { ...current, status, detail: null };
    });
  }

  return {
    /** The MetaTeam connection this inbox state belongs to. */
    binding,
    /** Whether what shows counts as seen: page open, app in front. */
    seeing,
    directory: usable && directory?.binding === binding ? directory : null,
    retryDirectory: () => retryDirectory((n) => n + 1),
    conversation,
    task,
    attachmentSummaries,
    composer,
    /** A changed message is a new message: it gets a new identity. */
    setDraft(text: string) {
      const key = conversationRef.current?.key;
      if (key === undefined) return;
      updateComposer(key, (current) =>
        current.sending || current.text === text
          ? current
          : { ...current, text, failure: null, requestKey: null },
      );
    },
    async send() {
      const draft = composer;
      if (!conversation || !draft || draft.sending || draft.text.trim() === "")
        return;
      const { key, text } = draft;
      // One message at a time, as the Host sends them.
      if (sending.current) {
        updateComposer(key, (current) => ({ ...current, failure: "busy" }));
        return;
      }
      const requestKey = draft.requestKey ?? newRequestKey();
      sending.current = true;
      updateComposer(key, (current) => ({
        ...current,
        sending: true,
        failure: null,
        requestKey,
      }));
      let result;
      try {
        result = await client.sendInboxMessage(
          binding,
          conversation.peerId,
          text,
          requestKey,
        );
      } catch {
        result = null;
      } finally {
        sending.current = false;
      }
      // A different connection started over with empty reply boxes.
      if (bindingRef.current !== binding) return;
      // The answer belongs to this attempt only.
      const mine = (current: Composer) =>
        current.sending && current.requestKey === requestKey;
      if (result?.state === "sent") {
        updateComposer(key, (current) =>
          mine(current) ? emptyComposer(key) : current,
        );
        // Show it at once; the sync brings the kept one, which replaces it.
        const echo = result.message;
        if (echo)
          setConversation((current) => {
            if (current?.key !== key) return current;
            const known =
              current.messages.some((message) => message.id === echo.id) ||
              current.echoes.some((message) => message.id === echo.id);
            return {
              ...current,
              lastSentMessageId: echo.id,
              echoes: known ? current.echoes : [...current.echoes, echo],
            };
          });
        return;
      }
      const failure = sendFailure(result?.state ?? "failed");
      updateComposer(key, (current) =>
        mine(current)
          ? {
              ...current,
              sending: false,
              failure,
              requestKey: sendRetryable(failure) ? requestKey : null,
            }
          : current,
      );
    },
    select,
    markSeen,
    loadEarlierMessages() {
      const first = conversation?.messages[0];
      if (!conversation || !first || conversation.loading) return;
      void read(conversation, { kind: "before", anchorId: first.id }).then(
        (outcome) => {
          if (outcome === "restart")
            void read(conversation, { kind: "latest" });
        },
      );
    },
    loadEarlierConversations() {
      void client.loadEarlierInbox(binding).catch(() => undefined);
    },
    /** The user's own retry: past any retry delay or refusal. */
    retry() {
      setFailedTitles(new Set());
      void client.retryInbox(binding).catch(() => undefined);
      if (conversation?.failure) void read(conversation, { kind: "latest" });
    },
    openTask,
    /** A sub-task or a project's file, opened from the item on screen. */
    openNested(taskId: string) {
      void openTask(
        taskId,
        task ? [...task.trail, task.taskId] : [],
        task?.message,
      );
    },
    back() {
      const previous = task?.trail.at(-1);
      if (task && previous !== undefined)
        void openTask(previous, task.trail.slice(0, -1), task.message);
    },
    async downloadFile(fileId: string) {
      setTask((current) =>
        current?.taskId === fileId
          ? { ...current, download: "opening" }
          : current,
      );
      let status: DownloadStatus = "failed";
      try {
        const result = await client.openInboxFile(binding, fileId);
        // Answered for a connection that ended: nothing to report.
        if (result.state === "superseded") status = "idle";
        else
          status =
            result.state === "opened" ||
            result.state === "not_downloadable" ||
            result.state === "forbidden" ||
            result.state === "not_found"
              ? result.state
              : "failed";
      } catch {
        status = "failed";
      }
      setTask((current) =>
        current?.taskId === fileId ? { ...current, download: status } : current,
      );
    },
    closeTask() {
      setTask(null);
    },
  };
}

export type InboxController = ReturnType<typeof useInbox>;

/** The unread total the navigation shows, when there is a usable one. */
export function inboxUnread(inbox: InboxView) {
  if (inbox.unreadTotal === null) return 0;
  return Number(inbox.unreadTotal);
}

export function MessageNavigationItem({
  active,
  unread,
  onOpen,
}: {
  active: boolean;
  unread: number;
  onOpen: () => void;
}) {
  const { t } = useI18n();
  return (
    <Tooltip.Root>
      <Tooltip.Trigger
        type="button"
        className="primary-navigation-item focus-ring"
        aria-label={
          unread > 0
            ? t("inbox.title_unread", { count: unread })
            : t("inbox.title")
        }
        aria-current={active ? "page" : undefined}
        onClick={onOpen}
      >
        <Icon name="messages" />
        <span className="primary-navigation-label" aria-hidden="true">
          {t("inbox.title")}
        </span>
        {unread > 0 && (
          <span
            className="inbox-unread-badge primary-navigation-unread"
            aria-hidden="true"
          >
            {countLabel(String(unread))}
          </span>
        )}
      </Tooltip.Trigger>
      <Tooltip.Portal>
        <Tooltip.Positioner side="right">
          <Tooltip.Popup>{t("inbox.title")}</Tooltip.Popup>
        </Tooltip.Positioner>
      </Tooltip.Portal>
    </Tooltip.Root>
  );
}

function InboxAvatar({ name }: { name: string }) {
  return (
    <span className="inbox-avatar" aria-hidden="true">
      {Array.from(name)[0]}
    </span>
  );
}

function useTimeFormats() {
  const { locale } = useI18n();
  const language = locale === "zh-CN" ? "zh-CN" : "en-US";
  return useMemo(
    () => ({
      time: new Intl.DateTimeFormat(language, {
        hour: "numeric",
        minute: "2-digit",
      }),
      day: new Intl.DateTimeFormat(language, {
        month: "numeric",
        day: "numeric",
      }),
      date: new Intl.DateTimeFormat(language, { dateStyle: "medium" }),
      dateTime: new Intl.DateTimeFormat(language, {
        dateStyle: "medium",
        timeStyle: "short",
      }),
    }),
    [language],
  );
}

function ConversationRow({
  formats,
  hint,
  conversation,
  name,
  selected,
  onSelect,
}: {
  formats: ReturnType<typeof useTimeFormats>;
  hint: string | null;
  conversation?: InboxConversation;
  name: string;
  selected: boolean;
  onSelect: () => void;
}) {
  const { t } = useI18n();
  const label = hint ? name + " @" + hint : name;
  const unread = Number(conversation?.unread ?? 0);
  const latest = conversation?.latest;
  // An unread member without a message in the list yet shows when their
  // latest unread message came.
  const shownAt = latest?.sentAtMs ?? conversation?.lastAtMs ?? null;
  const sentAt = shownAt === null ? null : new Date(Number(shownAt));
  const today = new Date().toDateString();
  const preview = latest
    ? latest.unavailable
      ? t(unavailableText(latest.unavailable))
      : latest.direction !== "in"
        ? t("inbox.preview_self", { text: latest.preview })
        : latest.preview
    : "";
  return (
    <li>
      <button
        type="button"
        className="inbox-list-row focus-ring"
        aria-label={
          unread > 0
            ? t("inbox.conversation_unread", {
                name: label,
                count: unread,
              })
            : label
        }
        aria-current={selected ? "true" : undefined}
        data-member-only={!conversation || undefined}
        data-unread={unread > 0}
        onClick={onSelect}
      >
        <InboxAvatar name={name} />
        <span className="inbox-row-copy">
          <strong title={label}>
            {name}
            {hint && <small className="inbox-member-username"> @{hint}</small>}
          </strong>
          {preview && <span>{preview}</span>}
        </span>
        {conversation && (
          <span className="inbox-row-meta">
            {sentAt && (
              <time
                dateTime={sentAt.toISOString()}
                title={formats.dateTime.format(sentAt)}
              >
                {today === sentAt.toDateString()
                  ? formats.time.format(sentAt)
                  : formats.day.format(sentAt)}
              </time>
            )}
            {unread > 0 && (
              <span className="inbox-unread-badge" aria-hidden="true">
                {countLabel(conversation.unread)}
              </span>
            )}
          </span>
        )}
      </button>
    </li>
  );
}

function EarlierConversations({
  loading,
  automatic,
  onLoad,
}: {
  loading: boolean;
  /** Whether reaching the end may ask by itself. */
  automatic: boolean;
  onLoad: () => void;
}) {
  const { t } = useI18n();
  const footer = useRef<HTMLDivElement>(null);
  const load = useRef(onLoad);
  load.current = onLoad;
  // Scrolling to the end of the list asks for the next page by itself.
  useEffect(() => {
    const node = footer.current;
    if (
      !node ||
      loading ||
      !automatic ||
      typeof IntersectionObserver === "undefined"
    )
      return;
    const observer = new IntersectionObserver((entries) => {
      if (entries.some((entry) => entry.isIntersecting)) load.current();
    });
    observer.observe(node);
    return () => observer.disconnect();
  }, [loading, automatic]);
  return (
    <div className="inbox-list-footer" ref={footer}>
      <Button
        type="button"
        size="sm"
        variant="ghost"
        disabled={loading}
        onClick={onLoad}
      >
        {loading
          ? t("inbox.loading_conversations")
          : t("inbox.load_earlier_conversations")}
      </Button>
    </div>
  );
}

type PeoplePhase = "loading" | "ready" | "forbidden" | "failed";

export function InboxSidebar({
  inbox,
  controller,
  onSelected,
}: {
  inbox: InboxView;
  controller: InboxController;
  /** A narrow window closes the conversation drawer once one is chosen. */
  onSelected?: () => void;
}) {
  const { t, locale } = useI18n();
  const usable = inbox.state === "ready" || inbox.state === "unreachable";
  const [query, setQuery] = useState("");
  const directory = controller.directory;
  const formats = useTimeFormats();
  type ListRow = {
    contact: Contact;
    username: string | null;
    conversation?: InboxConversation;
  };
  const { history, others, nameCounts } = useMemo(() => {
    // One row per member id: a member with a conversation is that row.
    const members = new Map(
      (directory?.members ?? []).map((member) => [member.peerId, member]),
    );
    const history: ListRow[] = inbox.conversations.map((conversation) => {
      const member = members.get(conversation.peerId);
      members.delete(conversation.peerId);
      const name = conversationName(
        conversation.peerId,
        member?.name ?? conversation.name,
        t,
      );
      return {
        contact: {
          key: conversation.peerId,
          peerId: conversation.peerId,
          name,
        },
        username: conversation.username ?? member?.username ?? null,
        conversation,
      };
    });
    const collator = new Intl.Collator(locale);
    const others: ListRow[] = [...members.values()]
      .sort(
        (a, b) =>
          collator.compare(a.name, b.name) ||
          collator.compare(a.username ?? "", b.username ?? ""),
      )
      .map(({ name, username, peerId }) => ({
        contact: { key: peerId, name, peerId },
        username,
      }));
    const nameCounts = new Map<string, number>();
    for (const { contact } of [...history, ...others])
      nameCounts.set(contact.name, (nameCounts.get(contact.name) ?? 0) + 1);
    return { history, others, nameCounts };
  }, [directory?.members, inbox.conversations, locale, t]);
  const wanted = query.trim().toLocaleLowerCase();
  const matches = (row: ListRow) =>
    [row.contact.name, row.username, row.conversation?.name].some((value) =>
      value?.toLocaleLowerCase().includes(wanted),
    );
  const shownHistory = history.filter(matches);
  const shownMembers = others.filter(matches);
  // A page of history can belong to a single busy sender and add no new
  // conversation, so the end of the list stays in view. Asking by itself
  // stops after such a page instead of walking the whole history; the
  // button still asks for more.
  const [automatic, setAutomatic] = useState(true);
  const countAtRequest = useRef<number | null>(null);
  const count = inbox.conversations.length;
  // Another connection or another member is another list.
  useEffect(() => {
    setAutomatic(true);
    countAtRequest.current = null;
    setQuery("");
  }, [inbox.binding, inbox.accountScope]);
  useEffect(() => {
    if (inbox.loadingConversations) return;
    if (countAtRequest.current !== null && count <= countAtRequest.current)
      setAutomatic(false);
    countAtRequest.current = null;
  }, [inbox.loadingConversations, count]);
  const loadEarlier = () => {
    countAtRequest.current = count;
    controller.loadEarlierConversations();
  };
  function renderRow({ contact, conversation, username }: ListRow) {
    return (
      <ConversationRow
        key={contact.key}
        formats={formats}
        hint={(nameCounts.get(contact.name) ?? 0) > 1 ? username : null}
        name={contact.name}
        conversation={conversation}
        selected={controller.conversation?.key === contact.key}
        onSelect={() => {
          controller.select(contact);
          onSelected?.();
        }}
      />
    );
  }
  return (
    <section className="inbox-list" aria-label={t("inbox.title")}>
      {usable && (
        <div className="inbox-list-search">
          <Icon name="search" />
          <input
            type="search"
            className={controlFocus}
            aria-label={t("inbox.people_search")}
            placeholder={t("inbox.people_search")}
            value={query}
            onChange={(event) => setQuery(event.currentTarget.value)}
          />
        </div>
      )}
      <ul className="inbox-list-scroll">
        {shownHistory.map(renderRow)}
        {inbox.hasEarlier && (
          <li>
            <EarlierConversations
              loading={inbox.loadingConversations}
              automatic={automatic}
              onLoad={loadEarlier}
            />
          </li>
        )}
        {shownMembers.map(renderRow)}
      </ul>
      {usable && (!directory || directory.phase === "loading") && (
        <p className="inbox-list-note" role="status">
          {t("inbox.people_loading")}
        </p>
      )}
      {directory &&
        (directory.phase === "failed" || directory.phase === "forbidden") && (
          <div className="inbox-list-note" role="status">
            {t(
              directory.phase === "forbidden"
                ? "inbox.people_forbidden"
                : "inbox.people_failed",
            )}
            <Button
              type="button"
              size="sm"
              variant="ghost"
              onClick={controller.retryDirectory}
            >
              {t("inbox.retry")}
            </Button>
          </div>
        )}
      {usable &&
        !inbox.conversationsLoaded &&
        inbox.conversations.length === 0 && (
          <p className="inbox-list-note" role="status">
            {t("inbox.loading_conversations")}
          </p>
        )}
      {inbox.conversationsLoaded &&
        directory?.phase === "ready" &&
        shownHistory.length + shownMembers.length === 0 && (
          <p className="inbox-list-note">
            {t(wanted ? "inbox.people_none" : "inbox.no_members")}
          </p>
        )}
    </section>
  );
}

function InboxNotice({
  title,
  hint,
  children,
}: {
  title: string;
  hint?: string;
  children?: ReactNode;
}) {
  return (
    <div className="inbox-empty">
      <span className="inbox-empty-icon" aria-hidden="true">
        <Icon name="messages" />
      </span>
      <h1>{title}</h1>
      {hint && <p>{hint}</p>}
      {children && <div className="inbox-notice-actions">{children}</div>}
    </div>
  );
}

/** Sizes as the composer shows attachments: decimal units. */
function formatSize(value: string) {
  const bytes = Number(value);
  if (!Number.isSafeInteger(bytes) || bytes < 0) return value;
  if (bytes < 1_000) return `${bytes} B`;
  if (bytes < 1_000_000) return `${Math.ceil(bytes / 1_000)} KB`;
  return `${(bytes / 1_000_000).toFixed(1)} MB`;
}

type Translate = ReturnType<typeof useI18n>["t"];

/** MetaTeam's progress and state words, shown in the user's language. */
function progressLabel(value: string, t: Translate) {
  switch (value) {
    case "plan":
      return t("inbox.progress_plan");
    case "todo":
      return t("inbox.progress_todo");
    case "doing":
      return t("inbox.progress_doing");
    case "done":
      return t("inbox.progress_done");
    default:
      return value;
  }
}

function stateLabel(value: string, t: Translate) {
  switch (value) {
    case "active":
      return t("inbox.state_active");
    case "closed":
      return t("inbox.state_closed");
    case "deleted":
      return t("inbox.state_deleted");
    default:
      return value;
  }
}

function Fact({ label, children }: { label: string; children: ReactNode }) {
  return (
    <div>
      <dt>{label}</dt>
      <dd>{children}</dd>
    </div>
  );
}

type InboxNote = NonNullable<InboxTaskView["lastNote"]>;

function NoteLine({ note }: { note: InboxNote }) {
  const formats = useTimeFormats();
  return (
    <>
      <p className="inbox-note-text">{note.text}</p>
      {(note.by !== null || note.atMs !== null) && (
        <p className="inbox-note-meta">
          {[
            note.by,
            note.atMs === null
              ? null
              : formats.dateTime.format(new Date(Number(note.atMs))),
          ]
            .filter((part) => part !== null)
            .join(" · ")}
        </p>
      )}
    </>
  );
}

function TaskDetailBody({
  task,
  onOpen,
}: {
  task: InboxTaskView;
  onOpen: (id: string) => void;
}) {
  const { t } = useI18n();
  const formats = useTimeFormats();
  // MetaTeam returns the history oldest first and may also return its last entry separately.
  const tail = task.notes.at(-1);
  const latest = task.lastNote ?? tail;
  const history =
    tail &&
    latest &&
    tail.text === latest.text &&
    tail.by === latest.by &&
    tail.atMs === latest.atMs
      ? task.notes.slice(0, -1)
      : task.notes;
  const parentPath = task.path?.endsWith(" / " + task.name)
    ? task.path.slice(0, -(task.name.length + 3))
    : null;
  const project = parentPath?.split(" / ", 1)[0];
  const summary = [
    [project, t("inbox.item_number", { id: task.id })]
      .filter(Boolean)
      .join(" / "),
    task.progress && progressLabel(task.progress, t),
    task.state && task.state !== "active" && stateLabel(task.state, t),
    task.assignees.length > 0 &&
      t("inbox.task_assignees", {
        names: task.assignees.join(t("inbox.list_separator")),
      }),
  ]
    .filter(Boolean)
    .join(" · ");
  const more =
    task.path || task.createdBy || task.updatedAtMs || task.state === "active";
  return (
    <>
      <Dialog.Description className="inbox-task-summary">
        {summary}
      </Dialog.Description>
      {latest && (
        <section className="inbox-detail-section">
          <h3>{t("inbox.task_last_note")}</h3>
          <NoteLine note={latest} />
        </section>
      )}
      {task.description && (
        <section className="inbox-task-overview">
          <h3>{t("inbox.task_description")}</h3>
          <p className="inbox-task-description">{task.description}</p>
        </section>
      )}
      <div className="inbox-task-disclosures">
        {history.length > 0 && (
          <details>
            <summary className="focus-ring">
              {t("inbox.task_notes")} ({history.length})
            </summary>
            <ol className="inbox-notes">
              {history.map((note, index) => (
                <li key={index}>
                  <NoteLine note={note} />
                </li>
              ))}
            </ol>
          </details>
        )}
        {task.children.length > 0 && (
          <details>
            <summary className="focus-ring">
              {t("inbox.task_children")} ({task.children.length})
            </summary>
            <ul className="inbox-detail-links">
              {task.children.map((child) => (
                <li key={child.id}>
                  <button
                    type="button"
                    className="inbox-detail-link focus-ring"
                    onClick={() => onOpen(child.id)}
                  >
                    <span>{child.name}</span>
                    {child.progress && (
                      <Badge className="whitespace-nowrap">
                        {progressLabel(child.progress, t)}
                      </Badge>
                    )}
                    <Icon name="chevron-right" />
                  </button>
                </li>
              ))}
            </ul>
          </details>
        )}
        {more && (
          <details>
            <summary className="focus-ring">{t("inbox.task_more")}</summary>
            <dl className="inbox-task-facts">
              {task.createdBy && (
                <Fact label={t("inbox.task_created_by")}>{task.createdBy}</Fact>
              )}
              {task.path && (
                <Fact label={t("inbox.task_path")}>{task.path}</Fact>
              )}
              {task.updatedAtMs && (
                <Fact label={t("inbox.task_updated")}>
                  {formats.dateTime.format(new Date(Number(task.updatedAtMs)))}
                </Fact>
              )}
              {task.state === "active" && (
                <Fact label={t("inbox.task_state")}>
                  {stateLabel(task.state, t)}
                </Fact>
              )}
            </dl>
          </details>
        )}
      </div>
    </>
  );
}

function FileDetailBody({
  file,
  download,
  onDownload,
}: {
  file: InboxFileView;
  download: DownloadStatus;
  onDownload: () => void;
}) {
  const { t } = useI18n();
  const formats = useTimeFormats();
  const downloadNote =
    download === "opened"
      ? t("inbox.download_opened")
      : download === "not_downloadable"
        ? t("inbox.download_unavailable")
        : download === "forbidden"
          ? t("inbox.task_forbidden")
          : download === "not_found"
            ? t("inbox.task_not_found")
            : download === "failed"
              ? t("inbox.download_failed")
              : null;
  return (
    <>
      {file.description && (
        <Dialog.Description className="inbox-task-description">
          {file.description}
        </Dialog.Description>
      )}
      <dl className="inbox-task-facts">
        {file.sizeBytes && (
          <Fact label={t("inbox.file_size")}>{formatSize(file.sizeBytes)}</Fact>
        )}
        {file.mime && <Fact label={t("inbox.file_type")}>{file.mime}</Fact>}
        {file.tag && <Fact label={t("inbox.file_tag")}>{file.tag}</Fact>}
        {file.path && <Fact label={t("inbox.task_path")}>{file.path}</Fact>}
        {file.by && <Fact label={t("inbox.file_by")}>{file.by}</Fact>}
        {file.updatedAtMs && (
          <Fact label={t("inbox.task_updated")}>
            {formats.dateTime.format(new Date(Number(file.updatedAtMs)))}
          </Fact>
        )}
      </dl>
      {file.content !== null && (
        <section className="inbox-detail-section">
          <h3>{t("inbox.file_preview")}</h3>
          <pre className="inbox-file-preview">{file.content}</pre>
          {file.contentTruncated && (
            <p className="inbox-message-note">
              {t("inbox.file_preview_truncated")}
            </p>
          )}
        </section>
      )}
      {file.downloadable && (
        <div className="inbox-detail-actions">
          <Button
            type="button"
            size="sm"
            variant="secondary"
            disabled={download === "opening"}
            onClick={onDownload}
          >
            <Icon name="download" />
            {download === "opening"
              ? t("inbox.download_opening")
              : t("inbox.download")}
          </Button>
          {downloadNote && (
            <span className="inbox-message-note" role="status">
              {downloadNote}
            </span>
          )}
        </div>
      )}
    </>
  );
}

function ProjectDetailBody({
  project,
  onOpen,
}: {
  project: InboxProjectView;
  onOpen: (id: string) => void;
}) {
  const { t } = useI18n();
  const formats = useTimeFormats();
  return (
    <>
      {project.description && (
        <Dialog.Description className="inbox-task-description">
          {project.description}
        </Dialog.Description>
      )}
      <dl className="inbox-task-facts">
        <Fact label={t("inbox.task_id")}>{project.id}</Fact>
        {project.path && (
          <Fact label={t("inbox.task_path")}>{project.path}</Fact>
        )}
        {project.updatedAtMs && (
          <Fact label={t("inbox.task_updated")}>
            {formats.dateTime.format(new Date(Number(project.updatedAtMs)))}
          </Fact>
        )}
      </dl>
      {project.fileTags.length > 0 && (
        <section className="inbox-detail-section">
          <h3>{t("inbox.project_file_tags")}</h3>
          <ul className="inbox-file-tags">
            {project.fileTags.map((tag) => (
              <li key={tag.tag}>
                <Badge className="whitespace-nowrap">
                  {t("inbox.project_file_tag", {
                    tag: tag.tag,
                    count: Number(tag.count),
                  })}
                </Badge>
              </li>
            ))}
          </ul>
        </section>
      )}
      <section className="inbox-detail-section">
        <h3>{t("inbox.project_files")}</h3>
        {project.files.length === 0 ? (
          <p className="inbox-message-note">{t("inbox.project_no_files")}</p>
        ) : (
          <ul className="inbox-detail-links">
            {project.files.map((file) => (
              <li key={file.id}>
                <button
                  type="button"
                  className="inbox-detail-link focus-ring"
                  onClick={() => onOpen(file.id)}
                >
                  <span>{file.name}</span>
                  <span className="inbox-detail-link-meta">
                    {[file.tag, file.sizeBytes && formatSize(file.sizeBytes)]
                      .filter(Boolean)
                      .join(" · ")}
                  </span>
                  <Icon name="chevron-right" />
                </button>
              </li>
            ))}
          </ul>
        )}
        {project.filesTruncated && (
          <p className="inbox-message-note">{t("inbox.project_files_more")}</p>
        )}
      </section>
    </>
  );
}

function InboxTaskDialog({
  task,
  onClose,
  onOpen,
  onBack,
  onDownload,
}: {
  task: OpenedTask | null;
  onClose: () => void;
  onOpen: (id: string) => void;
  onBack: () => void;
  onDownload: (id: string) => void;
}) {
  const { t } = useI18n();
  const detail = task?.detail ?? null;
  const item = detail?.task ?? detail?.file ?? detail?.project ?? null;
  const icon = detail?.file
    ? "skill-file"
    : detail?.project
      ? "workspace"
      : "new-task";
  return (
    <Dialog.Root
      open={task !== null}
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
    >
      <Dialog.Portal>
        <Dialog.Backdrop />
        <Dialog.Popup className="inbox-detail-dialog">
          <div className="inbox-task-dialog-header">
            {task && task.trail.length > 0 && (
              <button
                type="button"
                className="icon-button"
                aria-label={t("inbox.detail_back")}
                onClick={onBack}
              >
                <Icon name="arrow-left" />
              </button>
            )}
            {!detail?.task && (
              <span className="inbox-task-icon">
                <Icon name={icon} />
              </span>
            )}
            <Dialog.Title>
              {item?.name ??
                (task ? t("inbox.item_number", { id: task.taskId }) : "")}
            </Dialog.Title>
            <Dialog.Close
              className="icon-button"
              aria-label={t("common.close")}
            >
              <Icon name="close" />
            </Dialog.Close>
          </div>
          <div className="inbox-detail-body">
            {task?.status === "loading" && (
              <Dialog.Description className="inbox-task-description">
                {t("inbox.task_loading")}
              </Dialog.Description>
            )}
            {(task?.status === "failed" ||
              task?.status === "forbidden" ||
              task?.status === "not_found") && (
              <Dialog.Description className="inbox-task-description">
                {task.status === "forbidden"
                  ? t("inbox.task_forbidden")
                  : task.status === "not_found"
                    ? t("inbox.task_not_found")
                    : t("inbox.task_failed")}
              </Dialog.Description>
            )}
            {detail?.task && task && (
              <HandoffControls
                key={task.taskId}
                referenced={task.taskId}
                remoteTask={detail.task.canLink ? detail.task : undefined}
                message={
                  task.message?.taskIds.includes(task.taskId)
                    ? task.message
                    : undefined
                }
              >
                <TaskDetailBody task={detail.task} onOpen={onOpen} />
              </HandoffControls>
            )}
            {detail?.file && task && (
              <FileDetailBody
                file={detail.file}
                download={task.download}
                onDownload={() => onDownload(task.taskId)}
              />
            )}
            {detail?.project && (
              <ProjectDetailBody project={detail.project} onOpen={onOpen} />
            )}
          </div>
        </Dialog.Popup>
      </Dialog.Portal>
    </Dialog.Root>
  );
}

/**
 * Whether each recipient of something the user sent has read it: one
 * status for a single recipient, every recipient by name for a group.
 */
function ReadReceipts({
  recipients,
}: {
  recipients: InboxMessage["recipients"];
}) {
  const { t } = useI18n();
  const formats = useTimeFormats();
  if (recipients.length === 0) return null;
  const status = (recipient: InboxMessage["recipients"][number]) =>
    recipient.read ? t("inbox.read") : t("inbox.not_read");
  const title = (recipient: InboxMessage["recipients"][number]) =>
    recipient.readAtMs === null
      ? undefined
      : t("inbox.read_at", {
          time: formats.dateTime.format(new Date(Number(recipient.readAtMs))),
        });
  if (recipients.length === 1) {
    const [only] = recipients;
    return (
      <p
        className="inbox-message-receipt"
        data-read={only.read}
        title={title(only)}
      >
        {status(only)}
      </p>
    );
  }
  return (
    <ul className="inbox-message-receipts" aria-label={t("inbox.receipts")}>
      {recipients.map((recipient) => (
        <li
          key={recipient.peerId}
          data-read={recipient.read}
          title={title(recipient)}
        >
          {t("inbox.receipt", {
            name: recipient.name,
            status: status(recipient),
          })}
        </li>
      ))}
    </ul>
  );
}

function sendFailureText(failure: SendFailure, t: Translate) {
  switch (failure) {
    case "failed":
      return t("inbox.send_failed");
    case "busy":
      return t("inbox.send_busy");
    case "unavailable":
      return t("inbox.send_unavailable");
    case "unknown_peer":
      return t("inbox.send_unknown_peer");
    case "rejected":
      return t("inbox.send_rejected");
    case "forbidden":
      return t("inbox.send_forbidden");
    case "not_found":
      return t("inbox.send_not_found");
  }
}

/**
 * A message box shaped like the task composer: the shared composer shell,
 * a borderless input and the round send button in its corner. Enter sends
 * and Shift+Enter starts a new line; nothing is sent while an input method
 * is composing or a message is on its way. Why the last attempt failed sits
 * in one small line above it.
 */
function MessageBox({
  label,
  placeholder,
  text,
  sending,
  ready = true,
  failure,
  onChange,
  onSend,
}: {
  label: string;
  placeholder: string;
  text: string;
  sending: boolean;
  /** Whatever else sending needs, such as a picked member. */
  ready?: boolean;
  failure: SendFailure | null;
  onChange: (text: string) => void;
  onSend: () => void;
}) {
  const { t } = useI18n();
  const input = useRef<HTMLTextAreaElement>(null);
  useAutosizeTextarea(input, text);
  const blocked = sending || !ready || text.trim() === "";
  const submit = () => {
    if (!blocked) onSend();
  };
  return (
    <form
      className="inbox-composer"
      aria-busy={sending || undefined}
      onSubmit={(event) => {
        event.preventDefault();
        submit();
      }}
    >
      {failure && (
        <p className="inbox-composer-note" role="alert">
          <span>{sendFailureText(failure, t)}</span>
          {sendRetryable(failure) && (
            <button
              type="button"
              className="inbox-composer-retry focus-ring"
              disabled={sending}
              onClick={onSend}
            >
              {t("inbox.retry")}
            </button>
          )}
        </p>
      )}
      <Composer state={sending ? "running" : "normal"}>
        <Textarea
          ref={input}
          aria-label={label}
          placeholder={placeholder}
          rows={1}
          value={text}
          readOnly={sending}
          onChange={(event) => onChange(event.target.value)}
          onKeyDown={(event) => {
            if (
              event.key !== "Enter" ||
              event.shiftKey ||
              event.nativeEvent.isComposing
            )
              return;
            event.preventDefault();
            submit();
          }}
        />
        <div className="ai-composer-toolbar inbox-composer-toolbar">
          <Button
            type="submit"
            variant="primary"
            size="icon"
            className="composer-send"
            aria-label={sending ? t("inbox.sending") : t("inbox.send")}
            title={sending ? t("inbox.sending") : t("inbox.send")}
            disabled={blocked}
          >
            <Icon name="send" />
          </Button>
        </div>
      </Composer>
    </form>
  );
}

/** The reply box of an open conversation. */
export function InboxComposer({
  name,
  text,
  sending,
  failure,
  onChange,
  onSend,
}: {
  name: string;
  text: string;
  sending: boolean;
  failure: SendFailure | null;
  onChange: (text: string) => void;
  onSend: () => void;
}) {
  const { t } = useI18n();
  return (
    <MessageBox
      label={t("inbox.composer_label", { name })}
      placeholder={t("inbox.composer_placeholder")}
      text={text}
      sending={sending}
      failure={failure}
      onChange={onChange}
      onSend={onSend}
    />
  );
}

type InboxSendOrigin = { key: string; x: number; y: number };

function InboxMessageBubble({
  animate,
  origin,
  children,
}: {
  animate: boolean;
  origin: InboxSendOrigin | null;
  children: ReactNode;
}) {
  const bubbleRef = useRef<HTMLDivElement>(null);
  const [entering, setEntering] = useState(false);
  const finishFlight = useRef<(() => void) | null>(null);
  const originRef = useRef(origin);
  originRef.current = origin;
  useLayoutEffect(() => {
    const origin = originRef.current;
    if (
      !animate ||
      !origin ||
      (typeof window.matchMedia === "function" &&
        window.matchMedia("(prefers-reduced-motion: reduce)").matches)
    )
      return;
    const bubble = bubbleRef.current;
    const scroll = bubble?.closest<HTMLElement>(".inbox-transcript-scroll");
    if (!bubble || !scroll) return;
    scroll.scrollTop = scroll.scrollHeight;
    const target = bubble.getBoundingClientRect();
    if (target.width <= 0 || target.height <= 0) return;
    const style = getComputedStyle(bubble);
    const flight = bubble.cloneNode(true) as HTMLDivElement;
    flight.classList.add("inbox-send-flight");
    flight.removeAttribute("data-send-enter");
    flight.setAttribute("aria-hidden", "true");
    flight.inert = true;
    flight.removeAttribute("id");
    flight
      .querySelectorAll("[id]")
      .forEach((node) => node.removeAttribute("id"));
    Object.assign(flight.style, {
      left: `${target.left}px`,
      top: `${target.top}px`,
      width: `${target.width}px`,
      height: `${target.height}px`,
      fontFamily: style.fontFamily,
      fontSize: style.fontSize,
      lineHeight: style.lineHeight,
    });
    const fromX = origin.x - target.left - (parseFloat(style.paddingLeft) || 0);
    const fromY = origin.y - target.top - (parseFloat(style.paddingTop) || 0);
    const duration = 400;
    flight.style.setProperty("--inbox-send-duration", `${duration}ms`);
    // Critically damped travel, with a zero-velocity finish and a tiny late settle.
    // The browser interpolates these frames; no JavaScript runs on each frame.
    const normalization = 1 - 11 * Math.exp(-10);
    const endVelocity = (100 * Math.exp(-10)) / normalization;
    const frames: Keyframe[] = Array.from({ length: 61 }, (_, index) => {
      const t = index / 60;
      const progress =
        (1 - (1 + 10 * t) * Math.exp(-10 * t)) / normalization -
        endVelocity * t * t * (t - 1);
      const settle =
        t > 0.7 ? -0.6 * Math.sin((Math.PI * (t - 0.7)) / 0.3) ** 2 : 0;
      const x = Number((fromX * (1 - progress)).toFixed(3));
      const y = Number((fromY * (1 - progress) + settle).toFixed(3));
      return { offset: t, transform: `translate3d(${x}px, ${y}px, 0)` };
    });
    let motion: Animation | null = null;
    const cleanup = () => {
      if (motion) {
        motion.onfinish = null;
        motion.oncancel = null;
        motion.cancel();
        motion = null;
      }
      flight.remove();
      window.removeEventListener("resize", finish);
      scroll.removeEventListener("wheel", finish);
      scroll.removeEventListener("touchmove", finish);
      scroll.removeEventListener("pointerdown", finish);
      finishFlight.current = null;
    };
    const finish = () => {
      cleanup();
      setEntering(false);
    };
    window.addEventListener("resize", finish);
    // Follow-to-bottom and receipt synchronization must not cancel this flight.
    scroll.addEventListener("wheel", finish, { passive: true });
    scroll.addEventListener("touchmove", finish, { passive: true });
    scroll.addEventListener("pointerdown", finish, { passive: true });
    document.body.append(flight);
    motion = flight.animate(frames, {
      duration,
      easing: "linear",
      fill: "both",
    });
    motion.onfinish = finish;
    motion.oncancel = finish;
    finishFlight.current = finish;
    setEntering(true);
    return () => {
      cleanup();
      setEntering(false);
    };
  }, [animate]);
  return (
    <div
      ref={bubbleRef}
      className="inbox-bubble"
      data-send-enter={entering || undefined}
      onAnimationEnd={(event) => {
        if (event.target === event.currentTarget) finishFlight.current?.();
      }}
    >
      {children}
    </div>
  );
}

function InboxConversationView({
  name,
  conversation,
  attachmentSummaries,
  composer,
  seeing,
  onSeen,
  onLoadEarlier,
  onOpenTask,
  onRetry,
  onDraft,
  onSend,
}: {
  name: string;
  conversation: OpenedConversation;
  /** The page shows, the window is visible and the app is in front. */
  seeing: boolean;
  onSeen: (ids: readonly string[]) => void;
  attachmentSummaries: InboxController["attachmentSummaries"];
  composer: Composer | null;
  onLoadEarlier: () => void;
  onOpenTask: (taskId: string, message: InboxMessage) => void;
  onRetry: () => void;
  onDraft: (text: string) => void;
  onSend: () => void;
}) {
  const { t } = useI18n();
  const formats = useTimeFormats();
  const initialSent = useRef({
    key: conversation.key,
    id: conversation.lastSentMessageId,
  });
  if (initialSent.current.key !== conversation.key) {
    initialSent.current = {
      key: conversation.key,
      id: conversation.lastSentMessageId,
    };
  }
  const transcript = useRef<HTMLDivElement>(null);
  const sendOrigin = useRef<InboxSendOrigin | null>(null);
  // A sent message shows at once, until the sync brings the kept one.
  const shownMessages = useMemo(
    () => [...conversation.messages, ...conversation.echoes],
    [conversation.messages, conversation.echoes],
  );
  const lastId = shownMessages.at(-1)?.id;
  useSeenRows(transcript, seeing, conversation.messages, onSeen);
  // Keep the newest message in view as the conversation opens or grows.
  useLayoutEffect(() => {
    const scroll = transcript.current;
    if (scroll) scroll.scrollTop = scroll.scrollHeight;
  }, [conversation.key, lastId]);
  return (
    <section
      key={conversation.key}
      className="inbox-detail"
      aria-labelledby="inbox-conversation-title"
      aria-busy={conversation.loading || undefined}
    >
      <header className="inbox-detail-header">
        <InboxAvatar name={name} />
        <h1 id="inbox-conversation-title">{name}</h1>
      </header>
      <div className="inbox-transcript-scroll" ref={transcript}>
        {conversation.failure && (
          <div className="inbox-banner" role="status">
            <span>
              {conversation.failure === "forbidden"
                ? t("inbox.conversation_forbidden")
                : conversation.failure === "not_found"
                  ? t("inbox.conversation_not_found")
                  : t("inbox.conversation_failed")}
            </span>
            <Button type="button" size="sm" variant="ghost" onClick={onRetry}>
              {t("inbox.retry")}
            </Button>
          </div>
        )}
        {conversation.hasEarlier && (
          <div className="inbox-transcript-earlier">
            <Button
              type="button"
              size="sm"
              variant="ghost"
              disabled={conversation.loading}
              onClick={onLoadEarlier}
            >
              {t("inbox.load_earlier_messages")}
            </Button>
          </div>
        )}
        {conversation.loading && shownMessages.length === 0 && (
          <p className="inbox-list-note">{t("inbox.loading_messages")}</p>
        )}
        <ol className="inbox-transcript">
          {shownMessages.map((message, index) => {
            const sentAt = new Date(Number(message.sentAtMs));
            const previous = shownMessages[index - 1];
            const fresh = conversation.fresh.has(message.id);
            if (message.kind === "unavailable")
              return (
                <li
                  className="inbox-transcript-entry"
                  key={message.id}
                  data-seen-id={message.id}
                >
                  {(!previous ||
                    sentAt.toDateString() !==
                      new Date(Number(previous.sentAtMs)).toDateString()) && (
                    <div className="inbox-transcript-date">
                      <time dateTime={sentAt.toISOString()}>
                        {formats.date.format(sentAt)}
                      </time>
                    </div>
                  )}
                  <div
                    className="inbox-message"
                    data-direction="incoming"
                    data-unavailable={message.unavailableReason ?? undefined}
                  >
                    <div className="inbox-message-meta">
                      <time dateTime={sentAt.toISOString()}>
                        {formats.time.format(sentAt)}
                      </time>
                      {fresh && (
                        <Badge className="inbox-new-badge">
                          {t("inbox.new_message")}
                        </Badge>
                      )}
                    </div>
                    <p className="inbox-message-note">
                      {t(unavailableText(message.unavailableReason))}
                    </p>
                  </div>
                </li>
              );
            const startsDay =
              !previous ||
              sentAt.toDateString() !==
                new Date(Number(previous.sentAtMs)).toDateString();
            // What the user sent, to others or to themself.
            const outgoing = message.direction !== "in";
            const receipts = outgoing
              ? message.recipients.filter(
                  (recipient) => recipient.peerId !== message.fromPeerId,
                )
              : [];
            // A sent message shown early is not a row of the conversation yet.
            const kept = !conversation.echoes.includes(message);
            return (
              <li
                className="inbox-transcript-entry"
                key={message.id}
                data-seen-id={kept ? message.id : undefined}
              >
                {startsDay && (
                  <div className="inbox-transcript-date">
                    <time dateTime={sentAt.toISOString()}>
                      {formats.date.format(sentAt)}
                    </time>
                  </div>
                )}
                <div
                  className="inbox-message"
                  data-direction={outgoing ? "outgoing" : "incoming"}
                  data-linked={message.taskIds.length > 0}
                >
                  <div className="inbox-message-meta">
                    <span>
                      {outgoing ? t("inbox.sender_self") : message.fromName}
                    </span>
                    {message.fromAgent !== null && (
                      <small>
                        {t("inbox.sent_by_agent", {
                          agent: message.fromAgent,
                        })}
                      </small>
                    )}
                    <time dateTime={sentAt.toISOString()}>
                      {formats.time.format(sentAt)}
                    </time>
                    {fresh && (
                      <Badge className="inbox-new-badge">
                        {t("inbox.new_message")}
                      </Badge>
                    )}
                  </div>
                  <InboxMessageBubble
                    origin={
                      sendOrigin.current?.key === conversation.key
                        ? sendOrigin.current
                        : null
                    }
                    animate={
                      outgoing &&
                      message.id === conversation.lastSentMessageId &&
                      message.id !== initialSent.current.id
                    }
                  >
                    {message.text && <p>{message.text}</p>}
                    {message.taskIds.map((id) => (
                      <MessageAttachment
                        key={id}
                        id={id}
                        summary={attachmentSummaries.get(id)}
                        onOpen={() => onOpenTask(id, message)}
                      />
                    ))}
                  </InboxMessageBubble>
                  <ReadReceipts recipients={receipts} />
                  {message.truncated && (
                    <p className="inbox-message-note">
                      {t("inbox.message_truncated")}
                    </p>
                  )}
                </div>
              </li>
            );
          })}
        </ol>
      </div>
      {composer?.key === conversation.key && (
        <InboxComposer
          name={name}
          text={composer.text}
          sending={composer.sending}
          failure={composer.failure}
          onChange={onDraft}
          onSend={() => {
            const input = transcript.current
              ?.closest(".inbox-detail")
              ?.querySelector<HTMLTextAreaElement>(".inbox-composer textarea");
            if (input) {
              const rect = input.getBoundingClientRect();
              const style = getComputedStyle(input);
              sendOrigin.current = {
                key: conversation.key,
                x: rect.left + (parseFloat(style.paddingLeft) || 0),
                y:
                  rect.top +
                  (parseFloat(style.paddingTop) || 0) -
                  input.scrollTop,
              };
            }
            onSend();
          }}
        />
      )}
    </section>
  );
}

/**
 * The reading area: the connection state when there is nothing to read,
 * otherwise the selected conversation and its reply box.
 */
export function InboxMain({
  inbox,
  controller,
  onOpenConnectors,
}: {
  inbox: InboxView;
  controller: InboxController;
  onOpenConnectors: () => void;
}) {
  const { t } = useI18n();
  const formats = useTimeFormats();
  const retry = (
    <Button type="button" size="md" onClick={controller.retry}>
      {t("inbox.retry")}
    </Button>
  );
  const connectors = (
    <Button
      type="button"
      size="md"
      variant="secondary"
      onClick={onOpenConnectors}
    >
      {t("inbox.open_connectors")}
    </Button>
  );
  const diagnostic = inbox.diagnostic && (
    <DiagnosticDisclosure label={t("inbox.diagnostics")}>
      <pre className="feedback-notice-details">
        {inboxDiagnosticText(inbox.diagnostic, t)}
      </pre>
    </DiagnosticDisclosure>
  );
  if (inbox.state === "checking")
    return <InboxNotice title={t("inbox.checking")} />;
  if (inbox.state === "reauthorize")
    return (
      <InboxNotice
        title={t("inbox.reauthorize")}
        hint={t("inbox.reauthorize_hint")}
      >
        {retry}
        {connectors}
      </InboxNotice>
    );
  const stale = inbox.state === "unreachable";
  const storage = (inbox.storage === "full" || inbox.storage === "failed") && (
    <div className="inbox-banner" role="status" data-storage={inbox.storage}>
      <span>{t(storageText(inbox.storage))}</span>
    </div>
  );
  if (
    stale &&
    inbox.unreadTotal === null &&
    inbox.conversations.length === 0 &&
    !controller.conversation
  )
    return (
      <InboxNotice title={t("inbox.unreachable")}>
        {retry}
        {diagnostic}
      </InboxNotice>
    );
  return (
    <>
      {storage}
      {stale && (
        <div className="inbox-banner" role="status">
          <span>
            {inbox.syncedAtMs
              ? t("inbox.unreachable_stale", {
                  time: formats.dateTime.format(
                    new Date(Number(inbox.syncedAtMs)),
                  ),
                })
              : t("inbox.unreachable")}
          </span>
          <Button
            type="button"
            size="sm"
            variant="ghost"
            onClick={controller.retry}
          >
            {t("inbox.retry")}
          </Button>
          {diagnostic}
        </div>
      )}
      {controller.conversation ? (
        <InboxConversationView
          name={conversationName(
            controller.conversation.peerId,
            controller.conversation.name,
            t,
          )}
          conversation={controller.conversation}
          seeing={controller.seeing}
          onSeen={controller.markSeen}
          attachmentSummaries={controller.attachmentSummaries}
          composer={controller.composer}
          onLoadEarlier={controller.loadEarlierMessages}
          onOpenTask={(taskId, message) =>
            void controller.openTask(taskId, [], message)
          }
          onRetry={controller.retry}
          onDraft={controller.setDraft}
          onSend={() => void controller.send()}
        />
      ) : (
        <InboxNotice
          title={t("inbox.pick_conversation")}
          hint={t("inbox.pick_hint")}
        />
      )}
      <InboxTaskDialog
        task={controller.task}
        onClose={controller.closeTask}
        onOpen={controller.openNested}
        onBack={controller.back}
        onDownload={(id) => void controller.downloadFile(id)}
      />
    </>
  );
}
