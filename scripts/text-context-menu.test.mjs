import assert from "node:assert/strict";
import test from "node:test";
import { JSDOM } from "jsdom";
import { createServer } from "vite";

const dom = new JSDOM('<div id="root"></div>', { url: "http://localhost/" });
Object.assign(globalThis, {
  window: dom.window,
  document: dom.window.document,
  HTMLElement: dom.window.HTMLElement,
});
const { waitFor } = await import("./renderer-testing-library.mjs");
const vite = await createServer({
  root: "frontend",
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
  plugins: [
    {
      name: "text-menu-entry-fixture",
      enforce: "pre",
      load(id) {
        if (id.endsWith("/src/app/App.tsx"))
          return `
        import { createElement } from "react";
        export default function App() {
          return createElement("main", null,
            createElement("p", null, "Selectable reply"),
            createElement("pre", null, "const value = 1;"),
            createElement("textarea", { defaultValue: "Editable draft" }),
            createElement("input", { defaultValue: "Editable setting" })
          );
        }
      `;
      },
    },
  ],
});
test.after(async () => {
  await vite.close();
  dom.window.close();
});

test("the production entry leaves text context-menu events uncancelled", async () => {
  await vite.ssrLoadModule("/src/main.tsx");
  await waitFor(() => assert.ok(document.querySelector("textarea")));
  for (const selector of ["p", "pre", "textarea", "input"]) {
    const node = document.querySelector(selector);
    const event = new dom.window.MouseEvent("contextmenu", {
      bubbles: true,
      cancelable: true,
      button: 2,
    });
    assert.equal(node.dispatchEvent(event), true, selector);
    assert.equal(event.defaultPrevented, false, selector);
  }
});
