import { commands } from "@renderer/bridge/commands.ts";
import type { InboxMessage } from "@renderer/bridge/contracts.ts";
import { changed, demo } from "./state.ts";

const people = [
  { peerId: "2", username: "design-demo", name: "设计搭档（演示）" },
  { peerId: "3", username: "product-demo", name: "产品搭档（演示）" },
];
const conversations = new Map<string, InboxMessage[]>();
const sent = new Map<string, InboxMessage>();
let nextMessage = 10;

function message(peerId: string, text: string, outgoing = false): InboxMessage {
  return {
    id: String(nextMessage++),
    kind: "message",
    unavailableReason: null,
    direction: outgoing ? "out" : "in",
    fromPeerId: outgoing ? "1" : peerId,
    fromName: outgoing
      ? "Demo User"
      : (people.find((person) => person.peerId === peerId)?.name ?? "演示成员"),
    fromAgent: null,
    unread: !outgoing,
    recipients: [],
    text,
    truncated: false,
    sentAtMs: String(Date.now()),
    taskIds: [],
  };
}

export function initializeDemoInbox() {
  for (const person of people)
    conversations.set(person.peerId, [
      message(
        person.peerId,
        "这是本地消息演示，可以在这里体验会话和回复。消息不会发给真实成员。",
      ),
    ]);
  demo.inbox = {
    ...demo.inbox,
    accountScope: "demo",
    binding: "1",
    state: "ready",
    storage: "temporary",
    foreground: true,
    conversationsLoaded: true,
    loadingConversations: false,
    hasEarlier: false,
    diagnostic: null,
  };
  refresh();
}
function refresh() {
  demo.inbox.conversations = people.map((person) => {
    const messages = conversations.get(person.peerId) ?? [];
    const latest = messages.at(-1);
    return {
      ...person,
      unread: String(messages.filter((message) => message.unread).length),
      latest: latest
        ? {
            id: latest.id,
            direction: latest.direction,
            preview: latest.text,
            sentAtMs: latest.sentAtMs,
            unavailable: null,
          }
        : null,
      lastAtMs: latest?.sentAtMs ?? null,
      revision: demo.revision,
    };
  });
  demo.inbox.unreadTotal = String(
    [...conversations.values()].flat().filter((message) => message.unread)
      .length,
  );
  demo.inbox.syncedAtMs = String(Date.now());
}

export function handleDemoInbox(
  command: string,
  p: Record<string, any>,
): unknown {
  if (!command.startsWith("metawork.inbox.")) return undefined;
  const identity = {
    binding: String(p.binding),
    requestId: String(p.requestId),
  };
  if (String(p.binding) !== demo.inbox.binding)
    return { ...identity, state: "stale_binding" };
  if (command === commands.inboxListPeople)
    return { ...identity, state: "ready", people };
  if (command === commands.inboxReadConversation)
    return {
      ...identity,
      state: conversations.has(p.peerId) ? "ready" : "unknown_peer",
      peerId: p.peerId,
      revision: demo.revision,
      messages:
        p.page === "before"
          ? []
          : structuredClone(conversations.get(p.peerId) ?? []),
      hasEarlier: false,
      complete: true,
    };
  if (command === commands.inboxMarkRead) {
    const messages = conversations.get(p.peerId) ?? [];
    if (messages.some((message) => message.unread)) {
      for (const message of messages) message.unread = false;
      refresh();
      changed();
    }
    return { outcome: "accepted" };
  }
  if (command === commands.inboxSend) {
    if (!conversations.has(p.peerId))
      return { ...identity, state: "unknown_peer", message: null };
    const key = `${p.peerId}:${p.requestKey}`;
    let reply = sent.get(key);
    if (!reply) {
      reply = message(p.peerId, String(p.text), true);
      sent.set(key, reply);
      conversations.get(p.peerId)!.push(reply);
      refresh();
      changed();
    }
    return { ...identity, state: "sent", message: structuredClone(reply) };
  }
  if (command === commands.inboxReadTask)
    return {
      ...identity,
      state: "not_found",
      task: null,
      file: null,
      project: null,
    };
  if (command === commands.inboxOpenFile)
    return { ...identity, state: "unavailable" };
  return { outcome: "accepted" };
}
