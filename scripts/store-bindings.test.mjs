import assert from "node:assert/strict";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";

import {
  NavigationProvider,
  useNavigationActions,
} from "../frontend/src/stores/react/navigation.ts";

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

const { cleanup, renderHook } = await import("./renderer-testing-library.mjs");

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
