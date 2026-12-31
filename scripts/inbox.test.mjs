import assert from "node:assert/strict";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement, StrictMode } from "react";
import { createServer } from "vite";

const dom = new JSDOM("<!doctype html><html><body></body></html>", {
  pretendToBeVisual: true,
  url: "http://localhost/",
});
if (!dom.window.PointerEvent) dom.window.PointerEvent = dom.window.MouseEvent;

Object.assign(globalThis, {
  window: dom.window,
  document: dom.window.document,
  Node: dom.window.Node,
  NodeFilter: dom.window.NodeFilter,
  DocumentFragment: dom.window.DocumentFragment,
  Element: dom.window.Element,
  HTMLElement: dom.window.HTMLElement,
  HTMLButtonElement: dom.window.HTMLButtonElement,
  MutationObserver: dom.window.MutationObserver,
  CustomEvent: dom.window.CustomEvent,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  PointerEvent: dom.window.PointerEvent,
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});

if (!HTMLElement.prototype.hasPointerCapture)
  HTMLElement.prototype.hasPointerCapture = () => false;
if (!HTMLElement.prototype.setPointerCapture)
  HTMLElement.prototype.setPointerCapture = () => undefined;
if (!HTMLElement.prototype.releasePointerCapture)
  HTMLElement.prototype.releasePointerCapture = () => undefined;

const { cleanup, render, screen, waitFor, fireEvent, act } =
  await import("./renderer-testing-library.mjs");
const { default: userEvent } = await import("@testing-library/user-event");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const inboxModule = await vite.ssrLoadModule(
  "/src/features/inbox/MessageInbox.tsx",
);
const { decodeInboxView } = await vite.ssrLoadModule(
  "/src/contracts/decode-contracts.ts",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");
const {
  InboxMain,
  InboxSidebar,
  MessageNavigationItem,
  inboxUnread,
  useInbox,
} = inboxModule;

test.afterEach(() => cleanup());
test.after(async () => {
  await vite.close();
  dom.window.close();
});

const at = (iso) => String(Date.parse(iso));

function view(patch = {}) {
  return decodeInboxView({
    binding: "1",
    state: "ready",
    storage: "persistent",
    foreground: true,
    accountScope: null,
    unreadTotal: "3",
    syncedAtMs: at("2026-11-23T08:00:00Z"),
    conversations: [
      {
        peerId: "ann",
        username: "ann_u",
        name: "Ann",
        unread: "2",
        latest: {
          id: "12",
          direction: "in",
          preview: "Can you review?",
          sentAtMs: at("2026-11-23T08:00:00Z"),
          unavailable: null,
        },
        lastAtMs: at("2026-11-23T08:00:00Z"),
        revision: "1",
      },
      {
        peerId: "bob",
        username: "bob_u",
        name: "Bob",
        unread: "0",
        latest: {
          id: "9",
          direction: "out",
          preview: "Done",
          sentAtMs: at("2026-11-22T08:00:00Z"),
          unavailable: null,
        },
        lastAtMs: null,
        revision: "1",
      },
    ],
    conversationsLoaded: true,
    loadingConversations: false,
    hasEarlier: false,
    diagnostic: null,
    ...patch,
  });
}

function message(id, direction, text, taskIds = []) {
  return {
    id,
    kind: "message",
    unavailableReason: null,
    direction,
    fromPeerId: direction === "in" ? "ann" : "me",
    fromName: direction === "in" ? "Ann" : "Me",
    fromAgent: null,
    unread: false,
    recipients:
      direction === "in"
        ? []
        : [{ peerId: "ann", name: "Ann", read: false, readAtMs: null }],
    text,
    truncated: false,
    sentAtMs: at("2026-11-23T07:00:00Z"),
    taskIds,
  };
}

function taskView(patch = {}) {
  return {
    id: "13066",
    name: "Inbox",
    progress: "doing",
    state: null,
    path: "metawork / Inbox",
    description: "Read only",
    assignees: ["Ann"],
    createdBy: null,
    updatedAtMs: null,
    canLink: false,
    lastNote: null,
    notes: [],
    children: [],
    ...patch,
  };
}

/** A message this client cannot show: one fixed line, no content. */
function unavailable(id, reason = "invalid") {
  return {
    id,
    kind: "unavailable",
    unavailableReason: reason,
    direction: null,
    fromPeerId: null,
    fromName: null,
    fromAgent: null,
    unread: false,
    recipients: [],
    text: "",
    truncated: false,
    sentAtMs: at("2026-11-23T07:00:00Z"),
    taskIds: [],
  };
}

function fakeClient({
  pages = {},
  task,
  taskState,
  details = {},
  fileState = "opened",
  sendStates = [],
  sendGate = null,
  people = [],
  echo = null,
  markOutcomes = [],
} = {}) {
  const calls = [];
  return {
    calls,
    async sendInboxMessage(binding, peerId, text, requestKey) {
      calls.push(["send", binding, peerId, text, requestKey]);
      if (sendGate) await sendGate;
      const state = sendStates.shift() ?? "sent";
      return {
        binding,
        requestId: String(calls.length),
        state,
        message: state === "sent" ? echo : null,
      };
    },
    async listInboxPeople(binding) {
      calls.push(["people", binding]);
      return {
        binding,
        requestId: String(calls.length),
        state: "ready",
        people,
      };
    },
    async openInboxFile(binding, fileId) {
      calls.push(["file", binding, fileId]);
      return { binding, requestId: String(calls.length), state: fileState };
    },
    async retryInbox(binding) {
      calls.push(["retry", binding]);
      return { outcome: "accepted" };
    },
    async markInboxRead(binding, peerId, upToId) {
      calls.push(["mark", binding, peerId, upToId]);
      return { outcome: markOutcomes.shift() ?? "accepted" };
    },
    async loadEarlierInbox(binding) {
      calls.push(["earlier", binding]);
      return { outcome: "accepted" };
    },
    async readInboxConversation(binding, peerId, page) {
      const from =
        page.kind === "before"
          ? page.anchorId
          : page.kind === "changes"
            ? page.sinceRevision
            : null;
      calls.push(["read", binding, peerId, page.kind, from]);
      const answer = pages[`${peerId}:${page.kind}:${from}`] ?? {
        messages: [],
      };
      return {
        binding,
        requestId: String(calls.length),
        state: "ready",
        peerId,
        revision: "1",
        hasEarlier: false,
        complete: true,
        ...answer,
      };
    },
    async readInboxTask(binding, taskId) {
      calls.push(["task", binding, taskId]);
      const detail = details[taskId] ?? (task ? { task } : null);
      return {
        binding,
        requestId: String(calls.length),
        state: detail ? "ready" : (taskState ?? "failed"),
        task: null,
        file: null,
        project: null,
        ...detail,
      };
    },
  };
}

function Harness({ client, inbox, open, onOpenConnectors }) {
  const controller = useInbox(client, inbox, open, false);
  return createElement(
    "div",
    null,
    createElement(MessageNavigationItem, {
      active: open,
      unread: inboxUnread(inbox),
      onOpen() {},
    }),
    createElement(InboxSidebar, { inbox, controller }),
    createElement(InboxMain, { inbox, controller, onOpenConnectors }),
  );
}

function element(client, inbox, { open = true, onOpenConnectors } = {}) {
  return createElement(
    I18nContext.Provider,
    {
      value: {
        locale: "en-US",
        setLocale() {},
        t: (id, values) => translate("en-US", id, values),
      },
    },
    createElement(Harness, {
      client,
      inbox,
      open,
      onOpenConnectors: onOpenConnectors ?? (() => {}),
    }),
  );
}

test("the navigation badge shows the unread total only from a usable connection", async () => {
  const client = fakeClient();
  const { rerender } = render(element(client, view()));
  assert.ok(screen.getByRole("button", { name: "Messages, 3 unread" }));
  assert.equal(
    document.querySelector(".primary-navigation-label").textContent,
    "Messages",
  );
  const rows = view().conversations;
  const oneLeft = rows.map((row) => ({
    ...row,
    unread: row.peerId === "bob" ? "1" : "0",
  }));
  rerender(element(client, view({ unreadTotal: "1", conversations: oneLeft })));
  assert.equal(
    document.querySelector(".primary-navigation-unread").textContent,
    "1",
  );
  assert.equal(
    screen
      .getByRole("button", { name: "Ann" })
      .querySelector(".inbox-unread-badge"),
    null,
  );
  assert.equal(
    document.querySelector(".inbox-list-row[data-unread=true] strong")
      .textContent,
    "Bob",
  );
  rerender(
    element(
      client,
      view({
        unreadTotal: "0",
        conversations: rows.map((row) => ({ ...row, unread: "0" })),
      }),
    ),
  );
  assert.equal(document.querySelector(".inbox-unread-badge"), null);
  rerender(
    element(
      client,
      view({ state: "reauthorize", unreadTotal: null, diagnostic: null }),
    ),
  );
  assert.ok(screen.getByRole("button", { name: "Messages" }));
  assert.equal(document.querySelector(".primary-navigation-unread"), null);
});

test("each connection state says what is wrong and what can be done", async () => {
  const user = userEvent.setup({ document });
  const client = fakeClient();
  let connectors = 0;
  const { rerender } = render(
    element(
      client,
      view({ state: "checking", unreadTotal: null, conversations: [] }),
    ),
  );
  assert.ok(screen.getByText("Connecting to MetaTeam…"));

  rerender(
    element(
      client,
      view({ state: "reauthorize", unreadTotal: null, conversations: [] }),
      { onOpenConnectors: () => connectors++ },
    ),
  );
  assert.ok(screen.getByText("Reconnect MetaTeam or confirm this device"));
  await user.click(screen.getByRole("button", { name: "Open connectors" }));
  assert.equal(connectors, 1);
  const before = client.calls.filter(([kind]) => kind === "retry").length;
  await user.click(screen.getByRole("button", { name: "Retry" }));
  // Retry is the user's own: it passes every retry delay and refusal.
  assert.equal(
    client.calls.filter(([kind]) => kind === "retry").length,
    before + 1,
  );
  assert.deepEqual(client.calls.at(-1), ["retry", "1"]);

  rerender(
    element(
      client,
      view({
        state: "unreachable",
        unreadTotal: null,
        conversations: [],
        syncedAtMs: null,
        diagnostic: {
          phase: "connect",
          cause: "connect_failed",
          elapsed: "under_1s",
        },
      }),
    ),
  );
  assert.ok(screen.getByText("MetaTeam messages can't be read right now"));
  assert.ok(screen.getByText("Request details"));

  // With earlier data the list stays and a banner says how old it is.
  rerender(element(client, view({ state: "unreachable" })));
  assert.match(
    document.querySelector(".inbox-banner").textContent,
    /Showing what was read at/,
  );
  assert.ok(screen.getByRole("button", { name: "Ann, 2 unread" }));
});

test("a conversation is read from the mirror only when it is opened, and nothing polls", async (t) => {
  const timer = t.mock.method(window, "setInterval");
  const user = userEvent.setup({ document });
  const client = fakeClient({
    pages: {
      "ann:latest:null": {
        hasEarlier: true,
        messages: [
          message("10", "out", "Please look", ["13066"]),
          message("12", "in", "Can you review?"),
        ],
      },
      "ann:before:10": { messages: [message("4", "in", "Earlier note")] },
    },
    task: taskView(),
  });
  const closed = render(element(client, view(), { open: false }));
  assert.equal(client.calls.length, 0);
  closed.unmount();

  render(element(client, view()));
  assert.ok(screen.getByText("You: Done"));
  assert.ok(screen.getByText("Select a member"));
  assert.equal(client.calls.filter(([kind]) => kind === "read").length, 0);
  assert.equal(timer.mock.callCount(), 0);

  await user.click(screen.getByRole("button", { name: "Ann, 2 unread" }));
  await waitFor(() => assert.ok(screen.getByText("Please look")));
  await user.click(screen.getByRole("button", { name: "Ann, 2 unread" }));
  await waitFor(() => assert.ok(screen.getByText("Please look")));
  assert.deepEqual(
    client.calls.find(([kind]) => kind === "read"),
    ["read", "1", "ann", "latest", null],
  );

  await user.click(
    screen.getByRole("button", { name: "Load earlier messages" }),
  );
  await waitFor(() => assert.ok(screen.getByText("Earlier note")));
  assert.ok(
    client.calls.some(
      (call) => call[0] === "read" && call[3] === "before" && call[4] === "10",
    ),
  );

  await user.click(screen.getByRole("button", { name: /#13066/ }));
  await waitFor(() => assert.ok(screen.getByText("Read only")));
  assert.ok(
    screen.getByText("metawork / #13066 · In progress · Assigned to Ann"),
  );
  const more = screen.getByText("More information");
  assert.equal(more.parentElement.open, false);
  await user.click(more);
  assert.ok(screen.getByText("metawork / Inbox"));
  assert.deepEqual(
    client.calls.find(([kind]) => kind === "task"),
    ["task", "1", "13066"],
  );
});

test("the open conversation reads what changed whenever its row's revision grows, until caught up", async () => {
  const user = userEvent.setup({ document });
  const sent = message("12", "out", "Delivered yesterday");
  const confirmed = {
    ...sent,
    recipients: [
      {
        peerId: "ann",
        name: "Ann",
        read: true,
        readAtMs: at("2026-11-23T08:00:00Z"),
      },
    ],
  };
  const later = {
    ...message("15", "in", "Any update?"),
    sentAtMs: at("2026-11-23T09:00:00Z"),
  };
  const client = fakeClient({
    pages: {
      "ann:latest:null": { revision: "5", messages: [sent] },
      "ann:changes:5": { revision: "6", messages: [confirmed] },
      "ann:changes:6": { revision: "7", messages: [later] },
    },
  });
  const initial = view();
  const { rerender } = render(element(client, initial));
  await user.click(screen.getByRole("button", { name: "Ann, 2 unread" }));
  await waitFor(() => assert.ok(screen.getByText("Delivered yesterday")));
  const moved = view();
  moved.conversations[0] = { ...moved.conversations[0], revision: "7" };
  rerender(element(client, moved));
  await waitFor(() => assert.ok(screen.getByText("Any update?")));
  // A message seen again replaces the one shown: its receipt now says read.
  assert.equal(screen.getAllByText("Delivered yesterday").length, 1);
  assert.equal(
    document.querySelector(".inbox-message-receipt").dataset.read,
    "true",
  );
  assert.deepEqual(
    client.calls
      .filter(([kind]) => kind === "read")
      .map((call) => call.slice(2)),
    [
      ["ann", "latest", null],
      ["ann", "changes", "5"],
      ["ann", "changes", "6"],
    ],
  );
  // The mirror started over: the newest page is read again.
  client.readInboxConversation = async (binding, peerId, page) => {
    client.calls.push(["read", binding, peerId, page.kind, null]);
    return page.kind === "changes"
      ? {
          binding,
          requestId: "99",
          state: "ready",
          peerId,
          revision: "1",
          messages: [],
          hasEarlier: false,
          complete: false,
        }
      : {
          binding,
          requestId: "98",
          state: "ready",
          peerId,
          revision: "9",
          messages: [later],
          hasEarlier: false,
          complete: true,
        };
  };
  const reset = view();
  reset.conversations[0] = { ...reset.conversations[0], revision: "9" };
  rerender(element(client, reset));
  await waitFor(() =>
    assert.deepEqual(client.calls.at(-1).slice(2, 4), ["ann", "latest"]),
  );
  await waitFor(() =>
    assert.equal(screen.queryByText("Delivered yesterday"), null),
  );

  rerender(element(client, view({ binding: "2" })));
  await waitFor(() => assert.ok(screen.getByText("Select a member")));
});

test("unreadable messages show fixed lines and unseen rows keep their New marks", async () => {
  const user = userEvent.setup({ document });
  const client = fakeClient({
    pages: {
      "ann:latest:null": {
        messages: [
          { ...message("12", "in", "Can you review?"), unread: true },
          { ...unavailable("13"), unread: true },
          unavailable("14", "credential"),
        ],
      },
    },
  });
  render(element(client, view()));
  await user.click(screen.getByRole("button", { name: "Ann, 2 unread" }));
  await waitFor(() => assert.ok(screen.getByText("1 message can’t be shown")));
  assert.ok(
    screen.getByText("1 message contained a device credential and is hidden"),
  );
  assert.equal(document.querySelectorAll(".inbox-new-badge").length, 2);
  await user.click(screen.getByRole("button", { name: "Bob" }));
  await user.click(screen.getByRole("button", { name: "Ann, 2 unread" }));
  // No rows entered the viewport, so opening again still shows unread marks.
  await waitFor(() =>
    assert.equal(document.querySelectorAll(".inbox-new-badge").length, 2),
  );
});

test("a row whose newest message cannot be shown says so", async () => {
  const inbox = view();
  inbox.conversations[0] = {
    ...inbox.conversations[0],
    latest: {
      ...inbox.conversations[0].latest,
      direction: null,
      preview: "",
      unavailable: "invalid",
    },
  };
  render(element(fakeClient(), inbox));
  assert.ok(screen.getByText("1 message can’t be shown"));
});

test("temporary message storage stays quiet while storage failures are explained", async () => {
  const { rerender } = render(
    element(fakeClient(), view({ storage: "temporary" })),
  );
  assert.equal(document.querySelector("[data-storage]"), null);
  rerender(element(fakeClient(), view({ storage: "full" })));
  assert.ok(
    screen.getByText("This device’s disk is full; messages stopped syncing"),
  );
  rerender(element(fakeClient(), view({ storage: "failed" })));
  assert.ok(screen.getByText("The local message store isn’t available"));
  rerender(element(fakeClient(), view()));
  assert.equal(document.querySelector("[data-storage]"), null);
});

test("the conversation list asks for earlier conversations at its end", async () => {
  const user = userEvent.setup({ document });
  const client = fakeClient();
  render(element(client, view({ hasEarlier: true })));
  await user.click(
    screen.getByRole("button", { name: "Load earlier conversations" }),
  );
  assert.ok(client.calls.some(([kind]) => kind === "earlier"));
  cleanup();
  render(
    element(
      client,
      view({ conversations: [], conversationsLoaded: false, unreadTotal: "0" }),
    ),
  );
  assert.ok(screen.getByText("Loading conversations…"));
});

test("what the user sent to themself is the Me conversation", async () => {
  const user = userEvent.setup({ document });
  const note = {
    ...message("20", "self", "Remember the demo"),
    fromPeerId: "u-me",
    recipients: [],
  };
  const client = fakeClient({
    pages: { "me:latest:null": { messages: [note] } },
  });
  render(
    element(
      client,
      view({
        conversations: [
          {
            peerId: "me",
            username: "zj",
            name: "Zhu",
            unread: "0",
            latest: {
              id: "20",
              direction: "self",
              preview: "Remember the demo",
              sentAtMs: at("2026-11-23T09:00:00Z"),
              unavailable: null,
            },
            lastAtMs: null,
            revision: "1",
          },
        ],
      }),
    ),
  );
  assert.ok(screen.getByText("You: Remember the demo"));
  await user.click(screen.getByRole("button", { name: "Me" }));
  await waitFor(() => assert.ok(screen.getByRole("heading", { name: "Me" })));
  assert.deepEqual(
    client.calls.find(([kind]) => kind === "read"),
    ["read", "1", "me", "latest", null],
  );
  await waitFor(() =>
    assert.equal(
      document.querySelector(".inbox-message").dataset.direction,
      "outgoing",
    ),
  );
});

test("messages show new marks, sending agents and read receipts; unread rows show their time", async () => {
  const user = userEvent.setup({ document });
  const group = {
    ...message("30", "out", "Shipped"),
    recipients: [
      {
        peerId: "ann",
        name: "Ann",
        read: true,
        readAtMs: at("2026-11-23T07:30:00Z"),
      },
      { peerId: "bob", name: "Bob", read: false, readAtMs: null },
    ],
  };
  const client = fakeClient({
    pages: {
      "ann:latest:null": {
        messages: [
          { ...message("31", "in", "From my agent"), unread: true },
          {
            ...message("32", "in", "Automated"),
            fromAgent: "claude-code@box",
          },
          message("33", "out", "Thanks"),
          group,
        ],
      },
    },
  });
  const base = view();
  render(
    element(
      client,
      view({
        conversations: [
          ...base.conversations,
          {
            peerId: "cy",
            username: null,
            name: "Cy",
            unread: "1",
            latest: null,
            lastAtMs: at("2026-11-20T10:00:00Z"),
            revision: "0",
          },
        ],
      }),
    ),
  );
  const cy = screen.getByRole("button", { name: "Cy, 1 unread" });
  assert.equal(
    cy.querySelector("time").getAttribute("datetime"),
    "2026-11-20T10:00:00.000Z",
  );
  await user.click(screen.getByRole("button", { name: "Ann, 2 unread" }));
  await waitFor(() => assert.ok(screen.getByText("Shipped")));
  assert.equal(document.querySelectorAll(".inbox-new-badge").length, 1);
  assert.ok(screen.getByText("Sent by claude-code@box"));
  // One recipient: one status. A group: every recipient by name.
  assert.equal(
    document.querySelector(".inbox-message-receipt").textContent,
    "Unread",
  );
  const receipts = screen.getByRole("list", { name: "Read status" });
  assert.deepEqual(
    [...receipts.querySelectorAll("li")].map((item) => item.textContent),
    ["Ann: Read", "Bob: Unread"],
  );
});

test("a linked file, project or task shows its own details, opens nested items and downloads through the Host", async () => {
  const user = userEvent.setup({ document });
  const file = {
    id: "9830",
    name: "metawork-api.md",
    tag: "API",
    sizeBytes: "12034",
    mime: "text/markdown",
    description: null,
    by: "Lin",
    updatedAtMs: at("2026-11-21T03:00:00Z"),
    path: "space / metawork-api.md",
    content: "# MetaTeam messages",
    contentTruncated: false,
    downloadable: true,
  };
  const client = fakeClient({
    pages: {
      "ann:latest:null": {
        messages: [message("12", "in", "See these", ["740", "9749"])],
      },
    },
    details: {
      740: {
        project: {
          id: "740",
          name: "metawork",
          description: "Desktop app",
          path: null,
          updatedAtMs: null,
          files: [
            {
              id: "9830",
              name: "metawork-api.md",
              tag: "API",
              sizeBytes: "12034",
              mime: "text/markdown",
              by: "Lin",
              updatedAtMs: null,
            },
          ],
          filesTruncated: false,
          fileTags: [{ tag: "API", count: "1" }],
        },
      },
      9830: { file },
      9749: {
        task: taskView({
          id: "9749",
          name: "Open API",
          path: "metawork / Open API",
          state: "closed",
          createdBy: "Lin",
          lastNote: { text: "Deployed", atMs: null, by: "Lin" },
          notes: [
            { text: "Found it", atMs: null, by: "Lin" },
            { text: "Deployed", atMs: null, by: "Lin" },
          ],
          children: [{ id: "9801", name: "Write docs", progress: "todo" }],
        }),
      },
      9801: { task: taskView({ id: "9801", name: "Write docs" }) },
    },
  });
  const { rerender } = render(element(client, view()));
  await user.click(screen.getByRole("button", { name: "Ann, 2 unread" }));
  const body = await screen.findByText("See these");
  const card = body.closest(".inbox-bubble");
  const projectLink = await screen.findByRole("button", {
    name: "metawork Project #740",
  });
  assert.ok(card?.contains(projectLink));
  const taskLink = await screen.findByRole("button", {
    name: "Open API Task #9749",
  });
  assert.ok(card.contains(taskLink));
  await user.click(body);
  assert.equal(screen.queryByRole("dialog"), null);
  assert.deepEqual(
    client.calls.filter(([kind]) => kind === "task"),
    [
      ["task", "1", "740"],
      ["task", "1", "9749"],
    ],
  );

  taskLink.focus();
  await user.tab({ shift: true });
  assert.equal(document.activeElement, projectLink);
  await user.keyboard("{Enter}");
  await waitFor(() => assert.ok(screen.getByText("Desktop app")));
  assert.ok(screen.getByText("API · 1"));
  await user.click(screen.getByRole("button", { name: /metawork-api\.md/ }));
  await waitFor(() => assert.ok(screen.getByText("# MetaTeam messages")));
  assert.ok(screen.getByText("13 KB"));
  assert.ok(screen.getByText("text/markdown"));
  assert.ok(screen.getByText("space / metawork-api.md"));
  await user.click(screen.getByRole("button", { name: "Download" }));
  await waitFor(() => assert.ok(screen.getByText("Opened in your browser.")));
  assert.deepEqual(client.calls.at(-1), ["file", "1", "9830"]);
  // Back to the project the file was opened from.
  await user.click(screen.getByRole("button", { name: "Back" }));
  await waitFor(() => assert.ok(screen.getByText("Desktop app")));
  await user.keyboard("{Escape}");

  assert.ok(screen.getByRole("button", { name: /metawork Project #740/ }));
  await user.click(screen.getByRole("button", { name: /#9749/ }));
  await screen.findByText("Latest note");
  assert.ok(screen.getByText(/#9749 .* Closed .* Ann/));
  assert.equal(screen.getAllByText("Deployed").length, 1);
  const history = screen.getByText("Earlier notes (1)");
  assert.equal(history.parentElement.open, false);
  await user.click(history);
  assert.ok(history.parentElement.contains(screen.getByText("Found it")));
  await user.click(screen.getByText("Sub-tasks (1)"));
  await user.click(screen.getByRole("button", { name: /Write docs/ }));
  await waitFor(() =>
    assert.ok(screen.getByRole("heading", { name: "Write docs" })),
  );
  assert.deepEqual(client.calls.at(-1), ["task", "1", "9801"]);
  await user.keyboard("{Escape}");
  assert.ok(screen.getByRole("button", { name: "Open API Task #9749" }));
  rerender(element(client, view({ accountScope: "b".repeat(64) })));
  await user.click(screen.getByRole("button", { name: "Ann, 2 unread" }));
  await screen.findByRole("button", { name: "Open API Task #9749" });
  assert.equal(
    client.calls.filter(([kind, , id]) => kind === "task" && id === "9749")
      .length,
    3,
  );
});

for (const clicked of ["1", "2"]) {
  test(
    "opening attachment " +
      clicked +
      " while the first title is loading prioritizes the dialog",
    async () => {
      const user = userEvent.setup({ document });
      const client = fakeClient({
        pages: {
          "ann:latest:null": {
            messages: [
              message("7", "in", "Earlier", ["1"]),
              message("8", "in", "Please check", ["1", "2", "3"]),
            ],
          },
        },
        details: Object.fromEntries(
          ["1", "2", "3"].map((id) => [
            id,
            { task: taskView({ id, name: "Title " + id }) },
          ]),
        ),
      });
      const read = client.readInboxTask;
      let release;
      const gate = new Promise((resolve) => {
        release = resolve;
      });
      client.readInboxTask = async (...args) => {
        const result = await read(...args);
        if (args[1] === "1") await gate;
        return result;
      };
      const reads = () =>
        client.calls.filter(([kind]) => kind === "task").map(([, , id]) => id);
      render(element(client, view()));
      await user.click(screen.getByRole("button", { name: "Ann, 2 unread" }));
      await waitFor(() => assert.deepEqual(reads(), ["1"]));
      await user.click(
        screen.getAllByRole("button", { name: "Linked item #" + clicked })[0],
      );
      if (clicked === "2")
        await screen.findByRole("heading", { name: "Title 2" });
      release();
      await screen.findByRole("heading", { name: "Title " + clicked });
      assert.deepEqual(reads(), clicked === "1" ? ["1"] : ["1", "2"]);
      await user.keyboard("{Escape}");
      await screen.findByRole("button", { name: "Title 3 Task #3" });
      assert.equal(
        screen.getAllByRole("button", { name: "Title 1 Task #1" }).length,
        2,
      );
      assert.deepEqual(
        reads(),
        clicked === "1" ? ["1", "2", "3"] : ["1", "2", "1", "3"],
      );
    },
  );
}

test("a reply is sent once, shown at once, and retried under the same request key", async (context) => {
  const measure = HTMLElement.prototype.getBoundingClientRect;
  HTMLElement.prototype.getBoundingClientRect = function () {
    if (this.classList.contains("inbox-bubble"))
      return {
        left: 600,
        top: 300,
        right: 760,
        bottom: 344,
        width: 160,
        height: 44,
        x: 600,
        y: 300,
      };
    if (this.tagName === "TEXTAREA")
      return {
        left: 100,
        top: 500,
        right: 800,
        bottom: 580,
        width: 700,
        height: 80,
        x: 100,
        y: 500,
      };
    return measure.call(this);
  };
  context.after(() => {
    HTMLElement.prototype.getBoundingClientRect = measure;
  });
  const originalAnimate = HTMLElement.prototype.animate;
  const motions = [];
  HTMLElement.prototype.animate = function (frames, options) {
    const motion = {
      onfinish: null,
      oncancel: null,
      cancelled: false,
      cancel() {
        this.cancelled = true;
      },
    };
    motions.push({ element: this, frames, options, motion });
    return motion;
  };
  context.after(() => {
    if (originalAnimate) HTMLElement.prototype.animate = originalAnimate;
    else delete HTMLElement.prototype.animate;
  });
  const user = userEvent.setup({ document });
  let release;
  const gate = new Promise((resolve) => (release = resolve));
  const client = fakeClient({
    sendGate: gate,
    sendStates: ["failed", "sent"],
    echo: message("13", "out", "Looking now"),
    pages: {
      "ann:latest:null": { messages: [message("12", "in", "Can you review?")] },
    },
  });
  const initial = view();
  initial.conversations[0] = { ...initial.conversations[0], latest: null };
  render(createElement(StrictMode, null, element(client, initial)));
  await user.click(screen.getByRole("button", { name: "Ann, 2 unread" }));
  await waitFor(() =>
    assert.equal(document.querySelectorAll(".inbox-bubble").length, 1),
  );
  assert.equal(document.querySelector(".inbox-bubble[data-send-enter]"), null);
  const initialReadCount = client.calls.filter(
    ([kind]) => kind === "read",
  ).length;
  const box = screen.getByRole("textbox", { name: "Message Ann" });
  box.style.padding = "0px";
  const sendButton = screen.getByRole("button", { name: "Send" });
  assert.equal(sendButton.disabled, true);
  // Shift+Enter is a new line; Enter sends.
  await user.type(box, "Looking{Shift>}{Enter}{/Shift}now");
  assert.equal(box.value, "Looking\nnow");
  await user.clear(box);
  await user.type(box, "Looking now{Enter}");
  await waitFor(() =>
    assert.ok(screen.getByRole("button", { name: "Sending…" })),
  );
  // The task composer's shell: one box, the round send button in it.
  const shell = box.closest(".ai-composer");
  assert.equal(shell.dataset.state, "running");
  assert.ok(shell.querySelector("button.composer-send"));
  assert.equal(box.placeholder, "Write a message…");
  // While it is on its way nothing else is submitted.
  assert.equal(box.readOnly, true);
  await user.type(box, "{Enter}");
  assert.equal(client.calls.filter(([kind]) => kind === "send").length, 1);
  release();
  await waitFor(() =>
    assert.ok(screen.getByText(/Retrying won't send it twice/)),
  );
  const first = client.calls.find(([kind]) => kind === "send");
  assert.deepEqual(first.slice(0, 4), ["send", "1", "ann", "Looking now"]);
  assert.match(
    first[4],
    /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/,
  );
  assert.equal(box.value, "Looking now");

  await user.click(screen.getByRole("button", { name: "Retry" }));
  await waitFor(() => assert.equal(box.value, ""));
  const sends = client.calls.filter(([kind]) => kind === "send");
  assert.equal(sends.length, 2);
  assert.equal(sends[1][4], first[4]);
  // Sent: the box empties and the message shows before the sync brings
  // it; nothing is read for it.
  assert.equal(box.value, "");
  assert.equal(
    client.calls.filter(([kind]) => kind === "read").length,
    initialReadCount,
  );
  assert.equal(document.querySelector(".inbox-composer-failure"), null);
  const bubble = document.querySelector(
    '.inbox-transcript .inbox-message[data-direction="outgoing"] .inbox-bubble',
  );
  const flight = document.querySelector(".inbox-send-flight");
  assert.ok(flight);
  assert.equal(flight.getAttribute("aria-hidden"), "true");
  const activeMotion = motions.find((entry) => entry.element === flight);
  assert.ok(activeMotion);
  assert.deepEqual(activeMotion.frames[0], {
    offset: 0,
    transform: "translate3d(-500px, 200px, 0)",
  });
  assert.deepEqual(activeMotion.frames.at(-1), {
    offset: 1,
    transform: "translate3d(0px, 0px, 0)",
  });
  assert.equal(activeMotion.options.duration, 400);
  assert.ok(
    activeMotion.frames.every((frame) => !frame.transform.includes("scale")),
  );
  assert.equal(bubble.getAttribute("data-send-enter"), "true");
  const transcript = document.querySelector(".inbox-transcript-scroll");
  transcript.scrollTop = 100;
  fireEvent.scroll(transcript);
  assert.equal(document.querySelector(".inbox-send-flight"), flight);
  act(() => activeMotion.motion.onfinish());
  assert.equal(document.querySelector(".inbox-send-flight"), null);
  assert.equal(bubble.hasAttribute("data-send-enter"), false);
});

test("a refused reply is not retried as is; a changed message gets a new request key", async () => {
  const user = userEvent.setup({ document });
  const client = fakeClient({
    sendStates: ["rejected", "sent"],
    pages: {
      "ann:latest:null": { messages: [message("12", "in", "Can you review?")] },
    },
  });
  render(element(client, view()));
  await user.click(screen.getByRole("button", { name: "Ann, 2 unread" }));
  await waitFor(() =>
    assert.equal(document.querySelectorAll(".inbox-bubble").length, 1),
  );
  const box = screen.getByRole("textbox", { name: "Message Ann" });
  await user.type(box, "Hi");
  await user.click(screen.getByRole("button", { name: "Send" }));
  await waitFor(() =>
    assert.ok(
      screen.getByText(
        "MetaTeam refused this message. Change it to send again.",
      ),
    ),
  );
  assert.equal(screen.queryByRole("button", { name: "Retry" }), null);
  await user.type(box, "!");
  await user.click(screen.getByRole("button", { name: "Send" }));
  await waitFor(() => assert.equal(box.value, ""));
  const sends = client.calls.filter(([kind]) => kind === "send");
  assert.equal(sends.length, 2);
  assert.equal(sends[1][3], "Hi!");
  assert.notEqual(sends[1][4], sends[0][4]);
});

test("the searchable directory keeps recent conversations first and opens an empty chat in the same pane", async () => {
  const user = userEvent.setup({ document });
  const client = fakeClient({
    people: [
      { peerId: "cy-id", username: "cy", name: "Cy" },
      { peerId: "ann", username: "ann_u", name: "Ann" },
      { peerId: "alex-id", username: "alex", name: "Alex" },
    ],
    sendStates: ["failed", "sent"],
    echo: message("40", "out", "Hello Alex"),
  });
  const { rerender } = render(element(client, view()));
  const names = () =>
    Array.from(
      document.querySelectorAll(".inbox-list-row strong"),
      (el) => el.textContent,
    );
  await waitFor(() => assert.deepEqual(names(), ["Ann", "Bob", "Alex", "Cy"]));
  assert.equal(screen.queryByRole("dialog"), null);
  const search = screen.getByRole("searchbox", { name: "Search members" });
  await user.type(search, "ANN_U");
  assert.deepEqual(names(), ["Ann"]);
  await user.clear(search);
  await user.type(search, "unmatched");
  assert.ok(screen.getByText("No matching members."));
  await user.clear(search);
  assert.equal(client.calls.filter(([kind]) => kind === "read").length, 0);
  await user.click(screen.getByRole("button", { name: "Alex" }));
  assert.deepEqual(
    client.calls.filter(([kind]) => kind === "read"),
    [["read", "1", "alex-id", "latest", null]],
  );
  assert.deepEqual(names(), ["Ann", "Bob", "Alex", "Cy"]);
  assert.equal(document.querySelectorAll(".inbox-bubble").length, 0);
  await user.type(
    screen.getByRole("textbox", { name: "Message Alex" }),
    "Hello Alex{Enter}",
  );
  await user.click(await screen.findByRole("button", { name: "Retry" }));
  await screen.findByText("Hello Alex");
  const sends = client.calls.filter(([kind]) => kind === "send");
  assert.equal(sends.length, 2);
  assert.deepEqual(sends[0].slice(0, 4), [
    "send",
    "1",
    "alex-id",
    "Hello Alex",
  ]);
  assert.equal(sends[1][4], sends[0][4]);
  const next = view();
  next.conversations.unshift({
    ...next.conversations[0],
    peerId: "alex-id",
    username: "alex",
    name: "Alex",
    unread: "0",
  });
  rerender(element(client, next));
  assert.deepEqual(names(), ["Alex", "Ann", "Bob", "Cy"]);
  assert.equal(
    screen.getByRole("button", { name: "Alex" }).getAttribute("aria-current"),
    "true",
  );
  assert.equal(client.calls.filter(([kind]) => kind === "people").length, 1);
});

test("a directory member opens by id, and a reply goes to that id", async () => {
  const user = userEvent.setup({ document });
  const client = fakeClient({
    people: [{ peerId: "42", username: "ann2", name: "Ann" }],
    pages: {
      "42:latest:null": { messages: [message("41", "in", "Older exchange")] },
    },
  });
  render(element(client, view()));
  await user.type(screen.getByRole("searchbox"), "ann2");
  await user.click(screen.getByRole("button", { name: "Ann @ann2" }));
  await screen.findByText("Older exchange");
  await user.type(
    screen.getByRole("textbox", { name: "Message Ann" }),
    "Reply{Enter}",
  );
  assert.deepEqual(
    client.calls.filter(([kind]) => kind === "send")[0].slice(0, 4),
    ["send", "1", "42", "Reply"],
  );
});

test("leaving a conversation while it sends keeps its reply box, and the answer lands only in that attempt", async () => {
  const user = userEvent.setup({ document });
  let release;
  const gate = new Promise((resolve) => (release = resolve));
  const client = fakeClient({
    sendGate: gate,
    sendStates: ["failed", "sent"],
    pages: {
      "ann:latest:null": { messages: [message("12", "in", "Can you review?")] },
      "bob:latest:null": { messages: [message("9", "out", "Done")] },
    },
  });
  render(element(client, view()));
  await user.click(screen.getByRole("button", { name: "Ann, 2 unread" }));
  await waitFor(() =>
    assert.equal(document.querySelectorAll(".inbox-bubble").length, 1),
  );
  await user.type(screen.getByRole("textbox", { name: "Message Ann" }), "A");
  await user.keyboard("{Enter}");
  await waitFor(() =>
    assert.ok(screen.getByRole("button", { name: "Sending…" })),
  );

  // Bob's box is his own; one message is on its way, so his waits.
  await user.click(screen.getByRole("button", { name: "Bob" }));
  const bobBox = await screen.findByRole("textbox", { name: "Message Bob" });
  assert.equal(bobBox.value, "");
  await user.type(bobBox, "B{Enter}");
  await waitFor(() =>
    assert.ok(screen.getByText("Another message is still being sent.")),
  );
  assert.equal(client.calls.filter(([kind]) => kind === "send").length, 1);

  // Back with Ann: still her message, still on its way.
  await user.click(screen.getByRole("button", { name: "Ann, 2 unread" }));
  const annBox = await screen.findByRole("textbox", { name: "Message Ann" });
  assert.equal(annBox.value, "A");
  assert.equal(annBox.readOnly, true);
  release();
  await waitFor(() =>
    assert.ok(screen.getByText(/Retrying won't send it twice/)),
  );
  await user.click(screen.getByRole("button", { name: "Retry" }));
  await waitFor(() => assert.equal(annBox.value, ""));
  const sends = client.calls.filter(([kind]) => kind === "send");
  assert.equal(sends.length, 2);
  assert.deepEqual(sends[1].slice(2, 5), ["ann", "A", sends[0][4]]);
  // Bob's draft was never touched by Ann's answers.
  await user.click(screen.getByRole("button", { name: "Bob" }));
  assert.equal(
    (await screen.findByRole("textbox", { name: "Message Bob" })).value,
    "B",
  );
});

test("switching connections drops the selected member and ignores a late send answer", async () => {
  const user = userEvent.setup({ document });
  let release;
  const gate = new Promise((resolve) => (release = resolve));
  const client = fakeClient({
    sendGate: gate,
    people: [{ peerId: "bob-id", username: "bob", name: "Bob Li" }],
  });
  const { rerender } = render(element(client, view()));
  await user.click(await screen.findByRole("button", { name: /Bob Li/ }));
  await user.type(
    screen.getByRole("textbox", { name: "Message Bob Li" }),
    "Hi",
  );
  await user.click(screen.getByRole("button", { name: "Send" }));
  rerender(element(client, view({ binding: "2" })));
  await waitFor(() => assert.equal(screen.queryByRole("dialog"), null));
  release();
  await waitFor(() =>
    assert.equal(client.calls.filter(([kind]) => kind === "send").length, 1),
  );
  await new Promise((resolve) => setTimeout(resolve, 20));
  assert.ok(screen.getByText("Select a member"));
  assert.deepEqual(
    client.calls.filter(([kind]) => kind === "read"),
    [["read", "1", "bob-id", "latest", null]],
  );
});

test("a namesake remains searchable and the existing Me history has its own recipient", async () => {
  const user = userEvent.setup({ document });
  const client = fakeClient({
    people: [{ peerId: "colleague-id", username: "colleague", name: "Zhu" }],
  });
  const inbox = view();
  inbox.conversations = [
    {
      ...inbox.conversations[0],
      peerId: "me",
      name: "Zhu",
      username: "my_account",
      unread: "0",
    },
  ];
  render(element(client, inbox));
  await user.type(screen.getByRole("searchbox"), "colleague");
  assert.ok(await screen.findByRole("button", { name: "Zhu" }));
  assert.equal(screen.queryByRole("button", { name: "Me" }), null);
  await user.clear(screen.getByRole("searchbox"));
  await user.click(screen.getByRole("button", { name: "Me" }));
  await user.type(screen.getByRole("textbox", { name: "Message Me" }), "note");
  await user.click(screen.getByRole("button", { name: "Send" }));
  assert.deepEqual(client.calls.find(([kind]) => kind === "send").slice(1, 4), [
    "1",
    "me",
    "note",
  ]);
});

test("a refused task or a missing conversation is shown where it was asked for", async () => {
  const user = userEvent.setup({ document });
  const client = fakeClient({
    taskState: "forbidden",
    pages: {
      "ann:latest:null": {
        messages: [message("12", "in", "See the task", ["13066"])],
      },
      "bob:latest:null": { state: "not_found", messages: [] },
    },
  });
  render(element(client, view()));
  await user.click(screen.getByRole("button", { name: "Ann, 2 unread" }));
  await waitFor(() =>
    assert.equal(document.querySelectorAll(".inbox-bubble").length, 1),
  );
  await user.click(screen.getByRole("button", { name: /#13066/ }));
  await waitFor(() =>
    assert.ok(screen.getByText("This device may not view this task.")),
  );
  // The rest of the inbox is untouched.
  assert.equal(
    document.querySelector(".primary-navigation-unread").textContent,
    "3",
  );
  await user.keyboard("{Escape}");

  await user.click(screen.getByRole("button", { name: "Bob" }));
  await waitFor(() =>
    assert.ok(screen.getByText("MetaTeam can't find this conversation")),
  );
  assert.ok(screen.getByRole("heading", { name: "Bob" }));
  assert.ok(screen.getByRole("button", { name: "Messages, 3 unread" }));
});

test("task controls keep draft choice separate from default session and verified detail actions", async () => {
  const { InboxHandoffProvider, HandoffControls, MessageAttachment } =
    await vite.ssrLoadModule("/src/features/inbox/InboxHandoff.tsx");
  const {
    newHandoffDraft,
    matchingDrafts,
    inboxMessageBody,
    inboxMessageText,
  } = await vite.ssrLoadModule("/src/stores/handoff-drafts.ts");
  const account = "a".repeat(64),
    storeId = "c".repeat(32);
  const source = { binding: "1", account, referenced: "old", canonical: "new" };
  const drafts = [
    newHandoffDraft("1".repeat(32), source, storeId, "Review fixtures").draft,
    newHandoffDraft("2".repeat(32), source, storeId, "Review fixtures").draft,
  ];
  assert.equal(
    matchingDrafts(drafts, "b".repeat(64), storeId, "old").length,
    0,
  );
  assert.equal(
    matchingDrafts(drafts, account, "d".repeat(32), "old").length,
    0,
  );
  // Plain text: a heading that no name can add a line to, then the message.
  const quoted = inboxMessageText(
    {
      ...message("8", "in", "Part\u2028two\r\n\n> end", ["old"]),
      fromAgent: "bot\nname",
    },
    "new",
  ).split("\n");
  assert.match(quoted[0], /Agent bot name.*#new$/);
  assert.deepEqual(quoted.slice(1), ["Part", "two", "", "> end"]);
  assert.equal(inboxMessageBody(quoted.join("\n")), "Part\ntwo\n\n> end");
  assert.equal(inboxMessageBody("Ann · #new\n"), "Ann · #new\n");
  const operations = [],
    opened = [],
    resumed = [];
  let saveLink;
  let preferred = true;
  const client = {
    tasks: {
      handoffSessions: async (_binding, _account, id) => ({
        storeId,
        sessions:
          id === "other"
            ? [{ taskId: "5", preferred: true }]
            : [
                { taskId: "1", preferred },
                { taskId: "2", preferred: false },
              ],
      }),
      changeHandoff: async (...args) => {
        operations.push(args);
        await new Promise((resolve, reject) => {
          saveLink = { resolve, reject };
        });
      },
    },
  };
  const tasks = ["1", "2", "3", "4", "5"].map((id) => ({
    id,
    title: "Session " + id,
    workspaceId: "1",
    recentOrder: id,
    lifecycle: "open",
    deletionStatus: "idle",
    archived: id === "2",
    historyReadOnly: false,
  }));
  const api = {
    client,
    binding: "1",
    account,
    tasks,
    drafts,
    workspaces: [
      { id: "1", canonicalRoot: "/example", authorization: "available" },
    ],
    ids: ["old", "other"],
    revision: "1",
    onVerify() {},
    onOpen: (...args) => opened.push(args),
    onResume: (d) => resumed.push(d.operationId),
    onCreate() {},
  };
  const draw = (detail = false) =>
    createElement(
      I18nContext.Provider,
      {
        value: {
          locale: "en-US",
          t: (id, values) => translate("en-US", id, values),
        },
      },
      createElement(
        InboxHandoffProvider,
        api,
        detail
          ? createElement(HandoffControls, {
              referenced: "old",
              remoteTask: taskView({ id: "new", canLink: true }),
              message: message("8", "in", "Please review", ["old"]),
              children: createElement(
                "details",
                {},
                createElement("summary", {}, "Past updates"),
              ),
            })
          : createElement(MessageAttachment, {
              id: "old",
              onOpen() {},
            }),
      ),
    );
  const { rerender } = render(draw());
  const user = userEvent.setup({ document });
  await user.click(
    await screen.findByRole("button", {
      name: "Continue in workbench",
    }),
  );
  assert.deepEqual(opened, [["1"]]);
  assert.ok(screen.getByRole("button", { name: "Review fixtures Task #new" }));
  assert.equal(screen.queryByText(/Session 1/), null);
  assert.equal(screen.queryByRole("button", { name: "Choose session" }), null);
  assert.equal(operations.length, 0);
  assert.equal(
    screen.queryByRole("button", { name: "Start a work session" }),
    null,
  );
  preferred = false;
  api.revision = "2";
  rerender(draw());
  await user.click(
    await screen.findByRole("button", { name: "Choose session" }),
  );
  await screen.findByRole("menuitem", { name: /View history · Session 2/ });
  await user.click(screen.getByRole("menuitem", { name: "Resume draft 2" }));
  assert.deepEqual(resumed, [drafts[1].operationId]);
  api.tasks = [];
  api.drafts = [drafts[0]];
  rerender(draw());
  await user.click(await screen.findByRole("button", { name: "Resume draft" }));
  assert.deepEqual(resumed, [drafts[1].operationId, drafts[0].operationId]);
  api.tasks = tasks;
  api.drafts = drafts;
  preferred = true;
  api.revision = "3";
  rerender(draw(true));
  const past = screen.getByText("Past updates");
  await user.click(past);
  const openPicker = async () => {
    await user.click(screen.getByRole("button", { name: "Other options" }));
    await user.click(
      await screen.findByRole("menuitem", { name: /Link session/ }),
    );
    return screen.getByRole("button", { name: "Confirm link and open" });
  };
  let confirm = await openPicker();
  assert.ok(confirm.disabled);
  assert.equal(past.closest("[hidden]") !== null, true);
  const rows = screen.getAllByRole("radio");
  assert.equal(rows.length, 2);
  assert.match(rows[0].closest("label").textContent, /Session 4/);
  await user.click(rows[0]);
  const search = screen.getByRole("searchbox");
  await user.type(search, "missing");
  assert.ok(confirm.disabled);
  assert.ok(screen.getByText("No matching sessions"));
  await user.clear(search);
  await user.type(search, "/example");
  assert.equal(screen.getAllByRole("radio").length, 2);
  await user.click(screen.getByRole("radio", { name: /Session 3/ }));
  await user.click(
    screen.getByRole("button", {
      name: translate("en-US", "inbox.detail_back"),
    }),
  );
  assert.equal(past.parentElement.open, true);
  assert.equal(past.closest("[hidden]"), null);
  assert.equal(operations.length, 0);
  confirm = await openPicker();
  assert.ok(confirm.disabled);
  await user.click(screen.getByRole("radio", { name: /Session 3/ }));
  await user.click(confirm);
  assert.deepEqual(operations, [[source, storeId, "link", "3"]]);
  assert.ok(confirm.disabled);
  assert.deepEqual(opened, [["1"]]);
  saveLink.reject(new Error("failed"));
  await screen.findByRole("alert");
  assert.deepEqual(opened, [["1"]]);
  await user.click(confirm);
  saveLink.resolve();
  await waitFor(() => assert.deepEqual(opened, [["1"], ["3"]]));
});

/** Lays the transcript out: each row's box, and the scroll area's. */
function layout(rows, view = { top: 0, bottom: 400 }) {
  const scroll = document.querySelector(".inbox-transcript-scroll");
  scroll.getBoundingClientRect = () => ({
    top: view.top,
    bottom: view.bottom,
    height: view.bottom - view.top,
  });
  for (const row of document.querySelectorAll("[data-seen-id]")) {
    const box = rows[row.dataset.seenId] ?? { top: -1000, bottom: -900 };
    row.getBoundingClientRect = () => ({
      top: box.top,
      bottom: box.bottom,
      height: box.bottom - box.top,
    });
  }
  scroll.dispatchEvent(new window.Event("scroll"));
}

function marks(client) {
  return client.calls.filter(([kind]) => kind === "mark");
}

test("what is seen is marked read a moment later, through the latest row seen, and never further back", async () => {
  const user = userEvent.setup({ document });
  const client = fakeClient({
    pages: {
      "ann:latest:null": {
        messages: [
          { ...message("10", "in", "First"), unread: true },
          { ...message("11", "in", "Second"), unread: true },
          { ...message("12", "in", "Third"), unread: true },
        ],
      },
    },
  });
  render(element(client, view()));
  await user.click(screen.getByRole("button", { name: "Ann, 2 unread" }));
  await waitFor(() => assert.ok(screen.getByText("Third")));
  // Only the first two rows show.
  layout({ 10: { top: 0, bottom: 100 }, 11: { top: 100, bottom: 200 } });
  await waitFor(() =>
    assert.deepEqual(marks(client).at(-1), ["mark", "1", "ann", "11"]),
  );
  await waitFor(() =>
    assert.equal(document.querySelectorAll(".inbox-new-badge").length, 1),
  );
  assert.ok(
    screen
      .getByText("Third")
      .closest(".inbox-message")
      .querySelector(".inbox-new-badge"),
  );
  // Scrolling down shows the third: the mark moves on.
  layout({ 11: { top: 0, bottom: 100 }, 12: { top: 100, bottom: 200 } });
  await waitFor(() =>
    assert.deepEqual(marks(client).at(-1), ["mark", "1", "ann", "12"]),
  );
  await waitFor(() =>
    assert.equal(document.querySelectorAll(".inbox-new-badge").length, 0),
  );
  const count = marks(client).length;
  // Scrolling back up never moves it back.
  layout({ 10: { top: 0, bottom: 100 } });
  await new Promise((resolve) => setTimeout(resolve, 700));
  assert.equal(marks(client).length, count);
});

test("New remains while the read receipt is pending, then clears automatically on acceptance", async () => {
  const user = userEvent.setup({ document });
  const client = fakeClient({
    pages: {
      "ann:latest:null": {
        messages: [{ ...unavailable("10"), unread: true }],
      },
    },
  });
  let acknowledge;
  client.markInboxRead = (binding, peerId, upToId) => {
    client.calls.push(["mark", binding, peerId, upToId]);
    return new Promise((resolve) => {
      acknowledge = resolve;
    });
  };
  render(element(client, view()));
  await user.click(screen.getByRole("button", { name: "Ann, 2 unread" }));
  await screen.findByText("1 message can’t be shown");
  layout({ 10: { top: 0, bottom: 100 } });
  await waitFor(() => assert.equal(marks(client).length, 1));
  assert.equal(document.querySelectorAll(".inbox-new-badge").length, 1);
  await act(async () => {
    acknowledge({ outcome: "accepted" });
  });
  assert.equal(document.querySelectorAll(".inbox-new-badge").length, 0);
});

test("nothing is marked unless the page shows in front and the row is in view", async () => {
  const user = userEvent.setup({ document });
  const client = fakeClient({
    pages: {
      "ann:latest:null": {
        messages: [{ ...message("10", "in", "Hidden"), unread: true }],
      },
    },
  });
  const { rerender } = render(element(client, view({ foreground: false })));
  await user.click(screen.getByRole("button", { name: "Ann, 2 unread" }));
  await waitFor(() => assert.ok(screen.getByText("Hidden")));
  layout({ 10: { top: 0, bottom: 100 } });
  await new Promise((resolve) => setTimeout(resolve, 700));
  assert.equal(marks(client).length, 0);
  // Back in front, but the row is out of view.
  layout({ 10: { top: 500, bottom: 600 } });
  rerender(element(client, view()));
  await new Promise((resolve) => setTimeout(resolve, 700));
  assert.equal(marks(client).length, 0);
  // A long message counts once half the view is it, or its bottom shows.
  layout({ 10: { top: -1000, bottom: 250 } });
  await waitFor(() =>
    assert.deepEqual(marks(client).at(-1), ["mark", "1", "ann", "10"]),
  );
});

test("a conversation MetaTeam still counts unread is marked when seen even if nothing here is unread, placeholders included", async () => {
  const user = userEvent.setup({ document });
  const client = fakeClient({
    pages: {
      "ann:latest:null": { messages: [unavailable("20")] },
    },
    echo: message("21", "out", "Mine"),
  });
  render(element(client, view()));
  await user.click(screen.getByRole("button", { name: "Ann, 2 unread" }));
  await waitFor(() => assert.ok(screen.getByText("1 message can’t be shown")));
  layout({ 20: { top: 0, bottom: 50 } });
  await waitFor(() =>
    assert.deepEqual(marks(client).at(-1), ["mark", "1", "ann", "20"]),
  );
  // A sent message shown early is never what is marked through.
  await user.type(
    screen.getByRole("textbox", { name: "Message Ann" }),
    "Mine{Enter}",
  );
  await waitFor(() => assert.ok(screen.getByText("Mine")));
  assert.equal(document.querySelector('[data-seen-id="21"]'), null);
});

test("a mark the Host did not take goes again when the page next shows; one that took is not repeated once the count clears", async () => {
  const user = userEvent.setup({ document });
  const client = fakeClient({
    pages: {
      "ann:latest:null": {
        messages: [{ ...message("10", "in", "Once"), unread: true }],
      },
    },
    markOutcomes: ["rejected"],
  });
  const { rerender } = render(element(client, view()));
  await user.click(screen.getByRole("button", { name: "Ann, 2 unread" }));
  await waitFor(() => assert.ok(screen.getByText("Once")));
  layout({ 10: { top: 0, bottom: 100 } });
  await waitFor(() => assert.equal(marks(client).length, 1));
  await new Promise((resolve) => setTimeout(resolve, 0));
  assert.equal(document.querySelectorAll(".inbox-new-badge").length, 1);
  rerender(element(client, view({ foreground: false })));
  rerender(element(client, view()));
  await waitFor(() => assert.equal(marks(client).length, 2));
  await waitFor(() =>
    assert.equal(document.querySelectorAll(".inbox-new-badge").length, 0),
  );
  // MetaTeam no longer counts it: nothing goes again.
  rerender(
    element(
      client,
      view({
        unreadTotal: "0",
        conversations: [
          {
            peerId: "ann",
            username: "ann_u",
            name: "Ann",
            unread: "0",
            latest: {
              id: "10",
              direction: "in",
              preview: "Once",
              sentAtMs: at("2026-11-23T08:00:00Z"),
              unavailable: null,
            },
            lastAtMs: at("2026-11-23T08:00:00Z"),
            revision: "1",
          },
        ],
      }),
    ),
  );
  await new Promise((resolve) => setTimeout(resolve, 700));
  assert.equal(marks(client).length, 2);
});

test("with nothing unread here or on MetaTeam, seeing marks nothing", async () => {
  const user = userEvent.setup({ document });
  const client = fakeClient({
    pages: { "bob:latest:null": { messages: [message("9", "out", "Done")] } },
  });
  render(element(client, view()));
  await user.click(screen.getByRole("button", { name: "Bob" }));
  await waitFor(() =>
    assert.equal(document.querySelectorAll(".inbox-bubble").length, 1),
  );
  layout({ 9: { top: 0, bottom: 100 } });
  await new Promise((resolve) => setTimeout(resolve, 700));
  assert.equal(marks(client).length, 0);
});

test("a row is seen when half of it shows, when it fills half the view, or when its bottom edge is in view", () => {
  const { rowSeen } = inboxModule;
  const view = { top: 0, bottom: 400, height: 400 };
  const row = (top, bottom) => ({ top, bottom, height: bottom - top });
  assert.equal(rowSeen(row(350, 450), view), true);
  assert.equal(rowSeen(row(380, 480), view), false);
  assert.equal(rowSeen(row(-1000, 250), view), true);
  assert.equal(rowSeen(row(-1000, 100), view), true);
  assert.equal(rowSeen(row(-1000, 2000), view), true);
  assert.equal(rowSeen(row(-200, -100), view), false);
  assert.equal(rowSeen(row(500, 600), view), false);
});
