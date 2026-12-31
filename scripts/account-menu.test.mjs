import assert from "node:assert/strict";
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
const { AccountAvatar } = await vite.ssrLoadModule(
  "/src/features/account/AccountAvatar.tsx",
);
const { HostProvider } = await vite.ssrLoadModule(
  "/src/services/react/host.tsx",
);
const { AppConnection } = await vite.ssrLoadModule(
  "/src/services/connection.ts",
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
const { decodeUpdateStatus } = await vite.ssrLoadModule(
  "/src/contracts/update-status.ts",
);
const { snapshotWriter } = await vite.ssrLoadModule(
  "/src/stores/snapshot-writer.ts",
);
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");

test.afterEach(() => {
  cleanup();
  snapshotWriter.clear();
});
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
// SDK status records, as `native-sdk.updates.status` writes them.
const upToDate = `state up_to_date\ninstalled ${productVersion}\nchannel stable\n`;
const release = (state, extra = "") =>
  `state ${state}\ninstalled ${productVersion}\nchannel stable\nversion 9.0.0\nsize 100\n${extra}`;

/** The app layer's updater, holding `text` and recording what is asked. */
function updatesWith(text, overrides = {}) {
  const acted = [];
  return {
    status: text === null ? null : decodeUpdateStatus(text),
    pending: null,
    refused: null,
    act: (action) => acted.push(action),
    acted,
    ...overrides,
  };
}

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
      account: { summary: { vipLevel: null }, ...accountView },
      updates: updatesWith(upToDate),
      onOpenWebsite() {},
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

/** The update marker above the account entry, whatever its name says. */
function updateMarkerButton() {
  return document.querySelector(".account-update-trigger");
}

/** The marker's icons, by the glyph class Lucide puts on each. */
function markerIcons(marker) {
  return [...marker.querySelectorAll("svg")].map((svg) =>
    ["download", "refresh-cw"].find((glyph) =>
      svg.classList.contains(`lucide-${glyph}`),
    ),
  );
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
          updates: updatesWith(upToDate),
          onOpenExternalLink: async () => true,
          ...aboutProps,
        }),
      }),
    ),
  );
}

// Check the rendered classes: a text color can otherwise displace a custom
// font size when the component merges its Tailwind utilities.
function assertDialogTypography(dialog) {
  const heading = within(dialog).getByRole("heading");
  const description = document.getElementById(
    dialog.getAttribute("aria-describedby"),
  );
  assert.ok(heading.classList.contains("text-[length:var(--text-title)]"));
  assert.ok(heading.classList.contains("font-medium"));
  assert.ok(description.classList.contains("text-[length:var(--text-label)]"));
  assert.ok(description.classList.contains("text-(--ui-content-muted)"));
  for (const action of within(dialog).getAllByRole("button")) {
    assert.ok(action.classList.contains("text-[length:var(--text-control)]"));
  }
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
  assert.ok(menu.classList.contains("text-[length:var(--text-control)]"));
  assert.ok(menu.classList.contains("text-(--ui-content-primary)"));
  const heading = menu.querySelector(".account-menu-heading");
  assert.ok(heading.querySelector('.account-avatar[aria-hidden="true"]'));
  assert.match(heading.textContent, /Metask User/);
  assert.doesNotMatch(menu.textContent, /Metask connected/);

  assert.equal(within(menu).queryByRole("radiogroup"), null);
  assert.equal(within(menu).queryByRole("radio"), null);
});

test("the account menu shows the VIP level the Host learned, and nothing while it is not known", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const name = "A display name far too long for one line of the account menu";
  for (const [vipLevel, label] of [
    [0, "VIP0"],
    [1, "VIP1"],
    [5, "VIP5"],
    [null, null],
  ]) {
    renderIdentity(
      {},
      {
        state: "authenticated",
        actions: actions({ logout: true }),
        displayName: name,
        summary: { vipLevel },
      },
    );
    await user.click(
      screen.getByRole("button", { name: "Account and application menu" }),
    );
    const menu = await screen.findByRole("menu");
    const heading = menu.querySelector(".account-menu-heading");
    // The whole name, and the level after it.
    assert.equal(heading.querySelector("strong").title, name);
    assert.equal(heading.textContent, name + (label ?? ""));
    assert.doesNotMatch(menu.textContent, /membership|Recharge/i);
    cleanup();
  }
  // Signing out shows none, whatever the last account had.
  renderIdentity(
    {},
    { state: "signed_out", actions: actions({ login: true }) },
  );
  await user.click(
    screen.getByRole("button", { name: /Account and application menu/ }),
  );
  assert.doesNotMatch((await screen.findByRole("menu")).textContent, /VIP/);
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
  assertDialogTypography(confirmation);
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

test("About follows Archived tasks in settings and shows offline metadata in the content pane", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  renderAboutSettings({}, "zh-CN");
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
  // Up to date, the in-app update works: a check, and no website download.
  assert.deepEqual(
    within(rows[0])
      .getAllByRole("button")
      .map((button) => button.textContent),
    ["检查更新"],
  );
  assert.equal(
    within(rows[0]).getByRole("button", { name: "检查更新" }).disabled,
    false,
  );
  assert.ok(within(rows[1]).getByText("关于我们"));
  assert.equal(within(rows[1]).getAllByRole("button").length, 2);
  assert.ok(within(rows[1]).getByRole("button", { name: "前往官网" }));
  assert.ok(within(rows[1]).getByRole("button", { name: "联系我们" }));
  assert.equal(
    within(section).queryByRole("button", { name: "反馈意见" }),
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
  assert.ok(
    items[2].textContent.includes(
      "MetaWork 和 AgentCore 的版本、构建类型、操作系统和处理器架构；登录后还包含你的 Metask 账号。",
    ),
  );
  const exclusions = within(diagnostics).getByText(
    "错误消息原文、对话内容和日志都不会随诊断报告发送。",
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
    name: "You're up to date",
  });
  const portal = dialog.closest("[data-base-ui-portal]");
  assert.ok(portal.hasAttribute("data-native-window-drag-exclude"));
  assert.ok(
    portal.querySelector('[class*="fixed inset-0"]'),
    "dialog backdrop must share the excluded portal",
  );
});

test("the menu offers settings and feedback while the updater is not configured", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  let feedbackRequests = 0;
  renderIdentity({
    updates: updatesWith(
      `state unsupported\ninstalled ${productVersion}\nreason not_configured\n`,
    ),
    onFeedback: () => {
      feedbackRequests += 1;
    },
  });
  assert.equal(updateMarkerButton(), null);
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

test("checking from the menu asks the SDK once and shows what it reports", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const updates = updatesWith(upToDate);
  const rendered = renderIdentity({ updates });
  await user.click(
    screen.getByRole("button", { name: "Account and application menu" }),
  );
  await user.click(
    await screen.findByRole("menuitem", { name: /Check for updates/ }),
  );
  assert.equal(screen.queryByRole("menu"), null);
  assert.deepEqual(updates.acted, ["check"]);
  // Up to date: the title says so, the text names the version, and the
  // only button closes the dialog.
  const dialog = await screen.findByRole("dialog", {
    name: "You're up to date",
  });
  assert.equal(
    within(dialog).getByRole("status").textContent,
    `You're up to dateMetaWork v${productVersion} is the latest version.`,
  );
  assert.deepEqual(
    within(dialog)
      .getAllByRole("button")
      .map((button) => button.textContent),
    ["OK"],
  );
  rendered.rerender(
    identityElement({
      updates: { ...updates, status: decodeUpdateStatus(release("checking")) },
    }),
  );
  assert.ok(screen.getByRole("dialog", { name: "Checking for updates…" }));
  assert.deepEqual(
    within(dialog)
      .getAllByRole("button")
      .map((button) => button.textContent),
    ["Close"],
  );
  rendered.rerender(identityElement({ updates }));
  await user.click(within(dialog).getByRole("button", { name: "OK" }));
  await waitFor(() =>
    assertFocused(
      screen.getByRole("button", { name: "Account and application menu" }),
    ),
  );
});

test("the check dialog's title, text and buttons follow the SDK state", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const opened = [];
  const updates = updatesWith(release("available"));
  const callbacks = (text) => ({
    updates: { ...updates, status: decodeUpdateStatus(text) },
    onOpenWebsite: () => opened.push("website"),
  });
  const rendered = renderIdentity(callbacks(release("available")));
  await user.click(
    screen.getByRole("button", { name: "Account and application menu" }),
  );
  await user.click(
    await screen.findByRole("menuitem", { name: /Check for updates/ }),
  );
  assert.deepEqual(updates.acted, ["check"]);
  const dialog = await screen.findByRole("dialog", {
    name: "New version v9.0.0 is available",
  });
  const buttons = () =>
    within(dialog)
      .getAllByRole("button")
      .map((button) => button.textContent);
  assert.match(dialog.textContent, new RegExp(`You have v${productVersion}`));
  assert.deepEqual(buttons(), ["Later", "Download update"]);
  await user.click(
    within(dialog).getByRole("button", { name: "Download update" }),
  );
  assert.deepEqual(updates.acted, ["check", "download"]);
  rendered.rerender(
    identityElement(
      callbacks(release("downloading", "received 37\npercent 37\n")),
    ),
  );
  assert.ok(screen.getByRole("dialog", { name: "Downloading v9.0.0" }));
  const progress = within(dialog).getByRole("progressbar", {
    name: "Download progress",
  });
  assert.equal(progress.getAttribute("aria-valuenow"), "37");
  // The progress is shown, not announced.
  assert.equal(
    within(dialog).getByRole("status").textContent.includes("37"),
    false,
  );
  assert.match(dialog.textContent, /37%/u);
  assert.deepEqual(buttons(), ["Cancel"]);
  rendered.rerender(identityElement(callbacks(release("ready"))));
  assert.ok(screen.getByRole("dialog", { name: "v9.0.0 is ready to install" }));
  assert.match(dialog.textContent, /the next time you open it/u);
  assert.deepEqual(buttons(), ["Later", "Restart to update"]);
  rendered.rerender(
    identityElement(callbacks(release("error", "error archive_digest\n"))),
  );
  assert.deepEqual(buttons(), ["Download from the website", "Try again"]);
  await user.click(
    within(dialog).getByRole("button", { name: "Download from the website" }),
  );
  assert.deepEqual(opened, ["website"]);
  await waitFor(() => assert.equal(screen.queryByRole("dialog"), null));
});

test("the marker follows the SDK state: a new version, its download and a ready release", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const updates = updatesWith(release("available"));
  const rendered = renderIdentity({ updates });
  const accountTrigger = screen.getByRole("button", {
    name: "Account and application menu",
  });
  // An icon only: the state is the button's name and tooltip.
  const marker = screen.getByRole("button", { name: "New version v9.0.0" });
  assert.equal(marker.parentElement, accountTrigger.parentElement);
  assert.equal(marker.parentElement.firstElementChild, marker);
  assert.equal(marker.textContent, "");
  assert.deepEqual(markerIcons(marker), ["download"]);
  await user.click(marker);
  const dialog = await screen.findByRole("dialog", { name: "MetaWork" });
  assert.match(dialog.textContent, /New version v9\.0\.0 is available/u);
  // The version row names the installed version; the update area does not
  // repeat it.
  assert.equal(
    within(dialog).getByRole("status").textContent,
    "New version v9.0.0 is available",
  );
  assert.equal(
    within(dialog).queryByRole("button", { name: "Download from the website" }),
    null,
  );
  await user.click(
    within(dialog).getByRole("button", { name: "Download update" }),
  );
  assert.deepEqual(updates.acted, ["download"]);
  rendered.rerender(
    identityElement({
      updates: {
        ...updates,
        status: decodeUpdateStatus(
          release("downloading", "received 40\npercent 40\n"),
        ),
      },
    }),
  );
  // A download in progress keeps the new-version marker.
  assert.equal(marker.getAttribute("aria-label"), "New version v9.0.0");
  assert.deepEqual(markerIcons(marker), ["download"]);
  assert.match(dialog.textContent, /Downloading v9\.0\.040%/u);
  assert.equal(
    within(dialog).getByRole("progressbar").getAttribute("aria-valuenow"),
    "40",
  );
  await user.click(within(dialog).getByRole("button", { name: "Cancel" }));
  assert.deepEqual(updates.acted, ["download", "cancel"]);
  rendered.rerender(
    identityElement({
      updates: { ...updates, status: decodeUpdateStatus(release("ready")) },
    }),
  );
  // The open dialog hides the rest of the page from the accessibility tree.
  assert.equal(
    marker.getAttribute("aria-label"),
    "Restart to update to v9.0.0",
  );
  assert.equal(marker.textContent, "");
  assert.deepEqual(markerIcons(marker), ["refresh-cw"]);
  assert.match(dialog.textContent, /v9\.0\.0 is ready to install/u);
  assert.match(dialog.textContent, /the next time you open it/u);
  await user.click(
    within(dialog).getByRole("button", { name: "Restart to update" }),
  );
  assert.deepEqual(updates.acted, ["download", "cancel", "restart"]);
  await user.keyboard("{Escape}");
  await waitFor(() => assert.equal(screen.queryByRole("dialog"), null));
  assert.equal(
    screen.getByRole("button", { name: "Restart to update to v9.0.0" }),
    marker,
  );
  for (const text of [upToDate, release("error", "error network\n")]) {
    rendered.rerender(
      identityElement({
        updates: { ...updates, status: decodeUpdateStatus(text) },
      }),
    );
    assert.equal(updateMarkerButton(), null, text);
  }
});

test("a protected macOS install asks before downloading and says what a restart needs", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const updates = updatesWith(release("available", "authorization required\n"));
  const rendered = renderIdentity({ updates });
  await user.click(screen.getByRole("button", { name: "New version v9.0.0" }));
  const dialog = await screen.findByRole("dialog", { name: "MetaWork" });
  assert.match(
    dialog.textContent,
    /requires this Mac's administrator password/u,
  );
  await user.click(within(dialog).getByRole("button", { name: "Update" }));
  assert.deepEqual(updates.acted, ["download"]);
  rendered.rerender(
    identityElement({
      updates: {
        ...updates,
        status: decodeUpdateStatus(
          release("ready", "authorization required\n"),
        ),
      },
    }),
  );
  assert.match(
    dialog.textContent,
    /restart and enter this Mac's administrator password/u,
  );
  assert.match(dialog.textContent, /has to be downloaded again/u);
  await user.click(
    within(dialog).getByRole("button", { name: "Restart and install" }),
  );
  assert.deepEqual(updates.acted, ["download", "restart"]);
  rendered.rerender(
    identityElement({
      updates: {
        ...updates,
        status: decodeUpdateStatus(release("ready", "authorization pending\n")),
      },
    }),
  );
  assert.match(dialog.textContent, /Waiting for administrator approval/u);
  assert.equal(
    within(dialog).queryByRole("button", { name: "Restart and install" }),
    null,
  );
});

test("a release the last restart could not install says so where the ready text was", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  for (const [locale, marker, title, body, buttons] of [
    [
      "en-US",
      "Restart to update to v9.0.0",
      "v9.0.0 wasn't installed",
      "Another program may be using MetaWork's files. Try again. If it still doesn't work, restart your computer and open MetaWork; it will install the update again on its own.",
      ["Later", "Restart to update"],
    ],
    [
      "zh-CN",
      "重启以更新到 v9.0.0",
      "v9.0.0 没有装上",
      "可能有其他程序占用了 MetaWork 的文件。请再试一次；如果还是不行，请重启电脑，再打开 MetaWork，它会自动重新安装。",
      ["稍后", "重启以更新"],
    ],
  ]) {
    const updates = updatesWith(
      release("ready", `install failed ${productVersion} 9.0.0\n`),
    );
    const rendered = renderIdentity({ updates }, account, locale);
    // About, from the marker the ready release already had.
    await user.click(screen.getByRole("button", { name: marker }));
    const about = await screen.findByRole("dialog", { name: "MetaWork" });
    assert.ok(about.textContent.includes(title), locale);
    assert.ok(about.textContent.includes(body), locale);
    await user.click(within(about).getByRole("button", { name: buttons[1] }));
    assert.deepEqual(updates.acted, ["restart"]);
    await user.keyboard("{Escape}");
    await waitFor(() =>
      assert.equal(screen.queryAllByRole("dialog").length, 0),
    );
    // The check dialog.
    await user.click(
      screen.getByRole("button", {
        name: translate(locale, "app.account_and_application_menu"),
      }),
    );
    await user.click(
      await screen.findByRole("menuitem", {
        name: new RegExp(translate(locale, "updates.check"), "u"),
      }),
    );
    const check = await screen.findByRole("dialog", { name: title });
    assert.ok(check.textContent.includes(body), locale);
    assert.deepEqual(
      within(check)
        .getAllByRole("button")
        .map((button) => button.textContent),
      buttons,
    );
    rendered.unmount();
  }
});

test("a restart while tasks are running asks first", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  act(() =>
    snapshotWriter.accept({
      ...snapshot,
      taskIndex: [{ currentRunPhase: "running" }, { currentRunPhase: null }],
    }),
  );
  const updates = updatesWith(release("ready"));
  renderIdentity({ updates }, account, "zh-CN");
  const marker = screen.getByRole("button", { name: "重启以更新到 v9.0.0" });
  assert.deepEqual(markerIcons(marker), ["refresh-cw"]);
  await user.click(marker);
  const dialog = await screen.findByRole("dialog", { name: "MetaWork" });
  await user.click(within(dialog).getByRole("button", { name: "重启以更新" }));
  const confirm = await screen.findByRole("alertdialog", {
    name: "现在重启以完成更新？",
  });
  assert.match(confirm.textContent, /有 1 个任务正在运行，重启会中断它们。/u);
  assert.deepEqual(updates.acted, []);
  await user.click(within(confirm).getByRole("button", { name: "稍后" }));
  assert.deepEqual(updates.acted, []);
  await user.click(within(dialog).getByRole("button", { name: "重启以更新" }));
  await user.click(
    within(
      await screen.findByRole("alertdialog", { name: "现在重启以完成更新？" }),
    ).getByRole("button", { name: "重启" }),
  );
  assert.deepEqual(updates.acted, ["restart"]);
});

test("each failure reads as one sentence and its retry repeats what failed", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  // Only a failure a retry may not fix offers the website.
  const cases = [
    [
      "error network\n",
      false,
      /Can't reach the update server/u,
      "check",
      false,
    ],
    [
      "error http_status\n",
      false,
      /Can't reach the update server/u,
      "check",
      false,
    ],
    [
      "error signature_invalid\n",
      false,
      /didn't pass verification, so the update was stopped/u,
      "check",
      true,
    ],
    [
      "error archive_digest\n",
      true,
      /downloaded update didn't pass verification/u,
      "download",
      true,
    ],
    ["error disk\n", true, /Check your disk space/u, "download", false],
  ];
  for (const [line, withRelease, message, retry, website] of cases) {
    const text = withRelease
      ? release("error", line)
      : `state error\ninstalled ${productVersion}\nchannel stable\n${line}`;
    const updates = updatesWith(text);
    renderIdentity({ updates });
    await user.click(
      screen.getByRole("button", { name: "Account and application menu" }),
    );
    await user.click(
      await screen.findByRole("menuitem", { name: /Check for updates/ }),
    );
    const dialog = await screen.findByRole("dialog", {
      name: withRelease
        ? "Couldn't download the update"
        : "Couldn't check for updates",
    });
    // The menu asks for a check; the dialog's retry repeats what failed.
    assert.deepEqual(updates.acted, ["check"]);
    assert.match(within(dialog).getByRole("status").textContent, message);
    assert.deepEqual(
      within(dialog)
        .getAllByRole("button")
        .map((button) => button.textContent),
      [website ? "Download from the website" : "Close", "Try again"],
      line,
    );
    await user.click(within(dialog).getByRole("button", { name: "Try again" }));
    assert.deepEqual(updates.acted, ["check", retry], line);
    cleanup();
  }
});

test("an install that cannot update itself explains why, and a refused action says so", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  for (const [reason, message] of [
    ["read_only", /Drag it to the Applications folder/u],
    ["not_installed", /wasn't installed with the installer/u],
  ]) {
    const updates = updatesWith(
      `state unsupported\ninstalled ${productVersion}\nreason ${reason}\n`,
    );
    renderAboutSettings({ updates });
    await user.click(screen.getByRole("link", { name: "About", exact: true }));
    assert.equal(
      screen.getByRole("button", { name: "Check for updates" }).disabled,
      true,
    );
    // The in-app update cannot get the new version: the website can.
    assert.ok(
      screen.getByRole("button", { name: "Download from the website" }),
    );
    cleanup();
    renderIdentity({ updates });
    await user.click(
      screen.getByRole("button", { name: "Account and application menu" }),
    );
    await user.click(
      await screen.findByRole("menuitem", { name: /Check for updates/ }),
    );
    const dialog = await screen.findByRole("dialog", {
      name: "Can't update automatically",
    });
    assert.match(within(dialog).getByRole("status").textContent, message);
    assert.deepEqual(
      within(dialog)
        .getAllByRole("button")
        .map((button) => button.textContent),
      ["OK", "Download from the website"],
    );
    assert.deepEqual(updates.acted, []);
    cleanup();
  }
  renderIdentity({
    updates: updatesWith(release("ready"), { refused: "restart" }),
  });
  await user.click(
    screen.getByRole("button", { name: "Restart to update to v9.0.0" }),
  );
  assert.equal(
    (await screen.findByRole("alert")).textContent,
    "Couldn't restart to finish the update. Try again later.",
  );
});

test("the launch after an update shows no marker; the menu names the version", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  renderIdentity({
    updates: updatesWith(`${upToDate}last updated 0.1.0 ${productVersion}\n`),
  });
  assert.equal(updateMarkerButton(), null);
  await user.click(
    screen.getByRole("button", { name: "Account and application menu" }),
  );
  assert.ok(
    await screen.findByRole("menuitem", {
      name: `Check for updates v${productVersion}`,
    }),
  );
});

test("checking from Settings opens the compact dialog and restores focus", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const updates = updatesWith(upToDate);
  renderAboutSettings({ updates });
  await user.click(screen.getByRole("link", { name: "About", exact: true }));
  const check = screen.getByRole("button", { name: "Check for updates" });
  await user.click(check);
  assert.deepEqual(updates.acted, ["check"]);
  const dialog = await screen.findByRole("dialog", {
    name: "You're up to date",
  });
  await user.click(within(dialog).getByRole("button", { name: "OK" }));
  await waitFor(() => assertFocused(check));
});

test("the website and contact links hand off once per click and can retry a failed handoff", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const calls = [];
  let finish;
  renderAboutSettings({
    updates: updatesWith(
      `state unsupported\ninstalled ${productVersion}\nreason read_only\n`,
    ),
    onOpenExternalLink: (url) => {
      calls.push(url);
      return new Promise((resolve) => {
        finish = resolve;
      });
    },
  });
  await user.click(screen.getByRole("link", { name: "About", exact: true }));
  const download = screen.getByRole("button", {
    name: "Download from the website",
  });
  const visit = screen.getByRole("button", { name: "Visit website" });
  const contact = screen.getByRole("button", { name: "Contact us" });
  assert.equal(visit.nextElementSibling, contact);
  assert.deepEqual(calls, []);
  const site = "https://metawork.metask-ai.com";
  const page = `${site}/contact.html`;
  await user.dblClick(contact);
  assert.deepEqual(calls, [page]);
  assert.equal(contact.disabled, true);
  await act(async () => finish(false));
  await screen.findByText(translate("en-US", "about.browser_failed"));
  await user.click(contact);
  await act(async () => finish(true));
  assert.equal(screen.queryByRole("alert"), null);
  await user.click(visit);
  await act(async () => finish(true));
  await user.click(download);
  await act(async () => finish(true));
  assert.deepEqual(calls, [page, page, site, site]);
  assert.equal(
    screen.queryByRole("dialog", { name: "Check for updates" }),
    null,
  );
});

/** The Host's side of the picture: each thumbnail request waits for a reply. */
function avatarHost(ctx) {
  // No connection is made: the test answers the requests itself.
  ctx.mock.method(AppConnection.prototype, "start", () => Promise.resolve());
  ctx.mock.method(AppConnection.prototype, "stop", async () => {});
  const requests = [];
  const thumbnail = ctx.mock.fn((target, options) => {
    const reply = Promise.withResolvers();
    requests.push({ target, options, reply });
    return reply.promise;
  });
  return { client: { media: { thumbnail } }, requests };
}

/** A delivered picture, which a newer security epoch may revoke. */
function deliveredAvatar(ctx, id) {
  let valid = true;
  const listeners = new Set();
  const release = ctx.mock.fn();
  return {
    release,
    revoke() {
      valid = false;
      for (const listener of listeners) listener();
    },
    result: {
      state: "ready",
      source: null,
      release,
      image: {
        id,
        width: 192,
        height: 192,
        original: null,
        src: `data:image/webp;base64,${id}`,
        valid: () => valid,
        subscribe(listener) {
          listeners.add(listener);
          return () => listeners.delete(listener);
        },
        beginDecode: async () => () => {},
      },
    },
  };
}

function avatarView(overrides = {}) {
  return {
    ...snapshot.account,
    ...account,
    state: "authenticated",
    accountId: "user-1",
    avatarRevision: "3",
    summary: { ...snapshot.account.summary, usageEligibility: "disabled" },
    ...overrides,
  };
}

function avatarTree(
  host,
  {
    view = avatarView(),
    generation = "1",
    securityEpoch = "1",
    onOpenAccountPage = () => {},
  } = {},
) {
  return createElement(
    HostProvider,
    { client: host.client },
    createElement(
      AccountAvatar,
      { account: view, generation, securityEpoch },
      identityElement({}, view),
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
          metaskStopTargets: 0,
          disabled: false,
          accountDisabled: false,
          cancelDisabled: false,
          onCancel() {},
          onBeginLogin() {},
          onRetryRefresh() {},
          onRefreshAccountSummary() {},
          onOpenRecharge() {},
          onOpenAccountPage,
          onLogout() {},
        }),
      ),
    ),
  );
}

const avatarSources = (container) =>
  [...container.querySelectorAll(".account-avatar-image")].map((image) =>
    image.getAttribute("src"),
  );

test("the pencil opens the Metask account page, and the Host's picture shows in Settings and the account entry", async (ctx) => {
  const host = avatarHost(ctx);
  const opened = ctx.mock.fn();
  const { container, rerender } = render(
    avatarTree(host, { onOpenAccountPage: opened }),
  );
  const edit = await screen.findByRole("button", {
    name: "Change avatar on the Metask website",
  });
  // Nothing is picked or decoded here: the picture is the Host's.
  assert.ok(
    container.querySelector('input[type="file"]') === null,
    "no file input is offered",
  );
  await waitFor(() => assert.equal(host.requests.length, 1));
  assert.deepEqual(host.requests[0].target, {
    kind: "accountAvatar",
    revision: "3",
  });
  // Until it arrives, the neutral picture shows.
  assert.deepEqual(avatarSources(container), []);
  const picture = deliveredAvatar(ctx, "first");
  await act(async () => host.requests[0].reply.resolve(picture.result));
  const src = "data:image/webp;base64,first";
  assert.deepEqual(avatarSources(container), [src, src]);
  fireEvent.click(edit);
  assert.equal(opened.mock.callCount(), 1);
  // The same picture is not asked for again.
  rerender(avatarTree(host, { onOpenAccountPage: opened }));
  assert.equal(host.requests.length, 1);
  assert.deepEqual(avatarSources(container), [src, src]);
  // A revoked picture shows the neutral one.
  act(() => picture.revoke());
  assert.deepEqual(avatarSources(container), []);
  cleanup();
  assert.equal(picture.release.mock.callCount(), 1);
});

test("no picture, signing out and every boundary of what was delivered show the neutral picture", async (ctx) => {
  const host = avatarHost(ctx);
  const { container, rerender } = render(
    avatarTree(host, { view: avatarView({ avatarRevision: null }) }),
  );
  await screen.findByRole("button", {
    name: "Change avatar on the Metask website",
  });
  assert.equal(host.requests.length, 0);
  assert.deepEqual(avatarSources(container), []);

  // Each boundary releases what the last one delivered and asks again.
  let current = deliveredAvatar(ctx, "r3");
  rerender(avatarTree(host));
  await waitFor(() => assert.equal(host.requests.length, 1));
  await act(async () => host.requests[0].reply.resolve(current.result));
  assert.equal(avatarSources(container).length, 2);
  for (const [boundary, revision] of [
    [{ view: avatarView({ avatarRevision: "4" }) }, "4"],
    [{ view: avatarView({ avatarRevision: "4", accountId: "user-2" }) }, "4"],
    [
      {
        view: avatarView({ avatarRevision: "4", accountId: "user-2" }),
        securityEpoch: "2",
      },
      "4",
    ],
    [
      {
        view: avatarView({ avatarRevision: "4", accountId: "user-2" }),
        securityEpoch: "2",
        generation: "2",
      },
      "4",
    ],
  ]) {
    const asked = host.requests.length;
    rerender(avatarTree(host, boundary));
    assert.equal(current.release.mock.callCount(), 1);
    assert.deepEqual(avatarSources(container), []);
    await waitFor(() => assert.equal(host.requests.length, asked + 1));
    assert.equal(host.requests.at(-1).target.revision, revision);
    current = deliveredAvatar(ctx, `after-${asked}`);
    await act(async () => host.requests.at(-1).reply.resolve(current.result));
    assert.equal(avatarSources(container).length, 2);
  }

  // A picture the Host no longer has, or a late answer, shows nothing.
  const late = deliveredAvatar(ctx, "late");
  const asked = host.requests.length;
  rerender(
    avatarTree(host, {
      view: avatarView({ avatarRevision: "5", accountId: "user-2" }),
      securityEpoch: "2",
      generation: "2",
    }),
  );
  await waitFor(() => assert.equal(host.requests.length, asked + 1));
  await act(async () =>
    host.requests.at(-1).reply.resolve({ state: "missing" }),
  );
  assert.deepEqual(avatarSources(container), []);
  rerender(
    avatarTree(host, {
      view: avatarView({ avatarRevision: "6", accountId: "user-2" }),
      securityEpoch: "2",
      generation: "2",
    }),
  );
  await waitFor(() => assert.equal(host.requests.length, asked + 2));
  const stale = host.requests.at(-1);
  // No connection: nothing is asked, and an answer that comes anyway is
  // released rather than shown.
  rerender(
    avatarTree(host, {
      view: avatarView({ avatarRevision: "6", accountId: "user-2" }),
      securityEpoch: "2",
      generation: null,
    }),
  );
  await act(async () => stale.reply.resolve(late.result));
  assert.equal(late.release.mock.callCount(), 1);
  assert.deepEqual(avatarSources(container), []);
  assert.equal(host.requests.length, asked + 2);

  // Signed out: no picture, no pencil, nothing asked.
  rerender(
    avatarTree(host, {
      view: {
        ...snapshot.account,
        state: "signed_out",
        actions: actions({ login: true }),
      },
    }),
  );
  await screen.findByRole("button", { name: /Account and application menu/ });
  assert.ok(
    screen.queryByRole("button", {
      name: "Change avatar on the Metask website",
    }) === null,
    "a signed-out account offers no avatar edit",
  );
  assert.deepEqual(avatarSources(container), []);
  assert.equal(host.requests.length, asked + 2);
});
