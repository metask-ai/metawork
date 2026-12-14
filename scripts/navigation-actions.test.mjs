import assert from "node:assert/strict";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";

// The navigation the app layer provides to features (app/navigation.ts),
// under a HostProvider whose AppConnection never talks to a Host. The parts
// of other features it takes are recorded fakes.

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
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});

const { act, cleanup, render } = await import("./renderer-testing-library.mjs");
const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { useNavigation } = await vite.ssrLoadModule("/src/app/navigation.ts");
const { HostProvider } = await vite.ssrLoadModule(
  "/src/services/react/host.tsx",
);
const { AppConnection } = await vite.ssrLoadModule(
  "/src/services/connection.ts",
);
const { NavigationProvider, useNavigationActions } = await vite.ssrLoadModule(
  "/src/stores/react/navigation.ts",
);
const { navigationStore } = await vite.ssrLoadModule(
  "/src/stores/navigation.ts",
);
const { navigationWriter } = await vite.ssrLoadModule(
  "/src/stores/navigation-writer.ts",
);
const { useStore } = await vite.ssrLoadModule("/src/stores/react/use-store.ts");

test.beforeEach(() => navigationWriter.reset());
test.afterEach(() => {
  cleanup();
  navigationWriter.reset();
});
test.after(async () => {
  await vite.close();
  dom.window.close();
});

/** A snapshot with Task 3 listed, archived or not. */
function snapshot(archived) {
  return {
    taskIndex: [{ id: "3", archived }],
    inbox: { state: "unavailable" },
  };
}

/**
 * useNavigation in a component of its own, providing its actions to
 * `child`. `dispatched` records the App's Task selection; `rerender` gives
 * it another snapshot.
 */
function renderNavigation(ctx, child = null) {
  ctx.mock.method(AppConnection.prototype, "start", () => Promise.resolve());
  ctx.mock.method(AppConnection.prototype, "stop", async () => {});
  const dispatched = [];
  const input = (archived) => ({
    snapshot: snapshot(archived),
    activeTask: null,
    activeTaskId: null,
    dispatch: (action) => dispatched.push(action),
    composer: { current: null },
    modelSetup: {
      open: false,
      finish() {},
      hide() {},
      returnFocus: { current: null },
    },
    renaming: false,
    newTaskProjectId: null,
    leaveHandoff() {},
    prepareNewTaskDraft: () => null,
    search: { opening() {}, closed() {} },
    searchButton: { current: null },
    taskStage: { current: null },
  });
  let navigation;
  function Navigation({ archived }) {
    navigation = useNavigation(input(archived));
    return createElement(
      NavigationProvider,
      { value: navigation.actions },
      child,
    );
  }
  const view = (archived) =>
    createElement(
      HostProvider,
      { client: {} },
      createElement(Navigation, { archived }),
    );
  const rendered = render(view(false));
  return {
    dispatched,
    navigation: () => navigation,
    rerender: (archived) => rendered.rerender(view(archived)),
  };
}

test("the provided actions run the navigation of the latest committed render", async (ctx) => {
  const app = renderNavigation(ctx);
  const actions = app.navigation().actions;
  // Task 3 is archived in the render now: opening it opens the archive.
  app.rerender(true);
  assert.equal(app.navigation().actions, actions, "one object for good");
  await act(async () => actions.openTask("3"));
  assert.deepEqual(app.dispatched, []);
  assert.equal(navigationStore.get().place.settingsOpen, true);
  assert.equal(navigationStore.get().settingsFocus, "archived");
  // Restored in the render now: it opens on the workbench.
  await act(async () => navigationWriter.closeSettings());
  app.rerender(false);
  await act(async () => actions.openTask("3"));
  assert.deepEqual(app.dispatched, [{ type: "task.selected", taskId: "3" }]);
  assert.equal(navigationStore.get().place.settingsOpen, false);
});

test("a feature reads, through the actions, the place its render shows", async (ctx) => {
  const reads = [];
  function Feature() {
    const actions = useNavigationActions();
    const { place } = useStore(navigationStore);
    reads.push(actions.currentPlace() === place);
    return null;
  }
  const app = renderNavigation(ctx, createElement(Feature));
  const navigation = () => app.navigation();
  await act(async () => navigation().openAppPage("skills"));
  await act(async () => navigation().openSettings("account"));
  await act(async () => navigation().openSearch());
  await act(async () => navigation().closeSearch("opener"));
  await act(async () => navigation().closeSettings());
  await act(async () => navigation().openAppPage("workbench"));
  assert.ok(reads.length >= 7, `${reads.length} renders`);
  assert.deepEqual(
    reads.filter((same) => !same),
    [],
    "a render read another place than it shows",
  );
});
