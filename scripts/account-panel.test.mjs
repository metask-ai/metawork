import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";
import { JSDOM } from "jsdom";

import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { createServer } from "vite";
import { loadSettingsPage } from "./test-support/settings-page.mjs";

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const SettingsPage = await loadSettingsPage(vite);
const { ConnectionFailureScreen } = await vite.ssrLoadModule(
  "/src/features/connection/ConnectionFailureScreen.tsx",
);
const { formatAccountDecimal, formatAccountSyncedAt } =
  await vite.ssrLoadModule("/src/features/account/account-summary-format.ts");
const { buildUsageCalendar } = await vite.ssrLoadModule(
  "/src/features/account/AccountUsageHeatmap.tsx",
);
const { accountErrorMessageId } = await vite.ssrLoadModule(
  "/src/i18n/account-error.ts",
);
const { accountReasonMessageId } = await vite.ssrLoadModule(
  "/src/i18n/account-error.ts",
);
const { accountNotice } = await vite.ssrLoadModule(
  "/src/features/account/AccountSettings.tsx",
);
const { FeedbackNotice } = await vite.ssrLoadModule(
  "/src/components/ui/FeedbackNotice.tsx",
);
const { DiagnosticDisclosure } = await vite.ssrLoadModule(
  "/src/components/ui/DiagnosticDisclosure.tsx",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");

const readyAutomaticWorkspaceRoot = {
  generation: "1",
  mode: "system_default",
  canonicalRoot: "/tmp/MetaWork/Automatic Workspaces",
  health: "ready",
  redacted: false,
  canChoose: true,
  canReset: false,
  canRetry: false,
};

const accountCommandsSource = readFileSync(
  new URL("../frontend/src/features/account/hooks.ts", import.meta.url),
  "utf8",
);

test.after(async () => vite.close());

const emptyAccountSummary = {
  operation: "idle",
  usageEligibility: "unknown",
  history: {
    availability: "unavailable",
    startDate: null,
    endDate: null,
    days: [],
    syncedAt: null,
    errorCode: "none",
    safeDiagnostic: "",
  },
  vipLevel: null,
};

const signedOut = {
  state: "signed_out",
  actions: {
    cancel: false,
    retry: false,
    login: true,
    logout: false,
    clear: false,
  },
  unreachable: false,
  attempt: null,
  accountId: "",
  displayName: "",
  emailHint: "",
  phoneHint: "",
  errorCode: "none",
  safeDiagnostic: "",
  summary: emptyAccountSummary,
  avatarRevision: null,
};

const unavailableModels = {
  availability: "needs_authentication",
  persistenceHealth: "ready",
  providers: [
    {
      id: "metask",
      displayName: "Metask",
      recommended: true,
      catalogState: "needs_authentication",
      principalRef: "",
      models: [],
      catalogGeneration: "0",
      sourceGeneration: "0",
      errorCode: "authorization_unavailable",
      safeDiagnostic: "",
    },
  ],

  defaultSelection: null,
  selectionRevision: "0",
  operation: "idle",
  errorCode: "authorization_unavailable",
  builtinProviderPresets: [],
  customProviders: [],
};

const readyAccount = {
  ...signedOut,
  state: "authenticated",
  actions: { ...signedOut.actions, login: false, logout: true },
  accountId: "account-1",
  displayName: "Metask User",
  emailHint: "m***@example.com",
  phoneHint: "",
};

const readyModels = {
  ...unavailableModels,
  availability: "ready",
  providers: [
    {
      ...unavailableModels.providers[0],
      catalogState: "ready",
      principalRef: "account-1",
      models: [{ id: "model-1", displayName: "Model One" }],
      catalogGeneration: "1",
      sourceGeneration: "1",
      errorCode: "none",
    },
  ],

  defaultSelection: { sourceId: "metask", modelId: "model-1" },
  selectionRevision: "1",
  errorCode: "none",
};

const callbacks = {
  onReconnect() {},
  onBeginLogin() {},
  onRetryRefresh() {},
  onRefreshAccountSummary() {},
  onOpenRecharge() {},
  onCancel() {},
  onRefresh() {},
  onSelectApiKey() {},
  onSelectModel() {},
  onLogout() {},
  onBack() {},
};

/** `text` as static markup writes it. */
function escapeHtml(text) {
  return text
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&#x27;");
}

function withI18n(child) {
  return renderToStaticMarkup(
    createElement(
      I18nContext.Provider,
      {
        value: {
          locale: "en-US",
          setLocale() {},
          t: (id, values) => translate("en-US", id, values),
        },
      },
      child,
    ),
  );
}

function renderSettings(account, models = readyModels, options = {}) {
  const { platform = "macos", ...pageOptions } = options;
  const notice = accountNotice(account, platform);
  return withI18n(
    createElement(SettingsPage, {
      modelContext: "fixture:1",
      account,
      accountNotice: notice
        ? createElement(FeedbackNotice, {
            title: translate("en-US", notice.title),
            message: notice.message
              ? translate("en-US", notice.message)
              : undefined,
          })
        : null,
      accountDiagnostics: notice?.diagnostic
        ? createElement(
            DiagnosticDisclosure,
            { label: "Account diagnostics" },
            createElement("pre", null, notice.diagnostic),
          )
        : null,
      models,
      automaticWorkspaceRoot: readyAutomaticWorkspaceRoot,
      initialSection: pageOptions.initialSection ?? "general",
      customProviderCapabilities: {
        management: false,
        secretCapture: false,
        modelTest: false,
      },
      permissionProfiles: {
        enabled: false,
        available: [],
        defaultProfile: "approval_required",
        busy: false,
      },
      focusTarget: "title",
      disabled: false,
      accountDisabled: false,
      executionDisabled: false,
      cancelDisabled: false,
      onCreateCustomProvider: async () => false,
      onCreateBuiltinProvider: async () => false,
      onSaveCustomModel: async () => ({
        accepted: false,
        applied: [],
        source: null,
        modelId: "",
        reviewRequired: true,
      }),
      onRemoveCustomModel: async () => false,
      onTestCustomModel: async () => false,
      onResetModels: async () => false,
      onChooseAutomaticWorkspaceRoot: async () => false,
      onResetAutomaticWorkspaceRoot: async () => false,
      onRetryAutomaticWorkspaceRoot: async () => false,
      onSetDefaultPermissionProfile() {},
      ...callbacks,
      ...pageOptions,
    }),
  );
}

function renderConnectionFailure() {
  return withI18n(
    createElement(ConnectionFailureScreen, {
      titleId: "connection.failed",
      helpId: "connection.failed_help",
      diagnostic: "transport unavailable",
      retryable: true,
      retrying: false,
      onRetry() {},
    }),
  );
}

test("Account settings render each public session state with only its valid action", () => {
  const checkingMarkup = renderSettings(
    {
      ...signedOut,
      state: "checking",
      actions: { ...signedOut.actions, login: false },
    },
    unavailableModels,
    { initialSection: "account" },
  );
  assert.match(checkingMarkup, /Checking sign-in/);
  assert.doesNotMatch(
    checkingMarkup,
    />Sign in<|>Try again now<|>Sign in again</,
  );

  // A login that could not be confirmed offers a new sign-in and, unless a
  // check is already underway, trying again now.
  for (const retry of [true, false]) {
    const markup = renderSettings(
      {
        ...signedOut,
        state: "checking",
        errorCode: "metask_service_unavailable",
        actions: { ...signedOut.actions, retry, logout: true },
      },
      unavailableModels,
      { initialSection: "account" },
    );
    assert.match(markup, /Can&#x27;t confirm your sign-in yet/);
    assert.match(markup, /MetaWork keeps retrying/);
    for (const [label, offered] of [
      ["Try again now", retry],
      ["Sign in again", true],
    ]) {
      const button = markup.match(
        new RegExp(`<button[^>]*>${label}</button>`),
      )?.[0];
      assert.equal(button !== undefined, offered, label);
      if (button) assert.doesNotMatch(button, / disabled=""/);
    }
    assert.match(markup, />Sign out</);
    assert.doesNotMatch(markup, /Checking sign-in/);
  }

  // A store that could not be read is read again; what a sign-out could not
  // delete is cleared again.
  const unreadMarkup = renderSettings(
    {
      ...signedOut,
      errorCode: "credential_store_read_failed",
      actions: { ...signedOut.actions, retry: true },
    },
    unavailableModels,
    { initialSection: "account" },
  );
  assert.match(unreadMarkup, />Try again now</);
  assert.match(unreadMarkup, />Sign in with Metask</);
  const residueMarkup = renderSettings(
    {
      ...signedOut,
      errorCode: "credential_store_delete_failed",
      actions: { ...signedOut.actions, clear: true },
    },
    unavailableModels,
    { initialSection: "account" },
  );
  assert.match(residueMarkup, />Clear sign-in again</);
  assert.doesNotMatch(residueMarkup, />Sign out</);

  const callbackMarkup = renderSettings(
    {
      ...signedOut,
      state: "authorizing",
      actions: { ...signedOut.actions, cancel: true, login: false },
    },
    unavailableModels,
    { initialSection: "account" },
  );
  assert.match(callbackMarkup, /Complete authorization in your browser/);
  assert.match(callbackMarkup, />Cancel</);
  assert.doesNotMatch(callbackMarkup, />Sign in</);

  const exchangeMarkup = renderSettings(
    {
      ...signedOut,
      state: "authorizing",
      actions: { ...signedOut.actions, login: false },
    },
    unavailableModels,
    { initialSection: "account" },
  );
  assert.match(exchangeMarkup, /Finishing Metask sign-in/);
  assert.doesNotMatch(exchangeMarkup, />Cancel</);
  assert.doesNotMatch(exchangeMarkup, />Sign in</);

  const signedOutMarkup = renderSettings(signedOut, unavailableModels, {
    initialSection: "account",
  });
  assert.match(signedOutMarkup, /Sign in to MetaWork/);
  assert.match(signedOutMarkup, />Sign in with Metask</);
});

test("Account errors stay inside the Account failure domain", () => {
  assert.equal(
    accountErrorMessageId("account_operation_failed"),
    "account.error.generic",
  );
  assert.equal(
    accountErrorMessageId("refresh_schedule_failed"),
    "account.error.refresh_schedule",
  );
});

test("a credential store that refused says why in the system's own words", () => {
  const cases = [
    // A locked macOS keychain names the keychain and how to unlock it.
    {
      code: "credential_store_write_locked",
      platform: "macos",
      id: "account.feedback.credential_locked_macos",
    },
    {
      code: "credential_store_read_locked",
      platform: "macos",
      id: "account.feedback.credential_locked_macos",
    },
    {
      code: "credential_store_write_locked",
      platform: "linux",
      id: "account.feedback.credential_locked",
    },
    // A refusal names the store the platform has.
    {
      code: "credential_store_write_denied",
      platform: "macos",
      id: "account.feedback.credential_denied_macos",
    },
    {
      code: "credential_store_write_denied",
      platform: "windows",
      id: "account.feedback.credential_denied_windows",
    },
    {
      code: "credential_store_read_denied",
      platform: "linux",
      id: "account.feedback.credential_denied",
    },
    // Anything else keeps what it said and adds what to do next.
    {
      code: "credential_store_write_failed",
      platform: "macos",
      id: "account.feedback.credential_write",
    },
    {
      code: "credential_store_write_failed",
      platform: "windows",
      id: "account.feedback.credential_write",
    },
  ];
  for (const { code, platform, id } of cases) {
    const account = {
      ...signedOut,
      errorCode: code,
      safeDiagnostic: code,
    };
    assert.equal(accountReasonMessageId(code, platform), id);
    assert.deepEqual(accountNotice(account, platform), {
      title: id,
      message: null,
      diagnostic: code,
    });
    const markup = renderSettings(account, unavailableModels, {
      initialSection: "account",
      platform,
    });
    assert.ok(
      markup.includes(escapeHtml(translate("en-US", id))),
      `${code} on ${platform}`,
    );
    // The sign-in stays on offer: nothing was saved.
    assert.match(markup, />Sign in with Metask</);
    // Neither store is named on a platform that does not have it.
    if (platform !== "macos") assert.doesNotMatch(markup, /keychain/i);
    if (platform !== "windows")
      assert.doesNotMatch(markup, /Credential Manager/);
  }
  // A sign-out that could not clear the store says so as its own result,
  // in the store's name; it is not why the account is signed out.
  assert.equal(
    accountReasonMessageId("credential_store_delete_denied", "windows"),
    "account.feedback.credential_denied_windows",
  );
  assert.equal(
    accountNotice(
      { ...signedOut, errorCode: "credential_store_delete_denied" },
      "windows",
    ),
    null,
  );
  // The store refused this device's sign-in, not the app: no message names it.
  for (const locale of ["en-US", "zh-CN"])
    for (const id of [
      "account.feedback.credential_locked_macos",
      "account.feedback.credential_locked",
      "account.feedback.credential_denied_macos",
      "account.feedback.credential_denied_windows",
      "account.feedback.credential_denied",
      "account.feedback.credential_read",
      "account.feedback.credential_write",
      "account.feedback.credential_delete",
    ])
      assert.doesNotMatch(translate(locale, id), /MetaWork/, `${id} ${locale}`);
});

test("refresh scheduling failure exposes the explicit Account retry", () => {
  const markup = renderSettings(
    {
      ...readyAccount,
      errorCode: "refresh_schedule_failed",
      actions: { ...readyAccount.actions, retry: true },
    },
    readyModels,
    { initialSection: "account" },
  );
  assert.match(markup, /Automatic sign-in refresh could not be scheduled/);
  assert.match(markup, />Retry sign-in refresh</);
  // Host says when it may be retried; the error code alone does not.
  assert.doesNotMatch(
    renderSettings(
      { ...readyAccount, errorCode: "refresh_schedule_failed" },
      readyModels,
      { initialSection: "account" },
    ),
    />Retry sign-in refresh</,
  );
});

test("Account settings render gateway usage history without legacy summaries", () => {
  const markup = renderSettings(
    {
      ...readyAccount,
      summary: {
        operation: "idle",
        usageEligibility: "enabled",
        history: {
          availability: "ready",
          startDate: "2025-09-15",
          endDate: "2026-09-15",
          days: [
            {
              date: "2026-09-15",
              inputTokens: "344800",
              outputTokens: "496100",
              cacheCreationTokens: "0",
              cacheReadTokens: "1490000",
              totalTokens: "2330900",
              actualCostU: "149.739",
            },
          ],
          syncedAt: "1789344000000",
          errorCode: "none",
          safeDiagnostic: "",
        },
        vipLevel: null,
      },
    },
    readyModels,
    { initialSection: "account" },
  );
  assert.match(markup, /Account usage/);
  assert.doesNotMatch(markup, /VIP/);
  assert.doesNotMatch(markup, /Metask connected/);
  assert.match(markup, /whole Metask account, not only activity in MetaWork/);
  assert.match(markup, /m\*\*\*@example\.com/);
  // Nothing publishes a concurrency allowance; none is shown.
  assert.doesNotMatch(markup, /Concurrency/);
  assert.match(markup, /title="Open the Metask recharge page in your browser"/);
  assert.match(markup, />Recharge</);
  assert.doesNotMatch(markup, /settings-identity-balance|>Balance</);
  assert.match(markup, /2,330,900 Token/);
  assert.doesNotMatch(markup, /1,204,200,000 Token|>All time</);
  assert.match(markup, /Input 344,800 · Output 496,100/);
  assert.match(markup, /Token usage history/);
  assert.match(markup, /Daily Token usage calendar/);
  assert.equal(markup.match(/settings-account-calendar-day/g)?.length, 366);
  assert.match(markup, /September 15, 2026, 2,330,900 Token/);
  assert.doesNotMatch(markup, />Today</);
  assert.match(markup, />Refresh account usage</);
  assert.doesNotMatch(markup, /RPM|TPM|response time|API keys|standard cost/i);
});

test("Account settings show the VIP level beside the name and nothing more of it", () => {
  for (const vipLevel of [0, 1, 5]) {
    const markup = renderSettings(
      {
        ...readyAccount,
        summary: { ...readyAccount.summary, vipLevel },
      },
      readyModels,
      { initialSection: "account" },
    );
    assert.match(
      markup,
      new RegExp(
        `</strong><span class="account-vip-level">VIP${vipLevel}</span>`,
      ),
    );
    assert.equal(markup.match(/VIP/g).length, 1);
    assert.doesNotMatch(markup, /membership/i);
  }
});

test("Account summary failure stays local and legacy disabled projection hides usage", () => {
  const partial = {
    ...readyAccount,
    summary: {
      operation: "idle",
      usageEligibility: "enabled",
      history: {
        availability: "unavailable",
        startDate: null,
        endDate: null,
        days: [],
        syncedAt: null,
        errorCode: "metask_service_unavailable",
        safeDiagnostic: "",
      },
    },
  };
  const partialMarkup = renderSettings(partial, readyModels, {
    initialSection: "account",
  });
  assert.match(partialMarkup, /Metask is temporarily unavailable/);
  assert.match(partialMarkup, /Metask User/);

  const usageOnlyFailure = structuredClone(partial);
  usageOnlyFailure.summary.history = {
    availability: "ready",
    startDate: "2025-09-15",
    endDate: "2026-09-15",
    days: [],
    syncedAt: "1789344000000",
    errorCode: "none",
    safeDiagnostic: "",
  };
  assert.doesNotMatch(
    renderSettings(usageOnlyFailure, readyModels, {
      initialSection: "account",
    }),
    /Metask is temporarily unavailable/,
  );

  const stale = structuredClone(partial);
  stale.summary.history = {
    availability: "stale",
    startDate: "2025-09-15",
    endDate: "2026-09-15",
    days: [
      {
        date: "2026-09-14",
        inputTokens: "1",
        outputTokens: "2",
        cacheCreationTokens: "3",
        cacheReadTokens: "4",
        totalTokens: "10",
        actualCostU: "0.5",
      },
    ],
    syncedAt: "1789343000000",
    errorCode: "metask_service_unavailable",
    safeDiagnostic: "",
  };
  assert.match(
    renderSettings(stale, readyModels, { initialSection: "account" }),
    /May be out of date/,
  );

  const simple = structuredClone(readyAccount);
  simple.summary.usageEligibility = "disabled";
  assert.doesNotMatch(
    renderSettings(simple, readyModels, { initialSection: "account" }),
    /Account usage|Refresh account usage|>Balance</,
  );
});

test("Account history calendar fills sparse days and keeps complete week columns", () => {
  const history = {
    availability: "ready",
    startDate: "2025-09-15",
    endDate: "2026-09-15",
    days: [
      {
        date: "2026-09-15",
        inputTokens: "1",
        outputTokens: "2",
        cacheCreationTokens: "3",
        cacheReadTokens: "4",
        totalTokens: "10",
        actualCostU: "0.5",
      },
    ],
    syncedAt: "1789343000000",
    errorCode: "none",
    safeDiagnostic: "",
  };
  const desktop = buildUsageCalendar(history, 53);
  assert.equal(desktop.length, 366);
  assert.equal(desktop[0].date, "2025-09-15");
  assert.equal(desktop[0].totalTokens, "0");
  assert.equal(desktop.at(-1).totalTokens, "10");

  const compact = buildUsageCalendar(history, 13);
  assert.equal(compact.length, 86);
  assert.equal(compact[0].date, "2026-06-22");
  assert.equal(compact.at(-1).date, "2026-09-15");
});

function usageHistory(totals) {
  return {
    availability: "ready",
    startDate: "2025-09-15",
    endDate: "2026-09-15",
    days: Object.entries(totals).map(([date, totalTokens]) => ({
      date,
      inputTokens: totalTokens,
      outputTokens: "0",
      cacheCreationTokens: "0",
      cacheReadTokens: "0",
      totalTokens,
      actualCostU: "0",
    })),
    syncedAt: "1789343000000",
    errorCode: "none",
    safeDiagnostic: "",
  };
}

function usedDayLevels(calendar) {
  return Object.fromEntries(
    calendar
      .filter((day) => day.totalTokens !== "0")
      .map((day) => [day.date, day.level]),
  );
}

test("Account history levels keep quartiles of the used days", () => {
  const calendar = buildUsageCalendar(
    usageHistory({
      "2025-09-22": "30",
      "2025-10-20": "80",
      "2025-11-17": "10",
      "2025-12-15": "50",
      "2026-01-12": "70",
      "2026-02-09": "20",
      "2026-03-09": "60",
      "2026-04-06": "40",
    }),
    53,
  );
  assert.deepEqual(usedDayLevels(calendar), {
    "2025-09-22": 2,
    "2025-10-20": 4,
    "2025-11-17": 1,
    "2025-12-15": 3,
    "2026-01-12": 4,
    "2026-02-09": 1,
    "2026-03-09": 3,
    "2026-04-06": 2,
  });
  assert.ok(
    calendar
      .filter((day) => day.totalTokens === "0")
      .every((day) => day.level === 0),
  );
});

test("Account history gives the heaviest days the deepest level", () => {
  for (const visibleWeeks of [53, 13]) {
    assert.deepEqual(
      usedDayLevels(
        buildUsageCalendar(usageHistory({ "2026-09-15": "10" }), visibleWeeks),
      ),
      { "2026-09-15": 4 },
    );
  }

  const equal = buildUsageCalendar(
    usageHistory({
      "2026-01-05": "500",
      "2026-03-02": "500",
      "2026-07-01": "500",
      "2026-09-14": "500",
    }),
    53,
  );
  assert.deepEqual(usedDayLevels(equal), {
    "2026-01-05": 4,
    "2026-03-02": 4,
    "2026-07-01": 4,
    "2026-09-14": 4,
  });

  const tied = buildUsageCalendar(
    usageHistory({
      "2025-10-06": "100",
      "2025-12-01": "200",
      "2026-02-02": "300",
      "2026-04-06": "900",
      "2026-06-01": "900",
      "2026-08-03": "900",
    }),
    53,
  );
  assert.deepEqual(usedDayLevels(tied), {
    "2025-10-06": 1,
    "2025-12-01": 1,
    "2026-02-02": 2,
    "2026-04-06": 4,
    "2026-06-01": 4,
    "2026-08-03": 4,
  });
});

test("Account history levels come from the whole history in every view", () => {
  const history = usageHistory({
    "2025-10-06": "1000",
    "2025-11-03": "2000",
    "2025-12-01": "3000",
    "2026-01-05": "4000",
    "2026-03-02": "5000",
    "2026-05-04": "6000",
    "2026-07-01": "10",
    "2026-08-03": "20",
    "2026-09-01": "30",
    "2026-09-15": "7000",
  });
  const desktop = buildUsageCalendar(history, 53);
  const compact = buildUsageCalendar(history, 13);
  const desktopLevels = new Map(desktop.map((day) => [day.date, day.level]));
  assert.equal(compact.length, 86);
  for (const day of compact) {
    assert.equal(day.level, desktopLevels.get(day.date), day.date);
  }
  assert.deepEqual(usedDayLevels(compact), {
    "2026-07-01": 1,
    "2026-08-03": 1,
    "2026-09-01": 1,
    "2026-09-15": 4,
  });
});

test("pre-sync Account usage remains actionable without a legacy balance", () => {
  const markup = renderSettings(readyAccount, readyModels, {
    initialSection: "account",
  });
  assert.match(markup, /cannot confirm this account&#x27;s usage mode yet/);
  assert.match(markup, />Refresh account usage</);
  assert.doesNotMatch(markup, />Balance</);
  assert.match(markup, />Recharge</);
});

test("Account usage formatting preserves decimal precision without number coercion", () => {
  assert.equal(
    formatAccountDecimal("12042000000000001.125"),
    "12,042,000,000,000,001.125",
  );
  assert.equal(formatAccountDecimal("-1.25"), "−1.25");
  assert.equal(formatAccountSyncedAt("18446744073709551615", "en-US"), null);
});

test("Models canonical recovery preserves Account identity without restoring default selectors", () => {
  const accountMarkup = renderSettings(readyAccount, readyModels, {
    initialSection: "account",
  });
  const modelsMarkup = renderSettings(
    readyAccount,
    {
      ...readyModels,
      persistenceHealth: "recovery_required",
      errorCode: "persistence_unavailable",
    },
    { initialSection: "models" },
  );
  assert.match(accountMarkup, /Metask User/);
  assert.match(modelsMarkup, /Custom model configuration cannot be read/);
  const retainedMarkup = renderSettings(
    readyAccount,
    { ...readyModels, errorCode: "credentials_retained" },
    { initialSection: "models" },
  );
  assert.match(retainedMarkup, /The original configuration was saved aside/);
  assert.doesNotMatch(modelsMarkup, />Sign in with Metask</);
  assert.doesNotMatch(modelsMarkup, /id="settings-model"/);
  assert.match(modelsMarkup, />Recover model configuration</);
});

test("Models without a persistence capability do not offer destructive reset", () => {
  const markup = renderSettings(
    readyAccount,
    {
      ...readyModels,
      availability: "unavailable",
      persistenceHealth: "unavailable",
      errorCode: "persistence_unavailable",
    },
    { initialSection: "models" },
  );
  assert.doesNotMatch(markup, />Recover model configuration</);
  assert.doesNotMatch(markup, /id="settings-model"/);
});

test("Execution commands never enter the Account busy or error scope", () => {
  assert.doesNotMatch(
    accountCommandsSource,
    /runAccountCommand\(\(\) =>\s*client\.models\./,
  );
  // That the model configuration runs under its own key, and not under
  // `account`, is models-host's "a configuration command holds
  // models.configuration, not account, and one runs at a time".
});

test("authorization has one cancel path and no reopen or reauthenticate branch", () => {
  const markup = renderSettings(
    {
      ...signedOut,
      state: "authorizing",
      actions: { ...signedOut.actions, cancel: true, login: false },
    },
    unavailableModels,
    { initialSection: "account" },
  );
  assert.match(markup, /Finishing Metask sign-in/);
  assert.match(markup, />Cancel</);
  assert.doesNotMatch(
    markup,
    /Open sign-in page again|Sign in again|saved account|previous account/,
  );
});

test("signed-out settings keep local history reachable and expose sign-in", () => {
  const markup = renderSettings(signedOut, unavailableModels, {
    initialSection: "account",
  });
  assert.match(markup, /Sign in to MetaWork/);
  assert.match(markup, />Sign in with Metask</);
  assert.doesNotMatch(markup, />Sign out</);
});

test("authenticated settings keep the official catalog out of model management", () => {
  const accountMarkup = renderSettings(readyAccount, readyModels, {
    initialSection: "account",
  });
  const modelsMarkup = renderSettings(readyAccount, readyModels, {
    initialSection: "models",
  });
  assert.match(accountMarkup, /Metask User/);
  assert.match(accountMarkup, /<button[^>]*>Sign out<\/button>/);
  assert.doesNotMatch(modelsMarkup, /Model One|Default model|Sync again/);
  assert.doesNotMatch(modelsMarkup, /<section[^>]*settings-custom-providers/);
});

test("official catalog failure does not add obsolete retry or default controls to Models", () => {
  const markup = renderSettings(
    readyAccount,
    {
      ...readyModels,
      providers: [
        {
          ...readyModels.providers[0],
          catalogState: "failed",
          errorCode: "catalog_unavailable",
        },
      ],
      errorCode: "catalog_unavailable",
    },
    { initialSection: "models" },
  );
  assert.doesNotMatch(
    markup,
    /Model configuration needs attention|Sync again|Default model/,
  );
  assert.doesNotMatch(markup, /Sign in again/);
});

test("cold connection failure exposes reconnect and bounded diagnostics", () => {
  const markup = renderConnectionFailure();
  assert.match(markup, /Reconnect/);
  assert.match(markup, /transport unavailable/);
});

test("refresh errors keep a verified identity without a sign-in action or a claim of expiry", () => {
  for (const errorCode of [
    "token_refresh_failed",
    "metask_service_unavailable",
    "credential_store_write_failed",
    "user_cancelled",
  ]) {
    const markup = renderSettings({ ...readyAccount, errorCode }, readyModels, {
      initialSection: "account",
    });
    assert.match(markup, /Metask User/);
    // Host signs the session out when it must be signed in again.
    assert.doesNotMatch(markup, />Sign in with Metask</);
    assert.doesNotMatch(markup, />Retry sign-in refresh</);
    assert.doesNotMatch(markup, /Sign-in expired|removed from this device/);
  }
  const lostRenewal = renderSettings(
    { ...signedOut, errorCode: "token_refresh_failed" },
    readyModels,
    { initialSection: "account" },
  );
  assert.match(lostRenewal, />Sign in with Metask</);
  assert.doesNotMatch(lostRenewal, />Retry sign-in refresh</);
  assert.doesNotMatch(lostRenewal, /Sign-in expired|removed from this device/);
  assert.equal(
    accountErrorMessageId("token_refresh_failed"),
    "account.error.refresh",
  );
  for (const locale of ["en-US", "zh-CN"]) {
    assert.doesNotMatch(
      translate(locale, "account.error.refresh"),
      /expired|revoked|removed|过期|失效|撤销|移除/i,
    );
  }
});

test("connection failure titlebar explicitly excludes language and window controls", () => {
  const dom = new JSDOM(renderConnectionFailure());
  try {
    const header = dom.window.document.querySelector(
      "header[data-native-window-drag]",
    );
    assert.ok(header);
    for (const element of header.querySelectorAll(
      "button,input,select,textarea,label,[tabindex]",
    ))
      assert.ok(
        element.closest("[data-native-window-drag-exclude]"),
        element.outerHTML,
      );
    assert.equal(
      header
        .querySelector(".connection-failure-brand")
        .closest("[data-native-window-drag-exclude]"),
      null,
    );
  } finally {
    dom.window.close();
  }
});
