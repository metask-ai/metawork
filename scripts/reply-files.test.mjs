import assert from "node:assert/strict";
import { resolveObjectURL } from "node:buffer";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";
import { JSDOM } from "jsdom";
import { createElement, Fragment } from "react";
import { createServer } from "vite";
import { previewImageCopy } from "../frontend/src/components/preview-image-copy.ts";
import { deriveTaskReadingPlan } from "../frontend/src/features/tasks/assistant-output.ts";
import { formatFileSize } from "../frontend/src/i18n/formatters.ts";
import { PreviewImagePool } from "../frontend/src/services/preview-image-pool.ts";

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
  PointerEvent: dom.window.PointerEvent,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  CSS: { escape: (value) => value },
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});
if (!HTMLElement.prototype.scrollIntoView)
  HTMLElement.prototype.scrollIntoView = () => undefined;
dom.window.HTMLMediaElement.prototype.pause = () => undefined;
// jsdom has no frames: a video has one as it loads.
Object.assign(dom.window.HTMLVideoElement.prototype, {
  requestVideoFrameCallback(read) {
    this.addEventListener("loadeddata", read, { once: true });
    return 1;
  },
  cancelVideoFrameCallback() {},
});

const { act, cleanup, fireEvent, render, screen, waitFor, within } =
  await import("./renderer-testing-library.mjs");
const { default: userEvent } = await import("@testing-library/user-event");
const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { FileMenuProvider, FileMenuScope } = await vite.ssrLoadModule(
  "/src/components/FileMenu.tsx",
);
const { FileCard } = await vite.ssrLoadModule(
  "/src/features/tasks/FileCard.tsx",
);
const { ReplyImage, ReplyImageGroup } = await vite.ssrLoadModule(
  "/src/features/tasks/ReplyImage.tsx",
);
const { ReplyVideo, ReplyVideoGroup } = await vite.ssrLoadModule(
  "/src/features/tasks/ReplyVideo.tsx",
);
const { PreviewImageView } = await vite.ssrLoadModule(
  "/src/components/PreviewImageView.tsx",
);
const { RunFiles } = await vite.ssrLoadModule(
  "/src/features/tasks/RunFiles.tsx",
);
const { fileMenuOutcome, fileTargetShown, menuFile, menuFileTarget } =
  await vite.ssrLoadModule("/src/features/tasks/reply-files.ts");
const { FilePreviewView } = await vite.ssrLoadModule(
  "/src/features/task-panel/FilePreviewView.tsx",
);
const { TaskPanel } = await vite.ssrLoadModule(
  "/src/features/task-panel/TaskPanel.tsx",
);
const { taskPanelFileTarget } = await vite.ssrLoadModule(
  "/src/features/task-panel/task-panel-state.ts",
);
const { WorkspaceFileTree } = await vite.ssrLoadModule(
  "/src/features/task-panel/WorkspaceFileTree.tsx",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");

/**
 * A picture in place shows the Host's reduced image of the file. These
 * fixtures answer it with the image a preview of the same file gives.
 */
function reducedFrom(preview) {
  if (preview.state === "ready" && preview.image)
    return {
      state: "ready",
      image: preview.image,
      source: null,
      release: preview.release ?? (() => {}),
    };
  if (preview.reason === "capacity") return { state: "capacity" };
  if (preview.state === "ready") return { state: "unsupported" };
  return preview.reason
    ? { state: preview.state, reason: preview.reason }
    : { state: preview.state };
}
const thumbnailFrom =
  (load) =>
  async (...request) =>
    reducedFrom(await load(...request));

const five = [
  "Open in default app",
  "Open folder",
  "Reference in conversation",
  "Copy path",
  "Save as…",
];
const reference = {
  kind: "reference",
  taskId: "3",
  runId: "7",
  fileReferenceId: "file-3-1-1-1",
};
const outputTarget = (outputId) => ({
  kind: "output",
  taskId: "3",
  runId: "7",
  outputId,
});
const output = (id, displayPath, values = {}) => ({
  id,
  displayPath,
  kind: "file",
  anchor: null,
  sizeBytes: "1",
  contentVersion: "0000000000000001",
  redacted: false,
  ...values,
});

function handlerFixture(values = {}) {
  const calls = [];
  return {
    calls,
    handler: {
      connected: true,
      canReference: true,
      perform: async (file, action, signal) => {
        calls.push({ target: menuFileTarget(file), action, signal });
        return null;
      },
      ...values,
    },
  };
}

function view(handler, ...children) {
  return createElement(
    I18nContext.Provider,
    {
      value: {
        locale: "en-US",
        setLocale: () => {},
        t: (id, values) => translate("en-US", id, values),
      },
    },
    createElement(
      FileMenuProvider,
      { value: handler },
      createElement(Fragment, null, ...children),
    ),
  );
}

function card(props = {}, scope = {}) {
  return createElement(
    FileMenuScope,
    scope,
    createElement(FileCard, {
      name: "report.docx",
      detail: ["2.3 MB"],
      menu: menuFile(reference, "results/report.docx"),
      ...props,
    }),
  );
}

async function openMenu(element, how = "pointer") {
  if (how === "pointer")
    await act(async () =>
      fireEvent.contextMenu(element, { clientX: 20, clientY: 30 }),
    );
  else
    await act(async () =>
      fireEvent.keyDown(
        element,
        how === "menu key"
          ? { key: "ContextMenu" }
          : { key: "F10", shiftKey: true },
      ),
    );
  return screen.findByRole("menu", { name: "File actions" });
}

async function closeMenu(menu) {
  await act(async () => fireEvent.keyDown(menu, { key: "Escape" }));
  await waitFor(() =>
    assert.ok(!screen.queryByRole("menu", { name: "File actions" })),
  );
}

const menuItems = (menu) =>
  within(menu)
    .getAllByRole("menuitem")
    .map((item) => ({
      name: item.textContent,
      disabled:
        item.getAttribute("aria-disabled") === "true" ||
        item.hasAttribute("data-disabled"),
    }));
const disabledItems = (menu) =>
  menuItems(menu)
    .filter((item) => item.disabled)
    .map((item) => item.name);

function observeVisibility() {
  const original = globalThis.IntersectionObserver;
  const observers = new Set();
  globalThis.IntersectionObserver = class {
    constructor(callback) {
      this.callback = callback;
      observers.add(this);
    }
    observe() {}
    disconnect() {
      observers.delete(this);
    }
  };
  return {
    set: (isIntersecting) =>
      act(async () => {
        for (const observer of [...observers])
          observer.callback([{ isIntersecting }]);
      }),
    restore: () => {
      if (original === undefined) delete globalThis.IntersectionObserver;
      else globalThis.IntersectionObserver = original;
    },
  };
}

test.afterEach(() => cleanup());
test.after(async () => {
  await vite.close();
  dom.window.close();
});

test("a file menu offers the same five actions in the same order and opens without asking the Host", async () => {
  const { handler, calls } = handlerFixture();
  const loads = [];
  const load = async (target) => {
    loads.push(target);
    return { state: "missing", content: "", truncated: false, redacted: false };
  };
  render(
    view(
      handler,
      card(),
      createElement(ReplyImage, {
        target: reference,
        displayPath: "generated-images/a.png",
        enabled: true,
        load,
        loadThumbnail: thumbnailFrom(load),
        onOpen: () => {},
      }),
      createElement(ReplyVideo, {
        target: reference,
        displayPath: "generated-videos/a.mp4",
        load,
      }),
    ),
  );
  await waitFor(() => assert.equal(loads.length, 2));
  for (const element of [
    screen.getByRole("group", { name: "report.docx, 2.3 MB" }),
    screen.getByRole("button", { name: "Preview generated-images/a.png" }),
    screen.getByRole("group", { name: "a.mp4" }),
  ])
    for (const how of ["pointer", "menu key", "Shift+F10"]) {
      assert.equal(element.getAttribute("aria-keyshortcuts"), "Shift+F10");
      const menu = await openMenu(element, how);
      assert.deepEqual(
        menuItems(menu).map((item) => item.name),
        five,
      );
      assert.deepEqual(disabledItems(menu), []);
      await closeMenu(menu);
    }
  // Opening a menu nine times moved nothing.
  assert.deepEqual(calls, []);
  assert.equal(loads.length, 2);
});

test("a menu greys out what cannot be done and never hides it", async () => {
  const cases = [
    { handler: { connected: false }, disabled: five },
    { handler: { canReference: false }, disabled: [five[2]] },
    { facts: { available: false }, disabled: five },
    // The Host said it does not open this file.
    { facts: { openable: false }, disabled: [five[0]] },
    // Nobody asked: the Host answers when it is chosen.
    { facts: {}, disabled: [] },
    { facts: { openable: true }, disabled: [] },
  ];
  for (const { handler: values, facts, disabled } of cases) {
    const { handler, calls } = handlerFixture(values);
    render(
      view(handler, card({ menu: menuFile(reference, "report.docx", facts) })),
    );
    const menu = await openMenu(
      screen.getByRole("group", { name: /report\.docx/ }),
    );
    assert.deepEqual(
      menuItems(menu).map((item) => item.name),
      five,
    );
    assert.deepEqual(disabledItems(menu), disabled);
    for (const item of within(menu).getAllByRole("menuitem"))
      if (disabled.includes(item.textContent))
        await act(async () => fireEvent.click(item));
    assert.deepEqual(calls, []);
    cleanup();
  }
});

test("a file without a menu opens none, and neither does one outside a connected interface", async () => {
  const { handler } = handlerFixture();
  render(view(handler, card({ menu: null })));
  const element = screen.getByRole("group", { name: /report\.docx/ });
  assert.equal(element.hasAttribute("aria-keyshortcuts"), false);
  fireEvent.contextMenu(element);
  fireEvent.keyDown(element, { key: "F10", shiftKey: true });
  assert.ok(!screen.queryByRole("menu"));
  cleanup();
  render(view(null, card()));
  fireEvent.contextMenu(screen.getByRole("group", { name: /report\.docx/ }));
  assert.ok(!screen.queryByRole("menu"));
});

test("the keyboard opens a menu on its first usable item and closing returns the focus", async () => {
  const { handler } = handlerFixture();
  render(
    view(
      handler,
      createElement(
        FileMenuScope,
        {},
        createElement(FileCard, { name: "first", detail: [], menu: null }),
        createElement(FileCard, {
          name: "report.docx",
          detail: [],
          menu: menuFile(reference, "a.bin", { openable: false }),
        }),
      ),
    ),
  );
  const element = screen.getByRole("group", { name: /report\.docx/ });
  for (const how of ["menu key", "Shift+F10"]) {
    element.focus();
    const event = new dom.window.KeyboardEvent("keydown", {
      key: how === "menu key" ? "ContextMenu" : "F10",
      shiftKey: how !== "menu key",
      bubbles: true,
      cancelable: true,
    });
    await act(async () => element.dispatchEvent(event));
    // Otherwise the platform would raise its own menu after this one.
    assert.equal(event.defaultPrevented, true);
    const menu = await screen.findByRole("menu", { name: "File actions" });
    await waitFor(() =>
      assert.equal(document.activeElement?.textContent, "Open folder"),
    );
    await closeMenu(menu);
    await waitFor(() => assert.ok(document.activeElement === element));
  }
  element.focus();
  const menu = await openMenu(element);
  await waitFor(() => assert.ok(menu.contains(document.activeElement)));
  assert.notEqual(document.activeElement?.getAttribute("role"), "menuitem");
  await closeMenu(menu);
  await waitFor(() => assert.ok(document.activeElement === element));
});

test("a menu whose file went away returns the focus to its region", async () => {
  const { handler } = handlerFixture();
  const mounted = render(view(handler, card()));
  const element = screen.getByRole("group", { name: /report\.docx/ });
  element.focus();
  const menu = await openMenu(element);
  mounted.rerender(
    view(handler, createElement(FileMenuScope, {}, "gone for now")),
  );
  await closeMenu(menu);
  await waitFor(() =>
    assert.ok(document.activeElement?.classList.contains("file-menu-scope")),
  );
});

test("every menu action names its file and reports where it was asked", async () => {
  const answers = [];
  const { handler, calls } = handlerFixture({
    perform: (file, action, signal) => {
      calls.push({ target: menuFileTarget(file), action, signal });
      return new Promise((resolve) => answers.push(resolve));
    },
  });
  render(view(handler, card()));
  const element = screen.getByRole("group", { name: /report\.docx/ });
  const actions = ["open", "reveal", "reference", "copy_path", "save"];
  for (const [index, action] of actions.entries()) {
    const menu = await openMenu(element);
    await act(async () =>
      fireEvent.click(
        within(menu).getByRole("menuitem", { name: five[index] }),
      ),
    );
    assert.deepEqual(calls.at(-1).target, reference);
    assert.equal(calls.at(-1).action, action);
    assert.equal(screen.queryByRole("status"), null);
    assert.equal(
      element.closest(".file-menu-scope").getAttribute("aria-busy"),
      "true",
    );
    // One operation at a time in a region.
    await waitFor(() => assert.ok(!screen.queryByRole("menu")));
    const busy = await openMenu(element);
    assert.deepEqual(disabledItems(busy), five);
    await closeMenu(busy);
    await act(async () =>
      answers.at(-1)(
        action === "open" ? null : { message: "outputs.state.restricted" },
      ),
    );
    if (action === "open") assert.ok(!screen.queryByRole("status"));
    else
      assert.equal(
        screen.getByRole("status").textContent,
        "This file is not currently accessible",
      );
    assert.ok(!screen.queryByRole("button", { name: "Cancel" }));
  }
  assert.equal(calls.length, actions.length);
});

test("the next file action clears an error and successful completion stays quiet", async () => {
  let fail = true;
  const { handler } = handlerFixture({
    perform: async () => {
      if (fail) throw new Error("transport");
      return fileMenuOutcome("path_copied");
    },
  });
  render(view(handler, card()));
  const element = screen.getByRole("group", { name: /report\.docx/ });
  const choose = async () => {
    const menu = await openMenu(element);
    await act(async () =>
      fireEvent.click(
        within(menu).getByRole("menuitem", { name: "Copy path" }),
      ),
    );
    await waitFor(() => assert.ok(!screen.queryByRole("menu")));
  };
  await choose();
  assert.equal(
    screen.getByRole("status").textContent,
    "File operation failed. Try again.",
  );
  fail = false;
  await choose();
  assert.equal(screen.queryByRole("status"), null);
});

test("cancelling waits for the Host, and a change of file, Task or connection drops what is in flight", async () => {
  const requests = [];
  const perform = (_file, action, signal) =>
    new Promise((resolve) => requests.push({ action, signal, resolve }));
  const { handler } = handlerFixture({ perform });
  const mounted = render(view(handler, card({}, { resetKey: "first" })));
  const choose = async (name) => {
    const menu = await openMenu(
      screen.getByRole("group", { name: /report\.docx/ }),
    );
    await act(async () =>
      fireEvent.click(within(menu).getByRole("menuitem", { name })),
    );
    await waitFor(() => assert.ok(!screen.queryByRole("menu")));
  };
  await choose("Save as…");
  await choose("Cancel");
  assert.equal(requests[0].signal.aborted, true);
  const element = screen.getByRole("group", { name: /report\.docx/ });
  const busyMenu = await openMenu(element);
  assert.deepEqual(disabledItems(busyMenu), [...five, "Cancelling…"]);
  await closeMenu(busyMenu);
  assert.equal(screen.queryByRole("status"), null);
  await act(async () => requests[0].resolve(fileMenuOutcome("saved")));
  assert.equal(
    element.closest(".file-menu-scope").getAttribute("aria-busy"),
    "false",
  );
  assert.equal(screen.queryByRole("status"), null);

  await choose("Open folder");
  mounted.rerender(view(handler, card({}, { resetKey: "second" })));
  assert.equal(requests[1].signal.aborted, true);
  assert.ok(!screen.queryByRole("status"));
  await act(async () =>
    requests[1].resolve({ message: "outputs.state.restricted" }),
  );
  assert.ok(!screen.queryByRole("status"));

  await choose("Copy path");
  mounted.rerender(
    view({ ...handler, connected: false }, card({}, { resetKey: "second" })),
  );
  assert.equal(requests[2].signal.aborted, true);
  await act(async () => requests[2].resolve(fileMenuOutcome("path_copied")));
  assert.ok(!screen.queryByRole("status"));
  mounted.rerender(view(handler, card({}, { resetKey: "second" })));
  await choose("Copy path");
  mounted.unmount();
  assert.equal(requests[3].signal.aborted, true);
});

test("a file in progress locks only its own menu; the other files of its region stay usable", async () => {
  const requests = [];
  const perform = (file, action, signal) =>
    new Promise((resolve) =>
      requests.push({ path: file.displayPath, action, signal, resolve }),
    );
  const { handler } = handlerFixture({ perform });
  render(
    view(
      handler,
      createElement(
        FileMenuScope,
        {},
        createElement(FileCard, {
          name: "report.docx",
          detail: ["2.3 MB"],
          menu: menuFile(reference, "results/report.docx"),
        }),
        createElement(FileCard, {
          name: "notes.txt",
          detail: ["1 KB"],
          menu: menuFile(
            { ...reference, fileReferenceId: "file-3-1-1-2" },
            "results/notes.txt",
          ),
        }),
      ),
    ),
  );
  const report = screen.getByRole("group", { name: /report\.docx/ });
  const notes = screen.getByRole("group", { name: /notes\.txt/ });
  // The save dialog stays open for as long as the person needs it.
  let menu = await openMenu(report);
  await act(async () =>
    fireEvent.click(within(menu).getByRole("menuitem", { name: "Save as…" })),
  );
  await waitFor(() => assert.ok(!screen.queryByRole("menu")));
  menu = await openMenu(notes);
  assert.deepEqual(disabledItems(menu), []);
  await act(async () =>
    fireEvent.click(within(menu).getByRole("menuitem", { name: "Copy path" })),
  );
  await waitFor(() => assert.ok(!screen.queryByRole("menu")));
  assert.deepEqual(
    requests.map(({ path, action }) => [path, action]),
    [
      ["results/report.docx", "save"],
      ["results/notes.txt", "copy_path"],
    ],
  );
  menu = await openMenu(report);
  assert.deepEqual(disabledItems(menu), five);
  assert.ok(within(menu).getByRole("menuitem", { name: "Cancel" }));
  await closeMenu(menu);
  await act(async () => requests[1].resolve(null));
  await act(async () => requests[0].resolve(null));
  assert.equal(
    report.closest(".file-menu-scope").getAttribute("aria-busy"),
    "false",
  );
});

test("an action's answer is said only where it is needed", () => {
  for (const state of [
    "opened",
    "revealed",
    "saved",
    "path_copied",
    "edit_prepared",
    // The Composer already says why the attachment could not be added.
    "edit_reported",
    "cancelled",
  ])
    assert.equal(fileMenuOutcome(state), null);
  // Nothing in a menu compares with a delivery.
  assert.deepEqual(fileMenuOutcome("changed"), {
    message: "outputs.state.file_changed",
  });
  for (const state of [
    "save_failed",
    "copy_failed",
    "open_unsupported",
    "open_failed",
    "missing",
    "restricted",
    "busy",
    "stale_security",
    "edit_unavailable",
  ]) {
    const outcome = fileMenuOutcome(state);
    assert.deepEqual(outcome, { message: `outputs.state.${state}` });
    for (const locale of ["zh-CN", "en-US"])
      assert.notEqual(translate(locale, outcome.message), outcome.message);
  }
  assert.equal(
    translate("zh-CN", "outputs.state.open_unsupported"),
    "这种类型的文件不能在默认应用打开，请用“打开文件夹”。",
  );
  assert.deepEqual(
    ["open", "reveal", "edit", "copy_path", "save"].map((name) =>
      translate("zh-CN", `outputs.${name}`).replace("…", ""),
    ),
    ["在默认应用打开", "打开文件夹", "在对话中引用", "复制路径", "另存为"],
  );
});

test("a file is referenced only while the interface still shows it", () => {
  const task = {
    id: "3",
    workspaceId: "2",
    runs: [
      {
        id: "7",
        outputs: [output("a", "a.md"), output("h", "", { redacted: true })],
        fileReferences: {
          links: [
            {
              id: "file-3-1-1-1",
              title: "",
              displayPath: "a.md",
              path: "a.md",
            },
          ],
          linksComplete: true,
        },
      },
    ],
    conversationOutputs: [
      { ...output("old", "old.md"), runId: "5" },
      {
        ...output("early", "generated-images/early.png", { kind: "image" }),
        runId: "5",
      },
      { ...output("gone", "", { kind: "image", redacted: true }), runId: "5" },
    ],
  };
  const workspaces = [{ id: "2", epoch: "4" }];
  // An output of a Run outside the loaded history, as the Host lists it.
  const early = { ...outputTarget("early"), runId: "5" };
  const workspace = {
    kind: "workspace",
    taskId: "3",
    workspaceId: "2",
    workspaceEpoch: "4",
    path: "a.md",
  };
  const shown = (target) => fileTargetShown(task, workspaces, target);
  for (const target of [
    reference,
    outputTarget("a"),
    { ...outputTarget("old"), runId: "5" },
    early,
    workspace,
  ]) {
    assert.equal(shown(target), true);
    assert.equal(shown({ ...target, taskId: "4" }), false);
  }
  for (const target of [
    { ...reference, fileReferenceId: "file-3-1-1-2" },
    { ...reference, runId: "8" },
    outputTarget("h"),
    outputTarget("missing"),
    { ...outputTarget("old"), runId: "6" },
    { ...early, runId: "6" },
    { ...outputTarget("gone"), runId: "5" },
    { ...workspace, workspaceEpoch: "5" },
    { ...workspace, workspaceId: "9" },
  ])
    assert.equal(shown(target), false);
});

test("file sizes read as file managers show them", () => {
  for (const [bytes, text] of [
    ["0", "0 B"],
    ["1023", "1,023 B"],
    ["1024", "1.0 KB"],
    ["52941", "51.7 KB"],
    ["1048524", "1,023.9 KB"],
    ["1048575", "1.0 MB"],
    ["2411725", "2.3 MB"],
    ["5368709120", "5.0 GB"],
    ["18446744073709551615", "16,777,216.0 TB"],
  ])
    assert.equal(formatFileSize("en-US", bytes), text);
});

function imageResource() {
  let current = true;
  return {
    expire: () => {
      current = false;
    },
    image: {
      id: "image",
      mediaType: "image/jpeg",
      width: 40,
      height: 20,
      securityEpoch: "1",
      src: "data:image/jpeg;base64,AA==",
      valid: () => true,
      current: () => current,
      subscribe: () => () => {},
      beginDecode: async () => () => {},
    },
  };
}

// A browser's image and canvas, as far as encoding one needs them.
function installImageEncoding(t, { decode, png = "png", write }) {
  const images = dom.window.HTMLImageElement.prototype;
  const canvas = dom.window.HTMLCanvasElement.prototype;
  const drawn = [];
  const originals = {
    Image: globalThis.Image,
    ClipboardItem: globalThis.ClipboardItem,
    getContext: canvas.getContext,
    toBlob: canvas.toBlob,
  };
  const writes = [];
  Object.assign(globalThis, {
    Image: dom.window.Image,
    ClipboardItem: class {
      static supports = (type) => type === "image/png";
      constructor(items) {
        this.items = items;
      }
    },
  });
  Object.defineProperty(dom.window.navigator, "clipboard", {
    configurable: true,
    value: {
      write: (items) => {
        writes.push(...items);
        return (
          write?.() ??
          Promise.all(items.flatMap((item) => Object.values(item.items)))
        );
      },
    },
  });
  images.decode = function () {
    // The displayed one is in the document; the other is being copied.
    return this.isConnected ? Promise.resolve() : decode();
  };
  Object.defineProperties(images, {
    naturalWidth: { configurable: true, get: () => 400 },
    naturalHeight: { configurable: true, get: () => 200 },
  });
  canvas.getContext = function () {
    return {
      drawImage: (image) =>
        drawn.push({
          canvas: this,
          source: image.src,
          width: this.width,
          height: this.height,
        }),
    };
  };
  canvas.toBlob = function (done, type) {
    assert.equal(type, "image/png");
    done(png && new Blob([png], { type }));
  };
  t.after(() => {
    delete dom.window.navigator.clipboard;
    delete images.decode;
    delete images.naturalWidth;
    delete images.naturalHeight;
    canvas.getContext = originals.getContext;
    canvas.toBlob = originals.toBlob;
    globalThis.Image = originals.Image;
    if (originals.ClipboardItem === undefined) delete globalThis.ClipboardItem;
    else globalThis.ClipboardItem = originals.ClipboardItem;
  });
  return { drawn, writes };
}

async function shownImage(handler, resource) {
  // The original a copy reads is the same image the cell shows here.
  const load = async () => ({
    state: "ready",
    content: "",
    truncated: false,
    redacted: false,
    image: resource.image,
    release: () => {},
  });
  const mounted = render(
    view(
      handler,
      createElement(ReplyImage, {
        target: reference,
        displayPath: "generated-images/a.jpg",
        enabled: true,
        load,
        loadThumbnail: thumbnailFrom(load),
        onOpen: () => {},
      }),
    ),
  );
  await waitFor(() =>
    assert.ok(mounted.container.querySelector("img")?.getAttribute("src")),
  );
  return {
    button: screen.getByRole("button", { name: /^Preview/ }),
    decode: () =>
      act(async () => fireEvent.load(mounted.container.querySelector("img"))),
  };
}

test("a picture alone in a reply is one square tile before and after decoding", async (t) => {
  installImageEncoding(t, { decode: async () => {} });
  const resource = imageResource();
  Object.assign(resource.image, { width: 1200, height: 2400 });
  const { button, decode } = await shownImage(
    handlerFixture().handler,
    resource,
  );
  // The tile's size is the grid's, never the picture's own proportions.
  const tile = () => {
    const tiles = document.querySelectorAll(
      ".reply-media-grid > .reply-media-tile",
    );
    assert.equal(tiles.length, 1);
    assert.ok(tiles[0].contains(button));
    assert.equal(button.getAttribute("style"), null);
  };
  tile();
  await decode();
  tile();
  // A picture alone has nothing to step through in the reply.
  assert.ok(document.querySelector(".reply-image-choice") === null);
});

test("four 180 px reply tiles fit the 760 px task column with 10 px gaps", () => {
  const css = readFileSync(
    join(process.cwd(), "frontend", "src", "index.css"),
    "utf8",
  );
  const rule = (selector) => {
    const start = css.indexOf(`\n${selector} {\n`);
    assert.ok(start >= 0, selector);
    return css.slice(start, css.indexOf("}", start));
  };
  const grid = rule(".reply-media-grid");
  assert.match(rule(":root"), /--content-measure: 760px;/);
  const content = rule(".ai-conversation-content");
  assert.match(content, /box-sizing: content-box;/);
  assert.match(content, /max-width: var\(--content-measure\);/);
  assert.match(grid, /--media-tile: 180px;/);
  assert.match(grid, /--media-gap: 10px;/);
  assert.match(grid, /--media-radius: 12px;/);
  assert.match(grid, /flex-wrap: wrap;/);
  const tile = rule(".reply-media-tile");
  // Narrower than one tile, it shrinks to the reply.
  assert.match(tile, /width: min\(var\(--media-tile\), 100%\);/);
  assert.match(tile, /aspect-ratio: 1;/);
  assert.match(
    rule(".reply-media-grid .reply-image-open img"),
    /object-fit: cover;/,
  );
  assert.match(rule(".reply-video-open canvas"), /object-fit: cover;/);
  // A placeholder only moves when motion is welcome.
  assert.match(
    css,
    /@media \(prefers-reduced-motion: reduce\) \{\n  \.reply-media-status\[data-state="generating"\] \{\n    animation: none;/,
  );
});

test("copying an image is offered first, on an image alone, once it is shown", async (t) => {
  installImageEncoding(t, { decode: async () => {} });
  const { handler, calls } = handlerFixture();
  const { button, decode } = await shownImage(handler, imageResource());
  let menu = await openMenu(button);
  assert.deepEqual(
    menuItems(menu).map((item) => item.name),
    ["Copy image", ...five],
  );
  assert.deepEqual(disabledItems(menu), ["Copy image"]);
  await closeMenu(menu);
  await decode();
  menu = await openMenu(button);
  assert.deepEqual(disabledItems(menu), []);
  await closeMenu(menu);
  assert.deepEqual(calls, []);
  cleanup();

  // Nothing to copy from what is not shown.
  render(
    view(
      handler,
      createElement(ReplyImage, {
        target: reference,
        displayPath: "a.png",
        enabled: true,
        loadThumbnail: async () => ({ state: "missing" }),
        onOpen: () => {},
      }),
      card(),
    ),
  );
  const failed = screen.getByRole("button", { name: /^Preview/ });
  menu = await openMenu(failed);
  assert.deepEqual(disabledItems(menu), ["Copy image"]);
  await closeMenu(menu);
  menu = await openMenu(screen.getByRole("group", { name: /report\.docx/ }));
  assert.deepEqual(
    menuItems(menu).map((item) => item.name),
    five,
  );
  await closeMenu(menu);
});

test("an image is copied within the click, in its own size and as PNG alone", async (t) => {
  let finishDecode;
  const { drawn, writes } = installImageEncoding(t, {
    decode: () =>
      new Promise((resolve) => {
        finishDecode = resolve;
      }),
  });
  const { handler, calls } = handlerFixture();
  const resource = imageResource();
  const { button, decode } = await shownImage(handler, resource);
  await decode();
  const menu = await openMenu(button);
  const item = within(menu).getByRole("menuitem", { name: "Copy image" });
  act(() => {
    fireEvent.click(item);
    assert.equal(writes.length, 1);
  });
  assert.deepEqual(Object.keys(writes[0].items), ["image/png"]);
  assert.equal(screen.queryByRole("status"), null);
  await act(async () => {});
  await act(async () => finishDecode());
  assert.equal(screen.queryByRole("status"), null);
  const blob = await writes[0].items["image/png"];
  assert.equal(blob.type, "image/png");
  assert.equal(drawn.length, 1);
  assert.deepEqual(
    [drawn[0].source, drawn[0].width, drawn[0].height],
    [resource.image.src, 400, 200],
  );
  // Its pixels are given back as soon as they are encoded.
  assert.deepEqual([drawn[0].canvas.width, drawn[0].canvas.height], [0, 0]);
  // Neither the Host nor its path took part.
  assert.deepEqual(calls, []);
});

test("an image let go while it is copied is copied all the same, and nothing of it stays", async (t) => {
  let finishDecode;
  const { writes } = installImageEncoding(t, {
    decode: () =>
      new Promise((resolve) => {
        finishDecode = resolve;
      }),
  });
  const made = [];
  const create = t.mock.method(URL, "createObjectURL");
  const live = () => made.filter((address) => resolveObjectURL(address));
  const pool = new PreviewImagePool();
  const { image, release, setSource } = pool.reserve({
    id: "image",
    mediaType: "image/jpeg",
    sizeBytes: 5,
    width: 40,
    height: 20,
    securityEpoch: "1",
  });
  setSource(new Blob(["bytes"], { type: "image/jpeg" }));
  const { copyImage } = previewImageCopy(image, true);
  const copied = copyImage(new AbortController().signal);
  // It scrolls out of view, or its viewer closes.
  release();
  assert.equal(image.src, "");
  made.push(...create.mock.calls.map((call) => call.result));
  assert.equal(live().length, 1);
  assert.equal(await resolveObjectURL(live()[0]).text(), "bytes");
  finishDecode();
  assert.equal(await copied, null);
  assert.equal(await (await writes[0].items["image/png"]).text(), "png");
  assert.deepEqual(live(), []);
});

test("an image that cannot be copied says why and writes nothing", async (t) => {
  const failed = "Could not copy. Try again.";
  for (const { setup, meanwhile, message } of [
    { setup: { decode: async () => Promise.reject(Error()) }, message: failed },
    { setup: { decode: async () => {}, png: null }, message: failed },
    {
      setup: {
        decode: async () => {},
        write: () => Promise.reject(new Error("refused")),
      },
      message: failed,
    },
    {
      setup: {},
      meanwhile: (resource) => resource.expire(),
      message: "Authorization changed. Check again.",
    },
    {
      setup: {},
      meanwhile: async (_resource, button) => {
        const menu = await openMenu(button);
        await act(async () =>
          fireEvent.click(
            within(menu).getByRole("menuitem", { name: "Cancel" }),
          ),
        );
      },
      message: null,
    },
  ]) {
    await t.test(message ?? "cancelled silently", async (t) => {
      let finishDecode;
      const { writes } = installImageEncoding(t, {
        decode: () =>
          new Promise((resolve) => {
            finishDecode = resolve;
          }),
        ...setup,
      });
      const { handler } = handlerFixture();
      const resource = imageResource();
      const { button, decode } = await shownImage(handler, resource);
      await decode();
      const menu = await openMenu(button);
      const settled = [];
      await act(async () => {
        fireEvent.click(
          within(menu).getByRole("menuitem", { name: "Copy image" }),
        );
        writes[0].items["image/png"].then(
          () => settled.push("written"),
          () => settled.push("refused"),
        );
      });
      if (meanwhile) {
        await meanwhile(resource, button);
        await act(async () => finishDecode());
      }
      assert.equal(screen.queryByRole("status")?.textContent ?? null, message);
      if (!setup.write) assert.deepEqual(settled, ["refused"]);
      cleanup();
    });
  }
});

const described = {
  image: {
    state: "ready",
    file: { kind: "image", sizeBytes: "10", width: 40, height: 20 },
  },
  video: { state: "ready", file: { kind: "video", sizeBytes: "20" } },
  text: {
    state: "ready",
    file: { kind: "file", sizeBytes: "1536", previewable: true },
  },
  opaque: {
    state: "ready",
    file: { kind: "file", sizeBytes: "2411725", previewable: false },
  },
};

function filesView(handler, props) {
  const load =
    props.load ??
    (async () => ({
      state: "missing",
      content: "",
      truncated: false,
      redacted: false,
    }));
  return view(
    handler,
    createElement(RunFiles, {
      taskId: "3",
      runId: "7",
      enabled: true,
      onOpen: () => {},
      ...props,
      load,
      loadThumbnail: thumbnailFrom(load),
    }),
  );
}

test("a reply shows each output by its kind at once and asks only about cards and older history", async () => {
  const { handler } = handlerFixture();
  const asked = [];
  const describe = (target, options) =>
    new Promise((resolve) => asked.push({ target, options, resolve }));
  const outputs = [
    output("text", "results/notes.md"),
    output("chart", "results/chart.png", { kind: "image" }),
    output("clip", "results/clip.mp4", { kind: "video" }),
    // From older history: no kind until the Host says what each holds.
    output("image", "results/old.txt", { kind: null }),
    output("opaque", "results/report.docx", { kind: null }),
  ];
  const mounted = render(filesView(handler, { outputs, describe }));
  const layout = () =>
    [
      ...mounted.container.querySelectorAll(
        ".reply-image, .reply-video, .file-card",
      ),
    ]
      .map((element) =>
        element.matches(".file-card")
          ? `${element.dataset.pending ? "pending" : "card"}:${element.querySelector(".file-card-name").textContent}`
          : element.className.split(" ")[0],
      )
      .join(" ");
  // What has a kind takes its place before anyone is asked.
  assert.equal(
    layout(),
    "reply-image reply-video card:notes.md pending:old.txt pending:report.docx",
  );
  const asks = ["text", "image", "opaque"];
  for (const [index, id] of asks.entries()) {
    await waitFor(() => assert.equal(asked.length, index + 1));
    assert.deepEqual(asked[index].target, outputTarget(id));
    assert.equal(asked[index].options.priority, "prefetch");
    // A card is not a preview before the Host found its file.
    assert.ok(!screen.queryByRole("button", { name: /notes\.md/ }));
    await act(async () => asked[index].resolve(described[id]));
  }
  assert.equal(asked.length, asks.length);
  // Older history joins its kind once described.
  assert.equal(
    layout(),
    "reply-image reply-image reply-video card:notes.md card:report.docx",
  );
  assert.ok(
    mounted.container.querySelector(".reply-image-group.reply-media-grid"),
  );
  assert.ok(!mounted.container.querySelector('li[aria-busy="true"]'));
  assert.ok(
    screen.getByRole("button", { name: "Preview notes.md, 1.5 KB" }) !== null,
  );
  // Described older history takes a tile like any other image.
  const old = screen.getByRole("button", { name: "Preview results/old.txt" });
  assert.ok(old.closest(".reply-media-tile"));
  assert.equal(old.getAttribute("style"), null);
});

test("a card whose file holds an MP4 by now opens it", async () => {
  const { handler } = handlerFixture();
  const opened = [];
  render(
    filesView(handler, {
      outputs: [output("text", "results/notes.md")],
      describe: async () => described.video,
      onOpen: (path) => opened.push(path),
    }),
  );
  fireEvent.click(
    await screen.findByRole("button", { name: /^Preview notes\.md/ }),
  );
  assert.deepEqual(opened, ["results/notes.md"]);
});

// The Host's reduced image of a large original: its own pixels, and the
// original's size. Synthetic, with the sizes of real wallpapers.
function reducedOf(id, width, height, source) {
  return {
    state: "ready",
    image: { ...imageResource().image, id, width, height },
    source,
    release: () => {},
  };
}

function outputsView(handler, outputs, props = {}) {
  return view(
    handler,
    createElement(RunFiles, {
      taskId: "3",
      runId: "7",
      enabled: true,
      outputs,
      onOpen: () => {},
      ...props,
    }),
  );
}

test("three wallpapers past the WebView limits read as one grid of tiles, never as cards", async () => {
  const { handler } = handlerFixture();
  const reduced = {
    uhd: reducedOf("uhd", 1024, 576, { width: 3840, height: 2160 }),
    square: reducedOf("square", 1024, 1024, { width: 6016, height: 6016 }),
    heavy: reducedOf("heavy", 1024, 1024, { width: 6016, height: 6016 }),
  };
  const asked = [];
  const mounted = render(
    outputsView(
      handler,
      Object.keys(reduced).map((id) =>
        output(id, `wallpapers/${id}.jpg`, { kind: "image" }),
      ),
      {
        describe: async (target) => {
          asked.push(target);
          return described.opaque;
        },
        load: async () => assert.fail("a reply shows the reduced images"),
        loadThumbnail: async (target) => reduced[target.outputId],
      },
    ),
  );
  await waitFor(() =>
    assert.equal(
      mounted.container.querySelectorAll(".reply-media-tile img").length,
      3,
    ),
  );
  const grid = mounted.container.querySelector(".reply-media-grid");
  assert.ok(grid !== null, "one grid");
  assert.equal(grid.querySelectorAll(".reply-media-tile").length, 3);
  assert.ok(mounted.container.querySelector(".file-card") === null, "no card");
  assert.deepEqual(asked, []);
  // Every tile is the same square, whatever the picture's proportions.
  assert.deepEqual(
    [...grid.querySelectorAll(".reply-image-open")].map((button) =>
      button.getAttribute("style"),
    ),
    [null, null, null],
  );
});

test("two generated and two presented images of a reply share one grid, one tile, one viewer and one menu", async () => {
  const { handler } = handlerFixture();
  const paths = [
    "generated-images/one.png",
    "downloads/one.jpg",
    "generated-images/two.png",
    "downloads/two.jpg",
  ];
  const outputs = paths.map((path, index) =>
    output(String(index + 1), path, { kind: "image" }),
  );
  const original = {
    state: "ready",
    content: "",
    truncated: false,
    redacted: false,
    image: imageResource().image,
    release: () => {},
  };
  const mounted = render(
    outputsView(handler, outputs, {
      describe: async () => assert.fail("an image is what its record says"),
      load: async () => original,
      loadThumbnail: async (target) =>
        reducedOf(target.outputId, 1024, 768, { width: 4096, height: 3072 }),
    }),
  );
  await waitFor(() =>
    assert.equal(
      mounted.container.querySelectorAll(".reply-media-tile img").length,
      4,
    ),
  );
  assert.equal(
    mounted.container.querySelectorAll(".reply-media-grid").length,
    1,
  );
  const buttons = [...mounted.container.querySelectorAll(".reply-image-open")];
  // In the order of their places, whatever made them.
  assert.deepEqual(
    buttons.map((button) => button.getAttribute("aria-label")),
    paths.map((path) => `Preview ${path}`),
  );
  // The same tile for each.
  assert.deepEqual(
    buttons.map((button) => [
      button.getAttribute("style"),
      button.closest(".reply-media-tile") !== null,
    ]),
    buttons.map(() => [null, true]),
  );
  // The same menu for each.
  const menus = [];
  for (const button of buttons) {
    const menu = await openMenu(button);
    menus.push(JSON.stringify(menuItems(menu)));
    await closeMenu(menu);
  }
  assert.equal(new Set(menus).size, 1);
  // One viewer steps through all four, from any of them.
  for (const index of [0, 3]) {
    await act(async () => fireEvent.click(buttons[index]));
    const dialog = await screen.findByRole("dialog");
    assert.equal(
      dialog.querySelectorAll("button.reply-image-choice").length,
      4,
    );
    assert.equal(
      dialog
        .querySelectorAll("button.reply-image-choice")
        [index].getAttribute("aria-pressed"),
      "true",
    );
    await act(async () => fireEvent.keyDown(dialog, { key: "Escape" }));
    await waitFor(() => assert.ok(screen.queryByRole("dialog") === null));
  }
  // The reply itself has nothing to step through.
  assert.ok(mounted.container.querySelector(".reply-image-choice") === null);
});

test("an image the Host will not show in place becomes a card there, and says why", async () => {
  const { handler } = handlerFixture();
  const answers = {
    huge: { state: "unsupported", reason: "image_limit" },
    moving: { state: "unsupported", reason: "animated_image" },
    // What it holds now is not an image at all: it is simply a file.
    changed: { state: "unsupported" },
    fine: reducedOf("fine", 1024, 768, null),
  };
  const asked = [];
  let holds = described.opaque;
  const describe = async (target) => {
    asked.push(target.outputId);
    return holds;
  };
  const load = async () => assert.fail("no viewer was opened");
  const loadThumbnail = async (target) => answers[target.outputId];
  const reply = (versions = {}) =>
    outputsView(
      handler,
      Object.keys(answers).map((id) =>
        output(id, `pictures/${id}.png`, {
          kind: "image",
          open: "default_app",
          contentVersion: versions[id] ?? "0000000000000001",
        }),
      ),
      { describe, load, loadThumbnail },
    );
  const mounted = render(reply());
  const why = (reason) =>
    `, ${translate("en-US", `file_preview.state.${reason}`)}`;
  for (const [id, reason] of [
    ["huge", why("image_limit")],
    ["moving", why("animated_image")],
    ["changed", ""],
  ]) {
    const card = await screen.findByRole("group", {
      name: `${id}.png, 2.3 MB${reason}`,
    });
    // In its own place in the strip, with its menu.
    const tiles = [...mounted.container.querySelectorAll(".reply-media-tile")];
    assert.equal(
      tiles.findIndex((tile) => tile.contains(card)),
      Object.keys(answers).indexOf(id),
    );
    const menu = await openMenu(card);
    assert.deepEqual(disabledItems(menu), []);
    await closeMenu(menu);
  }
  assert.deepEqual([...asked].sort(), ["changed", "huge", "moving"]);
  assert.equal(
    mounted.container.querySelectorAll(".reply-media-tile img").length,
    1,
  );
  // Other content that is not shown in place either has its own size.
  asked.length = 0;
  holds = described.text;
  mounted.rerender(reply({ huge: "0000000000000002" }));
  await screen.findByRole("group", {
    name: `huge.png, 1.5 KB${why("image_limit")}`,
  });
  assert.deepEqual(asked, ["huge"]);
});

test("a reply keeps its files while they cannot be read and asks again when one is delivered again", async () => {
  const { handler } = handlerFixture();
  const asked = [];
  const describe = async (target) => {
    asked.push(target.outputId);
    return described[target.outputId];
  };
  // A video from older history is one once the Host said so.
  const outputs = [
    output("video", "clip.mp4", { kind: null }),
    output("text", "notes.md"),
  ];
  const mounted = render(filesView(handler, { outputs, describe }));
  await waitFor(() =>
    assert.ok(mounted.container.querySelector(".reply-video")),
  );
  assert.deepEqual(asked, ["video", "text"]);
  mounted.rerender(filesView(handler, { outputs, describe, enabled: false }));
  // No player without a connection, but still the file.
  assert.ok(!mounted.container.querySelector(".reply-video"));
  assert.ok(screen.getByRole("group", { name: "clip.mp4, 20 B" }));
  assert.ok(screen.getByRole("group", { name: "notes.md, 1.5 KB" }));
  mounted.rerender(filesView(handler, { outputs, describe }));
  await waitFor(() =>
    assert.ok(mounted.container.querySelector(".reply-video")),
  );
  await waitFor(() => assert.equal(asked.length, 4));
  // The same content again is the same question, wherever it is shown now.
  mounted.rerender(
    filesView(handler, {
      outputs: outputs.map((item) => ({
        ...item,
        anchor: { afterOutputCount: 1, presentationOrder: "9" },
      })),
      describe,
    }),
  );
  await act(async () => {});
  assert.equal(asked.length, 4);
  // Other content is another one, though it is as long, and only for its file.
  for (const id of ["text", "video"]) {
    outputs.find((item) => item.id === id).contentVersion = "0000000000000002";
    mounted.rerender(
      filesView(handler, {
        outputs: outputs.map((item) => ({ ...item })),
        describe,
      }),
    );
    await act(async () => {});
    assert.equal(asked.at(-1), id);
  }
  assert.equal(asked.length, 6);
});

test("a picture whose file was found under another name is read again, and only then", async (t) => {
  installImageEncoding(t, { decode: async () => {} });
  const { handler } = handlerFixture();
  let found = false;
  let reads = 0;
  const loadThumbnail = async () => {
    reads++;
    return found
      ? { state: "ready", image: resized("menu", null), release: () => {} }
      : { state: "missing" };
  };
  const group = (displayPath) =>
    view(
      handler,
      createElement(ReplyImageGroup, {
        items: [
          {
            target: outputTarget("a"),
            displayPath,
            contentVersion: "0000000000000001",
          },
        ],
        enabled: true,
        load: async () => ({ state: "missing" }),
        loadThumbnail,
      }),
    );
  const mounted = render(group("image-1.png"));
  await waitFor(() =>
    assert.match(mounted.container.textContent, /no longer available/),
  );
  await act(async () => mounted.rerender(group("image-1.png")));
  assert.equal(reads, 1);
  // The turn that ended followed the file: the content is the same.
  found = true;
  await act(async () => mounted.rerender(group("menu-1.png")));
  await waitFor(() =>
    assert.ok(mounted.container.querySelector(".reply-media-tile img")),
  );
  assert.equal(reads, 2);
  assert.doesNotMatch(mounted.container.textContent, /no longer available/);
});

test("each available reply file opens its panel directly even when its contents cannot be previewed", async () => {
  const { handler, calls } = handlerFixture();
  const opened = [];
  const asked = [];
  const outputs = [
    output("text", "results/notes.md", { updated: true }),
    output("opaque", "results/report.docx"),
  ];
  const props = {
    outputs,
    describe: async (target) => {
      asked.push(target);
      return described[target.outputId];
    },
    load: async () => assert.fail("a card loads nothing"),
    onOpen: (path, opener) => opened.push({ path, opener }),
  };
  const mounted = render(filesView(handler, props));
  const button = await screen.findByRole("button", {
    name: "Preview notes.md, 1.5 KB, File changed during this turn",
  });
  assert.equal(button.hasAttribute("aria-haspopup"), false);
  fireEvent.click(button);
  assert.deepEqual(opened, [{ path: "results/notes.md", opener: button }]);

  const report = screen.getByRole("button", {
    name: "Preview report.docx, 2.3 MB",
  });
  assert.equal(report.hasAttribute("aria-haspopup"), false);
  const before = asked.length;
  const user = userEvent.setup({ document: dom.window.document });
  await user.click(report);
  assert.deepEqual(opened.slice(1), [
    { path: "results/report.docx", opener: report },
  ]);
  await user.keyboard("{Enter} ");
  assert.equal(opened.length, 4);
  assert.equal(asked.length, before);
  assert.deepEqual(calls, []);
  for (const how of ["pointer", "Shift+F10"]) {
    const menu = await openMenu(report, how);
    // The Host has no external opener for this delivery.
    assert.deepEqual(disabledItems(menu), [five[0]]);
    await closeMenu(menu);
  }
  assert.equal(opened.length, 4);
  assert.deepEqual(calls, []);

  // Nothing is previewed while the Workspace cannot be browsed.
  mounted.rerender(filesView(handler, { ...props, onOpen: undefined }));
  assert.ok(!screen.queryByRole("button", { name: /Preview/ }));
  assert.ok(
    screen.getByRole("group", {
      name: "notes.md, 1.5 KB, File changed during this turn",
    }),
  );
  const unavailable = screen.getByRole("group", {
    name: "report.docx, 2.3 MB",
  });
  assert.equal(unavailable.tabIndex, 0);
  await user.click(unavailable);
  await user.keyboard("{Enter} ");
  assert.equal(opened.length, 4);
  assert.equal(asked.length, before);
});

test("a file that cannot be reached says why in place of its size and greys its menu", async () => {
  const { handler } = handlerFixture();
  const states = {
    missing: "File is no longer available",
    restricted: "This file is not currently accessible",
    changing: "The file is changing",
    error: "This file cannot be read right now",
    thrown: "This file cannot be read right now",
  };
  const outputs = Object.keys(states).map((state) =>
    output(state, `${state}.md`, { open: "default_app" }),
  );
  render(
    filesView(handler, {
      outputs: [...outputs, output("hidden", "", { redacted: true })],
      describe: async (target) => {
        if (target.outputId === "thrown") throw new Error("transport");
        return { state: target.outputId, file: null };
      },
    }),
  );
  for (const [state, reason] of Object.entries(states)) {
    const element = await screen.findByRole("group", {
      name: `${state}.md, ${reason}`,
    });
    const menu = await openMenu(element);
    assert.deepEqual(disabledItems(menu), five);
    await closeMenu(menu);
  }
  // A hidden path has no name to show and no file to act on.
  const hidden = screen.getByRole("group", { name: "File path hidden" });
  fireEvent.contextMenu(hidden);
  assert.ok(!screen.queryByRole("menu"));
  assert.equal(hidden.hasAttribute("aria-keyshortcuts"), false);
});

test("a reply asks again when it comes back into view and keeps its arrangement until it knows better", async () => {
  const visibility = observeVisibility();
  try {
    const { handler } = handlerFixture();
    const asked = [];
    const describe = (target, options) =>
      new Promise((resolve) => asked.push({ target, options, resolve }));
    const outputs = [output("text", "notes.md"), output("opaque", "a.docx")];
    const mounted = render(filesView(handler, { outputs, describe }));
    assert.equal(asked.length, 0);
    await visibility.set(true);
    await act(async () => asked[0].resolve(described.text));
    // Leaving drops what is in flight, and what was not yet complete.
    await visibility.set(false);
    assert.equal(asked[1].options.signal.aborted, true);
    await act(async () => asked[1].resolve(described.opaque));
    assert.equal(
      mounted.container.querySelectorAll('li[aria-busy="true"]').length,
      2,
    );
    await visibility.set(true);
    await act(async () => asked[2].resolve(described.text));
    await act(async () => asked[3].resolve(described.opaque));
    const button = screen.getByRole("button", {
      name: "Preview notes.md, 1.5 KB",
    });
    button.focus();
    await visibility.set(false);
    await visibility.set(true);
    assert.equal(asked.length, 5);
    assert.ok(
      screen.getByRole("button", { name: "Preview notes.md, 1.5 KB" }) ===
        button,
    );
    // The content changed, but the same card still opens the file.
    await act(async () => asked[4].resolve(described.opaque));
    await act(async () => asked[5].resolve(described.opaque));
    assert.ok(
      document.activeElement ===
        screen.getByRole("button", { name: "Preview notes.md, 2.3 MB" }),
    );
    // Losing access changes the button to a group without losing focus.
    await visibility.set(false);
    await visibility.set(true);
    await act(async () => asked[6].resolve({ state: "missing", file: null }));
    await act(async () => asked[7].resolve(described.opaque));
    assert.ok(
      document.activeElement ===
        screen.getByRole("group", {
          name: "notes.md, File is no longer available",
        }),
    );
  } finally {
    visibility.restore();
  }
});

test("an image or video that is not shown in place becomes a card of the same file", async () => {
  const { handler } = handlerFixture();
  const empty = { content: "", truncated: false, redacted: false };
  for (const result of [
    { ...empty, state: "unsupported" },
    { ...empty, state: "unsupported", reason: "image_limit" },
    { ...empty, state: "unsupported", reason: "animated_image" },
    // What it holds now is text: it is still not something to preview here.
    { ...empty, state: "ready", content: "text" },
  ])
    for (const [component, path] of [
      [ReplyImage, "generated-images/a.png"],
      [ReplyVideo, "generated-videos/a.mp4"],
    ]) {
      const asked = [];
      const loads = [];
      let released = 0;
      const picture = component === ReplyImage;
      render(
        view(
          handler,
          createElement(component, {
            target: reference,
            displayPath: path,
            enabled: true,
            load: async (target) => {
              loads.push(target);
              return { ...result, release: () => released++ };
            },
            // A picture asks for the Host's reduced image, which a file the
            // Host does not show as one does not have.
            loadThumbnail: async (target) => {
              loads.push(target);
              return result.reason
                ? { state: "unsupported", reason: result.reason }
                : { state: "unsupported" };
            },
            describe: async (target) => {
              asked.push(target);
              return described.opaque;
            },
            onOpen: () => assert.fail("a card that cannot be previewed"),
          }),
        ),
      );
      const name = path.split("/").at(-1);
      // An image the Host would not show says why on its card.
      const why =
        picture && result.reason
          ? `, ${translate("en-US", `file_preview.state.${result.reason}`)}`
          : "";
      const element = await screen.findByRole("group", {
        name: `${name}, 2.3 MB${why}`,
      });
      assert.deepEqual(asked, [reference]);
      assert.equal(loads.length, 1);
      // A reduced answer that shows nothing holds nothing to release.
      assert.equal(released, picture ? 0 : 1);
      fireEvent.click(element);
      const menu = await openMenu(element);
      // A name the Host wrote opens; nobody has to be asked first.
      assert.deepEqual(disabledItems(menu), []);
      await closeMenu(menu);
      cleanup();
    }
  for (const result of [
    { ...empty, state: "missing" },
    { ...empty, state: "restricted" },
    { ...empty, state: "changing" },
    { ...empty, state: "error", reason: "capacity" },
  ]) {
    const mounted = render(
      view(
        handler,
        createElement(ReplyImage, {
          target: reference,
          displayPath: "a.png",
          enabled: true,
          loadThumbnail: thumbnailFrom(async () => result),
          describe: async () => assert.fail("its kind did not change"),
          onOpen: () => {},
        }),
      ),
    );
    await waitFor(() =>
      assert.doesNotMatch(mounted.container.textContent, /Loading preview/),
    );
    assert.ok(!mounted.container.querySelector(".file-card"));
    assert.ok(mounted.container.querySelector(".reply-image"));
    cleanup();
  }
});

test("a video the system cannot play keeps its place and its menu", async () => {
  const { handler } = handlerFixture();
  const mounted = render(
    view(
      handler,
      createElement(ReplyVideo, {
        target: outputTarget("video"),
        displayPath: "results/clip.mp4",
        openable: true,
        load: async () => ({
          state: "ready",
          content: "",
          truncated: false,
          redacted: false,
          video: {
            src: "blob:video",
            valid: () => true,
            subscribe: () => () => {},
          },
          release: () => {},
        }),
        describe: async () => assert.fail("it is still a video"),
      }),
    ),
  );
  const group = screen.getByRole("group", { name: "clip.mp4" });
  assert.equal(group.tabIndex, 0);
  await waitFor(() => assert.ok(mounted.container.querySelector("video")));
  await act(async () =>
    fireEvent.loadedData(mounted.container.querySelector("video")),
  );
  // Its own controls hold the focus, and the menu opens from inside them too.
  assert.equal(group.tabIndex, -1);
  const menu = await openMenu(mounted.container.querySelector("video"));
  assert.deepEqual(disabledItems(menu), []);
  await closeMenu(menu);
  await act(async () =>
    fireEvent.error(mounted.container.querySelector("video")),
  );
  assert.ok(!mounted.container.querySelector("video"));
  assert.ok(!mounted.container.querySelector(".file-card"));
  assert.equal(group.tabIndex, 0);
  assert.equal(
    mounted.container.querySelector(".reply-video [role=status]").textContent,
    translate("en-US", "video_preview.failed"),
  );
  await closeMenu(await openMenu(group, "menu key"));
});

const loadingText = translate("en-US", "file_preview.loading");
/** What a reader sees: the text outside elements only screen readers read. */
function visibleText(element) {
  if (element.closest(".sr-only")) return "";
  const copy = element.cloneNode(true);
  for (const hidden of copy.querySelectorAll(".sr-only")) hidden.remove();
  return copy.textContent;
}

test("a reply picture keeps its box but shows no loading text, and still says why it cannot be shown", async () => {
  const { handler } = handlerFixture();
  let answer;
  const mounted = render(
    view(
      handler,
      createElement(ReplyImage, {
        target: reference,
        displayPath: "a.png",
        enabled: true,
        loadThumbnail: () =>
          new Promise((resolve) => {
            answer = resolve;
          }),
        describe: async () => assert.fail("its kind did not change"),
        onOpen: () => {},
      }),
    ),
  );
  await waitFor(() => assert.ok(answer, "the picture was not asked for"));
  const open = mounted.container.querySelector(".reply-image-open");
  const box = mounted.container.querySelector(".reply-image-placeholder");
  assert.ok(open && box, "the picture has no box while it loads");
  // Its size is not known yet: the stylesheet keeps an empty box for it.
  assert.ok(!open.hasAttribute("style"), "the picture has a size already");
  assert.match(
    readFileSync(new URL("../frontend/src/index.css", import.meta.url), "utf8"),
    /\.reply-image-open:not\(\[style\]\)\s+\.reply-image-placeholder\[aria-busy="true"\]\s*\{[^}]*width: 120px;/su,
  );
  assert.equal(box.getAttribute("aria-busy"), "true");
  assert.equal(box.getAttribute("aria-live"), "polite");
  assert.equal(visibleText(box), "");
  assert.equal(box.querySelector(".sr-only")?.textContent, loadingText);
  await act(async () => answer({ state: "missing" }));
  // The same live region says why, for everyone.
  assert.ok(box.isConnected, "the picture lost its box");
  assert.equal(
    visibleText(box),
    translate("en-US", "file_preview.state.missing"),
  );
  assert.ok(!box.hasAttribute("aria-busy"), "the picture is still busy");
});

test("an image shows no text while it decodes and says when it cannot be shown", async () => {
  const { handler } = handlerFixture();
  const image = {
    id: "decoding",
    src: "data:image/png;base64,AA==",
    width: 120,
    height: 80,
    valid: () => true,
    subscribe: () => () => {},
    beginDecode: async () => () => {},
  };
  const mounted = render(
    view(handler, createElement(PreviewImageView, { image, alt: "a.png" })),
  );
  const img = mounted.container.querySelector("img");
  await waitFor(() => assert.equal(img.getAttribute("src"), image.src));
  const decoding = mounted.container.querySelector(".file-preview-decoded");
  assert.equal(decoding.getAttribute("aria-busy"), "true");
  assert.equal(visibleText(decoding), "");
  assert.equal(decoding.querySelector(".sr-only")?.textContent, loadingText);
  await act(async () => fireEvent.error(img));
  assert.equal(
    visibleText(mounted.container),
    translate("en-US", "file_preview.state.error"),
  );
});

test("the panel shows nothing while a file loads and says why it cannot show it", () => {
  const { handler } = handlerFixture();
  const panelState = (phase, preview) =>
    createElement(FilePreviewView, {
      state: {
        selected: {
          id: reference.fileReferenceId,
          title: "",
          displayPath: "a.md",
        },
        phase,
        preview,
      },
      file: menuFile(reference, "a.md"),
      mode: "preview",
      scrollTop: 0,
      onModeChange() {},
      onScrollTopChange() {},
      onRetry() {},
      webLink: { failedLabel: "", onOpen: async () => true },
    });
  const mounted = render(view(handler, panelState("loading")));
  const region = mounted.container.querySelector(".task-panel-resource-view");
  assert.equal(region.getAttribute("aria-busy"), "true");
  const box = region.querySelector(".task-panel-resource-state");
  assert.ok(box, "the panel has no loading area");
  assert.ok(!box.querySelector("svg"), "the panel shows a loading icon");
  assert.equal(visibleText(box), "");
  assert.equal(box.querySelector(".sr-only")?.textContent, loadingText);
  mounted.rerender(
    view(
      handler,
      panelState("settled", {
        state: "missing",
        content: "",
        truncated: false,
        redacted: false,
      }),
    ),
  );
  assert.equal(region.getAttribute("aria-busy"), "false");
  assert.equal(
    visibleText(region.querySelector(".task-panel-resource-state")),
    translate("en-US", "file_preview.state.missing"),
  );
});

test("the video viewer shows no text while the video loads and says when it cannot play", async () => {
  const { handler } = handlerFixture();
  let refuse;
  render(
    view(
      handler,
      createElement(ReplyVideoGroup, {
        items: [
          {
            target: outputTarget("wave"),
            displayPath: "generated-videos/wave.mp4",
          },
          {
            target: outputTarget("lake"),
            displayPath: "generated-videos/lake.mp4",
          },
        ],
        // Covers never arrive; the selected video is asked for on opening.
        load: (_target, options) =>
          new Promise((_resolve, reject) => {
            if (options.priority === "interactive") refuse = reject;
          }),
        describe: async () => assert.fail("they are still videos"),
      }),
    ),
  );
  await act(async () =>
    fireEvent.click(
      screen.getByRole("button", {
        name: "Preview generated-videos/lake.mp4",
      }),
    ),
  );
  const dialog = await screen.findByRole("dialog", { name: "lake.mp4" });
  await waitFor(() => assert.ok(refuse, "the video was not asked for"));
  const status = dialog.querySelector("p[role=status]");
  assert.ok(status, "the viewer has no status while the video loads");
  assert.ok(
    status.classList.contains("sr-only"),
    "the viewer shows text while the video loads",
  );
  assert.equal(status.textContent, loadingText);
  await act(async () => refuse(new Error("unreadable")));
  assert.ok(status.isConnected, "the viewer replaced its status");
  assert.ok(
    status.classList.contains("media-lightbox-state") &&
      !status.classList.contains("sr-only"),
    "the viewer does not say why the video cannot play",
  );
  assert.equal(status.textContent, translate("en-US", "video_preview.failed"));
});

const workspaceTarget = (path) => ({
  kind: "workspace",
  taskId: "3",
  workspaceId: "1",
  workspaceEpoch: "2",
  path,
});

test("a file in the tree opens the same menu and a directory opens none", async () => {
  const { handler, calls } = handlerFixture();
  const opened = [];
  const toggled = [];
  const props = {
    tree: {
      directories: {
        "": {
          state: "ready",
          entries: [
            { name: "docs", kind: "directory" },
            { name: "a.md", kind: "file" },
            { name: "b.md", kind: "file" },
          ],
          truncated: false,
          redacted: false,
        },
      },
      expanded: new Set(),
      capacity: false,
      request() {},
      refresh() {},
      toggle: (path) => toggled.push(path),
    },
    available: true,
    selectedPath: null,
    onOpen: (path) => opened.push(path),
    fileOf: (path) => menuFile(workspaceTarget(path), path),
  };
  const mounted = render(
    view(handler, createElement(WorkspaceFileTree, props)),
  );
  const entry = (name) => screen.getByRole("treeitem", { name });
  for (const how of ["pointer", "menu key", "Shift+F10"]) {
    entry("b.md").focus();
    const menu = await openMenu(entry("b.md"), how);
    assert.deepEqual(
      menuItems(menu).map((item) => item.name),
      five,
    );
    assert.deepEqual(disabledItems(menu), []);
    await closeMenu(menu);
    await waitFor(() => assert.ok(document.activeElement === entry("b.md")));
  }
  fireEvent.contextMenu(entry("docs"));
  fireEvent.keyDown(entry("docs"), { key: "F10", shiftKey: true });
  assert.ok(!screen.queryByRole("menu"));
  assert.equal(entry("docs").hasAttribute("aria-keyshortcuts"), false);

  const menu = await openMenu(entry("a.md"));
  await act(async () =>
    fireEvent.click(within(menu).getByRole("menuitem", { name: "Copy path" })),
  );
  assert.deepEqual(
    calls.map(({ target, action }) => [target, action]),
    [[workspaceTarget("a.md"), "copy_path"]],
  );
  await waitFor(() => assert.ok(!screen.queryByRole("menu")));
  // The keys of the tree are the ones it had.
  entry("a.md").focus();
  await act(async () => fireEvent.keyDown(entry("a.md"), { key: "ArrowDown" }));
  assert.ok(document.activeElement === entry("b.md"));
  await act(async () => fireEvent.keyDown(entry("b.md"), { key: "Home" }));
  assert.ok(document.activeElement === entry("docs"));
  fireEvent.click(entry("a.md"));
  fireEvent.click(entry("docs"));
  assert.deepEqual([opened, toggled], [["a.md"], ["docs"]]);
  // Without a Workspace to act in there is nothing to open.
  mounted.rerender(
    view(
      handler,
      createElement(WorkspaceFileTree, { ...props, fileOf: () => null }),
    ),
  );
  fireEvent.contextMenu(entry("a.md"));
  assert.ok(!screen.queryByRole("menu"));
});

const panelTabs = [
  {
    tabId: "preview",
    title: "a.md",
    displayPath: "a.md",
    ...workspaceTarget("a.md"),
  },
  {
    tabId: "workspace",
    title: "b.md",
    displayPath: "b.md",
    ...workspaceTarget("b.md"),
  },
  { kind: "review", tabId: "review", taskId: "3", runId: "7" },
  { kind: "outputs", tabId: "outputs", taskId: "3" },
];
const panelFile = (tab) =>
  tab.kind === "workspace"
    ? menuFile(taskPanelFileTarget(tab), tab.displayPath)
    : null;
const panel = (props = {}, children = null) =>
  createElement(
    TaskPanel,
    {
      title: "Panel",
      fileTreeOpen: false,
      onToggleFileTree() {},
      tabs: panelTabs,
      activeTabId: "preview",
      fileOf: panelFile,
      onSelectTab() {},
      onCloseTab() {},
      onClose() {},
      ...props,
    },
    children,
  );

test("the tab of a file opens its menu and a tab of no one file opens none", async () => {
  const { handler, calls } = handlerFixture();
  const selected = [];
  render(
    view(handler, panel({ onSelectTab: (tabId) => selected.push(tabId) })),
  );
  const tab = (name) => screen.getByRole("tab", { name });
  const targets = [];
  for (const name of ["a.md", "b.md"]) {
    const menu = await openMenu(tab(name), "Shift+F10");
    assert.deepEqual(
      menuItems(menu).map((item) => item.name),
      five,
    );
    await act(async () =>
      fireEvent.click(within(menu).getByRole("menuitem", { name: "Save as…" })),
    );
    await waitFor(() => assert.ok(!screen.queryByRole("menu")));
    targets.push(calls.at(-1).target);
  }
  assert.deepEqual(targets, [workspaceTarget("a.md"), workspaceTarget("b.md")]);
  for (const name of ["Review changes", "Delivered files"]) {
    fireEvent.contextMenu(tab(name));
    assert.ok(!screen.queryByRole("menu"));
    assert.equal(tab(name).hasAttribute("aria-keyshortcuts"), false);
  }
  // Opening a menu selects nothing, and the keys of the tabs still move.
  assert.deepEqual(selected, []);
  tab("a.md").focus();
  await act(async () => fireEvent.keyDown(tab("a.md"), { key: "ArrowRight" }));
  assert.ok(document.activeElement === tab("b.md"));
});

test("what a panel says about a file goes with its tab, and what it is doing does not", async () => {
  const requests = [];
  const { handler } = handlerFixture({
    perform: (_file, _action, signal) =>
      new Promise((resolve) => requests.push({ signal, resolve })),
  });
  const mounted = render(view(handler, panel()));
  const choose = async (name) => {
    const menu = await openMenu(screen.getByRole("tab", { name: "a.md" }));
    await act(async () =>
      fireEvent.click(within(menu).getByRole("menuitem", { name })),
    );
    await waitFor(() => assert.ok(!screen.queryByRole("menu")));
  };
  await choose("Save as…");
  mounted.rerender(view(handler, panel({ activeTabId: "workspace" })));
  assert.equal(requests[0].signal.aborted, false);
  await act(async () => requests[0].resolve(fileMenuOutcome("save_failed")));
  assert.equal(
    screen.getByRole("status").textContent,
    translate("en-US", "outputs.state.save_failed"),
  );
  mounted.rerender(view(handler, panel({ activeTabId: "preview" })));
  assert.ok(!screen.queryByRole("status"));
  await choose("Copy path");
  mounted.rerender(
    view(
      handler,
      panel({ tabs: panelTabs.map((tab) => ({ ...tab, taskId: "4" })) }),
    ),
  );
  assert.equal(requests[1].signal.aborted, true);
  await act(async () => requests[1].resolve(fileMenuOutcome("path_copied")));
  assert.ok(!screen.queryByRole("status"));
});

function panelFilePreview(preview, file = menuFile(reference, "a.png")) {
  return createElement(FilePreviewView, {
    state: {
      selected: {
        id: reference.fileReferenceId,
        title: "",
        displayPath: "a.png",
      },
      phase: "settled",
      preview: {
        state: "ready",
        content: "",
        truncated: false,
        redacted: false,
        ...preview,
      },
    },
    file,
    mode: "preview",
    scrollTop: 0,
    onModeChange() {},
    onScrollTopChange() {},
    onRetry() {},
    webLink: { failedLabel: "", onOpen: async () => true },
  });
}

test("an image in the panel opens the menu of its tab with the image to copy, and text opens none", async (t) => {
  const { writes } = installImageEncoding(t, { decode: async () => {} });
  const { handler, calls } = handlerFixture();
  const mounted = render(
    view(
      handler,
      panel({}, panelFilePreview({ image: imageResource().image })),
    ),
  );
  const opener = screen.getByRole("button", { name: "Enlarge a.png" });
  assert.equal(opener.tabIndex, 0);
  let menu = await openMenu(opener, "menu key");
  assert.deepEqual(disabledItems(menu), ["Copy image"]);
  await closeMenu(menu);
  await waitFor(() =>
    assert.ok(mounted.container.querySelector("img")?.getAttribute("src")),
  );
  await act(async () => fireEvent.load(mounted.container.querySelector("img")));
  menu = await openMenu(opener);
  assert.deepEqual(
    menuItems(menu).map((item) => item.name),
    ["Copy image", ...five],
  );
  assert.deepEqual(disabledItems(menu), []);
  await act(async () =>
    fireEvent.click(within(menu).getByRole("menuitem", { name: "Copy image" })),
  );
  assert.equal(writes.length, 1);
  await act(async () => {
    await writes[0].items["image/png"];
  });
  assert.equal(screen.queryByRole("status"), null);
  assert.deepEqual(calls, []);
  await waitFor(() => assert.ok(!screen.queryByRole("menu")));

  // The secondary button stays with the text it selects.
  mounted.rerender(
    view(handler, panel({}, panelFilePreview({ content: "plain text" }))),
  );
  fireEvent.contextMenu(screen.getByText("plain text"));
  assert.ok(!screen.queryByRole("menu"));
});

test("the viewer uses the panel file commands, availability and feedback", async (t) => {
  const user = userEvent.setup({ document });
  const { writes } = installImageEncoding(t, { decode: async () => {} });
  const requests = [];
  const { handler } = handlerFixture({
    perform: (file, action) =>
      new Promise((resolve) => requests.push({ file, action, resolve })),
  });
  const { image } = imageResource();
  const file = menuFile(reference, "a.png", { openable: false });
  const mounted = render(
    view(handler, panel({}, panelFilePreview({ image }, file))),
  );
  const opener = screen.getByRole("button", { name: "Enlarge a.png" });
  const inline = within(opener).getByRole("img");
  await waitFor(() => assert.equal(inline.getAttribute("src"), image.src));
  await act(async () => fireEvent.load(inline));
  const menu = await openMenu(opener);
  assert.deepEqual(disabledItems(menu), ["Open in default app"]);
  await closeMenu(menu);
  await user.click(opener);
  const dialog = within(await screen.findByRole("dialog", { name: "a.png" }));
  await act(async () => fireEvent.load(dialog.getByRole("img")));
  const buttons = () => [
    ...dialog
      .getByRole("group")
      .querySelectorAll(".media-lightbox-file-actions button"),
  ];
  assert.deepEqual(
    buttons().map((b) => b.getAttribute("aria-label")),
    ["Copy image", "Open in default app", "Open folder", "Save as…"],
  );
  assert.deepEqual(
    buttons()
      .filter((b) => b.disabled)
      .map((b) => b.getAttribute("aria-label")),
    ["Open in default app"],
  );
  await user.click(dialog.getByRole("button", { name: "Copy image" }));
  assert.equal(writes.length, 1);
  await user.click(dialog.getByRole("button", { name: "Save as…" }));
  assert.deepEqual(
    [requests[0].action, requests[0].file.target],
    ["save", reference],
  );
  assert.ok(buttons().every((b) => b.disabled));
  await act(async () => requests[0].resolve(fileMenuOutcome("save_failed")));
  assert.ok(dialog.getByText(translate("en-US", "outputs.state.save_failed")));
  delete dom.window.navigator.clipboard;
  mounted.rerender(view(handler, panel({}, panelFilePreview({ image }, file))));
  assert.equal(dialog.queryByRole("button", { name: "Copy image" }), null);
});

test("the panel enlarges its decoded original and restores focus after closing", async (t) => {
  installImageEncoding(t, { decode: async () => {} });
  const bounds = HTMLElement.prototype.getBoundingClientRect;
  t.mock.method(HTMLElement.prototype, "getBoundingClientRect", function () {
    if (this.className === "media-lightbox-stage")
      return { left: 8, top: 8, width: 200, height: 100 };
    return bounds.call(this);
  });
  const user = userEvent.setup({ document });
  const { image } = imageResource();
  const mounted = render(view(null, panelFilePreview({ image })));
  const opener = screen.getByRole("button", { name: "Enlarge a.png" });
  await user.click(opener);
  assert.equal(screen.queryByRole("dialog"), null);
  const inline = within(opener).getByRole("img");
  await waitFor(() => assert.equal(inline.getAttribute("src"), image.src));
  await act(async () => fireEvent.load(inline));
  await user.click(opener);
  const dialog = await screen.findByRole("dialog", { name: "a.png" });
  const enlarged = within(dialog).getByRole("img", { name: "a.png" });
  await waitFor(() => assert.equal(enlarged.getAttribute("src"), image.src));
  await act(async () => fireEvent.load(enlarged));
  assert.ok(
    within(dialog)
      .getByRole("heading", { name: "a.png" })
      .classList.contains("sr-only"),
  );
  const frame = enlarged.closest(".media-lightbox-image");
  frame.setPointerCapture = () => {};
  const ratio = (percent, width) => {
    assert.equal(within(dialog).getByRole("status").textContent, percent);
    assert.equal(frame.style.width, width);
  };
  ratio("50%", "200px");
  await user.click(within(dialog).getByRole("button", { name: "Zoom in" }));
  ratio("63%", "250px");
  await user.click(within(dialog).getByRole("button", { name: "Zoom out" }));
  ratio("50%", "200px");
  await user.keyboard("+-0");
  ratio("50%", "200px");
  await user.keyboard("+");
  ratio("63%", "250px");
  await user.keyboard("-");
  ratio("50%", "200px");
  await user.keyboard("0");
  await user.dblClick(enlarged);
  ratio("100%", "400px");
  await user.dblClick(enlarged);
  ratio("50%", "200px");
  fireEvent.wheel(enlarged, { deltaY: -10, clientX: 148, clientY: 58 });
  ratio("63%", "250px");
  assert.equal(frame.style.transform, "translate(-10px, 0px)");
  fireEvent.pointerDown(enlarged, {
    pointerId: 1,
    button: 0,
    clientX: 148,
    clientY: 58,
  });
  fireEvent.pointerMove(frame, { pointerId: 1, clientX: 400, clientY: 58 });
  assert.equal(frame.style.transform, "translate(193px, 0px)");
  fireEvent.lostPointerCapture(frame, { pointerId: 1 });
  for (let i = 0; i < 20; i++) fireEvent.keyDown(dialog, { key: "+" });
  ratio("800%", "3200px");
  assert.ok(within(dialog).getByRole("button", { name: "Zoom in" }).disabled);
  for (let i = 0; i < 30; i++) fireEvent.keyDown(dialog, { key: "-" });
  ratio("10%", "40px");
  assert.ok(within(dialog).getByRole("button", { name: "Zoom out" }).disabled);
  await user.keyboard("{Escape}");
  await waitFor(() =>
    assert.ok(
      !screen.queryByRole("dialog") && document.activeElement === opener,
    ),
  );
  await user.keyboard("{Enter}");
  await user.click(
    within(await screen.findByRole("dialog")).getByRole("button", {
      name: "Close image preview",
    }),
  );
  await waitFor(() =>
    assert.ok(
      !screen.queryByRole("dialog") && document.activeElement === opener,
    ),
  );
  await user.keyboard(" ");
  await screen.findByRole("dialog");
  mounted.rerender(view(null, panelFilePreview({ content: "replacement" })));
  assert.equal(screen.queryByRole("dialog"), null);
  assert.ok(screen.getByText("replacement"));
});

test("a click on the empty area closes the viewer, and a press on the image, a control or a drag does not", async (t) => {
  installImageEncoding(t, { decode: async () => {} });
  const user = userEvent.setup({ document });
  const { image } = imageResource();
  render(view(null, panelFilePreview({ image })));
  const opener = screen.getByRole("button", { name: "Enlarge a.png" });
  const inline = within(opener).getByRole("img");
  await waitFor(() => assert.equal(inline.getAttribute("src"), image.src));
  await act(async () => fireEvent.load(inline));
  await user.click(opener);
  const dialog = await screen.findByRole("dialog", { name: "a.png" });
  const enlarged = within(dialog).getByRole("img", { name: "a.png" });
  await waitFor(() => assert.equal(enlarged.getAttribute("src"), image.src));
  await act(async () => fireEvent.load(enlarged));
  enlarged.closest(".media-lightbox-image").setPointerCapture = () => {};
  const stage = dialog.querySelector(".media-lightbox-stage");
  const at = (target, clientX) => ({
    target,
    coords: { clientX, clientY: 50 },
  });
  const press = (from, ...rest) =>
    user.pointer([
      { keys: "[MouseLeft>]", ...from },
      ...rest,
      { keys: "[/MouseLeft]" },
    ]);
  const open = () => assert.equal(screen.queryByRole("dialog"), dialog);

  await user.click(enlarged);
  await user.dblClick(enlarged);
  await user.click(within(dialog).getByRole("button", { name: "Zoom in" }));
  open();
  // Pressed on the image and released on the stage, after dragging the
  // enlarged image or barely moving the fitted one: the browser clicks the
  // stage, which is still no click on the empty area.
  await press(at(enlarged, 100), at(stage, 160));
  open();
  await user.dblClick(enlarged);
  await press(at(enlarged, 100), at(stage, 102));
  open();
  // Pressed on the stage and released on the image, or dragged away and back.
  await press(at(stage, 4), at(enlarged, 6));
  await press(at(stage, 4), at(stage, 40), at(stage, 4));
  open();
  await user.click(stage);
  await waitFor(() =>
    assert.ok(
      !screen.queryByRole("dialog") && document.activeElement === opener,
    ),
  );
});

const readingRun = (values = {}) => ({
  id: "9",
  phase: "completed",
  terminal: { outcome: "completed", cause: null, feedback: {} },
  activity: null,
  input: { kind: "text", text: "", redacted: false },
  submission: null,
  additionalInputs: [],
  output: {
    commentary: ["Working"],
    response: "See [notes](notes.md) and [clip](other/clip.mp4).",
    responseKind: "final",
    provisional: "",
    redacted: false,
    provisionalRedacted: false,
  },
  fileReferences: { links: [], linksComplete: true },
  toolLog: { count: "0", revision: "0" },
  process: { revision: "0", segments: [] },
  fileChanges: null,
  outputs: [],
  ...values,
});
const readingFlow = (run) =>
  deriveTaskReadingPlan({ id: "3", runs: [run], inputSubmissions: [] }).runs[0]
    .flow;
const shownOutputs = (flow) =>
  flow.flatMap((entry) =>
    entry.kind === "outputs" || entry.kind === "media"
      ? entry.outputs.map((item) => item.id)
      : [],
  );

test("a reply shows each of its outputs once, wherever it reads", () => {
  const place = { afterOutputCount: 1, presentationOrder: "1" };
  const outputs = [
    output("1", "a.png", { kind: "image", anchor: place }),
    output("2", "clip.mp4", { kind: "video", anchor: place }),
    // A link in the answer is a mention: the card stays.
    output("3", "notes.md"),
    output("4", "", { kind: "image", anchor: place, redacted: true }),
    output("5", "old.png", { kind: "image", updated: true }),
  ];
  for (const phase of ["running", "completed", "failed"]) {
    const shown = shownOutputs(
      readingFlow(
        readingRun({
          phase,
          terminal:
            phase === "running"
              ? null
              : { outcome: phase, cause: null, feedback: {} },
          outputs,
        }),
      ),
    );
    assert.deepEqual([...shown].sort(), ["1", "2", "3", "4", "5"], phase);
  }
});

test("the media and files of a reply follow its answer and come before what supplements it", () => {
  const flow = readingFlow(
    readingRun({
      outputs: [
        output("1", "a.png", {
          kind: "image",
          anchor: { afterOutputCount: 1, presentationOrder: "1" },
        }),
        output("2", "notes.md"),
        // An old video without a place reads with the rest.
        output("3", "old.mp4", { kind: "video" }),
      ],
    }),
  );
  // Images, then videos, then files.
  assert.deepEqual(
    flow.map((entry) => [
      entry.kind,
      entry.identity,
      entry.outputs?.map((o) => o.id),
    ]),
    [
      ["fold", "fold:9", undefined],
      ["assistant", "9:output:0", undefined],
      ["media", "9:media:image", ["1"]],
      ["media", "9:media:video", ["3"]],
      ["outputs", "9:outputs:2", ["2"]],
      ["supplement", "9:supplement", undefined],
    ],
  );
  // Nothing to show is no entry at all.
  assert.equal(
    readingFlow(readingRun()).some(
      (entry) => entry.kind === "outputs" || entry.kind === "media",
    ),
    false,
  );
});

test("a fit of an original past the WebView limits says so, zooms to its own pixels and is not copied", async (t) => {
  const user = userEvent.setup({ document });
  const { writes } = installImageEncoding(t, { decode: async () => {} });
  const { handler } = handlerFixture();
  const { image } = imageResource();
  Object.assign(image, { original: { width: 6016, height: 6016 } });
  const reduced = translate("en-US", "file_preview.reduced", {
    width: 6016,
    height: 6016,
  });
  const tooLarge = translate("en-US", "outputs.copy_image_too_large");
  const mounted = render(view(handler, panel({}, panelFilePreview({ image }))));
  // The tab says what it shows.
  assert.ok(screen.getByText(reduced));
  const opener = screen.getByRole("button", { name: "Enlarge a.png" });
  const inline = within(opener).getByRole("img");
  await waitFor(() => assert.equal(inline.getAttribute("src"), image.src));
  await act(async () => fireEvent.load(inline));
  // A copy is of the original's resolution, which this is not: it says why.
  const menu = await openMenu(opener);
  assert.deepEqual(disabledItems(menu), ["Copy image"]);
  assert.equal(
    within(menu)
      .getByRole("menuitem", { name: "Copy image" })
      .getAttribute("title"),
    tooLarge,
  );
  await closeMenu(menu);
  await user.click(opener);
  const dialog = within(await screen.findByRole("dialog", { name: "a.png" }));
  const img = dialog.getByRole("img");
  Object.defineProperties(img, {
    naturalWidth: { value: 400 },
    naturalHeight: { value: 200 },
  });
  await act(async () => fireEvent.load(img));
  assert.ok(dialog.getByText(reduced));
  const copy = dialog.getByRole("button", { name: "Copy image" });
  assert.equal(copy.disabled, true);
  assert.equal(copy.getAttribute("title"), tooLarge);
  // Its 1:1 is as far as it goes.
  await user.click(dialog.getByRole("button", { name: /1:1/ }));
  assert.ok(dialog.getByText("100%"));
  assert.equal(dialog.getByRole("button", { name: "Zoom in" }).disabled, true);
  assert.equal(writes.length, 0);
  mounted.unmount();
});

test("a picture shown reduced copies its original, and says why when the original is too large", async (t) => {
  const tooLarge = translate("en-US", "outputs.copy_image_too_large");
  for (const { name, source, original, message, disabled } of [
    // The reduced answer already says the original is past the limits.
    {
      name: "known from its size",
      source: { width: 6016, height: 6016 },
      disabled: true,
    },
    // Only reading it finds that the viewer could show no more than a fit.
    {
      name: "found on reading",
      source: { width: 3840, height: 2160 },
      original: { width: 3840, height: 2160 },
      message: tooLarge,
    },
    // Within the limits the original itself is copied.
    { name: "within the limits", source: null, message: null },
  ])
    await t.test(name, async (t) => {
      const { writes, drawn } = installImageEncoding(t, {
        decode: async () => {},
      });
      const { handler } = handlerFixture();
      const shown = imageResource();
      const read = imageResource();
      Object.assign(read.image, {
        src: "data:image/png;base64,T1JJR0lOQUw=",
        ...(original ? { original } : {}),
      });
      const reads = [];
      let released = 0;
      const mounted = render(
        view(
          handler,
          createElement(ReplyImage, {
            target: reference,
            displayPath: "generated-images/a.jpg",
            enabled: true,
            loadThumbnail: async () => ({
              state: "ready",
              image: shown.image,
              source,
              release: () => {},
            }),
            load: async (target, options) => {
              reads.push([target, options.priority]);
              return {
                state: "ready",
                content: "",
                truncated: false,
                redacted: false,
                image: read.image,
                release: () => released++,
              };
            },
            onOpen: () => {},
          }),
        ),
      );
      await waitFor(() =>
        assert.ok(mounted.container.querySelector("img")?.getAttribute("src")),
      );
      await act(async () =>
        fireEvent.load(mounted.container.querySelector("img")),
      );
      const button = screen.getByRole("button", { name: /^Preview/ });
      const menu = await openMenu(button);
      if (disabled) {
        assert.deepEqual(disabledItems(menu), ["Copy image"]);
        assert.equal(
          within(menu)
            .getByRole("menuitem", { name: "Copy image" })
            .getAttribute("title"),
          tooLarge,
        );
        assert.deepEqual(reads, []);
        return;
      }
      const settled = [];
      await act(async () => {
        fireEvent.click(
          within(menu).getByRole("menuitem", { name: "Copy image" }),
        );
        // The write starts within the click, before the original is read.
        assert.equal(writes.length, 1);
        writes[0].items["image/png"].then(
          () => settled.push("written"),
          () => settled.push("refused"),
        );
      });
      await waitFor(() => assert.equal(released, 1));
      assert.deepEqual(reads, [[reference, "interactive"]]);
      assert.equal(screen.queryByRole("status")?.textContent ?? null, message);
      if (message) {
        assert.deepEqual(settled, ["refused"]);
        assert.equal(drawn.length, 0);
      } else {
        assert.deepEqual(settled, ["written"]);
        // What is copied is the original, not the picture shown.
        assert.equal(drawn[0].source, read.image.src);
      }
    });
});

const resized = (id, original) => ({
  ...imageResource().image,
  id,
  src: `data:image/png;base64,${Buffer.from(id).toString("base64")}`,
  original,
});
const previewOf = (values) => ({
  state: "ready",
  content: "",
  truncated: false,
  redacted: false,
  release: () => {},
  ...values,
});

/** A reply's two pictures, the viewer's stage at 800 by 600, and each original
 * out until it is answered. `source` is the first original's size. */
async function replyPictures(t, source) {
  installImageEncoding(t, { decode: async () => {} });
  const bounds = HTMLElement.prototype.getBoundingClientRect;
  t.mock.method(HTMLElement.prototype, "getBoundingClientRect", function () {
    if (this.className === "media-lightbox-stage")
      return new window.DOMRect(0, 0, 800, 600);
    if (this.classList.contains("reply-image-open"))
      return new window.DOMRect(10, 10, 180, 180);
    return bounds.call(this);
  });
  const motion = { played: 0, cancelled: 0 };
  HTMLElement.prototype.animate = () => {
    motion.played++;
    return { cancel: () => motion.cancelled++ };
  };
  t.after(() => delete HTMLElement.prototype.animate);
  const originals = [];
  const small = { a: async () => resized("small-a", null) };
  const items = (contentVersion) =>
    ["a", "b"].map((id) => ({
      target: outputTarget(id),
      displayPath: `${id}.png`,
      contentVersion: id === "a" ? contentVersion : "1",
    }));
  const { handler, calls } = handlerFixture();
  const load = (target, options) =>
    new Promise((resolve) =>
      originals.push({ id: target.outputId, options, resolve }),
    );
  const loadThumbnail = async ({ outputId }) => ({
    state: "ready",
    image: await (small[outputId]?.() ?? resized("small-b", null)),
    source: outputId === "a" ? source : { width: 600, height: 300 },
    release: () => {},
  });
  const group = (contentVersion) =>
    view(
      handler,
      createElement(ReplyImageGroup, {
        items: items(contentVersion),
        enabled: true,
        load,
        loadThumbnail,
      }),
    );
  const mounted = render(group("1"));
  const decode = (img, width, height) => {
    Object.defineProperties(img, {
      naturalWidth: { configurable: true, value: width },
      naturalHeight: { configurable: true, value: height },
    });
    return act(async () => fireEvent.load(img));
  };
  const tiles = () => [
    ...mounted.container.querySelectorAll(".reply-media-tile img"),
  ];
  await waitFor(() => assert.equal(tiles().length, 2));
  for (const img of tiles()) await decode(img, 1024, 512);
  const dialog = () => screen.queryByRole("dialog");
  const pictures = () => [
    ...dialog().querySelectorAll(".media-lightbox-image img"),
  ];
  return {
    calls,
    decode,
    dialog,
    motion,
    originals,
    pictures,
    small,
    show: (contentVersion) =>
      act(async () => mounted.rerender(group(contentVersion))),
    async open(name) {
      await act(async () =>
        fireEvent.click(
          screen.getByRole("button", { name: `Preview ${name}.png` }),
        ),
      );
    },
    /** What the stage shows, which picture is in it, and where. */
    stage() {
      const frame = dialog().querySelector(".media-lightbox-image");
      const seen = pictures()
        .filter(
          (img) =>
            !img.closest("[hidden]") &&
            img.closest(".file-preview-decoded").dataset.ready === "true",
        )
        .map((img) => atob(img.src.split(",")[1]));
      return {
        seen,
        place: frame && [
          frame.style.width,
          frame.style.height,
          frame.style.transform,
        ],
        scale: dialog().querySelector(".media-lightbox-toolbar output")
          ?.textContent,
        says: [...dialog().querySelectorAll(".media-lightbox-stage > p")].map(
          (line) => [line.className, line.textContent],
        ),
      };
    },
    button: (name) => within(dialog()).getByRole("button", { name }),
  };
}

test("the viewer opens on the reply's own picture, and the original takes its place unseen", async (t) => {
  for (const placed of [false, true])
    await t.test(`zoomed and moved first: ${placed}`, async (t) => {
      const it = await replyPictures(t, { width: 4000, height: 2000 });
      await it.open("a");
      assert.deepEqual(
        it.originals.map(({ id, options }) => [id, options.priority]),
        [["a", "interactive"]],
      );
      await it.decode(it.pictures()[0], 1024, 512);
      const loading = [["sr-only", loadingText]];
      assert.deepEqual(it.stage(), {
        seen: ["small-a"],
        place: ["800px", "400px", "translate(0px, 0px)"],
        scale: "20%",
        says: loading,
      });
      assert.deepEqual(it.motion, { played: 1, cancelled: 0 });
      // The Host acts on the file itself; only a copy needs the original.
      const copy = it.button("Copy image");
      assert.equal(copy.disabled, true);
      assert.equal(
        copy.getAttribute("title"),
        translate("en-US", "outputs.copy_image_loading"),
      );
      await act(async () => fireEvent.click(it.button("Save as…")));
      assert.deepEqual(
        it.calls.map(({ action }) => action),
        ["save"],
      );
      if (placed) {
        const frame = it.dialog().querySelector(".media-lightbox-image");
        frame.setPointerCapture = () => {};
        await act(async () => {
          fireEvent.click(it.button("Actual size (1:1)"));
        });
        await act(async () => {
          fireEvent.pointerDown(frame, {
            pointerId: 1,
            button: 0,
            clientX: 0,
            clientY: 0,
          });
          fireEvent.pointerMove(frame, {
            pointerId: 1,
            clientX: -90,
            clientY: 40,
          });
        });
      }
      const before = it.stage();
      assert.deepEqual(
        before.place,
        placed
          ? ["4000px", "2000px", "translate(-90px, 40px)"]
          : ["800px", "400px", "translate(0px, 0px)"],
      );
      const { cancelled } = it.motion;
      await act(async () =>
        it.originals[0].resolve(
          previewOf({ image: resized("original-a", null) }),
        ),
      );
      // Here, but not decoded: nothing changes.
      assert.equal(it.pictures().length, 2);
      assert.deepEqual(it.stage(), before);
      assert.ok(it.pictures()[1].closest("[hidden]"), "it is read out twice");
      assert.equal(copy.disabled, true);
      await it.decode(it.pictures()[1], 4000, 2000);
      assert.equal(it.pictures().length, 1);
      assert.deepEqual(it.stage(), {
        ...before,
        seen: ["original-a"],
        says: [],
      });
      assert.deepEqual(it.motion, { played: 1, cancelled });
      assert.equal(copy.disabled, false);
      if (!placed) return;
      // The same press goes on moving it.
      const frame = it.dialog().querySelector(".media-lightbox-image");
      await act(async () =>
        fireEvent.pointerMove(frame, {
          pointerId: 1,
          clientX: -100,
          clientY: 50,
        }),
      );
      assert.equal(it.stage().place[2], "translate(-100px, 50px)");
    });
});

test("a fit takes the reply picture's place without moving it, whatever its sides were rounded to", async (t) => {
  for (const { name, source, fit, scales, copies } of [
    // Its sides are past the limits, so its size is known but for rounding.
    {
      name: "past the limits by its sides",
      source: { width: 6000, height: 4000 },
      fit: { width: 3526, height: 2350 },
      scales: ["23%", "23%"],
      copies: "outputs.copy_image_too_large",
    },
    // Only its bytes are, which is known once it is read.
    {
      name: "past the limits by its bytes",
      source: { width: 3840, height: 4096 },
      fit: { width: 2788, height: 2974 },
      scales: ["15%", "20%"],
      copies: "outputs.copy_image_loading",
    },
  ])
    await t.test(name, async (t) => {
      const it = await replyPictures(t, source);
      await it.open("a");
      await it.decode(it.pictures()[0], 1024, 683);
      const before = it.stage();
      assert.equal(before.scale, scales[0]);
      assert.equal(
        it.button("Copy image").getAttribute("title"),
        translate("en-US", copies),
      );
      await act(async () =>
        it.originals[0].resolve(previewOf({ image: resized("fit-a", source) })),
      );
      await it.decode(it.pictures()[1], fit.width, fit.height);
      assert.deepEqual(it.stage(), {
        seen: ["fit-a"],
        place: before.place,
        scale: scales[1],
        says: [],
      });
      assert.equal(
        it.button("Copy image").getAttribute("title"),
        translate("en-US", "outputs.copy_image_too_large"),
      );
      // Its 1:1 is its own pixels, and as far as it goes.
      await act(async () => {
        fireEvent.click(it.button("Actual size (1:1)"));
      });
      assert.equal(it.stage().place[0], `${fit.width}px`);
      assert.equal(it.stage().scale, "100%");
      assert.equal(it.button("Zoom in").disabled, true);
    });
});

test("a picture zoomed past its fit's own pixels stays there, and zooms out from there", async (t) => {
  const source = { width: 3840, height: 4096 };
  const it = await replyPictures(t, source);
  await it.open("a");
  await it.decode(it.pictures()[0], 960, 1024);
  for (let presses = 0; presses < 12; presses++)
    await act(async () => fireEvent.keyDown(it.dialog(), { key: "+" }));
  const { place } = it.stage();
  assert.ok(Number.parseFloat(place[0]) > 2788);
  await act(async () =>
    it.originals[0].resolve(previewOf({ image: resized("fit-a", source) })),
  );
  await it.decode(it.pictures()[1], 2788, 2974);
  assert.deepEqual(it.stage().place, place);
  await act(async () => fireEvent.keyDown(it.dialog(), { key: "+" }));
  assert.deepEqual(it.stage().place, place);
  await act(async () => fireEvent.keyDown(it.dialog(), { key: "-" }));
  assert.equal(
    Math.round(Number.parseFloat(it.stage().place[0])),
    Math.round(Number.parseFloat(place[0]) / 1.25),
  );
});

test("the viewer waits rather than open on a picture of other content", async (t) => {
  const it = await replyPictures(t, { width: 4000, height: 2000 });
  const dark = {
    seen: [],
    place: null,
    scale: undefined,
    says: [["sr-only", loadingText]],
  };
  // The tile keeps its earlier picture while the new one is read.
  let arrive;
  it.small.a = () => new Promise((resolve) => (arrive = resolve));
  await it.show("2");
  await it.open("a");
  assert.deepEqual(it.stage(), dark);
  await act(async () => arrive(resized("newer-a", null)));
  await it.decode(it.pictures()[0], 1024, 512);
  assert.deepEqual(it.stage().seen, ["newer-a"]);
  // The original may be of either content from now on.
  it.small.a = async () => resized("newest-a", null);
  await it.show("3");
  assert.deepEqual(it.stage(), dark);
  await act(async () =>
    it.originals[0].resolve(previewOf({ image: resized("original-a", null) })),
  );
  await it.decode(it.pictures()[0], 1000, 1000);
  assert.deepEqual(it.stage(), {
    seen: ["original-a"],
    place: ["600px", "600px", "translate(0px, 0px)"],
    scale: "60%",
    says: [],
  });
});

test("the reply's picture gives way to why its original cannot be shown", async (t) => {
  const it = await replyPictures(t, { width: 4000, height: 2000 });
  await it.open("a");
  await it.decode(it.pictures()[0], 1024, 512);
  const line = it.dialog().querySelector(".media-lightbox-stage > p");
  await act(async () =>
    it.originals[0].resolve({ ...previewOf({}), state: "missing" }),
  );
  assert.ok(line.isConnected, "the viewer replaced its live region");
  assert.deepEqual(it.stage(), {
    seen: [],
    place: null,
    scale: undefined,
    says: [
      [
        "media-lightbox-state",
        translate("en-US", "file_preview.state.missing"),
      ],
    ],
  });
});

test("another picture of the strip shows at once too, in its own place", async (t) => {
  const it = await replyPictures(t, { width: 4000, height: 2000 });
  await it.open("a");
  await it.decode(it.pictures()[0], 1024, 512);
  await act(async () => fireEvent.click(it.button("Zoom in")));
  await act(async () => fireEvent.click(it.button("2 / 2 · b.png")));
  await it.decode(it.pictures()[0], 600, 300);
  assert.deepEqual(it.stage(), {
    seen: ["small-b"],
    place: ["600px", "300px", "translate(0px, 0px)"],
    scale: "100%",
    says: [["sr-only", loadingText]],
  });
  // Closed before the original is there, it still goes back into its tile.
  const { played } = it.motion;
  await act(async () => fireEvent.keyDown(it.dialog(), { key: "Escape" }));
  assert.equal(it.motion.played, played + 1);
  await waitFor(() => assert.ok(it.dialog() === null));
  assert.equal(it.originals[1].options.signal.aborted, true);
});

test("the video viewer shows the cover until the player has a frame of its own", async (t) => {
  installImageEncoding(t, { decode: async () => {} });
  t.mock.method(dom.window.HTMLMediaElement.prototype, "play", async () => {});
  const { handler } = handlerFixture();
  const waiting = [];
  const playback = (id) => ({
    src: `blob:${id}`,
    version: id,
    valid: () => true,
    subscribe: () => () => {},
  });
  const mounted = render(
    view(
      handler,
      createElement(ReplyVideoGroup, {
        items: ["wave", "lake"].map((id) => ({
          target: outputTarget(id),
          displayPath: `${id}.mp4`,
        })),
        load: (target, options) =>
          options.priority === "interactive"
            ? new Promise((resolve, reject) =>
                waiting.push({ id: target.outputId, resolve, reject }),
              )
            : Promise.resolve(previewOf({ video: playback(target.outputId) })),
      }),
    ),
  );
  const drawFrame = (video) => {
    Object.defineProperties(video, {
      videoWidth: { configurable: true, value: 720 },
      videoHeight: { configurable: true, value: 1280 },
    });
    return act(async () => {
      fireEvent.loadedMetadata(video);
      fireEvent.loadedData(video);
    });
  };
  // One cover is read after the other.
  for (let covers = 0; covers < 2; covers++) {
    await waitFor(() =>
      assert.ok(mounted.container.querySelector(".reply-video-open video")),
    );
    await drawFrame(mounted.container.querySelector(".reply-video-open video"));
  }
  await act(async () =>
    fireEvent.click(screen.getByRole("button", { name: "Preview lake.mp4" })),
  );
  const dialog = await screen.findByRole("dialog", { name: "lake.mp4" });
  const stage = () => ({
    shows: [
      ...dialog.querySelectorAll(".media-lightbox-video > :is(video, canvas)"),
    ].map((element) => element.localName),
    says: [...dialog.querySelectorAll("p[role=status]")].map((line) => [
      line.className,
      line.textContent,
    ]),
  });
  const loading = [["sr-only", loadingText]];
  assert.deepEqual(stage(), { shows: ["canvas"], says: loading });
  await act(async () =>
    waiting.at(-1).resolve(previewOf({ video: playback("lake") })),
  );
  assert.deepEqual(stage(), { shows: ["video", "canvas"], says: loading });
  await drawFrame(dialog.querySelector(".media-lightbox-video video"));
  assert.deepEqual(stage(), { shows: ["video"], says: [] });
  // Chosen again, it goes on playing.
  await act(async () =>
    fireEvent.click(
      within(dialog).getByRole("button", { name: "2 / 2 · lake.mp4" }),
    ),
  );
  assert.deepEqual(stage(), { shows: ["video"], says: [] });
  // The next of the strip, which then cannot be read.
  await act(async () =>
    fireEvent.click(
      within(dialog).getByRole("button", { name: "1 / 2 · wave.mp4" }),
    ),
  );
  assert.deepEqual(stage(), { shows: ["canvas"], says: loading });
  await act(async () => waiting.at(-1).reject(new Error("unreadable")));
  assert.deepEqual(stage(), {
    shows: [],
    says: [
      ["media-lightbox-state", translate("en-US", "video_preview.failed")],
    ],
  });
});
