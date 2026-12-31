import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { createServer } from "vite";

import { BridgeClient } from "../frontend/src/services/client.ts";
import { calendarInstant } from "../frontend/src/features/scheduled-tasks/calendar-time.ts";

const dom = new JSDOM("<!doctype html><html><body></body></html>", {
  pretendToBeVisual: true,
  url: "http://localhost/",
});
if (!dom.window.PointerEvent) dom.window.PointerEvent = dom.window.MouseEvent;
Object.assign(globalThis, {
  window: dom.window,
  document: dom.window.document,
  Node: dom.window.Node,
  DocumentFragment: dom.window.DocumentFragment,
  Element: dom.window.Element,
  HTMLElement: dom.window.HTMLElement,
  MutationObserver: dom.window.MutationObserver,
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  PointerEvent: dom.window.PointerEvent,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});
const {
  act,
  cleanup,
  fireEvent,
  render: renderDom,
  screen,
  waitFor,
  within,
} = await import("./renderer-testing-library.mjs");
const { default: userEvent } = await import("@testing-library/user-event");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { ScheduledTasksPage } = await vite.ssrLoadModule(
  "/src/features/scheduled-tasks/ScheduledTasksPage.tsx",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");

test.afterEach(() => cleanup());
test.after(async () => {
  await vite.close();
  dom.window.close();
});

const fixture = JSON.parse(
  readFileSync(
    new URL(
      "../frontend/src/contracts/__fixtures__/app-snapshot.fixture",
      import.meta.url,
    ),
    "utf8",
  ),
);

function scheduledElement(snapshot, overrides = {}, locale = "en-US") {
  return createElement(
    I18nContext.Provider,
    {
      value: {
        locale,
        setLocale() {},
        t: (id, values) => translate(locale, id, values),
      },
    },
    createElement(ScheduledTasksPage, {
      snapshot,
      disabled: false,
      bridgeUnavailable: false,
      onCreate: async () => undefined,
      onUpdate: async () => undefined,
      onSetEnabled: async () => undefined,
      onRunNow: async () => ({ taskId: "3" }),
      onDelete: async () => undefined,
      onRecover: async () => ({ outcome: "recovered" }),
      onOpenTask() {},
      ...overrides,
    }),
  );
}

function render(snapshot) {
  return renderToStaticMarkup(scheduledElement(snapshot));
}

function timeControl() {
  return screen.getByRole("group", { name: "Time", exact: true });
}

async function openTimePicker(user) {
  await user.click(within(timeControl()).getByRole("button"));
  return screen.findByRole("dialog", { name: "Time", exact: true });
}

async function chooseTime(user, value, popup = null) {
  const panel = popup ?? (await openTimePicker(user));
  const timeTab = within(panel).queryByRole("tab", { name: "Time" });
  if (timeTab) await user.click(timeTab);
  for (const [index, label] of ["Hours", "Minutes"].entries()) {
    const column = await within(panel).findByRole("radiogroup", {
      name: label,
    });
    await user.click(
      within(column).getByRole("radio", {
        name: value.split(":")[index],
        exact: true,
      }),
    );
  }
  await user.keyboard("{Escape}");
  await waitFor(() =>
    assert.equal(
      screen.queryByRole("dialog", { name: "Time", exact: true }),
      null,
    ),
  );
}

function calendarDayLabel(value) {
  return new Intl.DateTimeFormat("en-US", {
    dateStyle: "full",
    timeZone: "UTC",
  }).format(Date.parse(value));
}

async function selectDate(user, popup, value) {
  const day = { name: calendarDayLabel(value), exact: true };
  if (within(popup).queryByRole("button", day) === null)
    await user.click(within(popup).getByRole("button", { name: "Next month" }));
  await user.click(await within(popup).findByRole("button", day));
}

async function chooseDate(user, value) {
  const popup = await openTimePicker(user);
  await selectDate(user, popup, value);
  await user.click(
    within(popup).getByRole("button", { name: "Close", exact: true }),
  );
  await waitFor(() => assert.equal(screen.queryByRole("grid"), null));
}

async function chooseFrequency(user, label) {
  await user.click(screen.getByRole("button", { name: "Repeat", exact: true }));
  await user.click(
    await screen.findByRole("menuitem", { name: label, exact: true }),
  );
  if (label === "Weekly" || label === "Monthly") {
    await screen.findAllByRole("menuitemcheckbox");
    assert.match(
      screen.getByRole("button", { name: "Repeat", exact: true }).textContent,
      new RegExp(label),
    );
  }
  for (let i = 0; i < 3 && screen.queryAllByRole("menu").length; i++)
    await user.keyboard("{Escape}");
}

function scheduleSnapshot(overrides = {}) {
  const snapshot = structuredClone(fixture);
  Object.assign(snapshot.capabilities, {
    automaticWorkspaces: true,
    scheduledTasks: true,
    scheduledTaskPersistence: true,
    scheduledTaskPersistenceHealth: "ready",
    backgroundScheduleWake: true,
  });
  snapshot.scheduledTasks = [
    {
      id: "8",
      epoch: "1",
      title: "Review",
      titleRedacted: false,
      approvalMode: "manual",
      enabled: true,
      health: "ready",
      failureReason: null,
      admission: "runnable",
      binding: {
        status: "bound",
        modelRef: { sourceId: "metask", modelId: "old-model" },
        sourceGeneration: "1",
        protocol: "anthropic_messages",
        reasoningEffort: null,
      },
      input: {
        kind: "text",
        text: "Review every line\nAnd explain the result",
        redacted: false,
      },
      recurrence: {
        kind: "interval",
        startAtUnixSeconds: "1800000000",
        everySeconds: "3600",
      },
      nextRunAtUnixSeconds: "1800000000",
      occurrences: [],
      ...overrides,
    },
  ];
  return snapshot;
}

test("confirming a changed connection renews the same model binding with current source proof", async () => {
  let updated;
  let deleted = 0;
  const snapshot = scheduleSnapshot({
    enabled: false,
    health: "needs_attention",
    failureReason: "execution_changed",
    nextRunAtUnixSeconds: null,
  });
  snapshot.scheduledTasks[0].binding.modelRef.modelId = "fixture-model";
  snapshot.models.providers[0].sourceGeneration = "7";
  renderDom(
    scheduledElement(snapshot, {
      onUpdate: async (...args) => {
        updated = args;
      },
      onDelete: async () => {
        deleted++;
      },
    }),
  );
  assert.match(
    document.body.textContent,
    /The model or connection changed\. Edit and confirm\./,
  );
  assert.equal(
    screen
      .getByRole("switch", { name: "Enable schedule: Review" })
      .getAttribute("aria-disabled"),
    "true",
  );
  assert.equal(screen.getByRole("button", { name: "Run now" }).disabled, true);
  fireEvent.click(screen.getByRole("button", { name: "Edit", exact: true }));
  assert.equal(
    screen.getByRole("button", { name: "Delete schedule" }).disabled,
    false,
  );
  assert.equal(screen.getByRole("combobox", { name: "Model" }) != null, true);
  assert.doesNotMatch(document.body.textContent, /Saving confirms/);
  fireEvent.click(screen.getByRole("button", { name: "Confirm" }));
  await waitFor(() => assert.ok(updated));
  assert.deepEqual(updated.slice(0, 2), ["8", "1"]);
  assert.deepEqual(updated[2].modelSelection, {
    targetModelRef: { sourceId: "metask", modelId: "fixture-model" },
    expectedSourceGeneration: "7",
    expectedCatalogGeneration: "4",
  });
  fireEvent.click(screen.getByRole("button", { name: "Edit", exact: true }));
  fireEvent.click(screen.getByRole("button", { name: "Delete schedule" }));
  await waitFor(() => assert.equal(deleted, 1));
});

test("connection recovery requires a ready model without silently choosing a replacement", async () => {
  let updated;
  renderDom(
    scheduledElement(
      scheduleSnapshot({
        enabled: false,
        health: "needs_attention",
        failureReason: "execution_changed",
        nextRunAtUnixSeconds: null,
      }),
      {
        onUpdate: async (...args) => {
          updated = args;
        },
      },
    ),
  );
  const user = userEvent.setup({ document });
  await user.click(screen.getByRole("button", { name: "Edit", exact: true }));
  assert.equal(screen.getByRole("button", { name: "Confirm" }).disabled, true);
  assert.equal(updated, undefined);
  await user.click(screen.getByRole("combobox", { name: "Model" }));
  await user.click(
    await screen.findByRole("option", { name: "Fixture model" }),
  );
  await user.click(screen.getByRole("button", { name: "Confirm" }));
  await waitFor(() => assert.ok(updated));
  assert.equal(
    updated[2].modelSelection.targetModelRef.modelId,
    "fixture-model",
  );
});

test("confirming a different attention cause retains the pinned model binding", async () => {
  let updated;
  renderDom(
    scheduledElement(
      scheduleSnapshot({
        enabled: false,
        health: "needs_attention",
        failureReason: "permission_required",
        nextRunAtUnixSeconds: null,
      }),
      {
        onUpdate: async (...args) => {
          updated = args;
        },
      },
    ),
  );
  fireEvent.click(screen.getByRole("button", { name: "Edit", exact: true }));
  fireEvent.click(screen.getByRole("button", { name: "Confirm" }));
  await waitFor(() => assert.ok(updated));
  assert.equal(updated[2].modelSelection, null);
});

test("a binding the Host says cannot run asks for a model, except while signed out", async () => {
  for (const admission of [
    "model_unavailable",
    "source_changed",
    "other_account",
    "signed_out",
  ]) {
    let updated;
    renderDom(
      scheduledElement(scheduleSnapshot({ admission }), {
        onUpdate: async (...args) => {
          updated = args;
        },
      }),
    );
    fireEvent.click(screen.getByRole("button", { name: "Edit", exact: true }));
    const confirm = screen.getByRole("button", { name: "Confirm" });
    if (admission === "signed_out") {
      fireEvent.click(confirm);
      await waitFor(() => assert.ok(updated));
      assert.equal(updated[2].modelSelection, null);
    } else assert.equal(confirm.disabled, true, admission);
    cleanup();
  }
});

test("the list says why an enabled plan will not run as listed", () => {
  for (const [admission, next, text] of [
    ["signed_out", "1800000000", /Runs after you sign in to Metask\./],
    ["other_account", "1800000000", /Bound to another Metask account\./],
    ["model_unavailable", "1800000000", /no longer available, so it will/],
    ["source_changed", "1800000000", /The model or connection changed\./],
    ["waiting", "1000", /Runs once your account or model is ready\./],
  ]) {
    const html = render(
      scheduleSnapshot({ admission, nextRunAtUnixSeconds: next }),
    );
    assert.match(html, text, admission);
    assert.doesNotMatch(html, /Waiting to run|Runs in/, admission);
  }
  // A wait whose time is still ahead says nothing yet.
  for (const admission of ["waiting", "runnable"]) {
    const html = render(scheduleSnapshot({ admission }));
    assert.match(html, /Runs in/, admission);
    assert.doesNotMatch(html, /Runs once your account/, admission);
  }
});

test("list actions run, pause, resume and open results without an overflow menu", async () => {
  const snapshot = scheduleSnapshot({
    epoch: "7",
    occurrences: [finishedOccurrence()],
  });
  const runs = [],
    toggles = [],
    opened = [];
  const overrides = {
    onRunNow: async (...args) => {
      runs.push(args);
      return { taskId: "51" };
    },
    onSetEnabled: async (...args) => {
      toggles.push(args);
      return { epoch: "8" };
    },
    onOpenTask: (id) => opened.push(id),
  };
  const view = renderDom(scheduledElement(snapshot, overrides));
  const user = userEvent.setup({ document });
  const actions = screen.getByRole("group", {
    name: "Schedule actions: Review",
  });
  for (const button of within(actions).getAllByRole("button")) {
    assert.equal(button.textContent, "");
    assert.ok(button.querySelector("svg"));
    assert.equal(button.title, button.getAttribute("aria-label"));
  }
  assert.equal(screen.queryByRole("menu"), null);
  assert.equal(
    screen.queryByRole("button", { name: "Schedule actions: Review" }),
    null,
  );
  await user.click(within(actions).getByRole("button", { name: "Run now" }));
  assert.deepEqual(runs, [["8", "7"]]);
  assert.deepEqual(opened, ["51"]);
  const toggle = within(actions).getByRole("switch", {
    name: "Enable schedule: Review",
  });
  assert.equal(toggle.getAttribute("aria-checked"), "true");
  assert.equal(document.querySelector(".scheduled-state"), null);
  await user.click(toggle);
  assert.deepEqual(toggles, [["8", "7", false]]);
  assert.equal(toggle.getAttribute("aria-checked"), "true");
  await user.click(
    within(document.querySelector(".scheduled-row-result")).getByRole(
      "button",
      { name: "View result" },
    ),
  );
  assert.equal(
    within(actions).queryByRole("button", { name: "View result" }),
    null,
  );
  assert.deepEqual(opened, ["51", "3"]);
  assert.equal(screen.queryByRole("dialog"), null);
  view.rerender(
    scheduledElement(
      scheduleSnapshot({ epoch: "8", health: "paused", enabled: false }),
      overrides,
    ),
  );
  const resumed = screen.getByRole("switch", {
    name: "Enable schedule: Review",
  });
  assert.equal(resumed.getAttribute("aria-checked"), "false");
  assert.equal(document.querySelector(".scheduled-state"), null);
  await user.click(resumed);
  assert.deepEqual(toggles, [
    ["8", "7", false],
    ["8", "8", true],
  ]);
});

test("Run now follows the latest occurrence even on a paused schedule", async (ctx) => {
  const run = ctx.mock.fn(async () => ({ taskId: "51" }));
  const element = (occurrences) =>
    scheduledElement(
      scheduleSnapshot({ enabled: false, health: "paused", occurrences }),
      { onRunNow: run },
      "zh-CN",
    );
  const previous = finishedOccurrence({
    taskId: "2",
    taskOutcome: null,
    taskCause: null,
    plannedAtUnixSeconds: "1799996400",
    triggeredAtUnixSeconds: "1799996400",
  });
  const view = renderDom(element([]));
  const user = userEvent.setup({ document });
  for (const [
    result,
    taskOutcome,
    taskId,
    status,
    active,
    taskCause,
    facts,
  ] of [
    ["claimed", null, null, "正在启动", true, null],
    ["submitted", null, "3", "正在运行", true, null],
    ["submitted", "completed", "3", "已完成", false, null],
    [
      "submitted",
      null,
      "3",
      "等待你的确认",
      true,
      null,
      { awaitingApproval: true },
    ],
    [
      "submitted",
      "completed",
      "3",
      "已完成 · 有步骤未获批准",
      false,
      null,
      { unapprovedSteps: true },
    ],
    ["submitted", "failed", "3", "运行失败", false, null],
    ["submitted", "stopped", "3", "已停止", false, null],
    [
      "submitted",
      "stopped",
      "3",
      "重复调用工具且无进展，已自动停止",
      false,
      "tool_failure",
    ],
    // The Task's own reason follows the outcome.
    [
      "submitted",
      "failed",
      "3",
      "运行失败 · 运行环境不可用",
      false,
      "environment_unavailable",
    ],
    ["skipped", null, previous.taskId, "已跳过", false, null],
    ["rejected", null, null, "未能开始", false, null],
  ]) {
    const occurrence = finishedOccurrence({
      result,
      taskOutcome,
      taskCause,
      taskId,
      reason: result === "skipped" ? "previous_task_running" : null,
      ...facts,
    });
    view.rerender(
      element(result === "skipped" ? [previous, occurrence] : [occurrence]),
    );
    assert.ok(screen.getByText(status));
    const label = active ? "上一次任务仍在运行。" : "立即运行";
    const button = screen.getByRole("button", { name: label });
    assert.equal(button.title, label);
    assert.equal(button.disabled, active);
    const calls = run.mock.callCount();
    await user.click(button);
    assert.equal(run.mock.callCount(), calls + (active ? 0 : 1));
  }
});

test("schedule title opens the existing editor by keyboard and restores focus after cancellation", async () => {
  renderDom(scheduledElement(scheduleSnapshot()));
  const user = userEvent.setup({ document });
  const title = screen.getByRole("button", { name: "Review", exact: true });
  title.focus();
  await user.keyboard("{Enter}");
  const dialog = await screen.findByRole("dialog", {
    name: "Editing schedule",
  });
  assert.equal(
    within(dialog).getByRole("textbox", { name: "Name", exact: true }).value,
    "Review",
  );
  await user.click(
    within(dialog).getByRole("button", { name: "Cancel", exact: true }),
  );
  await waitFor(() => assert.ok(screen.queryByRole("dialog") === null));
  await waitFor(() => assert.ok(document.activeElement === title));
});

test("editing owns the task definition and deletion while the history icon shows records only", async () => {
  renderDom(scheduledElement(scheduleSnapshot()));
  const user = userEvent.setup({ document });
  const actions = screen.getByRole("group", {
    name: "Schedule actions: Review",
  });
  const summary = document.querySelector(".scheduled-row-main");
  assert.equal(summary.tagName, "DIV");
  assert.ok(summary.querySelector(".scheduled-row-icon svg"));
  assert.equal(
    within(summary).getByRole("button", { name: "Review", exact: true })
      .textContent,
    "Review",
  );
  await user.click(summary);
  assert.equal(screen.queryByRole("dialog"), null);
  const edit = within(actions).getByRole("button", { name: "Edit" });
  assert.equal(edit.textContent, "");
  assert.ok(edit.querySelector("svg"));
  await user.click(edit);
  const dialog = await screen.findByRole("dialog", {
    name: "Editing schedule",
  });
  await waitFor(() =>
    assert.ok(document.activeElement === screen.getByLabelText("Name")),
  );
  assert.equal(dialog.querySelector(".scheduled-detail-summary"), null);
  assert.equal(dialog.querySelector(".scheduled-history"), null);
  const deletion = within(dialog).getByRole("button", {
    name: "Delete schedule",
  });
  assert.equal(deletion.textContent, "");
  assert.ok(deletion.querySelector("svg"));
  assert.equal(deletion.title, "Delete schedule");
  assert.equal(within(dialog).queryByRole("button", { name: "Pause" }), null);
  assert.equal(within(dialog).queryByRole("button", { name: "Run now" }), null);
  assert.ok(within(dialog).getByRole("button", { name: "Cancel" }));
  assert.ok(within(dialog).getByRole("button", { name: "Confirm" }));
  assert.equal(screen.getByLabelText("Name").value, "Review");
  assert.equal(
    screen.getByLabelText("Instruction").value,
    "Review every line\nAnd explain the result",
  );
  await user.keyboard("{Escape}");
  await waitFor(() => assert.ok(screen.queryByRole("dialog") === null));
  await waitFor(() => assert.ok(document.activeElement === edit));
  await user.click(screen.getByRole("button", { name: "Run history: Review" }));
  const details = await screen.findByRole("dialog", {
    name: "Run history: Review",
  });
  assert.ok(details.querySelector(".scheduled-history"));
  assert.equal(details.querySelector(".scheduled-detail-summary"), null);
  assert.doesNotMatch(
    details.textContent,
    /Review every line|And explain the result|Next run|Every hour/,
  );
  assert.equal(
    within(details).queryByRole("button", { name: "Edit", exact: true }),
    null,
  );
  assert.equal(
    within(details).queryByRole("button", { name: "Delete schedule" }),
    null,
  );
  assert.equal(within(details).queryByRole("textbox"), null);
  assert.equal(within(details).queryByRole("combobox"), null);
  assert.equal(
    within(details).queryByRole("button", { name: "Confirm" }),
    null,
  );
  assert.equal(
    within(details).queryByRole("button", { name: "Run now" }),
    null,
  );
  assert.equal(within(details).queryByRole("button", { name: "Pause" }), null);
  assert.equal(within(details).queryByRole("button", { name: "Resume" }), null);
  await user.keyboard("{Escape}");
  await waitFor(() => assert.ok(screen.queryByRole("dialog") === null));
  await waitFor(() =>
    assert.ok(
      document.activeElement ===
        within(actions).getByRole("button", {
          name: "Run history: Review",
        }),
    ),
  );
});

test("healthy Schedule storage allows deletion without background wake", async () => {
  const snapshot = scheduleSnapshot();
  snapshot.capabilities.scheduledTasks = false;
  snapshot.capabilities.backgroundScheduleWake = false;
  const deleted = [];
  const overrides = {
    disabled: true,
    onDelete: async (...identity) => deleted.push(identity),
  };
  const page = renderDom(scheduledElement(snapshot, overrides));
  const user = userEvent.setup({ document });
  await user.click(screen.getByRole("button", { name: "Edit" }));
  const deletion = await screen.findByRole("button", {
    name: "Delete schedule",
  });
  assert.equal(deletion.disabled, false);
  page.rerender(
    scheduledElement(snapshot, { ...overrides, bridgeUnavailable: true }),
  );
  assert.equal(deletion.disabled, true);
  page.rerender(
    scheduledElement(
      {
        ...snapshot,
        capabilities: {
          ...snapshot.capabilities,
          scheduledTaskPersistence: false,
        },
      },
      overrides,
    ),
  );
  assert.equal(deletion.disabled, true);
  page.rerender(scheduledElement(snapshot, overrides));
  await user.click(deletion);
  await waitFor(() => assert.deepEqual(deleted, [["8", "1"]]));
});

test("history stays compact and links each available real Task without management controls", async () => {
  let opened;
  renderDom(
    scheduledElement(
      scheduleSnapshot({
        occurrences: [
          finishedOccurrence({
            plannedAtUnixSeconds: "1799996400",
            triggeredAtUnixSeconds: "1799996400",
            taskId: "1",
            taskOutcome: "unavailable",
            taskCause: null,
          }),
          finishedOccurrence({ taskId: "2" }),
          finishedOccurrence({
            plannedAtUnixSeconds: "1800003600",
            triggeredAtUnixSeconds: "1800003600",
            taskId: "3",
            taskOutcome: null,
            taskCause: null,
          }),
        ],
      }),
      {
        onOpenTask: (id) => {
          opened = id;
        },
      },
    ),
  );
  fireEvent.click(screen.getByRole("button", { name: "Run history: Review" }));
  const dialog = screen.getByRole("dialog", { name: "Run history: Review" });
  assert.ok(dialog.classList.contains("scheduled-history-dialog"));
  assert.equal(dialog.querySelector("footer"), null);
  assert.equal(dialog.querySelector("h2").textContent, "Run history");
  assert.equal(
    dialog.querySelector(".scheduled-history-title").textContent,
    "Review",
  );
  const rows = within(dialog).getAllByRole("listitem");
  assert.equal(rows.length, 3);
  assert.equal(
    rows[0].querySelector("time").dateTime,
    new Date(1_800_003_600_000).toISOString(),
  );
  assert.match(
    rows[0].querySelector(".scheduled-history-state").textContent,
    /Running/,
  );
  assert.match(rows[1].textContent, /Completed/);
  assert.match(rows[2].textContent, /Original task unavailable/);
  assert.equal(within(rows[2]).queryByRole("button"), null);
  const result = within(rows[0]).getByRole("button", { name: "View run" });
  assert.equal(result.textContent, "");
  assert.ok(result.querySelector("svg"));
  fireEvent.click(result);
  assert.equal(opened, "3");
  assert.equal(
    within(dialog).getAllByRole("button", { name: "Close" }).length,
    1,
  );
});

test("Run now reports the Host rejection even when the list still looks runnable", async () => {
  let rejection;
  const fail = async () => {
    throw new Error(rejection);
  };
  renderDom(
    scheduledElement(
      scheduleSnapshot(),
      { onRunNow: fail, onSetEnabled: fail },
      "zh-CN",
    ),
  );
  const user = userEvent.setup({ document });
  const run = screen.getByRole("button", { name: "立即运行" });
  for (const [error, expected] of [
    ["TaskBusy", "上一次任务仍在运行。"],
    ["ExecutionGenerationMismatch", "模型或连接已变更，请编辑并确认。"],
    ["ExecutionUnavailable", "模型或连接已变更，请编辑并确认。"],
    ["ModelSelectionChanged", "模型或连接已变更，请编辑并确认。"],
    ["ExecutorShuttingDown", "应用正在退出，请重新打开后编辑确认。"],
    ["ScheduledOccurrenceCapacity", "运行容量不足，请释放容量后编辑确认。"],
    ["QueueFull", "运行容量不足，请释放容量后编辑确认。"],
    ["ScheduleTimerUnavailable", "后台计时不可用，请重新打开应用后编辑确认。"],
    ["WorkspaceUnavailable", "自动工作区不可用，请检查设置后编辑确认。"],
    [
      "ScheduledTaskPersistenceFailed",
      "运行记录未能保存，请先处理持久化错误。",
    ],
  ]) {
    rejection = error;
    await user.click(run);
    assert.equal(screen.getByRole("alert").textContent, expected, error);
  }
  rejection = "TaskBusy";
  await user.click(screen.getByRole("switch"));
  assert.equal(
    screen.getByRole("alert").textContent,
    "MetaWork 无法完成这次定时任务操作。",
  );
});

test("list action failures stay visible without opening an editor", async () => {
  renderDom(
    scheduledElement(scheduleSnapshot(), {
      onRunNow: async () => {
        throw new Error("internal implementation error");
      },
    }),
  );
  const user = userEvent.setup({ document });
  await user.click(screen.getByRole("button", { name: "Run now" }));
  await waitFor(() =>
    assert.match(
      screen.getByRole("alert").textContent,
      /could not complete this schedule change/,
    ),
  );
  assert.equal(screen.queryByRole("dialog"), null);
  assert.doesNotMatch(
    document.body.textContent,
    /internal implementation error/,
  );
});

test("permission-stopped Schedule explains confirmation and opens the original Task", () => {
  const opened = [];
  const snapshot = scheduleSnapshot({
    enabled: false,
    health: "needs_attention",
    failureReason: "permission_required",
    nextRunAtUnixSeconds: null,
    occurrences: [
      {
        plannedAtUnixSeconds: "2000",
        triggeredAtUnixSeconds: "2000",
        source: "timer",
        result: "submitted",
        taskId: "3",
        reason: "permission_required",
        taskOutcome: "stopped",
        taskCause: null,
        unapprovedSteps: false,
        awaitingApproval: false,
      },
    ],
  });
  renderDom(
    scheduledElement(snapshot, { onOpenTask: (id) => opened.push(id) }),
  );
  assert.match(
    document.body.textContent,
    /permission was required.*edit and confirm/i,
  );
  fireEvent.click(screen.getByRole("button", { name: "View result" }));
  assert.deepEqual(opened, ["3"]);
});

test("expired one-time edits require a future date and time at confirmation", async (ctx) => {
  let now = new Date("2032-01-31T12:00").getTime();
  ctx.mock.method(Date, "now", () => now);
  let saved;
  renderDom(
    scheduledElement(
      scheduleSnapshot({
        recurrence: {
          kind: "once",
          atUnixSeconds: String(Date.parse("2032-01-30T09:00") / 1000),
        },
        enabled: false,
        health: "completed",
        nextRunAtUnixSeconds: null,
      }),
      {
        onUpdate: async (_id, _epoch, input) => {
          saved = input;
        },
      },
    ),
  );
  const user = userEvent.setup({ document });
  await user.click(screen.getByRole("button", { name: "Edit", exact: true }));
  const time = timeControl();
  assert.equal(time.textContent, "01/30/2032 09:00");
  assert.equal(time.getAttribute("aria-invalid"), "true");
  assert.equal(screen.getByRole("button", { name: "Confirm" }).disabled, true);
  await chooseTime(user, "13:00");
  assert.equal(screen.getByRole("button", { name: "Confirm" }).disabled, true);
  await chooseDate(user, "2032-02-02");
  assert.equal(screen.getByRole("button", { name: "Confirm" }).disabled, false);
  now = new Date("2032-02-02T13:00").getTime();
  fireEvent.click(screen.getByRole("button", { name: "Confirm" }));
  await screen.findByText("Choose a future time for this one-time run.");
  assert.equal(time.getAttribute("aria-invalid"), "true");
  assert.equal(time.textContent, "02/02/2032 13:00");
  assert.equal(saved, undefined);
  await chooseDate(user, "2032-02-03");
  await user.click(screen.getByRole("button", { name: "Confirm" }));
  await waitFor(() => assert.ok(saved));
  assert.equal(
    saved.recurrence.atUnixSeconds,
    String(new Date("2032-02-03T13:00").getTime() / 1000),
  );
});

test("unavailable history is distinct from failure and delay retains its planned time", () => {
  const snapshot = scheduleSnapshot({
    occurrences: [
      {
        plannedAtUnixSeconds: "2000",
        triggeredAtUnixSeconds: "2100",
        source: "timer",
        result: "submitted",
        taskId: "3",
        reason: null,
        taskOutcome: "unavailable",
        taskCause: null,
        unapprovedSteps: false,
        awaitingApproval: false,
      },
    ],
  });
  renderDom(scheduledElement(snapshot));
  fireEvent.click(screen.getByRole("button", { name: "Run history: Review" }));
  assert.match(document.body.textContent, /Original task unavailable/);
  assert.match(document.body.textContent, /Delayed from/);
  assert.doesNotMatch(document.body.textContent, /Run failed/);
  assert.equal(screen.queryByRole("button", { name: "View result" }), null);
});

test("Scheduled tasks is a truthful independent management page", () => {
  const snapshot = structuredClone(fixture);
  snapshot.capabilities.automaticWorkspaces = true;
  snapshot.capabilities.scheduledTasks = true;
  snapshot.capabilities.scheduledTaskPersistence = true;
  snapshot.capabilities.scheduledTaskPersistenceHealth = "ready";
  snapshot.capabilities.backgroundScheduleWake = true;
  snapshot.scheduledTasks = [
    {
      id: "8",
      epoch: "1",
      title: "Daily repository summary",
      titleRedacted: false,
      approvalMode: "manual",
      enabled: true,
      health: "ready",
      failureReason: null,
      admission: "runnable",
      binding: {
        status: "bound",
        modelRef: { sourceId: "metask", modelId: "fixture-model" },
        sourceGeneration: "1",
        protocol: "openai_chat_completions",
        reasoningEffort: null,
      },
      input: {
        kind: "text",
        text: "Summarize current changes",
        redacted: false,
      },
      recurrence: {
        kind: "interval",
        startAtUnixSeconds: "1800000000",
        everySeconds: "86400",
      },
      nextRunAtUnixSeconds: "1800000000",
      occurrences: [],
    },
  ];
  const html = render(snapshot);
  assert.match(html, /Scheduled tasks/);
  assert.match(
    html,
    /Run tasks on schedule, even with the window closed, and get notified when they finish/,
  );
  assert.doesNotMatch(html, /scheduled-background-state/);
  assert.match(html, /Search scheduled tasks/);
  assert.match(html, /type="search"/);
  assert.doesNotMatch(
    html,
    /scheduled-toolbar|scheduled-count|<h2[^>]*>Enabled/,
  );
  assert.match(html, /Daily repository summary/);
  assert.match(html, /Schedule actions: Daily repository summary/);
  assert.doesNotMatch(html, /cron/i);
});

test("schedule search stays compact in the header and preserves and clears filters", async () => {
  const snapshot = scheduleSnapshot();
  snapshot.scheduledTasks.push({
    ...structuredClone(snapshot.scheduledTasks[0]),
    id: "9",
    title: "Weekly report",
    input: { kind: "text", text: "Summarize the budget", redacted: false },
  });
  renderDom(scheduledElement(snapshot));
  const user = userEvent.setup({ document: dom.window.document });
  const search = screen.getByRole("searchbox", {
    name: "Search scheduled tasks",
  });
  assert.ok(
    search
      .closest(".scheduled-header-actions")
      .contains(screen.getByRole("button", { name: "New" })),
  );
  await user.type(search, "budget");
  assert.equal(screen.queryByText("Review", { exact: true }), null);
  assert.ok(screen.getByText("Weekly report", { exact: true }));
  await user.click(screen.getByRole("button", { name: "Clear search" }));
  assert.ok(screen.getByText("Review", { exact: true }));
  assert.ok(screen.getByText("Weekly report", { exact: true }));
  assert.equal(document.activeElement, search);
  const reopened = search;
  await user.type(reopened, "no matching schedule");
  assert.ok(screen.getByText("No matching schedules"));
  await user.click(screen.getByRole("button", { name: "Clear search" }));
  await user.type(reopened, "Weekly");
  assert.ok(screen.getByText("Weekly report", { exact: true }));
  assert.equal(screen.queryByText("Review", { exact: true }), null);
});

test("Empty scheduled tasks page keeps a single create entry without templates", () => {
  const snapshot = structuredClone(fixture);
  snapshot.capabilities.automaticWorkspaces = true;
  snapshot.capabilities.scheduledTasks = true;
  snapshot.capabilities.scheduledTaskPersistence = true;
  snapshot.capabilities.scheduledTaskPersistenceHealth = "ready";
  snapshot.capabilities.backgroundScheduleWake = true;
  const html = render(snapshot);
  assert.match(html, /No scheduled tasks yet/);
  assert.equal((html.match(/New<\/button>/g) ?? []).length, 1);
  assert.doesNotMatch(
    html,
    /Suggestions|Daily brief|Weekly review|Follow-up check/,
  );
  assert.doesNotMatch(html, /Search scheduled tasks/);
});

test("Schedule store recovery stays available when normal scheduling is blocked and requires confirmation", async () => {
  const snapshot = structuredClone(fixture);
  snapshot.capabilities.scheduledTasks = false;
  snapshot.capabilities.scheduledTaskPersistence = false;
  snapshot.capabilities.scheduledTaskPersistenceHealth = "corrupt";
  snapshot.capabilities.scheduledTaskRecoveryAvailable = true;
  let recoveries = 0;
  renderDom(
    scheduledElement(snapshot, {
      disabled: true,
      bridgeUnavailable: false,
      onRecover: async () => {
        recoveries += 1;
        return { outcome: "recovered" };
      },
    }),
  );

  const recovery = screen.getByRole("button", {
    name: "Start with a clean store",
  });
  assert.equal(recovery.disabled, false);
  fireEvent.click(recovery);
  assert.ok(
    screen.getByRole("alertdialog", { name: "Replace saved schedules?" }),
  );
  assert.match(
    screen.getByText(/write the schedules still available/).textContent,
    /retain the current scheduled task file.*Retired formats will not be loaded/,
  );
  fireEvent.click(screen.getByRole("button", { name: "Keep current state" }));
  assert.equal(recoveries, 0);

  fireEvent.click(recovery);
  fireEvent.click(
    screen.getByRole("button", { name: "Retain file and reset" }),
  );
  await waitFor(() => assert.equal(recoveries, 1));
});

test("Text schedules use an Automatic Workspace without requiring a Manual Workspace", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const snapshot = structuredClone(fixture);
  snapshot.capabilities.automaticWorkspaces = true;
  snapshot.capabilities.scheduledTasks = true;
  snapshot.capabilities.scheduledTaskPersistence = true;
  snapshot.capabilities.scheduledTaskPersistenceHealth = "ready";
  snapshot.capabilities.backgroundScheduleWake = true;
  snapshot.workspaces = [];
  snapshot.tasks = [];
  let created = null;
  renderDom(
    scheduledElement(snapshot, {
      onCreate: async (input) => {
        created = input;
      },
    }),
  );

  const newSchedule = screen.getByRole("button", { name: "New" });
  newSchedule.focus();
  fireEvent.click(newSchedule);
  const dialog = screen.getByRole("dialog", { name: "New schedule" });
  assert.equal(screen.queryByRole("button", { name: "Skill" }), null);
  assert.doesNotMatch(dialog.textContent, /workspace/i);
  fireEvent.change(screen.getByLabelText("Name"), {
    target: { value: "Independent brief" },
  });
  fireEvent.change(
    screen.getByPlaceholderText(/Describe what MetaWork should do/),
    { target: { value: "Summarize current work" } },
  );
  await user.click(screen.getByRole("combobox", { name: "Permissions" }));
  const fullAccess = await screen.findByRole("option", {
    name: /^Full access/,
  });
  assert.match(
    fullAccess.textContent,
    /Skips routine approval; system protections still apply/,
  );
  assert.ok(fullAccess.querySelector(".selection-menu-item-leading svg"));
  await user.click(fullAccess);
  fireEvent.click(screen.getByRole("button", { name: "Confirm" }));
  await waitFor(() => assert.ok(created));
  assert.equal("target" in created, false);
  assert.equal("workspaceId" in created, false);
  assert.equal(created.input.kind, "text");
  assert.equal(created.approvalMode, "full_access");
  assert.equal(created.modelSelection.targetModelRef.modelId, "fixture-model");
  assert.equal("protocol" in created.modelSelection, false);
});

test("schedule selection submits exact source proof independently of generic New Task admission", async () => {
  for (const source of ["metask", "custom"]) {
    for (const protocol of [
      "anthropic_messages",
      "openai_responses",
      "openai_chat_completions",
      "gemini_native",
    ]) {
      const snapshot = structuredClone(fixture);
      snapshot.capabilities.automaticWorkspaces = true;
      snapshot.capabilities.scheduledTasks = true;
      snapshot.capabilities.scheduledTaskPersistence = true;
      snapshot.capabilities.scheduledTaskPersistenceHealth = "ready";
      const provider = snapshot.models.providers[0];
      provider.sourceGeneration = "7";
      if (source === "custom") {
        snapshot.models.customProviders = [
          {
            id: "custom",
            protocol,
            sourceGeneration: "7",
            enabled: true,
            state: "ready",
            credentialStatus: "ready",
            models: [{ id: "fixture-model", ready: true }],
          },
        ];
        snapshot.models.defaultSelection = {
          sourceId: "custom",
          modelId: "fixture-model",
        };
        snapshot.models.defaultSelectionDisplayName = null;
      }
      let created = null;
      renderDom(
        scheduledElement(snapshot, {
          onCreate: async (input) => {
            created = input;
          },
        }),
      );
      fireEvent.click(screen.getByRole("button", { name: "New" }));
      fireEvent.change(screen.getByLabelText("Name"), {
        target: { value: "Work summary" },
      });
      fireEvent.change(screen.getByLabelText("Instruction"), {
        target: { value: "Summarize current work" },
      });
      const save = screen.getByRole("button", { name: "Confirm" });
      assert.equal(save.disabled, false);
      fireEvent.click(save);
      await waitFor(() => assert.ok(created));
      assert.equal("protocol" in created.modelSelection, false);
      assert.equal(created.modelSelection.expectedSourceGeneration, "7");
      assert.equal(created.modelSelection.targetModelRef.sourceId, source);
      cleanup();
    }
  }
  const stale = structuredClone(fixture);
  stale.capabilities.automaticWorkspaces = true;
  stale.capabilities.scheduledTasks = true;
  stale.capabilities.scheduledTaskPersistence = true;
  stale.capabilities.scheduledTaskPersistenceHealth = "ready";
  stale.newTaskAdmission = {
    available: false,
    reason: "workspace_unavailable",
    metask: "none",
  };
  renderDom(scheduledElement(stale));
  fireEvent.click(screen.getByRole("button", { name: "New" }));
  fireEvent.change(screen.getByLabelText("Name"), {
    target: { value: "Work summary" },
  });
  fireEvent.change(screen.getByLabelText("Instruction"), {
    target: { value: "Summarize current work" },
  });
  assert.equal(screen.getByRole("button", { name: "Confirm" }).disabled, false);
});

function effortSnapshot(overrides = {}) {
  const snapshot = scheduleSnapshot(overrides);
  const [model] = snapshot.models.providers[0].models;
  const named = (id, reasoningEffort) => ({
    ...model,
    id,
    displayName: id,
    reasoningEffort,
  });
  snapshot.models.providers[0].models = [
    { ...model, reasoningEffort: { efforts, selected: "max" } },
    named("other-model", { efforts: ["medium", "high"], selected: "medium" }),
    named("plain-model", null),
  ];
  return snapshot;
}
const efforts = ["low", "high", "max"];
const effortField = () =>
  screen.queryByRole("combobox", { name: "Reasoning effort" });
async function choose(user, field, option) {
  await user.click(screen.getByRole("combobox", { name: field }));
  await user.click(await screen.findByRole("option", { name: option }));
}

test("a new plan starts at the model's effort and submits only one picked in the form", async () => {
  const created = [];
  const user = userEvent.setup({ document });
  renderDom(
    scheduledElement(effortSnapshot(), {
      onCreate: async (input) => {
        created.push(input.reasoningEffort);
      },
    }),
  );
  const start = async () => {
    await user.click(screen.getByRole("button", { name: "New" }));
    fireEvent.change(screen.getByLabelText("Name"), {
      target: { value: "Work summary" },
    });
    fireEvent.change(screen.getByLabelText("Instruction"), {
      target: { value: "Summarize current work" },
    });
  };
  const confirm = async (count) => {
    await user.click(screen.getByRole("button", { name: "Confirm" }));
    await waitFor(() => assert.equal(created.length, count));
  };

  await start();
  assert.equal(effortField().textContent, "Max");
  await confirm(1);

  // Picking the marked one is a pick.
  await start();
  await choose(user, "Reasoning effort", "Max");
  await confirm(2);

  await start();
  await choose(user, "Reasoning effort", "Low");
  assert.equal(effortField().textContent, "Low");
  await confirm(3);

  // A pick belongs to the model it was made for.
  await start();
  await choose(user, "Reasoning effort", "High");
  await choose(user, "Model", "other-model");
  assert.equal(effortField().textContent, "Medium");
  await confirm(4);

  await start();
  await choose(user, "Model", "plain-model");
  assert.equal(effortField() === null, true);
  await confirm(5);

  assert.deepEqual(created, [null, "max", "low", null, null]);
});

test("a plan shows its own effort and an edit that leaves it alone submits none", async () => {
  const updated = [];
  const user = userEvent.setup({ document });
  const snapshot = effortSnapshot();
  Object.assign(snapshot.scheduledTasks[0].binding, {
    modelRef: { sourceId: "metask", modelId: "fixture-model" },
    reasoningEffort: "low",
  });
  renderDom(
    scheduledElement(snapshot, {
      onUpdate: async (...args) => {
        updated.push(args[2]);
      },
    }),
  );
  const edit = () =>
    user.click(screen.getByRole("button", { name: "Edit", exact: true }));
  const confirm = async (count) => {
    await user.click(screen.getByRole("button", { name: "Confirm" }));
    await waitFor(() => assert.equal(updated.length, count));
  };

  await edit();
  assert.equal(effortField().textContent, "Low");
  await confirm(1);

  await edit();
  await choose(user, "Reasoning effort", "High");
  await confirm(2);

  // Another model starts at its own, and coming back shows the plan's again.
  await edit();
  await choose(user, "Model", "other-model");
  assert.equal(effortField().textContent, "Medium");
  await choose(user, "Model", "Fixture model");
  assert.equal(effortField().textContent, "Low");
  await confirm(3);

  assert.deepEqual(
    updated.map((input) => [
      input.reasoningEffort,
      input.modelSelection?.targetModelRef.modelId ?? null,
    ]),
    [
      [null, null],
      ["high", null],
      [null, "fixture-model"],
    ],
  );
});

test("a plan whose model is not listed offers no effort", async () => {
  const user = userEvent.setup({ document });
  renderDom(scheduledElement(effortSnapshot()));
  await user.click(screen.getByRole("button", { name: "Edit", exact: true }));
  assert.equal(effortField() === null, true);
});

test("a newly chosen Metask model waits out its connection before saving", async () => {
  const snapshot = scheduleSnapshot();
  snapshot.newTaskAdmission.metask = "unreachable";
  renderDom(scheduledElement(snapshot));
  fireEvent.click(screen.getByRole("button", { name: "New" }));
  fireEvent.change(screen.getByLabelText("Name"), {
    target: { value: "Work summary" },
  });
  fireEvent.change(screen.getByLabelText("Instruction"), {
    target: { value: "Summarize current work" },
  });
  assert.equal(screen.getByRole("button", { name: "Confirm" }).disabled, true);
  assert.ok(screen.getByText(/Can't reach Metask right now/));
  cleanup();

  // An edit that keeps the stored binding resolves no model.
  renderDom(scheduledElement(snapshot));
  fireEvent.click(screen.getByRole("button", { name: "Edit", exact: true }));
  assert.equal(screen.getByRole("button", { name: "Confirm" }).disabled, false);
  assert.equal(screen.queryByText(/Can't reach Metask right now/), null);
});

test("a schedule is not saved on a newly chosen model above the account's level", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const snapshot = scheduleSnapshot();
  const [model] = snapshot.models.providers[0].models;
  model.vipLock = { minLevel: 3 };
  snapshot.models.providers[0].models.push({
    ...model,
    id: "open-model",
    displayName: "Open model",
    vipLock: null,
  });
  renderDom(scheduledElement(snapshot));
  fireEvent.click(screen.getByRole("button", { name: "New" }));
  fireEvent.change(screen.getByLabelText("Name"), {
    target: { value: "Work summary" },
  });
  fireEvent.change(screen.getByLabelText("Instruction"), {
    target: { value: "Summarize current work" },
  });
  const confirm = () => screen.getByRole("button", { name: "Confirm" });
  assert.equal(confirm().disabled, true);
  assert.ok(screen.getByText(/needs a higher VIP level/));
  await user.click(screen.getByRole("combobox", { name: "Model" }));
  const locked = await screen.findByRole("option", { name: /VIP3 or higher/ });
  assert.equal(locked.getAttribute("aria-disabled"), "true");
  await user.click(screen.getByRole("option", { name: "Open model" }));
  assert.equal(confirm().disabled, false);
  assert.ok(screen.queryByText(/needs a higher VIP level/) === null);
  cleanup();

  // An edit that keeps the stored binding resolves no model.
  renderDom(scheduledElement(snapshot));
  fireEvent.click(screen.getByRole("button", { name: "Edit", exact: true }));
  assert.equal(confirm().disabled, false);
  assert.ok(screen.queryByText(/needs a higher VIP level/) === null);
});

test("schedule instructions have no separate Skill or Workspace configuration", () => {
  const snapshot = structuredClone(fixture);
  snapshot.capabilities.automaticWorkspaces = true;
  snapshot.capabilities.scheduledTasks = true;
  snapshot.capabilities.scheduledTaskPersistence = true;
  snapshot.capabilities.scheduledTaskPersistenceHealth = "ready";
  renderDom(scheduledElement(snapshot));

  fireEvent.click(screen.getByRole("button", { name: "New" }));
  assert.equal(screen.queryByRole("button", { name: "Skill" }), null);
  assert.equal(screen.queryByLabelText(/Choose a skill/), null);
  const dialog = screen.getByRole("dialog", { name: "New schedule" });
  assert.doesNotMatch(dialog.textContent, /workspace/i);
});

test("the schedule editor uses repeat and time controls for each new frequency", async () => {
  const snapshot = structuredClone(fixture);
  snapshot.capabilities.automaticWorkspaces = true;
  snapshot.capabilities.scheduledTasks = true;
  snapshot.capabilities.scheduledTaskPersistence = true;
  snapshot.capabilities.scheduledTaskPersistenceHealth = "ready";
  renderDom(scheduledElement(snapshot));

  const trigger = screen.getByRole("button", { name: "New" });
  trigger.focus();
  fireEvent.click(trigger);
  const dialog = screen.getByRole("dialog", { name: "New schedule" });
  const name = screen.getByLabelText("Name");
  await waitFor(() => assert.ok(document.activeElement === name));
  assert.equal(dialog.querySelectorAll("h2").length, 1);
  assert.doesNotMatch(dialog.textContent, /Untitled task|Times use/);
  const instruction = screen.getByLabelText("Instruction");
  const model = screen.getByRole("combobox", { name: "Model" });
  assert.ok(
    name.compareDocumentPosition(instruction) &
      Node.DOCUMENT_POSITION_FOLLOWING,
  );
  assert.ok(
    instruction.compareDocumentPosition(model) &
      Node.DOCUMENT_POSITION_FOLLOWING,
  );
  const composer = within(dialog).getByRole("region", { name: "What to run" });
  assert.ok(composer.contains(instruction));
  assert.ok(composer.contains(model));
  const permission = screen.getByRole("combobox", { name: "Permissions" });
  assert.ok(
    permission.compareDocumentPosition(model) &
      Node.DOCUMENT_POSITION_FOLLOWING,
  );
  assert.ok(
    composer.contains(screen.getByRole("combobox", { name: "Permissions" })),
  );
  // A new plan starts in the new-task default mode.
  assert.equal(
    screen.getByRole("combobox", { name: "Permissions" }).textContent,
    "Automatic approval",
  );
  const user = userEvent.setup({ document: dom.window.document });
  await user.click(screen.getByRole("combobox", { name: "Permissions" }));
  // The three task modes, each saying what an unattended run does when
  // approval is needed: nobody is asked to stand by.
  const approval = await screen.findByRole("option", {
    name: /^Manual approval/,
  });
  assert.match(
    approval.textContent,
    /notifies you and waits up to 2 hours or until the next run\. If nobody answers, that step is skipped and the run continues/,
  );
  assert.ok(approval.querySelector(".selection-menu-item-leading svg"));
  const review = screen.getByRole("option", { name: /^Automatic approval/ });
  assert.match(review.textContent, /The model reviews first/);
  const full = screen.getByRole("option", { name: /^Full access/ });
  assert.match(full.textContent, /a command that names one still asks you/);
  await user.keyboard("{Escape}");
  assert.ok(screen.getByRole("dialog", { name: "New schedule" }));
  assert.ok(screen.getByRole("heading", { level: 3, name: "When" }));
  assert.equal(dialog.querySelectorAll("fieldset, legend").length, 0);
  assert.ok(
    [...dialog.querySelectorAll("button")].every(
      (button) => button.type === "button",
    ),
  );
  assert.equal(screen.queryByRole("button", { name: "Skill" }), null);

  await user.click(screen.getByRole("button", { name: "Repeat", exact: true }));
  assert.deepEqual(
    (await screen.findAllByRole("menuitem")).map(
      (option) => option.textContent,
    ),
    ["Once", "Daily", "Weekly", "Monthly"],
  );
  await user.click(
    await screen.findByRole("menuitem", { name: "Daily", exact: true }),
  );
  assert.equal(screen.queryByRole("spinbutton", { name: "Every" }), null);
  const timeSection = screen.getByRole("region", { name: "When" });
  assert.equal(within(timeSection).getAllByRole("button").length, 2);
  for (const frequency of ["Weekly", "Monthly", "Once"]) {
    await chooseFrequency(user, frequency);
    assert.equal(within(timeSection).getAllByRole("button").length, 2);
    assert.ok(within(timeControl()).getByRole("button"));
  }
  assert.equal(dialog.querySelectorAll("select").length, 0);
  assert.ok(dialog.querySelector('[role="combobox"]'));

  const css = readFileSync(
    join(process.cwd(), "frontend/src/index.css"),
    "utf8",
  );
  assert.match(css, /input\[type="number"\][\s\S]*?appearance: textfield;/);
  assert.match(css, /::-webkit-search-cancel-button/);
  assert.match(css, /resize: none;/);
  assert.doesNotMatch(css, /\.scheduled-editor fieldset/);
  const source = readFileSync(
    join(
      process.cwd(),
      "frontend/src/features/scheduled-tasks/ScheduledTasksPage.tsx",
    ),
    "utf8",
  );
  assert.doesNotMatch(source, /\bDrawer\b|ui\/drawer\.tsx|<Editor\./);
  assert.ok(within(dialog).getByRole("button", { name: "Confirm" }));
  await user.click(within(dialog).getByRole("button", { name: "Cancel" }));
  await waitFor(() => assert.ok(screen.queryByRole("dialog") === null));
  await waitFor(() => assert.ok(document.activeElement === trigger));
});

test("Primary tools and plugin categories reuse the Skills, MCP and Scheduled task routes", () => {
  const source = readFileSync(
    join(process.cwd(), "frontend/src/app/App.tsx"),
    "utf8",
  );
  const navigation = source.match(
    /<nav\s+className="primary-navigation"[\s\S]*?<\/nav>/,
  )?.[0];
  assert.ok(navigation);
  assert.deepEqual(
    [...navigation.matchAll(/\["([^"]+)", "[^"]+", "[^"]+"\]/g)].map(
      ([, route]) => route,
    ),
    ["knowledge", "skills", "scheduled-tasks"],
  );
  const plugins = readFileSync(
    join(process.cwd(), "frontend/src/app/PluginNavigation.tsx"),
    "utf8",
  );
  assert.match(plugins, /\["skills", "skills\.title"\]/);
  assert.match(plugins, /\["mcp", "mcp\.title"\]/);
  assert.doesNotMatch(navigation, /task\.new/);
  assert.doesNotMatch(navigation, /capabilities\.mcpManagement/);
  // The MCP route mounts the MCP feature, whose page shows the snapshot's.
  assert.match(source, /route === "mcp" \? \(\s*<McpManagement\b/);
  const mcp = readFileSync(
    join(process.cwd(), "frontend/src/features/mcp/McpManagement.tsx"),
    "utf8",
  );
  assert.match(mcp, /<McpPage[\s\S]*?management=\{snapshot\.mcp\}/);
  assert.doesNotMatch(
    source,
    /route === "mcp"\s*&&\s*!appState\.snapshot\.capabilities\.mcpManagement/,
  );
});

test("Scheduled task Bridge commands preserve IDs, epochs, and exact payloads", async () => {
  const calls = [];
  const client = new BridgeClient({
    bridge: {
      async invoke(command, payload) {
        calls.push({ command, payload });
        if (command.endsWith(".create"))
          return { scheduledTaskId: "8", epoch: "1", accepted: true };
        if (command.endsWith(".setEnabled"))
          return { scheduledTaskId: "8", epoch: "2", enabled: false };
        if (command.endsWith(".runNow"))
          return { scheduledTaskId: "8", taskId: "9", accepted: true };
        if (command.endsWith(".delete"))
          return { scheduledTaskId: "8", deleted: true };
        throw new Error(`unexpected command ${command}`);
      },
      on() {
        return () => undefined;
      },
    },
  });
  const mutation = {
    title: "Summary",
    binding: {
      modelRef: { sourceId: "metask", modelId: "fixture-model" },
      sourceGeneration: "1",
      protocol: "openai_chat_completions",
    },
    approvalMode: "full_access",
    input: { kind: "text", text: "Summarize" },
    recurrence: { kind: "once", atUnixSeconds: "1800000000" },
  };
  assert.equal(
    (await client.scheduledTasks.create(mutation)).scheduledTaskId,
    "8",
  );
  // A requested restore can reconcile back to attention. The ACK is state,
  // not an echo of the request.
  assert.equal(
    (await client.scheduledTasks.setEnabled("8", "1", true)).enabled,
    false,
  );
  assert.equal((await client.scheduledTasks.runNow("8", "2")).taskId, "9");
  await client.scheduledTasks.delete("8", "2");
  assert.deepEqual(
    calls.map((call) => call.command),
    [
      "metawork.scheduledTasks.create",
      "metawork.scheduledTasks.setEnabled",
      "metawork.scheduledTasks.runNow",
      "metawork.scheduledTasks.delete",
    ],
  );
  assert.deepEqual(calls[0].payload, mutation);
  assert.deepEqual(calls[1].payload, {
    scheduledTaskId: "8",
    expectedEpoch: "1",
    enabled: true,
  });
});

test("an invalid starting preference can be replaced without default admission", async () => {
  const snapshot = structuredClone(fixture);
  snapshot.capabilities.automaticWorkspaces = true;
  snapshot.capabilities.scheduledTasks = true;
  snapshot.capabilities.scheduledTaskPersistence = true;
  snapshot.capabilities.scheduledTaskPersistenceHealth = "ready";
  snapshot.models.defaultSelection = {
    sourceId: "removed",
    modelId: "disabled",
  };
  snapshot.models.defaultSelectionDisplayName = null;
  snapshot.newTaskAdmission.available = false;
  let created = null;
  renderDom(
    scheduledElement(snapshot, {
      onCreate: async (input) => {
        created = input;
      },
    }),
  );
  fireEvent.click(screen.getByRole("button", { name: "New" }));
  fireEvent.change(screen.getByLabelText("Name"), {
    target: { value: "Work summary" },
  });
  fireEvent.change(screen.getByLabelText("Instruction"), {
    target: { value: "Summarize current work" },
  });
  assert.equal(screen.getByRole("button", { name: "Confirm" }).disabled, true);
  const user = userEvent.setup({ document: dom.window.document });
  await user.click(screen.getByRole("combobox", { name: "Model" }));
  const candidate = snapshot.models.providers[0].models[0];
  assert.equal(
    screen.queryByRole("option", { name: "Choose a model", exact: true }),
    null,
  );
  await user.click(
    await screen.findByRole("option", {
      name: candidate.displayName,
      exact: true,
    }),
  );
  fireEvent.click(screen.getByRole("button", { name: "Confirm" }));
  await waitFor(() => assert.ok(created));
  assert.deepEqual(created.modelSelection.targetModelRef, {
    sourceId: "metask",
    modelId: candidate.id,
  });
  assert.equal("protocol" in created.modelSelection, false);
});

function finishedOccurrence(overrides = {}) {
  return {
    plannedAtUnixSeconds: "1800000000",
    triggeredAtUnixSeconds: "1800000000",
    source: "timer",
    result: "submitted",
    taskId: "3",
    reason: null,
    taskOutcome: "completed",
    taskCause: null,
    unapprovedSteps: false,
    awaitingApproval: false,
    ...overrides,
  };
}

test("schedule tiles combine ordinary tasks and retain an attention group with failure reasons", () => {
  const snapshot = scheduleSnapshot();
  snapshot.scheduledTasks[0].title = "Active schedule";
  for (const [index, health] of [
    "paused",
    "needs_attention",
    "completed",
  ].entries()) {
    snapshot.scheduledTasks.push({
      ...structuredClone(snapshot.scheduledTasks[0]),
      id: String(index + 9),
      title: `${health} schedule`,
      enabled: false,
      health,
      failureReason: health === "needs_attention" ? "execution_changed" : null,
      nextRunAtUnixSeconds: null,
    });
  }
  renderDom(scheduledElement(snapshot));
  assert.deepEqual(
    screen
      .getAllByRole("heading", { level: 2 })
      .map((heading) => heading.textContent),
    ["Needs attention"],
  );
  const ordinary = screen.getByRole("list", { name: "Scheduled tasks" });
  const attention = screen.getByRole("list", { name: "Needs attention" });
  assert.equal(within(ordinary).getAllByRole("listitem").length, 3);
  assert.match(ordinary.textContent, /Active schedule/);
  assert.equal(within(attention).getAllByRole("listitem").length, 1);
  assert.match(attention.textContent, /The model or connection changed/);
  assert.equal(
    screen
      .getByRole("switch", {
        name: "Enable schedule: needs_attention schedule",
      })
      .getAttribute("aria-disabled"),
    "true",
  );
});

test("the description precedes the schedule line and countdown without hiding planned times", () => {
  for (const recurrence of [
    { kind: "once", atUnixSeconds: "1800000000" },
    {
      kind: "calendar",
      frequency: "daily",
      timezone: "Asia/Shanghai",
      startAtUnixSeconds: "1800000000",
      localTime: "16:00",
    },
  ]) {
    renderDom(scheduledElement(scheduleSnapshot({ recurrence })));
    const copy = document.querySelector(".scheduled-row-copy");
    const schedule = copy.querySelector(".scheduled-row-schedule");
    assert.equal(copy.querySelector("small").nextElementSibling, schedule);
    assert.equal(schedule.previousElementSibling.tagName, "SMALL");
    assert.equal(
      schedule.previousElementSibling.textContent,
      "Review every line\nAnd explain the result",
    );
    assert.match(
      schedule.querySelector(".scheduled-row-frequency").textContent,
      recurrence.kind === "once" ? /^Once .+\d/ : /^Daily \d{2}:\d{2}$/,
    );
    const time = schedule.querySelector("time");
    assert.ok(
      time.previousElementSibling.classList.contains("scheduled-row-frequency"),
    );
    assert.match(time.textContent, /Next run/);
    assert.equal(time.dateTime, new Date(1_800_000_000_000).toISOString());
    assert.equal(document.querySelectorAll(".scheduled-list time").length, 1);
    cleanup();
  }
});

test("a stopped one-time schedule retains its planned time without claiming a next run", () => {
  renderDom(
    scheduledElement(
      scheduleSnapshot({
        enabled: false,
        health: "completed",
        recurrence: { kind: "once", atUnixSeconds: "1800000000" },
        nextRunAtUnixSeconds: null,
      }),
    ),
  );
  const schedule = document.querySelector(".scheduled-row-schedule");
  assert.match(schedule.textContent, /Once .+\d/);
  assert.doesNotMatch(schedule.textContent, /Next run/);
  assert.equal(schedule.querySelectorAll("time").length, 0);
});

test("calendar rules show their saved clock separately from the relative next run", (ctx) => {
  const start = Date.parse("2026-11-07T00:00:00Z") / 1000;
  const next = start + 86400;
  ctx.mock.method(Date, "now", () => (next - 8 * 3600) * 1000);
  for (const [frequency, days, expected] of [
    ["daily", undefined, "每天 08:00"],
    ["weekly", [6], "每周 周六 08:00"],
    ["monthly", [7, 15], "每月 7日、15日 08:00"],
  ]) {
    renderDom(
      scheduledElement(
        scheduleSnapshot({
          recurrence: {
            kind: "calendar",
            frequency,
            days,
            timezone: "Asia/Shanghai",
            startAtUnixSeconds: String(start),
            localTime: "08:00",
          },
          nextRunAtUnixSeconds: String(next),
        }),
        {},
        "zh-CN",
      ),
    );
    assert.equal(
      document.querySelector(".scheduled-row-frequency").textContent,
      expected,
    );
    const countdown = document.querySelector(".scheduled-row-next");
    assert.match(countdown.textContent, /8小时后执行/);
    assert.equal(countdown.dateTime, new Date(next * 1000).toISOString());
    assert.equal(
      countdown.title,
      new Intl.DateTimeFormat("zh-CN", {
        month: "short",
        day: "numeric",
        weekday: "short",
        hour: "2-digit",
        minute: "2-digit",
      }).format(new Date(next * 1000)),
    );
    cleanup();
  }
});

test("relative execution times handle minutes, hours, days and overdue admission", (ctx) => {
  const now = 1_800_000_000_000;
  ctx.mock.method(Date, "now", () => now);
  for (const [seconds, expected] of [
    [30, "Runs in 1 minute"],
    [59 * 60, "Runs in 59 minutes"],
    [3600, "Runs in 1 hour"],
    [25 * 3600, "Runs in 1 day"],
    [0, "Waiting to run"],
    [-60, "Waiting to run"],
  ]) {
    renderDom(
      scheduledElement(
        scheduleSnapshot({
          nextRunAtUnixSeconds: String(now / 1000 + seconds),
        }),
      ),
    );
    assert.ok(
      document
        .querySelector(".scheduled-row-next")
        .textContent.endsWith(expected),
    );
    cleanup();
  }
});

test("each countdown changes on its own minute without a snapshot, and the timer ends with the page", async (ctx) => {
  // Ten seconds before a whole minute, which only the first plan falls on.
  const opened = 1_800_000_000_000 - 10_000;
  let now = opened;
  let timer;
  let cleared = false;
  ctx.mock.method(Date, "now", () => now);
  ctx.mock.method(window, "setTimeout", (callback, delay) => {
    timer = { callback, delay };
    return 123;
  });
  ctx.mock.method(window, "clearTimeout", (id) => {
    cleared = id === 123;
  });
  const snapshot = scheduleSnapshot({
    nextRunAtUnixSeconds: String(opened / 1000 + 130),
  });
  snapshot.scheduledTasks.push({
    ...structuredClone(snapshot.scheduledTasks[0]),
    id: "9",
    nextRunAtUnixSeconds: String(opened / 1000 + 167),
  });
  const view = renderDom(scheduledElement(snapshot));
  for (const [at, shown, next] of [
    [0, ["Runs in 3 minutes", "Runs in 3 minutes"], 10],
    [10, ["Runs in 2 minutes", "Runs in 3 minutes"], 37],
    [47, ["Runs in 2 minutes", "Runs in 2 minutes"], 23],
    // The computer slept past a change.
    [100, ["Runs in 1 minute", "Runs in 2 minutes"], 7],
    [107, ["Runs in 1 minute", "Runs in 1 minute"], 23],
    [130, ["Waiting to run", "Runs in 1 minute"], 37],
    [167, ["Waiting to run", "Waiting to run"], 60],
  ]) {
    if (at > 0) {
      now = opened + at * 1000;
      await act(() => timer.callback());
    }
    const rows = [...document.querySelectorAll(".scheduled-row-next")];
    assert.deepEqual(
      rows.map((row) => row.textContent.replace(/^Next run\s*/, "")),
      shown,
      `${at} s`,
    );
    assert.equal(timer.delay, next * 1000, `${at} s`);
  }
  view.unmount();
  assert.equal(cleared, true);
});

test("rows omit status badges and keep the latest real run result", () => {
  for (const health of ["paused", "needs_attention", "completed"]) {
    renderDom(
      scheduledElement(
        scheduleSnapshot({
          enabled: false,
          health,
          failureReason:
            health === "needs_attention" ? "execution_changed" : null,
          nextRunAtUnixSeconds: null,
          occurrences: [finishedOccurrence()],
        }),
      ),
    );
    const row = document.querySelector(".scheduled-list > li");
    const state = row.querySelector(".scheduled-row-schedule");
    assert.doesNotMatch(state.textContent, /No next run|connection changed/);
    assert.equal(row.querySelector(".scheduled-state"), null);
    assert.match(
      row.querySelector(".scheduled-row-result").textContent,
      /Latest run.*Completed/,
    );
    assert.doesNotMatch(state.textContent, /Completed/);
    if (health === "needs_attention") {
      assert.match(
        row.querySelector(".scheduled-row-reason").textContent,
        /connection changed/,
      );
    }
    cleanup();
  }
});

test("a skipped history entry explains the blocker and links to the previous real Task", async () => {
  let opened;
  renderDom(
    scheduledElement(
      scheduleSnapshot({
        occurrences: [
          finishedOccurrence({
            result: "skipped",
            taskOutcome: null,
            taskCause: null,
            reason: "previous_task_running",
          }),
        ],
      }),
      {
        onOpenTask: (id) => {
          opened = id;
        },
      },
    ),
  );
  fireEvent.click(screen.getByRole("button", { name: "Run history: Review" }));
  const history = document.querySelector(".scheduled-history");
  assert.match(history.textContent, /Skipped/);
  assert.match(
    history.querySelector(".scheduled-history-reason").textContent,
    /previous task is still running/i,
  );
  fireEvent.click(
    within(history).getByRole("button", { name: "View previous run" }),
  );
  assert.equal(opened, "3");
});

test("a changed item epoch keeps the draft and requires an explicit reload before saving", async () => {
  let updated;
  const snapshot = scheduleSnapshot();
  const overrides = {
    onUpdate: async (...args) => {
      updated = args;
    },
  };
  const view = renderDom(scheduledElement(snapshot, overrides));
  fireEvent.click(screen.getByRole("button", { name: "Edit", exact: true }));
  fireEvent.change(screen.getByLabelText("Name"), {
    target: { value: "My unsaved name" },
  });
  const changed = scheduleSnapshot({ epoch: "2", title: "Changed elsewhere" });
  view.rerender(scheduledElement(changed, overrides));
  assert.match(screen.getByRole("alert").textContent, /schedule has changed/);
  assert.equal(screen.getByLabelText("Name").value, "My unsaved name");
  assert.equal(screen.getByRole("button", { name: "Confirm" }).disabled, true);
  fireEvent.click(screen.getByRole("button", { name: "Confirm" }));
  assert.equal(updated, undefined);
  fireEvent.click(screen.getByRole("button", { name: "Reload schedule" }));
  assert.equal(screen.getByLabelText("Name").value, "Changed elsewhere");
  fireEvent.click(screen.getByRole("button", { name: "Confirm" }));
  await waitFor(() => assert.ok(updated));
  assert.deepEqual(updated.slice(0, 2), ["8", "2"]);
  assert.equal(updated[2].title, "Changed elsewhere");
});

test("run history stays current without duplicating the task definition", async () => {
  let updated;
  const overrides = {
    onUpdate: async (...args) => {
      updated = args;
    },
  };
  const view = renderDom(scheduledElement(scheduleSnapshot(), overrides));
  const user = userEvent.setup({ document });
  const opener = screen.getByRole("button", {
    name: "Run history: Review",
  });
  await user.click(opener);
  assert.equal(screen.queryByRole("textbox"), null);
  assert.equal(screen.queryByRole("button", { name: "Confirm" }), null);
  const changed = scheduleSnapshot({
    epoch: "2",
    input: { kind: "text", text: "Updated instructions", redacted: false },
    occurrences: [finishedOccurrence()],
  });
  view.rerender(scheduledElement(changed, overrides));
  assert.equal(
    within(
      screen.getByRole("dialog", { name: "Run history: Review" }),
    ).queryByText("Updated instructions"),
    null,
  );
  assert.match(
    document.querySelector(".scheduled-history").textContent,
    /Completed/,
  );
  assert.equal(screen.queryByText(/schedule has changed/), null);
  assert.equal(
    screen.queryByRole("button", { name: "Edit", exact: true }),
    null,
  );
  await user.keyboard("{Escape}");
  await waitFor(() => assert.ok(screen.queryByRole("dialog") === null));
  await waitFor(() => assert.ok(document.activeElement === opener));
  const edit = screen.getByRole("button", { name: "Edit", exact: true });
  await user.click(edit);
  assert.ok(screen.getByRole("dialog", { name: "Editing schedule" }));
  assert.equal(
    screen.getByLabelText("Instruction").value,
    "Updated instructions",
  );
  fireEvent.change(screen.getByLabelText("Name"), {
    target: { value: "New name" },
  });
  await user.click(screen.getByRole("button", { name: "Confirm" }));
  await waitFor(() => assert.ok(updated));
  assert.deepEqual(updated.slice(0, 2), ["8", "2"]);
  assert.equal(updated[2].title, "New name");
  await waitFor(() => assert.ok(document.activeElement === edit));
});

test("new calendar choices submit their selected days and use one shared time picker", async (ctx) => {
  ctx.mock.method(Date, "now", () => new Date("2032-01-31T12:00").getTime());
  for (const [frequency, days] of [
    ["daily", undefined],
    ["weekly", [6]],
    ["monthly", [31]],
  ]) {
    const snapshot = scheduleSnapshot();
    snapshot.scheduledTasks = [];
    let created;
    renderDom(
      scheduledElement(snapshot, {
        onCreate: async (input) => {
          created = input;
        },
      }),
    );
    const user = userEvent.setup({ document });
    await user.click(screen.getByRole("button", { name: "New" }));
    fireEvent.change(screen.getByLabelText("Name"), {
      target: { value: "Calendar" },
    });
    fireEvent.change(screen.getByLabelText("Instruction"), {
      target: { value: "Inspect" },
    });
    await chooseFrequency(
      user,
      frequency[0].toUpperCase() + frequency.slice(1),
    );
    assert.equal(screen.queryByLabelText("Starts"), null);
    await chooseTime(user, "09:30");
    await user.click(screen.getByRole("button", { name: "Confirm" }));
    await waitFor(() => assert.ok(created));
    assert.deepEqual(created.recurrence, {
      kind: "calendar",
      frequency,
      timezone: Intl.DateTimeFormat().resolvedOptions().timeZone,
      localTime: "09:30",
      ...(days ? { days } : {}),
    });
    cleanup();
  }
});

test("calendar edits preserve the stored recurrence", async () => {
  const recurrence = {
    kind: "calendar",
    frequency: "monthly",
    days: [1, 15, 31],
    timezone: "America/New_York",
    startAtUnixSeconds: "1793514637",
  };
  let saved;
  renderDom(
    scheduledElement(
      scheduleSnapshot({ recurrence: { ...recurrence, localTime: "03:30" } }),
      {
        onUpdate: async (_id, _epoch, input) => {
          saved = input;
        },
      },
    ),
  );
  fireEvent.click(screen.getByRole("button", { name: "Edit", exact: true }));
  fireEvent.change(screen.getByLabelText("Name"), {
    target: { value: "Renamed" },
  });
  fireEvent.click(screen.getByRole("button", { name: "Confirm" }));
  await waitFor(() => assert.ok(saved));
  assert.deepEqual(saved.recurrence, recurrence);
  assert.equal(saved.modelSelection, null);
});

test("legacy fixed intervals stay editable without being reinterpreted as calendar rules", async () => {
  const snapshot = scheduleSnapshot();
  let saved;
  renderDom(
    scheduledElement(snapshot, {
      onUpdate: async (_id, _epoch, input) => {
        saved = input;
      },
    }),
  );
  fireEvent.click(screen.getByRole("button", { name: "Edit", exact: true }));
  assert.match(
    screen.getByRole("button", { name: "Repeat", exact: true }).textContent,
    /Fixed interval/,
  );
  assert.equal(
    screen.queryByRole("group", { name: "Date", exact: true }),
    null,
  );
  fireEvent.click(screen.getByRole("button", { name: "Confirm" }));
  await waitFor(() => assert.ok(saved));
  assert.deepEqual(saved.recurrence, snapshot.scheduledTasks[0].recurrence);
});

test("new one-time schedules default across midnight and save the selected date", async (ctx) => {
  let now = new Date("2032-01-31T23:30").getTime();
  ctx.mock.method(Date, "now", () => now);
  const snapshot = scheduleSnapshot();
  snapshot.scheduledTasks = [];
  let created;
  renderDom(
    scheduledElement(snapshot, {
      onCreate: async (input) => {
        created = input;
      },
    }),
  );
  fireEvent.click(screen.getByRole("button", { name: "New" }));
  fireEvent.change(screen.getByLabelText("Name"), {
    target: { value: "Reminder" },
  });
  fireEvent.change(screen.getByLabelText("Instruction"), {
    target: { value: "Summarize work" },
  });
  assert.equal(timeControl().textContent, "02/01/2032 00:30");
  const user = userEvent.setup({ document });
  const popup = await openTimePicker(user);
  await selectDate(user, popup, "2032-02-12");
  await chooseTime(user, "10:15", popup);
  now = new Date("2032-02-02T12:00").getTime();
  fireEvent.click(screen.getByRole("button", { name: "Confirm" }));
  await waitFor(() => assert.ok(created));
  assert.deepEqual(created.recurrence, {
    kind: "once",
    atUnixSeconds: String(Date.parse("2032-02-12T10:15") / 1000),
  });
});

test("one-time edits preserve the other field and keep an untouched instant", async (ctx) => {
  ctx.mock.method(Date, "now", () => Date.parse("2032-11-28T12:00"));
  const original = "2032-12-10T09:00:17";
  for (const [newDate, newTime, expected] of [
    [null, null, original],
    ["2032-12-12", null, "2032-12-12T09:00"],
    [null, "10:00", "2032-12-10T10:00"],
    ["2032-12-12", "10:00", "2032-12-12T10:00"],
  ]) {
    let saved;
    renderDom(
      scheduledElement(
        scheduleSnapshot({
          recurrence: {
            kind: "once",
            atUnixSeconds: String(Date.parse(original) / 1000),
          },
        }),
        {
          onUpdate: async (_id, _epoch, input) => {
            saved = input;
          },
        },
      ),
    );
    fireEvent.click(screen.getByRole("button", { name: "Edit", exact: true }));
    assert.equal(timeControl().textContent, "12/10/2032 09:00");
    fireEvent.change(screen.getByLabelText("Name"), {
      target: { value: "Review changes" },
    });
    const user = userEvent.setup({ document });
    if (newDate !== null) await chooseDate(user, newDate);
    if (newTime !== null) {
      await chooseTime(user, newTime);
    }
    fireEvent.click(screen.getByRole("button", { name: "Confirm" }));
    await waitFor(() => assert.ok(saved));
    assert.deepEqual(saved.recurrence, {
      kind: "once",
      atUnixSeconds: String(Date.parse(expected) / 1000),
    });
    cleanup();
  }
});

test("absolute schedule inputs reject impossible local dates and times", () => {
  assert.equal(calendarInstant("2032-02-30T09:00", "Asia/Shanghai"), null);
  assert.equal(calendarInstant("2032-03-14T02:30", "America/New_York"), null);
  assert.equal(
    calendarInstant("2032-02-29T09:00", "Asia/Shanghai"),
    Date.parse("2032-02-29T01:00Z") / 1000,
  );
});

test("changing an existing calendar rule to once gives its clock a visible date", async (ctx) => {
  ctx.mock.method(Date, "now", () => Date.parse("2032-01-31T23:30"));
  let saved;
  renderDom(
    scheduledElement(
      scheduleSnapshot({
        recurrence: {
          kind: "calendar",
          startAtUnixSeconds: String(Date.parse("2031-12-09T13:00Z") / 1000),
          localTime: "08:00",
          timezone: "America/New_York",
          frequency: "daily",
        },
      }),
      {
        onUpdate: async (_id, _epoch, input) => {
          saved = input;
        },
      },
    ),
  );
  fireEvent.click(screen.getByRole("button", { name: "Edit", exact: true }));
  const user = userEvent.setup({ document });
  await chooseFrequency(user, "Once");
  assert.equal(timeControl().textContent, "02/01/2032 08:00");
  fireEvent.click(screen.getByRole("button", { name: "Confirm" }));
  await waitFor(() => assert.ok(saved));
  assert.deepEqual(saved.recurrence, {
    kind: "once",
    atUnixSeconds: String(Date.parse("2032-02-01T08:00") / 1000),
  });
});

test("the date calendar supports keyboard navigation, selection and focus return", async (ctx) => {
  ctx.mock.method(Date, "now", () => Date.parse("2032-01-31T12:00"));
  const snapshot = scheduleSnapshot();
  snapshot.scheduledTasks = [];
  renderDom(scheduledElement(snapshot));
  const user = userEvent.setup({ document });
  await user.click(screen.getByRole("button", { name: "New" }));
  const trigger = within(timeControl()).getByRole("button");
  trigger.focus();
  await user.keyboard("{Enter}");
  const january = await screen.findByRole("grid", { name: "January 2032" });
  const january31 = within(january).getByRole("button", {
    name: calendarDayLabel("2032-01-31"),
  });
  await waitFor(() => assert.equal(document.activeElement, january31));
  assert.equal(january31.closest("td").getAttribute("aria-selected"), "true");
  assert.equal(
    within(january)
      .getByRole("button", { name: calendarDayLabel("2032-01-30") })
      .getAttribute("aria-disabled"),
    "true",
  );
  await user.keyboard("{PageDown}");
  const february = await screen.findByRole("grid", { name: "February 2032" });
  const february29 = within(february).getByRole("button", {
    name: calendarDayLabel("2032-02-29"),
  });
  assert.equal(document.activeElement, february29);
  await user.keyboard("{Escape}");
  await waitFor(() => assert.equal(document.activeElement, trigger));
  assert.equal(timeControl().textContent, "01/31/2032 13:00");
  await user.keyboard("{Enter}");
  const reopened = await screen.findByRole("grid", { name: "January 2032" });
  await waitFor(() =>
    assert.equal(
      document.activeElement,
      within(reopened).getByRole("button", {
        name: calendarDayLabel("2032-01-31"),
      }),
    ),
  );
  await user.keyboard("{PageDown}{ArrowRight}{Enter}");
  assert.equal(timeControl().textContent, "03/01/2032 13:00");
  assert.ok(screen.getByRole("grid", { name: "March 2032" }));
  await user.keyboard("{Escape}");
  await waitFor(() => assert.equal(document.activeElement, trigger));
  assert.ok(screen.getByRole("dialog", { name: "New schedule" }));
});

test("the wide one-time panel shows the calendar and both clock columns", async () => {
  const snapshot = scheduleSnapshot();
  snapshot.scheduledTasks = [];
  renderDom(scheduledElement(snapshot));
  const user = userEvent.setup({ document: dom.window.document });
  await user.click(screen.getByRole("button", { name: "New" }));
  const picker = screen.getByRole("group", { name: "Time" });
  const trigger = within(picker).getByRole("button");
  assert.match(trigger.textContent, /\d{2}\/\d{2}\/\d{4} \d{2}:\d{2}$/);
  assert.equal(within(picker).queryByRole("combobox"), null);
  await user.click(trigger);
  const panel = await screen.findByRole("dialog", { name: "Time" });
  assert.ok(within(panel).getByRole("grid"));
  assert.equal(within(panel).queryByRole("tablist"), null);
  const hours = within(panel).getByRole("radiogroup", { name: "Hours" });
  const minutes = within(panel).getByRole("radiogroup", { name: "Minutes" });
  assert.equal(within(hours).getAllByRole("radio").length, 24);
  assert.equal(within(minutes).getAllByRole("radio").length, 60);
  const selectedHour = within(hours).getByRole("radio", { checked: true });
  const nextHour = String((Number(selectedHour.textContent) + 1) % 24).padStart(
    2,
    "0",
  );
  await user.click(selectedHour);
  await user.keyboard("{ArrowDown}");
  assert.ok(
    within(hours).getByRole("radio", { name: nextHour, checked: true }),
  );
  const selectedMinute = within(minutes).getByRole("radio", { checked: true });
  const nextMinute = String(
    (Number(selectedMinute.textContent) + 1) % 60,
  ).padStart(2, "0");
  await user.click(selectedMinute);
  await user.keyboard("{ArrowDown}");
  assert.ok(
    within(minutes).getByRole("radio", { name: nextMinute, checked: true }),
  );
  assert.match(trigger.textContent, new RegExp(`${nextHour}:${nextMinute}`));
  await user.keyboard("{Escape}");
  await waitFor(() =>
    assert.ok(screen.queryByRole("dialog", { name: "Time" }) === null),
  );
  assert.ok(screen.getByRole("dialog", { name: "New schedule" }));
  await waitFor(() => assert.ok(document.activeElement === trigger));
  assert.equal(within(picker).queryByRole("textbox"), null);
});

test("the narrow one-time panel switches between date and time tabs", async (ctx) => {
  const previousWidth = window.innerWidth;
  window.innerWidth = 390;
  ctx.after(() => {
    window.innerWidth = previousWidth;
  });
  ctx.mock.method(Date, "now", () => Date.parse("2032-01-31T12:00"));
  const snapshot = scheduleSnapshot();
  snapshot.scheduledTasks = [];
  renderDom(scheduledElement(snapshot));
  const user = userEvent.setup({ document });
  await user.click(screen.getByRole("button", { name: "New" }));
  const popup = await openTimePicker(user);
  const dateTab = within(popup).getByRole("tab", {
    name: "Date",
    selected: true,
  });
  await waitFor(() => assert.equal(document.activeElement, dateTab));
  assert.ok(within(popup).getByRole("grid"));
  assert.equal(
    within(popup).queryByRole("radiogroup", { name: "Hours" }),
    null,
  );
  await selectDate(user, popup, "2032-02-02");
  dateTab.focus();
  await user.keyboard("{ArrowRight}");
  await within(popup).findByRole("tab", { name: "Time", selected: true });
  assert.equal(within(popup).queryByRole("grid"), null);
  await chooseTime(user, "15:30", popup);
  assert.equal(timeControl().textContent, "02/02/2032 15:30");
  await waitFor(() => {
    assert.equal(
      document.activeElement,
      within(timeControl()).getByRole("button"),
    );
  });
});

test("weekly and monthly submenus default to today, enforce one selection, and submit sorted sets", async (ctx) => {
  ctx.mock.method(Date, "now", () => new Date("2032-01-31T12:00").getTime());
  for (const [label, defaultLabel, extraLabels, expectedDays] of [
    ["Weekly", "Sat", ["Wed", "Mon"], [1, 3]],
    ["Monthly", "31", ["15", "1"], [1, 15]],
  ]) {
    const snapshot = scheduleSnapshot();
    snapshot.scheduledTasks = [];
    let saved;
    renderDom(
      scheduledElement(snapshot, {
        onCreate: async (input) => {
          saved = input;
        },
      }),
    );
    const user = userEvent.setup({ document });
    await user.click(screen.getByRole("button", { name: "New" }));
    fireEvent.change(screen.getByLabelText("Name"), {
      target: { value: "Multiple days" },
    });
    fireEvent.change(screen.getByLabelText("Instruction"), {
      target: { value: "Inspect" },
    });
    await user.click(
      screen.getByRole("button", { name: "Repeat", exact: true }),
    );
    assert.equal(
      screen.queryByRole("menuitem", { name: "Yearly", exact: true }),
      null,
    );
    await user.click(
      await screen.findByRole("menuitem", { name: label, exact: true }),
    );
    const initial = await screen.findByRole("menuitemcheckbox", {
      name: defaultLabel,
      exact: true,
    });
    assert.equal(initial.getAttribute("aria-checked"), "true");
    assert.equal(initial.getAttribute("aria-disabled"), "true");
    await user.click(initial);
    assert.equal(initial.getAttribute("aria-checked"), "true");
    for (const name of extraLabels)
      await user.click(
        screen.getByRole("menuitemcheckbox", { name, exact: true }),
      );
    assert.equal(initial.getAttribute("aria-disabled"), null);
    await user.click(initial);
    for (let i = 0; i < 3 && screen.queryAllByRole("menu").length; i++)
      await user.keyboard("{Escape}");
    assert.match(
      screen.getByRole("button", { name: "Repeat", exact: true }).textContent,
      label === "Weekly" ? /Weekly Mon, Wed/ : /Monthly 1, 15/,
    );
    await chooseTime(user, "09:30");
    await user.click(screen.getByRole("button", { name: "Confirm" }));
    await waitFor(() => assert.ok(saved));
    assert.deepEqual(saved.recurrence.days, expectedDays);
    assert.equal(saved.recurrence.localTime, "09:30");
    cleanup();
  }
});

test("editing day selections and time preserves untouched rules and refills all choices", async (ctx) => {
  ctx.mock.method(Date, "now", () => new Date("2032-01-31T12:00").getTime());
  for (const [frequency, days] of [
    ["daily", undefined],
    ["weekly", [1, 3]],
    ["monthly", [1, 15, 31]],
  ]) {
    const recurrence = {
      kind: "calendar",
      frequency,
      timezone: Intl.DateTimeFormat().resolvedOptions().timeZone,
      startAtUnixSeconds: String(
        new Date("2032-01-01T08:30:37").getTime() / 1000,
      ),
      ...(days ? { days } : {}),
    };
    let saved;
    renderDom(
      scheduledElement(
        scheduleSnapshot({ recurrence: { ...recurrence, localTime: "08:30" } }),
        {
          onUpdate: async (_id, _epoch, input) => {
            saved = input;
          },
        },
      ),
    );
    const user = userEvent.setup({ document });
    await user.click(screen.getByRole("button", { name: "Edit", exact: true }));
    assert.equal(screen.queryByLabelText("Starts"), null);
    assert.ok(screen.getByRole("group", { name: "Time" }));
    if (days) {
      await user.click(
        screen.getByRole("button", { name: "Repeat", exact: true }),
      );
      await user.click(
        await screen.findByRole("menuitem", {
          name: frequency[0].toUpperCase() + frequency.slice(1),
          exact: true,
        }),
      );
      const choices = await screen.findAllByRole("menuitemcheckbox");
      assert.equal(
        choices.filter((item) => item.getAttribute("aria-checked") === "true")
          .length,
        days.length,
      );
      for (let i = 0; i < 3 && screen.queryAllByRole("menu").length; i++)
        await user.keyboard("{Escape}");
    }
    fireEvent.change(screen.getByLabelText("Name"), {
      target: { value: "Renamed" },
    });
    await user.click(screen.getByRole("button", { name: "Confirm" }));
    await waitFor(() => assert.ok(saved));
    assert.deepEqual(saved.recurrence, recurrence);
    await user.click(screen.getByRole("button", { name: "Edit", exact: true }));
    await chooseTime(user, "09:45");
    await user.click(screen.getByRole("button", { name: "Confirm" }));
    await waitFor(() =>
      assert.deepEqual(saved.recurrence, {
        kind: "calendar",
        frequency,
        localTime: "09:45",
        timezone: recurrence.timezone,
        ...(days ? { days } : {}),
      }),
    );
    cleanup();
  }
});

test("Chinese recurrence summaries use the agreed weekday and month-day text", async () => {
  const { ScheduleRecurrencePicker } = await vite.ssrLoadModule(
    "/src/features/scheduled-tasks/ScheduleRecurrencePicker.tsx",
  );
  for (const [value, expected] of [
    ["weekly", "每周 周一、周三"],
    ["monthly", "每月 1日、15日"],
  ]) {
    const markup = renderToStaticMarkup(
      createElement(
        I18nContext.Provider,
        {
          value: {
            locale: "zh-CN",
            setLocale() {},
            t: (id, values) => translate("zh-CN", id, values),
          },
        },
        createElement(ScheduleRecurrencePicker, {
          value,
          weekdays: [1, 3],
          monthDays: [1, 15],
          onKindChange() {},
          onDaysChange() {},
        }),
      ),
    );
    assert.ok(markup.includes(expected));
  }
});

test("editing a saved weekly rule keeps its local clock and selected weekdays", async (ctx) => {
  ctx.mock.method(Date, "now", () => Date.parse("2032-01-31T12:00:00Z"));
  let saved;
  const recurrence = {
    kind: "calendar",
    frequency: "weekly",
    timezone: "America/New_York",
    days: [1, 3],
    startAtUnixSeconds: String(Date.parse("2032-01-01T08:30:37-05:00") / 1000),
    localTime: "08:30",
  };
  renderDom(
    scheduledElement(scheduleSnapshot({ recurrence }), {
      onUpdate: async (_id, _epoch, input) => {
        saved = input;
      },
    }),
  );
  const user = userEvent.setup({ document });
  await user.click(screen.getByRole("button", { name: "Edit", exact: true }));
  assert.match(
    within(screen.getByRole("group", { name: "Time" })).getByRole("button")
      .textContent,
    /08:30/,
  );
  await chooseTime(user, "09:45");
  await user.click(screen.getByRole("button", { name: "Confirm" }));
  await waitFor(() => assert.ok(saved));
  assert.deepEqual(saved.recurrence, {
    kind: "calendar",
    frequency: "weekly",
    timezone: recurrence.timezone,
    days: recurrence.days,
    localTime: "09:45",
  });
});
