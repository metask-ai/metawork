import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test, { mock } from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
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

const { act, cleanup, render, screen, fireEvent, waitFor, within } =
  await import("./renderer-testing-library.mjs");
globalThis.ResizeObserver = class {
  observe() {}
  disconnect() {}
};
dom.window.matchMedia = (media) => ({
  media,
  matches: false,
  addEventListener() {},
  removeEventListener() {},
});
if (!HTMLElement.prototype.scrollIntoView)
  HTMLElement.prototype.scrollIntoView = () => {};

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");
test.afterEach(() => cleanup());
test.after(async () => {
  await vite.close();
  dom.window.close();
});

const { Knowledge } = await vite.ssrLoadModule(
  "/src/features/knowledge/Knowledge.tsx",
);
const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
const { HostProvider } = await vite.ssrLoadModule(
  "/src/services/react/host.tsx",
);
const { AppConnection } = await vite.ssrLoadModule(
  "/src/services/connection.ts",
);

// The page runs under a HostProvider whose connection never talks to a Host.
const connections = [];
mock.method(AppConnection.prototype, "start", function () {
  connections.push(this);
  return Promise.resolve();
});
mock.method(AppConnection.prototype, "stop", async () => {});

// What src/product/knowledge.zig writes, by its own test.
const [
  spaces,
  measures,
  files,
  text,
  picture,
  ,
  refusedChange,
  removal,
  picked,
  upload,
] = readFileSync(
  new URL("../src/product/knowledge/answers.fixture", import.meta.url),
  "utf8",
)
  .trim()
  .split(/\r?\n/)
  .map((line) => JSON.parse(line));
const whole = {
  "metawork.knowledge.listSpaces": spaces,
  "metawork.knowledge.readMeasures": measures,
  "metawork.knowledge.listFiles": files,
  "metawork.knowledge.readFile": text,
  "metawork.knowledge.start": { outcome: "started" },
  "metawork.knowledge.readUpload": {
    requestId: "1",
    state: "ready",
    upload: null,
  },
};

/** The page of account 7 over a Host that answers `answers` by command. */
function page(answers, account = { state: "authenticated", accountId: "7" }) {
  const asked = [];
  const onLogin = mock.fn();
  const onUse = mock.fn();
  const client = new BridgeClient({
    bridge: {
      invoke: async (command, payload) => {
        asked.push([command.split(".").at(-1), payload]);
        const answer = answers[command];
        return "outcome" in answer
          ? answer
          : { ...answer, requestId: payload.requestId };
      },
    },
  });
  render(
    createElement(
      I18nContext.Provider,
      {
        value: {
          locale: "en-US",
          setLocale() {},
          t: (id, values) => translate("en-US", id, values),
        },
      },
      createElement(
        HostProvider,
        { client },
        createElement(Knowledge, { account, onLogin, onUse }),
      ),
    ),
  );
  const { callbacks } = connections.at(-1);
  act(() => {
    callbacks.onGeneration("1");
    callbacks.onSecurityInvalidated("1", "1");
    callbacks.onReady(true);
  });
  return {
    asked,
    onLogin,
    onUse,
    names: () =>
      asked.map(([name]) => name).filter((name) => name !== "readUpload"),
    /** What the command `name` was last sent, without what every one has. */
    last: (name) => {
      const { generation, requestId, accountId, ...rest } =
        asked.findLast(([sent]) => sent === name)?.[1] ?? {};
      assert.equal(accountId, "7");
      return rest;
    },
  };
}
const refused = (state) => ({ requestId: "1", state });

test("A space is used in a chat by its name, once a conversation can search it", async () => {
  const [own, ...others] = spaces.spaces;
  const off = { ...own, id: `${own.id.slice(0, -1)}0`, name: "Switched off" };
  const { onUse } = page({
    ...whole,
    "metawork.knowledge.listSpaces": {
      ...spaces,
      spaces: [own, { ...off, searchable: false }, ...others],
    },
  });
  const card = await screen.findByRole("article", { name: "Research" });
  fireEvent.click(within(card).getByRole("button", { name: "Use in a chat" }));
  assert.ok(
    within(screen.getByRole("article", { name: "Switched off" })).getByRole(
      "button",
      { name: "Use in a chat" },
    ).disabled,
  );
  fireEvent.click(screen.getByRole("button", { name: "Open Research" }));
  fireEvent.click(await screen.findByRole("button", { name: "Add to chat" }));
  assert.deepEqual(
    onUse.mock.calls.map((call) => call.arguments),
    [["Research"], ["Research"]],
  );
});

test("A search in a task reads as the space it searched, and opens to what the model read", async () => {
  const { decodeRunProcessPage } = await vite.ssrLoadModule(
    "/src/contracts/decode-contracts.ts",
  );
  const { ToolDetailView } = await vite.ssrLoadModule(
    "/src/features/tasks/ToolDetailView.tsx",
  );
  const { recordWords, stepText } = await vite.ssrLoadModule(
    "/src/features/tasks/process-words.ts",
  );
  // What src/product/knowledge/search.zig writes, by its own test.
  const found = readFileSync(
    new URL("../src/product/knowledge/search.fixture", import.meta.url),
    "utf8",
  )
    .trim()
    .replace('"text":"两年"', '"text":"两年","cut":true');
  const zh = (id, values) => translate("zh-CN", id, values);
  // While it runs, when it failed and when an older version wrote it.
  const results = [found, null, '{"status":"unavailable"}', "not JSON"];
  const [shown, ...others] = decodeRunProcessPage(
    {
      generation: "1",
      requestId: "1",
      state: "ready",
      securityEpoch: "1",
      revision: "1",
      total: String(results.length),
      nextAfterOrder: null,
      entries: results.map((result, index) => ({
        afterOutputCount: 0,
        bash: null,
        presentation: { kind: "knowledge", result },
        errorDetail: null,
        mcpToolName: null,
        connectorNamespace: null,
        approvalRequestId: null,
        id: `call-${index}`,
        order: String(index + 1),
        name: "SearchKnowledge",
        input: '{"kb":"01234567","query":"when"}',
        progress: "",
        content: "",
        state: result === null ? "running" : "completed",
        isError: false,
        elapsedMs: "1",
        inputTruncated: false,
        progressTruncated: false,
        contentTruncated: false,
        redacted: false,
        fileRefs: [],
      })),
    },
    "0",
  ).entries;
  assert.equal(
    stepText(recordWords(shown, new Map(), zh)),
    "查知识空间 「产品资料」",
  );
  render(
    createElement(
      I18nContext.Provider,
      { value: { locale: "zh-CN", setLocale() {}, t: zh } },
      createElement(ToolDetailView, { tool: shown, name: "step" }),
    ),
  );
  for (const text of [
    "手册.pdf · 保修 · 第 12 页",
    "两年…",
    "b.md",
    '见 "手册"',
    "还有 40 条没有列出",
  ])
    assert.ok(screen.getByText(text), text);
  assert.match(document.body.textContent, /型号: X 1\s*价格: 199/);
  for (const tool of others)
    assert.equal(stepText(recordWords(tool, new Map(), zh)), "查知识空间");
});

test("The page shows the Host's spaces, their figures and the opened space's files", async () => {
  const { last } = page(whole);
  const card = await screen.findByRole("article", { name: "Research" });
  assert.ok(within(card).getByText("Organizing"));
  assert.ok(within(card).getByText("3 materials"));
  assert.ok(await screen.findByText("2.0 KB"));
  assert.equal(screen.queryByRole("article", { name: "Handbook" }), null);
  fireEvent.click(screen.getByRole("button", { name: "Open Research" }));
  fireEvent.click(
    await screen.findByRole("button", { name: "View file a/one.pdf" }),
  );
  assert.ok(screen.getByText("First"));
  assert.equal(screen.getAllByText("2.0 KB").length, 1);
  assert.deepEqual(last("listFiles"), { spaceId: spaces.spaces[0].id });
});

test("The file looked at shows what the Host read of it, and nothing another person put in it is loaded", async () => {
  const answers = { ...whole };
  const { last } = page(answers);
  fireEvent.click(await screen.findByRole("button", { name: "Open Research" }));
  const look = async (name) =>
    fireEvent.click(
      await screen.findByRole("button", { name: `View file ${name}` }),
    );
  await look("a/one.pdf");
  assert.ok(await screen.findByRole("heading", { name: "One" }));
  assert.deepEqual(last("readFile"), {
    spaceId: spaces.spaces[0].id,
    name: "a/one.pdf",
  });

  answers["metawork.knowledge.readFile"] = {
    ...text,
    content: {
      ...text.content,
      text: "![pixel](https://example.com/pixel.png) after\nnext",
    },
  };
  await look("two.md");
  await screen.findByText(/after/);
  assert.equal(document.querySelector(".knowledge-reading-body img"), null);
  assert.equal(document.querySelectorAll(".ai-markdown br").length, 1);

  answers["metawork.knowledge.readFile"] = picture;
  await look("three.bin");
  const image = await screen.findByRole("img", { name: "three.bin" });
  assert.match(image.src, /^data:image\/gif;base64,R0lGODlh$/);

  // What cannot be shown leaves the design's own words.
  answers["metawork.knowledge.readFile"] = { ...picture, content: null };
  await look("a/one.pdf");
  assert.ok(await screen.findByText("No readable content available"));
});

test("Wiki and the graph stay closed while nothing supplies them, for the keyboard too", async () => {
  page(whole);
  fireEvent.click(await screen.findByRole("button", { name: "Open Research" }));
  const tab = (name) => screen.getByRole("tab", { name });
  await screen.findByRole("tab", { name: "Files" });
  assert.ok(tab("Wiki").disabled && tab("Graph").disabled);
  fireEvent.keyDown(tab("Files"), { key: "ArrowRight" });
  const last = screen
    .getAllByRole("tab")
    .find((item) => item.getAttribute("aria-selected") === "true");
  assert.equal(last.id, "knowledge-tab-sharing");
  fireEvent.keyDown(last, { key: "ArrowLeft" });
  assert.equal(tab("Files").getAttribute("aria-selected"), "true");
});

test("Figures the service does not give leave the list and the files alone", async () => {
  page({
    ...whole,
    "metawork.knowledge.readMeasures": refused("unavailable"),
  });
  await screen.findByRole("article", { name: "Research" });
  assert.equal(screen.getAllByText("—").length, 2);
  fireEvent.click(screen.getByRole("button", { name: "Open Research" }));
  assert.ok(await screen.findByRole("button", { name: "View file two.md" }));
});

test("A space that cannot be read shows no figure, and is no part of a sum", async () => {
  const answers = { ...whole };
  answers["metawork.knowledge.readMeasures"] = { ...measures, measures: [] };
  page(answers);
  await screen.findByRole("article", { name: "Research" });
  fireEvent.click(screen.getByRole("button", { name: /Shared with me/ }));
  const card = await screen.findByRole("article", { name: "Handbook" });
  assert.ok(within(card).getByText("— materials"));
  assert.ok(within(card).getByText("Unavailable"));
  // Nothing is left to add up.
  assert.equal(screen.getAllByText("—").length, 3);
  cleanup();

  const [own, shared] = spaces.spaces;
  page({
    ...whole,
    "metawork.knowledge.listSpaces": {
      ...spaces,
      spaces: [{ ...own, shared: true }, shared],
    },
  });
  fireEvent.click(
    await screen.findByRole("button", { name: /Shared with me/ }),
  );
  await screen.findByRole("article", { name: "Handbook" });
  assert.ok(
    document.querySelector(".knowledge-overview").textContent.includes("3"),
  );
  assert.equal(screen.queryAllByText("—").length, 0);
});

test("Nothing is asked without an account, and a first use waits for the user", async () => {
  const signedOut = page(whole, { state: "signed_out", accountId: "" });
  fireEvent.click(screen.getByRole("button", { name: "Sign in with Metask" }));
  assert.equal(signedOut.onLogin.mock.callCount(), 1);
  assert.deepEqual(signedOut.asked, []);
  cleanup();

  const answers = {
    ...whole,
    "metawork.knowledge.listSpaces": refused("not_started"),
  };
  const first = page(answers);
  const start = await screen.findByRole("button", { name: "Get started" });
  assert.deepEqual(first.names(), ["listSpaces"]);
  answers["metawork.knowledge.listSpaces"] = spaces;
  fireEvent.click(start);
  await screen.findByRole("article", { name: "Research" });
  assert.deepEqual(first.asked[1], ["start", { accountId: "7" }]);
});

test("A service out of reach is said once, and trying again asks past its memory", async () => {
  const answers = {
    ...whole,
    "metawork.knowledge.listSpaces": refused("unavailable"),
  };
  const { asked } = page(answers);
  const retry = await screen.findByRole("button", { name: "Try again" });
  assert.equal(screen.getAllByText("—").length, 3);
  answers["metawork.knowledge.listSpaces"] = spaces;
  fireEvent.click(retry);
  await screen.findByRole("article", { name: "Research" });
  assert.deepEqual(
    asked
      .filter(([name]) => name === "listSpaces")
      .map(([, payload]) => payload.fresh),
    [false, true],
  );
});

const done = {
  requestId: "1",
  state: "ready",
  change: { outcome: "done", message: null },
};
const uncertain = {
  ...done,
  change: { outcome: "uncertain", message: null },
};

test("A name the service refuses keeps the form and says why; an unanswered one is read again, not sent again", async () => {
  const answers = { ...whole, "metawork.knowledge.create": refusedChange };
  const { names, last } = page(answers);
  await screen.findByRole("article", { name: "Research" });
  fireEvent.click(
    screen.getAllByRole("button", { name: "New knowledge space" })[0],
  );
  const form = within(await screen.findByRole("dialog"));
  fireEvent.change(form.getByLabelText(/^Space name/), {
    target: { value: "Research" },
  });
  const submit = form.getByRole("button", { name: "New knowledge space" });
  fireEvent.click(submit);
  await form.findByText("Name taken");
  assert.deepEqual(last("create"), { name: "Research", description: "" });

  answers["metawork.knowledge.create"] = uncertain;
  fireEvent.click(submit);
  await screen.findByText(/it may or may not have worked/);
  assert.equal(names().filter((name) => name === "create").length, 2);
  assert.equal(names().filter((name) => name === "listSpaces").length, 3);
});

test("Deleting a space says what goes with it, and only then sends the number confirmed", async () => {
  const answers = { ...whole, "metawork.knowledge.remove": removal };
  const { asked, last } = page(answers);
  fireEvent.click(await screen.findByRole("button", { name: "Open Research" }));
  fireEvent.click(await screen.findByRole("button", { name: "More actions" }));
  fireEvent.click(
    await screen.findByRole("menuitem", { name: "Delete knowledge space" }),
  );
  await screen.findByText(/Its 3 materials.*2 people who added it/);
  assert.equal(last("remove").confirmation, null);
  answers["metawork.knowledge.remove"] = done;
  fireEvent.click(screen.getByRole("button", { name: "Confirm deletion" }));
  await waitFor(() => assert.equal(last("remove").confirmation, "1"));
  assert.equal(asked.filter(([name]) => name === "remove").length, 2);
});

test("A folder goes as one, after the user confirmed it", async () => {
  const answers = { ...whole, "metawork.knowledge.removeMaterial": done };
  const { names, last } = page(answers);
  fireEvent.click(await screen.findByRole("button", { name: "Open Research" }));
  fireEvent.click(
    await screen.findByRole("button", { name: "Delete folder a" }),
  );
  await screen.findByText(/The 1 materials in it go with it/);
  assert.ok(!names().includes("removeMaterial"));
  fireEvent.click(screen.getByRole("button", { name: "Confirm deletion" }));
  await waitFor(() =>
    assert.deepEqual(last("removeMaterial"), {
      spaceId: spaces.spaces[0].id,
      path: "a",
      folder: true,
    }),
  );
});

test("Chosen files go by the Host's numbers, and each says what came of it", async () => {
  const answers = {
    ...whole,
    "metawork.knowledge.pickMaterials": picked,
    "metawork.knowledge.beginUpload": upload,
  };
  const { last } = page(answers);
  fireEvent.click(await screen.findByRole("button", { name: "Open Research" }));
  fireEvent.click(await screen.findByRole("button", { name: "Add materials" }));
  fireEvent.click(await screen.findByRole("button", { name: "Choose folder" }));
  const dialog = within(await screen.findByRole("dialog"));
  await dialog.findByText("docs/a.pdf");
  assert.deepEqual(last("pickMaterials"), {
    folder: true,
    dropped: [],
    more: false,
  });
  // Organizing comes later.
  assert.ok(
    dialog.getByRole("button", { name: "Organize materials" }).disabled,
  );
  answers["metawork.knowledge.readUpload"] = upload;
  fireEvent.click(dialog.getByRole("button", { name: "Add materials" }));
  await screen.findByText("No such page");
  assert.ok(screen.getByText(/No reply came/));
  assert.ok(screen.getByText("Added"));
  assert.deepEqual(last("beginUpload"), {
    spaceId: spaces.spaces[0].id,
    picks: ["4"],
    links: [],
  });
});
