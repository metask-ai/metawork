// The real interface, without a window: the whole App in a DOM of its own, over
// a bridge whose other end is the test that started this process. It does what
// a person does: chooses a folder or none, adds the files it was told of, types
// the first message of a new Task, sends it, and waits for the answer on the screen. No request and no
// reply is made up here.
import { fileURLToPath } from "node:url";
import { JSDOM } from "jsdom";
import { hostBridge } from "./host_bridge.mjs";

const [folder, message, answer, ...files] = process.argv.slice(2);
const patience = 60_000;
const host = hostBridge();

const dom = new JSDOM(
  '<!doctype html><html><body><div id="root"></div></body></html>',
  {
    pretendToBeVisual: true,
    url: "http://localhost/",
  },
);
const { window } = dom;
if (!window.PointerEvent) window.PointerEvent = window.MouseEvent;
window.HTMLCanvasElement.prototype.getContext = () => null;
window.matchMedia = (query) => ({
  matches: false,
  media: query,
  addEventListener() {},
  removeEventListener() {},
});
for (const [name, value] of Object.entries({
  hasPointerCapture: () => false,
  setPointerCapture: () => undefined,
  releasePointerCapture: () => undefined,
  scrollIntoView: () => undefined,
}))
  window.HTMLElement.prototype[name] ??= value;
Object.assign(globalThis, {
  window,
  document: window.document,
  Node: window.Node,
  NodeFilter: window.NodeFilter,
  DocumentFragment: window.DocumentFragment,
  Element: window.Element,
  HTMLElement: window.HTMLElement,
  HTMLButtonElement: window.HTMLButtonElement,
  HTMLInputElement: window.HTMLInputElement,
  MutationObserver: window.MutationObserver,
  CustomEvent: window.CustomEvent,
  PointerEvent: window.PointerEvent,
  getComputedStyle: window.getComputedStyle.bind(window),
  requestAnimationFrame: window.requestAnimationFrame.bind(window),
  cancelAnimationFrame: window.cancelAnimationFrame.bind(window),
  CSS: { escape: (value) => value.replace(/["\\]/g, "\\$&") },
  ResizeObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: window.navigator,
});

window.zero = host.bridge;

const { fireEvent, screen, render, waitFor } =
  await import("../../scripts/renderer-testing-library.mjs");
const { default: userEvent } = await import("@testing-library/user-event");
const { createElement } = await import("react");
const { createServer } = await import("vite");
const vite = await createServer({
  root: fileURLToPath(new URL("../../frontend", import.meta.url)),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true, hmr: false, watch: null },
});
let ended = false;
try {
  const { default: App } = await vite.ssrLoadModule("/src/app/App.tsx");
  const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
  const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");
  const t = (id, values) => translate("en-US", id, values);
  render(
    createElement(
      I18nContext.Provider,
      { value: { locale: "en-US", setLocale() {}, t } },
      createElement(App),
    ),
  );
  const user = userEvent.setup({ document });
  const until = (condition) => waitFor(condition, { timeout: patience });
  const composer = () => document.querySelector(".composer-bar textarea");
  const there = (value) => {
    if (!value) throw new Error("not there yet");
    return value;
  };
  await until(() => there(composer() && !composer().disabled));
  if (folder === "chosen") {
    const picker = await until(() =>
      screen.getByRole("combobox", { name: t("workspace.select") }),
    );
    fireEvent.keyDown(picker, { key: "ArrowDown" });
    await user.click(
      await until(() =>
        screen.getByRole("option", { name: t("workspace.add") }),
      ),
    );
    await until(() => there(/workspace$/.test(picker.textContent)));
  }
  // Neither may ever be said, however briefly: that the outcome is unknown, or
  // that the Task cannot be read and has to be loaded again. Nor may the
  // message be anywhere but in the conversation once it is sent: nothing is
  // ahead of it, whatever it waits for.
  const amiss = new Set();
  let sent = false;
  const look = () => {
    for (const id of ["input.unknown", "task.retry_load"])
      if (document.body.textContent.includes(t(id))) amiss.add(id);
    if (document.querySelector(".composer-queue")) amiss.add("queued");
    const reads = document
      .querySelector(".ai-conversation-content")
      ?.textContent.includes(message);
    if (sent && !reads) amiss.add("not in the conversation");
    sent ||= reads;
  };
  new window.MutationObserver(look).observe(document.body, {
    childList: true,
    characterData: true,
    subtree: true,
  });
  if (files.length > 0) {
    await user.click(screen.getByRole("button", { name: t("composer.add") }));
    await user.click(
      await until(() =>
        screen.getByRole("menuitem", { name: t("attachment.add") }),
      ),
    );
    const bar = () => document.querySelector(".composer-bar").textContent;
    await until(() => there(files.every((name) => bar().includes(name))));
  }
  await user.type(composer(), message);
  await user.keyboard("{Enter}");
  await until(() =>
    there(amiss.size > 0 || document.body.textContent.includes(answer)),
  );
  // The turn is still to be saved, and that is shown too.
  await new Promise((resolve) => setTimeout(resolve, 1_000));
  if (amiss.size > 0) throw new Error(`it said ${[...amiss].join(", ")}`);
  ended = true;
} catch (error) {
  console.error(error?.message?.split("\n")[0] ?? error);
}
host.finish(ended, {
  screen: document.body.textContent.replace(/\s+/g, " ").slice(-4000),
});
