import assert from "node:assert/strict";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement as h, useState } from "react";
import { createServer } from "vite";

const dom = new JSDOM("<!doctype html><html><body></body></html>", {
  pretendToBeVisual: true,
  url: "http://localhost/",
});
dom.window.PointerEvent ??= dom.window.MouseEvent;
for (const name of [
  "window",
  "document",
  "Node",
  "NodeFilter",
  "DocumentFragment",
  "Element",
  "HTMLElement",
  "HTMLInputElement",
  "MutationObserver",
  "PointerEvent",
  "CustomEvent",
])
  globalThis[name] = name === "window" ? dom.window : dom.window[name];
globalThis.getComputedStyle = dom.window.getComputedStyle.bind(dom.window);
globalThis.requestAnimationFrame = dom.window.requestAnimationFrame.bind(
  dom.window,
);
globalThis.cancelAnimationFrame = dom.window.cancelAnimationFrame.bind(
  dom.window,
);
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});
HTMLElement.prototype.scrollIntoView ??= () => {};

const { act, cleanup, fireEvent, render, waitFor } =
  await import("./renderer-testing-library.mjs");
const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const load = (file) => vite.ssrLoadModule(`/src/components/ui/${file}`);
const { Menu } = await load("menu.tsx");
const { Select } = await load("select.tsx");
const { Combobox } = await load("combobox.tsx");
const { Dialog } = await load("dialog.tsx");
const { closeOpenMenus } = await load("open-menus.ts");

test.afterEach(() => cleanup());
test.after(async () => {
  await vite.close();
  dom.window.close();
});

const popup = (part, name, child) =>
  h(
    part.Portal,
    null,
    h(
      part.Positioner,
      null,
      h(part.Popup, { "data-testid": name }, child ?? name),
    ),
  );
const shown = (name) =>
  document.querySelector(`[data-testid="${name}"][data-open]`) !== null;
const press = (name) =>
  act(async () => {
    const trigger = document.querySelector(`[data-trigger="${name}"]`);
    fireEvent.mouseDown(trigger);
    fireEvent.click(trigger);
  });

test("menus and select boxes close together from outside; a dialog stays", async () => {
  const changes = [];
  function Controlled() {
    const [open, setOpen] = useState(false);
    return h(
      Select.Root,
      {
        open,
        onOpenChange: (next) => {
          changes.push(next);
          setOpen(next);
        },
      },
      h(Select.Trigger, { "data-trigger": "controlled" }, "controlled"),
      popup(Select, "controlled", h(Select.Item, { value: "a" }, "a")),
    );
  }
  render(
    h(
      "div",
      null,
      h(
        Menu.Root,
        { modal: false },
        h(Menu.Trigger, { "data-trigger": "menu" }, "menu"),
        popup(Menu, "menu", h(Menu.Item, null, "item")),
      ),
      h(Controlled),
      h(
        Combobox.Root,
        { items: ["a"], defaultOpen: true },
        h(Combobox.Trigger, { "data-trigger": "combobox" }, "combobox"),
        popup(Combobox, "combobox", h(Combobox.Input, null)),
      ),
      h(
        Dialog.Root,
        { defaultOpen: true, modal: false },
        h(
          Dialog.Portal,
          null,
          h(Dialog.Popup, { "data-testid": "dialog" }, "dialog"),
        ),
      ),
    ),
  );
  await waitFor(() => assert.ok(shown("combobox")));
  await act(async () => closeOpenMenus());
  await waitFor(() => assert.ok(!shown("combobox")));
  assert.ok(shown("dialog"));

  await press("menu");
  await waitFor(() => assert.ok(shown("menu")));
  await act(async () => closeOpenMenus());
  await waitFor(() => assert.ok(!shown("menu")));

  await press("controlled");
  await waitFor(() => assert.ok(shown("controlled")));
  await act(async () => closeOpenMenus());
  await waitFor(() => assert.ok(!shown("controlled")));
  const heard = [...changes];
  assert.equal(heard.filter((open) => !open).length, 1);

  // Closed, they are not reached again.
  await act(async () => closeOpenMenus());
  assert.deepEqual(changes, heard);
  // Each opens again as before.
  await press("menu");
  await waitFor(() => assert.ok(shown("menu")));
});
