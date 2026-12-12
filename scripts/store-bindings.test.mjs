import assert from "node:assert/strict";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement, useState } from "react";
import { createRoot } from "react-dom/client";

import {
  NavigationProvider,
  useNavigationActions,
} from "../frontend/src/stores/react/navigation.ts";
import { useStore } from "../frontend/src/stores/react/use-store.ts";

const dom = new JSDOM("<!doctype html><html><body></body></html>", {
  pretendToBeVisual: true,
  url: "http://localhost/",
});
Object.assign(globalThis, {
  window: dom.window,
  document: dom.window.document,
  Node: dom.window.Node,
  HTMLElement: dom.window.HTMLElement,
  MutationObserver: dom.window.MutationObserver,
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});

const { act, cleanup, renderHook } =
  await import("./renderer-testing-library.mjs");

test.afterEach(() => cleanup());
test.after(() => dom.window.close());

test("navigation actions need the app layer's NavigationProvider", () => {
  const original = console.error;
  console.error = () => {};
  try {
    assert.throws(
      () => renderHook(() => useNavigationActions()),
      /NavigationProvider/,
    );
  } finally {
    console.error = original;
  }
});

test("a feature reaches navigation through the provided actions", () => {
  const calls = [];
  const actions = {
    openTask: (taskId) => calls.push(["openTask", taskId]),
    openNewTaskDraft: (projectId) =>
      calls.push(["openNewTaskDraft", projectId]),
    openAppPage: (route) => calls.push(["openAppPage", route]),
    openSettings: (target) => calls.push(["openSettings", target]),
  };
  const { result } = renderHook(() => useNavigationActions(), {
    wrapper: ({ children }) =>
      createElement(NavigationProvider, { value: actions }, children),
  });
  assert.equal(result.current, actions);
  result.current.openTask("task-1");
  result.current.openNewTaskDraft(null);
  result.current.openAppPage("mcp");
  result.current.openSettings("archived");
  assert.deepEqual(calls, [
    ["openTask", "task-1"],
    ["openNewTaskDraft", null],
    ["openAppPage", "mcp"],
    ["openSettings", "archived"],
  ]);
});

/** A store with the read side every store exports, and a way to change it. */
function testStore(initial) {
  let value = initial;
  const listeners = new Set();
  return {
    get: () => value,
    subscribe(listener) {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
    set(next) {
      value = next;
      for (const listener of [...listeners]) listener();
    },
    listeners,
  };
}

test("useStore renders with the store's value and again when it changes", () => {
  const store = testStore({ count: 1 });
  const { result, unmount } = renderHook(() => useStore(store));
  assert.deepEqual(result.current, { count: 1 });
  act(() => store.set({ count: 2 }));
  assert.deepEqual(result.current, { count: 2 });
  assert.equal(store.listeners.size, 1);
  unmount();
  assert.equal(store.listeners.size, 0);
});

test("useStore renders again only when the selection changes", () => {
  const store = testStore({ count: 1, other: 1 });
  let renders = 0;
  const { result } = renderHook(() => {
    renders++;
    return useStore(store, (state) => state.count);
  });
  assert.equal(result.current, 1);
  assert.equal(renders, 1);
  act(() => store.set({ count: 1, other: 2 }));
  assert.equal(renders, 1);
  act(() => store.set({ count: 3, other: 2 }));
  assert.equal(result.current, 3);
  assert.equal(renders, 2);
});

test("an equality function keeps a selection that builds a new value", () => {
  const store = testStore({ items: ["a"], other: 1 });
  const sameItems = (left, right) =>
    left.length === right.length &&
    left.every((item, index) => item === right[index]);
  let renders = 0;
  const { result } = renderHook(() => {
    renders++;
    return useStore(store, (state) => [...state.items], sameItems);
  });
  const first = result.current;
  act(() => store.set({ items: ["a"], other: 2 }));
  assert.equal(result.current, first);
  assert.equal(renders, 1);
  act(() => store.set({ items: ["a", "b"], other: 2 }));
  assert.deepEqual(result.current, ["a", "b"]);
  assert.equal(renders, 2);
});

test("an inline selector that reads props selects again when they change", () => {
  const store = testStore({ a: "first", b: "second" });
  const { result, rerender } = renderHook(
    ({ field }) => useStore(store, (state) => state[field]),
    { initialProps: { field: "a" } },
  );
  assert.equal(result.current, "first");
  rerender({ field: "b" });
  assert.equal(result.current, "second");
  act(() => store.set({ a: "first", b: "third" }));
  assert.equal(result.current, "third");
});

test("a store write renders in the batch of the code that wrote it", async () => {
  // Outside act, as the connection's callbacks run: React's own scheduling.
  const previous = globalThis.IS_REACT_ACT_ENVIRONMENT;
  globalThis.IS_REACT_ACT_ENVIRONMENT = false;
  const store = testStore(0);
  let setLocal;
  const renders = [];
  function View() {
    const value = useStore(store);
    const [local, set] = useState(0);
    setLocal = set;
    renders.push([value, local]);
    return null;
  }
  const root = createRoot(document.createElement("div"));
  // Waits for a render, however loaded the machine, up to five seconds.
  const until = async (done) => {
    for (let wait = 0; wait < 500 && !done(); wait++)
      await new Promise((resolve) => setTimeout(resolve, 10));
  };
  try {
    root.render(createElement(View));
    await until(() => renders.length > 0);
    renders.length = 0;
    // A store write, then, a microtask later in the same task, state the
    // component keeps itself: the way a security epoch change clears the
    // feedback and readiness follows. They render together, or a render
    // in between shows a combination that never existed.
    setTimeout(() => {
      store.set(1);
      void Promise.resolve().then(() => setLocal(1));
    }, 0);
    await until(() => renders.some(([value, local]) => value && local));
    assert.deepEqual(renders, [[1, 1]]);
  } finally {
    root.unmount();
    globalThis.IS_REACT_ACT_ENVIRONMENT = previous;
  }
});
