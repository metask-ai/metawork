import assert from "node:assert/strict";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement, useState } from "react";

import { navigationStore } from "../frontend/src/stores/navigation.ts";
import { navigationWriter } from "../frontend/src/stores/navigation-writer.ts";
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

const { act, cleanup, fireEvent, render, screen } =
  await import("./renderer-testing-library.mjs");

test.beforeEach(() => navigationWriter.reset());
test.afterEach(() => {
  cleanup();
  navigationWriter.reset();
});
test.after(() => dom.window.close());

const place = () => navigationStore.get().place;

test("the store starts on the workbench with nothing over it", () => {
  assert.deepEqual(navigationStore.get(), {
    place: { route: "workbench", settingsOpen: false, searchOpen: false },
    settingsFocus: "title",
    notificationTaskMissing: null,
  });
});

test("a place is one object until the page, Settings or search changes", () => {
  const notices = [];
  const unsubscribe = navigationStore.subscribe(() =>
    notices.push(navigationStore.get()),
  );
  try {
    const first = place();
    // Writes that change nothing keep the object and tell no one.
    navigationWriter.setRoute("workbench");
    navigationWriter.closeSettings();
    navigationWriter.setSearchOpen(false);
    assert.equal(place(), first);
    assert.equal(notices.length, 0);
    // Each part replaces it.
    navigationWriter.setRoute("skills");
    const skills = place();
    assert.notEqual(skills, first);
    assert.deepEqual(skills, {
      route: "skills",
      settingsOpen: false,
      searchOpen: false,
    });
    navigationWriter.openSettings("account");
    const settings = place();
    assert.notEqual(settings, skills);
    assert.equal(settings.settingsOpen, true);
    assert.equal(navigationStore.get().settingsFocus, "account");
    navigationWriter.setSearchOpen(true);
    const search = place();
    assert.notEqual(search, settings);
    assert.equal(search.searchOpen, true);
    // Settings moved to another section is the same place.
    navigationWriter.openSettings("models");
    assert.equal(place(), search);
    assert.equal(navigationStore.get().settingsFocus, "models");
    navigationWriter.openSettings("models");
    // Leaving and coming back is a place of its own, though equal.
    navigationWriter.setSearchOpen(false);
    navigationWriter.closeSettings();
    navigationWriter.setRoute("workbench");
    assert.deepEqual(place(), first);
    assert.notEqual(place(), first);
    assert.equal(notices.length, 7);
  } finally {
    unsubscribe();
  }
});

test("a notification whose Task is missing is a new number each time, and clearing it keeps the place", () => {
  const first = place();
  let told = 0;
  const unsubscribe = navigationStore.subscribe(() => told++);
  try {
    navigationWriter.notificationTaskMissing();
    const missing = navigationStore.get().notificationTaskMissing;
    assert.equal(typeof missing, "number");
    navigationWriter.notificationTaskMissing();
    assert.ok(navigationStore.get().notificationTaskMissing > missing);
    // Opening Settings keeps what the Task list says.
    navigationWriter.openSettings("account");
    assert.ok(navigationStore.get().notificationTaskMissing > missing);
    navigationWriter.closeSettings();
    navigationWriter.clearNotificationTaskMissing();
    assert.equal(navigationStore.get().notificationTaskMissing, null);
    // Clearing what is clear tells no one.
    const before = told;
    navigationWriter.clearNotificationTaskMissing();
    assert.equal(told, before);
    assert.deepEqual(place(), first);
  } finally {
    unsubscribe();
  }
});

test("reset returns to the first place and tells the readers", () => {
  navigationWriter.setRoute("mcp");
  navigationWriter.openSettings("archived");
  let told = 0;
  const unsubscribe = navigationStore.subscribe(() => told++);
  navigationWriter.reset();
  unsubscribe();
  assert.equal(told, 1);
  assert.deepEqual(navigationStore.get(), {
    place: { route: "workbench", settingsOpen: false, searchOpen: false },
    settingsFocus: "title",
    notificationTaskMissing: null,
  });
});

test("every reader in a render sees the place that render shows", async () => {
  // The App reads the store and renders a feature below it, which reads the
  // place again while it renders, as a page does to remember where it was
  // shown. Writes come from events and from outside React.
  const renders = [];
  function Feature({ shown }) {
    renders.push({ shown, read: place() });
    return null;
  }
  function Shell() {
    const { place: shown } = useStore(navigationStore);
    const [, setCount] = useState(0);
    return createElement(
      "div",
      null,
      createElement(
        "button",
        {
          type: "button",
          onClick: () => {
            navigationWriter.setRoute("scheduled-tasks");
            setCount((count) => count + 1);
          },
        },
        "go",
      ),
      createElement(Feature, { shown }),
    );
  }
  render(createElement(Shell));
  fireEvent.click(screen.getByRole("button", { name: "go" }));
  await act(async () => navigationWriter.openSettings("title"));
  await act(async () => {
    navigationWriter.setSearchOpen(true);
    navigationWriter.closeSettings();
  });
  assert.ok(renders.length >= 4);
  assert.deepEqual(
    renders.filter(({ shown, read }) => shown !== read),
    [],
    "a feature read another place than its render shows",
  );
  assert.deepEqual(renders.at(-1).shown, {
    route: "scheduled-tasks",
    settingsOpen: false,
    searchOpen: true,
  });
});
