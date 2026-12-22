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
  HTMLElement: dom.window.HTMLElement,
  MutationObserver: dom.window.MutationObserver,
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});

const { act, cleanup, renderHook } =
  await import("./renderer-testing-library.mjs");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { HostProvider } = await vite.ssrLoadModule(
  "/src/services/react/host.tsx",
);
const { AppConnection } = await vite.ssrLoadModule(
  "/src/services/connection.ts",
);
const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
const { useUpdates } = await vite.ssrLoadModule(
  "/src/features/account/hooks.ts",
);
const { decodeUpdateStatus } = await vite.ssrLoadModule(
  "/src/contracts/update-status.ts",
);
const { presentUpdate, updateMarker, updatesShown } = await vite.ssrLoadModule(
  "/src/features/account/update-model.ts",
);

test.afterEach(() => cleanup());
test.after(async () => {
  await vite.close();
  dom.window.close();
});

function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((done, fail) => {
    resolve = done;
    reject = fail;
  });
  return { promise, resolve, reject };
}

const record = (state, extra = "") =>
  `state ${state}\ninstalled 0.4.0\nchannel stable\n${extra}`;
const release = (state, extra = "") =>
  record(state, `version 0.4.1\nsize 9\n${extra}`);

/**
 * useUpdates on a real BridgeClient over a fake window.zero: what the page
 * sends (`sent`, each with its reply), and `emit` for an `updates:status`
 * event. The client waits on no timeout, so an unanswered request stays
 * pending.
 */
async function renderUpdates(ctx) {
  ctx.mock.method(AppConnection.prototype, "start", () => Promise.resolve());
  ctx.mock.method(AppConnection.prototype, "stop", async () => {});
  const sent = [];
  const listeners = new Set();
  const bridge = {
    invoke(command, payload) {
      const reply = deferred();
      sent.push({ command, payload, reply });
      return reply.promise;
    },
    on(name, listener) {
      assert.equal(name, "updates:status");
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
    off() {},
  };
  const client = new BridgeClient({ bridge, commandTimeoutMs: 0 });
  const view = renderHook(() => useUpdates(), {
    wrapper: ({ children }) =>
      createElement(HostProvider, { client }, children),
  });
  return {
    view,
    sent,
    listeners,
    names: () => sent.map((request) => request.command),
    emit: (text) =>
      act(() => {
        for (const listener of [...listeners]) listener(text);
      }),
    answer: (index, value = null) =>
      act(async () => sent[index].reply.resolve(value)),
    refuse: (index, reason) =>
      act(async () => sent[index].reply.reject(new Error(reason))),
  };
}

test("a status record decodes into what the page shows, and nothing the SDK does not write passes", () => {
  assert.deepEqual(
    decodeUpdateStatus(
      release(
        "downloading",
        "downgrade\nreceived 4\npercent 44\nauthorization pending\nlast updated 0.3.9 0.4.0\n",
      ),
    ),
    {
      state: "downloading",
      installed: "0.4.0",
      version: "0.4.1",
      percent: 44,
      reason: null,
      error: null,
      authorization: "pending",
      lastUpdated: { from: "0.3.9", to: "0.4.0" },
      installFailed: null,
    },
  );
  const blocked = decodeUpdateStatus(
    release("ready", "install failed 0.4.0 0.4.1\n"),
  );
  assert.deepEqual(blocked.installFailed, { from: "0.4.0", to: "0.4.1" });
  assert.equal(blocked.state, "ready");
  assert.equal(blocked.lastUpdated, null);
  assert.equal(
    decodeUpdateStatus("state unsupported\ninstalled 0.4.0\nreason read_only\n")
      .reason,
    "read_only",
  );
  for (const bad of [
    null,
    "state idle\ninstalled 0.4.0",
    "state sleeping\ninstalled 0.4.0\n",
    "state idle\n",
    "state idle\ninstalled 0.4.0\nstate idle\n",
    "state idle\ninstalled 0.4.0\nurl https://example.com\n",
    "state error\ninstalled 0.4.0\n",
    "state error\ninstalled 0.4.0\nerror timeout\n",
    "state idle\ninstalled 0.4.0\nerror network\n",
    "state unsupported\ninstalled 0.4.0\n",
    "state available\ninstalled 0.4.0\n",
    "state downloading\ninstalled 0.4.0\nversion 0.4.1\npercent 101\n",
    "state idle\ninstalled 0.4.0\nauthorization granted\n",
    "state idle\ninstalled 0.4.0\nlast updated 0.3.9\n",
    release("ready", "install failed 0.4.1\n"),
    release("ready", "install failed 0.4.0 v0.4.1\n"),
    release("ready", "install failed 0.4.0 0.4.1 0.4.2\n"),
    release("ready", "install blocked 0.4.0 0.4.1\n"),
    release("ready", "install failed 0.4.0 0.4.1\n".repeat(2)),
    // The SDK reports one result of the switch, never both.
    release("ready", "last updated 0.3.9 0.4.0\ninstall failed 0.4.0 0.4.1\n"),
    "state idle\ninstalled v0.4.0\n",
    `state idle\ninstalled 0.4.0\n${"x".repeat(1024)}\n`,
  ])
    assert.throws(() => decodeUpdateStatus(bad), /Invalid Host contract/u);
});

test("each state has its own title, text and buttons, and only some states show a marker", () => {
  const view = (text, platform = "windows") =>
    presentUpdate(decodeUpdateStatus(text), platform);
  // What the check dialog shows for a state: its title, text, buttons.
  const shows = (text, platform) => {
    const shown = view(text, platform);
    return {
      title: shown.title?.id ?? null,
      body: shown.body?.id ?? null,
      installed: shown.installed?.id ?? null,
      detail: shown.detail?.id ?? null,
      buttons: [
        shown.dismiss,
        shown.website ? "updates.website" : null,
        shown.action?.label ?? null,
      ].filter(Boolean),
    };
  };
  assert.deepEqual(shows(record("checking")), {
    title: "updates.checking",
    body: null,
    installed: null,
    detail: null,
    buttons: ["common.close"],
  });
  assert.equal(view(record("checking")).checking, true);
  // Up to date: the version it has, and no second "check for updates". The
  // installed version is a line of its own, which About leaves out.
  assert.deepEqual(view(record("up_to_date")), {
    title: { id: "updates.latest" },
    body: null,
    installed: { id: "updates.latest_detail", values: { version: "0.4.0" } },
    detail: null,
    checking: false,
    progress: null,
    action: null,
    website: false,
    dismiss: "updates.ok",
    canCheck: true,
  });
  assert.deepEqual(view(release("available")).title, {
    id: "updates.available",
    values: { version: "0.4.1" },
  });
  assert.deepEqual(shows(release("available")), {
    title: "updates.available",
    body: null,
    installed: "updates.current_version",
    detail: null,
    buttons: ["updates.later", "updates.download"],
  });
  assert.deepEqual(view(release("available")).installed.values, {
    version: "0.4.0",
  });
  assert.deepEqual(shows(release("available", "authorization required\n")), {
    title: "updates.available",
    body: null,
    installed: "updates.current_version",
    detail: "updates.available_protected",
    buttons: ["updates.later", "updates.update"],
  });
  assert.deepEqual(shows(release("downloading", "percent 37\n")), {
    title: "updates.downloading",
    body: null,
    installed: null,
    detail: null,
    buttons: ["updates.cancel"],
  });
  assert.equal(view(release("downloading", "percent 37\n")).progress, 37);
  assert.equal(view(release("available")).progress, null);
  assert.deepEqual(shows(release("ready")), {
    title: "updates.ready",
    body: "updates.ready_windows",
    installed: null,
    detail: null,
    buttons: ["updates.later", "updates.restart_to_install"],
  });
  assert.equal(view(release("ready"), "macos").body.id, "updates.ready_macos");
  // A restart the launcher could not switch in: the same release and buttons,
  // with what went wrong in place of the ready text.
  const blocked = "install failed 0.4.0 0.4.1\n";
  assert.deepEqual(shows(release("ready", blocked)), {
    title: "updates.install_failed",
    body: "updates.install_failed_detail",
    installed: null,
    detail: null,
    buttons: ["updates.later", "updates.restart_to_install"],
  });
  assert.deepEqual(view(release("ready", blocked)).title.values, {
    version: "0.4.1",
  });
  assert.equal(
    view(release("ready", blocked)).action.action,
    view(release("ready")).action.action,
  );
  // Another release is ready now: the failure was not its own.
  assert.deepEqual(
    shows(record("ready", `version 0.4.2\nsize 9\n${blocked}`)),
    shows(release("ready")),
  );
  // Only a ready release says so; the marker stays the ready one.
  for (const [state, extra] of [
    ["available", ""],
    ["downloading", "percent 37\n"],
    ["error", "error disk\n"],
  ])
    assert.deepEqual(
      view(release(state, extra + blocked)),
      view(release(state, extra)),
      state,
    );
  assert.equal(
    updateMarker(decodeUpdateStatus(release("ready", blocked))),
    "ready",
  );
  assert.deepEqual(shows(release("ready", "authorization required\n")), {
    title: "updates.ready",
    body: "updates.ready_protected",
    installed: null,
    detail: "updates.ready_protected_detail",
    buttons: ["updates.later", "updates.restart_and_install"],
  });
  assert.deepEqual(view(release("ready", "authorization pending\n")), {
    title: { id: "updates.ready", values: { version: "0.4.1" } },
    body: { id: "updates.authorizing" },
    installed: null,
    detail: null,
    checking: false,
    progress: null,
    action: null,
    website: false,
    dismiss: "common.close",
    canCheck: false,
  });
  // A failed check retries the check; a failure that still names a release
  // retries its download. Only a failure a retry may not fix (a feed or an
  // archive that did not verify) offers the website.
  assert.deepEqual(shows(record("error", "error wrong_app\n")), {
    title: "updates.check_failed",
    body: "updates.error_feed",
    installed: null,
    detail: null,
    buttons: ["updates.website", "updates.retry"],
  });
  assert.equal(
    view(record("error", "error wrong_app\n")).action.action,
    "check",
  );
  assert.deepEqual(shows(release("error", "error archive_size\n")), {
    title: "updates.download_failed",
    body: "updates.error_archive",
    installed: null,
    detail: null,
    buttons: ["updates.website", "updates.retry"],
  });
  assert.equal(
    view(release("error", "error archive_size\n")).action.action,
    "download",
  );
  assert.deepEqual(shows(record("error", "error network\n")), {
    title: "updates.check_failed",
    body: "updates.error_network",
    installed: null,
    detail: null,
    buttons: ["common.close", "updates.retry"],
  });
  assert.deepEqual(shows(release("error", "error disk\n")), {
    title: "updates.download_failed",
    body: "updates.error_disk",
    installed: null,
    detail: null,
    buttons: ["common.close", "updates.retry"],
  });
  // While the in-app update works, the website is not offered.
  for (const text of [
    record("checking"),
    record("up_to_date"),
    release("available"),
    release("downloading", "percent 1\n"),
    release("ready"),
  ])
    assert.equal(view(text).website, false, text);
  for (const [reason, body] of [
    ["read_only", "updates.read_only"],
    ["not_installed", "updates.not_installed"],
  ])
    assert.deepEqual(
      shows(`state unsupported\ninstalled 0.4.0\nreason ${reason}\n`),
      {
        title: "updates.cannot_update",
        body,
        installed: null,
        detail: null,
        buttons: ["updates.ok", "updates.website"],
      },
    );
  assert.deepEqual(shows(record("idle")), {
    title: null,
    body: null,
    installed: null,
    detail: null,
    buttons: ["common.close"],
  });
  for (const reason of ["not_configured", "platform"])
    assert.equal(
      updatesShown(
        decodeUpdateStatus(
          `state unsupported\ninstalled 0.4.0\nreason ${reason}\n`,
        ),
      ),
      false,
    );
  assert.equal(updatesShown(null), false);
  const markers = [
    "checking",
    "up_to_date",
    "available",
    "downloading",
    "ready",
    "error",
  ].map((state) =>
    updateMarker(
      decodeUpdateStatus(
        state === "downloading"
          ? release(state, "percent 1\n")
          : state === "error"
            ? record(state, "error network\n")
            : state === "available" || state === "ready"
              ? release(state)
              : record(state),
      ),
    ),
  );
  assert.deepEqual(markers, [
    null,
    null,
    "available",
    "available",
    "ready",
    null,
  ]);
});

test("the page reads the status once, follows the SDK's events and downloads a new release in the background", async (ctx) => {
  const page = await renderUpdates(ctx);
  assert.deepEqual(page.names(), ["native-sdk.updates.status"]);
  assert.equal(page.listeners.size, 1);
  // The start-up check finished before the page subscribed.
  await page.answer(0, release("available"));
  assert.equal(page.view.result.current.status.state, "available");
  assert.deepEqual(page.names(), [
    "native-sdk.updates.status",
    "native-sdk.updates.download",
  ]);
  await page.answer(1);
  // The same release again is no new reason to download.
  await page.emit(release("available"));
  await page.emit(release("downloading", "percent 50\n"));
  assert.equal(page.view.result.current.status.percent, 50);
  await page.emit(release("ready"));
  assert.equal(page.sent.length, 2);
  assert.equal(page.view.result.current.status.state, "ready");
  // A record that fails to decode leaves the last one in place.
  await page.emit("state sleeping\ninstalled 0.4.0\n");
  assert.equal(page.view.result.current.status.state, "ready");
});

test("an event that arrives first wins over the status read", async (ctx) => {
  const page = await renderUpdates(ctx);
  await page.emit(record("checking"));
  await page.answer(0, record("idle"));
  assert.equal(page.view.result.current.status.state, "checking");
});

test("a protected install, a cancelled version and a failed download are not downloaded on their own", async (ctx) => {
  const page = await renderUpdates(ctx);
  await page.answer(0, release("available", "authorization required\n"));
  assert.deepEqual(page.names(), ["native-sdk.updates.status"]);
  // The person starts it.
  await act(async () => page.view.result.current.act("download"));
  assert.equal(page.names().at(-1), "native-sdk.updates.download");
  await page.answer(1);
  await page.emit(
    release("downloading", "authorization required\npercent 10\n"),
  );
  await page.emit(release("error", "authorization required\nerror network\n"));
  assert.equal(page.sent.length, 2);

  // A version the person cancelled stays where it is in this run.
  await page.emit(release("available"));
  assert.equal(page.names().at(-1), "native-sdk.updates.download");
  await page.answer(2);
  await page.emit(release("downloading", "percent 10\n"));
  await act(async () => page.view.result.current.act("cancel"));
  assert.equal(page.names().at(-1), "native-sdk.updates.cancel");
  // The SDK posts the cancelled state before it answers.
  await page.emit(release("available"));
  await page.answer(3);
  assert.equal(page.sent.length, 4);
  assert.equal(page.view.result.current.pending, null);
  // Asked for, it downloads again.
  await act(async () => page.view.result.current.act("download"));
  assert.equal(page.names().at(-1), "native-sdk.updates.download");
  await page.answer(4);
  // A newer release is a new reason to download.
  await page.emit(record("available", "version 0.4.2\nsize 9\n"));
  assert.equal(page.names().at(-1), "native-sdk.updates.download");
  assert.equal(page.sent.length, 6);
});

test("a refused action is reported until the next action or state", async (ctx) => {
  const page = await renderUpdates(ctx);
  await page.answer(0, release("ready"));
  let finished;
  await act(async () => {
    page.view.result.current.act("restart");
  });
  assert.equal(page.view.result.current.pending, "restart");
  // A second action while one is in flight is not sent.
  await act(async () => page.view.result.current.act("check"));
  assert.equal(page.sent.length, 2);
  await page.refuse(1, "restart_failed");
  assert.equal(page.view.result.current.refused, "restart");
  assert.equal(page.view.result.current.pending, null);
  await page.emit(record("idle"));
  assert.equal(page.view.result.current.refused, null);
  await act(async () => page.view.result.current.act("check"));
  await page.refuse(2, "busy");
  assert.equal(page.view.result.current.refused, "check");
  await act(async () => {
    finished = page.view.result.current.act("check");
  });
  assert.equal(page.view.result.current.refused, null);
  await page.answer(3);
  assert.equal(finished, undefined);
  assert.deepEqual(page.names(), [
    "native-sdk.updates.status",
    "native-sdk.updates.restart",
    "native-sdk.updates.check",
    "native-sdk.updates.check",
  ]);
});

test("unmounting stops following the SDK's events", async (ctx) => {
  const page = await renderUpdates(ctx);
  assert.equal(page.listeners.size, 1);
  page.view.unmount();
  assert.equal(page.listeners.size, 0);
});

test("without a Native bridge the page subscribes to nothing, reads nothing and shows no updater", async (ctx) => {
  ctx.mock.method(AppConnection.prototype, "start", () => Promise.resolve());
  ctx.mock.method(AppConnection.prototype, "stop", async () => {});
  // As the whole-App harnesses do: the client reports itself available and
  // answers requests, but the page has no Native bridge to carry events.
  ctx.mock.method(BridgeClient.prototype, "available", () => true);
  const sent = [];
  ctx.mock.method(BridgeClient.prototype, "invoke", async (command) => {
    sent.push(command);
    return null;
  });
  assert.equal(globalThis.window.zero, undefined);
  const client = new BridgeClient({ commandTimeoutMs: 0 });
  assert.equal(client.updates.available(), false);
  assert.equal(
    typeof client.updates.onStatus(
      () => {},
      () => {},
    ),
    "function",
  );
  const view = renderHook(() => useUpdates(), {
    wrapper: ({ children }) =>
      createElement(HostProvider, { client }, children),
  });
  await act(async () => {});
  assert.equal(view.result.current.status, null);
  assert.deepEqual(
    sent.filter((command) => command.startsWith("native-sdk.updates.")),
    [],
  );
});
