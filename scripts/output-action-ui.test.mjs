import assert from "node:assert/strict";
import { join } from "node:path";
import test from "node:test";
import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";
const dom = new JSDOM("<!doctype html><html><body></body></html>", {
  pretendToBeVisual: true,
  url: "http://localhost/",
});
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
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});

const { act, cleanup, fireEvent, render, screen, waitFor } =
  await import("./renderer-testing-library.mjs");
const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});

const { RunOutputs } = await vite.ssrLoadModule(
  "/src/features/tasks/RunOutputs.tsx",
);
const { FileMenuProvider } = await vite.ssrLoadModule(
  "/src/components/FileMenu.tsx",
);
const { performFileMenuAction } = await vite.ssrLoadModule(
  "/src/features/tasks/reply-files.ts",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");
const output = {
  id: "03".repeat(16),
  displayPath: "results/年度报告.docx",
  kind: "file",
  anchor: null,
  sizeBytes: "42",
  contentVersion: "0000000000000001",
  redacted: false,
};
const target = { kind: "output", taskId: "3", runId: "7", outputId: output.id };
const view = (props = {}) =>
  createElement(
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
      {
        value: {
          connected: !props.disabled,
          canReference: !!props.onReference,
          perform: (file, action, signal) =>
            performFileMenuAction(
              file,
              action,
              signal,
              props.onAction,
              props.onReference,
            ),
        },
      },
      createElement(RunOutputs, {
        taskId: "3",
        ...props,
        // An image row shows the Host's reduced image; answered here with the
        // image a preview of the same file gives.
        loadThumbnail: props.loadPreview && thumbnailFrom(props.loadPreview),
        outputs: (props.outputs ?? [output]).map((o) => ({ ...o, runId: "7" })),
      }),
    ),
  );
function reducedFrom(preview) {
  if (preview.state === "ready" && preview.image)
    return {
      state: "ready",
      image: preview.image,
      source: null,
      release: preview.release ?? (() => {}),
    };
  if (preview.state === "ready") return { state: "unsupported" };
  return preview.reason
    ? { state: preview.state, reason: preview.reason }
    : { state: preview.state };
}
const thumbnailFrom =
  (load) =>
  async (...request) =>
    reducedFrom(await load(...request));
test.afterEach(() => cleanup());
test.after(async () => {
  await vite.close();
  dom.window.close();
});
const described = (previewable) => async (target) => {
  described.asked.push(target);
  return {
    state: "ready",
    file: { kind: "file", sizeBytes: "42", previewable },
  };
};
described.asked = [];
const row = () => screen.getByRole("listitem");
const trigger = () => row().querySelector(".run-output-file");
async function openActions(keyboard = false) {
  const node = trigger();
  if (keyboard) fireEvent.keyDown(node, { key: "F10", shiftKey: true });
  else fireEvent.contextMenu(node, { clientX: 30, clientY: 20 });
  return screen.findByRole("menu");
}
async function chooseFileAction(name) {
  await openActions();
  fireEvent.click(screen.getByRole("menuitem", { name }));
}
test("an available binary file opens its panel on click and keeps its delivery menu separate", async () => {
  const previews = [],
    requests = [];
  described.asked = [];
  render(
    view({
      onPreview: (...args) => previews.push(args),
      describe: described(false),
      onReference: async () => "edit_prepared",
      onAction: async (...args) => {
        requests.push(args);
        return "ready";
      },
    }),
  );
  assert.equal(trigger().getAttribute("aria-label"), "年度报告.docx");
  assert.equal(
    trigger().querySelector(".run-output-name").textContent,
    "年度报告.docx",
  );
  assert.equal(row().querySelector(".run-output-meta").textContent, "42 B");
  assert.match(trigger().title, /results\/年度报告.docx.*42 bytes/);
  await waitFor(() => assert.equal(trigger().tagName, "BUTTON"));
  assert.deepEqual(described.asked, [target]);
  fireEvent.click(trigger());
  assert.deepEqual(previews, [["3", output.displayPath, trigger()]]);
  await openActions(true);
  assert.equal(
    screen
      .getByRole("menuitem", { name: "Open in default app" })
      .getAttribute("aria-disabled"),
    "true",
  );
  assert.equal(requests.length, 0);
  fireEvent.click(screen.getByRole("menuitem", { name: "Check file" }));
  await screen.findByText("Matched delivered content when checked");
  assert.deepEqual(requests[0].slice(0, 2), [target, "check"]);
  await openActions();
  assert.equal(previews.length, 1);
  assert.ok(screen.getByRole("menuitem", { name: "Copy path" }));
});
test("an updated file keeps its extension and a compact status alongside its name", () => {
  const name = "年度财务分析与部门预算执行情况汇总报告.2026.final.MD";
  const displayPath = `results/${name}`;
  render(view({ outputs: [{ ...output, displayPath, updated: true }] }));
  const label = trigger().querySelector(".run-output-name");
  assert.equal(label.textContent, name);
  assert.equal(label.lastElementChild.textContent, ".MD");
  const status = "File changed during this turn";
  assert.equal(row().querySelector(".run-output-meta").textContent, "Updated");
  const description = `${displayPath} · ${status}`;
  assert.equal(trigger().title, description);
  assert.ok(screen.getByRole("group", { name, description }));
});
// A video generated before every output was read: no bytes to check.
const unreadClip = {
  ...output,
  id: "04".repeat(16),
  displayPath: "generated-videos/clip.mp4",
  kind: "video",
  sizeBytes: null,
  open: "default_app",
};
test("an output with no recorded bytes shows no size and offers no check", async () => {
  const requests = [];
  render(
    view({
      outputs: [unreadClip],
      loadPreview: () => new Promise(() => {}),
      onAction: async (...args) => {
        requests.push(args);
        return "revealed";
      },
    }),
  );
  assert.equal(
    trigger().querySelector(".run-output-name").textContent,
    "clip.mp4",
  );
  assert.ok(!row().querySelector(".run-output-meta"));
  assert.equal(trigger().title, "generated-videos/clip.mp4");
  await openActions();
  assert.ok(screen.getByRole("menuitem", { name: "Open in default app" }));
  assert.equal(screen.queryByRole("menuitem", { name: "Check file" }), null);
  await chooseFileAction("Open folder");
  await waitFor(() => assert.equal(requests.length, 1));
  // Addressed as an output like every other.
  assert.deepEqual(requests[0].slice(0, 2), [
    { kind: "output", taskId: "3", runId: "7", outputId: unreadClip.id },
    "reveal",
  ]);
});
test("a hidden or unreachable output offers nothing to open or act on", async () => {
  const props = { outputs: [unreadClip] };
  const mounted = render(view(props));
  for (const change of [
    { disabled: true },
    {
      outputs: [
        { ...unreadClip, displayPath: "", redacted: true, open: undefined },
      ],
    },
  ]) {
    await act(async () => mounted.rerender(view({ ...props, ...change })));
    assert.equal(trigger().tagName, "SPAN");
    fireEvent.click(trigger());
  }
  assert.equal(
    trigger().querySelector(".run-output-name").textContent,
    "File path hidden",
  );
  fireEvent.contextMenu(trigger());
  assert.equal(screen.queryByRole("menu"), null);
});
test("a row the preview can show previews the file on click once the Host says so", async () => {
  const previews = [];
  const notes = { ...output, displayPath: "results/notes.md" };
  render(
    view({
      outputs: [notes],
      onPreview: (...args) => previews.push(args),
      describe: described(true),
    }),
  );
  // Before the Host answers, the row is not a preview button.
  assert.equal(trigger().tagName, "SPAN");
  await waitFor(() => assert.equal(trigger().tagName, "BUTTON"));
  fireEvent.click(trigger());
  assert.deepEqual(previews, [["3", notes.displayPath, trigger()]]);
});
test("a delivery cannot open without a connection, workspace access, a visible path and a ready description", async () => {
  const previews = [];
  const props = {
    onPreview: (...args) => previews.push(args),
    describe: described(false),
  };
  const mounted = render(view(props));
  await waitFor(() => assert.equal(trigger().tagName, "BUTTON"));
  for (const change of [
    { disabled: true },
    { onPreview: undefined },
    { outputs: [{ ...output, redacted: true }] },
    { describe: async () => ({ state: "restricted", file: null }) },
  ]) {
    await act(async () => mounted.rerender(view({ ...props, ...change })));
    assert.equal(trigger().tagName, "SPAN");
    fireEvent.click(trigger());
    assert.deepEqual(previews, []);
  }
});
test("delivery checks distinguish changed content and expose a truthful result", async () => {
  let resolve;
  render(
    view({
      onAction: () =>
        new Promise((r) => {
          resolve = r;
        }),
    }),
  );
  await chooseFileAction("Check file");
  await openActions();
  assert.equal(
    screen
      .getByRole("menuitem", { name: "Open folder" })
      .getAttribute("aria-disabled"),
    "true",
  );
  fireEvent.keyDown(screen.getByRole("menu"), { key: "Escape" });
  resolve("changed");
  await screen.findByText("Changed since delivery");
});
test("a check under way says so under its row and can be cancelled there", async () => {
  let signal;
  render(
    view({
      onAction: (_target, _action, s) => {
        signal = s;
        return new Promise(() => {});
      },
    }),
  );
  await chooseFileAction("Check file");
  assert.ok(await screen.findByText("Checking file…"));
  assert.ok(row().contains(screen.getByText("Checking file…")));
  fireEvent.click(screen.getByRole("button", { name: "Cancel" }));
  assert.equal(signal.aborted, true);
  assert.ok(screen.getByText("Cancelling…"));
  assert.equal(screen.getByRole("button", { name: "Cancel" }).disabled, true);
});
test("cancellation through the reopened file menu waits for the Host; unknown save results remain visible", async () => {
  let finish, fail, signal;
  render(
    view({
      onAction: (_target, _action, s) => {
        signal = s;
        return new Promise((resolve, reject) => {
          finish = resolve;
          fail = reject;
        });
      },
    }),
  );
  for (const unknown of [false, true]) {
    await chooseFileAction("Save as…");
    await chooseFileAction("Cancel");
    assert.equal(signal.aborted, true);
    assert.equal(
      row().querySelector(".file-menu-scope").getAttribute("aria-busy"),
      "true",
    );
    if (unknown) {
      fail(new Error("Transport disconnected"));
      await screen.findByText(
        "Save result is unconfirmed. Check the selected location.",
      );
    } else {
      finish("saved");
      await waitFor(() =>
        assert.equal(
          row().querySelector(".file-menu-scope").getAttribute("aria-busy"),
          "false",
        ),
      );
      assert.equal(screen.queryByRole("status"), null);
    }
  }
});
test("switching task, redaction and disconnection discard stale file references", async () => {
  let complete, signal;
  const references = [];
  const props = {
    onAction: (_target, _action, s) => {
      signal = s;
      return new Promise((resolve) => {
        complete = resolve;
      });
    },
    onReference: (...args) => {
      references.push(args);
      return "edit_prepared";
    },
  };
  const mounted = render(view(props));
  for (const change of [
    { taskId: "4" },
    { disabled: true },
    { outputs: [{ ...output, redacted: true }] },
  ]) {
    mounted.rerender(view(props));
    await chooseFileAction("Reference in conversation");
    mounted.rerender(view({ ...props, ...change }));
    assert.equal(signal.aborted, true);
    complete("ready");
    await waitFor(() => assert.equal(screen.queryByRole("status"), null));
    assert.deepEqual(references, []);
  }
  assert.equal(
    trigger().querySelector(".run-output-name").textContent,
    "File path hidden",
  );
  assert.ok(!row().querySelector(".run-output-meta"));
  assert.doesNotMatch(row().outerHTML, /年度报告|results\/|docx/i);
  fireEvent.contextMenu(trigger());
  assert.equal(screen.queryByRole("menu"), null);
});
test("references use the current-file check first; the menu respects composition and Host open capabilities", async () => {
  const checks = [],
    references = [],
    previews = [];
  let finish;
  const props = {
    onAction: (...args) => {
      checks.push(args);
      return new Promise((resolve) => {
        finish = resolve;
      });
    },
    onPreview: (...args) => previews.push(args),
    describe: described(true),
  };
  const mounted = render(view(props));
  await openActions();
  assert.equal(
    screen
      .getByRole("menuitem", { name: "Reference in conversation" })
      .getAttribute("aria-disabled"),
    "true",
  );
  assert.equal(screen.queryByRole("menuitem", { name: "View source" }), null);
  fireEvent.keyDown(screen.getByRole("menu"), { key: "Escape" });
  mounted.rerender(
    view({
      ...props,
      outputs: [
        { ...output, displayPath: "results/index.html", open: "browser" },
      ],
      onReference: (...args) => {
        references.push(args);
        return "edit_prepared";
      },
    }),
  );
  await waitFor(() => assert.equal(trigger().tagName, "BUTTON"));
  fireEvent.click(screen.getByRole("button", { name: "More file actions" }));
  assert.ok(await screen.findByRole("menuitem", { name: "Open in browser" }));
  fireEvent.click(screen.getByRole("menuitem", { name: "View source" }));
  assert.deepEqual(previews, [["3", "results/index.html", trigger()]]);
  await chooseFileAction("Reference in conversation");
  assert.equal(checks[0][1], "check_current");
  assert.deepEqual(references, []);
  finish("ready");
  await waitFor(() => assert.equal(references.length, 1));
  assert.deepEqual(references[0], [target, "results/index.html", checks[0][2]]);
});

function deliveries(...paths) {
  return paths.map((displayPath, index) => ({
    ...output,
    id: String(index + 1).padStart(32, "0"),
    displayPath,
  }));
}
const outputNames = () =>
  screen
    .queryAllByRole("listitem")
    .map((item) => item.querySelector(".run-output-name").textContent);
const searchFiles = () =>
  screen.getByRole("searchbox", { name: "Search files" });

test("file search matches names, paths and extensions without exposing a redacted delivery", () => {
  const mounted = render(view({ outputs: [] }));
  assert.equal(screen.queryByRole("searchbox"), null);
  const outputs = deliveries(
    "Review/Notes.MD",
    "Final/Report.docx",
    "Private/Budget.zip",
  );
  outputs[2].redacted = true;
  mounted.rerender(view({ outputs }));
  const search = searchFiles();
  const names = ["Notes.MD", "Report.docx", "File path hidden"];
  assert.deepEqual(outputNames(), names);
  assert.equal(screen.queryByRole("button", { pressed: false }), null);
  for (const [value, expected] of [
    ["nOteS", ["Notes.MD"]],
    ["FINAL/", ["Report.docx"]],
    [".md", ["Notes.MD"]],
    ["private", []],
    ["Budget", []],
    [".zip", []],
  ]) {
    fireEvent.change(search, { target: { value } });
    assert.deepEqual(outputNames(), expected);
  }
  assert.ok(screen.getByText("No matching files"));
  fireEvent.click(screen.getByRole("button", { name: "Clear search" }));
  assert.equal(search.value, "");
  assert.deepEqual(outputNames(), names);
});

test("file categories expand to show only available types and toggle back to delivery order", () => {
  const categories = [
    ["Documents", ["Brief.pdf", "Notes.MD", "Report.docx"]],
    ["Spreadsheets", ["Data.csv", "Sales.XLSX"]],
    ["Slides", ["Deck.pptx"]],
    ["Code", ["script.ts"]],
    ["Images", ["Photo.png"]],
    ["Videos", ["Clip.mp4"]],
    ["Archives", ["Files.zip"]],
    ["Other", ["README"]],
  ];
  const names = categories.flatMap(([, files]) => files);
  render(view({ outputs: deliveries(...names) }));
  const visibleCategories = () =>
    screen
      .getAllByRole("button", { pressed: false })
      .map((button) => button.textContent);
  assert.deepEqual(
    visibleCategories(),
    categories.slice(0, 4).map(([name]) => name),
  );
  fireEvent.click(screen.getByRole("button", { name: "Show more categories" }));
  for (const [name, files] of categories) {
    fireEvent.click(screen.getByRole("button", { name, pressed: false }));
    assert.deepEqual(outputNames(), files);
    fireEvent.click(screen.getByRole("button", { name, pressed: true }));
    assert.deepEqual(outputNames(), names);
  }
  fireEvent.click(
    screen.getByRole("button", { name: "Show fewer categories" }),
  );
  assert.equal(visibleCategories().length, 4);
});

test("every output is in the one list in Host order, an image or a video under the kind the Host gave", () => {
  const [report, photo] = deliveries("Report.docx", "photo.png");
  const generated = (kind, displayPath) => ({
    ...output,
    id: (kind === "image" ? "0a" : "0b").repeat(16),
    kind,
    displayPath,
  });
  render(
    view({
      outputs: [
        report,
        generated("image", "generated-images/sky.webp"),
        photo,
        generated("video", "generated-videos/clip.bin"),
      ],
    }),
  );
  const all = ["Report.docx", "sky.webp", "photo.png", "clip.bin"];
  assert.deepEqual(outputNames(), all);
  assert.match(
    screen.getByRole("heading", { level: 3, name: /All files/ }).textContent,
    /4$/,
  );
  assert.equal(screen.queryByRole("heading", { name: /Generated/ }), null);
  fireEvent.click(
    screen.getByRole("button", { name: "Images", pressed: false }),
  );
  assert.deepEqual(outputNames(), ["sky.webp", "photo.png"]);
  fireEvent.click(
    screen.getByRole("button", { name: "Images", pressed: true }),
  );
  // The Host said video, whatever the name says.
  fireEvent.click(
    screen.getByRole("button", { name: "Videos", pressed: false }),
  );
  assert.deepEqual(outputNames(), ["clip.bin"]);
  fireEvent.click(
    screen.getByRole("button", { name: "Videos", pressed: true }),
  );
  fireEvent.change(searchFiles(), { target: { value: "SKY" } });
  assert.deepEqual(outputNames(), ["sky.webp"]);
});

test("a row is the kind its record says, and only a file or older history asks the Host", async () => {
  const asked = [];
  const make = (id, kind, displayPath) => ({
    ...output,
    id: id.repeat(16),
    kind,
    displayPath,
  });
  render(
    view({
      outputs: [
        make("0a", "image", "pictures/sky.png"),
        make("0b", "video", "clips/wave.mp4"),
        // What it holds now is a picture; it was shown as a file.
        make("0c", "file", "notes/plan.txt"),
        // Older history has no kind: the Host says what it holds.
        make("0d", null, "pictures/old.png"),
      ],
      describe: async (target) => {
        asked.push(target.outputId);
        return {
          state: "ready",
          file: { kind: "image", sizeBytes: "42", width: 4, height: 3 },
        };
      },
      loadPreview: async () => ({
        state: "missing",
        content: "",
        truncated: false,
        redacted: false,
      }),
      onPreview: () => {},
    }),
  );
  await waitFor(() => assert.equal(asked.length, 2));
  assert.deepEqual(asked, ["0c".repeat(16), "0d".repeat(16)]);
  const rows = () => [...document.querySelectorAll(".run-output")];
  await waitFor(() =>
    assert.deepEqual(
      rows().map((item) => item.dataset.kind),
      ["image", "video", "file", "image"],
    ),
  );
  // One kind of row: a picture or a cover beside an image or a video only.
  assert.deepEqual(
    rows().map((item) => item.querySelector(".run-output-media") !== null),
    [true, true, false, true],
  );
});

test("search and category filters combine without repeating Host descriptions or changing file actions", async () => {
  const outputs = deliveries("Report.csv", "Notes.md", "Report.pdf");
  const previews = [],
    actions = [];
  described.asked = [];
  render(
    view({
      outputs,
      describe: described(true),
      onPreview: (...args) => previews.push(args),
      onAction: async (...args) => {
        actions.push(args);
        return "ready";
      },
    }),
  );
  await screen.findByRole("button", { name: "Report.pdf" });
  assert.equal(screen.getAllByRole("button", { pressed: false }).length, 2);
  assert.equal(
    screen.queryByRole("button", { name: "Show more categories" }),
    null,
  );
  fireEvent.click(screen.getByRole("button", { name: "Documents" }));
  const search = searchFiles();
  fireEvent.change(search, { target: { value: "csv" } });
  assert.ok(screen.getByText("No matching files"));
  fireEvent.keyDown(search, { key: "Escape" });
  assert.equal(search.value, "");
  assert.deepEqual(outputNames(), ["Notes.md", "Report.pdf"]);
  fireEvent.change(search, { target: { value: "report" } });
  assert.deepEqual(outputNames(), ["Report.pdf"]);
  fireEvent.click(screen.getByRole("button", { name: "Report.pdf" }));
  assert.deepEqual(previews, [["3", "Report.pdf", trigger()]]);
  await chooseFileAction("Check file");
  await screen.findByText("Matched delivered content when checked");
  const targets = outputs.map(({ id }) => ({ ...target, outputId: id }));
  assert.deepEqual(actions[0].slice(0, 2), [targets[2], "check"]);
  fireEvent.change(search, { target: { value: "missing" } });
  fireEvent.click(screen.getByRole("button", { name: "Clear filters" }));
  assert.equal(search.value, "");
  assert.deepEqual(outputNames(), ["Report.csv", "Notes.md", "Report.pdf"]);
  assert.deepEqual(described.asked, targets);
});

test("the output list asks again about the files whose content changed, and about no other", async () => {
  // A file, and one from older history whose kind only the Host knows.
  const outputs = ["report.docx", "notes.md", "old.csv"].map(
    (displayPath, index) => ({
      ...output,
      id: String(11 * (index + 1)).repeat(16),
      displayPath,
      kind: index === 2 ? null : "file",
    }),
  );
  const asked = [];
  const props = {
    onPreview() {},
    describe: async ({ outputId }) => {
      asked.push(outputs.find((item) => item.id === outputId).displayPath);
      return {
        state: "ready",
        file: { kind: "file", sizeBytes: "42", previewable: true },
      };
    },
  };
  const names = () =>
    Array.from(document.querySelectorAll("button.run-output-file"), (button) =>
      button.getAttribute("aria-label"),
    );
  const all = outputs.map(({ displayPath }) => displayPath);
  const mounted = render(view({ ...props, outputs }));
  await waitFor(() => assert.deepEqual(names(), all));
  assert.deepEqual(asked.splice(0), all);

  // Shown again as they were.
  mounted.rerender(
    view({ ...props, outputs: outputs.map((item) => ({ ...item })) }),
  );
  await act(async () => {});
  assert.deepEqual(asked, []);

  // Other bytes, as many as before. The other rows stay as they are.
  for (const index of [1, 2]) {
    outputs[index] = { ...outputs[index], contentVersion: "0000000000000002" };
    mounted.rerender(view({ ...props, outputs }));
    assert.deepEqual(
      names(),
      all.filter((name) => name !== all[index]),
    );
    await waitFor(() => assert.deepEqual(names(), all));
    assert.deepEqual(asked.splice(0), [all[index]]);
  }

  // After a disconnect every file may have changed.
  mounted.rerender(view({ ...props, outputs, disabled: true }));
  mounted.rerender(view({ ...props, outputs }));
  await waitFor(() => assert.deepEqual(asked, all));
});

// The second turn is a retry: it has no message, and reads under the first.
const manifest = [
  { id: "7", excerpt: "Write it", submittedAtUnixMs: "1790000000000" },
  { id: "8", excerpt: "", submittedAtUnixMs: "1790003600000" },
  { id: "9", excerpt: "Shorten it", submittedAtUnixMs: "1790090000000" },
];
const madeVersions = (...gaps) =>
  gaps.map((unavailable, index) => ({
    runId: manifest[index].id,
    sizeBytes: String(1024 * (index + 1)),
    version: { number: index + 1, unavailable },
  }));
const versionTarget = (runId, outputId = output.id) => ({
  kind: "outputVersion",
  taskId: "3",
  runId,
  outputId,
});
const rowTexts = (rows) =>
  [...rows].map((node) =>
    [".run-output-name", ".run-output-meta"].map(
      (part) => node.querySelector(part)?.textContent.trim() ?? "",
    ),
  );

test("a file's versions are asked for when they are opened, and each opens or saves as it was", async () => {
  const asked = [];
  const opened = [];
  const latest = [];
  const actions = [];
  let answer;
  render(
    view({
      outputs: [{ ...output, versionCount: 3 }],
      manifest,
      describe: described(false),
      loadVersions: (...args) => {
        asked.push(args);
        return new Promise((resolve) => (answer = resolve));
      },
      onPreview: (...args) => latest.push(args),
      onPreviewVersion: (...args) => opened.push(args),
      onAction: async (...args) => {
        actions.push(args.slice(0, 2));
        return actions.length === 1 ? "saved" : "missing";
      },
    }),
  );
  const toggle = screen.getByRole("button", {
    name: "年度报告.docx, 3 versions",
  });
  assert.equal(toggle.getAttribute("aria-expanded"), "false");
  assert.deepEqual(asked, []);
  fireEvent.click(toggle);
  assert.deepEqual(asked, [["3", "7", output.id]]);
  const rows = () => document.querySelectorAll(".output-versions > li");
  // Every row has its place before the Host answered.
  assert.deepEqual(rowTexts(rows()), [
    ["Version 3 · Latest", ""],
    ["Version 2", ""],
    ["Version 1", ""],
  ]);
  // The latest is the file itself: no copy of it says nothing about it.
  await act(async () => answer(madeVersions(null, "cleared", "not_kept")));
  const texts = rowTexts(rows());
  assert.match(texts[0][1], /^Turn 2 · .+ · 3\.0 KB$/);
  assert.match(texts[1][1], /^Turn 1 · .+ · Cleared$/);
  assert.match(texts[2][1], /^Turn 1 · .+ · 1\.0 KB$/);
  const files = [...rows()].map((node) =>
    node.querySelector(".run-output-file"),
  );
  assert.deepEqual(
    files.map((node) => node.tagName),
    ["BUTTON", "SPAN", "BUTTON"],
  );
  fireEvent.click(files[0]);
  assert.deepEqual(latest[0].slice(0, 2), ["3", output.displayPath]);
  fireEvent.click(files[2]);
  assert.deepEqual(opened[0].slice(0, 2), [
    versionTarget("7"),
    { number: 1, unavailable: null },
  ]);
  assert.equal(latest.length, 1);

  // Only a kept copy can be saved, and saving is all there is to do with it.
  const save = screen.getByRole("button", { name: "Save as…, Version 1" });
  await act(async () => fireEvent.click(save));
  assert.deepEqual(actions, [[versionTarget("7"), "save"]]);
  assert.ok(!document.querySelector(".file-menu-status"));
  fireEvent.contextMenu(files[2]);
  const menu = await screen.findByRole("menu");
  assert.deepEqual(
    [...menu.querySelectorAll('[role="menuitem"]')].map((item) =>
      item.textContent.trim(),
    ),
    ["Save as…"],
  );
  // Cleared since it was listed.
  await act(async () =>
    fireEvent.click(screen.getByRole("menuitem", { name: "Save as…" })),
  );
  assert.equal(
    document.querySelector(".file-menu-status").textContent,
    "Cleared",
  );
  fireEvent.click(toggle);
  assert.equal(rows().length, 0);
});

test("versions that cannot be told say so, and a new one is asked about where they are open", async () => {
  const answers = [
    () => Promise.reject(new Error("offline")),
    // The Task or the output went meanwhile.
    async () => [],
    async () => madeVersions(null, null, null),
  ];
  let asked = 0;
  const props = {
    outputs: [{ ...output, versionCount: 2 }],
    manifest,
    loadVersions: () => answers[asked++](),
  };
  const mounted = render(view(props));
  const toggle = screen.getByRole("button", { name: /2 versions$/ });
  for (let attempt = 1; attempt <= 2; attempt++) {
    await act(async () => fireEvent.click(toggle));
    assert.equal(asked, attempt);
    assert.equal(
      document.querySelector(".output-versions").textContent,
      "This file cannot be read right now",
    );
    if (attempt === 1) fireEvent.click(toggle);
  }
  await act(async () =>
    mounted.rerender(
      view({
        ...props,
        outputs: [
          { ...output, versionCount: 3, contentVersion: "0000000000000003" },
        ],
      }),
    ),
  );
  assert.equal(asked, 3);
  assert.equal(document.querySelectorAll(".output-versions > li").length, 3);
  // Nothing is asked for without a connection.
  await act(async () => mounted.rerender(view({ ...props, disabled: true })));
  assert.equal(asked, 3);
  assert.ok(screen.getByRole("button", { name: /2 versions$/ }).disabled);
});

test("a picture written over by later turns is a row for each, told apart by its turn", async () => {
  const picture = {
    ...output,
    id: "05".repeat(16),
    displayPath: "pictures/chart.png",
    kind: "image",
    versionCount: 3,
  };
  const reads = [];
  const opened = [];
  const latest = [];
  render(
    view({
      outputs: [picture, output],
      manifest,
      describe: described(false),
      loadVersions: async () => madeVersions(null, "not_kept", null),
      loadPreview: (target) => {
        reads.push(target);
        return new Promise(() => {});
      },
      onPreview: (...args) => latest.push(args),
      onPreviewVersion: (...args) => opened.push(args),
      onAction: async () => "saved",
    }),
  );
  await waitFor(() => assert.equal(reads.length, 2));
  assert.equal(
    document.querySelector(".output-list-title h3 span").textContent,
    "4",
  );
  assert.ok(!document.querySelector(".output-versions-toggle"));
  const rows = [...document.querySelectorAll(".run-output")];
  const texts = rowTexts(rows);
  assert.deepEqual(
    texts.map(([name]) => name),
    ["chart.png", "chart.png", "chart.png", "年度报告.docx"],
  );
  assert.match(texts[0][1], /^Turn 1 · /);
  assert.match(texts[1][1], /^Turn 1 · .+ · Not kept at the time$/);
  assert.match(texts[2][1], /^Turn 2 · /);
  // Each kept picture is read as its turn left it, the latest from the file.
  assert.deepEqual(reads.map((read) => [read.kind, read.runId]).sort(), [
    ["output", "7"],
    ["outputVersion", "7"],
  ]);
  const file = (index) => rows[index].querySelector(".run-output-file");
  fireEvent.click(file(0));
  assert.deepEqual(opened[0].slice(0, 2), [
    versionTarget("7", picture.id),
    { number: 1, unavailable: null },
  ]);
  assert.equal(file(1).tagName, "SPAN");
  fireEvent.click(file(2));
  assert.deepEqual(latest[0].slice(0, 2), ["3", picture.displayPath]);
  assert.equal(screen.getAllByRole("button", { name: /^Save as…/ }).length, 1);
  // A search takes all of them or none.
  fireEvent.change(screen.getByRole("searchbox"), {
    target: { value: "chart" },
  });
  assert.equal(
    document.querySelector(".output-list-title h3 span").textContent,
    "3",
  );
  assert.deepEqual(
    rows.map((node) => node.hidden),
    [false, false, false, true],
  );
});

test("the output list keeps documents, images and videos in delivery order and releases media on disconnect", async (ctx) => {
  // Older history has no kinds: the Host says what each file holds.
  const outputs = [
    "results/report.mp4",
    "results/visual.dat",
    "results/clip.bin",
  ].map((displayPath, index) => ({
    ...output,
    id: String(11 * (index + 1)).repeat(16),
    displayPath,
    kind: null,
  }));
  const loads = [],
    released = [],
    previews = [];
  ctx.mock.method(window.HTMLMediaElement.prototype, "pause", () => {});
  const props = {
    outputs,
    describe: async (target) => ({
      state: "ready",
      file:
        target.outputId === outputs[0].id
          ? { kind: "file", sizeBytes: "42", previewable: true }
          : target.outputId === outputs[1].id
            ? { kind: "image", width: 1, height: 1, sizeBytes: "42" }
            : { kind: "video", sizeBytes: "42" },
    }),
    onPreview: (...args) => previews.push(args),
    loadPreview: async (target, options) => {
      loads.push([target, options]);
      const lifetime = { valid: () => true, subscribe: () => () => {} };
      return {
        state: "ready",
        content: "",
        truncated: false,
        redacted: false,
        ...(target.outputId === outputs[1].id
          ? {
              image: {
                ...lifetime,
                id: "output-image",
                width: 1,
                height: 1,
                mediaType: "image/png",
                securityEpoch: "1",
                current: () => true,
                src: "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a8k8AAAAASUVORK5CYII=",
                beginDecode: async () => () => {},
              },
            }
          : { video: { ...lifetime, src: "blob:output-video" } }),
        release: () => released.push(target.outputId),
      };
    },
  };
  const rendered = render(view(props));
  await waitFor(() =>
    assert.equal(document.querySelectorAll(".run-output-media").length, 2),
  );
  await waitFor(() =>
    assert.equal(document.querySelectorAll(".run-output-media img").length, 1),
  );
  await waitFor(() =>
    assert.ok(document.querySelector(".run-output-media video")),
  );
  assert.deepEqual(
    [...document.querySelectorAll("[data-output-id]")].map((e) => [
      e.dataset.outputId,
      e.dataset.kind,
    ]),
    outputs.map((o, i) => [o.id, ["file", "image", "video"][i]]),
  );
  assert.equal(
    loads.length,
    2,
    "only the Host-described image and video fetch media",
  );
  assert.ok(
    loads.every(
      ([target]) =>
        target.kind === "output" &&
        target.taskId === "3" &&
        target.runId === "7",
    ),
  );
  const video = document.querySelector(".run-output-media video");
  assert.ok(
    !video.controls && !video.autoplay,
    "a thumbnail has no player controls",
  );
  fireEvent.loadedData(video);
  assert.equal(video.hidden, false);
  fireEvent.click(
    screen.getByRole("button", { name: "Preview results/visual.dat" }),
  );
  assert.deepEqual(previews[0].slice(0, 2), ["3", "results/visual.dat"]);
  fireEvent.click(
    screen.getByRole("button", { name: "Preview results/clip.bin" }),
  );
  assert.deepEqual(previews[1].slice(0, 2), ["3", "results/clip.bin"]);
  rendered.rerender(view({ ...props, disabled: true }));
  assert.equal(document.querySelectorAll(".run-output-media").length, 0);
  assert.equal(
    document.querySelectorAll("[data-output-id]").length,
    3,
    "all delivered file entries remain visible",
  );
  assert.deepEqual(released.sort(), [outputs[1].id, outputs[2].id].sort());
  assert.ok(loads.every(([, options]) => options.signal.aborted));
});

test("a selected video plays in the file preview and loses its source when authority expires", async (ctx) => {
  const { FilePreviewView } = await vite.ssrLoadModule(
    "/src/features/task-panel/FilePreviewView.tsx",
  );
  let valid = true,
    paused = 0;
  const listeners = new Set();
  ctx.mock.method(window.HTMLMediaElement.prototype, "pause", () => {
    paused++;
  });
  const video = {
    src: "blob:selected-video",
    valid: () => valid,
    subscribe: (listener) => {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
  };
  render(
    createElement(
      I18nContext.Provider,
      {
        value: {
          locale: "en-US",
          t: (id, values) => translate("en-US", id, values),
        },
      },
      createElement(FilePreviewView, {
        state: {
          selected: { id: "clip", title: "clip.mp4", displayPath: "clip.mp4" },
          phase: "settled",
          preview: {
            state: "ready",
            content: "",
            truncated: false,
            redacted: false,
            video,
          },
        },
        mode: "preview",
        scrollTop: 0,
        onModeChange() {},
        onScrollTopChange() {},
        onRetry() {},
      }),
    ),
  );
  const player = document.querySelector(".task-panel-preview-video");
  assert.ok(player && player.controls && !player.autoplay);
  assert.equal(player.getAttribute("src"), "blob:selected-video");
  await act(async () => {
    valid = false;
    for (const listener of listeners) listener();
  });
  assert.equal(document.querySelector("video"), null);
  assert.equal(paused, 1);
  assert.ok(screen.getByRole("status"));
});
