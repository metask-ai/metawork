import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";

import { readNativePackageManifest } from "./package-metadata.mjs";
import { loadSettingsPage } from "./test-support/settings-page.mjs";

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
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  PointerEvent: dom.window.PointerEvent,
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});

if (!HTMLElement.prototype.hasPointerCapture)
  HTMLElement.prototype.hasPointerCapture = () => false;
if (!HTMLElement.prototype.setPointerCapture)
  HTMLElement.prototype.setPointerCapture = () => undefined;
if (!HTMLElement.prototype.releasePointerCapture)
  HTMLElement.prototype.releasePointerCapture = () => undefined;

const { act, cleanup, fireEvent, render, screen, waitFor, within } =
  await import("./renderer-testing-library.mjs");
const { default: userEvent } = await import("@testing-library/user-event");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { AccountIdentity } = await vite.ssrLoadModule(
  "/src/features/account/AccountIdentity.tsx",
);
const { AccountAvatarSession } = await vite.ssrLoadModule(
  "/src/features/account/AccountAvatarSession.tsx",
);
const { AccountSettingsContent } = await vite.ssrLoadModule(
  "/src/features/account/AccountSettingsContent.tsx",
);
const SettingsPage = await loadSettingsPage(vite);
const { AboutSettingsContent } = await vite.ssrLoadModule(
  "/src/features/account/AboutSettingsContent.tsx",
);
const {
  initialAppState: { snapshot },
} = await vite.ssrLoadModule("/src/stores/store.ts");
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");

test.afterEach(() => cleanup());
test.after(async () => {
  await vite.close();
  dom.window.close();
});

const actions = (offered = {}) => ({
  cancel: false,
  retry: false,
  login: false,
  logout: false,
  clear: false,
  ...offered,
});
const account = {
  state: "authenticated",
  actions: actions({ logout: true }),
  errorCode: "none",
  displayName: "Metask User",
  emailHint: "m***@example.com",
  phoneHint: "",
};
const productVersion = readNativePackageManifest(process.cwd()).metadata
  .version;
const updateAvailable = JSON.parse(
  readFileSync(
    new URL("../src/product/update.fixture", import.meta.url),
    "utf8",
  ),
);
const updateFailed = JSON.parse(
  readFileSync(
    new URL("../src/product/update_failed.fixture", import.meta.url),
    "utf8",
  ),
);
const updateControls = {
  disabled: false,
  generation: "1",
  check: async () => true,
  download: async () => true,
  website: async () => true,
};

function identityElement(callbacks, accountView = account, locale = "en-US") {
  return createElement(
    I18nContext.Provider,
    {
      value: {
        locale,
        setLocale() {},
        t: (id, values) => translate(locale, id, values),
      },
    },
    createElement(AccountIdentity, {
      account: accountView,
      updates: {
        checkState: "unchecked",
        checkError: "none",
        checkDiagnostic: null,
        latestVersion: null,
        updateAvailable: false,
        downloadAvailable: false,
        downloadState: "idle",
        downloadError: "none",
        installAvailable: false,
        installState: "idle",
        installError: "none",
      },
      updateControls: {
        disabled: false,
        generation: "1",
        check: async () => true,
        download: async () => true,
        website: async () => true,
      },
      active: false,
      disabled: false,
      cancelDisabled: false,
      onBeginLogin() {},
      onCancel() {},
      onOpenSettings() {},
      onLogout() {},
      ...callbacks,
    }),
  );
}

function renderIdentity(callbacks, accountView = account, locale = "en-US") {
  return render(identityElement(callbacks, accountView, locale));
}

function assertFocused(target) {
  const active = document.activeElement;
  // A pending focus change must not make assert format entire React DOM trees.
  assert.ok(
    active === target,
    `Expected focus on ${target.tagName}, found ${active?.tagName ?? "none"}`,
  );
}

function renderAboutSettings(
  { automaticErrorReports, ...aboutProps } = {},
  locale = "en-US",
) {
  return render(
    createElement(
      I18nContext.Provider,
      {
        value: {
          locale,
          setLocale() {},
          t: (id, values) => translate(locale, id, values),
        },
      },
      createElement(SettingsPage, {
        account: snapshot.account,
        models: snapshot.models,
        automaticWorkspaceRoot: snapshot.automaticWorkspaceRoot,
        customProviderCapabilities: {
          management: false,
          secretCapture: false,
          modelTest: false,
        },
        focusTarget: "title",
        automaticErrorReports,
        aboutContent: createElement(AboutSettingsContent, {
          updates: { ...snapshot.updates, checkState: "unchecked" },
          updateControls,
          ...aboutProps,
        }),
      }),
    ),
  );
}

test("authenticated account identity shows a compact person avatar without an icon picker", async () => {
  window.localStorage.removeItem("metawork.account.avatar");
  const user = userEvent.setup({ document: dom.window.document });
  const { container } = renderIdentity({});

  const trigger = screen.getByRole("button", {
    name: "Account and application menu",
  });
  assert.equal(
    container
      .querySelector(".account-avatar")
      ?.getAttribute("data-avatar-icon"),
    "person",
  );
  assert.notEqual(container.querySelector(".account-avatar svg"), null);
  assert.equal(trigger.getAttribute("aria-description"), "Metask User");
  await user.click(trigger);
  const menu = await screen.findByRole("menu");
  assert.match(menu.textContent, /Metask User/);
  assert.doesNotMatch(menu.textContent, /Metask connected/);

  assert.equal(within(menu).queryByRole("radiogroup"), null);
  assert.equal(within(menu).queryByRole("radio"), null);
});

test("authenticated account without a username uses its email hint", () => {
  window.localStorage.removeItem("metawork.account.avatar");
  const { container } = renderIdentity(
    {},
    {
      state: "authenticated",
      actions: actions({ logout: true }),
      displayName: "",
      emailHint: "m***@example.com",
      phoneHint: "138****8000",
    },
  );

  const trigger = screen.getByRole("button", {
    name: "Account and application menu",
  });
  assert.equal(trigger.getAttribute("aria-description"), "m***@example.com");
  assert.equal(
    container
      .querySelector(".account-avatar")
      ?.getAttribute("data-avatar-icon"),
    "person",
  );
});

test("authenticated phone account uses its masked phone hint", () => {
  window.localStorage.removeItem("metawork.account.avatar");
  const { container } = renderIdentity(
    {},
    {
      state: "authenticated",
      actions: actions({ logout: true }),
      displayName: "",
      emailHint: "",
      phoneHint: "138****8000",
    },
  );

  const trigger = screen.getByRole("button", {
    name: "Account and application menu",
  });
  assert.equal(trigger.getAttribute("aria-description"), "138****8000");
  assert.equal(
    container
      .querySelector(".account-avatar")
      ?.getAttribute("data-avatar-icon"),
    "person",
  );
});

test("authenticated account without profile data uses a neutral identity", () => {
  window.localStorage.removeItem("metawork.account.avatar");
  const { container } = renderIdentity(
    {},
    {
      state: "authenticated",
      actions: actions({ logout: true }),
      displayName: "",
      emailHint: "",
      phoneHint: "",
    },
  );

  const trigger = screen.getByRole("button", {
    name: "Account and application menu",
  });
  assert.equal(trigger.getAttribute("aria-description"), "Signed in");
  assert.equal(
    container
      .querySelector(".account-avatar")
      ?.getAttribute("data-avatar-icon"),
    "person",
  );
});

test("signed-out account identity separates account, status, and login action", async () => {
  let loginCalls = 0;
  const user = userEvent.setup({ document: dom.window.document });
  renderIdentity(
    {
      onBeginLogin() {
        loginCalls += 1;
      },
      onOpenSettings() {},
      onLogout() {},
    },
    {
      state: "signed_out",
      actions: actions({ login: true }),
      displayName: "",
      emailHint: "",
      phoneHint: "",
    },
  );

  const trigger = screen.getByRole("button", {
    name: "Sign in · Account and application menu",
  });
  assert.equal(trigger.textContent, "Sign in");
  assert.equal(trigger.getAttribute("aria-description"), "Not signed in");

  await user.click(trigger);

  const menu = await screen.findByRole("menu", {
    name: "Sign in · Account and application menu",
  });
  assert.doesNotMatch(menu.textContent, /Metask account/);
  assert.doesNotMatch(menu.textContent, /Not signed in/);
  assert.doesNotMatch(menu.textContent, /Sign in to MetaWork/);

  await user.click(
    screen.getByRole("menuitem", { name: "Sign in with Metask" }),
  );
  assert.equal(loginCalls, 1);
});

test("account-menu sign out confirms in place without opening settings", async () => {
  const calls = { settings: 0, logout: 0 };
  const user = userEvent.setup({ document: dom.window.document });
  renderIdentity({
    onOpenSettings() {
      calls.settings += 1;
    },
    onLogout() {
      calls.logout += 1;
    },
  });

  await user.click(
    screen.getByRole("button", { name: "Account and application menu" }),
  );
  const signOutItem = await screen.findByRole("menuitem", {
    name: "Sign out…",
  });
  assert.notEqual(signOutItem.querySelector("svg"), null);
  assert.equal(signOutItem.classList.contains("is-danger"), false);
  await user.click(signOutItem);

  const confirmation = await screen.findByRole("alertdialog");
  assert.match(
    confirmation.textContent,
    /local tasks and history, and workspace files will remain/i,
  );
  assert.deepEqual(calls, { settings: 0, logout: 0 });

  await user.click(screen.getByRole("button", { name: "Cancel" }));
  assert.equal(screen.queryByRole("alertdialog"), null);
  assert.deepEqual(calls, { settings: 0, logout: 0 });

  await user.click(
    screen.getByRole("button", { name: "Account and application menu" }),
  );
  await user.click(await screen.findByRole("menuitem", { name: "Sign out…" }));
  await user.click(
    await screen.findByRole("button", {
      name: "Sign out",
    }),
  );

  assert.deepEqual(calls, { settings: 0, logout: 1 });
  assert.equal(screen.queryByRole("alertdialog"), null);
});

test("checking for updates closes the menu and reports progress, retry and the result in a compact dialog", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const signedOut = { ...account, state: "signed_out" };
  const requests = [];
  const props = {
    updateControls: {
      ...updateControls,
      check: () => new Promise((resolve) => requests.push(resolve)),
    },
  };
  const view = renderIdentity(props, signedOut, "zh-CN");
  const trigger = screen.getByRole("button", { name: /账户与应用菜单/ });
  await user.click(trigger);
  const item = await screen.findByRole("menuitem", {
    name: `检查更新 v${productVersion}`,
  });
  assert.ok(item.querySelector("svg.lucide-circle-arrow-up"));
  const items = screen.getAllByRole("menuitem");
  assert.equal(
    items[items.indexOf(item) - 1],
    screen.getByRole("menuitem", { name: "设置" }),
  );
  assert.equal(screen.queryByRole("menuitem", { name: /关于/ }), null);
  await user.click(item);
  await screen.findByText("正在检查更新…");
  const dialog = screen.getByRole("dialog", { name: "检查更新" });
  assert.equal(screen.queryByRole("menu"), null);
  assert.equal(dialog.querySelector("dl"), null);
  assert.equal(requests.length, 1);
  requests[0](false);
  await screen.findByText("暂时无法执行此操作，请查看当前状态后重试。");
  await user.click(screen.getByRole("button", { name: "重试检查" }));
  assert.equal(requests.length, 2);
  view.rerender(
    identityElement(
      {
        ...props,
        updates: {
          ...updateAvailable,
          updateAvailable: false,
          downloadAvailable: false,
        },
      },
      signedOut,
      "zh-CN",
    ),
  );
  requests[1](true);
  await screen.findByText("当前已是最新版本。");
  assert.ok(screen.getByRole("button", { name: "在浏览器下载" }));
  await user.click(screen.getByRole("button", { name: "确定" }));
  await waitFor(() => assertFocused(trigger));
  await user.click(trigger);
  assert.equal(screen.queryByText("当前已是最新版本。"), null);
  await screen.findByRole("menuitem", { name: "设置" });
  assert.equal(requests.length, 2);
});

test("the update dialog offers an explicit download or website handoff", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const handoffs = [];
  const controls = {
    ...updateControls,
    download: async (version) => {
      handoffs.push(version);
      return true;
    },
    website: async () => {
      handoffs.push("website");
      return true;
    },
  };
  const view = renderIdentity({
    updates: updateAvailable,
    updateControls: controls,
  });
  await user.click(
    screen.getByRole("button", { name: "Account and application menu" }),
  );
  const check = await screen.findByRole("menuitem", {
    name: /Check for updates/,
  });
  assert.equal(
    screen.queryByRole("menuitem", { name: "Download in browser" }),
    null,
  );
  await user.click(check);
  await screen.findByText("Version 0.2.10 is available");
  assert.deepEqual(handoffs, []);
  await user.click(screen.getByRole("button", { name: "Download in browser" }));
  view.rerender(
    identityElement({
      updates: { ...updateAvailable, downloadState: "opened" },
      updateControls: controls,
    }),
  );
  await screen.findByText("Sent to your browser. Check the download there.");
  view.rerender(
    identityElement({
      updates: { ...updateAvailable, downloadAvailable: false },
      updateControls: controls,
    }),
  );
  await screen.findByText(translate("en-US", "updates.package_missing"));
  await user.click(
    screen.getByRole("button", {
      name: translate("en-US", "updates.download"),
    }),
  );
  assert.deepEqual(handoffs, ["0.2.10", "website"]);
  await user.keyboard("{Escape}");
  assert.equal(screen.queryByRole("dialog"), null);
});

test("closing an update check ignores its late response and allows a fresh check", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const requests = [];
  renderIdentity({
    updateControls: {
      ...updateControls,
      check: () => new Promise((resolve) => requests.push(resolve)),
    },
  });
  const trigger = screen.getByRole("button", {
    name: "Account and application menu",
  });
  async function check() {
    await user.click(trigger);
    await user.click(
      await screen.findByRole("menuitem", { name: /Check for updates/ }),
    );
    await screen.findByText(translate("en-US", "updates.checking"));
  }
  await check();
  await user.keyboard("{Escape}");
  await waitFor(() => assertFocused(trigger));
  await check();
  assert.equal(requests.length, 2);
  await act(async () => requests[0](false));
  assert.equal(
    screen.getByRole("status").textContent,
    translate("en-US", "updates.checking"),
  );
  await act(async () => requests[1](false));
  await screen.findByText(translate("en-US", "updates.action_unavailable"));
});

test("the menu offers settings and feedback while update checks are unavailable", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  let feedbackRequests = 0;
  renderIdentity({
    updateControls: { ...updateControls, disabled: true },
    onFeedback: () => {
      feedbackRequests += 1;
    },
  });
  await user.click(
    screen.getByRole("button", { name: "Account and application menu" }),
  );
  const item = await screen.findByRole("menuitem", {
    name: `Check for updates v${productVersion}`,
  });
  assert.equal(item.getAttribute("aria-disabled"), "true");
  assert.ok(screen.getByRole("menuitem", { name: "Settings" }));
  await user.click(screen.getByRole("menuitem", { name: "Send feedback" }));
  assert.equal(feedbackRequests, 1);
});

test("About follows Archived tasks in settings and shows offline metadata in the content pane", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  renderAboutSettings(
    { updateControls: { ...updateControls, disabled: true } },
    "zh-CN",
  );
  const trigger = screen.getByRole("link", { name: "关于", exact: true });
  assert.equal(
    trigger.previousElementSibling,
    screen.getByRole("link", { name: "已归档任务" }),
  );
  assert.equal(trigger.nextElementSibling, null);
  assert.equal(screen.queryByRole("region", { name: "关于 MetaWork" }), null);

  await user.click(trigger);

  const section = await screen.findByRole("region", { name: "关于 MetaWork" });
  assert.equal(trigger.getAttribute("aria-current"), "location");
  assert.equal(screen.getAllByRole("dialog").length, 1);
  const heading = within(section).getByRole("heading", {
    name: "关于 MetaWork",
  });
  await waitFor(() => assertFocused(heading));
  const rows = section.querySelectorAll(".settings-about-row");
  assert.equal(rows.length, 2);
  assert.ok(within(rows[0]).getByText("当前版本"));
  assert.ok(within(rows[0]).getByText(`v${productVersion}`));
  const check = within(rows[0]).getByRole("button", { name: "检查更新" });
  const download = within(rows[0]).getByRole("button", {
    name: "在浏览器下载",
  });
  assert.ok(check.parentElement === download.parentElement);
  assert.equal(check.disabled, true);
  assert.ok(within(rows[1]).getByText("关于我们"));
  assert.equal(within(rows[1]).getAllByRole("button").length, 2);
  assert.equal(
    within(rows[1]).getByRole("button", { name: "前往官网" }).disabled,
    true,
  );
  assert.equal(
    within(rows[1]).getByRole("button", { name: "联系我们" }).disabled,
    true,
  );
  assert.equal(
    within(section).queryByRole("button", { name: "反馈建议" }),
    null,
  );
  await user.click(screen.getByRole("link", { name: "通用" }));
  assert.equal(screen.queryByRole("region", { name: "关于 MetaWork" }), null);
});

test("General settings owns the automatic diagnostic reporting preference", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const changes = [];
  renderAboutSettings(
    {
      automaticErrorReports: {
        enabled: true,
        set: (enabled) => changes.push(enabled),
      },
    },
    "zh-CN",
  );
  const diagnostics = screen.getByRole("region", { name: "隐私与诊断" });
  const toggle = within(diagnostics).getByRole("switch", {
    name: "自动发送诊断报告",
    checked: true,
  });
  assert.equal(within(diagnostics).queryByRole("list"), null);
  await user.click(within(diagnostics).getByText("查看上报内容"));
  const reportContents = await within(diagnostics).findByRole("list");
  const items = within(reportContents).getAllByRole("listitem");
  assert.equal(items.length, 3);
  assert.ok(within(items[0]).getByText("模型错误"));
  assert.ok(within(items[1]).getByText("异常退出"));
  assert.ok(within(items[2]).getByText("每份报告都包含"));
  const exclusions = within(diagnostics).getByText(
    "错误消息原文、对话内容、日志和账号信息都不会随诊断报告发送。",
  );
  assert.ok(reportContents.nextElementSibling === exclusions);
  await user.click(toggle);
  assert.deepEqual(changes, [false]);

  await user.click(screen.getByRole("link", { name: "关于", exact: true }));
  assert.equal(
    screen.queryByRole("switch", { name: "自动发送诊断报告" }),
    null,
  );
});

test("authorization without cancellation keeps app actions available without an empty group", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  renderIdentity(
    {},
    {
      state: "authorizing",
      actions: actions(),
      displayName: "",
    },
  );

  await user.click(
    screen.getByRole("button", { name: "Account and application menu" }),
  );
  const menu = await screen.findByRole("menu", {
    name: "Account and application menu",
  });
  assert.match(menu.textContent, /Finishing Metask sign-in/);
  assert.equal(screen.queryByRole("menuitem", { name: "Cancel" }), null);
  assert.ok(screen.getByRole("menuitem", { name: "Settings" }));
  assert.ok(screen.getByRole("menuitem", { name: /Check for updates/ }));
});

test("account menu offers keyboard sign-in once a lost renewal or cancelled sign-in leaves the account signed out", async () => {
  for (const errorCode of ["token_refresh_failed", "user_cancelled"]) {
    let loginCalls = 0;
    const user = userEvent.setup({ document: dom.window.document });
    renderIdentity(
      {
        onBeginLogin() {
          loginCalls += 1;
        },
      },
      {
        ...account,
        state: "signed_out",
        actions: actions({ login: true }),
        displayName: "",
        emailHint: "",
        errorCode,
      },
    );
    const trigger = screen.getByRole("button", {
      name: "Sign in · Account and application menu",
    });
    await user.click(trigger);
    const loginItem = await screen.findByRole("menuitem", {
      name: "Sign in with Metask",
    });
    loginItem.focus();
    await user.keyboard("{Enter}");
    assert.equal(loginCalls, 1);
    await waitFor(() => assert.equal(screen.queryByRole("menu"), null));
    await waitFor(() => assertFocused(trigger));
    cleanup();
  }
});

test("a held login offers each way out only while it is available", async () => {
  for (const [errorCode, retry] of [
    ["none", false],
    ["metask_service_unavailable", false],
    ["metask_service_unavailable", true],
  ]) {
    const calls = [];
    const user = userEvent.setup({ document: dom.window.document });
    renderIdentity(
      {
        onRetryRefresh: () => calls.push("retry"),
        onBeginLogin: () => calls.push("login"),
      },
      {
        ...account,
        state: "checking",
        displayName: "",
        emailHint: "",
        errorCode,
        actions: actions({ retry, login: true, logout: true }),
      },
    );
    const trigger = screen.getByRole("button", {
      name: "Account and application menu",
    });
    assert.equal(
      trigger.getAttribute("aria-description"),
      errorCode === "none"
        ? "Checking sign-in"
        : "Can't confirm your sign-in yet",
    );
    for (const [name, call, offered] of [
      ["Try again now", "retry", retry],
      ["Sign in again", "login", true],
    ]) {
      await user.click(trigger);
      await screen.findByRole("menu");
      const item = screen.queryByRole("menuitem", { name });
      if (!offered) {
        assert.equal(item, null);
      } else {
        await user.click(item);
        assert.equal(calls.at(-1), call);
      }
      await user.keyboard("{Escape}");
      await waitFor(() => assert.equal(screen.queryByRole("menu"), null));
    }
    cleanup();
  }
});

test("a signed-out account offers reading the store again and clearing what a sign-out left", async () => {
  const calls = [];
  const user = userEvent.setup({ document: dom.window.document });
  renderIdentity(
    {
      onRetryRefresh: () => calls.push("retry"),
      onLogout: () => calls.push("clear"),
    },
    {
      ...account,
      state: "signed_out",
      displayName: "",
      emailHint: "",
      errorCode: "credential_store_read_failed",
      actions: actions({ retry: true, login: true, clear: true }),
    },
  );
  const trigger = screen.getByRole("button", {
    name: "Sign in · Account and application menu",
  });
  for (const [name, call] of [
    ["Try again now", "retry"],
    ["Clear sign-in again", "clear"],
  ]) {
    await user.click(trigger);
    await user.click(await screen.findByRole("menuitem", { name }));
    assert.equal(calls.at(-1), call);
    await waitFor(() => assert.equal(screen.queryByRole("menu"), null));
  }
  await user.click(trigger);
  await screen.findByRole("menu");
  assert.equal(screen.queryByRole("menuitem", { name: "Sign out…" }), null);
});

test("a signed-in account never offers sign-in, whatever its recent error", async () => {
  // Host signs a session out when it needs signing in again; an error on a
  // verified identity is feedback, not a reason to sign in.
  for (const errorCode of [
    "none",
    "refresh_schedule_failed",
    "token_refresh_failed",
    "metask_service_unavailable",
    "credential_store_write_failed",
    "user_cancelled",
  ]) {
    const user = userEvent.setup({ document: dom.window.document });
    renderIdentity({}, { ...account, errorCode });
    await user.click(
      screen.getByRole("button", { name: "Account and application menu" }),
    );
    await screen.findByRole("menu");
    assert.equal(
      screen.queryByRole("menuitem", { name: "Sign in with Metask" }),
      null,
    );
    cleanup();
  }
});

test("native drag exclusions cover mounted menu/dialog portals and their backdrops", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  renderIdentity({});
  await user.click(
    screen.getByRole("button", { name: "Account and application menu" }),
  );
  const menu = await screen.findByRole("menu");
  assert.ok(
    menu.closest("[data-base-ui-portal][data-native-window-drag-exclude]"),
  );
  await user.click(
    await screen.findByRole("menuitem", { name: /Check for updates/ }),
  );
  const dialog = await screen.findByRole("dialog", {
    name: "Check for updates",
  });
  const portal = dialog.closest("[data-base-ui-portal]");
  assert.ok(portal.hasAttribute("data-native-window-drag-exclude"));
  assert.ok(
    portal.querySelector('[class*="fixed inset-0"]'),
    "dialog backdrop must share the excluded portal",
  );
});

test("new version uses a separate corner button without a dropdown arrow or accidental menu", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  let download;
  renderIdentity({
    updates: updateAvailable,
    updateControls: {
      ...updateControls,
      download: async (version) => {
        download = version;
        return true;
      },
    },
  });
  const accountTrigger = screen.getByRole("button", {
    name: "Account and application menu",
  });
  assert.equal(accountTrigger.querySelectorAll("svg").length, 1);
  assert.ok(accountTrigger.querySelector(".account-avatar svg"));
  assert.equal(accountTrigger.querySelector("button"), null);
  const updateTrigger = screen.getByRole("button", {
    name: "View new version 0.2.10",
  });
  assert.equal(updateTrigger.parentElement, accountTrigger.parentElement);
  assert.equal(updateTrigger.parentElement.firstElementChild, updateTrigger);
  assert.ok(updateTrigger.querySelector("svg"));
  assert.equal(updateTrigger.textContent, "Update");
  await user.tab();
  assertFocused(updateTrigger);
  assert.equal(
    (await screen.findByText("Update available")).dataset.instant,
    "focus",
  );
  await user.click(accountTrigger);
  assert.ok(await screen.findByRole("menu"));
  await user.click(updateTrigger);
  assert.equal(screen.queryByRole("menu"), null);
  const dialog = await screen.findByRole("dialog", { name: "MetaWork" });
  assert.match(dialog.textContent, /Version 0.2.10 is available/u);
  assert.equal(download, undefined);
  await user.click(screen.getByRole("button", { name: "Download in browser" }));
  await waitFor(() => assert.equal(download, "0.2.10"));
  await user.keyboard("{Escape}");
  await waitFor(() => assertFocused(updateTrigger));
});

test("invalid download offers an explicit website action without automatically opening it", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  let websites = 0;
  renderIdentity({
    updates: {
      ...updateAvailable,
      downloadState: "failed",
      downloadError: "invalid_link",
    },
    updateControls: {
      ...updateControls,
      website: async () => {
        websites++;
        return true;
      },
    },
  });
  await user.click(
    screen.getByRole("button", { name: "View new version 0.2.10" }),
  );
  assert.match(
    screen.getByRole("alert").textContent,
    /download link is unavailable/iu,
  );
  assert.equal(websites, 0);
  await user.click(screen.getByRole("button", { name: "Download in browser" }));
  await waitFor(() => assert.equal(websites, 1));
});

test("browser download stays usable after feed and archive failures and during background download", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  for (const patch of [
    {
      checkState: "failed",
      checkError: "invalid_manifest",
      installAvailable: false,
    },
    {
      installAvailable: true,
      installState: "failed",
      installError: "verification_failed",
    },
    { installAvailable: true, installState: "failed", installError: "network" },
    { installAvailable: true, installState: "downloading" },
    { installAvailable: false, downloadAvailable: true },
  ]) {
    const calls = [];
    renderIdentity({
      updates: { ...updateAvailable, downloadAvailable: false, ...patch },
      updateControls: {
        ...updateControls,
        website: async () => {
          calls.push("website");
          return true;
        },
        download: async (version) => {
          calls.push(version);
          return true;
        },
        cancel: async (version) => {
          calls.push("cancel " + version);
          return true;
        },
      },
    });
    await user.click(
      screen.getByRole("button", { name: "View new version 0.2.10" }),
    );
    await user.click(
      screen.getByRole("button", { name: "Download in browser" }),
    );
    assert.deepEqual(calls, [patch.downloadAvailable ? "0.2.10" : "website"]);
    if (!patch.installAvailable) {
      assert.equal(
        screen.queryByRole("button", { name: "Download and install" }),
        null,
      );
      assert.equal(
        screen.queryByRole("button", { name: "Restart to update" }),
        null,
      );
    }
    if (patch.installState === "downloading") {
      await user.click(screen.getByRole("button", { name: "Cancel download" }));
      assert.equal(calls.at(-1), "cancel 0.2.10");
    }
    cleanup();
  }
});

test("update statuses distinguish a missing package, last confirmed release and browser handoff", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  for (const [patch, message] of [
    [
      { downloadAvailable: false },
      /package for this platform is not available/iu,
    ],
    [
      { checkState: "failed", checkError: "network" },
      /last confirmed version/iu,
    ],
    [{ downloadState: "opened" }, /Sent to your browser/iu],
  ]) {
    renderIdentity({ updates: { ...updateAvailable, ...patch } });
    await user.click(
      screen.getByRole("button", { name: "View new version 0.2.10" }),
    );
    const dialog = await screen.findByRole("dialog", { name: "MetaWork" });
    assert.match(dialog.textContent, message);
    assert.doesNotMatch(
      dialog.textContent,
      /download complete|installed|up to date/iu,
    );
    assert.ok(screen.getByRole("button", { name: "Download in browser" }));
    cleanup();
  }
});

test("checking from Settings opens the compact dialog once and restores focus", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  let complete;
  let calls = 0;
  renderAboutSettings({
    updateControls: {
      ...updateControls,
      check: () => {
        calls++;
        return new Promise((resolve) => {
          complete = resolve;
        });
      },
    },
  });
  await user.click(screen.getByRole("link", { name: "About", exact: true }));
  const check = screen.getByRole("button", { name: "Check for updates" });
  assert.equal(calls, 0);
  await user.dblClick(check);
  assert.equal(calls, 1);
  assert.equal(check.disabled, true);
  const dialog = await screen.findByRole("dialog", {
    name: "Check for updates",
  });
  assert.match(screen.getByRole("status").textContent, /Checking for updates/u);
  complete(true);
  await waitFor(() => assert.equal(check.disabled, false));
  assert.doesNotMatch(screen.getByRole("status").textContent, /up to date/iu);
  await user.click(within(dialog).getByRole("button", { name: "OK" }));
  await waitFor(() => assertFocused(check));
});

test("Visit website hands off only on click and allows retry after a browser error", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const calls = [];
  renderAboutSettings({
    updateControls: {
      ...updateControls,
      website: async () => {
        calls.push("website");
        return calls.length === 2;
      },
      check: async () => {
        calls.push("check");
        return true;
      },
    },
  });
  await user.click(screen.getByRole("link", { name: "About", exact: true }));
  const visit = screen.getByRole("button", { name: "Visit website" });
  assert.deepEqual(calls, []);
  await user.click(visit);
  await screen.findByText(translate("en-US", "updates.browser_failed"));
  await user.click(visit);
  await waitFor(() => assert.equal(screen.queryByRole("alert"), null));
  assert.deepEqual(calls, ["website", "website"]);
  assert.equal(
    screen.queryByRole("dialog", { name: "Check for updates" }),
    null,
  );
});

test("Contact us opens the contact page once per click and can retry a failed handoff", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const calls = [];
  let finish;
  renderAboutSettings({
    onOpenExternalLink: (url) => {
      calls.push(url);
      return new Promise((resolve) => {
        finish = resolve;
      });
    },
    updateControls: {
      ...updateControls,
      website: async () => {
        calls.push("homepage");
        return true;
      },
    },
  });
  await user.click(screen.getByRole("link", { name: "About", exact: true }));
  const visit = screen.getByRole("button", { name: "Visit website" });
  const contact = screen.getByRole("button", { name: "Contact us" });
  assert.equal(visit.nextElementSibling, contact);
  assert.deepEqual(calls, []);
  const url = "https://metawork.metask-ai.com/contact.html";
  await user.dblClick(contact);
  assert.deepEqual(calls, [url]);
  assert.equal(contact.disabled, true);
  await act(async () => finish(false));
  await screen.findByText(translate("en-US", "updates.browser_failed"));
  await user.click(contact);
  await act(async () => finish(true));
  assert.equal(screen.queryByRole("alert"), null);
  assert.equal(
    screen.queryByRole("dialog", { name: "Check for updates" }),
    null,
  );
  await user.click(visit);
  assert.deepEqual(calls, [url, url, "homepage"]);
});

test(
  "closing About invalidates late action feedback and a disappeared update restores account focus",
  { timeout: 10000 },
  async () => {
    const user = userEvent.setup({ document: dom.window.document });
    let complete;
    const controls = {
      ...updateControls,
      download: () =>
        new Promise((resolve) => {
          complete = resolve;
        }),
    };
    const rendered = renderIdentity({
      updates: updateAvailable,
      updateControls: controls,
    });
    await user.click(
      screen.getByRole("button", { name: "View new version 0.2.10" }),
    );
    await user.click(
      screen.getByRole("button", { name: "Download in browser" }),
    );
    await user.keyboard("{Escape}");
    await waitFor(() => assert.equal(screen.queryByRole("dialog"), null));
    await user.click(
      screen.getByRole("button", { name: "View new version 0.2.10" }),
    );
    complete(false);
    await new Promise((resolve) => setTimeout(resolve, 20));
    assert.equal(screen.queryByRole("alert"), null);
    rendered.rerender(
      identityElement({
        updates: {
          ...updateAvailable,
          updateAvailable: false,
          downloadAvailable: false,
        },
      }),
    );
    await user.keyboard("{Escape}");
    await waitFor(() =>
      assertFocused(
        screen.getByRole("button", { name: "Account and application menu" }),
      ),
    );
  },
);

test("update entry works signed out in Chinese and never depends on account command availability", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  renderIdentity(
    { updates: updateAvailable, disabled: true },
    {
      state: "signed_out",
      actions: actions({ login: true }),
      displayName: "",
      emailHint: "",
      phoneHint: "",
    },
    "zh-CN",
  );
  await user.click(screen.getByRole("button", { name: "查看新版本 0.2.10" }));
  assert.match(screen.getByRole("dialog").textContent, /新版本 0.2.10 可用/u);
  assert.equal(
    screen.getByRole("button", { name: "在浏览器下载" }).disabled,
    false,
  );
});

test("a failed check keeps one sentence and hides the technical detail behind a disclosure", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  renderAboutSettings({ updates: updateFailed });
  await user.click(screen.getByRole("link", { name: "About", exact: true }));
  await user.click(screen.getByRole("button", { name: "Check for updates" }));
  const dialog = await screen.findByRole("dialog", {
    name: "Check for updates",
  });
  assert.match(
    screen.getByRole("status").textContent,
    /^Couldn.t check for updates\. Try again later\.$/u,
  );
  const details = dialog.querySelector("details.feedback-diagnostics");
  assert.equal(details.open, false);
  assert.equal(details.querySelector("summary").textContent, "Check details");
  assert.equal(details.querySelector("pre"), null);
  await user.click(details.querySelector("summary"));
  await waitFor(() => assert.ok(details.querySelector("pre")));
  const detail = details.querySelector("pre").textContent;
  assert.match(detail, /Stage: connecting/u);
  assert.match(detail, /Reason: the secure connection failed/u);
  assert.match(detail, /Took: a few seconds/u);
  assert.doesNotMatch(
    detail,
    /https?:|\/\/|\d+\.\d+\.\d+\.\d+|authorization|metask|manifest/iu,
  );
});

test("a check that did not fail shows no diagnostics entry at all", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  renderAboutSettings({ updates: updateAvailable });
  await user.click(screen.getByRole("link", { name: "About", exact: true }));
  await user.click(screen.getByRole("button", { name: "Check for updates" }));
  const dialog = await screen.findByRole("dialog", {
    name: "Check for updates",
  });
  assert.equal(dialog.querySelector("details.feedback-diagnostics"), null);
  assert.doesNotMatch(dialog.textContent, /Check details/u);
});

function avatarTree({
  accountId = "user-1",
  generation = "1",
  securityEpoch = "1",
  signedIn = true,
  settings = true,
} = {}) {
  const view = {
    ...snapshot.account,
    ...account,
    state: signedIn ? "authenticated" : "signed_out",
    accountId,
    summary: { ...snapshot.account.summary, usageEligibility: "disabled" },
  };
  return createElement(
    AccountAvatarSession,
    { account: view, generation, securityEpoch },
    identityElement({}, view),
    settings &&
      createElement(
        I18nContext.Provider,
        {
          value: {
            locale: "en-US",
            setLocale() {},
            t: (id, values) => translate("en-US", id, values),
          },
        },
        createElement(AccountSettingsContent, {
          account: view,
          disabled: false,
          accountDisabled: false,
          metaskStopTargets: 0,
        }),
      ),
  );
}

const png = new File(
  [Uint8Array.of(137, 80, 78, 71, 13, 10, 26, 10)],
  "a.png",
  { type: "image/png" },
);
const jpeg = new File([Uint8Array.of(255, 216, 255)], "b.jpg", {
  type: "image/jpeg",
});
const webp = new File(["RIFF0000WEBP"], "c.webp", { type: "image/webp" });

function renderAvatar(
  ctx,
  decode = (file) => ({ width: 300, height: 200, close() {}, file }),
) {
  const previous = globalThis.createImageBitmap;
  const decoder = ctx.mock.fn(decode);
  globalThis.createImageBitmap = decoder;
  ctx.after(() => {
    if (previous) globalThis.createImageBitmap = previous;
    else delete globalThis.createImageBitmap;
  });
  const canvas = dom.window.HTMLCanvasElement.prototype;
  const draw = ctx.mock.fn();
  ctx.mock.method(canvas, "getContext", () => ({ drawImage: draw }));
  ctx.mock.method(canvas, "toDataURL", function (format) {
    assert.equal(format, "image/png");
    assert.equal(this.width, 128);
    assert.equal(this.height, 128);
    return "data:image/png;base64," + btoa(String(draw.mock.callCount()));
  });
  const { container, rerender } = render(avatarTree());
  const picker = () => container.querySelector('input[type="file"]');
  const select = (file) =>
    fireEvent.change(picker(), { target: { files: file ? [file] : [] } });
  const sources = () =>
    [...container.querySelectorAll(".session-avatar-image")].map(
      (img) => img.src,
    );
  return { container, rerender, picker, select, sources, decoder, draw };
}

test("avatar editor opens the file picker directly and shares only the session thumbnail", async (ctx) => {
  const { picker, select, rerender, sources, draw } = renderAvatar(ctx);
  const open = ctx.mock.method(picker(), "click", () => {});
  fireEvent.click(
    screen.getByRole("button", { name: "Change avatar (this session only)" }),
  );
  assert.equal(open.mock.callCount(), 1);
  assert.equal(screen.queryByRole("dialog"), null);
  assert.equal(picker().accept, "image/jpeg,image/png,image/webp");
  assert.equal(picker().multiple, false);
  select(png);
  await screen.findByText("This avatar is only visible during this session.");
  assert.deepEqual(
    draw.mock.calls[0].arguments.slice(1),
    [50, 0, 200, 200, 0, 0, 128, 128],
  );
  const src = sources()[0];
  assert.match(src, /^data:image\/png;base64,/);
  assert.deepEqual(sources(), [src, src]);
  select(null);
  assert.deepEqual(sources(), [src, src]);
  rerender(avatarTree({ settings: false }));
  assert.deepEqual(sources(), [src]);
  rerender(avatarTree());
  assert.deepEqual(sources(), [src, src]);
  assert.equal(window.localStorage.getItem("metawork.account.avatar"), null);
});

test("avatar validation rejects oversized, empty, mismatched and undecodable files without replacing the current image", async (ctx) => {
  const { select, sources, decoder } = renderAvatar(ctx);
  select(jpeg);
  await waitFor(() => assert.equal(sources().length, 2));
  const original = sources();
  for (const file of [
    new File([], "empty.png", { type: "image/png" }),
    new File([png], "a.gif", { type: "image/gif" }),
    new File([png], "a.jpg", { type: "image/jpeg" }),
    new File([png, new Uint8Array(2 * 1024 * 1024)], "large.png", {
      type: "image/png",
    }),
  ]) {
    select(file);
    await screen.findByText("Choose a JPG, PNG or WebP image up to 2 MB.");
    assert.deepEqual(sources(), original);
  }
  assert.equal(decoder.mock.callCount(), 1);
  decoder.mock.mockImplementationOnce(() =>
    Promise.reject(new Error("bad image")),
  );
  select(webp);
  await screen.findByText("Unable to read this image. Try a different one.");
  assert.deepEqual(sources(), original);
  select(webp);
  await waitFor(() => assert.notDeepEqual(sources(), original));
  assert.equal(screen.queryByRole("alert"), null);
});

test("avatar decoding respects the newest choice and cannot cross sign-in or bridge boundaries", async (ctx) => {
  const { select, rerender, sources, decoder, draw, picker } =
    renderAvatar(ctx);
  async function startDelayedDecode() {
    const pending = Promise.withResolvers();
    const called = decoder.mock.callCount();
    decoder.mock.mockImplementationOnce(() => pending.promise);
    select(png);
    await waitFor(() => assert.equal(decoder.mock.callCount(), called + 1));
    return async () => {
      const close = ctx.mock.fn();
      const previous = draw.mock.callCount();
      await act(async () =>
        pending.resolve({ width: 300, height: 200, close }),
      );
      assert.equal(close.mock.callCount(), 1);
      assert.equal(draw.mock.callCount(), previous);
    };
  }
  const finishFirst = await startDelayedDecode();
  select(webp);
  await waitFor(() => assert.equal(sources().length, 2));
  await finishFirst();
  assert.equal(draw.mock.calls[0].arguments[0].file, webp);
  for (const boundary of [
    { accountId: "user-2" },
    { signedIn: false },
    { generation: "2" },
    { generation: null },
    { securityEpoch: "2" },
  ]) {
    select(jpeg);
    await waitFor(() => assert.equal(sources().length, 2));
    const finish = await startDelayedDecode();
    rerender(avatarTree(boundary));
    assert.deepEqual(sources(), []);
    if (boundary.signedIn === false || boundary.generation === null)
      assert.equal(picker(), null);
    rerender(avatarTree());
    await finish();
    assert.deepEqual(sources(), []);
  }
});
