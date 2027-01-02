import { initialAppState, appReducer } from "../frontend/src/stores/store.ts";
import {
  decodeProductStateFixture,
  decodeRunToolsFixture,
} from "./test-support/decode-product-state-fixture.mjs";
import { productStateFixture } from "./test-support/product-view-fixture.mjs";
import {
  processToolsFixture,
  runToolsCacheFor,
  runToolsLoaderFor,
  withToolSummaries,
  withToolSummary,
} from "./test-support/run-tools-fixture.mjs";
import { processGroupRefreshMs } from "../frontend/src/features/tasks/run-tools.ts";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { readFileSync } from "node:fs";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement, useState } from "react";
import { flushSync } from "react-dom";
import { renderToStaticMarkup } from "react-dom/server";
import { createServer } from "vite";
import { holdSyncFailures } from "./test-support/sync-failures.mjs";

import { shouldDismissSidePanelForEscape } from "../frontend/src/app/side-panel-interaction.ts";
import { sidePanelFocusReturnTarget } from "../frontend/src/features/task-panel/focus-return.ts";
import {
  closeTaskPanelTab,
  createTaskPanelWorkspaceTab,
  createTaskPanelReviewTab,
  emptyTaskPanelSession,
  emptyTaskPanelTarget,
  openTaskPanelTab,
  reconcileTaskPanelSession,
  selectTaskPanelTab,
} from "../frontend/src/features/task-panel/task-panel-state.ts";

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
  HTMLButtonElement: dom.window.HTMLButtonElement,
  MutationObserver: dom.window.MutationObserver,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  PointerEvent: dom.window.PointerEvent,
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});
if (!HTMLElement.prototype.scrollIntoView)
  HTMLElement.prototype.scrollIntoView = () => undefined;
if (!HTMLElement.prototype.scrollTo)
  HTMLElement.prototype.scrollTo = () => undefined;
globalThis.CSS ??= { escape: (value) => value.replace(/["\\]/g, "\\$&") };

const { act, cleanup, fireEvent, render, screen, waitFor, within } =
  await import("./renderer-testing-library.mjs");
const { default: userEvent } = await import("@testing-library/user-event");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const syncTiming = await holdSyncFailures(vite);
const { SkillRequests } = await vite.ssrLoadModule(
  "/src/services/requests/skills.ts",
);
const { WorkspaceRequests } = await vite.ssrLoadModule(
  "/src/services/requests/workspaces.ts",
);
const { FileRequests } = await vite.ssrLoadModule(
  "/src/services/requests/files.ts",
);
const { MediaRequests } = await vite.ssrLoadModule(
  "/src/services/requests/media.ts",
);

/**
 * A picture in place shows the Host's reduced image of the file. These
 * fixtures answer it with the image a preview of the same file gives.
 */
function reducedFrom(preview) {
  if (preview.state === "ready" && preview.image)
    return {
      state: "ready",
      image: preview.image,
      source: null,
      release: preview.release ?? (() => {}),
    };
  if (preview.reason === "capacity") return { state: "capacity" };
  if (preview.state === "ready") return { state: "unsupported" };
  return preview.reason
    ? { state: preview.state, reason: preview.reason }
    : { state: preview.state };
}
const thumbnailFrom =
  (load) =>
  async (...request) =>
    reducedFrom(await load(...request));
const fileKinds = new Set(["reference", "output", "workspace"]);
const { TaskRequests } = await vite.ssrLoadModule(
  "/src/services/requests/tasks.ts",
);
const { ToolDetailView } = await vite.ssrLoadModule(
  "/src/features/tasks/ToolDetailView.tsx",
);
const { TaskInformation } = await vite.ssrLoadModule(
  "/src/features/tasks/TaskInformation.tsx",
);
const { NewTaskApprovalModeMenu } = await vite.ssrLoadModule(
  "/src/features/approvals/ApprovalModeMenu.tsx",
);
const { useTaskPanelTarget } = await vite.ssrLoadModule(
  "/src/features/task-panel/useTaskPanelTarget.ts",
);
const { useFilePreviewTabs } = await vite.ssrLoadModule(
  "/src/features/task-panel/useFilePreviewTabs.ts",
);
const { TaskContent, createTaskReadingMemory } = await vite.ssrLoadModule(
  "/src/features/tasks/TaskContent.tsx",
);
const { ReplyImage } = await vite.ssrLoadModule(
  "/src/features/tasks/ReplyImage.tsx",
);
const { ReplyVideo, ReplyVideoGroup } = await vite.ssrLoadModule(
  "/src/features/tasks/ReplyVideo.tsx",
);
const { RunOutputs } = await vite.ssrLoadModule(
  "/src/features/tasks/RunOutputs.tsx",
);
const { RunFiles } = await vite.ssrLoadModule(
  "/src/features/tasks/RunFiles.tsx",
);
const { FileMenuProvider } = await vite.ssrLoadModule(
  "/src/components/FileMenu.tsx",
);
const { FilePreviewRefreshAction, FilePreviewView } = await vite.ssrLoadModule(
  "/src/features/task-panel/FilePreviewView.tsx",
);
const {
  HighlightedSource,
  countSourceLines,
  isWithinHighlightBudget,
  resolvePreviewLanguage,
  validateHighlightTree,
} = await vite.ssrLoadModule("/src/features/task-panel/HighlightedSource.tsx");
const { TaskPanel, taskPanelTabLabels } = await vite.ssrLoadModule(
  "/src/features/task-panel/TaskPanel.tsx",
);
const { WorkspaceFileTree, useWorkspaceFileTree } = await vite.ssrLoadModule(
  "/src/features/task-panel/WorkspaceFileTree.tsx",
);
const {
  RunProcess: ProcessGroup,
  RunStage,
  RunElapsed,
} = await vite.ssrLoadModule("/src/features/tasks/RunProcess.tsx");
const { liveTarget } = await vite.ssrLoadModule(
  "/src/features/tasks/live-line.ts",
);
const { useConnectorNames } = await vite.ssrLoadModule(
  "/src/components/connector-tool-name.ts",
);
const { deriveRunPresentation } = await vite.ssrLoadModule(
  "/src/features/tasks/run-presentation.ts",
);
const { ApprovalPanel } = await vite.ssrLoadModule(
  "/src/features/approvals/ApprovalPanel.tsx",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");

// Complete asynchronous setup before registering tests so root cleanup cannot
// dispose Vite/JSDOM while later tests are still being registered.
const appSnapshotFixture = JSON.parse(
  await readFile(
    "frontend/src/contracts/__fixtures__/app-snapshot.fixture",
    "utf8",
  ),
);
const taskInformationModels = appSnapshotFixture.models;

test.beforeEach(() => {
  window.localStorage.clear();
  window.sessionStorage.clear();
});
test.afterEach(() => cleanup());
test.after(async () => {
  await vite.close();
  dom.window.close();
});

function terminal(
  outcome = "completed",
  cause = null,
  diagnosticDisposition = "absent",
) {
  return {
    outcome,
    cause,
    diagnosticDisposition,
    recordingIncomplete: false,
    environmentFault: null,
    modelError: null,
    feedback: { guidance: "none", reason: null },
    executionLoss: null,
  };
}

function run(overrides = {}) {
  return {
    id: "9",
    conversationCoverage: "included",
    editAdmitted: false,
    recovery: null,
    forgotten: false,
    contextCompacted: false,
    phase: "completed",
    execution: {
      generation: "7",
      protocol: "anthropic_messages",
      model: "fixture-model",
    },
    input: {
      kind: "text",
      text: "Inspect the release",
      redacted: false,
    },
    output: {
      commentary: [],
      response: "Release is ready",
      responseKind: "final",
      provisional: "",
      redacted: false,
      provisionalRedacted: false,
    },
    activity: null,
    submittedAtUnixMs: null,
    finishedAtUnixMs: null,
    instructions: null,
    memory: null,
    elapsedMs: "12000",
    terminal: terminal(),
    usage: { input: "12", output: "5", cacheRead: "0", cacheCreation: "0" },
    additionalInputs: [],
    tools: [],
    outputs: [],
    ...overrides,
  };
}

/** RunProcess props for a fixture Run whose records are already read. */
function runProcessProps(value) {
  const shaped = withToolSummary(value);
  return {
    segment: shaped.process.segments[0],
    presentation: deriveRunPresentation(shaped),
    connectorNames: new Map(),
    toolSource: {
      taskId: "1",
      runId: value.id,
      revision: shaped.process.revision,
      cache: runToolsCacheFor({ id: "1", runs: [value] }),
    },
  };
}

/** The button over the line of the nth group on screen, which opens it. */
function groupToggle(index = 0) {
  return document
    .querySelectorAll(".run-process-group")
    [index]?.querySelector(":scope > .run-line > .run-line-toggle");
}

/** The words of what the Run does now, wherever the turn puts them. */
function liveLine() {
  return [...document.querySelectorAll(".run-line-text[data-live]")]
    .filter((text) => !text.closest(".run-step"))
    .map((text) => text.textContent)
    .join(" / ");
}

/** A Run's one group, and the line of what it does now where the turn puts
 * it: in that group, or by itself while there is none. */
function RunProcess(props) {
  const {
    segment,
    presentation,
    elapsedMs,
    snapshotReceivedAt,
    synchronized = true,
    requestingStop = false,
    reviewingPermission = false,
    ...group
  } = props;
  const live = liveTarget({
    presentation,
    synchronized,
    requestingStop,
    reviewingPermission,
    segments: segment ? [segment] : [],
    current: segment ?? null,
  });
  return createElement(
    "div",
    null,
    presentation.active &&
      elapsedMs != null &&
      snapshotReceivedAt != null &&
      createElement(RunElapsed, {
        elapsedMs,
        receivedAt: snapshotReceivedAt,
        synchronized,
      }),
    segment
      ? createElement(ProcessGroup, {
          expandedToolIds: new Set(),
          onToolExpandedChange() {},
          onExpandedChange() {},
          approvals: new Map(),
          ...group,
          segment,
          live,
          active: presentation.active,
          stopped: !presentation.active,
        })
      : live &&
          createElement(RunStage, {
            target: live,
            connectorNames: props.connectorNames,
          }),
  );
}

function technicalTool(overrides = {}) {
  return {
    id: "tool-1",
    order: "1",
    name: "Read",
    bash: null,
    presentation: null,
    errorDetail: null,
    mcpToolName: null,
    connectorNamespace: null,
    approvalRequestId: null,
    input: "",
    progress: "",
    content: "",
    state: "completed",
    isError: false,
    elapsedMs: "12",
    inputTruncated: false,
    progressTruncated: false,
    contentTruncated: false,
    redacted: false,
    fileRefs: [],
    ...overrides,
  };
}

test("Bash detail shows semantic evidence without duplicate protocol data or copy actions", () => {
  const tool = technicalTool({
    name: "Bash",
    input: '{"command":"pwd"}',
    content: "raw envelope",
    bash: {
      command: "pwd",
      description: "Inspect workspace",
      result: {
        exitCode: 0,
        stdout: "",
        stderr: "partial warning",
        stdoutIncomplete: false,
        stderrIncomplete: true,
      },
    },
  });
  const view = render(
    localizedView(createElement(ToolDetailView, { tool, name: tool.name })),
  );
  assert.ok(screen.getByText("pwd"));
  assert.ok(screen.getByText("Command completed · exit code 0"));
  assert.ok(screen.getByText("partial warning"));
  assert.equal(screen.queryByText("No standard output captured."), null);
  assert.equal(screen.queryByText("raw envelope"), null);
  assert.equal(view.container.querySelector("details"), null);
  assert.equal(screen.queryByRole("button", { name: "Copy code" }), null);
  assert.equal(
    view.container.querySelectorAll(".tool-evidence-surface").length,
    2,
  );
});

test("partially parsed Bash detail discloses only unparsed evidence", () => {
  const tool = technicalTool({
    name: "Bash",
    input: '{"command":"pwd"}',
    content: "raw envelope",
    bash: {
      command: "pwd",
      description: "Inspect workspace",
      result: null,
    },
  });
  const view = render(
    localizedView(createElement(ToolDetailView, { tool, name: tool.name })),
  );
  assert.ok(screen.getByText("pwd"));
  assert.ok(screen.getByText("Some Bash data could not be interpreted."));
  assert.equal(view.container.querySelector("details").open, false);
  assert.ok(
    view.container
      .querySelector("details")
      .textContent.includes("raw envelope"),
  );
  assert.equal(
    view.container.querySelector("details").textContent.includes("command"),
    false,
  );
});

test("unparsed Bash detail presents safe original evidence directly", () => {
  const tool = technicalTool({
    name: "Bash",
    input: '{"command":"pwd"}',
    content: "raw envelope",
    bash: { command: null, description: null, result: null },
  });
  const view = render(
    localizedView(createElement(ToolDetailView, { tool, name: tool.name })),
  );
  assert.ok(screen.getByText(/^This Bash call could not be interpreted\./));
  assert.ok(screen.getByText('{"command":"pwd"}'));
  assert.ok(screen.getByText("raw envelope"));
  assert.equal(view.container.querySelector("details"), null);
  assert.equal(screen.queryByRole("button", { name: "Copy code" }), null);
});

test("generic Tool detail uses selectable evidence without copy actions", () => {
  const tool = technicalTool({
    input: '{"file_path":"README.md"}',
    content: "raw result",
  });
  const view = render(
    localizedView(createElement(ToolDetailView, { tool, name: tool.name })),
  );
  assert.equal(view.container.querySelectorAll("button").length, 0);
  assert.equal(
    view.container.querySelectorAll(".tool-evidence-surface").length,
    2,
  );
  assert.ok(screen.getByText('{"file_path":"README.md"}'));
  assert.ok(screen.getByText("raw result"));
});

test("terminal Bash detail reports an unparsed empty result", () => {
  const tool = technicalTool({
    name: "Bash",
    input: '{"command":"pwd"}',
    content: "",
    bash: {
      command: "pwd",
      description: "Inspect workspace",
      result: null,
    },
  });
  const view = render(
    localizedView(createElement(ToolDetailView, { tool, name: tool.name })),
  );
  assert.ok(screen.getByText("Some Bash data could not be interpreted."));
  assert.equal(view.container.querySelector("details"), null);
});

test("Bash detail updates when readable projection becomes unavailable", () => {
  const tool = technicalTool({
    name: "Bash",
    input: '{"command":"pwd"}',
    content: "raw envelope",
    bash: {
      command: "pwd",
      description: "Inspect workspace",
      result: {
        exitCode: 0,
        stdout: "",
        stderr: "",
        stdoutIncomplete: false,
        stderrIncomplete: false,
      },
    },
  });
  const view = render(
    localizedView(createElement(ToolDetailView, { tool, name: tool.name })),
  );
  view.rerender(
    localizedView(
      createElement(ToolDetailView, {
        tool: { ...tool, bash: null },
        name: tool.name,
      }),
    ),
  );
  assert.equal(view.container.querySelector("details"), null);
  assert.ok(screen.getByText("raw envelope"));
});

test("a step's words stay on one bounded line", async () => {
  const command = "x".repeat(500);
  const value = run({
    phase: "running",
    activity: { kind: "thinking" },
    terminal: null,
    tools: [
      technicalTool({
        id: "bash-1",
        order: "1",
        name: "Bash",
        state: "failed",
        isError: true,
        progress: "<script>" + "x".repeat(500),
        bash: {
          command: `\n${command}\nsecond`,
          description: null,
          result: null,
        },
      }),
      technicalTool({
        id: "read-1",
        order: "2",
        name: "Read",
        progress: "Reading " + "p".repeat(300),
      }),
      technicalTool({
        id: "write-1",
        order: "3",
        name: "Write",
        fileRefs: [{ id: "file-1", displayPath: "src/report.html" }],
      }),
    ],
  });
  const view = render(
    localizedView(
      createElement(RunProcess, { ...runProcessProps(value), expanded: true }),
    ),
  );
  const words = [
    ...view.container.querySelectorAll(".run-step > .run-line-text"),
  ];
  assert.deepEqual(
    words.map((row) => row.textContent),
    [
      // Its first line of any words, cut.
      `${"x".repeat(160)}…`,
      `Read Reading ${"p".repeat(152)}…`,
      // A file by its name, with its place in the hint.
      "Write report.html",
    ],
  );
  assert.equal(words[2].title, "src/report.html");
  assert.ok(view.container.querySelector("script") === null);

  const stylesheet = await readFile("frontend/src/index.css", "utf8");
  assert.match(
    stylesheet,
    /\.run-line-text\s*\{[^}]*overflow: hidden;[^}]*text-overflow: ellipsis;[^}]*white-space: nowrap;/s,
  );
});

function fileChange(overrides = {}) {
  return {
    id: "change-1",
    order: "1",
    kind: "modified",
    status: "applied",
    displayPath: "src/main.ts",
    fromDisplayPath: null,
    beforeBytes: "1",
    afterBytes: "2",
    diffAvailable: true,
    diffComplete: true,
    redacted: false,
    ...overrides,
  };
}

test("a group's line names the files it changed, and each opens its recorded changes", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const opened = [];
  const value = run({
    tools: [
      technicalTool({
        name: "Edit",
        input: '{"file_path":"/workspace/index.html","old_string":"before"}',
        content: '{"success":true,"gitDiff":"-before\\n+after"}',
        fileRefs: [
          { id: "file-1", title: "index.html", displayPath: "index.html" },
        ],
      }),
      technicalTool({
        id: "tool-2",
        order: "2",
        name: "Write",
        input: '{"file_path":"/workspace/app.js","content":"saved"}',
        content: '{"success":true}',
        fileRefs: [{ id: "file-2", title: "app.js", displayPath: "app.js" }],
      }),
    ],
    fileChanges: {
      observation: "complete",
      changes: [
        fileChange({ displayPath: "index.html" }),
        fileChange({ id: "change-2", order: "2", displayPath: "app.js" }),
      ],
    },
  });
  render(
    runProcessElement(value, {
      onReviewFileChanges: (...args) => opened.push(args),
    }),
  );

  // The group's line names both, unasked, and reads no record for it.
  assert.equal(
    document.querySelector(".run-process-group").textContent,
    "Write app.js · Edit index.html",
  );
  assert.ok(document.querySelector(".run-steps") === null);
  assert.doesNotMatch(
    document.body.textContent,
    /old_string|gitDiff|file_path|success/,
  );
  const editAudit = screen.getByRole("button", {
    name: "Review changes to index.html",
  });
  const writeAudit = screen.getByRole("button", {
    name: "Review changes to app.js",
  });
  await user.click(editAudit);
  await user.click(writeAudit);
  assert.equal(opened.length, 2);
  assert.equal(opened[0][0], "index.html");
  assert.equal(opened[0][1], editAudit);
  assert.equal(opened[1][0], "app.js");
  assert.equal(opened[1][1], writeAudit);

  cleanup();
  render(
    runProcessElement(
      {
        ...value,
        fileChanges: {
          ...value.fileChanges,
          changes: [
            fileChange({ displayPath: "other.html" }),
            fileChange({ id: "change-2", order: "2", displayPath: "app.js" }),
          ],
        },
      },
      { onReviewFileChanges: (...args) => opened.push(args) },
    ),
  );
  // A file with no recorded change is still named, with nothing to open.
  assert.ok(
    screen.queryByRole("button", { name: "Review changes to index.html" }) ===
      null,
  );
  assert.ok(screen.getByText("index.html"));
  assert.ok(screen.getByRole("button", { name: "Review changes to app.js" }));
  assert.doesNotMatch(
    document.body.textContent,
    /old_string|gitDiff|file_path|success/,
  );
});

test("WebSearch keeps its useful summary without exposing provider protocol details", () => {
  const value = run({
    tools: [
      technicalTool({
        name: "WebSearch",
        presentation: {
          kind: "web_search",
          query: "Hangzhou weather forecast",
        },
        progress: "Searching: Hangzhou weather forecast",
        input: '{"query":"Hangzhou weather forecast"}',
        content:
          "**Z.ai Built-in Tool: web_search_prime**\n**Input:** raw provider protocol",
        elapsedMs: "13127",
      }),
    ],
  });
  render(runProcessElement(value));

  assert.ok(screen.getByText("Search the web Hangzhou weather forecast"));
  assert.ok(screen.queryByText("13 seconds") === null);
  assert.ok(document.querySelector(".run-step") === null);
  assert.doesNotMatch(
    document.body.textContent,
    /web_search_prime|raw provider protocol|\{"query"/,
  );
});

test("built-in Tool details present semantic evidence instead of input envelopes", () => {
  const cases = [
    {
      tool: technicalTool({
        name: "Read",
        presentation: {
          kind: "read",
          target: "/workspace/src/main.ts",
          offset: "12",
          limit: "3",
        },
        input: '{"file_path":"/workspace/src/main.ts","offset":12,"limit":3}',
        content: "12\tconst value = true;",
      }),
      visible: ["Start line", "12", "Line limit", "3", "const value"],
      hidden: ["file_path"],
    },
    {
      tool: technicalTool({
        name: "Grep",
        presentation: {
          kind: "grep",
          pattern: "TODO",
          scope: "/workspace/src",
          include: "*.ts",
        },
        input: '{"pattern":"TODO","path":"/workspace/src","glob":"*.ts"}',
        content: "src/main.ts:12:// TODO",
      }),
      visible: ["Scope", "/workspace/src", "File filter", "*.ts", "TODO"],
      hidden: ['{"pattern"'],
    },
    {
      tool: technicalTool({
        name: "WebFetch",
        presentation: {
          kind: "web_fetch",
          url: "https://example.com/docs",
          prompt: "Find the API limits",
          result: {
            url: "https://example.com/docs",
            bytes: "2048",
            content: "API limit: 100 requests",
          },
        },
        input: '{"url":"https://example.com/docs"}',
        content: '{"bytes":2048,"content":"internal wrapper"}',
      }),
      visible: ["Purpose", "Find the API limits", "2,048", "100 requests"],
      hidden: ["internal wrapper"],
    },
    {
      tool: technicalTool({
        name: "BashOutput",
        presentation: {
          kind: "bash_output",
          jobId: "job-1",
          result: {
            status: "exited",
            stdout: "server ready",
            stderr: "",
            stdoutIncomplete: false,
            stderrIncomplete: false,
          },
        },
        input: '{"job_id":"job-1"}',
        content: '{"status":"exited","stdout":"internal wrapper"}',
      }),
      visible: ["Process status", "Exited", "server ready"],
      hidden: ["internal wrapper", "job_id"],
    },
  ];

  for (const { tool, visible, hidden } of cases) {
    const view = render(
      localizedView(createElement(ToolDetailView, { tool, name: tool.name })),
    );
    for (const text of visible)
      assert.equal(view.container.textContent.includes(text), true);
    for (const text of hidden)
      assert.equal(view.container.textContent.includes(text), false);
    cleanup();
  }
});

test("failed summary-only Tools disclose a readable failure reason", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const value = run({
    tools: [
      technicalTool({
        name: "Edit",
        presentation: { kind: "edit", target: "/workspace/index.html" },
        errorDetail: "The original text was not found.",
        input: '{"file_path":"/workspace/index.html","old_string":"before"}',
        content: '{"error":{"detail":"internal wrapper"}}',
        state: "failed",
        isError: true,
      }),
    ],
  });
  render(runProcessElement(value));

  // The Run ended on it: the reason shows without being asked for.
  assert.ok(screen.getByText("Edit index.html: didn't work"));
  assert.ok(screen.getByText("The original text was not found."));
  await user.click(
    screen.getByRole("button", {
      name: "Show or hide details for Edit index.html",
    }),
  );
  assert.ok(screen.getByText("The original text was not found."));
  assert.equal(document.body.textContent.includes("internal wrapper"), false);
  assert.equal(document.body.textContent.includes("old_string"), false);
});

function task(overrides = {}) {
  return {
    approvalMode:
      overrides.permissionProfile === "full_access" ? "full_access" : "manual",
    permissionReviewState: "idle",
    permissionReviewExplanation: null,
    id: "3",
    recentOrder: "1",
    title: "Release review",
    workspaceId: "1",
    binding: {},
    mcpAuthority: { kind: "unavailable", selection: null },
    lifecycle: "open",
    deletionStatus: "idle",
    continuationAvailable: true,
    archived: false,
    activeOperation: null,
    approvalChange: null,
    currentRunId: "0",
    currentRunPhase: null,
    context: { usage: null, pressure: null },
    inputSubmissions: [],
    runs: [],
    compacts: [],
    pendingUi: null,
    uiHistory: [],
    ...overrides,
    runs: (overrides.runs ?? []).map(withToolSummary),
  };
}

/** The tab of a file of the Workspace `task` is in. */
function fileTab(path) {
  return createTaskPanelWorkspaceTab("3", "1", "2", path);
}

function renderTaskContent(value, locale = "en-US", props = {}) {
  return renderToStaticMarkup(
    createElement(
      I18nContext.Provider,
      {
        value: {
          locale,
          setLocale() {},
          t: (id, values) => translate(locale, id, values),
        },
      },
      createElement(TaskContent, {
        task: withToolSummaries(value),
        runToolsCache: runToolsCacheFor(value),
        revision: "1",
        responseDisabled: false,
        fileChangesEnabled: false,
        onReviewFileChanges() {},
        onRespond() {},
        renderPendingUi() {
          return null;
        },
        ...props,
      }),
    ),
  );
}

test("Run process stays silent until a person is needed in both locales", () => {
  const waiting = run({
    phase: "waiting_ui",
    activity: { kind: "waiting_user" },
    terminal: null,
  });
  const value = task({
    approvalMode: "auto_review",
    permissionReviewState: "reviewing",
    currentRunId: waiting.id,
    currentRunPhase: "waiting_ui",
    runs: [waiting],
  });
  for (const [locale, automatic, manual] of [
    ["en-US", "Automatic review", "Waiting for you"],
    ["zh-CN", "自动审核中", "等你确认"],
  ]) {
    const reviewing = renderTaskContent(value, locale);
    assert.ok(!reviewing.includes(automatic));
    assert.ok(!reviewing.includes(manual));
    const fallback = renderTaskContent(
      { ...value, permissionReviewState: "needs_user" },
      locale,
    );
    assert.ok(fallback.includes(manual));
    assert.ok(!fallback.includes(automatic));
    const ordinary = renderTaskContent(
      { ...value, approvalMode: "manual", permissionReviewState: "idle" },
      locale,
    );
    assert.ok(ordinary.includes(manual));
  }
});

test("Task only mounts the permission card for a human decision", () => {
  const waiting = run({
    phase: "waiting_ui",
    activity: { kind: "waiting_user" },
    terminal: null,
  });
  const pendingUi = {
    requestId: "request-card",
    runId: waiting.id,
    order: "1",
    redacted: false,
    kind: "permission",
    toolNamespace: "builtin",
    tool: "Bash",
    toolBinding: "builtin:Bash",
    presentation: null,
    args: "permission-arguments-only-visible-to-human",
    policyGeneration: "1",
    canonicalArgumentsDigest: "digest-card",
    candidate: null,
    availableChoices: ["deny_once", "allow_once"],
    unattendedDeadlineUnixMs: null,
  };
  for (const [approvalMode, permissionReviewState, visible] of [
    ["auto_review", "reviewing", false],
    ["auto_review", "needs_user", true],
    ["manual", "idle", true],
    ["full_access", "idle", true],
  ]) {
    let renderCount = 0;
    render(
      taskContentElement(
        task({
          approvalMode,
          permissionReviewState,
          currentRunId: waiting.id,
          currentRunPhase: "waiting_ui",
          runs: [waiting],
          pendingUi,
        }),
        "1",
        {
          renderPendingUi(props) {
            renderCount++;
            return createElement(ApprovalPanel, {
              ...props,
              responsePhase: "idle",
            });
          },
        },
      ),
    );
    assert.equal(renderCount, visible ? 1 : 0);
    assert.equal(
      document.querySelector(".ai-exchange-intervention") !== null,
      visible,
    );
    assert.equal(
      screen.queryByRole("button", { name: "Allow once" }) !== null,
      visible,
    );
    assert.equal(
      screen.queryByRole("button", { name: "Deny" }) !== null,
      visible,
    );
    assert.equal(document.body.textContent.includes(pendingUi.args), false);
    if (visible) {
      fireEvent.click(
        screen.getByRole("button", { name: "Request information" }),
      );
      assert.ok(document.body.textContent.includes(pendingUi.args));
    }
    assert.equal(screen.queryByText(/Automatic review in progress/), null);
    cleanup();
  }
});

test("an unattended scheduled run's card says when its step is skipped; an attended one says nothing", () => {
  const waiting = run({
    phase: "waiting_ui",
    activity: { kind: "waiting_user" },
    terminal: null,
  });
  const deadline = Date.UTC(2026, 11, 12, 15, 30);
  const pendingUi = {
    requestId: "request-card",
    runId: waiting.id,
    order: "1",
    redacted: false,
    kind: "permission",
    toolNamespace: "builtin",
    tool: "Bash",
    toolBinding: "builtin:Bash",
    presentation: null,
    args: "{}",
    policyGeneration: "1",
    canonicalArgumentsDigest: "digest-card",
    candidate: null,
    availableChoices: ["deny_once", "allow_once"],
    unattendedDeadlineUnixMs: String(deadline),
  };
  for (const [locale, pattern] of [
    [
      "en-US",
      /^This scheduled run is unattended: if nobody answers by .+, this step is skipped and the run continues\.$/,
    ],
    [
      "zh-CN",
      /^这是无人值守的定时任务：.+ 前没人确认，这一步会被跳过，任务继续。$/,
    ],
  ]) {
    for (const unattended of [true, false]) {
      render(
        taskContentElement(
          task({
            approvalMode: "manual",
            currentRunId: waiting.id,
            currentRunPhase: "waiting_ui",
            runs: [waiting],
            pendingUi: {
              ...pendingUi,
              unattendedDeadlineUnixMs: unattended ? String(deadline) : null,
            },
          }),
          "1",
          {
            renderPendingUi(props) {
              return createElement(ApprovalPanel, {
                ...props,
                responsePhase: "idle",
              });
            },
          },
          locale,
        ),
      );
      const notes = screen
        .queryAllByRole("note")
        .map((item) => item.textContent)
        .filter((text) => pattern.test(text));
      assert.equal(notes.length, unattended ? 1 : 0);
      cleanup();
    }
  }
});

test("every step that did not run reads on its own line; the reviewed ones that ran fold into one", () => {
  const waiting = run({ phase: "running", terminal: null });
  const records = [
    {
      state: "allowed_once",
      answeredBy: "reviewer",
      reviewReason: "Approved by reviewer.",
    },
    {
      state: "denied",
      answeredBy: "reviewer",
      reviewReason: "Denied by reviewer.",
    },
    {
      state: "cancelled",
      answeredBy: null,
      review: { outcome: "failed", cause: "timeout", reason: null },
    },
    {
      state: "allowed_once",
      answeredBy: "user",
      review: {
        outcome: "needs_user",
        cause: "reviewer_concern",
        reason: "Confirm this operation.",
      },
    },
    { state: "allowed_always", answeredBy: "user" },
    { state: "denied", answeredBy: "user", permission: { toolName: "Write" } },
    { state: "denied_session", answeredBy: "user", permission: null },
    { state: "cancelled", answeredBy: null },
    // A scheduled run's step nobody answered in time: not the user's denial.
    { state: "unanswered", answeredBy: null, permission: { toolName: "Bash" } },
    { state: "unanswered", answeredBy: null, permission: null },
    // Dropped for a message the user inserted: nobody's denial either.
    {
      state: "skipped_for_input",
      answeredBy: null,
      permission: { toolName: "Bash" },
    },
    { state: "skipped_for_input", answeredBy: null, permission: null },
  ].map((record, index) => ({
    requestId: `request-history-${index}`,
    runId: waiting.id,
    order: String(index + 1),
    kind: "permission",
    review: null,
    reviewReason: null,
    agentRequestId: `agent-request-${index}`,
    permission: { toolName: "Bash" },
    detail: '{"command":"permission-arguments-must-not-be-replayed"}',
    itemCount: 1,
    detailTruncated: false,
    redacted: false,
    ...record,
  }));
  for (const locale of ["en-US", "zh-CN"]) {
    const view = render(
      taskContentElement(
        task({
          approvalMode: "auto_review",
          runs: [waiting],
          uiHistory: records,
        }),
        "1",
        {},
        locale,
      ),
    );
    assert.equal(view.container.querySelector("details.projection-note"), null);
    assert.deepEqual(
      screen.getAllByRole("note").map((item) => item.textContent),
      locale === "zh-CN"
        ? [
            // A record kept before reviews were audited: its reason only.
            "自动审核拒绝了 Bash，本次未执行。理由：Denied by reviewer.",
            "你拒绝了授权，本次 Write 未执行。",
            "你拒绝了授权，本次操作未执行。",
            "没人确认，本次 Bash 已跳过。",
            "没人确认，这一步已跳过。",
            "你插入了新消息，本次 Bash 未执行。",
            "你插入了新消息，这一步未执行。",
          ]
        : [
            "Automatic review denied Bash, so it did not run.Reason: Denied by reviewer.",
            "Write did not run because you denied permission.",
            "The operation did not run because you denied permission.",
            "Nobody answered, so Bash was skipped.",
            "Nobody answered, so this step was skipped.",
            "Bash did not run because you inserted a message.",
            "This step did not run because you inserted a message.",
          ],
    );
    // The reviewer's allow and the person's allow after review ran: one
    // closed line. A person's own allow and cancelled requests read nowhere.
    const handled = screen.getByRole("button", {
      name:
        locale === "zh-CN"
          ? "自动处理了 1 项，你允许了 1 项"
          : "1 handled automatically, you allowed 1",
    });
    assert.equal(handled.getAttribute("aria-expanded"), "false");
    assert.doesNotMatch(
      view.container.textContent,
      /审批记录|approval record|Approved by reviewer\.|Confirm this operation|could not continue|无法继续/i,
    );
    assert.ok(
      !view.container.textContent.includes(
        "permission-arguments-must-not-be-replayed",
      ),
    );
    fireEvent.click(handled);
    const items = within(
      document.getElementById(handled.getAttribute("aria-controls")),
    )
      .getAllByRole("listitem")
      .map((item) => item.textContent);
    assert.deepEqual(
      items,
      locale === "zh-CN"
        ? [
            "Bashpermission-arguments-must-not-be-replayed自动审核允许了这一次理由：Approved by reviewer.",
            "Bashpermission-arguments-must-not-be-replayed你允许了一次审核意见：Confirm this operation.",
          ]
        : [
            "Bashpermission-arguments-must-not-be-replayedAutomatic review allowed it onceReason: Approved by reviewer.",
            "Bashpermission-arguments-must-not-be-replayedYou allowed it onceReview's concern: Confirm this operation.",
          ],
    );
    cleanup();
  }
});

test("a step's review reads as its record keeps it: reason, time, tokens, and a failure that judged nothing", () => {
  const waiting = run({ phase: "running", terminal: null });
  const usage = {
    input: "900",
    output: "250",
    cacheRead: "50",
    cacheCreation: "0",
  };
  const records = [
    {
      state: "denied",
      answeredBy: "reviewer",
      permission: { toolName: "Write" },
      reviewReason: "Writes outside the task.",
      review: {
        outcome: "deny",
        cause: null,
        reason: "Writes outside the task.",
        durationMs: "3200",
        usage,
      },
    },
    {
      state: "denied",
      answeredBy: "user",
      permission: { toolName: "Write" },
      review: {
        outcome: "failed",
        cause: "timeout",
        reason: null,
        durationMs: "30000",
        usage: null,
      },
    },
    {
      state: "denied",
      answeredBy: "policy",
      policyBasis: "hard_limit",
      permission: { toolName: "Write" },
    },
    { state: "denied", answeredBy: "policy", policyBasis: "grant" },
    {
      state: "allowed_once",
      answeredBy: "user",
      review: {
        outcome: "superseded",
        cause: null,
        reason: null,
        durationMs: "1500",
        usage: null,
      },
    },
    {
      state: "allowed_once",
      answeredBy: "policy",
      policyBasis: "user_named_host",
      permission: { toolName: "WebFetch" },
      detail: '{"url":"https://example.com/a"}',
    },
  ].map((record, index) => ({
    requestId: `request-audit-${index}`,
    runId: waiting.id,
    order: String(index + 1),
    kind: "permission",
    review: null,
    reviewReason: null,
    agentRequestId: `agent-audit-${index}`,
    permission: { toolName: "Bash" },
    detail: '{"command":"git status"}',
    itemCount: 1,
    detailTruncated: false,
    redacted: false,
    ...record,
  }));
  for (const [locale, notes, toggle, items] of [
    [
      "en-US",
      [
        "Automatic review denied Write, so it did not run.Reason: Writes outside the task.Reviewed in 3.2s · 1.2K tokens",
        "Write did not run because you denied permission.Automatic review timed out and made no judgment. That doesn't mean the operation is unsafe.Reviewed in 30s · cost unknown",
        "MetaWork doesn't allow writing to its own data folder, so Write did not run.",
        "Bash did not run: this task remembers to deny it.",
      ],
      "1 handled automatically, you allowed 1",
      [
        "Bashgit statusYou allowed it onceYou decided before automatic review finished; it had run 1.5s.",
        "WebFetchhttps://example.com/aAllowed: you named this site in this task",
      ],
    ],
    [
      "zh-CN",
      [
        "自动审核拒绝了 Write，本次未执行。理由：Writes outside the task.审核用时 3.2 秒 · 1200 tokens",
        "你拒绝了授权，本次 Write 未执行。自动审核超时，未作判断，这不代表操作不安全。审核用时 30 秒 · 花费未知",
        "MetaWork 不允许写入自己的数据目录，本次 Write 未执行。",
        "按本任务记住的选择，本次 Bash 未执行。",
      ],
      "自动处理了 1 项，你允许了 1 项",
      [
        "Bashgit status你允许了一次你在自动审核完成前作了决定，审核当时已进行 1.5 秒。",
        "WebFetchhttps://example.com/a你在本任务里写过这个网站，直接允许",
      ],
    ],
  ]) {
    render(
      taskContentElement(
        task({
          approvalMode: "auto_review",
          runs: [waiting],
          uiHistory: records,
        }),
        "1",
        {},
        locale,
      ),
    );
    assert.deepEqual(
      screen.getAllByRole("note").map((note) => note.textContent),
      notes,
    );
    const button = screen.getByRole("button", { name: toggle });
    fireEvent.click(button);
    assert.equal(button.getAttribute("aria-expanded"), "true");
    assert.deepEqual(
      within(document.getElementById(button.getAttribute("aria-controls")))
        .getAllByRole("listitem")
        .map((listItem) => listItem.textContent),
      items,
    );
    cleanup();
  }
});

test("a step handed over by review reads as the reviewer's concern, whoever then answered", () => {
  const waiting = run({ phase: "running", terminal: null });
  const usage = {
    input: "900",
    output: "250",
    cacheRead: "50",
    cacheCreation: "0",
  };
  // What Product writes when the third denial in a row goes to a person.
  const limit = {
    outcome: "deny",
    cause: "rejection_limit",
    reason: "Third denial.",
    durationMs: "2000",
    usage,
  };
  const failed = (cause) => ({
    outcome: "failed",
    cause,
    reason: null,
    durationMs: "500",
    usage: null,
  });
  const records = [
    { state: "denied", permission: { toolName: "Write" }, review: limit },
    { state: "allowed_once", review: limit },
    { state: "denied", review: failed("state_changed") },
    { state: "denied", review: failed("input_changed") },
    { state: "denied", review: failed(null) },
    // A decision with no cause under a person's answer: a shape the decoder
    // accepts though no path writes it today. Still the reviewer's words.
    {
      state: "denied",
      review: {
        outcome: "deny",
        cause: null,
        reason: "Writes outside.",
        durationMs: "800",
        usage,
      },
    },
    {
      state: "allowed_always",
      review: {
        outcome: "needs_user",
        cause: "reviewer_concern",
        reason: "Check it.",
        durationMs: "1200",
        usage,
      },
    },
  ].map((record, index) => ({
    requestId: `request-limit-${index}`,
    runId: waiting.id,
    order: String(index + 1),
    kind: "permission",
    answeredBy: "user",
    reviewReason: null,
    agentRequestId: `agent-limit-${index}`,
    permission: { toolName: "Bash" },
    detail: '{"command":"git status"}',
    itemCount: 1,
    detailTruncated: false,
    redacted: false,
    ...record,
  }));
  for (const [locale, notes, toggle, items] of [
    [
      "en-US",
      [
        "Write did not run because you denied permission.Automatic review disagreed three times in a row, so this one was yours to decide.Review's concern: Third denial.Reviewed in 2s · 1.2K tokens",
        "Bash did not run because you denied permission.Permission settings changed, so this review no longer counted.Reviewed in 0.5s · cost unknown",
        "Bash did not run because you denied permission.Automatic review hadn't yet considered your new instructions.Reviewed in 0.5s · cost unknown",
        "Bash did not run because you denied permission.Automatic review reached no decision.Reviewed in 0.5s · cost unknown",
        "Bash did not run because you denied permission.Review's concern: Writes outside.Reviewed in 0.8s · 1.2K tokens",
      ],
      "You allowed 2",
      [
        "Bashgit statusYou allowed it onceAutomatic review disagreed three times in a row, so this one was yours to decide.Review's concern: Third denial.Reviewed in 2s · 1.2K tokens",
        "Bashgit statusYou allowed it, and this task remembers the choiceReview's concern: Check it.Reviewed in 1.2s · 1.2K tokens",
      ],
    ],
    [
      "zh-CN",
      [
        "你拒绝了授权，本次 Write 未执行。自动审核已连续三次不同意，这一次交给了你。审核意见：Third denial.审核用时 2 秒 · 1200 tokens",
        "你拒绝了授权，本次 Bash 未执行。授权设置变了，这次审核不再作数。审核用时 0.5 秒 · 花费未知",
        "你拒绝了授权，本次 Bash 未执行。自动审核当时还没考虑你的新指令。审核用时 0.5 秒 · 花费未知",
        "你拒绝了授权，本次 Bash 未执行。自动审核没有给出结论。审核用时 0.5 秒 · 花费未知",
        "你拒绝了授权，本次 Bash 未执行。审核意见：Writes outside.审核用时 0.8 秒 · 1200 tokens",
      ],
      "你允许了 2 项",
      [
        "Bashgit status你允许了一次自动审核已连续三次不同意，这一次交给了你。审核意见：Third denial.审核用时 2 秒 · 1200 tokens",
        "Bashgit status你允许了，并为本任务记住了这个选择审核意见：Check it.审核用时 1.2 秒 · 1200 tokens",
      ],
    ],
  ]) {
    render(
      taskContentElement(
        task({
          approvalMode: "auto_review",
          runs: [waiting],
          uiHistory: records,
        }),
        "1",
        {},
        locale,
      ),
    );
    const shown = screen.getAllByRole("note").map((note) => note.textContent);
    assert.deepEqual(shown, notes);
    // The reviewer's reason is never presented as the person's.
    assert.ok(shown.every((note) => !/Reason:|理由：/.test(note)));
    const button = screen.getByRole("button", { name: toggle });
    fireEvent.click(button);
    assert.deepEqual(
      within(document.getElementById(button.getAttribute("aria-controls")))
        .getAllByRole("listitem")
        .map((listItem) => listItem.textContent),
      items,
    );
    cleanup();
  }
});

test("who let a step run is told in that step, and its record arriving keeps the group in place", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const live = run({
    phase: "running",
    activity: { kind: "thinking" },
    terminal: null,
    tools: [
      technicalTool({
        id: "bash-1",
        order: "2",
        name: "Bash",
        bash: {
          command: "git status",
          description: "Look at it",
          result: null,
        },
        approvalRequestId: "4",
      }),
      technicalTool({
        id: "write-1",
        order: "3",
        name: "Write",
        fileRefs: [{ id: "f", displayPath: "a.md" }],
      }),
    ],
  });
  const handled = {
    requestId: "4",
    runId: live.id,
    order: "1",
    kind: "permission",
    state: "allowed_once",
    answeredBy: "reviewer",
    policyBasis: null,
    reviewReason: "Within the task.",
    review: null,
    agentRequestId: "agent-handled",
    permission: { toolName: "Bash" },
    detail: '{"command":"git status"}',
    itemCount: 1,
    detailTruncated: false,
    redacted: false,
  };
  const value = (uiHistory) =>
    task({
      runs: [live],
      currentRunId: live.id,
      currentRunPhase: "running",
      uiHistory,
    });
  const view = render(taskContentElement(value([]), "1"));
  const header = document.querySelector(".run-process-group .run-line-toggle");
  assert.ok(header, "the live group opens");
  assert.equal(header.closest(".run-reading-flow").dataset.active, "true");
  header.focus();
  view.rerender(taskContentElement(value([handled]), "2"));
  assert.doesNotMatch(document.body.textContent, /handled automatically/);
  assert.ok(
    document.querySelector(".run-process-group .run-line-toggle") === header &&
      document.activeElement === header,
    "the group keeps its place and the focus",
  );
  await user.click(header);
  const group = within(document.querySelector(".run-process-group"));
  await user.click(
    await group.findByRole("button", {
      name: "Show or hide details for Look at it",
    }),
  );
  assert.ok(group.getByText("Automatic review allowed it once"));
  assert.ok(group.getByText("Reason: Within the task."));
  // Said once: the group adds no line of its own for a step it can name.
  assert.ok(
    group.queryByRole("button", { name: /handled automatically/ }) === null,
  );
});

test("an answered request no step's record names stays with its opened group", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const record = (requestId, toolName) => ({
    requestId,
    runId: "9",
    order: "1",
    kind: "permission",
    state: "allowed_once",
    answeredBy: "reviewer",
    policyBasis: null,
    reviewReason: "Within the task.",
    review: null,
    agentRequestId: "agent-" + requestId,
    permission: toolName === null ? null : { toolName },
    detail: '{"command":"git status"}',
    itemCount: 1,
    detailTruncated: false,
    redacted: false,
  });
  render(
    taskContentElement(
      task({
        runs: [
          run({
            phase: "running",
            activity: { kind: "thinking" },
            terminal: null,
            tools: [
              technicalTool({
                order: "2",
                name: "Bash",
                approvalRequestId: "4",
              }),
            ],
          }),
        ],
        currentRunId: "9",
        currentRunPhase: "running",
        uiHistory: [record("4", "Bash"), record("5", null)],
      }),
    ),
  );
  assert.doesNotMatch(document.body.textContent, /handled automatically/);
  await user.click(
    document.querySelector(".run-process-group .run-line-toggle"),
  );
  // One of the two is the step's own.
  assert.ok(
    await screen.findByRole("button", { name: "1 handled automatically" }),
  );
});

test("a step that did not run reads in its own line, and not again among the steps", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const command = (id, order, requestId, description) =>
    technicalTool({
      id,
      order,
      name: "Bash",
      bash: { command: "x", description, result: null },
      approvalRequestId: requestId,
      ...(requestId === "4" && {
        state: "failed",
        isError: true,
        errorDetail: "The person refused",
      }),
    });
  const record = (requestId, order, state) => ({
    requestId,
    runId: "9",
    order,
    kind: "permission",
    state,
    answeredBy: "reviewer",
    policyBasis: null,
    reviewReason: "Out of the task.",
    review: null,
    agentRequestId: "agent-" + requestId,
    permission: { toolName: "Bash" },
    detail: "{}",
    itemCount: 1,
    detailTruncated: false,
    redacted: false,
  });
  // The refused call was reported between two that ran.
  const calls = [
    command("one", "3", "5", "List the folder"),
    command("two", "4", "4", "Delete the folder"),
    command("three", "5", null, "Count the files"),
  ];
  render(
    taskContentElement(
      task({
        runs: [
          run({
            phase: "running",
            activity: { kind: "waiting_model" },
            terminal: null,
            tools: calls,
            output: { ...run().output, response: "", responseKind: null },
          }),
        ],
        currentRunId: "9",
        currentRunPhase: "running",
        uiHistory: [
          record("4", "1", "denied"),
          record("5", "2", "allowed_once"),
        ],
      }),
    ),
  );
  const told = () =>
    document.body.textContent.match(/Automatic review denied Bash/g)?.length;
  assert.equal(told(), 1);
  await user.click(groupToggle());
  assert.deepEqual(
    [...document.querySelectorAll(".run-step > .run-line-text")].map(
      (step) => step.textContent,
    ),
    ["List the folder", "Count the files"],
  );
  assert.equal(told(), 1);
  assert.doesNotMatch(document.body.textContent, /The person refused/);
});

test("work of any length stays one line, running and done, and opens to every step", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const calls = (state) =>
    Array.from({ length: 45 }, (_, index) =>
      technicalTool({
        id: `call-${index}`,
        order: String(index + 1),
        name: index === 44 ? "Bash" : "Read",
        ...(index === 44
          ? {
              state,
              bash: { command: "npm test", description: null, result: null },
            }
          : { fileRefs: [{ id: `f-${index}`, displayPath: `${index}.md` }] }),
      }),
    );
  const output = { ...run().output, commentary: ["I will look first."] };
  const element = (overrides, revision) =>
    taskContentElement(
      task({ runs: [run({ output, ...overrides })] }),
      revision,
    );
  const view = render(
    element(
      {
        phase: "running",
        terminal: null,
        activity: { kind: "executing_tools", inFlight: "1" },
        output: { ...output, commentary: [], response: "", responseKind: null },
        tools: calls("running"),
      },
      "1",
    ),
  );
  const lines = () => document.querySelectorAll(".run-line");
  assert.equal(lines().length, 1);
  assert.equal(lines()[0].textContent, "npm test");
  view.rerender(element({ tools: calls("completed") }, "2"));
  await user.click(document.querySelector(".run-process-fold > button"));
  assert.equal(lines().length, 1);
  assert.equal(lines()[0].textContent, "1 command run · 44 files read");
  await user.click(groupToggle());
  await waitFor(() =>
    assert.equal(document.querySelectorAll(".run-steps li").length, 45),
  );
  assert.equal(document.querySelectorAll(".run-process-group").length, 1);
});

test("a run terminated for missing permission explains that it cannot continue", () => {
  const value = task({
    runs: [
      run({
        phase: "failed",
        terminal: terminal("failed", "permission_required"),
        output: { ...run().output, response: "", responseKind: null },
      }),
    ],
  });
  for (const [locale, label] of [
    ["zh-CN", "缺少所需权限，本轮无法继续"],
    ["en-US", "The run could not continue without the required permission"],
  ]) {
    render(taskContentElement(value, "1", {}, locale));
    assert.ok(screen.getByText(label));
    cleanup();
  }
});

function localizedView(component, locale = "en-US") {
  return createElement(
    I18nContext.Provider,
    {
      value: {
        locale,
        setLocale() {},
        t: (id, values) => translate(locale, id, values),
      },
    },
    component,
  );
}

function taskContentElement(
  value,
  revision = "1",
  overrides = {},
  locale = "en-US",
) {
  return localizedView(
    createElement(TaskContent, {
      task: value && withToolSummaries(value),
      runToolsCache: runToolsCacheFor(value),
      loadRunTools: runToolsLoaderFor(value?.runs ?? []),
      snapshotReceivedAt: null,
      revision,
      synchronized: true,
      responseDisabled: false,
      fileChangesEnabled: false,
      onReviewFileChanges() {},
      onRespond() {},
      renderPendingUi() {
        return null;
      },
      ...overrides,
    }),
    locale,
  );
}

/**
 * Ends a scroll, as a browser does once it stops moving. The conversation
 * decides following from where the reader's scrolling settles.
 */
const scrollEnd = (node) => fireEvent(node, new window.Event("scrollend"));

test("a streamed snapshot renders only the changing Run across history and the current page", () => {
  const counts = new Map();
  const renderRunSupplement = ({ runId }) => {
    counts.set(runId, (counts.get(runId) ?? 0) + 1);
    return null;
  };
  const history = ["1", "2"].map((id) => run({ id }));
  const page = task({
    currentRunId: "6",
    runs: [
      ...["3", "4", "5"].map((id) => run({ id })),
      run({
        id: "6",
        phase: "running",
        terminal: null,
        submission: {
          operationId: "follow-up",
          anchorRunId: "5",
          afterOutputCount: 1,
          presentationOrder: "1",
          receivedAtUnixMs: null,
        },
        output: {
          ...run().output,
          response: "",
          responseKind: null,
          provisional: "first",
        },
      }),
    ],
  });
  let state = initialAppState;
  function accept(version) {
    const fresh = structuredClone(page);
    if (version === "2") fresh.runs.at(-1).output.provisional += " second";
    state = appReducer(state, {
      type: "snapshot.accepted",
      receivedAt: Number(version),
      snapshot: {
        ...initialAppState.snapshot,
        revision: version,
        taskPage: {
          task: fresh,
          runManifest: [...history, ...fresh.runs].map(({ id }) => ({
            id,
            contentVersion: id === "6" ? version : "1",
          })),
        },
        historyPage:
          version === "1" ? { runs: history.map(withToolSummary) } : null,
      },
    });
    return state.snapshot.tasks[0];
  }
  // Keep the mounted locale provider and loaders, just as App does across
  // snapshot deliveries. Action callbacks can change with the new snapshot.
  const loadRunTools = runToolsLoaderFor([]);
  function Conversation({ version, value }) {
    return createElement(TaskContent, {
      revision: version,
      task: value,
      snapshotReceivedAt: Number(version),
      synchronized: true,
      loadRunTools,
      renderRunSupplement,
      onContinueRun() {},
      onReviewFileChanges() {},
      onRespond() {},
      renderPendingUi() {},
    });
  }
  const locale = {
    locale: "en-US",
    setLocale() {},
    t: (id, values) => translate("en-US", id, values),
  };
  const element = (version) =>
    createElement(
      I18nContext.Provider,
      { value: locale },
      createElement(Conversation, { version, value: accept(version) }),
    );
  const view = render(element("1"));
  assert.deepEqual([...counts.keys()], ["1", "2", "3", "4", "5", "6"]);
  counts.clear();
  view.rerender(element("2"));
  assert.deepEqual(Object.fromEntries(counts), { 6: 1 });
});

test("Task supplements retain canonical Task and Run identity when tools were not recorded", () => {
  const current = run({ tools: [], recordingIncomplete: true });
  const value = task({ runs: [current] });
  const reviewed = [];
  const renderRunSupplement = ({ taskId, runId, disabled }) =>
    createElement(
      "button",
      {
        type: "button",
        disabled,
        onClick: () => reviewed.push({ taskId, runId }),
      },
      "Inspect run supplement",
    );
  const view = render(
    taskContentElement(value, "1", { renderRunSupplement, synchronized: true }),
  );
  fireEvent.click(
    screen.getByRole("button", { name: "Inspect run supplement" }),
  );
  assert.deepEqual(reviewed, [{ taskId: value.id, runId: current.id }]);
  view.rerender(
    taskContentElement(value, "2", {
      renderRunSupplement,
      synchronized: false,
    }),
  );
  assert.equal(
    screen.getByRole("button", { name: "Inspect run supplement" }).disabled,
    true,
  );
  const another = task({
    id: "999",
    runs: [run({ id: "998", tools: [], recordingIncomplete: true })],
  });
  view.rerender(
    taskContentElement(another, "3", {
      renderRunSupplement,
      synchronized: true,
    }),
  );
  fireEvent.click(
    screen.getByRole("button", { name: "Inspect run supplement" }),
  );
  assert.deepEqual(reviewed, [
    { taskId: value.id, runId: current.id },
    { taskId: "999", runId: "998" },
  ]);
});

test("ViewImage contributes a summary without repeating the vision model details", () => {
  const tool = technicalTool({
    name: "ViewImage",
    progress: "page.png · fixture-vision",
    fileRefs: [{ id: "file-1", title: "page.png", displayPath: "page.png" }],
  });
  render(runProcessElement(run({ tools: [tool] })));
  assert.equal(
    document.querySelector(".run-process-group").textContent,
    "1 image viewed",
  );
  assert.ok(screen.queryByText("page.png · fixture-vision") === null);
});

function runProcessElement(value, { onReviewFileChanges } = {}) {
  function Harness() {
    const [expandedToolIds, setExpandedToolIds] = useState(new Set());
    return createElement(RunProcess, {
      ...runProcessProps(value),
      fileChanges: value.fileChanges ?? null,
      elapsedMs: value.elapsedMs,
      onReviewFileChanges,
      expandedToolIds,
      onToolExpandedChange(toolId, nextExpanded) {
        setExpandedToolIds((current) => {
          const next = new Set(current);
          if (nextExpanded) next.add(toolId);
          else next.delete(toolId);
          return next;
        });
      },
    });
  }
  return localizedView(createElement(Harness));
}

test("elapsed display advances without snapshots, rebases on receipt and disappears at terminal", (context) => {
  let now = 1000;
  let tick;
  let cleared = 0;
  context.mock.method(performance, "now", () => now);
  context.mock.method(window, "setInterval", (callback) => {
    tick = callback;
    return 1;
  });
  context.mock.method(window, "clearInterval", () => {
    cleared++;
  });
  const element = (value, elapsedMs, snapshotReceivedAt) =>
    localizedView(
      createElement(RunProcess, {
        ...runProcessProps(value),
        elapsedMs,
        snapshotReceivedAt,
        expanded: false,
        onExpandedChange() {},
      }),
    );
  const active = run({
    phase: "running",
    activity: { kind: "thinking" },
    terminal: null,
  });
  const view = render(element(active, "120000", 1000));
  assert.equal(
    view.container.querySelector(".run-process-elapsed").textContent,
    "Turn elapsed 2:00",
  );
  assert.equal(
    view.container
      .querySelector(".run-process-elapsed")
      .closest('[aria-live="polite"]'),
    null,
  );
  now = 15000;
  act(() => tick());
  assert.equal(
    view.container.querySelector(".run-process-elapsed").textContent,
    "Turn elapsed 2:14",
  );
  view.rerender(element(active, "134000", 15000));
  assert.equal(
    view.container.querySelector(".run-process-elapsed").textContent,
    "Turn elapsed 2:14",
  );
  view.rerender(element(active, "6000", 15000));
  assert.equal(
    view.container.querySelector(".run-process-elapsed").textContent,
    "Turn elapsed 0:06",
  );
  view.rerender(element(run(), null, 15000));
  assert.equal(view.container.querySelector(".run-process-elapsed"), null);
  assert.equal(cleared, 1);
  view.unmount();
});

test("unsynchronized status pauses elapsed and resumes only from the received Host sample", (ctx) => {
  let now = 1000,
    tick,
    cleared = 0;
  ctx.mock.method(performance, "now", () => now);
  ctx.mock.method(window, "setInterval", (callback) => {
    tick = callback;
    return 1;
  });
  ctx.mock.method(window, "clearInterval", () => {
    cleared++;
  });
  const active = run({
    phase: "running",
    activity: { kind: "waiting_model" },
    terminal: null,
  });
  const element = (
    synchronized,
    elapsedMs = "120000",
    snapshotReceivedAt = 1000,
    requestingStop = false,
  ) =>
    localizedView(
      createElement(RunProcess, {
        ...runProcessProps(active),
        synchronized,
        elapsedMs,
        snapshotReceivedAt,
        requestingStop,
        expanded: false,
        onExpandedChange() {},
      }),
    );
  const view = render(element(true));
  now = 15000;
  act(() => tick());
  view.rerender(element(false));
  assert.ok(screen.getByText("Status not synchronized"));
  // It rests: nothing says that anything still goes on.
  assert.equal(
    view.container.querySelector(".run-line-text").dataset.live,
    "false",
  );
  assert.equal(cleared, 1);
  now = 90000;
  view.rerender(element(false));
  assert.equal(
    view.container.querySelector(".run-process-elapsed").textContent,
    "Turn elapsed 2:14",
  );
  view.rerender(element(true, "209000", 90000));
  assert.equal(
    view.container.querySelector(".run-process-elapsed").textContent,
    "Turn elapsed 3:29",
  );
  now = 92000;
  act(() => tick());
  assert.equal(
    view.container.querySelector(".run-process-elapsed").textContent,
    "Turn elapsed 3:31",
  );
  view.rerender(element(true, "211000", 92000, true));
  assert.ok(screen.getByText("Requesting stop…"));
  assert.equal(view.container.querySelectorAll(".run-line-text").length, 1);
});

test("queued and starting are distinct and missing Host timing is not invented", () => {
  const queued = run({
    phase: "queued",
    activity: { kind: "queued" },
    terminal: null,
  });
  const markup = renderToStaticMarkup(runProcessElement(queued));
  assert.match(markup, />Queued</);
  assert.doesNotMatch(markup, /run-process-elapsed/);
  const starting = run({
    phase: "running",
    activity: { kind: "starting" },
    terminal: null,
  });
  assert.match(
    renderToStaticMarkup(runProcessElement(starting)),
    />Getting started</,
  );
});

test("conversation renders commentary, provisional, and response through one Markdown surface", () => {
  const active = task({
    currentRunId: "9",
    currentRunPhase: "running",
    runs: [
      run({
        phase: "running",
        terminal: null,
        activity: { kind: "writing_response" },
        output: {
          commentary: ["Checked **two files**."],
          response: "",
          responseKind: null,
          provisional: "Draft **not Markdown**",
          redacted: false,
          provisionalRedacted: false,
        },
      }),
    ],
  });
  const activeMarkup = renderTaskContent(active);
  assert.doesNotMatch(activeMarkup, />Generating content</);
  assert.doesNotMatch(activeMarkup, /aria-expanded=/);
  assert.match(activeMarkup, /Checked <strong>two files<\/strong>\./);
  assert.match(activeMarkup, /Draft <strong>not Markdown<\/strong>/);
  assert.equal(
    (activeMarkup.match(/class="ai-message run-assistant-output"/g) ?? [])
      .length,
    1,
  );

  const completed = task({
    runs: [
      run({
        output: {
          commentary: ["A historical **update**"],
          response: "**Ready**",
          responseKind: "final",
          provisional: "",
          redacted: false,
          provisionalRedacted: false,
        },
      }),
    ],
  });
  render(taskContentElement(completed));
  const fold = screen.getByRole("button", { name: /^Completed/ });
  assert.equal(fold.getAttribute("aria-expanded"), "false");
  assert.equal(screen.queryByText("update"), null);
  assert.equal(screen.getByText("Ready").tagName, "STRONG");
  fireEvent.click(fold);
  assert.equal(screen.getByText("update").tagName, "STRONG");
});

test("provisional Markdown is formatted from the first bytes but remains inert", () => {
  const active = task({
    currentRunId: "9",
    currentRunPhase: "running",
    runs: [
      run({
        phase: "running",
        terminal: null,
        activity: { kind: "writing_response" },
        output: {
          commentary: [],
          response: "",
          responseKind: null,
          provisional:
            "**Bold**\n\n- item\n\n| A | B |\n| - | - |\n| 1 | 2 |\n\n[web](https://example.com) [file](report.md) ![remote image](https://example.com/a.png) <b>raw html</b>\n\n```ts\nconst answer = 42",
          redacted: false,
          provisionalRedacted: false,
        },
      }),
    ],
  });
  const view = render(taskContentElement(active));
  const output = view.container.querySelector(
    '[data-output-disposition="provisional"]',
  );
  assert.ok(output);
  assert.ok(within(output).getByText("Bold", { selector: "strong" }));
  assert.ok(within(output).getByText("item", { selector: "li" }));
  assert.ok(within(output).getByRole("table"));
  assert.ok(within(output).getByText("const answer = 42", { selector: "pre" }));
  assert.ok(within(output).getByText("remote image"));
  assert.equal(output.querySelector("a"), null);
  assert.equal(output.querySelector("button"), null);
  assert.equal(output.querySelector("img"), null);
  assert.equal(output.querySelector("b"), null);
  assert.equal(output.querySelector("[aria-live]"), null);
});

test("growing provisional Markdown preserves follow state, text selection, and Composer focus", async () => {
  const activeRun = run({
    phase: "running",
    terminal: null,
    activity: { kind: "writing_response" },
    output: {
      commentary: [],
      response: "",
      responseKind: null,
      provisional: `Selectable prefix\n\n${"x".repeat(16 * 1024)}`,
      redacted: false,
      provisionalRedacted: false,
    },
  });
  const activeTask = task({
    currentRunId: "9",
    currentRunPhase: "running",
    runs: [activeRun],
  });
  const surface = (value, revision) =>
    createElement(
      "div",
      null,
      createElement("textarea", { "aria-label": "Composer" }),
      taskContentElement(value, revision),
    );
  const view = render(surface(activeTask, "1"));
  const viewport = view.container.querySelector(".ai-conversation-viewport");
  let scrollHeight = 1_000;
  Object.defineProperties(viewport, {
    scrollHeight: { configurable: true, get: () => scrollHeight },
    clientHeight: { configurable: true, value: 400 },
    scrollTop: { configurable: true, writable: true, value: 600 },
  });
  fireEvent.scroll(viewport);

  const composer = screen.getByRole("textbox", { name: "Composer" });
  composer.focus();
  const prefix = screen.getByText("Selectable prefix");
  const selection = window.getSelection();
  const range = document.createRange();
  range.setStart(prefix.firstChild, 0);
  range.setEnd(prefix.firstChild, "Selectable".length);
  selection.removeAllRanges();
  selection.addRange(range);

  scrollHeight = 1_200;
  view.rerender(
    surface(
      {
        ...activeTask,
        runs: [
          {
            ...activeRun,
            output: {
              ...activeRun.output,
              provisional: `Selectable prefix\n\n${"x".repeat(64 * 1024)}\n\nGrowing marker`,
            },
          },
        ],
      },
      "2",
    ),
  );
  await waitFor(() => assert.ok(screen.getByText("Growing marker")));
  assert.equal(viewport.scrollTop, 1_200);
  assert.equal(document.activeElement, composer);
  assert.equal(selection.toString(), "Selectable");

  viewport.scrollTop = 200;
  fireEvent.scroll(viewport);
  scrollEnd(viewport);
  scrollHeight = 1_400;
  view.rerender(
    surface(
      {
        ...activeTask,
        runs: [
          {
            ...activeRun,
            output: {
              ...activeRun.output,
              provisional: `Selectable prefix\n\n${"x".repeat(96 * 1024)}\n\nPaused marker`,
            },
          },
        ],
      },
      "3",
    ),
  );
  await waitFor(() => assert.ok(screen.getByText("Paused marker")));
  assert.equal(viewport.scrollTop, 200);
  assert.ok(screen.getByRole("button", { name: "Jump to latest" }));
  assert.equal(document.activeElement, composer);
  assert.equal(selection.toString(), "Selectable");
});

test("interjections use ordinary user bubbles between stable assistant reading blocks", () => {
  const message = {
    id: "1",
    afterOutputCount: 1,
    operationId: "follow-up",
    text: "Make the report HTML",
    redacted: false,
    sequence: 1,
    adoptedTurn: null,
    order: null,
    state: "pending",
  };
  const activeRun = run({
    phase: "running",
    terminal: null,
    activity: { kind: "writing_response" },
    additionalInputs: [message],
    output: {
      commentary: ["First explanation"],
      response: "",
      responseKind: null,
      provisional: "**Live answer**",
      redacted: false,
      provisionalRedacted: false,
    },
  });
  const current = task({
    currentRunId: "9",
    currentRunPhase: "running",
    runs: [activeRun],
  });
  const view = render(taskContentElement(current));
  const flow = view.container.querySelector(".run-reading-flow");
  assert.deepEqual(
    [...flow.querySelectorAll(".ai-message")].map((node) => node.textContent),
    ["First explanation", "Make the report HTML", "Live answer"],
  );
  const bubble = flow.querySelector('.ai-message[data-role="user"]');
  const tail = flow.querySelector('[data-output-identity="9:output:1"]');
  const tailParent = tail.parentElement;
  const continued = [];
  view.rerender(
    taskContentElement(
      {
        ...current,
        runs: [
          {
            ...activeRun,
            additionalInputs: [{ ...message, state: "unadopted" }],
            phase: "completed",
            terminal: terminal(),
            activity: null,
            output: {
              ...activeRun.output,
              response: "**Live answer**",
              responseKind: "final",
              provisional: "",
            },
          },
        ],
      },
      "2",
      { onContinueRun: (...args) => continued.push(args) },
    ),
  );
  assert.ok(flow.querySelector('.ai-message[data-role="user"]') === bubble);
  assert.ok(flow.querySelector('[data-output-identity="9:output:1"]') === tail);
  assert.ok(tail.parentElement === tailParent);
  assert.equal(bubble.getAttribute("aria-describedby"), null);
  // A completed turn the Host offers nothing for has no Continue either.
  assert.deepEqual(continued, []);
  assert.ok(screen.queryByRole("button", { name: "Continue" }) === null);
  assert.ok(
    screen.queryByRole("button", { name: "Put back in the editor" }) === null,
  );
});

test("continuation and transfer preserve the ordinary submitted bubble without extra controls", () => {
  const message = {
    id: "1",
    afterOutputCount: 0,
    operationId: "follow-up",
    text: "A later question",
    redacted: false,
    sequence: 1,
    adoptedTurn: null,
    order: null,
    state: "continuing",
    transferredToRunId: null,
    continuationReason: null,
  };
  const source = run({
    additionalInputs: [message],
    output: {
      commentary: [],
      response: "Original answer",
      responseKind: "final",
      provisional: "",
      redacted: false,
      provisionalRedacted: false,
    },
  });
  const current = task({ currentRunId: source.id, runs: [source] });
  const view = render(taskContentElement(current));
  const bubble = view.container.querySelector(".additional-input .ai-message");
  const answer = view.container.querySelector(".agent-response");
  assert.equal(
    screen.queryByRole("button", { name: "Put back in the editor" }),
    null,
  );
  const target = run({
    id: "10",
    input: { kind: "text", text: message.text, redacted: false },
  });
  view.rerender(
    taskContentElement(
      {
        ...current,
        currentRunId: target.id,
        runs: [
          {
            ...source,
            additionalInputs: [
              {
                ...message,
                state: "transferred",
                transferredToRunId: target.id,
              },
            ],
          },
          target,
        ],
      },
      "2",
    ),
  );
  assert.equal(
    view.container.querySelector(".additional-input .ai-message"),
    bubble,
  );
  assert.equal(view.container.querySelector(".agent-response"), answer);
  assert.equal(
    screen.queryByRole("button", { name: "Put back in the editor" }),
    null,
  );
  assert.equal(screen.queryByRole("button", { name: "View next Run" }), null);
  assert.equal(screen.getAllByText(message.text).length, 1);
  assert.equal(
    view.container.querySelector(
      '[data-run-id="10"] .message-info-bar[data-role=user]',
    ),
    null,
  );
});

test("merged continuation displays each original message once after remount and continues the merged turn by its Run", () => {
  const messages = [
    ["Cancelled before the mode change", "unadopted"],
    ["Already adopted", "adopted"],
    ["First follow-up", "transferred"],
    ["Second follow-up", "transferred"],
  ].map(([text, state], index) => ({
    id: String(index + 1),
    afterOutputCount: 0,
    operationId: `sent-${index + 1}`,
    text,
    redacted: false,
    sequence: index + 1,
    adoptedTurn: state === "adopted" ? 1 : null,
    order: state === "adopted" ? "1" : null,
    state,
    transferredToRunId: state === "transferred" ? "10" : null,
    continuationReason: null,
  }));
  const merged = `${messages[2].text}\n\n${messages[3].text}`;
  const target = run({
    id: "10",
    input: { kind: "text", text: merged, redacted: false },
    submittedAtUnixMs: "1700000000000",
    phase: "failed",
    terminal: terminal("failed"),
    recovery: { action: "continue", blocker: null },
    output: {
      commentary: [],
      response: "",
      responseKind: null,
      provisional: "",
      redacted: false,
      provisionalRedacted: false,
    },
  });
  const current = task({
    currentRunId: target.id,
    runs: [run({ additionalInputs: messages }), target],
  });
  const continued = [];
  // A fresh mount must derive the same display from saved facts alone.
  for (const value of [current, JSON.parse(JSON.stringify(current))]) {
    const view = render(
      taskContentElement(value, "1", {
        onContinueRun: (...args) => continued.push(args),
      }),
    );
    assert.deepEqual(
      [
        ...view.container.querySelectorAll(
          '.ai-message[data-role="user"] .task-input-copy',
        ),
      ].map((node) => node.textContent),
      [current.runs[0].input.text, ...messages.map((message) => message.text)],
    );
    const destination = view.container.querySelector('[data-run-id="10"]');
    assert.ok(
      destination.querySelector('.ai-message[data-role="user"]') === null,
    );
    assert.ok(
      destination.querySelector(".message-info-bar[data-role=user]") === null,
    );
    assert.match(destination.textContent, /Failed/i);
    assert.equal(
      view.container
        .querySelector(
          '.message-info-bar[data-role=user][data-latest="true"] .message-info-copy',
        )
        .closest(".additional-input").dataset.inputId,
      "4",
    );
    // The Host holds the merged input: Continue names only the turn.
    fireEvent.click(screen.getByRole("button", { name: "Continue" }));
    assert.deepEqual(continued.at(-1), [current.id, target.id, "Continue"]);
    view.unmount();
  }
});

test("chained continuation keeps new interjections and independently sent identical text", () => {
  const message = (id, text, target) => ({
    id,
    afterOutputCount: 0,
    operationId: `sent-${id}`,
    text,
    redacted: false,
    sequence: Number(id),
    adoptedTurn: null,
    order: null,
    state: "transferred",
    transferredToRunId: target,
    continuationReason: null,
  });
  const first = message("1", "First follow-up", "10");
  const second = message("2", "Second follow-up", "10");
  const third = message("1", "New question during continuation", "11");
  const runs = [
    run({ additionalInputs: [first, second] }),
    run({
      id: "10",
      input: {
        kind: "text",
        text: `${first.text}\n\n${second.text}`,
        redacted: false,
      },
      additionalInputs: [third],
    }),
    run({
      id: "11",
      input: { kind: "text", text: third.text, redacted: false },
    }),
    run({
      id: "12",
      input: { kind: "text", text: second.text, redacted: false },
    }),
  ];
  const view = render(taskContentElement(task({ currentRunId: "12", runs })));
  assert.deepEqual(
    [
      ...view.container.querySelectorAll(
        '.ai-message[data-role="user"] .task-input-copy',
      ),
    ].map((node) => node.textContent),
    [runs[0].input.text, first.text, second.text, third.text, second.text],
  );
  assert.equal(screen.queryByRole("button", { name: "View next Run" }), null);
  assert.equal(
    view.container.querySelectorAll(".run-assistant-output").length,
    4,
  );
  assert.equal(
    view.container
      .querySelector(
        '.message-info-bar[data-role=user][data-latest="true"] .message-info-copy',
      )
      .closest("[data-run-id]").dataset.runId,
    "12",
  );
});

test("an interjection after a live tail preserves that tail through growth and commentary closure", async () => {
  const message = {
    id: "1",
    afterOutputCount: 2,
    operationId: "during-stream",
    text: "Keep this constraint",
    redacted: false,
    sequence: 1,
    adoptedTurn: null,
    order: null,
    state: "pending",
  };
  const activeRun = run({
    phase: "running",
    terminal: null,
    activity: { kind: "writing_response" },
    output: {
      commentary: ["Earlier explanation"],
      response: "",
      responseKind: null,
      provisional: "Live prefix",
      redacted: false,
      provisionalRedacted: false,
    },
  });
  const current = task({
    currentRunId: "9",
    currentRunPhase: "running",
    runs: [activeRun],
  });
  const view = render(taskContentElement(current));
  const part = view.container.querySelector(
    '[data-output-identity="9:output:1"]',
  );
  const parent = part.parentElement;
  const update = (additionalInputs, output, revision) => {
    view.rerender(
      taskContentElement(
        { ...current, runs: [{ ...activeRun, additionalInputs, output }] },
        revision,
      ),
    );
  };
  update([message], activeRun.output, "2");
  const flow = view.container.querySelector(".run-reading-flow");
  const bubble = flow.querySelector('.ai-message[data-role="user"]');
  update(
    [message],
    { ...activeRun.output, provisional: "Live prefix\n\nContinued text" },
    "3",
  );
  await waitFor(() => assert.ok(screen.getByText("Continued text")));
  assert.deepEqual(
    [...flow.querySelectorAll(".ai-message")].map((node) => node.dataset.role),
    ["assistant", "user"],
  );
  assert.ok(parent.contains(screen.getByText("Continued text")));

  update(
    [{ ...message, state: "adopted", adoptedTurn: 2, order: "1" }],
    {
      ...activeRun.output,
      commentary: ["Earlier explanation", "Live prefix\n\nContinued text"],
      provisional: "Answer after adoption",
    },
    "4",
  );
  await waitFor(() => assert.ok(screen.getByText("Answer after adoption")));
  assert.equal(flow.querySelector('[data-output-identity="9:output:1"]'), part);
  assert.equal(part.parentElement, parent);
  assert.equal(part.dataset.outputDisposition, "commentary");
  assert.equal(flow.querySelector('.ai-message[data-role="user"]'), bubble);
  assert.deepEqual(
    [...flow.querySelectorAll(".ai-message")].map((node) => node.textContent),
    [
      "Earlier explanationLive prefix\nContinued text",
      "Keep this constraint",
      "Answer after adoption",
    ],
  );
});

test("output classification preserves the same parent and part DOM roots", () => {
  const activeRun = run({
    phase: "running",
    terminal: null,
    activity: { kind: "writing_response" },
    output: {
      commentary: ["Earlier"],
      response: "",
      responseKind: null,
      provisional: "**Stable tail**",
      redacted: false,
      provisionalRedacted: false,
    },
  });
  const activeTask = task({
    currentRunId: "9",
    currentRunPhase: "running",
    runs: [activeRun],
  });
  const view = render(taskContentElement(activeTask));
  const parent = view.container.querySelector(".run-assistant-output");
  const part = view.container.querySelector(
    '[data-output-identity="9:output:1"]',
  );
  assert.ok(parent);
  assert.ok(part);

  view.rerender(
    taskContentElement(
      {
        ...activeTask,
        runs: [
          {
            ...activeRun,
            output: {
              ...activeRun.output,
              commentary: ["Earlier", "**Stable tail**"],
              provisional: "",
            },
          },
        ],
      },
      "2",
    ),
  );
  assert.equal(view.container.querySelector(".run-assistant-output"), parent);
  assert.equal(
    view.container.querySelector('[data-output-identity="9:output:1"]'),
    part,
  );
  assert.equal(part.dataset.outputDisposition, "commentary");

  view.rerender(
    taskContentElement(
      {
        ...activeTask,
        runs: [
          {
            ...activeRun,
            output: {
              ...activeRun.output,
              response: "**Stable tail**",
              responseKind: "final",
              provisional: "",
            },
          },
        ],
      },
      "3",
    ),
  );
  assert.equal(view.container.querySelector(".run-assistant-output"), parent);
  assert.equal(
    view.container.querySelector('[data-output-identity="9:output:1"]'),
    part,
  );
  assert.equal(part.dataset.outputDisposition, "final");
});

test("closed output keeps its DOM root across status revisions and activates late references", () => {
  const activeRun = run({
    phase: "running",
    terminal: null,
    activity: { kind: "thinking" },
    output: {
      commentary: ["Inspect `report.md`."],
      response: "",
      responseKind: null,
      provisional: "",
      redacted: false,
      provisionalRedacted: false,
    },
  });
  const activeTask = task({
    currentRunId: "9",
    currentRunPhase: "running",
    runs: [activeRun],
  });
  const opened = [];
  const props = {
    workspaceIdentity: { workspaceId: "1", workspaceEpoch: "2" },
    onPreviewWorkspaceFile: (...args) => opened.push(args),
  };
  const view = render(taskContentElement(activeTask, "1", props));
  const part = view.container.querySelector(
    '[data-output-identity="9:output:0"]',
  );
  assert.ok(part);
  assert.equal(within(part).queryByRole("button"), null);

  view.rerender(
    taskContentElement(
      {
        ...activeTask,
        runs: [{ ...activeRun, activity: { kind: "waiting_model" } }],
      },
      "2",
      props,
    ),
  );
  assert.equal(
    view.container.querySelector('[data-output-identity="9:output:0"]'),
    part,
  );

  view.rerender(
    taskContentElement(
      {
        ...activeTask,
        runs: [
          {
            ...activeRun,
            activity: { kind: "executing_tools", inFlight: "1" },
            tools: [
              technicalTool({
                id: "write-1",
                name: "Write",
                fileRefs: [
                  {
                    id: "report-ref",
                    title: "report.md",
                    displayPath: "report.md",
                  },
                ],
              }),
            ],
          },
        ],
      },
      "3",
      props,
    ),
  );
  assert.equal(
    view.container.querySelector('[data-output-identity="9:output:0"]'),
    part,
  );
  const opener = within(part).getByRole("button", {
    name: "Preview report.md",
  });
  fireEvent.click(opener);
  assert.deepEqual(opened[0].slice(0, 2), ["3", "report.md"]);
});

function linkedRun(response, fileRefs = []) {
  return run({
    output: {
      commentary: [],
      response,
      responseKind: "final",
      provisional: "",
      redacted: false,
      provisionalRedacted: false,
    },
    tools: [
      technicalTool({ id: "write-1", name: "Write", fileRefs }),
      technicalTool({ id: "deliver-1", order: "2", name: "DeliverFile" }),
    ],
  });
}

const reportReference = {
  id: "report-ref",
  title: "p0-file-report.txt",
  displayPath: "p0-file-report.txt",
};

test("explicit Markdown file links open Workspace files, with a Run reference or without", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const opened = [];
  render(
    taskContentElement(
      task({
        currentRunId: "9",
        runs: [
          linkedRun(
            [
              "[p0-file-report.txt](p0-file-report.txt)",
              // Delivered again in this Run, so no Tool published a reference.
              "[p0-file-manifest.csv](p0-file-manifest.csv)",
              "[QA preview](</Users/me/My Work/notes/qa preview.txt>)",
              "[report again](/Users/me/My%20Work/p0-file-report.txt)",
              "[hosts](/etc/hosts)",
            ].join("\n\n"),
            [reportReference],
          ),
        ],
      }),
      "1",
      {
        workspaceRoot: "/Users/me/My Work",
        workspaceIdentity: { workspaceId: "1", workspaceEpoch: "2" },
        onPreviewWorkspaceFile: (taskId, path, opener) =>
          opened.push([taskId, path, opener.textContent]),
      },
    ),
  );

  const report = screen.getAllByRole("button", {
    name: "Preview p0-file-report.txt",
  });
  assert.deepEqual(
    report.map((link) => link.textContent),
    ["p0-file-report.txt", "report again"],
  );
  for (const link of report) fireEvent.click(link);
  fireEvent.click(
    screen.getByRole("button", { name: "Preview p0-file-manifest.csv" }),
  );
  fireEvent.click(
    screen.getByRole("button", { name: "Preview notes/qa preview.txt" }),
  );
  assert.deepEqual(opened, [
    ["3", "p0-file-report.txt", "p0-file-report.txt"],
    ["3", "p0-file-report.txt", "report again"],
    ["3", "p0-file-manifest.csv", "p0-file-manifest.csv"],
    ["3", "notes/qa preview.txt", "QA preview"],
  ]);

  const hosts = screen.getByRole("link", { name: "hosts" });
  assert.equal(hosts.getAttribute("aria-disabled"), "true");
  assert.equal(hosts.tabIndex, 0);
  assert.equal(hosts.hasAttribute("href"), false);
  assert.equal(
    document.getElementById(hosts.getAttribute("aria-describedby")).textContent,
    "Can't open: outside the current workspace /etc/hosts",
  );
  fireEvent.click(hosts);
  assert.equal(opened.length, 4);
  await user.hover(hosts);
  await waitFor(() =>
    assert.equal(
      document.querySelector("[data-base-ui-portal]")?.textContent,
      "Can't open: outside the current workspace/etc/hosts",
    ),
  );
});

test("a file link opens the menu of the file it names", async () => {
  const asked = [];
  const previewed = [];
  const handler = {
    connected: true,
    canReference: true,
    perform: async (file, action) => {
      asked.push([file.target, file.displayPath, action]);
      return null;
    },
  };
  render(
    createElement(
      FileMenuProvider,
      { value: handler },
      taskContentElement(
        task({
          currentRunId: "9",
          runs: [
            linkedRun(
              [
                "The report is p0-file-report.txt, see `p0-file-report.txt`",
                "[sheet](notes/p0-file-manifest.csv)",
                "[hosts](/etc/hosts) [site](https://example.com/)",
              ].join("\n\n"),
              [reportReference],
            ),
          ],
        }),
        "1",
        {
          workspaceRoot: "/Users/me/ws",
          workspaceIdentity: { workspaceId: "1", workspaceEpoch: "2" },
          webLink: { failedLabel: "failed", onOpen: async () => true },
          onPreviewWorkspaceFile: (...args) => previewed.push(args),
        },
      ),
    ),
  );
  const reference = [
    {
      kind: "reference",
      taskId: "3",
      runId: "9",
      fileReferenceId: reportReference.id,
    },
    "p0-file-report.txt",
    "reveal",
  ];
  const links = [
    ...screen
      .getAllByRole("button", { name: "Preview p0-file-report.txt" })
      .map((link) => [link, reference]),
    [
      screen.getByRole("button", {
        name: "Preview notes/p0-file-manifest.csv",
      }),
      [
        {
          kind: "workspace",
          taskId: "3",
          workspaceId: "1",
          workspaceEpoch: "2",
          path: "notes/p0-file-manifest.csv",
        },
        "notes/p0-file-manifest.csv",
        "reveal",
      ],
    ],
  ];
  assert.equal(links.length, 3);
  for (const [link, expected] of links) {
    assert.equal(link.getAttribute("aria-keyshortcuts"), "Shift+F10");
    await act(async () => fireEvent.keyDown(link, { key: "ContextMenu" }));
    const menu = await screen.findByRole("menu", { name: "File actions" });
    assert.deepEqual(
      within(menu)
        .getAllByRole("menuitem")
        .map((item) => item.textContent),
      [
        "Open in default app",
        "Open folder",
        "Reference in conversation",
        "Copy path",
        "Save as…",
      ],
    );
    await act(async () =>
      fireEvent.click(
        within(menu).getByRole("menuitem", { name: "Open folder" }),
      ),
    );
    await waitFor(() => assert.ok(!screen.queryByRole("menu")));
    assert.deepEqual(asked.at(-1), expected);
  }
  // Neither what cannot be opened nor the web has a file to act on.
  for (const name of ["hosts", "site"]) {
    const link = screen.getByRole("link", { name });
    fireEvent.contextMenu(link);
    assert.equal(link.hasAttribute("aria-keyshortcuts"), false);
    assert.ok(!screen.queryByRole("menu"));
  }
  assert.equal(asked.length, 3);
  assert.deepEqual(previewed, []);
});

const renamedOutputs = JSON.parse(
  readFileSync(
    new URL(
      "../frontend/src/contracts/__fixtures__/renamed-outputs.fixture",
      import.meta.url,
    ),
    "utf8",
  ),
);

/** Clicks each named link of a reply and asks its menu to save the file. */
async function useReplyLinks(run, names) {
  const used = [];
  const props = {
    workspaceRoot: "/Users/me/ws",
    workspaceIdentity: { workspaceId: "1", workspaceEpoch: "2" },
    onPreviewWorkspaceFile: (_taskId, path) => used.push(path),
  };
  const handler = {
    connected: true,
    canReference: true,
    perform: async (file) => {
      used.push([file.target.kind, file.target.outputId, file.displayPath]);
      return null;
    },
  };
  render(
    createElement(
      FileMenuProvider,
      { value: handler },
      taskContentElement(task({ currentRunId: "9", runs: [run] }), "1", props),
    ),
  );
  for (const name of names) {
    const link = within(document.querySelector(".agent-response")).getByText(
      name,
    );
    fireEvent.click(link);
    await act(async () => fireEvent.contextMenu(link));
    const menu = await screen.findByRole("menu", { name: "File actions" });
    await act(async () =>
      fireEvent.click(within(menu).getByRole("menuitem", { name: "Save as…" })),
    );
    await waitFor(() => assert.ok(!screen.queryByRole("menu")));
  }
  return used;
}

test("a link opens and saves the output its reply knew by that name, whatever has the name now", async () => {
  // report.md became report-v1.md in one later turn, and in the next
  // report-v2.md became report.md.
  const [first, second] = renamedOutputs["7"];
  const used = await useReplyLinks(
    {
      ...linkedRun("The first is `report.md`, the other [v2](report-v2.md).", [
        { id: "ref", title: "report.md", displayPath: "report.md" },
      ]),
      // Another file is report.md now, whichever is listed first.
      outputs: [second, first],
    },
    ["report.md", "v2"],
  );
  assert.deepEqual(used, [
    "report-v1.md",
    ["output", first.id, "report-v1.md"],
    "report.md",
    ["output", second.id, "report.md"],
  ]);
});

test("a link to a new file under the name an output had earlier in the turn opens the new file", async () => {
  // The turn renamed quote.md to quote-a.md, wrote another quote.md and
  // showed only the first.
  const [{ replyPath: _, ...output }] = renamedOutputs["7"];
  const used = await useReplyLinks(
    {
      ...linkedRun("[new](quote.md) [renamed](quote-a.md)"),
      outputs: [{ ...output, displayPath: "quote-a.md" }],
    },
    ["new", "renamed"],
  );
  assert.deepEqual(used, [
    "quote.md",
    ["workspace", undefined, "quote.md"],
    "quote-a.md",
    ["output", output.id, "quote-a.md"],
  ]);
});

test("a link to an output's own path is not taken for another file's short name", async () => {
  // A script wrote report.md, so only the other file has a reference.
  const [output] = renamedOutputs["7"];
  const used = await useReplyLinks(
    {
      ...linkedRun("[report](report.md) and `sub/report.md`", [
        { id: "ref", title: "report.md", displayPath: "sub/report.md" },
      ]),
      outputs: [output],
    },
    ["report", "sub/report.md"],
  );
  assert.deepEqual(used, [
    "report-v1.md",
    ["output", output.id, "report-v1.md"],
    "sub/report.md",
    ["reference", undefined, "sub/report.md"],
  ]);
});

test("Markdown file links follow Workspace availability without remounting output", () => {
  const value = task({
    currentRunId: "9",
    runs: [
      linkedRun(
        "[p0-file-report.txt](p0-file-report.txt) [p0-file-manifest.csv](p0-file-manifest.csv) [绝对](/Users/me/ws/a.txt)",
        [reportReference],
      ),
    ],
  });
  const view = render(
    taskContentElement(value, "1", { workspaceRoot: null }, "zh-CN"),
  );
  const part = view.container.querySelector(".agent-response");
  for (const [name, target] of [
    ["p0-file-report.txt", "p0-file-report.txt"],
    ["p0-file-manifest.csv", "p0-file-manifest.csv"],
    ["绝对", "/Users/me/ws/a.txt"],
  ]) {
    const link = screen.getByRole("link", { name });
    assert.equal(
      document.getElementById(link.getAttribute("aria-describedby"))
        .textContent,
      `无法打开：当前工作区不可用 ${target}`,
    );
  }

  const workspaceOpened = [];
  view.rerender(
    taskContentElement(
      value,
      "2",
      {
        workspaceRoot: "/Users/me/ws",
        workspaceIdentity: { workspaceId: "1", workspaceEpoch: "2" },
        onPreviewWorkspaceFile: (taskId, path) =>
          workspaceOpened.push([taskId, path]),
      },
      "zh-CN",
    ),
  );
  assert.equal(view.container.querySelector(".agent-response"), part);
  assert.equal(screen.queryByRole("link"), null);
  for (const name of ["p0-file-report.txt", "p0-file-manifest.csv", "a.txt"])
    fireEvent.click(screen.getByRole("button", { name: `预览 ${name}` }));
  assert.deepEqual(workspaceOpened, [
    ["3", "p0-file-report.txt"],
    ["3", "p0-file-manifest.csv"],
    ["3", "a.txt"],
  ]);
});

test("a running group reads its records only while it is open, at the throttled rate", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const activeRun = (progress) =>
    run({
      phase: "running",
      terminal: null,
      activity: { kind: "executing_tools", inFlight: "1" },
      output: { ...run().output, response: "", responseKind: null },
      tools: [
        technicalTool({
          presentation: { kind: "read", target: "package.json" },
        }),
        technicalTool({
          id: "tool-2",
          order: "2",
          name: "Bash",
          bash: { description: "npm test", result: null },
          progress,
          state: "running",
          elapsedMs: "0",
        }),
      ],
    });
  let current = activeRun("");
  const reads = [];
  const loadRunTools = async (...request) => {
    reads.push(request);
    return runToolsLoaderFor([current])(...request);
  };
  const runToolsCache = runToolsCacheFor(null);
  const element = (revision) =>
    taskContentElement(
      task({ currentRunId: "9", currentRunPhase: "running", runs: [current] }),
      revision,
      { runToolsCache, loadRunTools },
    );
  const view = render(element("1"));
  await act(async () => {});
  // What it does now reads in the group itself, in one line.
  const header = screen.getByRole("button", { name: "npm test" });
  assert.equal(header.getAttribute("aria-expanded"), "false");
  assert.ok(document.querySelector(".run-stage") === null);
  assert.equal(reads.length, 0);

  // Opening the group reads its calls, the running one by action and object.
  await user.click(header);
  assert.equal(header.getAttribute("aria-expanded"), "true");
  const group = document.querySelector(".run-process-group");
  const rows = await waitFor(() => {
    const items = group.querySelectorAll(".run-steps li");
    assert.equal(items.length, 2);
    return items;
  });
  assert.ok(within(rows[0]).getByText("Read package.json"));
  assert.equal(rows[1].dataset.state, "running");
  assert.ok(within(rows[1]).getByText("npm test"));
  assert.equal(reads.length, 1);

  // A newer revision waits out the refresh interval, keeping the rows.
  current = activeRun("12 tests passed so far");
  view.rerender(element("2"));
  await act(async () => {});
  assert.equal(reads.length, 1);
  assert.equal(group.querySelectorAll(".run-steps li").length, 2);
  await waitFor(() => assert.equal(reads.length, 2), {
    timeout: processGroupRefreshMs * 4,
  });

  // A closed group stops reading.
  await user.click(header);
  assert.equal(header.getAttribute("aria-expanded"), "false");
  assert.ok(!group.querySelector(".run-steps"));
  current = activeRun("24 tests passed so far");
  view.rerender(element("3"));
  await act(
    () =>
      new Promise((resolve) => setTimeout(resolve, processGroupRefreshMs * 2)),
  );
  assert.equal(reads.length, 2);
});

test("discarded provisional output disappears on the next Snapshot revision", () => {
  const activeRun = run({
    phase: "running",
    terminal: null,
    activity: { kind: "writing_response" },
    output: {
      commentary: [],
      response: "",
      responseKind: null,
      provisional: "This segment may be discarded",
      redacted: false,
      provisionalRedacted: false,
    },
  });
  const activeTask = task({
    currentRunId: "9",
    currentRunPhase: "running",
    runs: [activeRun],
  });
  const view = render(taskContentElement(activeTask));
  assert.ok(screen.getByText("This segment may be discarded"));

  view.rerender(
    taskContentElement(
      {
        ...activeTask,
        runs: [
          {
            ...activeRun,
            activity: { kind: "waiting_model" },
            output: { ...activeRun.output, provisional: "" },
          },
        ],
      },
      "2",
    ),
  );
  assert.equal(screen.queryByText("This segment may be discarded"), null);
  assert.equal(document.querySelector(".run-stage").textContent, "Working");
});

test("a completed group reads its records only once it is opened", async () => {
  let reads = 0;
  const value = task({
    approvalMode: "auto_review",
    runs: [
      run({
        tools: [
          technicalTool({
            name: "Read",
            presentation: { kind: "read", target: "src/main.zig" },
            input: "private input",
            content: "private result",
          }),
        ],
      }),
    ],
  });
  const view = render(
    taskContentElement(value, "1", {
      runToolsCache: runToolsCacheFor(null),
      loadRunTools: async (...request) => {
        reads += 1;
        return runToolsLoaderFor(value.runs)(...request);
      },
    }),
  );

  fireEvent.click(screen.getByRole("button", { name: /^Completed/ }));
  const group = view.container.querySelector(".run-process-group");
  assert.equal(group.textContent, "Read main.zig");
  assert.ok(group.querySelector(".run-steps") === null);
  assert.equal(reads, 0);
  fireEvent.click(groupToggle());
  await waitFor(() =>
    assert.equal(group.querySelectorAll(".run-steps li").length, 1),
  );
  assert.equal(reads, 1);
  assert.doesNotMatch(group.textContent, /private input|private result/);
});

test("failure disclosures expand independently and survive Work process collapse", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const value = task({
    runs: [
      run({
        tools: [
          technicalTool({
            id: "read-1",
            name: "Read",
            state: "failed",
            isError: true,
            errorDetail: "Read was rejected",
            content: "read result",
          }),
          technicalTool({
            id: "bash-1",
            order: "2",
            name: "Bash",
            state: "failed",
            isError: true,
            errorDetail: "Command returned an error",
            content: "bash result",
          }),
        ],
      }),
    ],
  });

  render(taskContentElement(value));
  const process = screen.getByRole("button", { name: /^Completed/ });
  await user.click(process);
  await user.click(groupToggle());
  await user.click(
    screen.getByRole("button", { name: "Show or hide details for Read" }),
  );
  await user.click(
    screen.getByRole("button", {
      name: "Show or hide details for Run a command",
    }),
  );
  assert.ok(screen.getByRole("region", { name: "Details for Read" }));
  assert.ok(screen.getByRole("region", { name: "Details for Run a command" }));

  await user.click(process);
  assert.equal(
    screen.queryByRole("region", { name: "Details for Read" }),
    null,
  );
  await user.click(process);
  assert.ok(screen.getByRole("region", { name: "Details for Read" }));
  assert.ok(screen.getByRole("region", { name: "Details for Run a command" }));
});

test("a finished group says what succeeded and that it stopped on a failure, whose reason opens with it", () => {
  const value = task({
    approvalMode: "auto_review",
    runs: [
      run({
        tools: [
          technicalTool({
            name: "Read",
            progress: "Read routine workspace config",
          }),
          technicalTool({
            id: "tool-2",
            order: "2",
            name: "Bash",
            state: "failed",
            isError: true,
            errorDetail: "Could not access build output",
          }),
        ],
      }),
    ],
  });

  const view = render(taskContentElement(value));
  assert.equal(view.container.querySelector(".run-process-group"), null);
  fireEvent.click(screen.getByRole("button", { name: /^Completed/ }));
  const group = view.container.querySelector(".run-process-group");
  assert.equal(group.closest(".run-reading-flow").dataset.active, "false");
  // The answer came after it, so nothing more shows unasked.
  assert.equal(group.textContent, "1 file read · Run a command: didn't work");
  fireEvent.click(groupToggle());
  assert.ok(within(group).getByText("Could not access build output"));
  assert.equal(group.querySelectorAll(".run-steps li").length, 2);
});

test("a turn that ended on a failed or unfinished call says why without being asked, and one that went on does not", () => {
  const failedCall = technicalTool({
    id: "tool-2",
    order: "2",
    name: "Bash",
    state: "failed",
    isError: true,
    errorDetail: "Could not access build output",
  });
  const ended = (phase, tools) =>
    render(
      taskContentElement(
        task({
          runs: [
            run({
              phase,
              terminal: terminal(phase),
              output: { ...run().output, response: "", responseKind: null },
              tools: [technicalTool({ progress: "Routine" }), ...tools],
            }),
          ],
        }),
      ),
    );
  for (const phase of ["stopped", "failed", "interrupted"]) {
    ended(phase, [failedCall]);
    // The failed call alone, with its reason; the group stays closed.
    assert.equal(document.querySelectorAll(".run-steps li").length, 1);
    assert.ok(screen.getByText("Could not access build output"));
    assert.equal(groupToggle().getAttribute("aria-expanded"), "false");
    cleanup();
    ended(phase, [
      failedCall,
      technicalTool({ id: "tool-3", order: "3", name: "Bash" }),
    ]);
    assert.ok(document.querySelector(".run-steps") === null);
    assert.doesNotMatch(document.body.textContent, /didn't work/);
    cleanup();
    ended(phase, [{ ...failedCall, state: "running", isError: false }]);
    // The line says what stood, the step below it what did not end.
    assert.equal(groupToggle().parentElement.textContent, "1 file read");
    assert.equal(document.querySelectorAll(".run-steps li").length, 1);
    assert.ok(screen.getByText("Unfinished"));
    cleanup();
  }
});

test("completed process summaries keep their disclosure state across revisions and Task switches", () => {
  const first = task({
    id: "task-a",
    runs: [run({ tools: [technicalTool()] })],
  });
  const view = render(taskContentElement(first));
  const getDisclosure = () =>
    screen.getByRole("button", { name: /^Completed/ });
  assert.equal(getDisclosure().getAttribute("aria-expanded"), "false");
  fireEvent.click(getDisclosure());
  assert.equal(getDisclosure().getAttribute("aria-expanded"), "true");

  view.rerender(
    taskContentElement(
      {
        ...first,
        runs: [
          {
            ...first.runs[0],
            output: {
              ...first.runs[0].output,
              commentary: ["Checked the workspace"],
            },
          },
        ],
      },
      "2",
    ),
  );
  assert.equal(getDisclosure().getAttribute("aria-expanded"), "true");
  assert.ok(screen.getByText("Checked the workspace"));

  view.rerender(taskContentElement(task({ id: "task-b" }), "3"));
  assert.equal(screen.queryByRole("button", { name: /^Completed/ }), null);
  view.rerender(taskContentElement(first, "4"));
  assert.equal(getDisclosure().getAttribute("aria-expanded"), "true");
});

test("a successful terminal folds commentary and tools before the final response", () => {
  const activeRun = run({
    phase: "running",
    terminal: null,
    activity: { kind: "writing_response" },
    output: {
      commentary: ["Working through the task"],
      response: "",
      responseKind: null,
      provisional: "",
      redacted: false,
      provisionalRedacted: false,
    },
    tools: [technicalTool({ state: "running", elapsedMs: "0" })],
  });
  const active = task({
    currentRunId: "9",
    currentRunPhase: "running",
    runs: [activeRun],
  });
  const view = render(taskContentElement(active));
  const completed = task({
    runs: [
      {
        ...activeRun,
        phase: "completed",
        activity: null,
        terminal: terminal(),
        output: {
          ...activeRun.output,
          response: "Final response",
          responseKind: "final",
        },
        tools: [technicalTool()],
      },
    ],
  });
  view.rerender(taskContentElement(completed, "2"));
  assert.equal(
    screen
      .getByRole("button", { name: /^Completed/ })
      .getAttribute("aria-expanded"),
    "false",
  );
  assert.equal(screen.queryByText("Working through the task"), null);
  assert.ok(screen.getByText("Final response"));
  assert.equal(
    document.querySelector(".message-info-bar[data-role=assistant]")
      .parentElement,
    screen.getByText("Final response").closest(".run-assistant-output"),
  );
});

test("terminal transition preserves an explicitly expanded failure detail", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const activeRun = run({
    phase: "running",
    terminal: null,
    activity: { kind: "executing_tools", inFlight: "1" },
    tools: [
      technicalTool({
        state: "running",
        elapsedMs: "0",
        input: "live evidence",
      }),
    ],
  });
  const view = render(
    taskContentElement(
      task({
        currentRunId: "9",
        currentRunPhase: "running",
        runs: [activeRun],
      }),
    ),
  );
  await user.click(groupToggle());
  await user.click(
    screen.getByRole("button", { name: "Show or hide details for Read" }),
  );
  assert.ok(screen.getByText("live evidence"));

  view.rerender(
    taskContentElement(
      task({
        runs: [
          {
            ...activeRun,
            phase: "completed",
            activity: null,
            terminal: terminal(),
            output: {
              ...activeRun.output,
              response: "Done",
              responseKind: "final",
            },
            tools: [
              technicalTool({
                state: "failed",
                isError: true,
                content: "recorded evidence",
                elapsedMs: "12",
              }),
            ],
          },
        ],
      }),
      "2",
    ),
  );
  // What was opened stays open; the finished record arrives with the next
  // page read.
  assert.equal(groupToggle().getAttribute("aria-expanded"), "true");
  assert.ok(await screen.findByText("recorded evidence"));
  assert.ok(screen.getByRole("region", { name: "Details for Read" }));
});

test("a reply looks the same from its first word to its end, apart from commentary", () => {
  const response = [
    "已完成 **Report**。",
    "时间：周一\n地点：三楼",
    "## 结果",
    "**说明**",
    "| 名称 | 描述 |\n| --- | --- |\n| A | B |",
    "1. Parent\n   - Child with `code`",
  ].join("\n\n");
  const classNames = new Set();
  for (const disposition of ["provisional", "final", "partial"]) {
    const arriving = disposition === "provisional";
    const output = {
      ...run().output,
      commentary: ["## Progress"],
      ...(arriving
        ? { response: "", responseKind: null, provisional: response }
        : { response, responseKind: disposition }),
    };
    const view = render(
      taskContentElement(
        arriving
          ? task({
              currentRunId: "9",
              currentRunPhase: "running",
              runs: [
                run({
                  phase: "running",
                  terminal: null,
                  activity: { kind: "writing_response" },
                  output,
                }),
              ],
            })
          : task({ runs: [run({ output })] }),
      ),
    );
    if (arriving)
      assert.equal(
        view.container.querySelectorAll(
          ".run-commentary-item:not(.agent-response)",
        ).length,
        1,
      );
    const replies = view.container.querySelectorAll(
      ".run-assistant-output .ai-markdown.agent-response",
    );
    assert.equal(replies.length, 1);
    const reply = replies[0];
    assert.equal(reply.dataset.outputDisposition, disposition);
    classNames.add(reply.className);
    assert.equal(
      reply.querySelector(":scope > p:first-child").textContent,
      "已完成 Report。",
    );
    assert.equal(reply.querySelectorAll(":scope > p > br").length, 1);
    assert.equal(reply.querySelector(":scope > h2").textContent, "结果");
    assert.ok(reply.querySelector(":scope > p + table th"));
    assert.equal(
      reply.querySelector(":scope > ol > li > ul > li code").textContent,
      "code",
    );
    assert.equal(reply.querySelector(".message-info-bar"), null);
    cleanup();
  }
  assert.equal(classNames.size, 1);
});

test("reply metadata closes its reply before a later user interjection", () => {
  for (const responseKind of ["final", "partial"]) {
    const value = task({
      runs: [
        run({
          finishedAtUnixMs: String(Date.now() - 120_000),
          output: {
            ...run().output,
            commentary: ["Earlier explanation"],
            response: "Here is the answer",
            responseKind,
          },
          additionalInputs: [
            {
              id: "later-input",
              afterOutputCount: 2,
              operationId: "follow-up",
              text: "Generate a starry sky",
              redacted: false,
              sequence: 1,
              adoptedTurn: null,
              order: null,
              state: "unadopted",
            },
          ],
          tools: [technicalTool()],
        }),
      ],
    });
    const view = render(taskContentElement(value));
    const response = screen.getByText("Here is the answer");
    const message = response.closest(".run-assistant-output");
    const footer = view.container.querySelector(
      ".message-info-bar[data-role=assistant]",
    );
    const laterInput = screen.getByText("Generate a starry sky");
    const notice = view.container.querySelector(
      ".run-terminal-feedback .ai-activity",
    );
    if (responseKind === "final") {
      assert.ok(notice === null);
      assert.ok(footer.parentElement === message, "in the answer's message");
      assert.ok(message.lastElementChild === footer, "its last line");
    } else {
      // A partial answer's notice reads under it, and the bar after both.
      assert.ok(footer.closest(".ai-message") === null, "below the answer");
      assert.ok(
        notice.compareDocumentPosition(footer) &
          dom.window.Node.DOCUMENT_POSITION_FOLLOWING,
      );
    }
    assert.ok(footer.querySelector("time"));
    assert.equal(
      within(footer).getAllByRole("button", { name: "Copy response" }).length,
      1,
    );
    assert.ok(
      footer.compareDocumentPosition(laterInput) &
        dom.window.Node.DOCUMENT_POSITION_FOLLOWING,
    );
    assert.equal(
      view.container.querySelectorAll(".message-info-bar[data-role=assistant]")
        .length,
      1,
    );
    cleanup();
  }
});

/** An output of an earlier turn, which no later reply shows. */
const earlierOutput = {
  id: "0e".repeat(16),
  displayPath: "earlier.txt",
  sizeBytes: "8",
  redacted: false,
  runId: "2",
};

test("completed replies link to all outputs below their files, even for a single output", () => {
  const file = {
    id: "output-1",
    displayPath: "result.png",
    redacted: false,
    sizeBytes: "16",
    open: "default_app",
  };
  const completed = run({ outputs: [file], tools: [technicalTool()] });
  const value = task({
    runs: [completed],
    conversationOutputs: [earlierOutput, { ...file, runId: completed.id }],
  });
  const options = { outputsEnabled: true, onShowOutputs() {} };
  const alone = render(
    taskContentElement(
      { ...value, conversationOutputs: value.conversationOutputs.slice(1) },
      "1",
      options,
    ),
  );
  assert.ok(alone.container.querySelector("[data-output-id]"));
  assert.equal(
    alone.container.querySelector(".run-outputs-link")?.textContent,
    "View all outputs (1)",
  );
  cleanup();
  // A working turn has no link, whatever came before it.
  const working = render(
    taskContentElement(
      {
        ...value,
        currentRunId: completed.id,
        currentRunPhase: "running",
        runs: [
          {
            ...completed,
            phase: "running",
            terminal: null,
            activity: { kind: "waiting_model" },
          },
        ],
      },
      "1",
      options,
    ),
  );
  assert.ok(working.container.querySelector("[data-output-id]"));
  assert.ok(working.container.querySelector(".run-outputs-link") === null);
  cleanup();
  const view = render(taskContentElement(value, "1", options));
  const entry = view.container.querySelector(".run-outputs-link");
  const info = view.container.querySelector(
    '.message-info-bar[data-role="assistant"]',
  );
  const details = view.container.querySelector(".run-process-fold");
  assert.ok(entry);
  assert.equal(entry.textContent, "View all outputs (2)");
  assert.equal(info.previousElementSibling, entry);
  assert.ok(entry.previousElementSibling?.querySelector("[data-output-id]"));
  assert.ok(
    details.compareDocumentPosition(info) &
      dom.window.Node.DOCUMENT_POSITION_FOLLOWING,
  );
  assert.equal(view.container.querySelectorAll(".run-outputs-entry").length, 0);

  const emptyReply = {
    ...completed,
    output: { ...completed.output, response: "" },
  };
  view.rerender(
    taskContentElement({ ...value, runs: [emptyReply] }, "2", options),
  );
  assert.equal(view.container.querySelectorAll(".run-outputs-link").length, 1);
  assert.equal(view.container.querySelectorAll(".run-outputs-entry").length, 0);
  const outputLink = view.container.querySelector(".run-outputs-link");
  const metadata = view.container.querySelector(
    '.message-info-bar[data-role="assistant"]',
  );
  assert.ok(
    outputLink.compareDocumentPosition(metadata) &
      Node.DOCUMENT_POSITION_FOLLOWING,
  );
  assert.equal(
    metadata.querySelector(".message-info-model").textContent,
    "fixture-model",
  );
  assert.equal(metadata.querySelector(".message-info-copy"), null);
});

/**
 * A finished reply with a file and the Host's list link, then a message
 * queued after it and an interjection it never took in.
 */
function finishedReplyWithLaterMessages() {
  const file = {
    id: "output-1",
    displayPath: "result.png",
    redacted: false,
    sizeBytes: "16",
    open: "default_app",
  };
  const finished = run({
    outputs: [file],
    tools: [technicalTool()],
    finishedAtUnixMs: String(Date.UTC(2026, 8, 11, 10, 25)),
    additionalInputs: [
      {
        id: "1",
        afterOutputCount: 1,
        operationId: "not-taken-in",
        text: "An interjection it never took in",
        redacted: false,
        sequence: 1,
        adoptedTurn: null,
        order: "6",
        state: "unadopted",
      },
    ],
  });
  return task({
    runs: [finished],
    conversationOutputs: [earlierOutput, { ...file, runId: finished.id }],
    inputSubmissions: [
      {
        submission: {
          operationId: "queued-after",
          receivedAtUnixMs: null,
          presentationOrder: "5",
          anchorRunId: finished.id,
          afterOutputCount: 1,
        },
        input: {
          kind: "text",
          text: "Queued after the reply",
          redacted: false,
        },
        state: "waiting",
        reason: null,
      },
    ],
  });
}

/**
 * Compares DOM nodes by identity: a failed deep comparison of jsdom nodes
 * formats whole trees and can run out of memory.
 */
function assertNodes(actual, expected, message) {
  assert.ok(
    actual.length === expected.length &&
      actual.every((node, index) => node === expected[index]),
    message,
  );
}

/** Asserts each node reads after the one before it. */
function assertReadingOrder(...nodes) {
  for (const [index, node] of nodes.entries()) {
    assert.ok(node, `reading item ${index}`);
    if (index > 0)
      assert.ok(
        nodes[index - 1].compareDocumentPosition(node) &
          Node.DOCUMENT_POSITION_FOLLOWING,
        `reading item ${index} follows item ${index - 1}`,
      );
  }
}

for (const [card, label] of [
  ["MCP installation", "Installing GitHub"],
  ["Office request", "Office component"],
]) {
  test(`a finished reply's ${card} card reads above its status bar, and later messages below it`, () => {
    const value = finishedReplyWithLaterMessages();
    const renderRunSupplement = ({ runId }) =>
      runId === "9"
        ? createElement("section", { "aria-label": label }, label)
        : null;
    const view = render(
      taskContentElement(value, "1", {
        outputsEnabled: true,
        onShowOutputs() {},
        renderRunSupplement,
      }),
    );
    const flow = view.container.querySelector(
      '[data-run-id="9"] .run-reading-flow',
    );
    const bar = flow.querySelector('.message-info-bar[data-role="assistant"]');
    assertReadingOrder(
      flow.querySelector(".agent-response"),
      flow.querySelector("[data-output-id]"),
      flow.querySelector(".run-outputs-link"),
      screen.getByRole("region", { name: label }),
      bar,
      screen.getByText("Queued after the reply"),
      screen.getByText("An interjection it never took in"),
    );
    // The bar left the reply's last message and still names its finish.
    assertNodes([bar.parentElement], [flow], "the bar reads in the flow");
    assert.ok(bar.closest(".ai-message") === null, "outside every message");
    const reply = flow
      .querySelector(".run-outputs-link")
      .closest(".ai-message");
    assert.equal(reply.dataset.responseInfo, "below");
    assert.ok(reply.querySelector(".message-info-bar") === null);
    assert.ok(bar.querySelector(".message-info-copy"));
    assert.ok(bar.querySelector("time"));
    assert.equal(
      bar.querySelector(".message-info-model").textContent,
      "fixture-model",
    );
    // Nothing of this reply reads after its bar.
    for (const node of flow.querySelectorAll(
      ".agent-response, [data-output-id], .run-outputs-link, section[aria-label]",
    ))
      assert.ok(
        node.compareDocumentPosition(bar) & Node.DOCUMENT_POSITION_FOLLOWING,
      );
  });
}

test("a finished reply with nothing supplementing it keeps its status bar in its last message", () => {
  const value = finishedReplyWithLaterMessages();
  const options = { outputsEnabled: true, onShowOutputs() {} };
  const without = render(taskContentElement(value, "1", options)).container
    .innerHTML;
  cleanup();
  const view = render(
    taskContentElement(value, "1", {
      ...options,
      renderRunSupplement: () => null,
    }),
  );
  // React numbers the ids it generates across roots.
  const ids = (html) => html.replace(/_r_[0-9a-z]+_/g, "_r_");
  assert.equal(ids(view.container.innerHTML), ids(without));
  const flow = view.container.querySelector(".run-reading-flow");
  const bar = flow.querySelector('.message-info-bar[data-role="assistant"]');
  const link = flow.querySelector(".run-outputs-link");
  assertNodes(
    [bar.previousElementSibling, bar.parentElement],
    [link, link.closest(".ai-message")],
    "the bar stays under the link, in the reply's last message",
  );
  assert.ok(flow.querySelector("[data-response-info]") === null);
  assertReadingOrder(bar, screen.getByText("Queued after the reply"));
});

test("a failed reply reads its partial answer, then the failure, then its status bar", () => {
  const value = task({
    runs: [
      run({
        phase: "failed",
        terminal: terminal("failed", "provider_failure"),
        output: {
          ...run().output,
          response: "The partial answer",
          responseKind: "partial",
        },
        finishedAtUnixMs: String(Date.UTC(2026, 8, 11, 10, 25)),
      }),
    ],
  });
  const view = render(taskContentElement(value));
  const flow = view.container.querySelector(".run-reading-flow");
  const notice = flow.querySelector(".run-terminal-feedback");
  const bar = flow.querySelector('.message-info-bar[data-role="assistant"]');
  assertReadingOrder(
    screen.getByText("The partial answer"),
    notice.querySelector(".ai-activity"),
    bar,
  );
  assertNodes(
    [bar.parentElement, bar.previousElementSibling, bar.nextElementSibling],
    [flow, notice, null],
    "the bar closes the flow, right under the failure",
  );
  assert.ok(bar.querySelector(".message-info-copy"));
  const answer = screen.getByText("The partial answer").closest(".ai-message");
  assert.equal(answer.dataset.responseInfo, "below");
  assert.ok(answer.querySelector(".message-info-bar") === null);
});

test("a reply the model no longer remembers reads that note above its status bar", () => {
  const value = task({
    runs: [
      run({
        phase: "failed",
        terminal: terminal("failed", "provider_failure"),
        conversationCoverage: "excluded",
        forgotten: true,
        output: { ...run().output, response: "", responseKind: null },
      }),
    ],
  });
  const view = render(taskContentElement(value));
  const flow = view.container.querySelector(".run-reading-flow");
  const bar = flow.querySelector('.message-info-bar[data-role="assistant"]');
  assertReadingOrder(
    flow.querySelector(".run-terminal-feedback .ai-activity"),
    flow.querySelector(".run-conversation-coverage-notice"),
    bar,
  );
  assert.ok(bar.nextElementSibling === null, "the bar closes the flow");
});

/**
 * The status bar's hover and focus rules from the stylesheet, with each
 * state as an attribute the test sets on a node and its ancestors.
 */
async function infoBarRevealSelectors() {
  const stylesheet = await readFile("frontend/src/index.css", "utf8");
  const rule = stylesheet.match(
    /(\.message-info-bar\[data-latest="true"\][^{}]+)\{\s*opacity: 1;/,
  );
  assert.ok(rule);
  return rule[1]
    .split(/,\n(?=\S)/)
    .filter((selector) => /:hover|:focus-within/.test(selector))
    .join(",")
    .replaceAll(":hover", "[data-test-hover]")
    .replaceAll(":focus-within", "[data-test-focus]");
}

function revealedBy(container, selectors, target, attribute) {
  const marked = [];
  for (
    let node = target;
    node && node !== container;
    node = node.parentElement
  ) {
    node.setAttribute(attribute, "");
    marked.push(node);
  }
  const revealed = [...container.querySelectorAll(selectors)];
  for (const node of marked) node.removeAttribute(attribute);
  return revealed;
}

test("a status bar below the supplement shows while its reply, its notice or itself is hovered", async () => {
  const selectors = await infoBarRevealSelectors();
  const label = "Installing GitHub";
  const finished = render(
    taskContentElement(finishedReplyWithLaterMessages(), "1", {
      outputsEnabled: true,
      onShowOutputs() {},
      renderRunSupplement: () =>
        createElement("section", { "aria-label": label }, label),
    }),
  );
  const bar = finished.container.querySelector(
    '.message-info-bar[data-role="assistant"]',
  );
  const reply = finished.container.querySelector(
    '.ai-message[data-response-info="below"]',
  );
  const queued = screen
    .getByText("Queued after the reply")
    .closest(".ai-message");
  for (const attribute of ["data-test-hover", "data-test-focus"]) {
    const reveals = (target) =>
      revealedBy(finished.container, selectors, target, attribute);
    assertNodes(reveals(reply), [bar], `${attribute} on the reply`);
    assertNodes(reveals(bar), [bar], `${attribute} on the bar`);
    assertNodes(
      reveals(screen.getByRole("region", { name: label })),
      [],
      `${attribute} on the card`,
    );
    assert.ok(
      !reveals(queued).includes(bar),
      `${attribute} on a later message`,
    );
  }
  cleanup();

  const failed = render(
    taskContentElement(
      task({
        runs: [
          run({
            phase: "failed",
            terminal: terminal("failed", "provider_failure"),
            conversationCoverage: "excluded",
            output: {
              ...run().output,
              response: "The partial answer",
              responseKind: "partial",
            },
          }),
        ],
      }),
    ),
  );
  const failedBar = failed.container.querySelector(
    '.message-info-bar[data-role="assistant"]',
  );
  for (const attribute of ["data-test-hover", "data-test-focus"])
    for (const target of [
      screen.getByText("The partial answer").closest(".ai-message"),
      failed.container.querySelector(".run-terminal-feedback"),
    ])
      assertNodes(
        revealedBy(failed.container, selectors, target, attribute),
        [failedBar],
        `${attribute} on ${target.className}`,
      );
});

test("a reply whose only outputs are images links the Host's list, and one the list does not name does not", () => {
  const picture = (id, presentationOrder) => ({
    id: Buffer.from(id).toString("hex").padEnd(32, "0"),
    displayPath: `generated-images/${id}.png`,
    kind: "image",
    anchor: { afterOutputCount: 1, presentationOrder },
    sizeBytes: "16",
    redacted: false,
  });
  const media = (output) => ({
    outputs: [output],
    tools: [
      technicalTool({
        name: "GenerateImage",
        fileRefs: [
          { id: output.id, title: "", displayPath: output.displayPath },
        ],
      }),
    ],
  });
  const sky = picture("sky", "1");
  const sea = picture("sea", "2");
  const first = run({ id: "1", ...media(sky) });
  const second = run({ id: "2", ...media(sea) });
  const listed = (runId, output) => ({ ...output, runId });
  const options = { outputsEnabled: true, onShowOutputs() {} };
  const view = render(
    taskContentElement(
      task({
        runs: [first, second],
        conversationOutputs: [listed(first.id, sky), listed(second.id, sea)],
      }),
      "1",
      options,
    ),
  );
  const links = () =>
    Array.from(
      view.container.querySelectorAll(".run-outputs-link"),
      (link) => link.closest("[data-run-id]")?.dataset.runId,
    );
  assert.deepEqual(links(), ["1", "2"]);
  assert.equal(
    view.container.querySelector(".run-outputs-link").textContent,
    "View all outputs (2)",
  );
  // A reply with no output of its own links nothing.
  view.rerender(
    taskContentElement(
      task({
        runs: [{ ...first, outputs: [] }, second],
        conversationOutputs: [earlierOutput, listed(second.id, sea)],
      }),
      "2",
      options,
    ),
  );
  assert.deepEqual(links(), ["2"]);
});

test("failed runs without a response show recorded finish time and model below the notice", () => {
  const finishedAt = Date.UTC(2026, 8, 11, 10, 25);
  const failed = {
    phase: "failed",
    terminal: terminal("failed", "provider_failure"),
    output: { ...run().output, response: "", responseKind: null },
  };
  const execution = run().execution;
  const value = task({
    modelIntent: {
      modelRef: { sourceId: "metask", modelId: "next-model" },
      selectionRevision: "1",
      state: "committed",
    },
    runs: [
      run({ id: "1" }),
      run({
        ...failed,
        id: "2",
        execution: { ...execution, model: "" },
        finishedAtUnixMs: String(finishedAt),
      }),
      run({
        ...failed,
        id: "3",
        execution: { ...execution, model: "older-failed-model" },
        finishedAtUnixMs: null,
      }),
      run({
        ...failed,
        id: "4",
        execution: { ...execution, model: "latest-failed-model" },
        finishedAtUnixMs: String(finishedAt),
      }),
      run({
        ...failed,
        id: "5",
        execution: { ...execution, model: "" },
        finishedAtUnixMs: null,
      }),
    ],
  });
  const view = render(taskContentElement(value));
  const resultInfo = (id) =>
    view.container.querySelector(
      `[data-run-id="${id}"] .message-info-bar[data-role="assistant"]`,
    );
  const timeOnly = resultInfo("2");
  const modelOnly = resultInfo("3");
  const latest = resultInfo("4");
  const notice = view.container.querySelector(
    '[data-run-id="4"] .run-terminal-feedback',
  );
  assert.equal(latest.previousElementSibling, notice);
  assert.ok(notice.querySelector(".ai-activity"));
  assert.equal(latest.dataset.latest, "true");
  assert.equal(resultInfo("1").dataset.latest, "false");
  assert.equal(resultInfo("5"), null);
  assert.equal(
    latest.querySelector("time").dateTime,
    new Date(finishedAt).toISOString(),
  );
  assert.equal(
    latest.querySelector(".message-info-model").textContent,
    "latest-failed-model",
  );
  assert.ok(timeOnly.querySelector("time"));
  assert.equal(timeOnly.querySelector(".message-info-model"), null);
  assert.equal(modelOnly.querySelector("time"), null);
  assert.equal(
    modelOnly.querySelector(".message-info-model").textContent,
    "older-failed-model",
  );
  assert.equal(modelOnly.querySelector(".message-info-metadata").tabIndex, 0);
  for (const footer of [timeOnly, modelOnly, latest]) {
    assert.equal(footer.querySelector(".message-info-copy"), null);
  }
});

test("reply footer uses the product tooltip for the finished time", async (context) => {
  const user = userEvent.setup({ document: dom.window.document });
  const finishedAt = new Date(2026, 8, 11, 10, 25).getTime();
  context.mock.method(Date, "now", () => finishedAt + 4 * 24 * 60 * 60 * 1000);
  const view = render(
    taskContentElement(
      task({ runs: [run({ finishedAtUnixMs: String(finishedAt) })] }),
    ),
  );
  const footer = view.container.querySelector(
    ".message-info-bar[data-role=assistant]",
  );
  assert.equal(footer.children[0].tagName, "BUTTON");
  assert.equal(footer.children[1].className, "message-info-metadata");
  assert.equal(
    footer.querySelector(".message-info-model").textContent,
    "fixture-model",
  );
  assert.equal(footer.querySelector("time").textContent, "4 days ago");
  const time = footer.querySelector("time");
  assert.equal(time.hasAttribute("title"), false);
  assert.equal(time.tabIndex, 0);
  assert.ok(time.getAttribute("aria-label").includes("2026"));

  await user.hover(time);
  await waitFor(() =>
    assert.equal(
      document.querySelector("[data-base-ui-portal]")?.textContent,
      time.getAttribute("aria-label"),
    ),
  );
});

test("reply metadata keeps each Run's actual model when the next-run model changes", () => {
  const value = task({
    modelIntent: {
      modelRef: { sourceId: "metask", modelId: "next-model" },
      selectionRevision: "1",
      state: "committed",
    },
    runs: [
      run({
        id: "1",
        execution: { ...run().execution, model: "first-model" },
        finishedAtUnixMs: String(Date.now() - 120_000),
      }),
      run({
        id: "2",
        execution: { ...run().execution, model: "second-model" },
        output: { ...run().output, responseKind: "partial" },
      }),
    ],
  });
  const view = render(taskContentElement(value));
  const assertModels = () => {
    const footers = view.container.querySelectorAll(
      ".message-info-bar[data-role=assistant]",
    );
    assert.equal(
      footers[0].querySelector(".message-info-model").textContent,
      "first-model",
    );
    assert.equal(
      footers[1].querySelector(".message-info-model").textContent,
      "second-model",
    );
    assert.equal(footers[1].querySelector("time"), null);
    assert.equal(
      view.container.querySelector(
        ".message-info-bar[data-role=user] .message-info-model",
      ),
      null,
    );
    assert.equal(
      view.container.querySelector(".agent-response .message-info-model"),
      null,
    );
  };
  assertModels();
  value.modelIntent.modelRef.modelId = "another-next-model";
  view.rerender(taskContentElement(value, "2"));
  assertModels();
});

test("multimodal input keeps its submission time and offers copy only with text", () => {
  const submitted = new Date("2026-09-11T10:25:00Z");
  const input = {
    kind: "multimodal",
    text: null,
    skill: null,
    attachments: [
      {
        kind: "file",
        displayName: "notes.md",
        sizeBytes: "24",
        redacted: false,
      },
    ],
    redacted: false,
  };
  const value = task({
    runs: [
      run({ id: "1", input, submittedAtUnixMs: String(submitted.getTime()) }),
      run({ id: "2", input: { ...input, text: "Read these notes" } }),
    ],
  });
  const view = render(taskContentElement(value));
  const [attachmentOnly, withText] = view.container.querySelectorAll(
    ".message-info-bar[data-role=user]",
  );
  assert.equal(
    attachmentOnly.querySelector("time").dateTime,
    submitted.toISOString(),
  );
  assert.ok(
    !within(attachmentOnly).queryByRole("button", { name: "Copy input" }),
  );
  assert.ok(within(withText).getByRole("button", { name: "Copy input" }));
});

test("input metadata puts the timestamp before accessible message action icons", async (context) => {
  const user = userEvent.setup({ document: dom.window.document });
  const submittedAt = new Date(2026, 8, 11, 10, 25).getTime();
  context.mock.method(Date, "now", () => submittedAt + 4 * 24 * 60 * 60 * 1000);
  const onEditInput = context.mock.fn(async () => true);
  const text = "Original editable text";
  const view = render(
    taskContentElement(
      task({
        runs: [
          run({
            submittedAtUnixMs: String(submittedAt),
            input: { kind: "text", text, redacted: false },
            editAdmitted: true,
          }),
        ],
      }),
      "1",
      { onEditInput },
    ),
  );
  const metadata = view.container.querySelector(
    ".message-info-bar[data-role=user]",
  );
  assert.equal(metadata.children[0].className, "message-info-metadata");
  assert.equal(metadata.children[1].tagName, "BUTTON");
  assert.equal(metadata.querySelector("time").textContent, "4 days ago");
  assert.ok(screen.getByRole("button", { name: "Copy input" }));
  const edit = within(metadata).getByRole("button", { name: "Edit" });
  assert.equal(metadata.children[2], edit);
  assert.equal(edit.textContent, "");
  assert.ok(edit.querySelector('svg[aria-hidden="true"]'));

  const time = metadata.querySelector("time");
  await user.hover(time);
  await waitFor(() =>
    assert.equal(
      document.querySelector("[data-base-ui-portal]")?.textContent,
      time.getAttribute("aria-label"),
    ),
  );
  await user.unhover(time);
  await user.hover(edit);
  await waitFor(() =>
    assert.ok(
      Array.from(document.querySelectorAll("[data-base-ui-portal]")).some(
        (portal) => portal.textContent === "Edit",
      ),
    ),
  );
  edit.focus();
  await user.keyboard("{Enter}");
  const editor = screen.getByRole("textbox", { name: "Edit" });
  assert.equal(editor.value, text);
  assert.equal(editor.rows, 1);
  assert.ok(document.activeElement === editor);
  assert.equal(editor.selectionStart, text.length);
  assert.equal(editor.selectionEnd, text.length);
  editor.setSelectionRange(1, 1);
  await user.keyboard("X");
  assert.equal(editor.value, `OX${text.slice(1)}`);
  assert.equal(editor.selectionStart, 2);
  const notice = document.getElementById(
    editor.getAttribute("aria-describedby"),
  );
  const surface = editor.closest(".ai-composer");
  assert.equal(surface.nextElementSibling, notice);
  assert.match(
    notice.textContent,
    /Files already created and changes already made are kept/,
  );
  assert.ok(within(surface).getByRole("button", { name: "Send" }));
  await user.click(within(surface).getByRole("button", { name: "Cancel" }));
  assert.equal(screen.queryByRole("textbox", { name: "Edit" }), null);
  assert.ok(screen.getByText(text));
  assert.equal(onEditInput.mock.callCount(), 0);
});

test("a sent message shows what it quotes above its words, and an edit keeps the quotes it is left with", async (context) => {
  const user = userEvent.setup({ document: dom.window.document });
  const onEditInput = context.mock.fn(async () => true);
  const quotes = [
    { source: "assistant", text: "use port 3000" },
    { source: "user", text: "ship it" },
  ];
  const view = render(
    taskContentElement(
      task({
        runs: [
          run({
            input: { kind: "text", quotes, text: "why?", redacted: false },
            editAdmitted: true,
            additionalInputs: [
              {
                submission: null,
                id: "1",
                afterOutputCount: 0,
                operationId: "follow-up",
                quotes: [quotes[1]],
                text: "really?",
                redacted: false,
                sequence: 1,
                adoptedTurn: null,
                order: null,
                state: "adopted",
                transferredToRunId: null,
                continuationReason: null,
              },
            ],
          }),
        ],
      }),
      "1",
      { onEditInput },
    ),
  );
  const shown = [
    ...view.container.querySelectorAll('.ai-message[data-role="user"]'),
  ].map((message) =>
    [
      ...message.querySelectorAll(
        ".message-quote .quote-card-text, .task-input-copy",
      ),
    ].map((node) => node.textContent),
  );
  assert.deepEqual(shown, [
    ["use port 3000", "ship it", "why?"],
    ["ship it", "really?"],
  ]);
  // Quoted and typed text can be quoted again; whose words they are is kept.
  assert.deepEqual(
    [
      ...view.container
        .querySelector('.ai-message[data-role="user"]')
        .querySelectorAll("[data-quote-source]"),
    ].map((node) => node.dataset.quoteSource),
    ["assistant", "user", "user"],
  );

  await user.click(screen.getByRole("button", { name: "Edit" }));
  const editor = screen.getByRole("textbox", { name: "Edit" });
  const form = within(editor.closest("form"));
  assert.equal(form.getAllByRole("listitem").length, 2);
  await user.click(form.getAllByRole("button", { name: "Remove quote" })[0]);
  assert.equal(form.getAllByRole("listitem").length, 1);
  assert.ok(document.activeElement === editor);
  await user.click(form.getByRole("button", { name: "Send" }));
  assert.deepEqual(onEditInput.mock.calls[0].arguments.slice(2), [
    "why?",
    [quotes[1]],
  ]);
});

const waitingInput = (operationId, text, queue = null) => ({
  submission: {
    operationId,
    receivedAtUnixMs: null,
    anchorRunId: null,
    afterOutputCount: 0,
    presentationOrder: null,
  },
  input: { kind: "text", text, redacted: false },
  state: "waiting",
  reason: null,
  queue,
});

test("a message about to begin can be cancelled once it has waited a second, whatever it waits for", (context) => {
  context.mock.timers.enable({ apis: ["setTimeout"] });
  const queue = { phase: "queued", insertBlocker: null, insertNotice: null };
  const cancelled = [];
  const cancel = () => screen.queryByRole("button", { name: "Cancel" });
  const pass = (ms) => act(() => context.mock.timers.tick(ms));
  for (const { name, queued, historyUnconfirmed = false, takeBack } of [
    { name: "a message", queued: queue },
    { name: "an edit", queued: null },
    {
      name: "an edit behind the history",
      queued: null,
      historyUnconfirmed: true,
    },
    {
      name: "a message behind the history",
      queued: queue,
      historyUnconfirmed: true,
      takeBack: true,
    },
  ]) {
    const view = render(
      taskContentElement(
        task({ inputSubmissions: [waitingInput(name, name, queued)] }),
        "1",
        {
          historyUnconfirmed,
          onCancelTurnStart: (operationId) => cancelled.push(operationId),
          // As the App gives them: for a message that stands in the queue.
          renderWaitingActions: (input) =>
            input.queue ? createElement("button", null, "Take back") : null,
        },
      ),
    );
    assert.ok(screen.getByText(name), name);
    pass(999);
    assert.ok(cancel() === null, `${name}: not at once`);
    pass(1);
    if (takeBack) {
      assert.ok(cancel() === null, `${name}: it has buttons of its own`);
      assert.ok(screen.getByRole("button", { name: "Take back" }));
    } else {
      fireEvent.click(cancel());
      assert.equal(cancelled.at(-1), name);
    }
    view.unmount();
  }
  assert.equal(cancelled.length, 3);
});

test("an edit stopped before it begins opens its editor once, and reads in the conversation whenever that is not on screen", async () => {
  const editor = () => screen.queryByRole("textbox", { name: "Edit" });
  const turns = ["8", "9"].map((id) =>
    run({
      id,
      input: { kind: "text", text: `Turn ${id}`, redacted: false },
      editAdmitted: true,
    }),
  );
  const waiting = waitingInput("edit", "Turn 8 as edited");
  const stopped = { ...waiting, state: "cancelled", retryAvailable: true };
  const shown = (record, runs = turns) =>
    task({ runs, inputSubmissions: [record] });
  const sent = () => {
    const memory = createTaskReadingMemory();
    memory.edits.set("3", {
      operationId: "edit",
      runId: "8",
      text: "Turn 8 as edited",
      quotes: [],
    });
    return memory;
  };
  const deleted = [];
  const given = (memory) => ({
    memory,
    onEditInput: async () => true,
    onDeleteInput: (...message) => deleted.push(message),
  });

  // It opens, and stands for the record as long as it is there.
  let memory = sent();
  let view = render(taskContentElement(shown(waiting), "1", given(memory)));
  assert.ok(editor() === null);
  view.rerender(taskContentElement(shown(stopped), "2", given(memory)));
  assert.equal(editor().value, "Turn 8 as edited");
  assert.ok(!screen.queryByText("Stopped"));
  // Its message leaves the page, or an earlier turn loads that it reads in.
  const insertedInto = run({
    id: "7",
    additionalInputs: [
      {
        submission: null,
        id: "1",
        afterOutputCount: 0,
        operationId: "inserted",
        text: "Turn 8",
        redacted: false,
        sequence: 1,
        adoptedTurn: null,
        order: null,
        state: "transferred",
        transferredToRunId: "8",
        continuationReason: null,
      },
    ],
  });
  for (const runs of [turns.slice(1), [insertedInto, ...turns]]) {
    view.rerender(taskContentElement(shown(stopped, runs), "3", given(memory)));
    assert.ok(editor() === null);
    assert.ok(screen.getByText("Stopped"));
  }
  view.unmount();
  view = render(taskContentElement(shown(stopped), "2", given(memory)));
  assert.ok(editor() === null);
  assert.ok(screen.getByText("Turn 8 as edited"));
  assert.ok(screen.getByText("Stopped"));
  view.unmount();

  // Given up there, the Host lets go of it.
  memory = sent();
  view = render(taskContentElement(shown(stopped), "1", given(memory)));
  fireEvent.click(
    within(editor().closest("form")).getByRole("button", { name: "Cancel" }),
  );
  assert.ok(editor() === null);
  assert.deepEqual(deleted, [["3", "edit"]]);
  view.unmount();

  // What is being written elsewhere stays, and nothing opens after it.
  memory = sent();
  view = render(taskContentElement(shown(waiting), "1", given(memory)));
  fireEvent.click(screen.getAllByRole("button", { name: "Edit" })[1]);
  fireEvent.change(editor(), { target: { value: "Turn 9, half written" } });
  view.rerender(taskContentElement(shown(stopped), "2", given(memory)));
  assert.equal(editor().value, "Turn 9, half written");
  assert.ok(screen.getByText("Turn 8 as edited"));
  fireEvent.click(
    within(editor().closest("form")).getByRole("button", { name: "Cancel" }),
  );
  view.rerender(taskContentElement(shown(stopped), "3", given(memory)));
  assert.ok(editor() === null);
  assert.ok(screen.getByText("Turn 8 as edited"));
  view.unmount();

  // Its turn cannot be replaced any more, or is not loaded.
  for (const runs of [
    turns.slice(1),
    [insertedInto, ...turns],
    [{ ...turns[0], editAdmitted: false }, turns[1]],
  ]) {
    view = render(taskContentElement(shown(stopped, runs), "1", given(sent())));
    assert.ok(editor() === null);
    assert.ok(screen.getByText("Turn 8 as edited"));
    view.unmount();
  }
  assert.equal(deleted.length, 1);
});

test("message action hover and focus stay within one message, including interjections in the same Run", async () => {
  const view = render(
    taskContentElement(
      task({
        runs: ["1", "2", "3"].map((id) =>
          run({
            id,
            input: { kind: "text", text: `Input ${id}`, redacted: false },
            additionalInputs: [
              {
                id: `later-${id}`,
                afterOutputCount: 1,
                operationId: `follow-up-${id}`,
                text: `Later input ${id}`,
                redacted: false,
                sequence: 1,
                adoptedTurn: null,
                order: null,
                state: "unadopted",
              },
            ],
          }),
        ),
      }),
    ),
  );
  const stylesheet = await readFile("frontend/src/index.css", "utf8");
  const visibilityRule = stylesheet.match(
    /(\.message-info-bar\[data-latest="true"\][^{}]+)\{\s*opacity: 1;/,
  );
  assert.ok(visibilityRule);
  // Evaluate the real CSS selectors against the rendered message tree. Mark
  // ancestors too: browser hover/focus-within propagates up to the whole Run.
  const selectors = visibilityRule[1]
    .split(/,\n(?=\S)/)
    .filter((selector) => /:hover|:focus-within/.test(selector))
    .join(",")
    .replaceAll(":hover", "[data-test-hover]")
    .replaceAll(":focus-within", "[data-test-focus]");
  assert.ok(selectors);
  const messages = view.container.querySelectorAll(".ai-message");
  assert.equal(messages.length, 9);
  const footers = view.container.querySelectorAll(".message-info-bar");
  assert.equal(footers.length, 9);
  for (const attribute of ["data-test-hover", "data-test-focus"]) {
    for (const target of [...messages, ...footers]) {
      const marked = [];
      for (
        let node = target;
        node && node !== view.container;
        node = node.parentElement
      ) {
        node.setAttribute(attribute, "");
        marked.push(node);
      }
      const expected = target.matches(".ai-message")
        ? target.dataset.role === "user"
          ? target.nextElementSibling
          : target.querySelector(".message-info-bar[data-role=assistant]")
        : target;
      assert.deepEqual(
        [...view.container.querySelectorAll(selectors)],
        [expected],
        `${attribute} on one message must not reveal sibling messages`,
      );
      for (const node of marked) node.removeAttribute(attribute);
    }
  }
});

test("terminal transition preserves reading position and collapses technical details", () => {
  const activeRun = run({
    phase: "running",
    terminal: null,
    activity: { kind: "thinking" },
    output: {
      commentary: ["Evidence the reader is reviewing"],
      response: "",
      responseKind: null,
      provisional: "",
      redacted: false,
      provisionalRedacted: false,
    },
    tools: [technicalTool({ state: "running", elapsedMs: "0" })],
  });
  const active = task({
    currentRunId: "9",
    currentRunPhase: "running",
    runs: [activeRun],
  });
  const view = render(taskContentElement(active));
  const viewport = document.querySelector(".ai-conversation-viewport");
  Object.defineProperties(viewport, {
    scrollHeight: { configurable: true, value: 1200 },
    clientHeight: { configurable: true, value: 400 },
    scrollTop: { configurable: true, writable: true, value: 160 },
  });
  fireEvent.scroll(viewport);
  scrollEnd(viewport);

  view.rerender(
    taskContentElement(
      task({
        runs: [
          {
            ...activeRun,
            phase: "completed",
            activity: null,
            terminal: terminal(),
            output: {
              ...activeRun.output,
              response: "Final response",
              responseKind: "final",
            },
            tools: [technicalTool()],
          },
        ],
      }),
      "2",
    ),
  );
  assert.equal(
    screen
      .getByRole("button", { name: /^Completed/ })
      .getAttribute("aria-expanded"),
    "false",
  );
  assert.equal(screen.queryByText("Evidence the reader is reviewing"), null);
  assert.ok(screen.getByRole("button", { name: "Jump to latest" }));
});

test("Task switches restore each Task reading position without cross-contamination", () => {
  const taskA = task({ id: "task-a", runs: [run({ id: "run-a" })] });
  const taskB = task({ id: "task-b", runs: [run({ id: "run-b" })] });
  const view = render(taskContentElement(taskA));
  const viewport = document.querySelector(".ai-conversation-viewport");
  Object.defineProperties(viewport, {
    scrollHeight: { configurable: true, value: 1400 },
    clientHeight: { configurable: true, value: 400 },
    scrollTop: { configurable: true, writable: true, value: 180 },
  });
  fireEvent.scroll(viewport);
  scrollEnd(viewport);

  view.rerender(taskContentElement(taskB, "2"));
  viewport.scrollTop = 520;
  fireEvent.scroll(viewport);
  scrollEnd(viewport);
  view.rerender(taskContentElement(taskA, "3"));
  assert.equal(viewport.scrollTop, 180);
  assert.ok(screen.getByRole("button", { name: "Jump to latest" }));
});

test("reading memory survives unloaded bodies and remount, and restores after history refill", async () => {
  const memory = createTaskReadingMemory();
  const value = task({
    id: "task-a",
    runs: [
      run({
        id: "1",
        tools: [
          technicalTool({
            id: "tool-preserved",
            state: "failed",
            isError: true,
            content: "preserved tool output",
          }),
        ],
      }),
      run({ id: "9" }),
    ],
  });
  const view = render(taskContentElement(value, "1", { memory }));
  const viewport = document.querySelector(".ai-conversation-viewport");
  Object.defineProperties(viewport, {
    scrollHeight: { configurable: true, value: 1400 },
    clientHeight: { configurable: true, value: 400 },
    scrollTop: { configurable: true, writable: true, value: 180 },
  });
  fireEvent.scroll(viewport);
  scrollEnd(viewport);
  fireEvent.click(document.querySelector(".run-process-fold > button"));
  fireEvent.click(groupToggle());
  fireEvent.click(
    screen.getByRole("button", { name: "Show or hide details for Read" }),
  );
  assert.ok(screen.getByText("preserved tool output"));
  view.rerender(taskContentElement(null, "2", { memory }));
  view.unmount();
  const history = { available: true, loading: true, onLoad() {} };
  const remounted = render(
    taskContentElement({ ...value, runs: [run({ id: "9" })] }, "3", {
      memory,
      history,
    }),
  );
  const nextViewport = document.querySelector(".ai-conversation-viewport");
  Object.defineProperties(nextViewport, {
    scrollHeight: { configurable: true, value: 1400 },
    clientHeight: { configurable: true, value: 400 },
    scrollTop: { configurable: true, writable: true, value: 40 },
  });
  fireEvent.scroll(nextViewport);
  assert.equal(memory.reading.get("task-a").scrollTop, 180);
  remounted.rerender(
    taskContentElement(value, "4", {
      memory,
      history: { ...history, loading: false },
    }),
  );
  assert.equal(nextViewport.scrollTop, 180);
  // A remounted view reads the open details' records again.
  assert.ok(await screen.findByRole("region", { name: "Details for Read" }));
  assert.ok(screen.getByText("preserved tool output"));
});

test("panel tabs distinguish a manifest-confirmed unloaded Run from deleted evidence", () => {
  const selected = task({
    runs: [
      run({
        fileChanges: { observation: "complete", changes: [fileChange()] },
      }),
    ],
  });
  const selectedRun = selected.runs[0];
  const tab = fileTab("a.txt");
  const opened = openTaskPanelTab(emptyTaskPanelSession, tab, selected, true);
  const unloaded = { ...selected, runs: [] };
  const manifest = [{ id: selectedRun.id, contentVersion: "2" }];
  const withReview = openTaskPanelTab(
    opened,
    createTaskPanelReviewTab(selected.id, selectedRun.id),
    selected,
    true,
  );
  const retained = reconcileTaskPanelSession(
    withReview,
    unloaded,
    true,
    manifest,
  );
  assert.equal(retained.tabs.length, 2);
  assert.deepEqual(retained.tabs[0], tab);
  // A file is the Workspace's, and has no Run to go with.
  assert.deepEqual(
    reconcileTaskPanelSession(retained, unloaded, true, []).tabs,
    [tab],
  );
});

test("prepending a history page preserves the visible reading position", () => {
  const current = task({ runs: [run({ id: "9" })] });
  const view = render(taskContentElement(current));
  const viewport = document.querySelector(".ai-conversation-viewport");
  let height = 1000;
  Object.defineProperties(viewport, {
    scrollHeight: { configurable: true, get: () => height },
    clientHeight: { configurable: true, value: 400 },
    scrollTop: { configurable: true, writable: true, value: 100 },
  });
  fireEvent.scroll(viewport);
  scrollEnd(viewport);
  view.rerender(taskContentElement(current, "2"));
  height = 1600;
  view.rerender(
    taskContentElement(
      { ...current, runs: [run({ id: "1" }), ...current.runs] },
      "3",
    ),
  );
  assert.equal(viewport.scrollTop, 700);
  assert.ok(screen.getByRole("button", { name: "Jump to latest" }));
});

test("upward history paging preserves position and retries through continued scrolling", () => {
  const current = task({ runs: [run({ id: "9" }), run({ id: "10" })] });
  let loads = 0;
  const history = { available: true, loading: false, onLoad: () => loads++ };
  const view = render(
    taskContentElement(current, "1", { history, synchronized: true }),
  );
  const viewport = document.querySelector(".ai-conversation-viewport");
  let height = 1000;
  Object.defineProperties(viewport, {
    scrollHeight: { configurable: true, get: () => height },
    clientHeight: { configurable: true, value: 400 },
    scrollTop: { configurable: true, writable: true, value: 160 },
  });
  assert.equal(loads, 0); // Opening a Task does not fetch its entire history.
  fireEvent.scroll(viewport);
  scrollEnd(viewport);
  assert.equal(loads, 0); // Moving down is not a request for earlier content.
  viewport.scrollTop = 90;
  fireEvent.scroll(viewport);
  assert.equal(loads, 1);
  viewport.scrollTop = 80;
  fireEvent.scroll(viewport);
  assert.equal(loads, 1); // No loop while loading, or if the request made no progress.

  view.rerender(
    taskContentElement(current, "2", {
      history: { ...history, loading: true },
      synchronized: true,
    }),
  );
  const busy = screen.getByRole("status");
  assert.equal(busy.textContent, "Loading…");
  assert.ok(busy.querySelector(".conversation-history-spinner"));
  assert.equal(
    screen.queryByRole("button", { name: /Load earlier|Load more/ }),
    null,
  );
  height = 1600;
  const expanded = { ...current, runs: [run({ id: "5" }), ...current.runs] };
  view.rerender(
    taskContentElement(expanded, "3", { history, synchronized: true }),
  );
  assert.equal(viewport.scrollTop, 680);
  fireEvent.scroll(viewport); // Programmatic anchor restoration is not another request.
  assert.equal(loads, 1);
  viewport.scrollTop = 70;
  fireEvent.scroll(viewport);
  assert.equal(loads, 2);
  viewport.scrollTop = 60;
  fireEvent.scroll(viewport);
  assert.equal(loads, 2);
  view.rerender(
    taskContentElement(expanded, "4", {
      history: { ...history, loading: true },
      synchronized: true,
    }),
  );
  view.rerender(
    taskContentElement(expanded, "5", { history, synchronized: true }),
  );
  viewport.scrollTop = 0;
  fireEvent.wheel(viewport, { deltaY: 100 });
  assert.equal(loads, 2);
  fireEvent.wheel(viewport, { deltaY: -100 });
  assert.equal(loads, 3); // A new upward gesture retries even at the clamped top.
  fireEvent.wheel(viewport, { deltaY: -100 });
  assert.equal(loads, 3);
});

test("history autoload respects availability, synchronization and in-flight loading", () => {
  let loads = 0;
  const current = task({ runs: [run({ id: "9" })] });
  const history = { available: true, loading: false, onLoad: () => loads++ };
  const view = render(taskContentElement(current));
  const viewport = document.querySelector(".ai-conversation-viewport");
  Object.defineProperties(viewport, {
    scrollHeight: { configurable: true, value: 1000 },
    clientHeight: { configurable: true, value: 400 },
    scrollTop: { configurable: true, writable: true, value: 180 },
  });
  for (const [index, overrides] of [
    { history: { ...history, available: false }, synchronized: true },
    { history: { ...history, loading: true }, synchronized: true },
    { history, synchronized: false },
  ].entries()) {
    view.rerender(taskContentElement(current, String(index + 2), overrides));
    viewport.scrollTop = 180;
    fireEvent.scroll(viewport);
    scrollEnd(viewport);
    viewport.scrollTop = 40;
    fireEvent.scroll(viewport);
    viewport.scrollTop = 0;
    fireEvent.wheel(viewport, { deltaY: -100 });
    assert.equal(loads, 0);
  }
});

test("layout-driven anchor restoration does not request earlier history", () => {
  const previousObserver = globalThis.ResizeObserver;
  let resize;
  globalThis.ResizeObserver = class {
    constructor(callback) {
      resize = callback;
    }
    observe() {}
    disconnect() {}
  };
  try {
    const memory = createTaskReadingMemory();
    const current = task({ runs: [run({ id: "9" })] });
    let loads = 0;
    render(
      taskContentElement(current, "1", {
        memory,
        synchronized: true,
        history: { available: true, loading: false, onLoad: () => loads++ },
      }),
    );
    const viewport = document.querySelector(".ai-conversation-viewport");
    Object.defineProperties(viewport, {
      scrollHeight: { configurable: true, value: 1000 },
      clientHeight: { configurable: true, value: 400 },
      scrollTop: { configurable: true, writable: true, value: 60 },
    });
    viewport.getBoundingClientRect = () => ({ top: 0, bottom: 400 });
    viewport.querySelector('[data-run-id="9"]').getBoundingClientRect = () => ({
      top: -40,
      bottom: 400,
    });
    memory.reading.set(current.id, {
      scrollTop: 60,
      followingLatest: false,
      anchor: { runId: "9", offset: 0 },
    });
    act(() => resize());
    assert.equal(viewport.scrollTop, 20);
    fireEvent.scroll(viewport);
    assert.equal(loads, 0);
    viewport.scrollTop = 10;
    fireEvent.scroll(viewport);
    assert.equal(loads, 1);
  } finally {
    globalThis.ResizeObserver = previousObserver;
  }
});

/** A Task whose only Run is still writing `text`. */
function streamingTask(text) {
  return task({
    currentRunId: "9",
    currentRunPhase: "running",
    runs: [
      run({
        phase: "running",
        terminal: null,
        activity: { kind: "writing_response" },
        output: {
          commentary: [],
          response: "",
          responseKind: null,
          provisional: text,
          redacted: false,
          provisionalRedacted: false,
        },
      }),
    ],
  });
}

/**
 * Captures the conversation's ResizeObserver callback, and what it observes,
 * for the test body.
 */
function withResizeObserver(body) {
  const previousObserver = globalThis.ResizeObserver;
  let resize;
  const observed = [];
  globalThis.ResizeObserver = class {
    constructor(callback) {
      resize = callback;
    }
    observe(target) {
      observed.push(target);
    }
    disconnect() {}
  };
  try {
    body(() => act(() => resize()), observed);
  } finally {
    globalThis.ResizeObserver = previousObserver;
  }
}

const jumpToLatestShown = () =>
  screen.queryByRole("button", { name: "Jump to latest" }) !== null;

/**
 * Renders a streaming Task whose conversation sits at the bottom, following.
 * Its viewport clamps the scroll position to the content as a browser does.
 */
function followingConversation(options = {}) {
  let text = "first";
  let revision = 1;
  const view = render(taskContentElement(streamingTask(text), "1", options));
  const viewport = document.querySelector(".ai-conversation-viewport");
  let height = 1000;
  let visible = 400;
  let top = 600;
  const floor = () => Math.max(0, height - visible);
  Object.defineProperties(viewport, {
    scrollHeight: { configurable: true, get: () => height },
    clientHeight: { configurable: true, get: () => visible },
    scrollTop: {
      configurable: true,
      get: () => top,
      set: (value) => {
        top = Math.max(0, Math.min(value, floor()));
      },
    },
  });
  // Shrinking for a moment moves the position for good, as in a browser.
  const setHeight = (value, viewportHeight = visible) => {
    height = value;
    visible = viewportHeight;
    top = Math.min(top, floor());
  };
  fireEvent.scroll(viewport);
  return {
    viewport,
    setHeight,
    /** The reader scrolls to `value` and stops there. */
    scrollTo: (value) => {
      viewport.scrollTop = value;
      fireEvent.scroll(viewport);
      scrollEnd(viewport);
    },
    /** Shows `value`, whose content is `contentHeight` high. */
    show: (value, contentHeight, overrides = {}) => {
      setHeight(contentHeight);
      view.rerender(
        taskContentElement(value, String(++revision), {
          ...options,
          ...overrides,
        }),
      );
    },
    /** New output makes the content 200px taller. */
    output: () => {
      text += " more";
      height += 200;
      view.rerender(
        taskContentElement(streamingTask(text), String(++revision), options),
      );
    },
  };
}

test("stopping a scroll 10px above the bottom keeps following once it settles", (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const { viewport, output } = followingConversation();
  viewport.scrollTop = 590;
  fireEvent.scroll(viewport);
  act(() => t.mock.timers.tick(499));
  assert.equal(jumpToLatestShown(), false);
  act(() => t.mock.timers.tick(1));
  assert.equal(jumpToLatestShown(), false);
  assert.equal(viewport.scrollTop, 600);
  output();
  assert.equal(viewport.scrollTop, 800);
});

test("a 10px scroll while output streams in keeps following and returns to the bottom once it settles", (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const { viewport, output } = followingConversation();
  viewport.scrollTop = 590;
  fireEvent.scroll(viewport);
  // Output that arrives while the scroll settles does not pull the view down.
  output();
  assert.equal(viewport.scrollTop, 590);
  // The bottom is now 210px away, but the reader left it only 10px behind.
  act(() => t.mock.timers.tick(500));
  assert.equal(jumpToLatestShown(), false);
  assert.equal(viewport.scrollTop, 800);
  output();
  assert.equal(viewport.scrollTop, 1000);
});

test("scrolling 100px up holds the view through new output and stops following once it settles", (t) => {
  withResizeObserver((resize) => {
    t.mock.timers.enable({ apis: ["setTimeout"] });
    const { viewport, output } = followingConversation();
    viewport.scrollTop = 500;
    fireEvent.scroll(viewport);
    // While the scroll settles, output neither moves the view nor changes
    // following.
    output();
    assert.equal(viewport.scrollTop, 500);
    resize();
    assert.equal(viewport.scrollTop, 500);
    assert.equal(jumpToLatestShown(), false);
    act(() => t.mock.timers.tick(500));
    assert.equal(jumpToLatestShown(), true);
    output();
    resize();
    assert.equal(viewport.scrollTop, 500);
  });
});

test("scrolling back to the very bottom follows at once, and scrollend settles a stop near it", () => {
  const { viewport, output } = followingConversation();
  viewport.scrollTop = 300;
  fireEvent.scroll(viewport);
  scrollEnd(viewport);
  assert.equal(jumpToLatestShown(), true);
  output();
  assert.equal(viewport.scrollTop, 300);

  viewport.scrollTop = 800;
  fireEvent.scroll(viewport);
  assert.equal(jumpToLatestShown(), false);
  output();
  assert.equal(viewport.scrollTop, 1000);

  // Stopping 20px above the bottom keeps following once scrollend settles it.
  viewport.scrollTop = 980;
  fireEvent.scroll(viewport);
  scrollEnd(viewport);
  assert.equal(jumpToLatestShown(), false);
  output();
  assert.equal(viewport.scrollTop, 1200);
});

test("scrolling inside a nested code block does not stop following", () => {
  const { viewport, output } = followingConversation();
  const nested = document.createElement("pre");
  Object.defineProperties(nested, {
    scrollTop: { configurable: true, writable: true, value: 200 },
    scrollHeight: { configurable: true, value: 600 },
    clientHeight: { configurable: true, value: 200 },
  });
  viewport.append(nested);
  fireEvent.wheel(nested, { deltaY: -100 });
  nested.scrollTop = 100;
  fireEvent.scroll(nested);
  scrollEnd(nested);
  // The conversation itself has not moved.
  fireEvent.scroll(viewport);
  scrollEnd(viewport);
  assert.equal(jumpToLatestShown(), false);
  output();
  assert.equal(viewport.scrollTop, 800);
});

test("the view's own scrolling, and content shrinking under it, are not the reader scrolling", (t) => {
  withResizeObserver((resize) => {
    t.mock.timers.enable({ apis: ["setTimeout"] });
    const memory = createTaskReadingMemory();
    const { viewport, setHeight } = followingConversation({ memory });
    const id = streamingTask("").id;
    // Following moves the view down to new output.
    setHeight(1200);
    resize();
    assert.equal(viewport.scrollTop, 800);
    fireEvent.scroll(viewport);
    // Content shrinks, and the browser clamps the position to the new bottom.
    setHeight(1100);
    fireEvent.scroll(viewport);
    // Nothing waits for the reader, so the next output still follows.
    setHeight(1300);
    resize();
    assert.equal(viewport.scrollTop, 900);

    viewport.getBoundingClientRect = () => ({ top: 0, bottom: 400 });
    let runTop = 30;
    viewport.querySelector('[data-run-id="9"]').getBoundingClientRect = () => ({
      top: runTop,
      bottom: 400,
    });
    viewport.scrollTop = 860;
    fireEvent.scroll(viewport);
    scrollEnd(viewport);
    assert.equal(memory.reading.get(id).followingLatest, false);
    // Content above the reading place grows 30px. Keeping the place moves
    // the view down to 10px from the bottom, which is not the reader.
    runTop = 60;
    resize();
    assert.equal(viewport.scrollTop, 890);
    fireEvent.scroll(viewport);
    act(() => t.mock.timers.tick(500));
    scrollEnd(viewport);
    assert.equal(memory.reading.get(id).followingLatest, false);
    assert.equal(jumpToLatestShown(), true);
  });
});

test("the reader stops Jump to latest's smooth scroll where it is, and that place decides following", () => {
  const { viewport, output } = followingConversation();
  const scrolls = [];
  viewport.scrollTo = (options) => scrolls.push(options);
  const jump = () =>
    fireEvent.click(screen.getByRole("button", { name: "Jump to latest" }));
  viewport.scrollTop = 200;
  fireEvent.scroll(viewport);
  scrollEnd(viewport);
  jump();
  assert.equal(scrolls.at(-1).behavior, "smooth");
  assert.equal(jumpToLatestShown(), false);
  // The smooth scroll passes 200px above the bottom; that is not the reader.
  viewport.scrollTop = 400;
  fireEvent.scroll(viewport);
  assert.equal(jumpToLatestShown(), false);
  // The reader turns the wheel on the way down.
  fireEvent.wheel(viewport, { deltaY: -40 });
  assert.deepEqual(scrolls.at(-1), { top: 400, behavior: "instant" });
  assert.equal(jumpToLatestShown(), true);
  output();
  assert.equal(viewport.scrollTop, 400);

  // Left alone, the smooth scroll lands and follows.
  jump();
  viewport.scrollTop = 800;
  fireEvent.scroll(viewport);
  scrollEnd(viewport);
  output();
  assert.equal(viewport.scrollTop, 1000);

  // A smooth scroll that ends well short of the bottom stopped for the
  // reader, and that place decides following.
  viewport.scrollTop = 600;
  fireEvent.scroll(viewport);
  scrollEnd(viewport);
  jump();
  viewport.scrollTop = 700;
  fireEvent.scroll(viewport);
  scrollEnd(viewport);
  assert.equal(jumpToLatestShown(), true);
});

/** The streaming Task once its Run has ended and its process has folded. */
const endedTask = (overrides = {}) =>
  task({ runs: [run({ id: "9" })], ...overrides });
/** The ended Task with one more Run, still going, after it. */
function nextTurnTask(nextRun = {}, overrides = {}) {
  return task({
    currentRunId: "10",
    currentRunPhase: "running",
    runs: [
      run({ id: "9" }),
      { ...streamingTask("next").runs[0], id: "10", ...nextRun },
    ],
    ...overrides,
  });
}
/** Where an input the user or the queue sent reads in a Run. */
const submitted = (operationId) => ({
  operationId,
  anchorRunId: null,
  afterOutputCount: 0,
  presentationOrder: "1",
  receivedAtUnixMs: null,
});
const following = (memory, id = "3") =>
  memory.reading.get(id)?.followingLatest ?? true;

test("a turn that folds away to one screen hides the jump and follows the next turn", () => {
  const memory = createTaskReadingMemory();
  const { viewport, scrollTo, show } = followingConversation({ memory });
  scrollTo(100);
  assert.equal(jumpToLatestShown(), true);
  show(endedTask(), 380);
  assert.equal(jumpToLatestShown(), false);
  assert.equal(following(memory), true);
  show(nextTurnTask(), 1400);
  assert.equal(viewport.scrollTop, 1000);
  assert.equal(jumpToLatestShown(), false);
});

test("a long conversation whose ended turn folds up to the reader follows from the bottom", () => {
  const memory = createTaskReadingMemory();
  const { viewport, scrollTo, setHeight, show } = followingConversation({
    memory,
  });
  setHeight(3000);
  scrollTo(1800);
  show(endedTask(), 1500);
  assert.equal(viewport.scrollTop, 1100);
  assert.equal(jumpToLatestShown(), false);
  show(nextTurnTask(), 1900);
  assert.equal(viewport.scrollTop, 1500);

  // Folding that leaves something below keeps the reader where they are.
  show(streamingTask("again"), 3000);
  scrollTo(500);
  show(endedTask(), 1500);
  assert.equal(viewport.scrollTop, 500);
  assert.equal(following(memory), false);
  assert.equal(jumpToLatestShown(), true);
  show(nextTurnTask(), 1900);
  assert.equal(viewport.scrollTop, 500);
});

test("a turn that ends as the queue starts the next one still follows from the bottom", () => {
  const { viewport, scrollTo, show } = followingConversation();
  scrollTo(100);
  show(nextTurnTask(), 380);
  assert.equal(jumpToLatestShown(), false);
  show(nextTurnTask({ elapsedMs: "13000" }), 1400);
  assert.equal(viewport.scrollTop, 1000);
});

test("content shrinking during a turn hides the jump without following", () => {
  withResizeObserver((resize) => {
    const memory = createTaskReadingMemory();
    const { viewport, scrollTo, setHeight, show } = followingConversation({
      memory,
    });
    scrollTo(100);
    // A step folds away: nothing is below for a moment.
    show(streamingTask("first step"), 380);
    assert.equal(jumpToLatestShown(), false);
    fireEvent.scroll(viewport);
    resize();
    assert.equal(following(memory), false);
    // What the turn writes next does not take the reader along.
    show(streamingTask("first step, second"), 1400);
    assert.equal(viewport.scrollTop, 0);
    assert.equal(jumpToLatestShown(), true);
    // The same when the layout changes without a new view.
    setHeight(380);
    resize();
    assert.equal(jumpToLatestShown(), false);
    setHeight(1400);
    resize();
    assert.equal(viewport.scrollTop, 0);
    assert.equal(following(memory), false);
    assert.equal(jumpToLatestShown(), true);
  });
});

test("content shrinking under a reader still scrolling is not them reaching the bottom", (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const memory = createTaskReadingMemory();
  const { viewport, setHeight, show } = followingConversation({ memory });
  viewport.scrollTop = 300;
  fireEvent.scroll(viewport);
  // The browser moves the position up to the new bottom.
  setHeight(500);
  assert.equal(viewport.scrollTop, 100);
  fireEvent.scroll(viewport);
  act(() => t.mock.timers.tick(500));
  assert.equal(following(memory), false);
  assert.equal(jumpToLatestShown(), false);
  show(streamingTask("first more"), 1400);
  assert.equal(viewport.scrollTop, 100);
  assert.equal(jumpToLatestShown(), true);
});

test("a taller viewport that shows everything hides the jump", () => {
  withResizeObserver((resize, observed) => {
    const memory = createTaskReadingMemory();
    const { viewport, scrollTo, setHeight, show } = followingConversation({
      memory,
    });
    assert.equal(observed.includes(viewport), true);
    show(endedTask(), 1000);
    scrollTo(100);
    assert.equal(jumpToLatestShown(), true);
    setHeight(1000, 1000);
    resize();
    assert.equal(jumpToLatestShown(), false);
    assert.equal(following(memory), true);
  });
});

test("earlier history loaded above a view that follows leaves it following", () => {
  const memory = createTaskReadingMemory();
  const { viewport, output, show } = followingConversation({ memory });
  output();
  const streaming = streamingTask("first more");
  show(
    task({ ...streaming, runs: [run({ id: "1" }), ...streaming.runs] }),
    2000,
  );
  assert.equal(following(memory), true);
  assert.equal(viewport.scrollTop, 1600);
  assert.equal(jumpToLatestShown(), false);
});

test("what the user sent shows and is followed once it reads in the conversation", () => {
  const sending = {
    operationId: "op-1",
    anchor: {
      anchorRunId: "9",
      afterOutputCount: 1,
      afterPresentationOrder: "0",
      sequence: 1,
    },
    content: createElement("p", { key: "op-1" }, "Sending"),
  };
  for (const [name, idle, intoRun, shown, overrides] of [
    [
      "a message this window is still sending",
      true,
      false,
      endedTask(),
      { localSubmissions: [sending] },
    ],
    [
      "a turn that started",
      true,
      false,
      nextTurnTask({ submission: submitted("op-1") }),
    ],
    [
      "a message the running turn took",
      false,
      true,
      (() => {
        const value = streamingTask("first");
        value.runs[0].additionalInputs = [
          {
            submission: submitted("op-1"),
            id: "1",
            afterOutputCount: 1,
            operationId: "op-1",
            text: "And the tests",
            redacted: false,
            sequence: 1,
            adoptedTurn: null,
            order: null,
            state: "pending",
            transferredToRunId: null,
            continuationReason: null,
          },
        ];
        return value;
      })(),
    ],
  ]) {
    const memory = createTaskReadingMemory();
    const { viewport, scrollTo, show } = followingConversation({ memory });
    if (idle) show(endedTask(), 2000);
    scrollTo(300);
    assert.equal(jumpToLatestShown(), true, name);
    memory.sent.set("3", { operationId: "op-1", intoRun });
    // Until it reads there, the view stays.
    show(idle ? endedTask() : streamingTask("first"), 2000);
    assert.equal(viewport.scrollTop, 300, name);
    show(shown, 2200, overrides);
    assert.equal(viewport.scrollTop, 1800, name);
    assert.equal(jumpToLatestShown(), false, name);
    // It counts once: scrolling up afterwards is the reader's again.
    scrollTo(300);
    show(shown, 2400, overrides);
    assert.equal(viewport.scrollTop, 300, name);
    cleanup();
  }
});

test("a turn the user did not just send keeps the reader's place", () => {
  for (const [name, sent, operationId] of [
    ["a queued message's turn", null, "queued-1"],
    ["a scheduled turn", null, null],
    [
      "a message the running turn did not take",
      { operationId: "op-1", intoRun: true },
      "op-1",
    ],
  ]) {
    const memory = createTaskReadingMemory();
    const { viewport, scrollTo, setHeight, show } = followingConversation({
      memory,
    });
    setHeight(2000);
    scrollTo(300);
    if (sent) memory.sent.set("3", sent);
    const submission = operationId && submitted(operationId);
    show(nextTurnTask({ submission }), 2200);
    show(nextTurnTask({ submission, elapsedMs: "13000" }), 2400);
    assert.equal(viewport.scrollTop, 300, name);
    assert.equal(following(memory), false, name);
    assert.equal(jumpToLatestShown(), true, name);
    cleanup();
  }
});

test("sending in one Task moves no other, and is followed when its Task shows again", () => {
  const memory = createTaskReadingMemory();
  const { viewport, scrollTo, show } = followingConversation({ memory });
  const other = (overrides) =>
    task({ id: "4", runs: [run({ id: "19" })], ...overrides });
  show(endedTask(), 2000);
  scrollTo(300);
  show(other(), 2000);
  scrollTo(700);
  // Task 3's turn starts while Task 4 shows.
  memory.sent.set("3", { operationId: "op-1", intoRun: false });
  show(other({ recentOrder: "2" }), 2200);
  assert.equal(viewport.scrollTop, 700);
  assert.equal(following(memory, "4"), false);
  show(nextTurnTask({ submission: submitted("op-1") }), 2400);
  assert.equal(viewport.scrollTop, 2000);
  assert.equal(jumpToLatestShown(), false);
  show(other({ recentOrder: "2" }), 2200);
  assert.equal(viewport.scrollTop, 700);
  assert.equal(jumpToLatestShown(), true);

  // Folding away in one Task ends nothing in the other either.
  show(nextTurnTask({ submission: submitted("op-1") }), 2400);
  scrollTo(300);
  show(endedTask(), 380);
  assert.equal(following(memory), true);
  show(other({ recentOrder: "2" }), 2200);
  assert.equal(viewport.scrollTop, 700);
  assert.equal(jumpToLatestShown(), true);
});

/** What each part of a conversation measures in `layOutConversation`. */
const blockHeights = [
  [".run-process-header, .run-line, .run-process-tools-status", 30],
  [
    ".run-process-tool-detail",
    (element) => (element.querySelector("details[open]") ? 500 : 300),
  ],
  [".permission-handled-toggle, .permission-handled-list > li", 30],
  ["[data-height]", (element) => Number(element.dataset.height)],
  [
    "[data-reading-id]",
    (element) => element.textContent.split(/\s+/).filter(Boolean).length * 20,
  ],
];
const words = (count) => Array(count).fill("word").join(" ");

/**
 * Lays a conversation out from what it shows, 400px of it at a time, one
 * block above the other, and holds the scroll position within it as a
 * browser does. `frame` is what a browser does before it paints: it reports
 * changed sizes, then a moved position.
 */
function layOutConversation(ctx) {
  const visible = 400;
  const tops = new WeakMap();
  const viewport = () => document.querySelector(".ai-conversation-viewport");
  const measured = blockHeights.map(([selector]) => selector).join(", ");
  function blocks() {
    return [...viewport().querySelectorAll(measured)]
      .filter((element) => !element.querySelector(measured))
      .map((element) => {
        const [, height] = blockHeights.find(([selector]) =>
          element.matches(selector),
        );
        return [
          element,
          typeof height === "function" ? height(element) : height,
        ];
      });
  }
  const total = (entries) =>
    entries.reduce((sum, [, height]) => sum + height, 0);
  const floor = () => Math.max(0, total(blocks()) - visible);
  function scrollTop(node) {
    const top = Math.min(tops.get(node) ?? 0, floor());
    tops.set(node, top);
    return top;
  }
  const prototype = HTMLElement.prototype;
  const original = prototype.getBoundingClientRect;
  const isViewport = (element) =>
    element.classList.contains("ai-conversation-viewport");
  const geometry = {
    scrollHeight: {
      get: (element) => (isViewport(element) ? total(blocks()) : 0),
    },
    clientHeight: { get: (element) => (isViewport(element) ? visible : 0) },
    scrollTop: {
      get: (element) =>
        isViewport(element) ? scrollTop(element) : (tops.get(element) ?? 0),
      set: (element, value) =>
        tops.set(
          element,
          isViewport(element) ? Math.max(0, Math.min(value, floor())) : value,
        ),
    },
  };
  for (const [name, { get, set }] of Object.entries(geometry))
    Object.defineProperty(prototype, name, {
      configurable: true,
      get() {
        return get(this);
      },
      set(value) {
        set?.(this, value);
      },
    });
  prototype.getBoundingClientRect = function () {
    const node = viewport();
    if (this === node) return { top: 0, bottom: visible, height: visible };
    if (!node?.contains(this)) return original.call(this);
    const before = blocks().filter(
      ([element]) =>
        element !== this &&
        element.compareDocumentPosition(this) ===
          Node.DOCUMENT_POSITION_FOLLOWING,
    );
    const top = total(before) - scrollTop(node);
    const height = total(
      blocks().filter(([element]) => this.contains(element)),
    );
    return { top, bottom: top + height, height };
  };
  const previousObserver = globalThis.ResizeObserver;
  let resize = null;
  globalThis.ResizeObserver = class {
    constructor(callback) {
      this.callback = callback;
    }
    observe(target) {
      if (viewport()?.contains(target)) resize = this.callback;
    }
    disconnect() {}
  };
  ctx.after(() => {
    for (const name of Object.keys(geometry)) delete prototype[name];
    prototype.getBoundingClientRect = original;
    globalThis.ResizeObserver = previousObserver;
  });
  let painted = {};
  function frame() {
    const height = viewport().scrollHeight;
    if (height !== painted.height) act(() => resize?.());
    const top = viewport().scrollTop;
    if (top !== painted.top) fireEvent.scroll(viewport());
    painted = { height, top: viewport().scrollTop };
  }
  return {
    frame,
    top: () => viewport().scrollTop,
    bottom: floor,
    /** Where an element shows, from the top of the viewport. */
    at: (element) => element.getBoundingClientRect().top,
    scrollTo(value) {
      viewport().scrollTop = value;
      fireEvent.scroll(viewport());
      scrollEnd(viewport());
      painted.top = viewport().scrollTop;
    },
  };
}

/** `count` failed calls. */
const failedCalls = (count) =>
  Array.from({ length: count }, (_, index) =>
    technicalTool({
      id: `call-${index}`,
      order: String(index + 1),
      state: "failed",
      isError: true,
      errorDetail: "Not found",
    }),
  );
/**
 * Reads the records of a Run only when the test lets them arrive: all that
 * were asked for, or those of the group that starts at `firstOrder`.
 */
function heldRecords(runs) {
  const read = runToolsLoaderFor(runs);
  let waiting = [];
  return {
    loadRunTools: async (...request) => {
      await new Promise((resolve) =>
        waiting.push({ firstOrder: String(Number(request[2]) + 1), resolve }),
      );
      return read(...request);
    },
    arrive: (firstOrder) =>
      act(async () => {
        const arrived = waiting.filter(
          (entry) => !firstOrder || entry.firstOrder === firstOrder,
        );
        waiting = waiting.filter((entry) => !arrived.includes(entry));
        arrived.forEach(({ resolve }) => resolve());
      }),
  };
}
const foldHeader = (runId = "9") =>
  document.querySelector(
    `[data-run-id="${runId}"] .run-process-fold > .run-process-header`,
  );
/** A finished turn whose one group lists `calls` failed calls. */
const foldedRun = (calls, overrides = {}) =>
  run({
    tools: failedCalls(calls),
    output: { ...run().output, response: words(1) },
    ...overrides,
  });
const longRun = (count = 30) =>
  run({ id: "8", output: { ...run().output, response: words(count) } });

/** `value` laid out and shown at its bottom, following. */
function shownConversation(ctx, value, overrides = {}) {
  const layout = layOutConversation(ctx);
  const memory = createTaskReadingMemory();
  const records = heldRecords(value.runs);
  const options = {
    memory,
    runToolsCache: runToolsCacheFor(null),
    loadRunTools: records.loadRunTools,
    ...overrides,
  };
  let revision = 1;
  const page = render(taskContentElement(value, "1", options));
  layout.frame();
  assert.equal(layout.top(), layout.bottom());
  // A real click runs microtasks between its listeners, so React renders
  // what its capturing one changed before its bubbling one runs, and what
  // both changed before the browser opens a details element. Dispatched from
  // a script it does not, which hides whatever relies on one render.
  const rendered = () => flushSync(() => {});
  document
    .querySelector(".ai-conversation-viewport")
    .addEventListener("click", rendered, true);
  window.addEventListener("click", rendered);
  ctx.after(() => window.removeEventListener("click", rendered));
  return {
    ...layout,
    memory,
    show(next) {
      page.rerender(taskContentElement(next, String(++revision), options));
      layout.frame();
    },
    click(control) {
      fireEvent.click(control);
      layout.frame();
    },
    async recordsArrive(firstOrder) {
      await records.arrive(firstOrder);
      layout.frame();
    },
  };
}
/** A turn at work that wrote `count` words after `calls` calls. */
const workingRun = (count, overrides = {}) => ({
  ...streamingTask(words(count)).runs[0],
  tools: Array.from({ length: 10 }, (_, index) =>
    technicalTool({
      id: `call-${index}`,
      order: String(index + 1),
      name: "Bash",
      input: '{"command":"pwd"}',
      content: "raw envelope",
      bash: { command: "pwd", description: "Look around", result: null },
    }),
  ),
  ...overrides,
});
const working = (...runs) =>
  task({ currentRunId: "9", currentRunPhase: "running", runs });
const groupHeader = () => groupToggle();
const firstCall = () => document.querySelector(".run-step > .run-line-toggle");
/** Opens a finished turn, and the one group in it. */
function openSteps(view) {
  view.click(foldHeader());
  view.click(groupHeader());
}

test("coming back to a Task keeps the reader's place while its opened steps are read again", async (ctx) => {
  const reader = task({ runs: [longRun(), foldedRun(10)] });
  const view = shownConversation(ctx, reader);
  openSteps(view);
  await view.recordsArrive();
  // 40px above the bottom, the turn's message at the top of the view.
  view.scrollTo(view.bottom() - 40);
  const place = view.top();
  view.show(task({ id: "4", runs: [run({ id: "19" })] }));
  view.show(reader);
  assert.ok(document.querySelector(".run-process-tools-status") !== null);
  assert.equal(following(view.memory), false);
  await view.recordsArrive();
  assert.equal(view.top(), place);
  assert.equal(jumpToLatestShown(), true);
});

test("coming back to a Task whose turn ended and folded up to the bottom follows", async (ctx) => {
  const view = shownConversation(ctx, working(longRun(10), workingRun(40)));
  view.scrollTo(view.bottom() - 300);
  assert.equal(following(view.memory), false);
  view.show(task({ id: "4", runs: [run({ id: "19" })] }));
  view.show(task({ runs: [longRun(10), foldedRun(10)] }));
  assert.equal(following(view.memory), true);
  assert.equal(jumpToLatestShown(), false);
  assert.equal(view.top(), view.bottom());
});

test("a turn that ends while its opened steps are read follows once they leave the view at the bottom", async (ctx) => {
  // One failed call takes the height of the line that says it is loading.
  const live = working(longRun(), {
    ...workingRun(30),
    tools: failedCalls(1),
  });
  const view = shownConversation(ctx, live);
  view.scrollTo(view.bottom() - 100);
  view.show(
    task({
      runs: [
        longRun(),
        foldedRun(1, {
          phase: "failed",
          terminal: terminal("failed"),
          output: { ...run().output, response: "", responseKind: null },
        }),
      ],
    }),
  );
  assert.equal(view.top(), view.bottom());
  assert.equal(following(view.memory), false);
  await view.recordsArrive();
  assert.equal(following(view.memory), true);
});

/** Something another feature shows in the conversation, opened in place. */
function OpenableCard() {
  const [open, setOpen] = useState(false);
  return createElement(
    "section",
    null,
    createElement(
      "button",
      {
        "data-height": 30,
        "aria-expanded": open,
        onClick: () => setOpen(!open),
      },
      "Card",
    ),
    open && createElement("p", { "data-height": 200 }, "Opened"),
  );
}
const openable = [
  {
    name: "a finished turn",
    value: task({ runs: [longRun(), foldedRun(10)] }),
    control: foldHeader,
  },
  {
    name: "a finished turn's steps",
    value: task({ runs: [longRun(), foldedRun(10)] }),
    before: [foldHeader],
    control: groupHeader,
  },
  {
    name: "a group of the running turn",
    value: working(longRun(), workingRun(1)),
    control: groupHeader,
  },
  {
    name: "a call's details",
    value: working(longRun(), workingRun(1)),
    before: [groupHeader],
    control: firstCall,
  },
  {
    name: "a call's raw data",
    value: working(longRun(), workingRun(1)),
    before: [groupHeader, firstCall],
    control: () => document.querySelector(".tool-unparsed-details > summary"),
  },
  {
    name: "the steps handled for the user",
    value: {
      ...working(longRun(), workingRun(1)),
      uiHistory: [
        {
          requestId: "1",
          runId: "9",
          order: "1",
          kind: "permission",
          state: "allowed_once",
          answeredBy: "policy",
          review: null,
          reviewReason: null,
          agentRequestId: "agent-1",
          permission: { toolName: "Bash" },
          detail: "{}",
          itemCount: 1,
          detailTruncated: false,
          redacted: false,
        },
      ],
    },
    before: [groupHeader],
    control: () => document.querySelector(".permission-handled-toggle"),
  },
  {
    name: "a card another feature shows",
    value: working(longRun(), workingRun(1)),
    overrides: { renderRunSupplement: () => createElement(OpenableCard) },
    control: () => screen.getAllByRole("button", { name: "Card" }).at(-1),
  },
];
for (const { name, value, before = [], control, overrides } of openable)
  test(`opening ${name} at the bottom keeps the row in place, and closing it follows again`, async (ctx) => {
    const view = shownConversation(ctx, value, overrides);
    for (const opened of before) {
      view.click(opened());
      await view.recordsArrive();
      view.scrollTo(view.bottom());
    }
    assert.equal(following(view.memory), true);
    const place = view.at(control());
    view.click(control());
    await view.recordsArrive();
    assert.equal(view.at(control()), place);
    assert.equal(following(view.memory), false);
    assert.equal(jumpToLatestShown(), true);
    // The next output leaves the row there too.
    const latest = value.runs.at(-1);
    view.show({
      ...value,
      runs: [
        value.runs[0],
        latest.terminal
          ? latest
          : { ...latest, output: streamingTask(words(10)).runs[0].output },
      ],
    });
    view.show(value);
    assert.equal(view.at(control()), place);
    assert.equal(following(view.memory), false);

    // Closing it shows the very bottom, which follows, also while it works.
    view.click(control());
    assert.equal(view.at(control()), place);
    assert.equal(following(view.memory), true);
    assert.equal(jumpToLatestShown(), false);
    view.show(task({ ...value, runs: [longRun(50), ...value.runs.slice(1)] }));
    assert.equal(view.top(), view.bottom());
  });

test("the keyboard opens and closes the same way", async (ctx) => {
  const user = userEvent.setup({ document: dom.window.document });
  const view = shownConversation(
    ctx,
    task({ runs: [longRun(), foldedRun(10)] }),
  );
  const place = view.at(foldHeader());
  foldHeader().focus();
  await user.keyboard("{Enter}");
  view.frame();
  await view.recordsArrive();
  assert.equal(foldHeader().getAttribute("aria-expanded"), "true");
  assert.equal(view.at(foldHeader()), place);
  assert.equal(following(view.memory), false);
  await user.keyboard(" ");
  view.frame();
  assert.equal(foldHeader().getAttribute("aria-expanded"), "false");
  assert.equal(view.at(foldHeader()), place);
  assert.equal(following(view.memory), true);
});

test("opening content that still fits goes on following, until its records push the latest out", async (ctx) => {
  // 60 + 60 for the earlier turn, 60 + 30 for this one's message and group.
  const view = shownConversation(ctx, working(longRun(3), workingRun(1)));
  assert.equal(view.bottom(), 0);
  view.click(groupHeader());
  assert.equal(following(view.memory), true);
  assert.equal(jumpToLatestShown(), false);
  // Output while the records are read is followed as ever.
  view.show(working(longRun(3), workingRun(12)));
  assert.equal(view.top(), view.bottom());
  assert.equal(view.bottom() > 0, true);
  const place = view.at(groupHeader());
  await view.recordsArrive();
  assert.equal(view.at(groupHeader()), place);
  assert.equal(following(view.memory), false);
  assert.equal(jumpToLatestShown(), true);
});

test("records opened with a finished turn leave a one-screen conversation following", async (ctx) => {
  const view = shownConversation(ctx, task({ runs: [foldedRun(2)] }));
  openSteps(view);
  await view.recordsArrive();
  assert.equal(view.bottom(), 0);
  assert.equal(following(view.memory), true);
  view.show(working(foldedRun(2, { id: "8" }), workingRun(40, { tools: [] })));
  assert.equal(view.top(), view.bottom());
});

test("someone reading further up keeps the row they open and close in place", async (ctx) => {
  const value = task({
    runs: [foldedRun(10, { id: "8" }), longRun(60)].map((item, index) => ({
      ...item,
      id: String(index + 8),
    })),
  });
  const view = shownConversation(ctx, value);
  // The header is the first thing in view; what reads below it moves.
  view.scrollTo(60);
  assert.equal(view.at(foldHeader("8")), 0);
  view.click(foldHeader("8"));
  assert.equal(view.at(foldHeader("8")), 0);
  await view.recordsArrive();
  assert.equal(view.at(foldHeader("8")), 0);
  assert.equal(following(view.memory), false);
  view.click(foldHeader("8"));
  assert.equal(view.at(foldHeader("8")), 0);
  assert.equal(following(view.memory), false);
  assert.equal(jumpToLatestShown(), true);
});

test("records read again after a failure leave the reader's place", async (ctx) => {
  const value = task({ runs: [longRun(), foldedRun(10)] });
  const read = runToolsLoaderFor(value.runs);
  let fails = true;
  const view = shownConversation(ctx, value, {
    loadRunTools: async (...request) => {
      if (fails) throw new Error("Unavailable");
      return read(...request);
    },
  });
  openSteps(view);
  await act(async () => {});
  view.frame();
  view.scrollTo(view.bottom());
  assert.equal(following(view.memory), true);
  const place = view.at(groupHeader());
  fails = false;
  view.click(document.querySelector(".run-process-tools-action"));
  await act(async () => {});
  view.frame();
  assert.equal(document.querySelectorAll(".run-steps li").length, 10);
  assert.equal(view.at(groupHeader()), place);
  assert.equal(following(view.memory), false);
});

test("steps a turn shows by itself are followed, also while ones the user opened are read", async (ctx) => {
  // The turn stopped on ten calls that never ended, which it lists unasked.
  const calls = Array.from({ length: 30 }, (_, index) =>
    technicalTool({
      id: `call-${index}`,
      order: String(index + 1),
      ...(index < 20 ? {} : { state: "running", afterOutputCount: 1 }),
    }),
  );
  const stopped = run({
    phase: "stopped",
    terminal: terminal("stopped"),
    tools: calls,
    output: {
      ...run().output,
      commentary: [words(1)],
      response: "",
      responseKind: null,
    },
  });
  const view = shownConversation(ctx, task({ runs: [longRun(3), stopped] }));
  view.click(groupHeader());
  assert.equal(view.bottom(), 0);
  await view.recordsArrive("21");
  assert.equal(document.querySelectorAll(".run-steps li").length, 10);
  assert.equal(view.bottom() > 0, true);
  assert.equal(view.top(), view.bottom());
  assert.equal(following(view.memory), true);
  const place = view.at(groupHeader());
  await view.recordsArrive("1");
  assert.equal(view.at(groupHeader()), place);
  assert.equal(following(view.memory), false);
});

test("a control below what it opens stays in place, with the latest still in view", (ctx) => {
  function Command() {
    const [open, setOpen] = useState(false);
    return createElement(
      "section",
      null,
      createElement("pre", { "data-height": open ? 260 : 60 }, "command"),
      createElement(
        "button",
        {
          "data-height": 30,
          "aria-expanded": open,
          onClick: () => setOpen(!open),
        },
        "Whole command",
      ),
      createElement("p", { "data-height": 40 }, "Allow or deny"),
    );
  }
  const view = shownConversation(ctx, working(longRun(), workingRun(1)), {
    renderRunSupplement: ({ runId }) => runId === "9" && createElement(Command),
  });
  const control = () => screen.getByRole("button", { name: "Whole command" });
  const place = view.at(control());
  for (let index = 0; index < 2; index++) {
    view.click(control());
    assert.equal(view.at(control()), place);
    assert.equal(view.top(), view.bottom());
    assert.equal(following(view.memory), true);
  }
  // Someone reading above it stays with it too.
  view.scrollTo(view.bottom() - 100);
  const above = view.at(control());
  view.click(control());
  assert.equal(view.at(control()), above);
  assert.equal(following(view.memory), false);
});

test("going to the latest while opened records are read follows them", async (ctx) => {
  const view = shownConversation(ctx, working(longRun(), workingRun(1)));
  view.click(groupHeader());
  assert.equal(following(view.memory), false);
  view.scrollTo(view.bottom());
  assert.equal(following(view.memory), true);
  await view.recordsArrive();
  assert.equal(following(view.memory), true);
  assert.equal(view.top(), view.bottom());
});

test("a menu opened in the conversation changes nothing about following", (ctx) => {
  const live = (count) => working(longRun(3), workingRun(count));
  const view = shownConversation(ctx, live(40), {
    renderRunSupplement: () => createElement(MenuButton),
  });
  view.scrollTo(100);
  view.show(live(1));
  assert.equal(following(view.memory), false);
  const menu = () => screen.getAllByRole("button", { name: "Menu" }).at(-1);
  view.click(menu());
  view.click(menu());
  assert.equal(following(view.memory), false);
});
function MenuButton() {
  const [open, setOpen] = useState(false);
  return createElement(
    "button",
    {
      "aria-haspopup": "menu",
      "aria-expanded": open,
      onClick: () => setOpen(!open),
    },
    "Menu",
  );
}

test("content that opens by itself is followed, also after a click that left it closed", (ctx) => {
  let openCard;
  function BusyCard() {
    const [open, setOpen] = useState(false);
    openCard = () => setOpen(true);
    return createElement(
      "section",
      null,
      createElement("button", { "aria-expanded": open }, "Busy"),
      open && createElement("p", { "data-height": 300 }, "Content"),
    );
  }
  const view = shownConversation(ctx, working(longRun(), workingRun(1)), {
    renderRunSupplement: ({ runId }) =>
      runId === "9" && createElement(BusyCard),
  });
  const card = () => screen.getByRole("button", { name: "Busy" });
  const bottom = view.bottom();
  view.click(card());
  act(() => openCard());
  view.frame();
  assert.equal(card().getAttribute("aria-expanded"), "true");
  assert.equal(view.bottom() > bottom, true);
  assert.equal(view.top(), view.bottom());
  assert.equal(following(view.memory), true);
});

test("Task reading restoration and short content do not automatically page history", () => {
  const memory = createTaskReadingMemory();
  let loads = 0;
  const history = { available: true, loading: false, onLoad: () => loads++ };
  const first = task({ id: "task-a", runs: [run({ id: "9" })] });
  const second = task({ id: "task-b", runs: [run({ id: "19" })] });
  memory.reading.set(second.id, { scrollTop: 60, followingLatest: false });
  const view = render(
    taskContentElement(first, "1", { memory, history, synchronized: true }),
  );
  const viewport = document.querySelector(".ai-conversation-viewport");
  let height = 1000;
  Object.defineProperties(viewport, {
    scrollHeight: { configurable: true, get: () => height },
    clientHeight: { configurable: true, value: 400 },
    scrollTop: { configurable: true, writable: true, value: 180 },
  });
  fireEvent.scroll(viewport);
  scrollEnd(viewport);
  view.rerender(
    taskContentElement(second, "2", { memory, history, synchronized: true }),
  );
  assert.equal(viewport.scrollTop, 60);
  fireEvent.scroll(viewport);
  assert.equal(loads, 0);
  viewport.scrollTop = 40;
  fireEvent.scroll(viewport);
  assert.equal(loads, 1);
  view.rerender(
    taskContentElement(first, "3", { memory, history, synchronized: true }),
  );
  assert.equal(viewport.scrollTop, 180);
  fireEvent.scroll(viewport);
  assert.equal(loads, 1);
  height = 400;
  viewport.scrollTop = 0;
  fireEvent.scroll(viewport);
  assert.equal(loads, 1);
  fireEvent.wheel(viewport, { deltaY: -100 });
  assert.equal(loads, 2); // Short pages still accept deliberate upward browsing.
});

test("keyboard history paging works at the top without consuming nested scroll or form input", () => {
  let loads = 0;
  const history = { available: true, loading: false, onLoad: () => loads++ };
  render(
    taskContentElement(task({ runs: [run({ id: "9" })] }), "1", {
      history,
      synchronized: true,
    }),
  );
  const viewport = document.querySelector(".ai-conversation-viewport");
  Object.defineProperty(viewport, "scrollTop", {
    configurable: true,
    writable: true,
    value: 0,
  });
  const nested = document.createElement("pre");
  Object.defineProperties(nested, {
    scrollTop: { configurable: true, writable: true, value: 20 },
    scrollHeight: { configurable: true, value: 500 },
    clientHeight: { configurable: true, value: 200 },
  });
  viewport.append(nested);
  fireEvent.wheel(nested, { deltaY: -100 });
  fireEvent.keyDown(nested, { key: "PageUp" });
  assert.equal(loads, 0);
  const input = document.createElement("textarea");
  viewport.append(input);
  fireEvent.keyDown(input, { key: "Home" });
  fireEvent.keyDown(viewport, { key: "ArrowDown" });
  assert.equal(loads, 0);
  assert.equal(viewport.tabIndex, 0);
  fireEvent.keyDown(viewport, { key: "PageUp" });
  assert.equal(loads, 1);
  fireEvent.keyDown(viewport, { key: "PageUp" });
  assert.equal(loads, 1);
});

test("text selected across an audio player quotes the reply and nothing of the player, which keeps its file menu", async (ctx) => {
  // jsdom lays nothing out: a selection is drawn over the first 100 pixels.
  window.Range.prototype.getClientRects = () => [
    { left: 0, top: 0, right: 100, bottom: 100 },
  ];
  ctx.after(() => delete window.Range.prototype.getClientRects);
  const added = [];
  const speech = {
    id: "01".repeat(16),
    displayPath: "generated-audio/speech.mp3",
    kind: "audio",
    anchor: null,
    sizeBytes: "417",
    redacted: false,
  };
  const view = render(
    createElement(
      FileMenuProvider,
      {
        value: {
          connected: true,
          canReference: true,
          perform: async () => null,
        },
      },
      taskContentElement(
        task({
          runs: [
            run({
              outputs: [speech],
              output: { ...run().output, response: "Here is the audio" },
            }),
            run({
              id: "10",
              input: { kind: "text", text: "Make it shorter", redacted: false },
              output: { ...run().output, response: "Done" },
            }),
          ],
        }),
        "1",
        {
          outputsEnabled: true,
          quotesAvailable: true,
          onAddQuotes: (quotes) => added.push(...quotes),
          loadFilePreview: async () => ({
            state: "ready",
            content: "",
            truncated: false,
            redacted: false,
            audio: {
              src: "blob:speech",
              version: "speech",
              valid: () => true,
              subscribe: () => () => {},
            },
          }),
        },
      ),
    ),
  );
  const player = await within(view.container).findByRole("group", {
    name: "speech.mp3",
  });
  assert.match(player.textContent, /speech\.mp3.*0:00/);
  const before = screen.getByText("Here is the audio");
  const after = screen.getByText("Make it shorter");
  // The player reads between the two, so the selection holds it.
  assert.ok(
    before.compareDocumentPosition(player) & Node.DOCUMENT_POSITION_FOLLOWING &&
      player.compareDocumentPosition(after) & Node.DOCUMENT_POSITION_FOLLOWING,
  );
  const rightClick = (element) =>
    act(async () => {
      const at = { button: 2, clientX: 10, clientY: 10 };
      fireEvent.mouseDown(element, at);
      fireEvent.contextMenu(element, at);
    });
  const selection = document.getSelection();
  const select = () =>
    selection.setBaseAndExtent(before.firstChild, 0, after.firstChild, 15);
  select();
  assert.match(selection.toString(), /speech\.mp3/);
  await rightClick(after);
  await act(async () =>
    fireEvent.click(screen.getByRole("menuitem", { name: "Add to chat" })),
  );
  assert.deepEqual(added, [
    { source: "assistant", text: "Here is the audio" },
    { source: "user", text: "Make it shorter" },
  ]);
  await waitFor(() => assert.equal(screen.queryAllByRole("menu").length, 0));

  select();
  await rightClick(player);
  assert.deepEqual(
    screen.getAllByRole("menu").map((menu) => menu.getAttribute("aria-label")),
    ["File actions"],
  );
  selection.removeAllRanges();
});

test("the keys and the wheel of a menu do not page the conversation it is in", async () => {
  let loads = 0;
  render(
    createElement(
      FileMenuProvider,
      {
        value: {
          connected: true,
          canReference: true,
          perform: async () => null,
        },
      },
      taskContentElement(
        task({
          currentRunId: "9",
          runs: [linkedRun("p0-file-report.txt", [reportReference])],
        }),
        "1",
        {
          history: { available: true, loading: false, onLoad: () => loads++ },
          workspaceIdentity: { workspaceId: "1", workspaceEpoch: "2" },
          onPreviewWorkspaceFile() {},
        },
      ),
    ),
  );
  await act(async () =>
    fireEvent.contextMenu(
      screen.getByRole("button", { name: "Preview p0-file-report.txt" }),
    ),
  );
  const menu = await screen.findByRole("menu", { name: "File actions" });
  fireEvent.keyDown(menu, { key: "PageUp" });
  fireEvent.wheel(menu, { deltaY: -100 });
  assert.equal(loads, 0);
  fireEvent.keyDown(document.querySelector(".ai-conversation-viewport"), {
    key: "PageUp",
  });
  assert.equal(loads, 1);
});

test("a call that failed while the turn goes on is only named, and opens to its exact reason", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const value = task({
    currentRunId: "9",
    currentRunPhase: "running",
    runs: [
      run({
        phase: "running",
        terminal: null,
        activity: { kind: "waiting_model" },
        output: { ...run().output, response: "", responseKind: null },
        tools: [
          {
            id: "tool-7",
            order: "1",
            name: "Bash",
            input: "private input",
            progress: "",
            content: "",
            state: "failed",
            isError: true,
            errorDetail: "Operation failed",
            elapsedMs: "0",
            inputTruncated: false,
            progressTruncated: false,
            contentTruncated: false,
            redacted: false,
            fileRefs: [],
          },
        ],
      }),
    ],
  });
  render(taskContentElement(value));
  const line = screen.getByRole("button", {
    name: "Run a command didn't work",
  });
  assert.equal(line.getAttribute("aria-expanded"), "false");
  assert.equal(screen.queryByText("Operation failed"), null);
  await user.click(line);
  assert.ok(screen.getByText("Operation failed"));
  await user.click(
    screen.getByRole("button", {
      name: "Show or hide details for Run a command",
    }),
  );
  const detail = screen.getByRole("region", {
    name: "Details for Run a command",
  });
  assert.ok(within(detail).getByText("Operation failed"));
  assert.equal(screen.queryByText("private input"), null);
});

test("restored terminal notices stay silent and only observed active-to-terminal transitions announce", () => {
  const failed = task({
    runs: [run({ phase: "failed", terminal: terminal("failed", "timeout") })],
  });
  const view = render(taskContentElement(failed));
  assert.equal(
    view.container.querySelector(".ai-activity-copy").getAttribute("aria-live"),
    null,
  );
  const active = task({
    runs: [
      run({
        phase: "running",
        terminal: null,
        activity: { kind: "waiting_model" },
      }),
    ],
  });
  view.rerender(taskContentElement(active, "2"));
  view.rerender(taskContentElement(failed, "3"));
  assert.equal(
    view.container.querySelector(".ai-activity-copy").getAttribute("aria-live"),
    "polite",
  );
  view.rerender(taskContentElement(structuredClone(failed), "4"));
  assert.equal(
    view.container.querySelector(".ai-activity-copy").getAttribute("aria-live"),
    null,
  );
});

test("completed empty response shows completion and a compact explanation", () => {
  const value = task({
    runs: [
      run({
        phase: "completed",
        terminal: terminal("completed"),
        output: {
          commentary: [],
          response: "",
          responseKind: "final",
          provisional: "",
          redacted: false,
          provisionalRedacted: false,
        },
      }),
    ],
  });
  const html = renderTaskContent(value, "zh-CN");
  assert.match(html, /class="run-terminal-heading">已完成/);
  assert.match(html, />本轮未返回回复</);
  assert.doesNotMatch(html, />工作已完成</);
});

test("a plain completed reply shows the completion title and recorded time above its answer", () => {
  const reply = run({ elapsedMs: "5085" });
  const element = (value, revision) =>
    taskContentElement(task({ runs: [value] }), revision, {}, "zh-CN");
  const view = render(element(reply, "1"));
  const heading = () => view.container.querySelector(".run-terminal-heading");
  const answer = screen.getByText(reply.output.response);
  assert.equal(heading().textContent, "已完成 · 0:05");
  assert.ok(
    heading().compareDocumentPosition(answer) &
      Node.DOCUMENT_POSITION_FOLLOWING,
  );
  assert.equal(view.container.querySelector(".run-process-fold"), null);

  view.rerender(element({ ...reply, elapsedMs: "0" }, "2"));
  assert.equal(heading().textContent, "已完成 · 0:00");

  view.rerender(element({ ...reply, elapsedMs: null }, "3"));
  assert.equal(heading().textContent, "已完成");
});

test("partial output and terminal failure render one composite notice", () => {
  const value = task({
    runs: [
      run({
        phase: "failed",
        terminal: terminal("failed", "timeout"),
        output: {
          commentary: [],
          response: "An incomplete answer",
          responseKind: "partial",
          provisional: "",
          redacted: false,
          provisionalRedacted: false,
        },
      }),
    ],
  });
  const markup = renderTaskContent(value);
  assert.match(markup, /Response incomplete\./);
  assert.match(markup, /timed out/i);
  assert.equal((markup.match(/class="ai-activity"/g) ?? []).length, 1);
  assert.doesNotMatch(markup, />Work failed</);
  // The reply's status bar is its last line, under the notice.
  assert.ok(
    markup.indexOf('class="ai-activity"') <
      markup.indexOf('class="message-info-bar" data-role="assistant"'),
  );
});

test("budget refusal offers compaction and exact resend, and save pressure has a separate notice", () => {
  for (const cause of ["conversation_too_large", "admission_budget_unknown"]) {
    const root = run({
      phase: "failed",
      submission: {
        operationId: "original",
        receivedAtUnixMs: null,
        anchorRunId: null,
        afterOutputCount: 0,
        presentationOrder: "1",
      },
      terminal: {
        ...terminal("failed", cause),
        feedback: {
          guidance: "compact_conversation",
          reason: null,
          retryUnsent: true,
        },
      },
    });
    const value = task({
      runs: [root],
      compactBlocker: null,
      checkpointLimitAtRun: "7",
    });
    for (const locale of ["en-US", "zh-CN"]) {
      const html = renderTaskContent(value, locale, {
        onCompact() {},
        onRetryInput() {},
        onDiscardInputRetry() {},
        onContinueRun() {},
        synchronized: true,
      });
      for (const id of [
        "run.compact_conversation",
        "input.retry_original",
        "input.discard_retry",
      ])
        assert.ok(html.includes(translate(locale, id)), id);
      // The exact resend is the way back: nothing offers to continue it.
      assert.ok(!html.includes(">" + translate(locale, "run.continue") + "<"));
      assert.ok(
        html.includes(translate(locale, "run.save_limit", { run: "7" })),
      );
      assert.ok(!html.includes(translate(locale, "run.review_draft")));
      const blocked = renderTaskContent(
        { ...value, compactBlocker: "task_busy" },
        locale,
        { onCompact() {} },
      );
      assert.ok(
        !blocked.includes(
          ">" + translate(locale, "run.compact_conversation") + "<",
        ),
      );
    }
  }
});

test("a message that waited through a failed model switch offers its resend on the failure card", () => {
  // Product caps the preparation a message waited through: it fails with
  // binding_unavailable and keeps its input for an explicit resend.
  const record = {
    submission: {
      operationId: "waited",
      receivedAtUnixMs: null,
      presentationOrder: null,
      anchorRunId: null,
      afterOutputCount: 0,
    },
    input: {
      kind: "text",
      text: "Send this on the new model",
      redacted: false,
    },
    state: "failed",
    reason: "binding_unavailable",
    retryAvailable: true,
  };
  const value = task({ inputSubmissions: [record] });
  const retried = [];
  render(
    taskContentElement(value, "1", {
      onRetryInput: (...args) => retried.push(args),
      onDiscardInputRetry() {},
    }),
  );
  assert.ok(screen.getByText("Not executed"));
  assert.ok(
    screen.getByText("This task's execution setup is no longer available."),
  );
  const resend = screen.getByRole("button", {
    name: "Resend original message",
  });
  assert.equal(resend.disabled, false);
  fireEvent.click(resend);
  assert.deepEqual(retried, [[value.id, "waited"]]);
});

test("nothing is sent again while another application has the conversation, and all else about it stays", () => {
  const submission = (operationId) => ({
    operationId,
    receivedAtUnixMs: null,
    presentationOrder: null,
    anchorRunId: null,
    afterOutputCount: 0,
  });
  const record = (operationId, state, reason) => ({
    submission: submission(operationId),
    input: { kind: "text", text: operationId, redacted: false },
    state,
    reason,
    retryAvailable: true,
  });
  const runs = [
    run({
      phase: "failed",
      submission: submission("refused"),
      terminal: {
        ...terminal("failed", "conversation_too_large"),
        feedback: {
          guidance: "compact_conversation",
          reason: null,
          retryUnsent: true,
        },
      },
      additionalInputs: [
        {
          id: "1",
          afterOutputCount: 0,
          operationId: "not-taken-in",
          text: "not-taken-in",
          redacted: false,
          sequence: 1,
          adoptedTurn: null,
          order: "6",
          state: "unadopted",
          retryAvailable: true,
        },
      ],
    }),
  ];
  const inputSubmissions = [
    record("returned", "failed", "shared_conversation_unavailable"),
    record("stopped", "cancelled", null),
  ];
  const actions = {
    synchronized: true,
    onRetryInput() {},
    onDiscardInputRetry() {},
    onDeleteInput() {},
    onCompact() {},
  };
  const element = (sharing) =>
    taskContentElement(
      task({ runs, inputSubmissions, compactBlocker: null, ...sharing }),
      "1",
      actions,
    );
  const disabled = (id) =>
    screen
      .getAllByRole("button", { name: translate("en-US", id) })
      .map((button) => button.disabled);
  const view = render(element({}));
  for (const [sharing, held] of [
    [{}, false],
    [{ sharing: { controls: { send: true } } }, false],
    [{ sharing: { controls: { send: false } } }, true],
  ]) {
    view.rerender(element(sharing));
    // The message that came back, the refused one, and the one not taken in.
    assert.deepEqual(disabled("input.retry_original"), [held, held, held]);
    assert.deepEqual(disabled("input.resend"), [held]);
    assert.deepEqual(disabled("input.discard_retry"), [false, false, false]);
    assert.deepEqual(disabled("input.delete"), [false]);
    assert.deepEqual(disabled("run.compact_conversation"), [false]);
  }
});

test("typed Agent failures render accurate recovery guidance", () => {
  for (const [cause, guidance] of [
    ["tool_failure", "review_changes"],
    ["image_input_unsupported", "review_image_input"],
  ]) {
    const value = task({
      runs: [
        run({
          phase: "failed",
          terminal: {
            ...terminal("failed", cause),
            feedback: { guidance, reason: null },
          },
        }),
      ],
    });
    for (const locale of ["en-US", "zh-CN"]) {
      const html = renderTaskContent(value, locale);
      assert.ok(html.includes(translate(locale, `cause.${cause}`)));
      assert.ok(html.includes(translate(locale, `run.guidance.${guidance}`)));
    }
  }
});

test("provider failure notices explain impact without duplicating diagnostics", () => {
  const failedWithoutResponse = task({
    runs: [
      run({
        phase: "failed",
        output: {
          commentary: [],
          response: "",
          responseKind: null,
          provisional: "",
          redacted: false,
          provisionalRedacted: false,
        },
        terminal: terminal("failed", "provider_failure"),
      }),
    ],
  });
  const absent = renderTaskContent(failedWithoutResponse);
  assert.match(absent, />Model service request failed</);
  assert.doesNotMatch(absent, /No response was generated\./);
  assert.doesNotMatch(
    absent,
    /MetaWork did not receive additional diagnostics for this run\./,
  );
  // Continue is the Host's offer for this turn, never inferred from its cause.
  const continued = [];
  const view = render(
    taskContentElement(failedWithoutResponse, "1", {
      onContinueRun: (...args) => continued.push(args),
    }),
  );
  assert.ok(screen.queryByRole("button", { name: "Continue" }) === null);
  view.rerender(
    taskContentElement(
      task({
        runs: [
          {
            ...failedWithoutResponse.runs[0],
            recovery: { action: "continue", blocker: null },
          },
        ],
      }),
      "2",
      { onContinueRun: (...args) => continued.push(args) },
    ),
  );
  fireEvent.click(screen.getByRole("button", { name: "Continue" }));
  assert.deepEqual(continued, [[failedWithoutResponse.id, "9", "Continue"]]);
  assert.ok(
    screen.queryByRole("button", { name: "Use instruction again" }) === null,
  );
  cleanup();

  const partialWithWithheldDiagnostic = task({
    runs: [
      run({
        phase: "failed",
        output: {
          commentary: [],
          response: "Partial result",
          responseKind: "partial",
          provisional: "",
          redacted: false,
          provisionalRedacted: false,
        },
        terminal: terminal("failed", "provider_failure", "withheld"),
      }),
    ],
  });
  const withheld = renderTaskContent(partialWithWithheldDiagnostic);
  assert.match(withheld, /Response incomplete\./);
  assert.doesNotMatch(withheld, /current security boundary/);

  for (const unsupportedGuess of [
    /401/i,
    /rate limit/i,
    /network/i,
    /api key/i,
  ]) {
    assert.doesNotMatch(absent, unsupportedGuess);
    assert.doesNotMatch(withheld, unsupportedGuess);
  }
});

test("completed replies do not add a menu only to report a problem", () => {
  render(taskContentElement(task({ runs: [run()] }), "1", { onReport() {} }));
  assert.equal(screen.queryByRole("button", { name: "Run actions" }), null);
  assert.equal(screen.queryByText("Report a problem"), null);
});

async function reportRunError(user) {
  await user.click(screen.getByRole("button", { name: "Run actions" }));
  const report = await screen.findByRole("menuitem", {
    name: "Report this error",
  });
  assert.equal(
    screen.queryByRole("menuitem", { name: "View run details" }),
    null,
  );
  await user.click(report);
  assert.equal(screen.queryByRole("dialog"), null);
}

test("the Run menu reports the exact historical failure without a details dialog", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const historical = run({
    id: "8",
    phase: "failed",
    execution: {
      generation: "4",
      protocol: "openai_responses",
      model: "historical-model",
    },
    output: {
      commentary: [],
      response: "",
      responseKind: null,
      provisional: "",
      redacted: false,
      provisionalRedacted: false,
    },
    terminal: terminal("failed", "provider_failure", "withheld"),
  });
  const current = run({ id: "9" });
  const value = task({ runs: [historical, current] });

  const reports = [];
  render(
    taskContentElement(value, "1", {
      onReport: (request) => reports.push(request),
    }),
  );
  assert.ok(screen.getByText("Model service request failed"));
  assert.equal(
    screen.getByText("historical-model").closest(".message-info-bar")?.dataset
      .latest,
    "false",
  );
  await reportRunError(user);
  assert.deepEqual(reports, [
    {
      kind: "error",
      taskId: "3",
      sessions: ["3"],
      runId: "8",
      model: "historical-model",
      errorSummary: "Model service request failed",
      diagnostics: { source: "run", category: "provider_failure" },
    },
  ]);
});

test("tool-loop feedback offers Continue only while the Host offers it and the Task is idle", () => {
  const stopped = run({
    phase: "stopped",
    input: { kind: "text", text: "Check the changed files", redacted: false },
    terminal: {
      ...terminal("stopped", "tool_failure"),
      feedback: { guidance: "review_changes", reason: null },
    },
    recovery: { action: "continue", blocker: null },
  });
  const value = task({ runs: [stopped] });
  const continued = [];
  const ready = {
    synchronized: true,
    onContinueRun: (...args) => continued.push(args),
  };
  const view = render(taskContentElement(value, "1", ready));
  const notice = view.container.querySelector(
    ".run-terminal-feedback [data-state=stopped]",
  );
  assert.match(notice.textContent, /Work stopped/);
  assert.match(notice.textContent, /repeated tool calls made no progress/);
  assert.match(notice.textContent, /Review any resulting changes/);
  assert.match(notice.textContent, /send a message to continue/);
  const action = () => screen.queryByRole("button", { name: "Continue" });
  assert.equal(action().dataset.primary, "true");
  assert.equal(action().title, translate("en-US", "run.continue_help"));
  fireEvent.click(action());
  // The Host holds the turn's request: Continue names the turn and the
  // message the user sees, never a copy of the input.
  assert.deepEqual(continued, [[value.id, stopped.id, "Continue"]]);
  view.rerender(
    taskContentElement(value, "1", { ...ready, responseDisabled: true }),
  );
  assert.equal(action().disabled, true);
  view.rerender(
    taskContentElement(value, "1", { ...ready, synchronized: false }),
  );
  assert.ok(action() === null);
  // Nothing is offered while anything else holds the Task: a queued
  // message runs first, and an approval change is under way.
  const queued = {
    submission: {
      operationId: "queued",
      receivedAtUnixMs: null,
      presentationOrder: null,
      anchorRunId: stopped.id,
      afterOutputCount: 0,
    },
    input: { kind: "text", text: "Next question", redacted: false },
    state: "waiting",
    reason: null,
    queue: { phase: "queued", insertBlocker: null, insertNotice: null },
  };
  for (const held of [
    { inputSubmissions: [queued] },
    { approvalChange: { operationId: "mode", targetMode: "full_access" } },
  ]) {
    view.rerender(
      taskContentElement(task({ runs: [stopped], ...held }), "1", ready),
    );
    assert.ok(action() === null);
  }
  // Without the Host's offer there is nothing to continue.
  view.rerender(
    taskContentElement(
      task({ runs: [{ ...stopped, recovery: null }] }),
      "1",
      ready,
    ),
  );
  assert.ok(action() === null);
  assert.equal(continued.length, 1);
});

test("a failed request offers Retry in Continue's place, and its retry reads under the failed card with no user message", () => {
  for (const locale of ["zh-CN", "en-US"]) {
    const failed = run({
      id: "9",
      phase: "failed",
      input: { kind: "text", text: "Check the release", redacted: false },
      output: {
        ...run().output,
        response: "",
        responseKind: null,
        provisional: "",
      },
      terminal: {
        ...terminal("failed", "agent_failure"),
        feedback: { guidance: "none", reason: null },
      },
      recovery: { action: "retry", blocker: null },
    });
    const value = task({ runs: [failed] });
    const retried = [];
    const ready = {
      synchronized: true,
      onRetryRun: (...args) => retried.push(args),
      onContinueRun() {},
    };
    const view = render(taskContentElement(value, "1", ready, locale));
    const button = (id) =>
      screen.queryByRole("button", { name: translate(locale, id) });
    assert.ok(button("run.continue") === null);
    const retry = button("run.retry");
    assert.equal(retry.dataset.primary, "true");
    assert.equal(retry.title, translate(locale, "run.retry_help"));
    fireEvent.click(retry);
    assert.deepEqual(retried, [[value.id, failed.id]]);

    const users = () =>
      view.container.querySelectorAll('.ai-message[data-role="user"]').length;
    assert.equal(users(), 1);
    const submission = (operationId) => ({
      operationId,
      receivedAtUnixMs: null,
      presentationOrder: null,
      anchorRunId: failed.id,
      afterOutputCount: 0,
    });
    // One that could not start says why, with nothing to resend or delete.
    const unstarted = {
      submission: submission("unstarted"),
      input: { kind: "retry" },
      state: "failed",
      reason: "session_capacity",
      blockingTaskId: null,
      retryAvailable: false,
      inputSize: null,
      queue: null,
    };
    view.rerender(
      taskContentElement(
        task({ runs: [failed], inputSubmissions: [unstarted] }),
        "1",
        ready,
        locale,
      ),
    );
    const line = view.container.querySelector(
      '[data-operation-id="unstarted"]',
    );
    assert.ok(line.textContent.includes(translate(locale, "input.unexecuted")));
    assert.equal(line.querySelectorAll("button").length, 0);
    assert.equal(users(), 1);
    assert.ok(button("run.retry") !== null);

    // Its Run: the failed card stays, the reply follows it, and the user's
    // one message is still the last one the user sent.
    const reply = run({
      id: "10",
      input: { kind: "retry" },
      submission: submission("retry"),
      output: { ...run().output, response: "The release is ready" },
    });
    view.rerender(
      taskContentElement(
        task({ runs: [{ ...failed, recovery: null }, reply] }),
        "1",
        ready,
        locale,
      ),
    );
    assert.equal(users(), 1);
    const exchanges = [...view.container.querySelectorAll(".ai-exchange")];
    assert.deepEqual(
      exchanges.map((node) => node.dataset.runId),
      ["9", "10"],
    );
    assert.equal(
      exchanges[0].querySelectorAll(".run-terminal-feedback [data-state]")
        .length,
      1,
    );
    assert.ok(exchanges[1].textContent.includes("The release is ready"));
    assert.ok(button("run.retry") === null);
    view.unmount();
  }
});

test("model error notices show service text literally and keep settings and retry explicit", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const detail = JSON.parse(
    await readFile(
      new URL("../src/product/control/model_error.fixture", import.meta.url),
      "utf8",
    ),
  );
  detail.message = "<img src=x onerror=alert(1)>";
  const value = task({
    runs: [
      run({
        phase: "failed",
        terminal: {
          ...terminal("failed", "provider_failure"),
          environmentFault: null,
          modelError: detail,
          feedback: { guidance: "account_settings", reason: null },
        },
        recovery: { action: "continue", blocker: null },
      }),
    ],
  });
  const opened = [],
    continued = [];
  render(
    taskContentElement(value, "1", {
      synchronized: true,
      onOpenSettings: (target) => opened.push(target),
      onContinueRun: (...args) => continued.push(args),
    }),
  );
  assert.ok(
    screen.getByText("The model service could not verify your credentials."),
  );
  const notice = document.querySelector(".run-terminal-activity");
  assert.ok(within(notice).getByText(detail.message));
  assert.ok(notice.querySelector("img") === null);
  assert.ok(notice.querySelector("a") === null);
  await user.click(
    screen.getByRole("button", { name: "Open account settings" }),
  );
  assert.deepEqual(opened, ["account"]);
  assert.equal(continued.length, 0);
  assert.ok(screen.queryByRole("dialog") === null);
  // The settings page is the card's action; Continue waits in the menu.
  assert.ok(screen.queryByRole("button", { name: "Continue" }) === null);
  await user.click(screen.getByRole("button", { name: "Run actions" }));
  await user.click(await screen.findByRole("menuitem", { name: "Continue" }));
  assert.deepEqual(continued, [[value.id, "9", "Continue"]]);
});

async function withClipboard(value, fn) {
  const original = Object.getOwnPropertyDescriptor(
    dom.window.navigator,
    "clipboard",
  );
  Object.defineProperty(dom.window.navigator, "clipboard", {
    configurable: true,
    value,
  });
  try {
    return await fn();
  } finally {
    if (original) {
      Object.defineProperty(dom.window.navigator, "clipboard", original);
    } else {
      delete dom.window.navigator.clipboard;
    }
  }
}

test("both locales show provider error messages directly and follow Host collapseDetails and guidance", async () => {
  const detail = JSON.parse(
    await readFile(
      new URL("../src/product/control/model_error.fixture", import.meta.url),
      "utf8",
    ),
  );
  const directCategories = [
    "authentication",
    "permission",
    "payment_required",
    "not_found",
    "invalid_request",
    "context_window",
    "rate_limited",
    "overloaded",
    "server_error",
    "timeout",
    "connection",
    "stream_interrupted",
    "output_limit",
    "unexpected_html",
    "unknown",
  ];
  const collapsedCases = [
    {
      label: "metask connection",
      category: "connection",
      overrides: {
        source: "metask",
        httpStatus: null,
        code: null,
        type: null,
        requestId: null,
        hostRedacted: false,
      },
      feedback: {
        guidance: "check_network",
        reason: null,
        collapseDetails: true,
      },
      expectedGuidanceKey: "run.guidance.check_network",
    },
    {
      label: "custom provider connection",
      category: "connection",
      overrides: {
        source: "custom_provider",
        httpStatus: null,
        code: null,
        type: null,
        requestId: null,
        hostRedacted: false,
      },
      feedback: {
        guidance: "check_network_and_endpoint",
        reason: null,
        collapseDetails: true,
      },
      expectedGuidanceKey: "run.guidance.check_network_and_endpoint",
    },
    {
      label: "transport timeout",
      category: "timeout",
      overrides: {
        httpStatus: null,
        code: null,
        type: null,
        requestId: null,
        hostRedacted: false,
      },
      feedback: {
        guidance: "none",
        reason: null,
        collapseDetails: true,
      },
      expectedGuidanceKey: null,
    },
    {
      label: "stream_interrupted",
      category: "stream_interrupted",
      overrides: {
        httpStatus: 200,
        code: "***",
        type: null,
        requestId: "**** ****",
        hostRedacted: true,
        attempts: "3",
      },
      feedback: {
        guidance: "none",
        reason: null,
        collapseDetails: true,
      },
      expectedGuidanceKey: null,
    },
  ];
  for (const locale of ["en-US", "zh-CN"]) {
    // When Host omits collapseDetails, every category — including connection,
    // timeout, and stream_interrupted — renders inline without collapsing or
    // inventing network guidance.
    for (const category of directCategories) {
      const html = renderTaskContent(
        task({
          runs: [
            run({
              phase: "failed",
              output: {
                commentary: [],
                response: "",
                responseKind: null,
                provisional: "",
                redacted: false,
                provisionalRedacted: false,
              },
              terminal: {
                ...terminal("failed", "provider_failure"),
                environmentFault: null,
                modelError: {
                  ...detail,
                  category,
                  httpStatus: null,
                  code: null,
                  type: null,
                  hostRedacted: false,
                  message: "Upstream said: quota <b>1</b>",
                },
              },
            }),
          ],
        }),
        locale,
      );
      const container = document.createElement("div");
      container.innerHTML = html;
      const notice = container.querySelector(".run-terminal-activity");
      assert.ok(
        notice.textContent.includes(
          translate(locale, `run.model_error.category.${category}`),
        ),
      );
      assert.equal(notice.querySelectorAll(".ai-activity-copy > p").length, 1);
      const detailNode = notice.querySelector(".ai-activity-detail");
      assert.equal(detailNode?.tagName, "DIV");
      assert.equal(
        detailNode.querySelector(".run-service-message").textContent,
        "Upstream said: quota <b>1</b>",
      );
      assert.equal(
        notice.querySelectorAll("details.run-error-details").length,
        0,
      );
      assert.equal(notice.querySelectorAll("b").length, 0);
      assert.equal(
        notice.textContent.includes(
          translate(locale, "run.guidance.check_network"),
        ),
        false,
      );
      assert.equal(
        notice.textContent.includes(
          translate(locale, "run.guidance.check_network_and_endpoint"),
        ),
        false,
      );
    }

    for (const {
      label,
      category,
      overrides,
      feedback,
      expectedGuidanceKey,
    } of collapsedCases) {
      const user = userEvent.setup({ document: dom.window.document });
      const view = render(
        taskContentElement(
          task({
            runs: [
              run({
                phase: "failed",
                output: {
                  commentary: [],
                  response: "",
                  responseKind: null,
                  provisional: "",
                  redacted: false,
                  provisionalRedacted: false,
                },
                terminal: {
                  ...terminal("failed", "provider_failure"),
                  environmentFault: null,
                  feedback,
                  modelError: {
                    ...detail,
                    category,
                    ...overrides,
                    message: "Upstream said: quota <b>1</b>",
                  },
                },
              }),
            ],
          }),
          "1",
          {},
          locale,
        ),
      );
      const notice = view.container.querySelector(".run-terminal-activity");
      assert.ok(
        notice.textContent.includes(
          translate(locale, `run.model_error.category.${category}`),
        ),
      );
      assert.equal(notice.querySelectorAll(".ai-activity-copy > p").length, 1);
      assert.equal(
        notice.querySelector(".run-service-message")?.textContent ?? null,
        null,
      );
      for (const guidanceKey of [
        "run.guidance.check_network",
        "run.guidance.check_network_and_endpoint",
      ]) {
        assert.equal(
          notice.textContent.includes(translate(locale, guidanceKey)),
          expectedGuidanceKey === guidanceKey,
          `${locale} ${label} ${guidanceKey}`,
        );
      }
      const details = notice.querySelector("details.run-error-details");
      assert.ok(details);
      assert.equal(details.open, false);
      const summary = details.querySelector("summary");
      assert.equal(
        summary.textContent,
        translate(locale, "run.model_error.details"),
      );
      assert.equal(summary.hasAttribute("tabindex"), false);
      const chevron = summary.querySelector(".run-error-details-chevron");
      assert.ok(chevron?.querySelector("svg"));
      assert.equal(chevron.getAttribute("aria-hidden"), "true");

      await user.click(summary);
      assert.equal(details.open, true);
      assert.equal(
        notice.querySelector(".run-service-message")?.textContent,
        "Upstream said: quota <b>1</b>",
      );
      assert.equal(notice.querySelectorAll("b").length, 0);
      // Fully masked code/requestId are omitted from DOM and copied text.
      assert.equal(details.textContent.includes("***"), false);

      const copied = [];
      await withClipboard(
        {
          async writeText(text) {
            copied.push(text);
          },
        },
        async () => {
          const copyButton = within(details).getByRole("button", {
            name: translate(locale, "run.model_error.copy_details"),
          });
          await user.click(copyButton);
          assert.equal(copied.length, 1);
          assert.ok(copied[0].includes("Upstream said: quota <b>1</b>"));
          assert.equal(copied[0].includes("***"), false);
          assert.equal(copyButton.dataset.copyState, "copied");
        },
      );

      await user.click(summary);
      assert.equal(details.open, false);
      assert.equal(
        notice.querySelector(".run-service-message")?.textContent ?? null,
        null,
      );
      view.unmount();
    }
  }

  // Unavailable clipboard degrades safely to failed state when copying details.
  {
    const user = userEvent.setup({ document: dom.window.document });
    const view = render(
      taskContentElement(
        task({
          runs: [
            run({
              phase: "failed",
              output: {
                commentary: [],
                response: "",
                responseKind: null,
                provisional: "",
                redacted: false,
                provisionalRedacted: false,
              },
              terminal: {
                ...terminal("failed", "provider_failure"),
                environmentFault: null,
                feedback: {
                  guidance: "check_network",
                  reason: null,
                  collapseDetails: true,
                },
                modelError: {
                  ...detail,
                  category: "connection",
                  source: "metask",
                  httpStatus: null,
                  code: null,
                  type: null,
                  requestId: null,
                  hostRedacted: false,
                  attempts: "2",
                  message: "ConnectionRefused",
                },
              },
            }),
          ],
        }),
        "1",
        {},
        "zh-CN",
      ),
    );
    const details = view.container.querySelector("details.run-error-details");
    await user.click(details.querySelector("summary"));
    assert.equal(details.open, true);
    const copyButton = within(details).getByRole("button", {
      name: translate("zh-CN", "run.model_error.copy_details"),
    });
    await withClipboard(undefined, async () => {
      await user.click(copyButton);
      assert.equal(copyButton.dataset.copyState, "failed");
      assert.equal(copyButton.textContent, translate("zh-CN", "copy.failed"));
    });
    view.unmount();
  }

  // Collapsed errors with only attempts or fully masked fields render no
  // empty disclosure while still showing Host guidance.
  {
    const view = render(
      taskContentElement(
        task({
          runs: [
            run({
              phase: "failed",
              output: {
                commentary: [],
                response: "",
                responseKind: null,
                provisional: "",
                redacted: false,
                provisionalRedacted: false,
              },
              terminal: {
                ...terminal("failed", "provider_failure"),
                environmentFault: null,
                feedback: {
                  guidance: "check_network_and_endpoint",
                  reason: null,
                  collapseDetails: true,
                },
                modelError: {
                  ...detail,
                  category: "connection",
                  source: "custom_provider",
                  message: "***",
                  hostRedacted: true,
                  code: "***",
                  httpStatus: null,
                  requestId: "****",
                  attempts: "3",
                },
              },
            }),
          ],
        }),
        "1",
        {},
        "zh-CN",
      ),
    );
    const notice = view.container.querySelector(".run-terminal-activity");
    assert.equal(
      notice.querySelectorAll("details.run-error-details").length,
      0,
    );
    assert.ok(
      notice.textContent.includes(
        translate("zh-CN", "run.guidance.check_network_and_endpoint"),
      ),
    );
    view.unmount();
  }
});

test("collapsed error details stay isolated across tasks, compose with partial replies, and stay outside aria-live on live failures", async () => {
  const detail = JSON.parse(
    await readFile(
      new URL("../src/product/control/model_error.fixture", import.meta.url),
      "utf8",
    ),
  );
  const collapsedTerminal = (category, guidance) => ({
    ...terminal("failed", "provider_failure"),
    environmentFault: null,
    feedback: { guidance, reason: null, collapseDetails: true },
    modelError: {
      ...detail,
      category,
      source: "metask",
      httpStatus: null,
      code: null,
      type: null,
      requestId: null,
      hostRedacted: false,
      attempts: "2",
      message: "ConnectionRefused",
    },
  });

  // 1. Expanding details in Task A must not leak into Task B (even with the
  // same Run id).
  {
    const user = userEvent.setup({ document: dom.window.document });
    const taskA = task({
      id: "3",
      runs: [
        run({
          id: "9",
          phase: "failed",
          terminal: collapsedTerminal("connection", "check_network"),
        }),
      ],
    });
    const taskB = task({
      id: "4",
      runs: [
        run({
          id: "9",
          phase: "failed",
          terminal: collapsedTerminal("connection", "check_network"),
        }),
      ],
    });
    const view = render(taskContentElement(taskA, "1", {}, "zh-CN"));
    const detailsA = view.container.querySelector("details.run-error-details");
    await user.click(detailsA.querySelector("summary"));
    assert.equal(detailsA.open, true);

    view.rerender(taskContentElement(taskB, "2", {}, "zh-CN"));
    const detailsB = view.container.querySelector("details.run-error-details");
    assert.equal(detailsB.open, false);
    view.unmount();
  }

  // 2. Partial reply with collapsed stream_interrupted keeps reply text,
  // incomplete headline, collapsible details, and Continue button together.
  {
    const user = userEvent.setup({ document: dom.window.document });
    const continued = [];
    const partialTask = task({
      runs: [
        run({
          id: "9",
          phase: "failed",
          output: {
            commentary: [],
            response: "Halfway answer before disconnect",
            responseKind: "partial",
            provisional: "",
            redacted: false,
            provisionalRedacted: false,
          },
          terminal: collapsedTerminal("stream_interrupted", "none"),
          recovery: { action: "continue", blocker: null },
        }),
      ],
    });
    const view = render(
      taskContentElement(
        partialTask,
        "1",
        {
          synchronized: true,
          onContinueRun: (...args) => continued.push(args),
        },
        "zh-CN",
      ),
    );
    assert.ok(screen.getByText("Halfway answer before disconnect"));
    const notice = view.container.querySelector(".run-terminal-activity");
    const headline = notice.querySelector(".ai-activity-copy > p").textContent;
    assert.ok(headline.includes("回复未完整生成"));
    assert.ok(headline.includes("传输中断"));
    const details = notice.querySelector("details.run-error-details");
    assert.equal(details.open, false);
    await user.click(details.querySelector("summary"));
    assert.equal(details.open, true);
    assert.ok(details.textContent.includes("ConnectionRefused"));
    await user.click(
      screen.getByRole("button", { name: translate("zh-CN", "run.continue") }),
    );
    assert.equal(continued.length, 1);
    view.unmount();
  }

  // 3. Live active-to-terminal failure announces headline and brief guidance
  // while keeping <details> and its expanded panel outside aria-live.
  {
    const user = userEvent.setup({ document: dom.window.document });
    const active = task({
      runs: [
        run({
          id: "9",
          phase: "running",
          terminal: null,
          activity: { kind: "waiting_model" },
        }),
      ],
    });
    const failed = task({
      runs: [
        run({
          id: "9",
          phase: "failed",
          terminal: collapsedTerminal("connection", "check_network"),
        }),
      ],
    });
    const view = render(taskContentElement(active, "1", {}, "zh-CN"));
    view.rerender(taskContentElement(failed, "2", {}, "zh-CN"));

    const notice = view.container.querySelector(".run-terminal-activity");
    const liveCopy = notice.querySelector(".ai-activity-copy");
    assert.equal(liveCopy.getAttribute("role"), "status");
    assert.equal(liveCopy.getAttribute("aria-live"), "polite");
    assert.ok(
      liveCopy.textContent.includes(
        translate("zh-CN", "run.model_error.category.connection"),
      ),
    );
    assert.ok(
      liveCopy.textContent.includes(
        translate("zh-CN", "run.guidance.check_network"),
      ),
    );
    assert.equal(liveCopy.querySelector(".ai-activity-detail")?.tagName, "DIV");

    const details = notice.querySelector("details.run-error-details");
    assert.equal(details.closest("[aria-live]") === null, true);
    assert.equal(details.closest('[role="status"]') === null, true);
    assert.equal(liveCopy.contains(details), false);

    await user.click(details.querySelector("summary"));
    const panel = details.querySelector(".run-error-details-panel");
    assert.ok(panel);
    assert.equal(panel.closest("[aria-live]") === null, true);
    const copyButton = within(details).getByRole("button", {
      name: translate("zh-CN", "run.model_error.copy_details"),
    });
    assert.equal(copyButton.closest("[aria-live]") === null, true);
    view.unmount();
  }
});

test("payment guidance offers settings only for a Metask account without claiming completed operations", async () => {
  const detail = JSON.parse(
    await readFile(
      new URL("../src/product/control/model_error.fixture", import.meta.url),
      "utf8",
    ),
  );
  for (const locale of ["en-US", "zh-CN"]) {
    for (const source of ["metask", "custom_provider", null]) {
      for (const partial of [false, true]) {
        const recovery = source === "metask" ? "account_settings" : "none";
        const value = task({
          runs: [
            run({
              phase: "failed",
              output: {
                commentary: [],
                response: partial ? "Retained partial answer" : "",
                responseKind: partial ? "partial" : null,
                provisional: "",
                redacted: false,
                provisionalRedacted: false,
              },
              tools: [technicalTool({ state: "failed", isError: true })],
              fileChanges: { observation: "incomplete", changes: [] },
              terminal: {
                ...terminal("failed", "provider_failure"),
                environmentFault: null,
                modelError: {
                  ...detail,
                  category: "payment_required",
                  source,
                },
                feedback: { guidance: recovery, reason: null },
              },
              recovery: { action: "continue", blocker: null },
            }),
          ],
        });
        const opened = [],
          continued = [];
        const view = render(
          taskContentElement(
            value,
            "1",
            {
              synchronized: true,
              fileChangesEnabled: true,
              onOpenSettings: (target) => opened.push(target),
              onContinueRun: (...args) => continued.push(args),
            },
            locale,
          ),
        );
        const notice = view.container.querySelector(".run-terminal-activity");
        assert.equal(
          view.container.querySelectorAll(".run-terminal-activity").length,
          1,
        );
        const reason = translate(
          locale,
          "run.model_error.category.payment_required",
        );
        assert.equal(
          notice.querySelector(".ai-activity-copy > p").textContent,
          partial ? reason + unfinishedReply[locale] : reason,
        );
        assert.equal(
          notice.querySelectorAll(".ai-activity-copy > p").length,
          1,
        );
        assert.doesNotMatch(
          notice.textContent,
          /登录|sign-in|balance|余额|operations completed|操作完成/i,
        );
        assert.ok(
          view.container.querySelector('[data-change-details="true"]') === null,
        );
        if (source === "metask") {
          const settings = screen.getByRole("button", {
            name: translate(locale, "run.model_error.open_account"),
          });
          assert.ok(
            screen.queryByRole("button", {
              name: translate(locale, "run.continue"),
            }) === null,
          );
          assert.equal(settings.dataset.primary, "true");
          fireEvent.click(settings);
          assert.deepEqual(opened, ["account"]);
          assert.equal(continued.length, 0);
          fireEvent.keyDown(
            screen.getByRole("button", {
              name: translate(locale, "run.actions"),
            }),
            { key: "ArrowDown" },
          );
          const resume = await screen.findByRole("menuitem", {
            name: translate(locale, "run.continue"),
          });
          fireEvent.click(resume);
        } else {
          // A provider's quota is topped up with that provider, so no
          // MetaWork settings page is offered.
          for (const name of [
            "run.model_error.open_account",
            "run.model_error.open_models",
          ])
            assert.ok(
              screen.queryByRole("button", {
                name: translate(locale, name),
              }) === null,
            );
          // With no settings page to offer, Continue is the card's action.
          const resume = screen.getByRole("button", {
            name: translate(locale, "run.continue"),
          });
          assert.equal(resume.dataset.primary, "true");
          fireEvent.click(resume);
          assert.deepEqual(opened, []);
        }
        assert.deepEqual(continued, [
          [
            value.id,
            value.runs[0].id,
            translate(locale, "run.continue_message"),
          ],
        ]);
        if (partial) assert.ok(screen.getByText("Retained partial answer"));
        view.unmount();
      }
    }
  }
});

test("historical settings navigation survives while retry stays current and synchronization gated", async () => {
  const detail = JSON.parse(
    await readFile(
      new URL("../src/product/control/model_error.fixture", import.meta.url),
      "utf8",
    ),
  );
  const value = task({
    runs: [
      run({
        id: "8",
        phase: "failed",
        terminal: {
          ...terminal("failed", "provider_failure"),
          environmentFault: null,
          modelError: detail,
          feedback: { guidance: "account_settings", reason: null },
        },
        recovery: { action: "continue", blocker: null },
      }),
      run(),
    ],
  });
  for (const synchronized of [true, false]) {
    const opened = [];
    const view = render(
      taskContentElement(value, "1", {
        synchronized,
        onOpenSettings: (target) => opened.push(target),
        onContinueRun() {},
      }),
    );
    const settings = screen.getByRole("button", {
      name: "Open account settings",
    });
    assert.equal(settings.disabled, !synchronized);
    // A later turn followed: the earlier one is not continued from here.
    assert.ok(screen.queryByRole("button", { name: "Continue" }) === null);
    assert.ok(screen.queryByRole("button", { name: "Run actions" }) === null);
    fireEvent.click(settings);
    assert.deepEqual(opened, synchronized ? ["account"] : []);
    view.unmount();
  }
});

async function metaskBalanceSample() {
  return JSON.parse(
    await readFile(
      new URL(
        "../src/product/control/model_error_metask_balance.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
}

/** What follows a reason that is a sentence when the reply was cut short. */
const unfinishedReply = {
  "zh-CN": "回复未完整生成。",
  "en-US": " Response incomplete.",
};

function failedRunWithError(id, modelError, feedback, partial = false) {
  return run({
    id,
    phase: "failed",
    output: {
      commentary: [],
      response: partial ? "Retained partial answer" : "",
      responseKind: partial ? "partial" : null,
      provisional: "",
      redacted: false,
      provisionalRedacted: false,
    },
    terminal: {
      ...terminal("failed", "provider_failure"),
      environmentFault: null,
      modelError,
      feedback,
    },
  });
}

test("busy, balance and Custom 401 errors show recovery inline and report the selected Run", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const balance = await metaskBalanceSample();
  const requestId = "req-" + "a".repeat(96);
  const scenarios = [
    {
      error: {
        ...balance.modelError,
        category: "overloaded",
        httpStatus: 503,
        code: "temporarily_unavailable",
        type: null,
        message: "Service busy. Try again later.",
        requestId,
        retry: "retryable",
      },
      feedback: { guidance: "wait", reason: null },
      recovery: { action: "continue", blocker: null },
      action: "Continue",
      reason: "run.model_error.category.overloaded",
    },
    {
      error: balance.modelError,
      feedback: balance.feedback,
      recovery: null,
      action: "Recharge",
      reason: "run.model_error.reason.metask_insufficient_balance",
    },
    {
      error: {
        ...balance.modelError,
        source: "custom_provider",
        category: "authentication",
        httpStatus: 401,
        code: "invalid_api_key",
        type: null,
        message: "Invalid API credential.",
      },
      feedback: { guidance: "model_settings", reason: null },
      recovery: null,
      action: "Open model settings",
      reason: "run.model_error.category.authentication",
    },
  ];
  for (const { error, feedback, recovery, action, reason } of scenarios) {
    const state = structuredClone(appSnapshotFixture);
    const sourceTask = state.tasks[0];
    Object.assign(sourceTask, {
      currentRunId: "0",
      currentRunPhase: null,
      activeOperation: null,
    });
    const sourceRun = sourceTask.runs[0];
    Object.assign(sourceRun, {
      phase: "failed",
      activity: null,
      finishedAtUnixMs: "1764801000000",
      terminal: {
        ...terminal("failed", "provider_failure"),
        environmentFault: null,
        modelError: error,
        feedback,
      },
      recovery,
    });
    sourceRun.input.text = "Private task input";
    sourceRun.output.commentary = ["Private response text"];
    const reports = [];
    const value = decodeProductStateFixture(state).tasks[0];
    const view = render(
      taskContentElement(value, "1", {
        onOpenSettings() {},
        onContinueRun() {},
        metaskPages: { available: true, busy: false, onOpen() {} },
        onReport: (request) => reports.push(request),
      }),
    );
    const card = view.container.querySelector(".run-terminal-activity");
    const summary = within(card).getByText(
      translate("en-US", reason),
    ).textContent;
    const buttons = within(card).getAllByRole("button");
    assert.equal(buttons.length, 1);
    assert.ok(
      buttons[0] === within(card).getByRole("button", { name: action }),
    );
    if (feedback.guidance === "wait")
      assert.ok(
        within(card).getByText(translate("en-US", "run.guidance.wait")),
      );
    assert.ok(within(card).getByText(error.message));
    await reportRunError(user);
    assert.equal(reports.length, 1);
    assert.equal(reports[0].errorSummary, summary);
    assert.equal(reports[0].runId, sourceRun.id);
    assert.equal(reports[0].model, sourceRun.execution.model);
    assert.equal(reports[0].diagnostics.requestId, error.requestId);
    assert.equal(reports[0].diagnostics.httpStatus, error.httpStatus);
    assert.equal("message" in reports[0].diagnostics, false);
    assert.doesNotMatch(
      JSON.stringify(reports[0]),
      /Private task input|Private response text/,
    );
    view.unmount();
  }
});

test("Metask balance failures name the first-party reason and recharge only with a live authenticated Account", async () => {
  const sample = await metaskBalanceSample();
  for (const locale of ["en-US", "zh-CN"]) {
    for (const partial of [false, true]) {
      for (const historical of [false, true]) {
        for (const available of [true, false]) {
          const failed = failedRunWithError(
            "8",
            sample.modelError,
            sample.feedback,
            partial,
          );
          const value = task({
            runs: historical ? [failed, run({ id: "9" })] : [failed],
          });
          const opened = [],
            recharged = [];
          const view = render(
            taskContentElement(
              value,
              "1",
              {
                synchronized: true,
                onOpenSettings: (target) => opened.push(target),
                metaskPages: {
                  available,
                  busy: false,
                  onOpen: (page) => recharged.push(page),
                },
              },
              locale,
            ),
          );
          const notice = view.container.querySelector(".run-terminal-activity");
          const reason = translate(
            locale,
            "run.model_error.reason.metask_insufficient_balance",
          );
          assert.equal(
            notice.querySelector(".ai-activity-copy > p").textContent,
            partial ? reason + unfinishedReply[locale] : reason,
          );
          assert.ok(
            !notice.textContent.includes(
              translate(locale, "run.model_error.category.payment_required"),
            ),
          );
          assert.ok(notice.textContent.includes(sample.modelError.message));
          const buttons = [...notice.querySelectorAll("button")];
          assert.equal(buttons.length, 1);
          const [action] = buttons;
          assert.equal(action.dataset.primary, "true");
          if (available) {
            assert.equal(
              action.textContent,
              translate(locale, "settings.account_recharge"),
            );
            assert.equal(
              action.title,
              translate(locale, "settings.account_recharge_browser_hint"),
            );
            fireEvent.click(action);
            assert.deepEqual(recharged, ["recharge"]);
            assert.deepEqual(opened, []);
          } else {
            assert.equal(
              action.textContent,
              translate(locale, "run.model_error.open_account"),
            );
            fireEvent.click(action);
            assert.deepEqual(opened, ["account"]);
            assert.deepEqual(recharged, []);
          }
          view.unmount();
        }
      }
    }
  }
});

function environmentBreakerRun(id, environmentFault, guidance) {
  return run({
    id,
    phase: "failed",
    output: {
      commentary: [],
      response: "",
      responseKind: null,
      provisional: "",
      redacted: false,
      provisionalRedacted: false,
    },
    terminal: {
      ...terminal("failed", "environment_unavailable"),
      environmentFault,
      feedback: { guidance, reason: null },
    },
  });
}

test("an environment-breaker Run names the connector or folder and opens Connectors", () => {
  const connector = {
    kind: "connector",
    connectorNamespace: "metateam",
    tool: "mcp__metateam__0123456789abcdef",
    code: "instance_unavailable",
  };
  for (const [known, name] of [
    [true, "MetaTeam"],
    // A connector removed since keeps its namespace as its name.
    [false, "metateam"],
  ]) {
    const opened = [];
    const view = render(
      taskContentElement(
        task({
          runs: [environmentBreakerRun("9", connector, "review_connector")],
        }),
        "1",
        {
          synchronized: true,
          onOpenConnectors: () => opened.push(true),
          connectorNames: new Map(known ? [["metateam", "MetaTeam"]] : []),
        },
      ),
    );
    const notice = view.container.querySelector(".run-terminal-feedback");
    assert.ok(
      notice.textContent.includes(
        translate("en-US", "run.environment_fault.connector", { name }),
      ),
    );
    assert.ok(
      notice.textContent.includes(
        translate("en-US", "run.guidance.review_connector", { name }),
      ),
    );
    fireEvent.click(
      screen.getByRole("button", {
        name: translate("en-US", "inbox.open_connectors"),
      }),
    );
    assert.deepEqual(opened, [true]);
    view.unmount();
  }

  const folder = render(
    taskContentElement(
      task({
        runs: [
          environmentBreakerRun(
            "9",
            {
              kind: "working_directory",
              connectorNamespace: null,
              tool: "Bash",
              code: "working_dir_unavailable",
            },
            "review_workspace",
          ),
        ],
      }),
      "1",
      { synchronized: true, onOpenConnectors() {} },
    ),
  );
  const notice = folder.container.querySelector(".run-terminal-feedback");
  assert.ok(
    notice.textContent.includes(
      translate("en-US", "run.environment_fault.working_directory"),
    ),
  );
  assert.ok(
    notice.textContent.includes(
      translate("en-US", "run.guidance.review_workspace"),
    ),
  );
  assert.equal(
    screen.queryByRole("button", {
      name: translate("en-US", "inbox.open_connectors"),
    }),
    null,
  );
  folder.unmount();
});

test("a suspended Metask account is named on the card, which sends the user to no page of ours", async () => {
  const { modelError } = await metaskBalanceSample();
  const state = structuredClone(appSnapshotFixture);
  const sourceTask = state.tasks[0];
  Object.assign(sourceTask, {
    currentRunId: "0",
    currentRunPhase: null,
    activeOperation: null,
  });
  Object.assign(sourceTask.runs[0], {
    phase: "failed",
    activity: null,
    finishedAtUnixMs: "1764801000000",
    terminal: {
      ...terminal("failed", "provider_failure"),
      environmentFault: null,
      modelError: {
        ...modelError,
        category: "permission",
        httpStatus: 403,
        code: "account_suspended",
        type: "account_suspended",
        message: "account suspended",
      },
      feedback: { guidance: "none", reason: "metask_account_suspended" },
    },
    recovery: { action: "continue", blocker: null },
  });
  // As the Host sends it, through the decoder that once refused it.
  const value = decodeProductStateFixture(state).tasks[0];
  for (const locale of ["en-US", "zh-CN"]) {
    const view = render(
      taskContentElement(
        value,
        "1",
        {
          onOpenSettings() {},
          onContinueRun() {},
          metaskPages: { available: true, busy: false, onOpen() {} },
        },
        locale,
      ),
    );
    const card = view.container.querySelector(".run-terminal-activity");
    const shown = card.textContent;
    assert.ok(
      shown.includes(
        translate(locale, "run.model_error.reason.metask_account_suspended"),
      ),
    );
    assert.ok(
      !shown.includes(translate(locale, "run.model_error.category.permission")),
    );
    assert.ok(shown.includes("account suspended"));
    assert.deepEqual(
      [...card.querySelectorAll("button")].map((button) => button.textContent),
      [translate(locale, "run.continue")],
    );
    view.unmount();
  }
});

test("a level too low for the model leads to the membership page, and too many requests at once only to a retry", async () => {
  const { modelError } = await metaskBalanceSample();
  const level = {
    ...modelError,
    category: "permission",
    httpStatus: 403,
    code: "vip_level_required",
    type: "permission_error",
    message: "This model requires VIP 3 or above.",
  };
  const busy = {
    ...modelError,
    category: "rate_limited",
    httpStatus: 429,
    code: "concurrency_limited",
    type: "rate_limit_error",
    message: "Concurrency limit reached.",
    retry: "retryable",
  };
  const cards = [
    {
      error: level,
      feedback: {
        guidance: "membership",
        reason: "metask_vip_level_required",
      },
      recovery: { action: "continue", blocker: null },
      signedIn: ["account.view_membership"],
      signedOut: ["run.model_error.open_account"],
    },
    {
      error: busy,
      feedback: { guidance: "none", reason: "metask_concurrency_limited" },
      recovery: { action: "retry", blocker: null },
      // No page can help; what the turn itself may do is the Host's to say.
      signedIn: ["run.retry"],
      signedOut: ["run.retry"],
    },
  ];
  for (const locale of ["en-US", "zh-CN"])
    for (const { error, feedback, recovery, signedIn, signedOut } of cards)
      for (const available of [true, false])
        for (const failed of [false, true]) {
          const opened = [];
          const failedRun = {
            ...failedRunWithError("9", error, feedback),
            recovery,
          };
          const view = render(
            taskContentElement(
              task({ runs: [failedRun] }),
              "1",
              {
                synchronized: true,
                onOpenSettings: (target) => opened.push(target),
                onContinueRun() {},
                onRetryRun() {},
                metaskPages: {
                  available,
                  busy: false,
                  onOpen: (page, runId) => opened.push([page, runId]),
                  failedRunId: failed ? "9" : null,
                },
              },
              locale,
            ),
          );
          const card = view.container.querySelector(".run-terminal-activity");
          const shown = card.textContent;
          assert.ok(
            shown.includes(
              translate(locale, `run.model_error.reason.${feedback.reason}`),
            ),
          );
          assert.ok(shown.includes(error.message));
          for (const other of [
            `run.model_error.category.${error.category}`,
            "run.guidance.wait",
          ])
            assert.ok(!shown.includes(translate(locale, other)));
          const buttons = [...card.querySelectorAll("button")];
          assert.deepEqual(
            buttons.map((button) => button.textContent),
            (available ? signedIn : signedOut).map((id) =>
              translate(locale, id),
            ),
          );
          const membership = feedback.guidance === "membership";
          assert.equal(
            shown.includes(translate(locale, "account.membership_open_failed")),
            membership && available && failed,
          );
          if (membership) {
            fireEvent.click(buttons[0]);
            assert.deepEqual(
              opened,
              available ? [["membership", "9"]] : ["account"],
            );
          }
          view.unmount();
        }
});

test("recharge stays unavailable while disconnected or an Account command is in flight", async () => {
  const sample = await metaskBalanceSample();
  for (const props of [
    { synchronized: false },
    { responseDisabled: true },
    { metaskPages: { available: true, busy: true, onOpen() {} } },
  ]) {
    const recharged = [];
    const view = render(
      taskContentElement(
        task({
          runs: [failedRunWithError("9", sample.modelError, sample.feedback)],
        }),
        "1",
        {
          synchronized: true,
          metaskPages: {
            available: true,
            busy: false,
            onOpen: (page) => recharged.push(page),
          },
          ...props,
        },
      ),
    );
    const action = screen.getByRole("button", { name: "Recharge" });
    assert.equal(action.disabled, true);
    fireEvent.click(action);
    assert.deepEqual(recharged, []);
    view.unmount();
  }
});

test("other sources show service text and open model settings only for a Custom credential", async () => {
  const sample = await metaskBalanceSample();
  for (const source of ["custom_provider", null]) {
    for (const category of ["payment_required", "authentication"]) {
      const modelSettings =
        source === "custom_provider" && category === "authentication";
      const opened = [],
        recharged = [];
      const view = render(
        taskContentElement(
          task({
            runs: [
              failedRunWithError(
                "9",
                { ...sample.modelError, source, category },
                {
                  guidance: modelSettings ? "model_settings" : "none",
                  reason: null,
                },
              ),
            ],
          }),
          "1",
          {
            synchronized: true,
            onOpenSettings: (target) => opened.push(target),
            metaskPages: {
              available: true,
              busy: false,
              onOpen: (page) => recharged.push(page),
            },
          },
        ),
      );
      const notice = view.container.querySelector(".run-terminal-activity");
      assert.ok(
        notice.textContent.includes(
          translate("en-US", `run.model_error.category.${category}`),
        ),
      );
      assert.ok(within(notice).getByText(sample.modelError.message));
      assert.ok(screen.queryByRole("button", { name: "Recharge" }) === null);
      assert.ok(
        screen.queryByRole("button", { name: "Open account settings" }) ===
          null,
      );
      const settings = screen.queryByRole("button", {
        name: "Open model settings",
      });
      if (modelSettings) fireEvent.click(settings);
      else assert.ok(settings === null);
      assert.deepEqual(opened, modelSettings ? ["models"] : []);
      assert.deepEqual(recharged, []);
      view.unmount();
    }
  }
});

test("partial replies omit empty or fully masked messages and preserve recovery advice", async () => {
  const sample = await metaskBalanceSample();
  const long = "Upstream https://example.test/x ".repeat(32).trim();
  for (const message of ["", "**** ****", "**** quota", long]) {
    const error = {
      ...sample.modelError,
      category: "rate_limited",
      code: null,
      type: null,
      httpStatus: 429,
      message,
      hostRedacted: true,
      truncated: message === long,
    };
    const failed = failedRunWithError(
      "9",
      error,
      { guidance: "wait", reason: null },
      true,
    );
    const view = render(taskContentElement(task({ runs: [failed] })));
    assert.ok(
      screen.getByText(
        "The model service is limiting request frequency. Response incomplete.",
      ),
    );
    assert.ok(screen.getByText(translate("en-US", "run.guidance.wait")));
    const service = view.container.querySelector(".run-service-message");
    assert.equal(
      service?.textContent,
      message === "" || message === "**** ****" ? undefined : message,
    );
    assert.ok(
      view.container.querySelector(".run-terminal-activity a") === null,
    );
    assert.ok(screen.queryByRole("dialog") === null);
    view.unmount();
  }
});

test("tool records never assert successful effects, and a continuation the Host offers is the card's action", async () => {
  const detail = JSON.parse(
    await readFile(
      new URL("../src/product/control/model_error.fixture", import.meta.url),
      "utf8",
    ),
  );
  for (const state of ["running", "completed", "failed"]) {
    for (const guidance of ["wait", "none"]) {
      const view = render(
        taskContentElement(
          task({
            runs: [
              run({
                phase: "failed",
                tools: [technicalTool({ state, isError: state === "failed" })],
                terminal: {
                  ...terminal("failed", "provider_failure"),
                  environmentFault: null,
                  modelError: {
                    ...detail,
                    category: guidance === "wait" ? "rate_limited" : "timeout",
                  },
                  feedback: { guidance, reason: null },
                },
                recovery: { action: "continue", blocker: null },
              }),
            ],
          }),
          "1",
          { synchronized: true, onContinueRun() {} },
        ),
      );
      const notice = view.container.querySelector(".run-terminal-activity");
      assert.ok(
        !notice.textContent.includes("Review the earlier execution records"),
      );
      assert.doesNotMatch(
        notice.textContent,
        /operations completed|Review completed/i,
      );
      assert.equal(
        screen.getByRole("button", { name: "Continue" }).dataset.primary,
        "true",
      );
      view.unmount();
    }
  }
});

function lostRun(executionLoss, overrides = {}) {
  return run({
    phase: "interrupted",
    output: {
      commentary: [],
      response: "",
      responseKind: null,
      provisional: "",
      redacted: false,
      provisionalRedacted: false,
    },
    terminal: { ...terminal("interrupted", "session_close"), executionLoss },
    ...overrides,
  });
}

test("a message that is too long says so with AgentCore's sizes, offers no retry, and leads to the one in the way", async () => {
  const sizes = "about 402K tokens, at most 197K tokens";
  const refused = (kind, goBackTo, overrides = {}) =>
    lostRun(null, {
      id: "9",
      phase: "failed",
      input: { kind: "text", text: "short", redacted: false },
      terminal: {
        ...terminal("failed", "provider_failure"),
        environmentFault: null,
        modelError: {
          agentRunId: "9",
          category: "context_window",
          message: sizes,
          code: "message_exceeds_context_window",
          type: null,
          requestId: null,
          httpStatus: null,
          retry: "not_retryable",
          retryAfterMs: null,
          attempts: "0",
          truncated: false,
          hostRedacted: false,
          hostTruncated: false,
          source: null,
        },
        feedback: { guidance: "review_context", reason: null },
      },
      recovery: null,
      refusedInput: {
        kind,
        returned: false,
        replacedTurnGone: false,
        goBackTo,
      },
      ...overrides,
    });
  const earlier = lostRun(null, {
    id: "3",
    editAdmitted: true,
    input: { kind: "text", text: "far too long", redacted: false },
  });
  const edited = [];
  const props = {
    onEditInput: async (...given) => edited.push(given) > 0,
  };
  for (const locale of ["en-US", "zh-CN"]) {
    const say = (id) => translate(locale, id);
    const idle = { activeOperation: null, currentRunId: "9" };
    const view = render(
      taskContentElement(
        task({ ...idle, runs: [earlier, refused("message_too_long", null)] }),
        "1",
        props,
        locale,
      ),
    );
    const notice = () =>
      [...view.container.querySelectorAll(".run-terminal-feedback")].at(-1);
    for (const text of [
      say("run.refused_input.message_too_long"),
      sizes,
      say("run.refused_input.message_too_long_help"),
    ])
      assert.ok(notice().textContent.includes(text), text);
    // Only an edit in a shared conversation costs the turn it was to replace.
    const gone = say("run.refused_input.replaced_turn_gone");
    assert.ok(!notice().textContent.includes(gone));
    view.rerender(
      taskContentElement(
        task({
          ...idle,
          runs: [
            earlier,
            refused("message_too_long", null, {
              refusedInput: {
                kind: "message_too_long",
                returned: false,
                replacedTurnGone: true,
                goBackTo: null,
              },
            }),
          ],
        }),
        "1b",
        props,
        locale,
      ),
    );
    assert.ok(notice().textContent.includes(gone));
    // Then it is not said that nothing happened to the conversation.
    assert.ok(
      !notice().textContent.includes(
        say("run.refused_input.message_too_long_help"),
      ),
    );
    assert.ok(notice().textContent.includes(say("run.refused_input.shorten")));
    view.rerender(
      taskContentElement(
        task({
          ...idle,
          runs: [
            earlier,
            refused("earlier_message_too_long", null, {
              refusedInput: {
                kind: "earlier_message_too_long",
                returned: false,
                replacedTurnGone: true,
                goBackTo: null,
              },
            }),
          ],
        }),
        "1c",
        props,
        locale,
      ),
    );
    for (const text of [
      gone,
      say("run.refused_input.earlier_message_too_long_help"),
    ])
      assert.ok(notice().textContent.includes(text));
    assert.ok(!notice().textContent.includes(say("run.refused_input.shorten")));
    // Not what is said of a conversation that grew too long.
    assert.ok(
      !notice().textContent.includes(
        say("run.model_error.category.context_window"),
      ),
    );
    const buttons = () =>
      [...notice().querySelectorAll("button")].map((one) => one.textContent);
    for (const id of ["run.retry", "run.continue", "input.retry_original"])
      assert.ok(!buttons().includes(say(id)), id);
    assert.ok(!buttons().includes(say("run.refused_input.edit_earlier")));

    const stuck = (goBackTo) =>
      taskContentElement(
        task({
          ...idle,
          runs: [earlier, refused("earlier_message_too_long", goBackTo)],
        }),
        "2",
        props,
        locale,
      );
    view.rerender(stuck(null));
    assert.ok(
      notice().textContent.includes(
        say("run.refused_input.earlier_message_too_long_help"),
      ),
    );
    assert.ok(!buttons().includes(say("run.refused_input.edit_earlier")));
    view.rerender(stuck("3"));
    const scrolled = [];
    const viewport = view.container.querySelector(".ai-conversation-viewport");
    viewport.scrollTo = (to) => scrolled.push(to);
    fireEvent.click(
      within(notice()).getByRole("button", {
        name: say("run.refused_input.edit_earlier"),
      }),
    );
    assert.equal(scrolled.length, 1);
    const editor = view.container.querySelector("textarea");
    assert.equal(editor.value, "far too long");
    assert.equal(document.activeElement, editor);
    view.unmount();
  }
});

/** A Task whose conversation other applications can have, and whether it can
 * be changed now, as the Host says. */
const sharedNow = (change) => ({
  sharing: { controls: { send: change, change } },
});
// Not shared, free, held elsewhere, and free again.
const changeStates = [
  [{}, false],
  [sharedNow(true), false],
  [sharedNow(false), true],
  [sharedNow(true), false],
];

test("a turn is neither retried nor continued nor edited while its conversation takes no change, and is once it does", async () => {
  const user = userEvent.setup({ document });
  const button = (id) =>
    screen.queryByRole("button", { name: translate("en-US", id) });
  const failed = (action, guidance = "none") =>
    run({
      id: "9",
      phase: "failed",
      editAdmitted: true,
      input: { kind: "text", text: "Check the release", redacted: false },
      terminal: {
        ...terminal("failed", "agent_failure"),
        feedback: { guidance, reason: null },
      },
      recovery: { action, blocker: null },
    });
  const element = (runs, sharing, props = {}) =>
    taskContentElement(
      task({ runs, activeOperation: null, currentRunId: "9", ...sharing }),
      "1",
      { synchronized: true, ...props },
    );
  for (const action of ["retry", "continue"]) {
    const started = [];
    const props = {
      onRetryRun: () => started.push("retry"),
      onContinueRun: () => started.push("continue"),
      onEditInput: async () => true,
    };
    const runs = [failed(action)];
    const view = render(element(runs, {}, props));
    for (const [sharing, held] of changeStates) {
      view.rerender(element(runs, sharing, props));
      assert.equal(button(`run.${action}`).disabled, held);
      assert.equal(button("input.edit").disabled, held);
      const before = started.length;
      fireEvent.click(button(`run.${action}`));
      assert.equal(started.length, held ? before : before + 1);
    }
    view.unmount();
  }

  // Beside a settings action the same is in the turn's menu.
  const menu = {
    onRetryRun() {},
    onOpenSettings() {},
  };
  const guided = [failed("retry", "model_settings")];
  const view = render(element(guided, {}, menu));
  for (const [sharing, held] of changeStates) {
    view.rerender(element(guided, sharing, menu));
    await user.click(button("run.actions"));
    const item = await screen.findByRole("menuitem", {
      name: translate("en-US", "run.retry"),
    });
    assert.equal(item.getAttribute("aria-disabled") === "true", held);
    await user.keyboard("{Escape}");
    await waitFor(() =>
      assert.ok(screen.queryByRole("menuitem") === null, "the menu is closed"),
    );
  }
  view.unmount();
});

test("an edit being written is kept while the conversation takes no change, and is sent once it does", async () => {
  const edited = [];
  const props = {
    synchronized: true,
    onEditInput: async (...given) => edited.push(given) > 0,
  };
  const earlier = run({
    id: "3",
    editAdmitted: true,
    input: { kind: "text", text: "far too long", redacted: false },
  });
  const refused = run({
    id: "9",
    phase: "failed",
    input: { kind: "text", text: "short", redacted: false },
    terminal: {
      ...terminal("failed", "provider_failure"),
      feedback: { guidance: "review_context", reason: null },
    },
    recovery: null,
    refusedInput: {
      kind: "earlier_message_too_long",
      returned: false,
      replacedTurnGone: false,
      goBackTo: "3",
    },
  });
  const element = (sharing) =>
    taskContentElement(
      task({
        runs: [earlier, refused],
        activeOperation: null,
        currentRunId: "9",
        ...sharing,
      }),
      "1",
      props,
    );
  const button = (id) =>
    screen.queryByRole("button", { name: translate("en-US", id) });
  const view = render(element({}));
  for (const [sharing, held] of changeStates) {
    view.rerender(element(sharing));
    assert.equal(button("run.refused_input.edit_earlier").disabled, held);
  }
  view.container.querySelector(".ai-conversation-viewport").scrollTo = () => {};
  fireEvent.click(button("run.refused_input.edit_earlier"));
  const editor = view.container.querySelector("textarea");
  fireEvent.change(editor, { target: { value: "shorter" } });

  view.rerender(element(sharedNow(false)));
  assert.equal(button("run.submit").disabled, true);
  assert.equal(button("input.edit_cancel").disabled, false);
  // Writing goes on; only sending waits.
  assert.equal(editor.readOnly, false);
  fireEvent.change(editor, { target: { value: "shorter still" } });
  fireEvent.submit(editor.closest("form"));
  assert.equal(edited.length, 0);

  view.rerender(element(sharedNow(true)));
  assert.equal(editor.value, "shorter still");
  assert.equal(button("run.submit").disabled, false);
  fireEvent.submit(editor.closest("form"));
  await waitFor(() => assert.equal(edited.length, 1));
  assert.deepEqual(edited[0].slice(1, 3), ["3", "shorter still"]);
  view.unmount();
});

test("a lost turn names why its execution process went, and offers Restart only while losses paused starts", () => {
  for (const locale of ["en-US", "zh-CN"])
    for (const loss of ["resource_exhaustion", "unexpected"]) {
      const value = task({ runs: [lostRun(loss)] });
      const restarted = [];
      const props = (overrides = {}) => ({
        synchronized: true,
        execution: { availability: "paused", restartAvailable: true },
        onRestartExecution: (taskId) => restarted.push(taskId),
        ...overrides,
      });
      const view = render(taskContentElement(value, "1", props(), locale));
      const notice = view.container.querySelector(".run-terminal-feedback");
      // The turn's own record of the loss replaces the released Session.
      assert.ok(
        notice.textContent.includes(
          translate(locale, `run.execution_loss.${loss}`),
        ),
      );
      assert.ok(
        !notice.textContent.includes(translate(locale, "cause.session_close")),
      );
      const restart = () =>
        screen.queryByRole("button", {
          name: translate(locale, "run.restart_execution"),
        });
      assert.equal(
        restart().title,
        translate(locale, "run.restart_execution_help"),
      );
      fireEvent.click(restart());
      assert.deepEqual(restarted, [value.id]);
      for (const overrides of [
        // Starts are held back for another reason, or nothing holds them.
        { execution: { availability: "held", restartAvailable: true } },
        { execution: { availability: "deferred", restartAvailable: true } },
        { execution: { availability: "paused", restartAvailable: false } },
        { execution: { availability: "available", restartAvailable: false } },
        { execution: undefined },
        { onRestartExecution: undefined },
      ]) {
        view.rerender(taskContentElement(value, "1", props(overrides), locale));
        assert.ok(restart() === null);
      }
      view.rerender(
        taskContentElement(value, "1", props({ synchronized: false }), locale),
      );
      assert.equal(restart().disabled, true);
      // A later turn is the current one: the lost turn keeps its reason but
      // offers nothing.
      view.rerender(
        taskContentElement(
          task({ runs: [lostRun(loss), run({ id: "10" })] }),
          "1",
          props(),
          locale,
        ),
      );
      assert.ok(restart() === null);
      assert.ok(
        view.container.textContent.includes(
          translate(locale, `run.execution_loss.${loss}`),
        ),
      );
      assert.equal(restarted.length, 1);
      view.unmount();
    }
  // A Session that closed without a lost process says only that the turn did
  // not finish.
  const released = render(
    taskContentElement(task({ runs: [lostRun(null)] }), "1", {
      execution: { availability: "paused", restartAvailable: true },
      onRestartExecution() {},
    }),
  );
  assert.equal(
    released.container.querySelector(".run-terminal-feedback .ai-activity")
      .textContent,
    translate("en-US", "run.terminal.interrupted"),
  );
  assert.ok(screen.queryByRole("button", { name: "Restart" }) === null);
  released.unmount();
});

/** The reason line of a turn's ending, as the user reads it. */
function reasonLine(locale, ended) {
  const view = render(
    taskContentElement(task({ runs: [ended] }), "1", {}, locale),
  );
  const line = view.container.querySelector(
    ".run-terminal-feedback .ai-activity-copy > p",
  ).textContent;
  view.unmount();
  return line;
}

test("a reason, the cut reply and the incomplete record read as whole sentences, each closed once", async () => {
  const { modelError } = await metaskBalanceSample();
  const busy = { ...modelError, category: "overloaded" };
  const partial = {
    ...run().output,
    response: "The partial answer",
    responseKind: "partial",
  };
  const ended = (outcome, cause, { output, ...facts } = {}) =>
    run({
      phase: outcome,
      ...(output && { output }),
      terminal: { ...terminal(outcome, cause), ...facts },
    });
  const incomplete = { recordingIncomplete: true };
  for (const [value, chinese, english] of [
    // A reason without a full stop of its own.
    [
      ended("interrupted", "session_close", {
        output: partial,
        executionLoss: "unexpected",
      }),
      "执行进程意外退出。回复未完整生成。",
      "The execution process exited unexpectedly. Response incomplete.",
    ],
    // One with it, in both languages and in English only.
    [
      ended("failed", "provider_failure", {
        output: partial,
        modelError: busy,
      }),
      "模型服务当前繁忙。回复未完整生成。",
      "The model service is busy. Response incomplete.",
    ],
    [
      ended("failed", "event_pipeline_failure", { output: partial }),
      "本轮未能正常完成。回复未完整生成。",
      "The run did not complete normally. Response incomplete.",
    ],
    // The record's own sentence, after either kind.
    [
      ended("failed", "agent_failure", incomplete),
      "Agent 执行失败。部分过程或回复未完整保留。",
      "Agent execution failed. Some process details or response content were not fully retained.",
    ],
    [
      ended("failed", "provider_failure", { ...incomplete, modelError: busy }),
      "模型服务当前繁忙。部分过程或回复未完整保留。",
      "The model service is busy. Some process details or response content were not fully retained.",
    ],
    [
      ended("failed", "agent_failure", { ...incomplete, output: partial }),
      "Agent 执行失败。回复未完整生成。部分过程或回复未完整保留。",
      "Agent execution failed. Response incomplete. Some process details or response content were not fully retained.",
    ],
    // A turn that was stopped says so first.
    [
      ended("stopped", "max_turns"),
      "工作已停止。达到本轮轮数上限",
      "Work stopped. Maximum turns reached for this run",
    ],
    [
      ended("stopped", "max_turns", { ...incomplete, output: partial }),
      "工作已停止。达到本轮轮数上限。回复未完整生成。部分过程或回复未完整保留。",
      "Work stopped. Maximum turns reached for this run. Response incomplete. Some process details or response content were not fully retained.",
    ],
  ]) {
    assert.equal(reasonLine("zh-CN", value), chinese);
    assert.equal(reasonLine("en-US", value), english);
  }
});

test("an interrupted turn gives one reason line, and never adds that its record is incomplete", () => {
  const partial = {
    ...run().output,
    response: "The partial answer",
    responseKind: "partial",
  };
  for (const [locale, plain, unfinished] of [
    ["zh-CN", "工作意外中断", "工作意外中断，回复未完整生成"],
    [
      "en-US",
      translate("en-US", "run.terminal.interrupted"),
      translate("en-US", "run.terminal.partial_interrupted"),
    ],
  ])
    for (const recordingIncomplete of [false, true]) {
      const interrupted = {
        ...terminal("interrupted", "session_close"),
        recordingIncomplete,
      };
      assert.equal(
        reasonLine(locale, lostRun(null, { terminal: interrupted })),
        plain,
      );
      assert.equal(
        reasonLine(
          locale,
          lostRun(null, { terminal: interrupted, output: partial }),
        ),
        unfinished,
      );
      assert.equal(
        reasonLine(
          locale,
          lostRun(null, {
            terminal: { ...interrupted, cause: "app_shutdown" },
          }),
        ),
        translate(locale, "cause.app_shutdown"),
      );
      for (const loss of ["resource_exhaustion", "unexpected"])
        assert.equal(
          reasonLine(
            locale,
            lostRun(loss, {
              terminal: { ...interrupted, executionLoss: loss },
            }),
          ),
          translate(locale, `run.execution_loss.${loss}`),
        );
      // Any other outcome still says so.
      assert.equal(
        reasonLine(
          locale,
          run({
            phase: "failed",
            output: partial,
            terminal: {
              ...terminal("failed", "agent_failure"),
              recordingIncomplete,
            },
          }),
        ).includes(translate(locale, "run.recording_incomplete")),
        recordingIncomplete,
      );
    }
});

const continueNote = {
  "zh-CN": "点「继续」接着做，会带上你的要求和已有进度。",
  "en-US":
    "Choose Continue to pick this up with your request and the progress so far.",
};
const forgottenNote = {
  "zh-CN": "模型不记得这一轮的内容，需要时请重新说明。",
  "en-US":
    "The model does not remember this turn. If it still matters, describe it again.",
};

/** The text of every note under the Runs, in reading order. */
function runNotes(view) {
  return [...view.container.querySelectorAll(".projection-notice")].map(
    (note) => note.textContent,
  );
}

test("a lost turn says at most one thing: how to continue it, or that the model has lost it", () => {
  const lost = (overrides) =>
    lostRun("unexpected", { conversationCoverage: "excluded", ...overrides });
  const offered = lost({ recovery: { action: "continue", blocker: null } });
  const continued = { onContinueRun() {} };
  for (const locale of ["en-US", "zh-CN"]) {
    const view = render(
      taskContentElement(task({ runs: [offered] }), "1", continued, locale),
    );
    const shows = (value, notes, props = continued) => {
      view.rerender(taskContentElement(value, "1", props, locale));
      assert.deepEqual(runNotes(view), notes);
    };
    shows(task({ runs: [offered] }), [continueNote[locale]]);
    // Pressed: the button goes while the click is on its way, and nothing
    // else is said in its place, nor once the continuation runs or ends.
    shows(task({ runs: [offered] }), [], {
      ...continued,
      synchronized: false,
    });
    shows(task({ runs: [lost()] }), []);
    shows(task({ runs: [lost(), run({ id: "10" })] }), []);
    // The continuation was interrupted in turn: only it says how to go on.
    const again = { ...offered, id: "10" };
    shows(task({ runs: [lost(), again] }), [continueNote[locale]]);
    // Another message instead: the Host says which turn the model has lost.
    shows(
      task({
        runs: [
          lost(),
          { ...lost({ forgotten: true }), id: "10" },
          run({ id: "11" }),
        ],
      }),
      [forgottenNote[locale]],
    );
    // Completed without being saved, or a turn no Continue is given for.
    shows(
      task({
        runs: [
          run({
            phase: "completed",
            terminal: terminal("completed"),
            conversationCoverage: "excluded",
            forgotten: true,
          }),
        ],
      }),
      [forgottenNote[locale]],
    );
    // A turn the Conversation holds explains nothing beside its Continue.
    shows(
      task({
        runs: [
          lostRun(null, { recovery: { action: "continue", blocker: null } }),
        ],
      }),
      [],
    );
    view.unmount();
  }
});

test("a turn the shared conversation does not have says why, and the two reasons are told apart", () => {
  const notes = {
    rewound: {
      "zh-CN":
        "这一轮已从共享会话里回退掉，模型不再记得它的内容，需要时请重新说明。",
      "en-US":
        "This turn was rewound in the shared conversation. The model does not remember it. If it still matters, describe it again.",
    },
    not_saved: {
      "zh-CN": "这一轮没有存进共享会话，模型不记得它的内容，需要时请重新说明。",
      "en-US":
        "This turn was never saved to the shared conversation. The model does not remember it. If it still matters, describe it again.",
    },
  };
  const ended = (overrides) =>
    run({
      phase: "completed",
      terminal: terminal("completed"),
      ...overrides,
    });
  for (const locale of ["en-US", "zh-CN"])
    for (const [leftConversation, note] of Object.entries(notes)) {
      const view = render(
        taskContentElement(
          task({
            runs: [ended({ leftConversation }), ended({ id: "10" })],
          }),
          "1",
          {},
          locale,
        ),
      );
      // Said once, of that turn only, and in place of the general sentence.
      assert.deepEqual(runNotes(view), [note[locale]]);
      view.rerender(
        taskContentElement(
          task({
            runs: [
              ended({
                leftConversation,
                conversationCoverage: "excluded",
                forgotten: true,
              }),
            ],
          }),
          "1",
          {},
          locale,
        ),
      );
      assert.deepEqual(runNotes(view), [note[locale]]);
      view.unmount();
    }
});

test("a compaction that did not take effect puts no notice over the conversation", () => {
  const value = task({
    compacts: [
      {
        operationId: "11",
        afterRunId: "9",
        conversationCoverage: "excluded",
        phase: "compacted",
        cause: null,
        beforeContextTokens: "900",
        afterContextTokens: "300",
        usage: {
          input: "0",
          output: "0",
          cacheRead: "0",
          cacheCreation: "0",
        },
      },
    ],
  });
  const view = render(taskContentElement(value));
  assert.deepEqual(runNotes(view), []);
  assert.equal(
    view.container.querySelectorAll(".conversation-compaction").length,
    0,
  );
  view.unmount();
});

test("the line a compaction left stays under the reply as the Run ends, and is the last of its turn then", () => {
  const value = (overrides) =>
    task({
      ...(overrides.terminal === null && {
        currentRunId: "9",
        currentRunPhase: "running",
      }),
      runs: [run({ contextCompacted: true, ...overrides })],
    });
  const line = (view, below) => {
    const lines = view.container.querySelectorAll(".conversation-compaction");
    assert.equal(lines.length, 1);
    assert.equal(lines[0].nextElementSibling?.className ?? null, below);
    return lines[0];
  };
  const view = render(
    taskContentElement(
      value({
        phase: "running",
        terminal: null,
        activity: { kind: "waiting_model" },
      }),
    ),
  );
  // What the Run does now stays the line at the bottom.
  const shown = line(view, "run-stage run-line");
  view.rerender(taskContentElement(value({}), "2"));
  assert.ok(line(view, null) === shown, "the line was made again");
  assert.equal(shown.textContent, "Context compacted");
  view.unmount();
});

test("a conversation too large for its model says what makes it go on", () => {
  for (const [locale, title, guidance] of [
    [
      "zh-CN",
      "对话超出了模型的上下文上限。",
      "请换一个上下文更大的模型，或新建任务。",
    ],
    [
      "en-US",
      "The conversation exceeds the model's context limit.",
      "Switch to a model with a larger context, or start a new task.",
    ],
  ]) {
    const container = document.createElement("div");
    container.innerHTML = renderTaskContent(
      task({
        runs: [
          run({
            phase: "failed",
            terminal: {
              ...terminal("failed", "provider_failure"),
              feedback: { guidance: "review_context", reason: null },
              modelError: {
                source: "custom_provider",
                category: "context_window",
                code: null,
                type: null,
                message: "",
                httpStatus: null,
                requestId: null,
                retryable: false,
                retryAfterMs: null,
                attempts: "1",
                truncated: false,
                hostRedacted: false,
                hostTruncated: false,
              },
            },
          }),
        ],
      }),
      locale,
    );
    const notice = container.querySelector(".run-terminal-activity");
    assert.ok(notice.textContent.includes(title), notice.textContent);
    assert.ok(notice.textContent.includes(guidance), notice.textContent);
  }
});

test("Continue on a lost turn sends the message the user sees, in the interface language", () => {
  for (const locale of ["en-US", "zh-CN"]) {
    const continued = [];
    const lost = lostRun("resource_exhaustion", {
      recovery: { action: "continue", blocker: null },
    });
    const value = task({ runs: [lost] });
    const view = render(
      taskContentElement(
        value,
        "1",
        { onContinueRun: (...args) => continued.push(args) },
        locale,
      ),
    );
    fireEvent.click(
      screen.getByRole("button", { name: translate(locale, "run.continue") }),
    );
    assert.deepEqual(continued, [
      [value.id, lost.id, translate(locale, "run.continue_message")],
    ]);
    view.unmount();
  }
});

const blockerNotes = {
  insertion_unknown:
    "不确定模型有没有收到你中途补充的消息，无法自动继续。请重新发送你的要求。",
  request_unavailable: "这一轮有隐藏的内容，无法自动继续。请重新发送你的要求。",
  record_unavailable:
    "这一轮的内容太长或无法发送，无法自动继续。请重新发送你的要求。",
};

test("a lost turn that cannot be continued says only why, on the current turn only", () => {
  for (const locale of ["en-US", "zh-CN"])
    for (const blocker of [
      "insertion_unknown",
      "request_unavailable",
      "record_unavailable",
    ]) {
      const lost = lostRun("unexpected", {
        conversationCoverage: "excluded",
        recovery: { action: null, blocker },
      });
      const note = translate(locale, `run.recovery_blocker.${blocker}`);
      if (locale === "zh-CN") assert.equal(note, blockerNotes[blocker]);
      const view = render(
        taskContentElement(
          task({ runs: [lost] }),
          "1",
          { onContinueRun() {} },
          locale,
        ),
      );
      assert.deepEqual(runNotes(view), [note]);
      assert.ok(
        screen.queryByRole("button", {
          name: translate(locale, "run.continue"),
        }) === null,
      );
      view.rerender(
        taskContentElement(
          task({ runs: [lost, run({ id: "10" })] }),
          "1",
          { onContinueRun() {} },
          locale,
        ),
      );
      assert.ok(screen.queryByText(note) === null);
      view.unmount();
    }
});

test("a turn the user stopped after its tools began says they may still have run", () => {
  const stopped = (tools, cause = "user_cancel") =>
    run({ phase: "cancelled", terminal: terminal("cancelled", cause), tools });
  for (const locale of ["en-US", "zh-CN"]) {
    const note = translate(locale, "run.stopped_tools_may_have_run");
    const view = render(
      taskContentElement(
        task({ runs: [stopped([technicalTool()])] }),
        "1",
        {},
        locale,
      ),
    );
    assert.ok(screen.getByText(note));
    for (const runs of [
      // No tool had started.
      [stopped([])],
      // Only the current turn carries the note.
      [stopped([technicalTool()]), run({ id: "10" })],
      // Not the user's Stop.
      [stopped([technicalTool()], "approval_mode_change")],
    ]) {
      view.rerender(taskContentElement(task({ runs }), "1", {}, locale));
      assert.ok(screen.queryByText(note) === null);
    }
    view.unmount();
  }
});

test("a message stopped before it started offers its own resend while its copy is kept, and delete", () => {
  const stoppedRecord = {
    submission: {
      operationId: "stopped",
      receivedAtUnixMs: null,
      presentationOrder: null,
      anchorRunId: null,
      afterOutputCount: 0,
    },
    input: { kind: "text", text: "Queued before Stop", redacted: false },
    state: "cancelled",
    reason: null,
    queue: null,
    retryAvailable: true,
  };
  const { retryAvailable: _kept, ...withoutCopy } = stoppedRecord;
  for (const locale of ["en-US", "zh-CN"]) {
    const resent = [],
      deleted = [];
    const props = (overrides = {}) => ({
      synchronized: true,
      onRetryInput: (...args) => resent.push(args),
      onDiscardInputRetry() {},
      onDeleteInput: (...args) => deleted.push(args),
      ...overrides,
    });
    const value = task({ inputSubmissions: [stoppedRecord] });
    const view = render(taskContentElement(value, "1", props(), locale));
    assert.ok(screen.getByText("Queued before Stop"));
    assert.ok(screen.getByText(translate(locale, "input.cancelled")));
    const button = (id) =>
      screen.queryByRole("button", { name: translate(locale, id) });
    // A stopped message is not a failed one: it has no failed resend.
    for (const id of ["input.retry_original", "input.discard_retry"])
      assert.ok(button(id) === null, id);
    fireEvent.click(button("input.resend"));
    fireEvent.click(button("input.delete"));
    assert.deepEqual(resent, [[value.id, "stopped"]]);
    assert.deepEqual(deleted, [[value.id, "stopped"]]);
    // Without its kept copy the message can only be deleted.
    view.rerender(
      taskContentElement(
        task({ inputSubmissions: [withoutCopy] }),
        "1",
        props(),
        locale,
      ),
    );
    assert.ok(button("input.resend") === null);
    assert.ok(button("input.delete") !== null);
    view.rerender(
      taskContentElement(value, "1", props({ synchronized: false }), locale),
    );
    assert.equal(button("input.resend").disabled, true);
    assert.equal(button("input.delete").disabled, true);
    view.unmount();
  }
});

test("supplemental model errors retain the primary failure and do not offer account recovery", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const detail = JSON.parse(
    await readFile(
      new URL("../src/product/control/model_error.fixture", import.meta.url),
      "utf8",
    ),
  );
  const value = task({
    runs: [
      run({
        phase: "failed",
        terminal: {
          ...terminal("failed", "event_pipeline_failure"),
          environmentFault: null,
          modelError: detail,
        },
      }),
    ],
  });
  const reports = [];
  render(
    taskContentElement(value, "1", {
      synchronized: true,
      onReport: (request) => reports.push(request),
      onOpenSettings() {
        throw new Error("must not recover a supplemental error");
      },
    }),
  );
  assert.ok(screen.getByText("The run did not complete normally."));
  assert.equal(screen.queryByText(detail.message), null);
  assert.equal(
    screen.queryByRole("button", { name: "Open account settings" }),
    null,
  );
  await reportRunError(user);
  assert.deepEqual(reports[0].diagnostics, {
    source: "run",
    category: "event_pipeline_failure",
  });
  assert.equal(reports[0].errorSummary, "The run did not complete normally.");
});

test("the run menu stays absent without a report or retry action and the model label stays plain text", () => {
  const value = task({
    runs: [
      run({
        phase: "failed",
        execution: {
          generation: "99",
          protocol: "openai_responses",
          model: "<img src=x onerror=alert(1)>",
        },
        terminal: terminal("failed", "provider_failure", "absent"),
      }),
    ],
  });
  render(taskContentElement(value));
  assert.equal(screen.queryByRole("button", { name: "Run actions" }), null);
  const model = document.querySelector(".message-info-model");
  assert.equal(model.textContent, "<img src=x onerror=alert(1)>");
  assert.equal(model.querySelector("img"), null);
  assert.ok(screen.queryByRole("dialog") === null);
});

test("typed Run activity uses safe localized labels", () => {
  const thinkingRun = run({
    phase: "running",
    activity: { kind: "thinking" },
    terminal: null,
    output: {
      commentary: [],
      response: "",
      responseKind: null,
      provisional: "",
      redacted: false,
      provisionalRedacted: false,
    },
  });
  const thinkingTask = task({
    currentRunId: "9",
    currentRunPhase: "running",
    runs: [thinkingRun],
  });
  const thinkingContent = renderTaskContent(thinkingTask, "zh-CN");
  // Thinking and waiting read as one: the words do not switch between them.
  assert.match(thinkingContent, />正在处理</);

  for (const [activity, expected] of [
    [{ kind: "starting" }, "正在准备"],
    [{ kind: "writing_response" }, "正在处理"],
    [{ kind: "executing_tools", inFlight: "2" }, "正在处理"],
    [
      { kind: "retrying_provider", attempt: "1", max: "2", delayMs: "50" },
      "正在重试模型请求",
    ],
    [{ kind: "compacting_context" }, "正在压缩上下文"],
    [{ kind: "finalizing" }, "正在收尾"],
  ]) {
    const activityTask = task({
      currentRunId: "9",
      currentRunPhase: "running",
      runs: [run({ phase: "running", activity, terminal: null })],
    });
    assert.match(
      renderTaskContent(activityTask, "zh-CN"),
      new RegExp(`class="run-line-text" data-live="true">${expected}<`),
    );
    if (activity.kind === "retrying_provider") {
      assert.match(
        renderTaskContent(activityTask, "zh-CN"),
        /第 1\/2 次尝试 · 50 毫秒后重试/,
      );
    }
  }

  const waitingModel = task({
    currentRunId: "9",
    currentRunPhase: "running",
    runs: [
      run({
        phase: "running",
        activity: { kind: "waiting_model" },
        terminal: null,
      }),
    ],
  });
  assert.match(renderTaskContent(waitingModel, "zh-CN"), />正在处理</);

  const stoppingTask = task({
    currentRunId: "9",
    currentRunPhase: "stopping",
    runs: [
      run({
        phase: "stopping",
        activity: { kind: "stopping" },
        terminal: null,
      }),
    ],
  });
  const stoppingContent = renderTaskContent(stoppingTask, "zh-CN");
  assert.match(stoppingContent, />正在停止</);
  assert.doesNotMatch(stoppingContent, />正在处理</);
});

test("a call in flight reads as what it does, with how many go on beside it, and never says the Host knows more", () => {
  const cases = [
    [["Read"], "Read", "读取"],
    [["Edit"], "Edit", "编辑"],
    [["Bash"], "Run a command", "运行命令"],
    [["GenerateImage"], "Generate an image", "生成图片"],
    [["ManageMcp"], "Manage MCP server", "管理 MCP 服务"],
    [["ManageScheduledTasks"], "Manage scheduled tasks", "管理定时任务"],
    // No record of its connector or tool: nothing to name but what it is.
    [["mcp__demo__fetch_web"], "Use Connector tool", "使用 连接器工具"],
    [["Read", "Bash"], "Read, 1 more at once", "读取，另外 1 项同时进行"],
    // The call has ended, or its record has not come: the turn goes on.
    [[], "Working", "正在处理"],
  ];
  for (const [names, english, chinese] of cases) {
    const value = run({
      phase: "running",
      activity: { kind: "executing_tools", inFlight: String(names.length) },
      terminal: null,
      tools: names.map((name, index) =>
        technicalTool({
          id: `tool-${index}`,
          order: String(index + 1),
          name,
          state: "running",
        }),
      ),
    });
    for (const [locale, expected] of [
      ["en-US", english],
      ["zh-CN", chinese],
    ]) {
      const element = (overrides) =>
        localizedView(
          createElement(RunProcess, {
            ...runProcessProps(value),
            ...overrides,
          }),
          locale,
        );
      const view = render(element());
      assert.equal(liveLine(), expected);
      // What the Run itself is in shows at once, over any step.
      view.rerender(element({ requestingStop: true }));
      assert.equal(
        liveLine(),
        locale === "zh-CN" ? "正在请求停止…" : "Requesting stop…",
      );
      view.rerender(element({ synchronized: false }));
      assert.equal(
        liveLine(),
        locale === "zh-CN" ? "状态尚未同步" : "Status not synchronized",
      );
      view.unmount();
    }
  }
});

test("an expanded group distinguishes MCP management from calling a server tool", () => {
  const value = run({
    phase: "running",
    activity: { kind: "waiting_model" },
    terminal: null,
    tools: [
      technicalTool({ name: "ManageMcp" }),
      technicalTool({ id: "tool-2", order: "2", name: "mcp__demo__lookup" }),
    ],
  });
  const view = render(
    localizedView(
      createElement(RunProcess, {
        ...runProcessProps(value),
        expanded: true,
        onExpandedChange() {},
      }),
      "zh-CN",
    ),
  );
  assert.deepEqual(
    [...view.container.querySelectorAll(".run-step > .run-line-text")].map(
      (row) => row.textContent,
    ),
    ["管理 MCP 服务", "使用 连接器工具"],
  );
});

test("Skill names appear in the live line, summary and individual steps", () => {
  const [skill] = decodeRunToolsFixture([processToolsFixture.skillTool]);
  const group = (value) =>
    localizedView(
      createElement(RunProcess, {
        ...runProcessProps(value),
        expanded: true,
        expandedToolIds: new Set([skill.id]),
      }),
      "zh-CN",
    );
  const view = render(group(run({ tools: [skill] })));
  const lines = () =>
    [...view.container.querySelectorAll(".run-line-text")].map(
      (line) => line.textContent,
    );
  const words = "使用技能 frontend-design";
  assert.deepEqual(lines(), [words, words]);
  const detail = view.container.querySelector(".run-process-tool-detail");
  assert.ok(detail.textContent.includes("argument"));
  assert.ok(detail.textContent.includes("Skill contents"));

  view.rerender(
    group(
      run({
        phase: "running",
        terminal: null,
        activity: { kind: "executing_tools", inFlight: "1" },
        tools: [{ ...skill, state: "running", content: "" }],
      }),
    ),
  );
  assert.equal(liveLine(), words);

  const second = {
    ...skill,
    id: "skill-2",
    order: "2",
    input: '{"name":"review"}',
    presentation: { kind: "skill", target: "review" },
  };
  view.rerender(group(run({ tools: [skill, second] })));
  assert.deepEqual(lines(), ["使用技能 2 次", words, "使用技能 review"]);
  view.rerender(group(run({ tools: [{ ...skill, presentation: null }] })));
  assert.deepEqual(lines(), ["使用技能 1 次", "使用技能"]);
  view.unmount();
});

/** A call of a connector's tool, as its record is kept. */
const connectorAlias = "mcp__mw310qa__a3a93d9e801b144047ef6e3d9778488c";
function connectorCall(overrides = {}) {
  return technicalTool({
    name: connectorAlias,
    mcpToolName: "qa_stamp",
    connectorNamespace: "mw310qa",
    approvalRequestId: null,
    ...overrides,
  });
}
const mw310qa = new Map([["mw310qa", "MW310QA"]]);

test("a connector's call is shown under the names known of it, never under its alias", () => {
  // The four cases of what is still known when the row is drawn.
  const cases = [
    [mw310qa, "qa_stamp", ["MW310QA · qa_stamp", "MW310QA · qa_stamp"]],
    [new Map(), "qa_stamp", ["qa_stamp", "qa_stamp"]],
    [mw310qa, null, ["MW310QA", "MW310QA"]],
    [new Map(), null, ["连接器工具", "Connector tool"]],
    // The server's own name is shown as it is written.
    [mw310qa, "qa__stamp", ["MW310QA · qa__stamp", "MW310QA · qa__stamp"]],
  ];
  for (const [connectorNames, mcpToolName, names] of cases)
    for (const [index, locale] of ["zh-CN", "en-US"].entries())
      for (const state of ["running", "completed", "failed"]) {
        const live = state === "running";
        const value = run({
          phase: "running",
          activity: live
            ? { kind: "executing_tools", inFlight: "1" }
            : { kind: "waiting_model" },
          terminal: null,
          tools: [
            connectorCall({
              mcpToolName,
              state,
              isError: state === "failed",
              input: '{"a":1}',
              content: live ? "" : "done",
            }),
          ],
        });
        const view = render(
          localizedView(
            createElement(RunProcess, {
              ...runProcessProps(value),
              connectorNames,
              expanded: true,
              expandedToolIds: new Set(["tool-1"]),
              onExpandedChange() {},
            }),
            locale,
          ),
        );
        const name = names[index];
        const text = (selector) =>
          view.container.querySelector(selector)?.textContent;
        const html = view.container.innerHTML;
        assert.equal(html.includes("mcp__"), false, html);
        assert.equal(html.includes("a3a93d9e"), false, html);
        const words = `${translate(locale, "process.mcp.step")} ${name}`;
        assert.equal(text(".run-step > .run-line-text"), words);
        // The line over it says the same, whatever became of the call.
        const didNotWork = translate(locale, "process.step_failed");
        assert.equal(
          text(".run-line-body > .run-line-text"),
          { running: words, failed: `${words} ${didNotWork}` }[state] ??
            translate(locale, "run.activity.waiting_model"),
        );
        // The row's button and its details are named alike.
        assert.equal(
          view.container
            .querySelector(".run-step > .run-line-toggle")
            .getAttribute("aria-label"),
          translate(locale, "run.process.toggle_tool", { name: words }),
        );
        assert.ok(
          [...view.container.querySelectorAll("[aria-label]")].some(
            (element) =>
              !element.matches("button") &&
              element.getAttribute("aria-label").includes(name),
          ),
          html,
        );
        view.unmount();
      }
});

test("a refused connector call names itself in its reason and leaves other text alone", () => {
  const other = "mcp__files__0123456789abcdef0123456789abcdef";
  // A replacement pattern in a name is only text.
  for (const displayName of ["MW310QA", "$&$1"])
    for (const [errorDetail, content] of [
      [`User denied the call to ${connectorAlias} after ${other}`, ""],
      // The result itself is the reason, for a server's own failure.
      [null, `[ERROR] ${connectorAlias} refused, ${connectorAlias}: ${other}`],
    ])
      for (const expanded of [false, true]) {
        const value = run({
          tools: [
            connectorCall({
              state: "failed",
              isError: true,
              input: `{"note":"${other}"}`,
              errorDetail,
              content,
            }),
          ],
        });
        const view = render(
          localizedView(
            createElement(RunProcess, {
              ...runProcessProps(value),
              connectorNames: new Map([["mw310qa", displayName]]),
              expanded: true,
              expandedToolIds: new Set(expanded ? ["tool-1"] : []),
              onExpandedChange() {},
            }),
          ),
        );
        const name = `${displayName} · qa_stamp`;
        const reason = (errorDetail ?? content).replaceAll(
          connectorAlias,
          () => name,
        );
        const row = view.container.querySelector(".run-steps li");
        assert.ok(row.querySelector(".run-step").textContent.includes(name));
        if (expanded)
          assert.ok(
            view.container
              .querySelector(".run-process-tool-detail")
              .textContent.includes(reason),
          );
        else assert.equal(row.querySelector(".run-step-reason").title, reason);
        // Not in a title or any other attribute either.
        assert.equal(view.container.innerHTML.includes(connectorAlias), false);
        // What the call sent and what other tools it names are data.
        assert.ok(view.container.innerHTML.includes(other));
        view.unmount();
      }
});

test("a connector added, renamed or removed renames the calls already on screen, and nothing else rerenders them", async () => {
  const counts = new Map();
  const renderRunSupplement = ({ runId }) => {
    counts.set(runId, (counts.get(runId) ?? 0) + 1);
    return null;
  };
  const refused = (id) =>
    connectorCall({
      id,
      state: "failed",
      isError: true,
      input: '{"stamp":1}',
      errorDetail: `User denied ${connectorAlias}`,
    });
  // The first two Runs come from an earlier page, the others from the
  // Task's. An ended Run keeps the rows of what failed, a working one opens
  // any.
  const history = [
    run({ id: "1", tools: [refused("earlier")] }),
    run({ id: "2", tools: [connectorCall({ content: "done" })] }),
  ];
  const page = task({
    currentRunId: "5",
    currentRunPhase: "running",
    runs: [
      run({ id: "3", tools: [refused("latest")] }),
      environmentBreakerRun(
        "4",
        {
          kind: "connector",
          connectorNamespace: "mw310qa",
          tool: connectorAlias,
          code: "instance_unavailable",
        },
        "review_connector",
      ),
      run({
        id: "5",
        phase: "running",
        activity: { kind: "executing_tools", inFlight: "1" },
        terminal: null,
        tools: [
          connectorCall({ id: "live", state: "running", input: '{"stamp":2}' }),
        ],
      }),
    ],
  });
  const loadRunTools = runToolsLoaderFor([...history, ...page.runs]);
  let state = initialAppState;
  const accept = (version, mcpConnectors) => {
    const fresh = structuredClone(page);
    state = appReducer(state, {
      type: "snapshot.accepted",
      receivedAt: version,
      snapshot: {
        ...initialAppState.snapshot,
        revision: String(version),
        // Decoded anew from every snapshot, as the client does.
        mcpConnectors: structuredClone(mcpConnectors),
        taskPage: {
          task: withToolSummaries(fresh),
          runManifest: [...history, ...fresh.runs].map(({ id }) => ({
            id,
            contentVersion: "1",
          })),
        },
        historyPage:
          version === 1 ? { runs: history.map(withToolSummary) } : null,
      },
    });
    return state.snapshot;
  };
  function Conversation({ snapshot }) {
    return createElement(TaskContent, {
      revision: snapshot.revision,
      task: snapshot.tasks[0],
      snapshotReceivedAt: 1,
      synchronized: true,
      connectorNames: useConnectorNames(snapshot.mcpConnectors),
      loadRunTools,
      renderRunSupplement,
      onOpenConnectors() {},
      onContinueRun() {},
      onReviewFileChanges() {},
      onRespond() {},
      renderPendingUi() {},
    });
  }
  const locale = {
    locale: "en-US",
    setLocale() {},
    t: (id, values) => translate("en-US", id, values),
  };
  const element = (version, mcpConnectors) =>
    createElement(
      I18nContext.Provider,
      { value: locale },
      createElement(Conversation, { snapshot: accept(version, mcpConnectors) }),
    );
  const named = (displayName) => [{ namespace: "mw310qa", displayName }];
  const view = render(element(1, named("MW310QA")));
  const exchange = (id) =>
    view.container.querySelector(`[data-run-id="${id}"]`);
  // Open every fold down to the details of a call.
  for (const id of ["1", "2", "3", "5"]) {
    for (const closed of [".run-process-header", ".run-line-toggle"]) {
      const button = exchange(id).querySelector(
        `${closed}[aria-expanded="false"]`,
      );
      if (button && !(id === "2" && closed === ".run-line-toggle"))
        fireEvent.click(button);
    }
    if (id === "2") continue;
    const step = () =>
      exchange(id).querySelector(".run-step > .run-line-toggle");
    await waitFor(() => assert.equal(step() !== null, true, id));
    fireEvent.click(step());
  }
  const expectNames = (name, fault) => {
    assert.ok(
      exchange("2").textContent.includes(`Use ${name}`),
      exchange("2").textContent,
    );
    for (const id of ["1", "3", "5"]) {
      const row = exchange(id).querySelector(".run-step > .run-line-toggle");
      assert.equal(row.parentElement.textContent.includes(name), true);
      const label = translate("en-US", "run.process.toggle_tool", {
        name: `Use ${name}`,
      });
      assert.equal(row.getAttribute("aria-label"), label);
      const detail = document.getElementById(row.getAttribute("aria-controls"));
      const region = detail.querySelector("[aria-label]");
      assert.ok(region.getAttribute("aria-label").includes(name));
    }
    for (const id of ["1", "3"])
      assert.ok(exchange(id).textContent.includes(`User denied ${name}`));
    assert.equal(liveLine(), `Use ${name}`);
    assert.ok(
      exchange("4").textContent.includes(
        translate("en-US", "run.environment_fault.connector", { name: fault }),
      ),
    );
    assert.equal(view.container.innerHTML.includes(connectorAlias), false);
  };
  expectNames("MW310QA · qa_stamp", "MW310QA");

  // A snapshot that changes no name reaches no row.
  counts.clear();
  view.rerender(element(2, named("MW310QA")));
  assert.deepEqual(Object.fromEntries(counts), {});

  view.rerender(element(3, named("Stamps")));
  expectNames("Stamps · qa_stamp", "Stamps");
  assert.equal(view.container.textContent.includes("MW310QA"), false);

  view.rerender(element(4, []));
  expectNames("qa_stamp", "mw310qa");
  assert.equal(view.container.textContent.includes("Stamps"), false);

  view.rerender(element(5, named("Back")));
  expectNames("Back · qa_stamp", "Back");
});

test("Work process does not duplicate Tool file references", () => {
  const referenced = task({
    currentRunId: "9",
    currentRunPhase: "running",
    runs: [
      run({
        phase: "running",
        activity: { kind: "executing_tools", inFlight: "1" },
        terminal: null,
        output: {
          commentary: [],
          response: "",
          responseKind: null,
          provisional: "",
          redacted: false,
          provisionalRedacted: false,
        },
        tools: Array.from({ length: 8 }, (_, index) =>
          technicalTool({
            id: `tool-${index}`,
            order: String(index + 1),
            fileRefs: [
              {
                id: `file-${index}`,
                title: "index.html",
                displayPath: "index.html",
              },
            ],
          }),
        ),
      }),
    ],
  });
  render(taskContentElement(referenced));
  assert.equal(document.querySelector(".ai-exchange footer"), null);
  assert.equal(
    screen.queryByRole("button", { name: "Preview index.html" }),
    null,
  );
  assert.equal(liveLine(), "Working");
  assert.ok(document.querySelector(".run-steps") === null);
  assert.equal(
    screen.queryByRole("button", { name: "Preview index.html" }),
    null,
  );
  assert.equal(document.querySelector(".ai-exchange footer"), null);
});

test("conversation references stay in their owning Run and become plain text when invalidated", () => {
  const referenced = task({
    currentRunId: "0",
    currentRunPhase: null,
    runs: ["9", "10"].map((id) =>
      run({
        id,
        output: {
          commentary: [],
          response: "已生成 `report.txt`。",
          responseKind: "final",
          provisional: "",
          redacted: false,
          provisionalRedacted: false,
        },
        tools: [
          technicalTool({
            fileRefs: [
              {
                id: `ref-${id}`,
                title: "report.txt",
                displayPath: "report.txt",
              },
            ],
          }),
        ],
      }),
    ),
  });
  const opened = [];
  const props = {
    workspaceIdentity: { workspaceId: "1", workspaceEpoch: "2" },
    onPreviewWorkspaceFile: (...args) => opened.push(args),
  };
  const view = render(taskContentElement(referenced, "1", props));
  const openers = screen.getAllByRole("button", { name: "Preview report.txt" });
  fireEvent.click(openers[0]);
  fireEvent.click(openers[1]);
  assert.deepEqual(
    opened.map(([taskId, path]) => [taskId, path]),
    [
      ["3", "report.txt"],
      ["3", "report.txt"],
    ],
  );
  const next = structuredClone(referenced);
  next.runs[0].tools = [];
  view.rerender(taskContentElement(next, "2", props));
  assert.equal(
    screen.getAllByRole("button", { name: "Preview report.txt" }).length,
    1,
  );
  assert.equal(document.querySelectorAll(".agent-response code").length, 2);
  assert.equal(
    document.querySelector(".agent-response").querySelector("button"),
    null,
  );
  assert.equal(document.querySelector(".run-process-files"), null);
});

test("Run File Changes summary is capability-gated and only shows recorded changes", () => {
  const recorded = task({
    runs: [
      run({
        tools: [technicalTool()],
        fileChanges: {
          observation: "incomplete",
          changes: [
            {
              id: "change-1",
              order: "1",
              kind: "modified",
              status: "applied",
              displayPath: "src/main.zig",
              fromDisplayPath: null,
              beforeBytes: "12",
              afterBytes: "14",
              diffAvailable: true,
              diffComplete: true,
              redacted: false,
            },
          ],
        },
      }),
    ],
  });
  const hidden = renderToStaticMarkup(taskContentElement(recorded));
  assert.doesNotMatch(hidden, /Changes this turn|Review changes/);

  const view = render(
    taskContentElement(recorded, "1", { fileChangesEnabled: true }),
  );
  assert.equal(
    view.container.querySelectorAll('[data-change-details="true"]').length,
    1,
  );
  assert.equal(view.container.querySelector(".run-change-details"), null);
  assert.doesNotMatch(view.container.textContent, /Record may be incomplete/);
  assert.equal(
    screen.queryByRole("button", { name: /Changes this turn.*Review changes/ }),
    null,
  );
  expandChangeDetails();
  const visible = view.container.innerHTML;
  assert.doesNotMatch(visible, /Record may be incomplete/);
  assert.match(visible, />Changes this turn</);
  assert.match(visible, />1 file</);
  assert.doesNotMatch(visible, /1 changes/);
  assert.match(visible, />Review changes</);
  assert.match(
    visible,
    /<button[^>]*>.*Changes this turn.*Review changes.*<\/button>/,
  );
  assert.ok(
    visible.indexOf(">Changes this turn<") <
      visible.indexOf('class="message-info-bar" data-role="assistant"'),
  );
  assert.ok(
    visible.indexOf("run-process-fold") < visible.indexOf("agent-response"),
  );
  assert.match(visible, /run-process-fold/);
  assert.match(visible, />0:12</);
  assert.ok(
    visible.indexOf("run-process-fold") <
      visible.indexOf(">Changes this turn<"),
  );

  const incomplete = task({
    runs: [
      run({
        fileChanges: { observation: "incomplete", changes: [] },
      }),
    ],
  });
  view.rerender(
    taskContentElement(incomplete, "1", { fileChangesEnabled: true }),
  );
  assert.equal(
    view.container.querySelector('[data-change-details="true"]'),
    null,
  );
  assert.doesNotMatch(
    view.container.textContent,
    /Changes this turn|Review changes|File changes for this run could not be fully verified/,
  );
});

function filePreviewElement(state, onRefresh = () => {}) {
  return localizedView(
    createElement(
      "div",
      null,
      createElement(FilePreviewRefreshAction, { state, onRefresh }),
      createElement(StatefulFilePreviewView, { state, onRetry: onRefresh }),
    ),
  );
}

function StatefulFilePreviewView({ state, onRetry }) {
  const [mode, setMode] = useState("preview");
  const [scrollTop, setScrollTop] = useState(0);
  return createElement(FilePreviewView, {
    state,
    mode,
    scrollTop,
    onModeChange: setMode,
    onScrollTopChange: setScrollTop,
    onRetry,
  });
}

test("source preview language resolution is explicit and bounded", () => {
  for (const [path, content, expected] of [
    ["src/main.MTS", "", "typescript"],
    ["src/component.tsx", "", "tsx"],
    ["C:\\workspace\\Makefile", "", "makefile"],
    ["containers/Dockerfile", "", "docker"],
    ["native/CMakeLists.txt", "", "cmake"],
    ["crates/Cargo.lock", "", "toml"],
    ["ruby/Gemfile", "", "ruby"],
    ["native/build.zon", "", "zig"],
    ["config/settings.JSON", "", "json"],
    ["docs/readme.Markdown", "", "markdown"],
    ["web/page.HTML", "", "markup"],
    ["scripts/release", "#!/usr/bin/env -S node --no-warnings\n", "javascript"],
    ["scripts/check.command", "#!/usr/bin/env bash\n", "bash"],
    ["scripts/check", "#!/opt/tools/python3\n", "python"],
    ["notes.txt", "const misleading = true;", null],
  ]) {
    assert.equal(resolvePreviewLanguage(path, content), expected);
  }

  assert.equal(isWithinHighlightBudget("x".repeat(65_536)), true);
  assert.equal(isWithinHighlightBudget("x".repeat(65_537)), false);
  assert.equal(isWithinHighlightBudget("x\n".repeat(1_499)), true);
  assert.equal(isWithinHighlightBudget("x\n".repeat(1_500)), false);
  assert.equal(isWithinHighlightBudget("x\r".repeat(1_500)), false);
});

test("source preview line numbers preserve every displayed line boundary", () => {
  for (const [content, expected] of [
    ["", 1],
    ["plain", 1],
    ["plain\n", 2],
    ["one\ntwo\nthree", 3],
    ["one\r\ntwo", 2],
    ["one\rtwo", 2],
    ["\n\n", 3],
  ]) {
    assert.equal(countSourceLines(content), expected);
  }

  const content = "first\r\n\r\nthird\n";
  render(
    createElement(HighlightedSource, {
      displayPath: "notes.txt",
      content,
    }),
  );
  assert.equal(
    document.querySelector(".task-panel-code-gutter").textContent,
    "1\n2\n3\n4",
  );
  assert.equal(
    document
      .querySelector(".task-panel-code-gutter")
      .getAttribute("aria-hidden"),
    "true",
  );
  assert.equal(
    document.querySelector(".task-panel-code-source code").textContent,
    content,
  );
});

test("source preview does not load grammars for unknown or oversized content", async () => {
  let loadCount = 0;
  const loadHighlighter = async () => {
    loadCount += 1;
    throw new Error("must not load");
  };
  const view = render(
    createElement(HighlightedSource, {
      displayPath: "notes.txt",
      content: "plain text",
      loadHighlighter,
    }),
  );
  view.rerender(
    createElement(HighlightedSource, {
      displayPath: "large.js",
      content: "x".repeat(65_537),
      loadHighlighter,
    }),
  );
  view.rerender(
    createElement(HighlightedSource, {
      displayPath: "many-lines.js",
      content: "x\n".repeat(1_500),
      loadHighlighter,
    }),
  );
  await act(async () => Promise.resolve());
  assert.equal(loadCount, 0);
});

test("source preview keeps plain text after one failed highlight attempt", async () => {
  let loadCount = 0;
  const content = "const ready = true;";
  const props = {
    displayPath: "main.js",
    content,
    loadHighlighter: async () => {
      loadCount += 1;
      throw new Error("fixture load failure");
    },
  };
  const view = render(createElement(HighlightedSource, props));
  await waitFor(() => assert.equal(loadCount, 1));
  view.rerender(createElement(HighlightedSource, props));
  await act(async () => Promise.resolve());
  assert.equal(loadCount, 1);
  assert.equal(
    document.querySelector(".task-panel-code-source code").textContent,
    content,
  );
  assert.equal(document.querySelector(".token"), null);
});

test("source preview accepts only text-preserving span ASTs", () => {
  const valid = {
    type: "root",
    children: [
      {
        type: "element",
        tagName: "span",
        properties: { className: ["token", "keyword"] },
        children: [{ type: "text", value: "const" }],
      },
      { type: "text", value: " ready = true;" },
    ],
  };
  assert.notEqual(validateHighlightTree(valid, "const ready = true;"), null);
  assert.equal(validateHighlightTree(valid, "changed"), null);
  assert.equal(
    validateHighlightTree(
      {
        type: "root",
        children: [
          {
            type: "element",
            tagName: "img",
            properties: { src: "https://example.com/track.png" },
            children: [],
          },
        ],
      },
      "",
    ),
    null,
  );

  for (const properties of [
    { className: ["token", "keyword"], style: "display:none" },
    { className: ["token", 'keyword" onclick="attack'] },
  ]) {
    assert.equal(
      validateHighlightTree(
        {
          type: "root",
          children: [
            {
              type: "element",
              tagName: "span",
              properties,
              children: [{ type: "text", value: "const" }],
            },
          ],
        },
        "const",
      ),
      null,
    );
  }

  let tooDeep = { type: "text", value: "" };
  for (let depth = 0; depth < 9; depth += 1) {
    tooDeep = {
      type: "element",
      tagName: "span",
      properties: { className: ["token"] },
      children: [tooDeep],
    };
  }
  assert.equal(
    validateHighlightTree({ type: "root", children: [tooDeep] }, ""),
    null,
  );
  assert.equal(
    validateHighlightTree(
      {
        type: "root",
        children: Array.from({ length: 20_000 }, () => ({
          type: "text",
          value: "",
        })),
      },
      "",
    ),
    null,
  );
});

test("source preview progressively applies the registered grammar", async () => {
  const content = 'const 名称 = "🙂";\r\n\t// 保持原文\r\n';
  render(
    createElement(HighlightedSource, {
      displayPath: "src/main.zig",
      content,
    }),
  );
  assert.equal(
    document.querySelector(".task-panel-code-source code").textContent,
    content,
  );
  await waitFor(() => assert.ok(document.querySelector(".token.keyword")));
  assert.equal(
    document.querySelector(".task-panel-code-source code").textContent,
    content,
  );
});

test("source preview rejects a late highlight result after the file changes", async () => {
  let resolveLoader;
  let loadCount = 0;
  const loadHighlighter = () => {
    loadCount += 1;
    return new Promise((resolve) => {
      resolveLoader = resolve;
    });
  };
  const view = render(
    createElement(HighlightedSource, {
      displayPath: "old.js",
      content: "const oldValue = true;",
      loadHighlighter,
    }),
  );
  await waitFor(() => assert.equal(loadCount, 1));

  view.rerender(
    createElement(HighlightedSource, {
      displayPath: "notes.txt",
      content: "current plain text",
      loadHighlighter,
    }),
  );
  await act(async () => {
    resolveLoader({
      highlightSource() {
        return {
          type: "root",
          children: [
            {
              type: "element",
              tagName: "span",
              properties: { className: ["token", "keyword"] },
              children: [{ type: "text", value: "const" }],
            },
            { type: "text", value: " oldValue = true;" },
          ],
        };
      },
    });
    await Promise.resolve();
  });

  assert.equal(
    document.querySelector(".task-panel-code-source code").textContent,
    "current plain text",
  );
  assert.equal(document.querySelector("span.token"), null);
});

test("Task Panel renders file content without explanatory chrome", async () => {
  const state = {
    selected: {
      id: "file-1",
      title: "main.zig",
      displayPath: "src/main.zig",
    },
    phase: "settled",
    preview: {
      state: "ready",
      content: "const ready = true;",
      truncated: false,
      redacted: false,
    },
  };
  render(filePreviewElement(state));
  assert.ok(screen.getByRole("button", { name: "Refresh" }));
  assert.equal(screen.queryByRole("button", { name: "Preview details" }), null);
  assert.equal(screen.queryByText("Recorded diff"), null);
  assert.ok(screen.getByText("const ready = true;"));
  await waitFor(() => assert.ok(document.querySelector(".token.keyword")));
  assert.equal(document.querySelector(".task-panel-code").tabIndex, 0);
  assert.equal(screen.queryByRole("combobox"), null);
});

test("file preview actions and content remain independently composable", () => {
  const markup = renderToStaticMarkup(
    localizedView(
      createElement(FilePreviewView, {
        state: {
          selected: { id: "file-1", displayPath: "main.zig" },
          phase: "settled",
          preview: {
            state: "ready",
            content: "const ready = true;",
            truncated: false,
            redacted: false,
          },
        },
        mode: "preview",
        scrollTop: 0,
        onModeChange() {},
        onScrollTopChange() {},
        onRetry() {},
      }),
    ),
  );
  assert.match(markup, /const ready = true;/);
  assert.doesNotMatch(
    markup,
    /Preview details|Refresh|task-panel-resource-header/,
  );
});

test("Markdown preview renders documents, switches to source, and preserves mode while refreshing", async () => {
  const content =
    "# API guide\n\n**Strong**\nwrapped by hand\n\n| key | value |\n| --- | --- |\n| page | 1 |\n\n- [x] done\n\n> note\n\n```\nGET /users\n```\n\n![Remote image](https://example.com/track.png)\n\n[local](relative.md)\n\n<script>alert(1)</script>";
  const state = {
    selected: { id: "doc", displayPath: "doc.MD", title: "doc.MD" },
    phase: "settled",
    preview: { state: "ready", content, truncated: true, redacted: true },
  };
  let refreshes = 0;
  const element = (next) => filePreviewElement(next, () => refreshes++);
  const view = render(element(state));
  assert.ok(screen.getByRole("heading", { name: "API guide" }));
  assert.ok(screen.getByRole("table"));
  assert.equal(document.querySelectorAll(".ai-markdown br").length, 0);
  assert.ok(document.querySelector("blockquote"));
  assert.equal(document.querySelector("input[type=checkbox]").disabled, true);
  assert.equal(
    document.querySelector("pre.code-block-preview").textContent,
    "GET /users",
  );
  assert.equal(document.querySelector("img, script, iframe"), null);
  assert.equal(document.querySelector('a[href="relative.md"]'), null);
  assert.ok(screen.getByText("Remote image"));
  assert.ok(screen.getByText("Preview truncated"));
  assert.ok(screen.getByText("Known sensitive content was hidden"));
  fireEvent.click(screen.getByRole("tab", { name: "Source" }));
  assert.equal(
    document.querySelector(".task-panel-code-source code").textContent,
    content,
  );
  await waitFor(() => assert.ok(document.querySelector(".token")));
  assert.equal(screen.queryByRole("heading", { name: "API guide" }), null);
  assert.equal(document.querySelector("table"), null);
  fireEvent.click(screen.getByRole("button", { name: "Refresh" }));
  assert.equal(refreshes, 1);
  view.rerender(element({ ...state, phase: "loading", preview: null }));
  assert.equal(document.querySelector("pre"), null);
  view.rerender(
    element({ ...state, preview: { ...state.preview, content: "# Updated" } }),
  );
  assert.equal(
    screen.getByRole("tab", { name: "Source" }).getAttribute("aria-selected"),
    "true",
  );
  assert.equal(
    document.querySelector(".task-panel-code-source code").textContent,
    "# Updated",
  );
  fireEvent.click(screen.getByRole("tab", { name: "Preview" }));
  assert.ok(screen.getByRole("heading", { name: "Updated" }));
});

test("CSV opens as a table with a source view, while incomplete or invalid data stays in source", () => {
  const content = 'City,Sales\n"Shanghai, CN",12\n';
  const preview = {
    state: "ready",
    content,
    redacted: false,
    truncated: false,
  };
  const element = (values = {}) =>
    filePreviewElement({
      selected: { id: "sales", displayPath: "sales.csv", title: "sales.csv" },
      phase: "settled",
      preview: { ...preview, ...values },
    });
  const view = render(element());
  const table = screen.getByRole("table");
  assert.ok(within(table).getByRole("cell", { name: "Shanghai, CN" }));
  fireEvent.click(screen.getByRole("tab", { name: "Source" }));
  assert.equal(screen.queryByRole("table"), null);
  assert.equal(
    document.querySelector(".task-panel-code-source code").textContent,
    content,
  );
  fireEvent.click(screen.getByRole("tab", { name: "Preview" }));
  assert.ok(screen.getByRole("table"));
  for (const values of [
    { truncated: true },
    { redacted: true },
    { content: 'City,Sales\n"unfinished,12' },
  ]) {
    view.rerender(element(values));
    assert.equal(screen.queryByRole("table"), null);
    assert.equal(screen.queryByRole("tablist"), null);
    assert.equal(
      document.querySelector(".task-panel-code-source code").textContent,
      values.content ?? content,
    );
  }
});

test("HTML and scripts appear only as inert source in the task panel", async () => {
  for (const path of ["notes.txt", "script.js", "page.html", "page.HTM"]) {
    const content =
      '<h1>Page</h1><script>window.zero.invoke("attack")</script><img src="https://example.com/track.png">';
    const state = {
      selected: { id: path, displayPath: path, title: path },
      phase: "settled",
      preview: {
        state: "ready",
        content,
        redacted: false,
        truncated: false,
      },
    };
    render(filePreviewElement(state));
    assert.equal(screen.queryByRole("tablist"), null);
    if (path === "notes.txt") {
      await act(async () => Promise.resolve());
      assert.equal(document.querySelector(".token"), null);
    } else {
      await waitFor(() => assert.ok(document.querySelector(".token")));
    }
    assert.equal(
      document.querySelector(".task-panel-code-source code").textContent,
      content,
    );
    assert.equal(document.querySelector("h1, script, img, iframe"), null);
    assert.equal(
      screen.queryByRole("button", { name: "Preview details" }),
      null,
    );
    cleanup();
  }
});

test("new Task approval menu selects all three real modes without another confirmation", async () => {
  const selected = [];
  function ModeDraft() {
    const [mode, setMode] = useState("manual");
    return createElement(NewTaskApprovalModeMenu, {
      disabled: false,
      approvalModes: ["manual", "auto_review", "full_access"],
      approvalMode: mode,
      onApprovalModeChange(value) {
        selected.push(value);
        setMode(value);
      },
    });
  }
  for (const label of [/Automatic approval/, /Full access/]) {
    render(
      createElement(
        I18nContext.Provider,
        {
          value: {
            locale: "en-US",
            setLocale() {},
            t: (id, values) => translate("en-US", id, values),
          },
        },
        createElement(ModeDraft),
      ),
    );
    const user = userEvent.setup({ document: dom.window.document });
    const trigger = screen.getByRole("combobox", { name: "Approval mode" });
    trigger.focus();
    await user.keyboard("{ArrowDown}");
    await screen.findByRole("listbox");
    assert.equal(screen.getAllByRole("option").length, 3);
    await user.click(screen.getByRole("option", { name: label }));
    assert.equal(screen.queryByRole("alertdialog"), null);
    cleanup();
  }
  assert.deepEqual(selected, ["auto_review", "full_access"]);
});

test("manual and fallback permission cards keep keyboard-driven decisions usable", async () => {
  for (const state of ["idle", "needs_user"]) {
    const responses = [];
    render(
      createElement(
        I18nContext.Provider,
        {
          value: {
            locale: "en-US",
            setLocale() {},
            t: (id, values) => translate("en-US", id, values),
          },
        },
        createElement(ApprovalPanel, {
          pending: {
            requestId: "request-review",
            runId: "7",
            order: "1",
            redacted: false,
            kind: "permission",
            ...(state === "idle" ? { previousPolicy: true } : {}),
            toolNamespace: "builtin",
            tool: "Bash",
            toolBinding: "builtin:Bash",
            presentation: null,
            args: "npm test",
            policyGeneration: "1",
            canonicalArgumentsDigest: "digest",
            candidate: null,
            availableChoices: ["deny_once", "allow_once"],
            unattendedDeadlineUnixMs: null,
          },
          task: {
            uiHistory: [],
            restorePermission: null,
            permissionReviewState: state,
          },
          busy: false,
          responsePhase: "idle",
          respond: (value) => responses.push(value),
        }),
      ),
    );
    if (state === "idle") {
      assert.match(
        screen.getByRole("status").textContent,
        /rules in effect before the mode changed/,
      );
    } else {
      assert.equal(screen.queryByRole("status"), null);
    }
    assert.equal(
      screen.queryByText(/couldn't finish and made no judgment/),
      null,
    );
    const user = userEvent.setup({ document: dom.window.document });
    screen.getByRole("button", { name: "Request information" }).focus();
    await user.keyboard("{Enter}");
    if (state === "needs_user")
      assert.ok(
        screen.getByText(
          /couldn't finish and made no judgment. That doesn't mean the operation is unsafe/,
        ),
      );
    assert.equal(screen.getByRole("button", { name: "Deny" }).disabled, false);
    assert.equal(
      screen.getByRole("button", { name: "Allow once" }).disabled,
      false,
    );
    const deny = screen.getByRole("button", { name: "Deny" });
    assert.equal(deny.tabIndex, 0);
    deny.focus();
    assert.ok(
      document.activeElement === deny,
      "Deny must receive keyboard focus",
    );
    await user.keyboard("{Enter}");
    assert.deepEqual(responses, [
      { kind: "permission", permission: "deny_once" },
    ]);
    cleanup();
  }
});

test("permission actions expose all and only Host choices without granting on render", async () => {
  const labels = {
    deny_once: "Deny",
    allow_once: "Allow once",
    allow_session: "Always allow",
  };
  for (const sessionChoices of [[], ["allow_session"]]) {
    const responses = [];
    const availableChoices = ["deny_once", "allow_once", ...sessionChoices];
    const view = render(
      localizedView(
        createElement(ApprovalPanel, {
          pending: {
            requestId: "image-permission",
            tool: "GenerateImage",
            presentation: null,
            args: '{"prompt":"Starry sky"}',
            candidate: sessionChoices.length
              ? { ruleId: "image-rule", scope: "exact_arguments" }
              : null,
            availableChoices,
          },
          task: {
            uiHistory: [],
            restorePermission: null,
            permissionReviewState: "idle",
          },
          busy: false,
          responsePhase: "idle",
          respond: (payload) => responses.push(payload),
        }),
      ),
    );
    assert.deepEqual(
      responses,
      [],
      "rendering the primary action must not grant permission",
    );
    assert.equal(screen.queryByRole("menuitem"), null);
    for (const [choice, label] of Object.entries(labels)) {
      const button = screen.queryByRole("button", { name: label, exact: true });
      assert.equal(Boolean(button), availableChoices.includes(choice));
      if (!button) continue;
      assert.equal(
        button.title,
        label,
        "single-line labels retain their full accessible text",
      );
      assert.equal(
        button.classList.contains("approval-primary"),
        choice ===
          (sessionChoices.includes("allow_session")
            ? "allow_session"
            : "allow_once"),
      );
      fireEvent.click(button);
      assert.deepEqual(responses.at(-1), {
        kind: "permission",
        permission: choice,
      });
    }
    assert.equal(
      view.container.querySelector(".approval-session-scope") !== null,
      sessionChoices.length > 0,
    );
    if (sessionChoices.length) {
      assert.ok(
        screen.getByText(
          translate("en-US", "approval.scope_session_available"),
        ),
      );
      assert.equal(
        view.container.querySelectorAll(".approval-session-scope p").length,
        1,
      );
    }
    assert.equal(
      view.container.querySelectorAll(".approval-primary").length,
      1,
    );
    cleanup();
  }
});

test("the card offers exactly the choices the Host publishes, and judges none itself", () => {
  // The Host hides a remembered allow the card cannot state; the card does
  // not second-guess what it publishes.
  for (const [candidate, availableChoices] of [
    [
      { ruleId: "rule-1", scope: "exact_arguments" },
      ["deny_once", "allow_once"],
    ],
    [
      { ruleId: "rule-1", scope: "exact_arguments" },
      ["deny_once", "allow_once", "allow_session"],
    ],
    // Whatever the request carries, the Host's choices are the card's.
    [null, ["deny_once", "allow_once", "allow_session"]],
  ]) {
    const view = render(
      localizedView(
        createElement(ApprovalPanel, {
          pending: {
            requestId: "host-choices",
            tool: "GenerateImage",
            presentation: null,
            args: "{}",
            candidate,
            availableChoices,
          },
          task: {
            uiHistory: [],
            restorePermission: null,
            permissionReviewState: "idle",
          },
          busy: false,
          responsePhase: "idle",
          respond() {},
        }),
      ),
    );
    assert.deepEqual(
      Array.from(
        view.container.querySelectorAll("button.approval-choice"),
        (button) => button.dataset.choice,
      ).sort(),
      [...availableChoices].sort(),
    );
    assert.equal(
      view.container.querySelector(".approval-session-scope") !== null,
      availableChoices.includes("allow_session"),
    );
    cleanup();
  }
  for (const candidate of [null, undefined]) {
    const responses = [];
    const view = render(
      localizedView(
        createElement(ApprovalPanel, {
          pending: {
            requestId: "missing-candidate",
            tool: "GenerateImage",
            presentation: null,
            args: "{}",
            candidate,
            availableChoices: ["deny_once", "allow_once"],
          },
          task: {
            uiHistory: [],
            restorePermission: null,
            permissionReviewState: "idle",
          },
          busy: false,
          responsePhase: "idle",
          respond: (payload) => responses.push(payload),
        }),
      ),
    );
    assert.equal(
      view.container.querySelectorAll("button.approval-choice").length,
      2,
    );
    assert.equal(screen.queryByRole("button", { name: /^Always / }), null);
    assert.equal(view.container.querySelector(".approval-session-scope"), null);
    assert.equal(
      screen
        .getByRole("button", { name: "Allow once" })
        .classList.contains("approval-primary"),
      true,
    );
    assert.deepEqual(responses, []);
    cleanup();
  }
});

test("permission actions remeasure card width and option text without changing the decision", async (ctx) => {
  let availableWidth = 650;
  let optionWidth = 90;
  let resize;
  const previousObserver = globalThis.ResizeObserver;
  const previousWidth = Object.getOwnPropertyDescriptor(
    HTMLElement.prototype,
    "clientWidth",
  );
  const originalRectangle = HTMLElement.prototype.getBoundingClientRect;
  globalThis.ResizeObserver = class {
    constructor(callback) {
      resize = callback;
    }
    observe() {}
    disconnect() {}
  };
  Object.defineProperty(HTMLElement.prototype, "clientWidth", {
    configurable: true,
    get() {
      return this.classList.contains("approval-actions") ? availableWidth : 0;
    },
  });
  ctx.mock.method(HTMLElement.prototype, "getBoundingClientRect", function () {
    return this.parentElement?.classList.contains("approval-measure")
      ? new dom.window.DOMRect(0, 0, optionWidth, 36)
      : originalRectangle.call(this);
  });
  const decisions = [];
  const pending = {
    requestId: "adaptive-permission",
    tool: "GenerateImage",
    presentation: null,
    args: "",
    candidate: { ruleId: "image-rule", scope: "exact_arguments" },
    availableChoices: ["deny_once", "allow_once", "allow_session"],
  };
  const element = (args = "") =>
    localizedView(
      createElement(ApprovalPanel, {
        pending: { ...pending, args },
        task: {
          uiHistory: [],
          restorePermission: null,
          permissionReviewState: "idle",
        },
        busy: false,
        responsePhase: "idle",
        respond: (payload) => decisions.push(payload),
      }),
    );
  try {
    const view = render(element());
    const frame = view.container.querySelector(".approval-frame");
    assert.equal(frame.dataset.layout, "compact");
    assert.equal(frame.querySelector("pre"), null);
    const choices = () =>
      Array.from(
        frame.querySelectorAll("button.approval-choice"),
        (button) => button.dataset.choice,
      );
    assert.deepEqual(choices(), ["allow_once", "deny_once", "allow_session"]);
    assert.notEqual(
      document.activeElement,
      view.container.querySelector(".approval-primary"),
    );
    availableWidth = 360;
    await act(async () => resize());
    assert.equal(frame.dataset.layout, "vertical");
    assert.deepEqual(choices(), ["allow_session", "allow_once", "deny_once"]);
    availableWidth = 650;
    await act(async () => resize());
    assert.equal(frame.dataset.layout, "compact");
    view.rerender(element('{"prompt":"Starry sky"}'));
    assert.equal(frame.dataset.layout, "compact");
    assert.deepEqual(choices(), ["allow_once", "deny_once", "allow_session"]);
    assert.doesNotMatch(frame.textContent, /Starry sky/);
    assert.ok(frame.querySelector(".approval-session-scope"));
    optionWidth = 360;
    await act(async () => resize());
    assert.equal(
      frame.dataset.layout,
      "vertical",
      "long options must stack before labels can wrap",
    );
    optionWidth = 90;
    await act(async () => resize());
    assert.equal(frame.dataset.layout, "compact");
    assert.deepEqual(
      decisions,
      [],
      "layout changes must never submit permission",
    );
    assert.equal(
      within(frame).getAllByRole("button", { name: "Allow once" }).length,
      1,
      "hidden measurements must not expose duplicate accessible controls",
    );
  } finally {
    cleanup();
    globalThis.ResizeObserver = previousObserver;
    if (previousWidth)
      Object.defineProperty(
        HTMLElement.prototype,
        "clientWidth",
        previousWidth,
      );
    else delete HTMLElement.prototype.clientWidth;
  }
});

test("the same request can pass silently to a person and return to background review", () => {
  const waiting = run({
    id: "7",
    phase: "waiting_ui",
    activity: { kind: "waiting_user" },
    terminal: null,
  });
  const pending = {
    requestId: "request-review",
    runId: "7",
    order: "1",
    redacted: false,
    kind: "permission",
    toolNamespace: "builtin",
    tool: "Bash",
    toolBinding: "builtin:Bash",
    presentation: { kind: "command", command: "git status", description: "" },
    args: '{"command":"git status"}',
    policyGeneration: "1",
    canonicalArgumentsDigest: "digest-review",
    candidate: null,
    availableChoices: ["deny_once", "allow_once"],
    unattendedDeadlineUnixMs: null,
  };
  for (const [locale, allow, review] of [
    ["en-US", "Allow once", /Automatic review/i],
    ["zh-CN", "允许一次", /自动审核中/],
  ]) {
    const responses = [];
    const content = (state, revision) =>
      taskContentElement(
        task({
          currentRunId: waiting.id,
          currentRunPhase: "waiting_ui",
          runs: [waiting],
          pendingUi: pending,
          approvalMode: "auto_review",
          permissionReviewState: state,
          permissionReviewStartedAtUnixMs:
            state === "reviewing" ? "1765000000000" : null,
        }),
        revision,
        {
          renderPendingUi: (props) =>
            createElement(ApprovalPanel, { ...props, responsePhase: "idle" }),
          onRespond: (payload) => responses.push(payload),
        },
        locale,
      );
    const view = render(content("reviewing", "1"));
    const assertSilent = () => {
      assert.doesNotMatch(view.container.textContent, review);
      assert.ok(
        view.container.querySelector(".ai-exchange-intervention") === null,
      );
      // The turn goes on by itself, and does not ask for anyone.
      assert.equal(liveLine(), translate(locale, "run.activity.waiting_model"));
      assert.equal(screen.queryByRole("button", { name: allow }), null);
    };
    assertSilent();
    view.rerender(content("needs_user", "2"));
    assert.ok(screen.getByRole("button", { name: allow }));
    view.rerender(content("reviewing", "3"));
    assertSilent();
    assert.deepEqual(responses, []);
    view.rerender(content("needs_user", "4"));
    fireEvent.click(screen.getByRole("button", { name: allow }));
    assert.deepEqual(responses, [
      { kind: "permission", permission: "allow_once" },
    ]);
    cleanup();
  }
});

test("clicking the conversation viewport and pressing Enter confirms allow_once without pointer focus outline", async () => {
  const waiting = run({
    id: "10",
    phase: "waiting_ui",
    terminal: null,
    activity: { kind: "waiting_user" },
  });
  const pending = {
    requestId: "req-enter-allow",
    runId: waiting.id,
    order: "1",
    redacted: false,
    kind: "permission",
    toolNamespace: "builtin",
    tool: "Bash",
    toolBinding: "builtin:Bash",
    presentation: { kind: "command", command: "ls -la", description: null },
    args: '{"command":"ls -la"}',
    policyGeneration: "1",
    canonicalArgumentsDigest: "digest-enter",
    candidate: { ruleId: "rule-1", scope: "exact_arguments" },
    availableChoices: ["deny_once", "allow_once", "allow_session"],
    unattendedDeadlineUnixMs: null,
  };
  const responses = [];
  const renderView = (overrides = {}) =>
    taskContentElement(
      task({
        currentRunId: waiting.id,
        currentRunPhase: "waiting_ui",
        runs: [waiting],
        pendingUi: overrides.pendingUi ?? pending,
        approvalMode: "manual",
        permissionReviewState: overrides.permissionReviewState ?? "idle",
      }),
      overrides.revision ?? "1",
      {
        responseDisabled: overrides.responseDisabled ?? false,
        renderPendingUi: (props) =>
          createElement(ApprovalPanel, {
            ...props,
            responsePhase: overrides.responsePhase ?? "idle",
          }),
        onRespond: (payload) => responses.push(payload),
      },
      "en-US",
    );

  const view = render(renderView());
  const viewport = view.container.querySelector(".ai-conversation-viewport");
  assert.ok(viewport);

  // Pointer focus suppresses the viewport focus ring, while keyboard focus keeps it.
  viewport.focus();
  assert.equal(viewport.dataset.pointerFocus, undefined);
  // Clicking an already keyboard-focused viewport clears the keyboard ring.
  fireEvent.pointerDown(viewport);
  assert.equal(viewport.dataset.pointerFocus, "true");
  viewport.blur();
  assert.equal(viewport.dataset.pointerFocus, undefined);

  // A pointerDown that does not focus the viewport must not poison a later keyboard focus.
  fireEvent.pointerDown(viewport);
  await new Promise((resolve) => setTimeout(resolve, 0));
  viewport.focus();
  assert.equal(viewport.dataset.pointerFocus, undefined);
  viewport.blur();

  fireEvent.pointerDown(viewport);
  viewport.focus();
  assert.equal(viewport.dataset.pointerFocus, "true");

  // Pressing Enter on the pointer-focused viewport submits allow_once (never allow_session).
  fireEvent.keyDown(viewport, { key: "Enter" });
  assert.deepEqual(responses, [
    { kind: "permission", permission: "allow_once" },
  ]);

  // Clicking a non-interactive part of the approval card and pressing Enter also confirms allow_once.
  const card = document.getElementById(`ui-request-${pending.requestId}`);
  assert.ok(card);
  card.focus();
  fireEvent.keyDown(card, { key: "Enter" });
  assert.deepEqual(responses, [
    { kind: "permission", permission: "allow_once" },
    { kind: "permission", permission: "allow_once" },
  ]);

  // Modifiers, repeat, and IME events do not trigger approval.
  fireEvent.keyDown(viewport, { key: "Enter", shiftKey: true });
  fireEvent.keyDown(viewport, { key: "Enter", altKey: true });
  fireEvent.keyDown(viewport, { key: "Enter", ctrlKey: true });
  fireEvent.keyDown(viewport, { key: "Enter", metaKey: true });
  fireEvent.keyDown(viewport, { key: "Enter", repeat: true });
  fireEvent.keyDown(viewport, { key: "Enter", isComposing: true });
  fireEvent.keyDown(viewport, { key: "Enter", keyCode: 229 });
  assert.equal(responses.length, 2);

  // Interactive controls keep their own Enter behavior.
  const user = userEvent.setup({ document: dom.window.document });
  const deny = screen.getByRole("button", { name: "Deny" });
  deny.focus();
  await user.keyboard("{Enter}");
  assert.deepEqual(responses.at(-1), {
    kind: "permission",
    permission: "deny_once",
  });

  // In-flight responses, hidden reviewing cards, unmounted cards, and requests without allow_once do not submit.
  view.rerender(renderView({ revision: "2", responsePhase: "sending" }));
  fireEvent.keyDown(viewport, { key: "Enter" });
  assert.equal(responses.length, 3);

  view.rerender(
    renderView({ revision: "3", permissionReviewState: "reviewing" }),
  );
  fireEvent.keyDown(viewport, { key: "Enter" });
  assert.equal(responses.length, 3);

  view.rerender(
    renderView({
      revision: "4",
      pendingUi: { ...pending, availableChoices: ["deny_once"] },
    }),
  );
  fireEvent.keyDown(viewport, { key: "Enter" });
  assert.equal(responses.length, 3);

  view.rerender(
    taskContentElement(
      task({
        currentRunId: waiting.id,
        currentRunPhase: "waiting_ui",
        runs: [waiting],
        pendingUi: pending,
        approvalMode: "manual",
        permissionReviewState: "idle",
      }),
      "5",
      {
        renderPendingUi: () => null,
        onRespond: (payload) => responses.push(payload),
      },
      "en-US",
    ),
  );
  fireEvent.keyDown(viewport, { key: "Enter" });
  assert.equal(responses.length, 3);

  // Blurring clears the pointer-focus marker so subsequent Tab focus stays visible.
  viewport.blur();
  assert.equal(viewport.dataset.pointerFocus, undefined);
  cleanup();
});

test("permission intervention never exposes internal Run identity", () => {
  const markup = renderToStaticMarkup(
    createElement(
      I18nContext.Provider,
      {
        value: {
          locale: "en-US",
          setLocale() {},
          t: (id, values) => translate("en-US", id, values),
        },
      },
      createElement(ApprovalPanel, {
        pending: {
          requestId: "request-1",
          runId: "8472",
          order: "1",
          redacted: false,
          kind: "permission",
          toolNamespace: "builtin",
          tool: "Bash",
          toolBinding: "builtin:Bash",
          presentation: null,
          args: "npm test",
          policyGeneration: "1",
          canonicalArgumentsDigest: "digest-1",
          candidate: null,
          availableChoices: ["deny_once", "allow_once"],
          unattendedDeadlineUnixMs: null,
        },
        task: {
          uiHistory: [],
          restorePermission: null,
          permissionReviewState: "idle",
        },
        busy: false,
        responsePhase: "idle",
        respond() {},
      }),
    ),
  );
  assert.match(markup, /class="ai-intervention approval-panel"/);
  assert.match(markup, /data-kind="permission"/);
  assert.match(markup, /Allow this command to run/);
  assert.doesNotMatch(markup, /Your confirmation|detail-field-label|npm test/);
  assert.equal((markup.match(/approval-primary/g) ?? []).length, 1);
  assert.doesNotMatch(markup, /8472|work item/i);
});

test("permission intervention exposes Session scope before deciding and explains repeats", async () => {
  const responses = [];
  const user = userEvent.setup({ document: dom.window.document });
  const pending = {
    requestId: "request-2",
    runId: "8480",
    order: "2",
    redacted: false,
    kind: "permission",
    toolNamespace: "builtin",
    tool: "Bash",
    toolBinding: "builtin:Bash",
    presentation: null,
    args: "npm test",
    policyGeneration: "1",
    canonicalArgumentsDigest: "digest-1",
    candidate: { ruleId: "rule-1", scope: "exact_arguments" },
    availableChoices: ["deny_once", "allow_once", "allow_session"],
    unattendedDeadlineUnixMs: null,
  };
  const previous = {
    requestId: "request-1",
    runId: "8472",
    order: "1",
    kind: "permission",
    state: "allowed_once",
    agentRequestId: "agent-request-1",
    permission: {
      requestId: "request-1",
      matchedRuleId: "rule-1",
      toolNamespace: "builtin",
      toolName: "Bash",
      toolBinding: "builtin:Bash",
      canonicalArgumentsDigest: "digest-1",
      decision: "allow",
      source: "session_allow",
      policyGeneration: "1",
      usedSessionRule: true,
      callbackOutcome: "answered",
    },
    detail: "",
    itemCount: 1,
    detailTruncated: false,
    redacted: false,
  };

  render(
    createElement(
      I18nContext.Provider,
      {
        value: {
          locale: "en-US",
          setLocale() {},
          t: (id, values) => translate("en-US", id, values),
        },
      },
      createElement(ApprovalPanel, {
        pending,
        task: {
          uiHistory: [previous],
          restorePermission: null,
          permissionReviewState: "idle",
        },
        busy: false,
        responsePhase: "idle",
        respond: (payload) => responses.push(payload),
      }),
    ),
  );

  assert.ok(screen.getByRole("button", { name: "Deny" }));
  assert.ok(screen.getByRole("button", { name: "Allow once" }));
  assert.ok(screen.getByRole("button", { name: "Always allow" }));
  assert.ok(
    screen.getByText(translate("en-US", "approval.scope_command_session")),
  );
  assert.equal(screen.queryByRole("note"), null);
  await user.click(screen.getByRole("button", { name: "Request information" }));
  assert.match(
    screen.getByRole("note").textContent,
    /previous approval applied only to that request/,
  );
  const sessionAllow = screen.getByRole("button", {
    name: "Always allow",
    description: translate("en-US", "approval.scope_command_session"),
  });
  await user.click(sessionAllow);
  assert.deepEqual(responses, [
    { kind: "permission", permission: "allow_session" },
  ]);

  cleanup();
});

test("permission actions disable every decision while sending or awaiting Host confirmation", () => {
  for (const [busy, responsePhase, disabled] of [
    [true, "idle", true],
    [false, "sending", true],
    [false, "awaiting_snapshot", true],
    [false, "failed", false],
  ]) {
    const responses = [];
    const view = render(
      localizedView(
        createElement(ApprovalPanel, {
          pending: {
            requestId: "response-in-flight",
            tool: "GenerateImage",
            presentation: null,
            args: "{}",
            candidate: { ruleId: "image-rule", scope: "exact_arguments" },
            availableChoices: ["deny_once", "allow_once", "allow_session"],
          },
          task: {
            uiHistory: [],
            restorePermission: null,
            permissionReviewState: "idle",
          },
          busy,
          responsePhase,
          respond: (payload) => responses.push(payload),
        }),
      ),
    );
    const buttons = [
      ...view.container.querySelectorAll("button.approval-choice"),
    ];
    assert.equal(buttons.length, 3);
    for (const button of buttons) {
      assert.equal(button.disabled, disabled);
      fireEvent.click(button);
    }
    assert.equal(responses.length, disabled ? 0 : 3);
    cleanup();
  }
});

test("Escape dismissal and focus return preserve the real Task Panel opener", () => {
  assert.equal(shouldDismissSidePanelForEscape(true, "Escape", false), true);
  assert.equal(shouldDismissSidePanelForEscape(false, "Escape", false), false);
  assert.equal(shouldDismissSidePanelForEscape(true, "Escape", true), false);
  assert.equal(shouldDismissSidePanelForEscape(true, "Enter", false), false);

  const opener = { isConnected: true, focus() {} };
  const fallback = { isConnected: true, focus() {} };
  assert.equal(sidePanelFocusReturnTarget(opener, fallback), opener);
  assert.equal(
    sidePanelFocusReturnTarget({ ...opener, isConnected: false }, fallback),
    fallback,
  );
  assert.equal(
    sidePanelFocusReturnTarget(
      { ...opener, hasAttribute: (name) => name === "disabled" },
      fallback,
    ),
    fallback,
  );
});

test("Task Panel sessions preserve creation order and exact preview identity", () => {
  const value = task({
    runs: [
      run({
        fileChanges: {
          observation: "complete",
          changes: [{ id: "change-a" }],
        },
      }),
    ],
  });
  const first = fileTab("one/report.md");
  const second = fileTab("two/report.md");
  const review = createTaskPanelReviewTab("3", "9");
  let session = openTaskPanelTab(emptyTaskPanelSession, first, value, true);
  session = openTaskPanelTab(session, second, value, true);
  session = openTaskPanelTab(session, review, value, true);
  assert.deepEqual(
    session.tabs.map((tab) => tab.tabId),
    [first.tabId, second.tabId, review.tabId],
  );
  assert.equal(session.activeTabId, review.tabId);

  session = openTaskPanelTab(session, first, value, true);
  assert.deepEqual(
    session.tabs.map((tab) => tab.tabId),
    [first.tabId, second.tabId, review.tabId],
  );
  assert.equal(session.activeTabId, first.tabId);
  assert.notEqual(first.tabId, second.tabId);
});

test("Task Panel labels disambiguate duplicate file names without changing identity", () => {
  const tabs = [fileTab("alpha/report.md"), fileTab("beta/report.md")];
  const labels = taskPanelTabLabels(tabs);
  assert.equal(labels.get(tabs[0].tabId), "alpha/report.md");
  assert.equal(labels.get(tabs[1].tabId), "beta/report.md");
});

test("Task Panel tabs use manual keyboard activation and one tab stop", async () => {
  const tabs = ["a.txt", "b.txt", "c.txt"].map(fileTab);
  function Fixture() {
    const [activeTabId, setActiveTabId] = useState(tabs[0].tabId);
    return localizedView(
      createElement(
        "div",
        { className: "tabs-scroll-boundary" },
        createElement(
          TaskPanel,
          {
            title: "Side panel",
            fileTreeOpen: true,
            onToggleFileTree() {},
            tabs,
            activeTabId,
            onSelectTab: setActiveTabId,
            onCloseTab() {},
            onClose() {},
          },
          tabs.find((tab) => tab.tabId === activeTabId)?.title,
        ),
      ),
    );
  }
  const user = userEvent.setup();
  render(createElement(Fixture));
  const first = screen.getByRole("tab", { name: "a.txt" });
  const second = screen.getByRole("tab", { name: "b.txt" });
  const third = screen.getByRole("tab", { name: "c.txt" });
  const boundary = document.querySelector(".tabs-scroll-boundary");
  const tabList = screen.getByRole("tablist");
  tabList.scrollLeft = 0;
  tabList.getBoundingClientRect = () => new dom.window.DOMRect(0, 0, 100, 44);
  [first, second, third].forEach((tab, index) => {
    tab.parentElement.getBoundingClientRect = () =>
      new dom.window.DOMRect(index * 80 - tabList.scrollLeft, 0, 80, 44);
  });
  const originalScrollIntoView = HTMLElement.prototype.scrollIntoView;
  const originalFocus = HTMLElement.prototype.focus;
  let scrollIntoViewCalls = 0;
  const focusOptions = [];
  HTMLElement.prototype.scrollIntoView = () => scrollIntoViewCalls++;
  first.focus();
  boundary.scrollTop = 17;
  boundary.scrollLeft = 23;
  tabList.scrollLeft = 0;
  Object.defineProperty(HTMLElement.prototype, "focus", {
    configurable: true,
    writable: true,
    value(options) {
      const scrollLeft = tabList.scrollLeft;
      const boundaryScrollTop = boundary.scrollTop;
      const boundaryScrollLeft = boundary.scrollLeft;
      const result = originalFocus.call(this, options);
      tabList.scrollLeft = scrollLeft;
      boundary.scrollTop = boundaryScrollTop;
      boundary.scrollLeft = boundaryScrollLeft;
      if (this.classList.contains("task-panel-tab")) focusOptions.push(options);
      return result;
    },
  });

  try {
    await user.keyboard("{ArrowRight}");
    assert.equal(document.activeElement, second);
    assert.ok(tabList.scrollLeft > 0);
    assert.equal(first.getAttribute("aria-selected"), "true");
    assert.equal(second.getAttribute("aria-selected"), "false");
    assert.equal(screen.getByRole("tabpanel").textContent, "a.txt");

    await user.keyboard("{Enter}");
    assert.equal(second.getAttribute("aria-selected"), "true");
    assert.equal(screen.getByRole("tabpanel").textContent, "b.txt");
    assert.deepEqual(
      [first, second, third].map((tab) => tab.tabIndex),
      [-1, 0, -1],
    );

    await user.keyboard("{End}");
    assert.equal(document.activeElement, third);
    assert.equal(second.getAttribute("aria-selected"), "true");
    await user.keyboard("{Home}");
    assert.equal(document.activeElement, first);
  } finally {
    HTMLElement.prototype.scrollIntoView = originalScrollIntoView;
    Object.defineProperty(HTMLElement.prototype, "focus", {
      configurable: true,
      writable: true,
      value: originalFocus,
    });
  }
  assert.equal(scrollIntoViewCalls, 0);
  assert.equal(boundary.scrollTop, 17);
  assert.equal(boundary.scrollLeft, 23);
  assert.deepEqual(focusOptions, [
    { preventScroll: true },
    { preventScroll: true },
    { preventScroll: true },
  ]);
});

test("Task Panel sessions replace the singleton review in place", () => {
  const value = task({
    runs: [
      run({
        id: "9",
        fileChanges: {
          observation: "complete",
          changes: [{ id: "change-a" }],
        },
      }),
      run({
        id: "10",
        fileChanges: {
          observation: "complete",
          changes: [{ id: "change-b" }],
        },
      }),
    ],
  });
  const preview = fileTab("a.txt");
  let session = openTaskPanelTab(emptyTaskPanelSession, preview, value, true);
  session = openTaskPanelTab(
    session,
    createTaskPanelReviewTab("3", "9"),
    value,
    true,
  );
  const reviewId = session.activeTabId;
  session = openTaskPanelTab(
    session,
    createTaskPanelReviewTab("3", "10"),
    value,
    true,
  );
  assert.deepEqual(
    session.tabs.map((tab) => tab.tabId),
    [preview.tabId, reviewId],
  );
  assert.equal(session.tabs[1].runId, "10");
  assert.equal(session.activeTabId, reviewId);

  const invalid = openTaskPanelTab(
    session,
    createTaskPanelReviewTab("3", "missing"),
    value,
    true,
  );
  assert.deepEqual(invalid, session);

  // Every turn takes the same place, and no Run that goes takes it away.
  session = openTaskPanelTab(
    session,
    createTaskPanelReviewTab("3", null),
    value,
    true,
  );
  assert.equal(session.tabs.length, 2);
  assert.equal(session.tabs[1].tabId, reviewId);
  assert.equal(session.tabs[1].runId, null);
  const emptied = reconcileTaskPanelSession(
    session,
    { ...value, runs: [] },
    true,
  );
  assert.deepEqual(emptied.tabs, session.tabs);
  assert.deepEqual(
    reconcileTaskPanelSession(session, value, false).tabs.map(
      ({ kind }) => kind,
    ),
    ["workspace"],
  );
});

test("Task Panel sessions choose a stable neighbor and keep files whose Run goes", () => {
  const value = task({ runs: [run()] });
  let session = emptyTaskPanelSession;
  for (const path of ["a.txt", "b.txt", "c.txt"])
    session = openTaskPanelTab(session, fileTab(path), value, true);
  session = selectTaskPanelTab(session, session.tabs[1].tabId);
  session = closeTaskPanelTab(session, session.tabs[1].tabId);
  assert.equal(session.activeTabId, session.tabs[1].tabId);

  session = reconcileTaskPanelSession(session, { ...value, runs: [] }, true);
  assert.deepEqual(
    session.tabs.map((tab) => tab.path),
    ["a.txt", "c.txt"],
  );
  assert.equal(session.activeTabId, session.tabs[1].tabId);
  assert.deepEqual(
    reconcileTaskPanelSession(session, task({ id: "4" }), true),
    emptyTaskPanelSession,
  );
});

test("file preview resources load independently and reject closed or switched Task responses", async () => {
  const tabs = ["a.txt", "b.txt"].map(fileTab);
  const requests = [];
  const load = (target) =>
    new Promise((resolve, reject) =>
      requests.push({ target, resolve, reject }),
    );
  let previewTabs;
  function Harness({ activeTaskId }) {
    previewTabs = useFilePreviewTabs(
      activeTaskId,
      new Set(tabs.map((tab) => tab.tabId)),
      load,
    );
    return null;
  }
  const view = render(createElement(Harness, { activeTaskId: "3" }));
  await act(async () => {
    previewTabs.open(tabs[0]);
    previewTabs.open(tabs[1]);
  });
  assert.deepEqual(
    requests.map(({ target }) => target),
    ["a.txt", "b.txt"].map((path) => ({
      kind: "workspace",
      taskId: "3",
      workspaceId: "1",
      workspaceEpoch: "2",
      path,
    })),
  );
  await act(async () => {
    requests[1].resolve({
      state: "ready",
      content: "second",
      truncated: false,
      redacted: false,
    });
    requests[0].resolve({
      state: "ready",
      content: "first",
      truncated: false,
      redacted: false,
    });
    await Promise.resolve();
  });
  assert.equal(previewTabs.resources[tabs[0].tabId].preview.content, "first");
  assert.equal(previewTabs.resources[tabs[1].tabId].preview.content, "second");

  await act(async () => previewTabs.open(tabs[0]));
  assert.equal(requests.length, 3);
  assert.equal(previewTabs.resources[tabs[0].tabId].preview.content, "first");
  await act(async () => previewTabs.close(tabs[0].tabId));
  await act(async () => {
    requests[2].resolve({
      state: "ready",
      content: "stale",
      truncated: false,
      redacted: false,
    });
    await Promise.resolve();
  });
  assert.equal(previewTabs.resources[tabs[0].tabId], undefined);
  assert.equal(previewTabs.resources[tabs[1].tabId].preview.content, "second");

  view.rerender(createElement(Harness, { activeTaskId: "4" }));
  await waitFor(() => assert.deepEqual(previewTabs.resources, {}));
});

function workspaceTabs(paths) {
  const requests = [];
  const tabs = paths.map((path) => ({
    kind: "workspace",
    tabId: `workspace:${path}`,
    taskId: "3",
    workspaceId: "1",
    workspaceEpoch: "1",
    path,
    displayPath: path,
    title: path,
  }));
  const previews = {};
  function Harness({ activeTaskId }) {
    previews.current = useFilePreviewTabs(
      activeTaskId,
      new Set(tabs.map((tab) => tab.tabId)),
      (target, options) =>
        new Promise((resolve, reject) =>
          requests.push({ target, options, resolve, reject }),
        ),
    );
    return null;
  }
  const view = render(createElement(Harness, { activeTaskId: "3" }));
  return {
    requests,
    open: (index = 0) => act(async () => previews.current.open(tabs[index])),
    close: (index = 0) =>
      act(async () => previews.current.close(tabs[index].tabId)),
    showNext: (next) =>
      act(async () => previews.current.showNext(tabs[0].tabId, next)),
    switchTask: () =>
      act(async () =>
        view.rerender(createElement(Harness, { activeTaskId: "4" })),
      ),
    // Comparing a video's bytes takes more than one turn of the loop.
    answer: (index, preview) =>
      act(async () => {
        requests[index].resolve(preview);
        await new Promise((resolve) => setTimeout(resolve, 20));
      }),
    shown: (index = 0) => previews.current.resources[tabs[index].tabId],
  };
}

function fileRead(ctx, content, extra = {}) {
  return {
    state: "ready",
    content,
    truncated: false,
    redacted: false,
    release: ctx.mock.fn(),
    ...extra,
  };
}

test("opening a file again reads it again and keeps what its tab shows until the new read settles", async (ctx) => {
  const f = workspaceTabs(["weekly.md"]);
  const v2 = fileRead(ctx, "V2");
  await f.open();
  assert.equal(f.shown().kind, "loading");
  await f.answer(0, v2);
  assert.equal(f.shown().rereading, false);

  await f.open();
  assert.equal(f.requests.length, 2);
  assert.deepEqual(f.requests[1].target, f.requests[0].target);
  assert.equal(f.shown().preview, v2);
  assert.equal(f.shown().rereading, true);

  // A click during the read starts another: the first may predate the file.
  await f.open();
  assert.equal(f.requests.length, 3);
  assert.equal(f.requests[1].options.signal.aborted, true);
  assert.equal(f.shown().preview, v2);
  const late = fileRead(ctx, "late");
  const v3 = fileRead(ctx, "V3");
  await f.answer(2, v3);
  await f.answer(1, late);
  assert.equal(f.shown().preview, v3);
  assert.equal(f.shown().rereading, false);
  assert.equal(v2.release.mock.callCount(), 1);
  assert.equal(late.release.mock.callCount(), 1);
  assert.equal(v3.release.mock.callCount(), 0);

  // The same content leaves what is shown in place.
  await f.open();
  const same = fileRead(ctx, "V3");
  await f.answer(3, same);
  assert.equal(f.shown().preview, v3);
  assert.equal(f.shown().rereading, false);
  assert.equal(same.release.mock.callCount(), 1);

  // A read that fails says so instead of leaving the old content.
  await f.open();
  await f.answer(4, { ...fileRead(ctx, ""), state: "missing" });
  assert.equal(f.shown().kind, "failed");
  assert.equal(f.shown().preview.state, "missing");
  assert.equal(v3.release.mock.callCount(), 1);
  await f.open();
  assert.equal(f.shown().rereading, true);
  await act(async () => f.requests[5].reject(new Error("unreachable")));
  assert.equal(f.shown().preview.state, "error");
  assert.equal(f.shown().rereading, false);
});

test("closing a tab or switching Task during a second read releases both results", async (ctx) => {
  const f = workspaceTabs(["a.md", "b.md"]);
  const [a, b] = [fileRead(ctx, "a"), fileRead(ctx, "b")];
  await f.open(0);
  await f.open(1);
  await f.answer(0, a);
  await f.answer(1, b);
  await f.open(0);
  await f.open(1);
  await f.close(0);
  assert.equal(a.release.mock.callCount(), 1);
  const lateA = fileRead(ctx, "late a");
  await f.answer(2, lateA);
  assert.equal(f.shown(0), undefined);
  assert.equal(lateA.release.mock.callCount(), 1);

  await f.switchTask();
  assert.ok(b.release.mock.callCount() > 0);
  const lateB = fileRead(ctx, "late b");
  await f.answer(3, lateB);
  assert.equal(f.shown(1), undefined);
  assert.equal(lateB.release.mock.callCount(), 1);
});

test("a picture read again waits until it is decoded, and the one before it is then released", async (ctx) => {
  const picture = (bytes) =>
    fileRead(ctx, "", { image: previewImageFixture(bytes) });
  const f = workspaceTabs(["chart.png"]);
  const first = picture(generatedPng);
  await f.open();
  await f.answer(0, first);

  await f.open();
  const second = picture("c2Vjb25k");
  await f.answer(1, second);
  assert.equal(f.shown().preview, first);
  assert.equal(f.shown().next, second);
  assert.equal(f.shown().rereading, true);
  assert.equal(first.release.mock.callCount(), 0);

  // Opened again before that: the picture not yet shown is dropped.
  await f.open();
  assert.equal(second.release.mock.callCount(), 1);
  assert.equal(f.shown().next, undefined);
  const third = picture("dGhpcmQ=");
  await f.answer(2, third);
  await f.showNext(second);
  assert.equal(f.shown().preview, first);
  await f.showNext(third);
  assert.equal(f.shown().preview, third);
  assert.equal(f.shown().rereading, false);
  assert.equal(first.release.mock.callCount(), 1);

  // The same picture is not decoded again.
  await f.open();
  const same = picture("dGhpcmQ=");
  await f.answer(3, same);
  assert.equal(f.shown().preview, third);
  assert.equal(same.release.mock.callCount(), 1);
  // Unless the one shown was let go meanwhile.
  third.image.dispose();
  await f.open();
  const again = picture("dGhpcmQ=");
  await f.answer(4, again);
  assert.equal(f.shown().preview, again);
  assert.equal(third.release.mock.callCount(), 1);
  await f.open();
  await f.answer(5, picture("Zm91cnRo"));
  const pending = f.shown().next;
  await f.close();
  assert.equal(again.release.mock.callCount(), 1);
  assert.equal(pending.release.mock.callCount(), 1);
});

test("a video read again keeps its player when its content is the same and gives up its room when none is left", async (ctx) => {
  const video = (id, bytes) => {
    const preview = videoPreviewResult(ctx, id);
    preview.video.version = bytes;
    return preview;
  };
  const f = workspaceTabs(["clip.mp4"]);
  const first = video("first", "frames");
  await f.open();
  await f.answer(0, first);
  await f.open();
  const same = video("same", "frames");
  await f.answer(1, same);
  assert.equal(f.shown().preview, first);
  assert.equal(same.release.mock.callCount(), 1);

  // A player that failed let its video go: the next read gets a new one.
  first.video.dispose();
  await f.open();
  const retried = video("retried", "frames");
  await f.answer(2, retried);
  assert.equal(f.shown().preview, retried);
  assert.equal(first.release.mock.callCount(), 1);

  await f.open();
  const changed = video("changed", "FRAMES");
  await f.answer(3, changed);
  assert.equal(f.shown().preview, changed);
  assert.equal(retried.release.mock.callCount(), 1);

  await f.open();
  const full = { ...fileRead(ctx, ""), state: "error", reason: "capacity" };
  await f.answer(4, full);
  assert.equal(changed.release.mock.callCount(), 1);
  assert.equal(f.shown().kind, "loading");
  assert.equal(f.requests.length, 6);
  const last = video("last", "last");
  await f.answer(5, last);
  assert.equal(f.shown().preview, last);
  // Without anything to give up, a full pool is the answer.
  await f.close();
  await f.open();
  await f.answer(6, full);
  assert.equal(f.shown().kind, "failed");
  assert.equal(f.requests.length, 7);
});

test("content targets clear on Task switch and never own layout visibility", () => {
  let session;
  function Harness({ value }) {
    session = useTaskPanelTarget(value, true);
    return createElement(
      "button",
      { onClick: () => session.clearTarget() },
      session.target.kind,
    );
  }
  const value = task({ runs: [run()] });
  const view = render(createElement(Harness, { value }));
  assert.equal(session.target.kind, "empty");
  assert.equal("open" in session, false);
  fireEvent.click(screen.getByRole("button"));
  view.rerender(
    createElement(Harness, {
      value: { ...value, pendingUi: { runId: "9", requestId: "p" } },
    }),
  );
  assert.equal(session.target.kind, "empty");
  assert.equal("open" in session, false);
  // Drive the same hook used by App, including its render-time identity gate.
  const workspace = {
    id: "1",
    epoch: "2",
    authorization: "available",
    redacted: false,
  };
  function Opener({ value, target }) {
    const current = useTaskPanelTarget(value, true, undefined, workspace);
    session = current;
    return createElement(
      "button",
      { onClick: () => current.selectTarget(target) },
      current.target.kind,
    );
  }
  view.rerender(
    createElement(Opener, {
      value,
      target: {
        kind: "workspace",
        taskId: "3",
        workspaceId: "1",
        workspaceEpoch: "2",
        path: "a.txt",
      },
    }),
  );
  fireEvent.click(screen.getByRole("button"));
  assert.equal(session.target.kind, "workspace");
  view.rerender(
    createElement(Opener, {
      value: {
        ...value,
        currentRunId: "10",
        pendingUi: { requestId: "p2", runId: "10" },
      },
      target: emptyTaskPanelTarget,
    }),
  );
  assert.equal(session.target.kind, "workspace");
  view.rerender(
    createElement(Opener, {
      value: task({ id: "4" }),
      target: emptyTaskPanelTarget,
    }),
  );
  assert.equal(session.target.kind, "empty");
  assert.equal("open" in session, false);
  view.rerender(createElement(Opener, { value, target: emptyTaskPanelTarget }));
  assert.equal(session.target.kind, "empty");
  assert.equal("open" in session, false);
});

test("inline Tool detail follows live props without unsafe markup", () => {
  const value = technicalTool({
    input: "<script>input</script>",
    progress: "progress one",
    content: "result one",
    redacted: true,
    contentTruncated: true,
  });
  const view = render(
    localizedView(
      createElement(ToolDetailView, { tool: value, name: value.name }),
    ),
  );
  assert.equal(document.querySelector("script"), null);
  assert.ok(screen.getByText("<script>input</script>"));
  assert.match(document.body.textContent, /shortened|hidden/);
  view.rerender(
    localizedView(
      createElement(ToolDetailView, {
        tool: {
          ...value,
          progress: "progress two",
          content: "result two",
          state: "running",
        },
        name: value.name,
      }),
    ),
  );
  assert.equal(screen.queryByText("progress one"), null);
  assert.equal(screen.queryByText("progress two"), null);
  assert.equal(screen.queryByText("result one"), null);
  assert.ok(screen.getByText("result two"));
  view.unmount();
  assert.equal(screen.queryByText("result one"), null);
});

test("Run statistics remain data, not conversation content or empty disclosures", () => {
  const zero = { input: "0", output: "0", cacheRead: "0", cacheCreation: "0" };
  const value = task({
    runs: [
      run({ id: "6", usage: zero }),
      run({
        id: "7",
        phase: "running",
        terminal: null,
        usage: { ...zero, input: "1234567" },
      }),
      run({ id: "8", usage: { ...zero, cacheRead: "7654321" } }),
      run({
        id: "9",
        usage: { ...zero, output: "3456789", cacheCreation: "9876543" },
      }),
    ],
  });
  const original = structuredClone(value);
  render(taskContentElement(value));
  assert.equal(document.querySelector(".run-usage"), null);
  assert.doesNotMatch(
    document.body.textContent,
    /Usage|Cache read|Cache creation|1234567|7654321|3456789|9876543/,
  );
  assert.match(document.body.textContent, /Release is ready/);
  assert.deepEqual(value, original);
});

test("task information uses a keyboard-accessible icon and retains creation MCP and readonly permission", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  for (const [mcpAuthority, expected] of [
    [{ kind: "unavailable", selection: null }, "Unavailable"],
    [{ kind: "ready", selection: "none" }, "Ready · no tools selected"],
    [{ kind: "ready", selection: "selected" }, "Tools selected"],
  ]) {
    render(
      localizedView(
        createElement(TaskInformation, {
          task: task({ mcpAuthority, permissionProfile: "approval_required" }),
          models: taskInformationModels,
          permissionProfilesEnabled: true,
        }),
      ),
    );
    const trigger = screen.getByRole("button", { name: "Task information" });
    assert.equal(trigger.textContent, "");
    assert.ok(trigger.querySelector("svg"));
    assert.ok(trigger.classList.contains("icon-button"));
    assert.equal(trigger.title, "Task information");
    assert.equal(screen.queryByText(expected), null);
    trigger.focus();
    await user.keyboard("{Enter}");
    assert.ok(screen.getByText(expected));
    assert.equal(screen.queryByRole("combobox"), null);
    assert.match(
      document.body.textContent,
      /this task's current mode.*Change it in the composer/,
    );
    assert.match(document.body.textContent, /not current connection status/);
    await user.keyboard("{Escape}");
    assert.equal(screen.queryByText(expected), null);
    assert.equal(document.activeElement, trigger);
    cleanup();
  }
});

test("task information separates the selected Provider from the actual active or latest Run model and protocol", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  for (const [activeOperation, label, expected, protocolLabel, protocol] of [
    [
      { kind: "run", id: "7" },
      "Current run model",
      "minimax-m3",
      "Current run protocol",
      "OpenAI Chat Completions",
    ],
    [
      null,
      "Last run model",
      "glm-5.3-flash",
      "Last run protocol",
      "Anthropic Messages",
    ],
  ]) {
    render(
      localizedView(
        createElement(TaskInformation, {
          task: task({
            activeOperation,
            modelIntent: {
              modelRef: { sourceId: "other", modelId: "selected-model" },
            },
            runs: [
              {
                id: "7",
                execution: {
                  model: "minimax-m3",
                  protocol: "openai_chat_completions",
                },
              },
              {
                id: "8",
                execution: {
                  model: "glm-5.3-flash",
                  protocol: "anthropic_messages",
                },
              },
            ],
          }),
          models: {
            ...taskInformationModels,
            customProviders: [{ id: "other", displayName: "Other Provider" }],
          },
          permissionProfilesEnabled: false,
        }),
      ),
    );
    await user.click(screen.getByRole("button", { name: "Task information" }));
    assert.equal(
      screen.getByText(label).parentElement.querySelector("dd").textContent,
      expected,
    );
    assert.equal(screen.queryByText("selected-model"), null);
    assert.equal(
      screen.getByText("Selected provider").parentElement.querySelector("dd")
        .textContent,
      "Other Provider",
    );
    assert.equal(
      screen.getByText(protocolLabel).parentElement.querySelector("dd")
        .textContent,
      protocol,
    );
    cleanup();
  }
});

test("task information shows the instructions the current or latest Run carried, and nothing it cannot know", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const use = (state, truncated = false, reason = null) => ({
    state,
    truncated,
    reason,
  });
  const runs = [
    {
      id: "7",
      execution: { model: "minimax-m3", protocol: "openai_chat_completions" },
      instructions: {
        global: use("applied", true),
        project: {
          path: "/work/repo/AGENTS.md",
          ...use("unreadable", false, "not_utf8"),
        },
      },
    },
    {
      id: "8",
      execution: { model: "glm-5.3-flash", protocol: "anthropic_messages" },
      instructions: { global: use("update_failed"), project: null },
    },
  ];
  const fact = (label) =>
    screen.getByText(label).parentElement.querySelector("dd").textContent;
  const open = async (activeOperation, taskRuns, locale = "en-US") => {
    render(
      localizedView(
        createElement(TaskInformation, {
          task: task({ activeOperation, runs: taskRuns }),
          models: taskInformationModels,
          permissionProfilesEnabled: false,
        }),
        locale,
      ),
    );
    await user.click(
      screen.getByRole("button", {
        name: locale === "en-US" ? "Task information" : "任务信息",
      }),
    );
  };

  // The current Run: truncation and a project file that could not be read.
  await open({ kind: "run", id: "7" }, runs);
  assert.equal(
    fact("Current run global instructions"),
    "Used (truncated to 32 KiB)",
  );
  assert.equal(
    fact("Current run project instructions"),
    "/work/repo/AGENTS.mdCould not be read: not UTF-8 text",
  );
  assert.equal(
    screen.getByText("/work/repo/AGENTS.md").getAttribute("title"),
    "/work/repo/AGENTS.md",
  );
  cleanup();

  // The latest Run, in a working directory that admits no project file.
  await open(null, runs);
  assert.equal(
    fact("Last run global instructions"),
    "Not updated for this run; it kept the version added earlier",
  );
  assert.equal(screen.queryByText("Last run project instructions"), null);
  cleanup();

  // History from before this Host process says nothing about instructions.
  await open(null, [{ ...runs[1], instructions: null }]);
  assert.equal(screen.queryByText("Last run global instructions"), null);
  cleanup();

  // A path the agent cannot be given costs only its own file.
  await open(null, [
    {
      ...runs[1],
      instructions: {
        global: use("unreadable", false, "invalid_path"),
        project: { path: "/work/repo/AGENTS.md", ...use("applied") },
      },
    },
  ]);
  assert.equal(
    fact("Last run global instructions"),
    "Could not be read: path has a control character or is too long",
  );
  assert.equal(
    fact("Last run project instructions"),
    "/work/repo/AGENTS.mdUsed",
  );
  cleanup();

  // A Session that could not be updated, and never carried this file.
  await open(null, [
    {
      ...runs[1],
      instructions: { global: use("not_installed", true), project: null },
    },
  ]);
  assert.equal(
    fact("Last run global instructions"),
    "Not added: this run could not be updated, so it has none of this file",
  );
  cleanup();

  await open({ kind: "run", id: "7" }, runs, "zh-CN");
  assert.equal(fact("当前轮全局指令"), "已使用（截断到 32 KiB）");
  assert.equal(
    fact("当前轮项目指令"),
    "/work/repo/AGENTS.md读取失败：不是 UTF-8 文本",
  );
});

test("task information preserves a removed Provider ID and never guesses the source of legacy history", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  for (const [sourceId, expected] of [
    ["removed-provider", "removed-provider"],
    [null, "Unknown provider"],
  ]) {
    render(
      localizedView(
        createElement(TaskInformation, {
          task: task({
            modelIntent: sourceId
              ? { modelRef: { sourceId, modelId: "model" } }
              : null,
          }),
          models: taskInformationModels,
          permissionProfilesEnabled: false,
        }),
      ),
    );
    await user.click(screen.getByRole("button", { name: "Task information" }));
    assert.equal(
      screen.getByText("Selected provider").parentElement.querySelector("dd")
        .textContent,
      expected,
    );
    assert.equal(screen.queryByText("Last run model"), null);
    assert.equal(screen.queryByText("Last run protocol"), null);
    cleanup();
  }
});

test("task information keeps the full-access boundary visible without a mutation control", async () => {
  const user = userEvent.setup({ document: dom.window.document });

  render(
    localizedView(
      createElement(TaskInformation, {
        task: task({ permissionProfile: "full_access" }),
        models: taskInformationModels,
        permissionProfilesEnabled: true,
      }),
    ),
  );
  await user.click(screen.getByRole("button", { name: "Task information" }));
  assert.ok(screen.getByText("Full access"));
  assert.match(
    document.body.textContent,
    /Routine approval is skipped.*AgentCore and system protections still apply/,
  );
  assert.equal(screen.queryByRole("combobox"), null);
  assert.ok(
    document.querySelector(
      '.task-permission-fact > span[data-profile="full_access"] svg',
    ),
  );
});

test("empty detail pane keeps the file tree control without unrelated header actions", async () => {
  const view = render(
    localizedView(
      createElement(
        TaskPanel,
        {
          title: "Review",
          fileTreeOpen: true,
          onToggleFileTree() {},
          tabs: [],
          activeTabId: null,
          onSelectTab() {},
          onCloseTab() {},
          onClose() {},
        },
        createElement("p", null, "diff body"),
      ),
    ),
  );
  assert.equal(screen.queryByRole("tablist"), null);
  assert.equal(screen.queryByText("Overview"), null);
  assert.equal(screen.queryByText("Back to changes"), null);
  view.rerender(
    localizedView(
      createElement(
        TaskPanel,
        {
          title: "Tool details",
          fileTreeOpen: true,
          onToggleFileTree() {},
          tabs: [],
          activeTabId: null,
          onSelectTab() {},
          onCloseTab() {},
          onClose() {},
        },
        createElement("p", null, "tool body"),
      ),
    ),
  );
  assert.equal(screen.queryByText("diff body"), null);
  assert.equal(screen.queryByRole("button", { name: "Back to changes" }), null);
  assert.ok(document.querySelector(".task-panel-header"));
  assert.ok(screen.getByRole("button", { name: "Hide file tree" }));
  assert.ok(screen.getByRole("complementary", { name: "Workspace files" }));
  assert.ok(
    screen.queryByRole("button", { name: "Needs your attention" }) === null,
  );
  assert.equal(screen.queryByRole("button", { name: "Hide side panel" }), null);
  assert.ok(screen.getByRole("heading", { name: "Tool details" }));
});

test("workspace directory loads lazily and ignores late responses after Task switches", async () => {
  let tree;
  const requests = [];
  function Fixture({ scope, taskId = scope, visible = true }) {
    tree = useWorkspaceFileTree(
      scope,
      taskId,
      "1",
      "1",
      visible,
      (...args) => new Promise((resolve) => requests.push({ args, resolve })),
    );
    return localizedView(
      createElement(WorkspaceFileTree, {
        tree,
        available: true,
        selectedPath: null,
        onOpen() {},
      }),
    );
  }
  const view = render(createElement(Fixture, { scope: "draft", taskId: null }));
  assert.equal(requests.length, 0);
  view.rerender(createElement(Fixture, { scope: "first", visible: false }));
  assert.equal(requests.length, 0);
  view.rerender(createElement(Fixture, { scope: "first" }));
  await waitFor(() => assert.equal(requests.length, 1));
  assert.deepEqual(requests[0].args.slice(0, 4), ["first", "1", "1", ""]);
  view.rerender(createElement(Fixture, { scope: "second" }));
  await waitFor(() => assert.equal(requests.length, 2));
  assert.equal(requests[0].args[4].signal.aborted, true);
  await act(async () =>
    requests[0].resolve({
      state: "ready",
      entries: [{ name: "stale.txt", kind: "file" }],
      truncated: false,
      redacted: false,
    }),
  );
  assert.equal(screen.queryByRole("treeitem", { name: "stale.txt" }), null);
  await act(async () =>
    requests[1].resolve({
      state: "ready",
      entries: [
        { name: "docs", kind: "directory" },
        { name: "readme.md", kind: "file" },
      ],
      truncated: false,
      redacted: false,
    }),
  );
  const docs = screen.getByRole("treeitem", { name: "docs" });
  assert.ok(docs.querySelector(".lucide-folder"));
  assert.equal(
    screen
      .getByRole("treeitem", { name: "readme.md" })
      .querySelector(".file-type-icon").dataset.fileType,
    "document",
  );
  docs.focus();
  await userEvent.setup().keyboard("{ArrowRight}");
  assert.ok(docs.querySelector(".lucide-folder-open"));
  await waitFor(() => assert.equal(requests.length, 3));
  assert.equal(requests[2].args[3], "docs");
  await act(async () =>
    requests[2].resolve({
      state: "ready",
      entries: [{ name: "child.md", kind: "file" }],
      truncated: false,
      redacted: false,
    }),
  );
  await userEvent.setup().keyboard("{ArrowRight}");
  assert.equal(
    document.activeElement,
    screen.getByRole("treeitem", { name: "child.md" }),
  );
});

test("workspace preview tabs need no Run and retain exact workspace identity", () => {
  const value = task({ workspaceId: "1", runs: [] });
  const tab = fileTab("docs/file.md");
  const session = openTaskPanelTab(emptyTaskPanelSession, tab, value, false);
  assert.equal(session.tabs.length, 1);
  assert.equal(openTaskPanelTab(session, tab, value, false).tabs.length, 1);
  assert.equal(
    reconcileTaskPanelSession(
      session,
      { ...value, workspaceId: "other" },
      false,
    ).tabs.length,
    0,
  );
});

test("file tree keyboard toggle preserves the active preview DOM and tab selection", async () => {
  const tab = fileTab("a.txt");
  function Fixture() {
    const [fileTreeOpen, setFileTreeOpen] = useState(true);
    return localizedView(
      createElement(
        TaskPanel,
        {
          title: "Side panel",
          tabs: [tab],
          activeTabId: tab.tabId,
          fileTreeOpen,
          onToggleFileTree: () => setFileTreeOpen((open) => !open),
          onSelectTab() {},
          onCloseTab() {},
          onClose() {},
        },
        createElement("textarea", {
          "aria-label": "Preview selection",
          defaultValue: "Read me",
        }),
      ),
    );
  }
  const user = userEvent.setup();
  render(createElement(Fixture));
  const preview = screen.getByRole("textbox", { name: "Preview selection" });
  preview.setSelectionRange(2, 5);
  const toggle = screen.getByRole("button", { name: "Hide file tree" });
  toggle.focus();
  await user.keyboard("{Enter}");
  assert.equal(toggle.getAttribute("aria-expanded"), "false");
  assert.equal(screen.queryByRole("complementary"), null);
  assert.equal(screen.getByRole("textbox"), preview);
  assert.equal(preview.selectionStart, 2);
  assert.equal(preview.selectionEnd, 5);
  assert.equal(screen.getByRole("tab").getAttribute("aria-selected"), "true");
  assert.equal(document.activeElement, toggle);
  assert.equal(
    screen.queryByRole("separator", { name: "Resize file tree" }),
    null,
  );
  assert.equal(
    document.querySelector(".task-panel-file-tree-slot").hasAttribute("inert"),
    true,
  );
  await user.keyboard(" ");
  assert.equal(toggle.getAttribute("aria-expanded"), "true");
  assert.ok(screen.getByRole("complementary", { name: "Workspace files" }));
  assert.equal(screen.getByRole("textbox"), preview);
});

test("file tree resizes by pointer and keyboard, clamps to its panel and restores its chosen width", (ctx) => {
  let width = 600;
  const original = HTMLElement.prototype.getBoundingClientRect;
  ctx.mock.method(HTMLElement.prototype, "getBoundingClientRect", function () {
    return this.classList.contains("task-panel-body")
      ? { ...original.call(this), width }
      : original.call(this);
  });
  function Fixture() {
    const [fileTreeOpen, setFileTreeOpen] = useState(true);
    return localizedView(
      createElement(TaskPanel, {
        title: "Side panel",
        tabs: [],
        activeTabId: null,
        fileTreeOpen,
        onToggleFileTree: () => setFileTreeOpen((open) => !open),
        children: createElement("p", null, "Preview"),
        onSelectTab() {},
        onCloseTab() {},
        onClose() {},
      }),
    );
  }
  render(createElement(Fixture));
  const separator = () =>
    screen.getByRole("separator", { name: "Resize file tree" });
  const value = () => Number(separator().getAttribute("aria-valuenow"));
  const handle = separator();
  handle.setPointerCapture = () => {};
  handle.hasPointerCapture = () => false;
  assert.equal(value(), 200);
  fireEvent.pointerDown(handle, { clientX: 400 });
  fireEvent.pointerMove(handle, { clientX: 340 });
  assert.equal(value(), 260);
  fireEvent.pointerUp(handle);
  assert.equal(
    document.querySelector(".task-panel-body").dataset.resizingTree,
    "false",
  );
  fireEvent.keyDown(handle, { key: "ArrowLeft" });
  assert.equal(value(), 276);
  fireEvent.keyDown(handle, { key: "End" });
  assert.equal(value(), 360);
  fireEvent.keyDown(handle, { key: "ArrowLeft" });
  assert.equal(value(), 360);
  width = 300;
  fireEvent(window, new window.Event("resize"));
  assert.equal(value(), 180);
  assert.equal(
    document
      .querySelector(".task-panel-body")
      .style.getPropertyValue("--file-tree-width"),
    "180px",
  );
  width = 600;
  fireEvent(window, new window.Event("resize"));
  assert.equal(value(), 360);
  fireEvent.keyDown(handle, { key: "Home" });
  assert.equal(value(), 132);
  fireEvent.keyDown(handle, { key: "ArrowRight" });
  assert.equal(value(), 132);
  fireEvent.click(screen.getByRole("button", { name: "Hide file tree" }));
  assert.equal(screen.queryByRole("separator"), null);
  fireEvent.click(screen.getByRole("button", { name: "Show file tree" }));
  assert.equal(value(), 132);
});

function recentTaskButton(name) {
  const button = screen
    .getAllByRole("button", { name })
    .find((candidate) =>
      candidate.matches(
        ".task-list > [id] > .task-sidebar-group-content > .task-list-entry > .task-list-item",
      ),
    );
  assert.ok(button, "Task must have an entrance in Recent");
  return button;
}

async function findRecentTaskButton(name) {
  return waitFor(() => recentTaskButton(name));
}

async function selectRecentTask(pattern) {
  const button = await findRecentTaskButton(pattern);
  await act(async () => fireEvent.click(button));
}

/** Ends the App fixture's turn: what it changed, and the way to every
 * output, read only then. */
const endedTurn = {
  phase: "completed",
  activity: null,
  terminal: terminal(),
};
async function renderAppFixture(
  ctx,
  width = 1440,
  runOverrides = {},
  clientOverrides = {},
) {
  Object.defineProperty(window, "innerWidth", {
    configurable: true,
    value: width,
    writable: true,
  });
  window.matchMedia = (query) => ({
    matches: query.includes("819") && window.innerWidth < 820,
    media: query,
    addEventListener() {},
    removeEventListener() {},
  });
  const { default: App } = await vite.ssrLoadModule("/src/app/App.tsx");
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  let snapshot = JSON.parse(
    await readFile(
      "frontend/src/contracts/__fixtures__/app-snapshot.fixture",
      "utf8",
    ),
  );
  const first = snapshot.tasks[0];
  first.title = "First task";
  first.runs[0].output.commentary = ["Working with `a.txt` and `b.txt`."];
  first.runs[0].tools = [
    technicalTool({
      fileRefs: [
        { id: "ref-a", displayPath: "a.txt" },
        { id: "ref-b", displayPath: "b.txt" },
      ],
    }),
  ];
  first.runs[0].fileChanges = {
    observation: "complete",
    changes: [
      {
        id: "change-b",
        order: "2",
        kind: "modified",
        status: "applied",
        displayPath: "b.txt",
        fromDisplayPath: null,
        beforeBytes: "1",
        afterBytes: "2",
        diffAvailable: true,
        diffComplete: true,
        redacted: false,
      },
      {
        id: "change-a",
        order: "1",
        kind: "modified",
        status: "applied",
        displayPath: "a.txt",
        fromDisplayPath: null,
        beforeBytes: "1",
        afterBytes: "2",
        diffAvailable: true,
        diffComplete: true,
        redacted: false,
      },
    ],
  };
  Object.assign(first.runs[0], runOverrides);
  snapshot.capabilities.typedFileChanges = true;
  snapshot.tasks.push({
    ...structuredClone(first),
    id: "4",
    title: "Second task",
  });
  let onRevision;
  let snapshotFailure = false;
  const previews = [],
    diffs = [];
  for (const [name, fn] of Object.entries({
    available: () => true,
    onShortcut: () => () => {},
    onHostSignal: () => () => {},
    onTaskOpen: () => () => {},
    onAppRevision: (callback) => {
      onRevision = callback;
      return () => {};
    },
    connect: async () => "1",
    disconnect: async () => {},
    ping: async () => {},
    fetchSnapshot: async (scope) => {
      if (snapshotFailure) throw new Error("fixture synchronization failure");
      return productStateFixture(snapshot, scope);
    },
    "files.preview": (target, options) =>
      new Promise((resolve, reject) =>
        previews.push({ target, options, resolve, reject }),
      ),
    // A file's picture in place asks for the Host's reduced image; it is
    // answered here like a preview, so a test resolves either the same way.
    "media.thumbnail": (target, options) =>
      fileKinds.has(target.kind)
        ? new Promise((resolve, reject) =>
            previews.push({
              target,
              options,
              resolve: (value) => resolve(reducedFrom(value)),
              reject,
            }),
          )
        : Promise.resolve({ state: "missing" }),
    "files.diff": (...ids) =>
      new Promise((resolve, reject) => diffs.push({ ids, resolve, reject })),
    "tasks.process": (taskId, runId, afterOrder) =>
      runToolsLoaderFor(
        snapshot.tasks.find((task) => task.id === taskId)?.runs ?? [],
        snapshot.securityEpoch ?? "1",
      )(taskId, runId, afterOrder),
    ...clientOverrides,
  }))
    if (name.startsWith("skills."))
      ctx.mock.method(
        SkillRequests.prototype,
        name.slice("skills.".length),
        fn,
      );
    else if (name.startsWith("workspaces."))
      ctx.mock.method(
        WorkspaceRequests.prototype,
        name.slice("workspaces.".length),
        fn,
      );
    else if (name.startsWith("files."))
      ctx.mock.method(FileRequests.prototype, name.slice("files.".length), fn);
    else if (name.startsWith("media."))
      ctx.mock.method(MediaRequests.prototype, name.slice("media.".length), fn);
    else if (name.startsWith("tasks."))
      ctx.mock.method(TaskRequests.prototype, name.slice("tasks.".length), fn);
    else ctx.mock.method(BridgeClient.prototype, name, fn);
  render(localizedView(createElement(App)));
  return {
    snapshot,
    previews,
    diffs,
    publish: () => onRevision(snapshot.revision, snapshot.securityEpoch ?? "1"),
    setSnapshotFailure: (value) => {
      snapshotFailure = value;
    },
  };
}

test("Projects collapse independently, preserve the active task and restore the preference", async (ctx) => {
  await renderAppFixture(ctx, 1440);
  await selectRecentTask(/First task/);
  const user = userEvent.setup({ document });
  const collapse = screen.getByRole("button", {
    name: "Collapse projects",
    exact: true,
  });
  const list = document.getElementById(collapse.getAttribute("aria-controls"));
  assert.ok(list && list.querySelectorAll(".task-project").length > 0);
  collapse.focus();
  await user.keyboard("{Enter}");
  assert.equal(list.getAttribute("aria-hidden"), "true");
  assert.equal(collapse.getAttribute("aria-expanded"), "false");
  assert.ok(screen.getByRole("button", { name: "Add project", exact: true }));
  assert.ok(recentTaskButton(/First task/));
  assert.match(
    document.querySelector(".titlebar-task").textContent,
    /First task/,
  );
  assert.equal(
    window.localStorage.getItem("metawork.panel.workspaces.projectsCollapsed"),
    "true",
  );
  fireEvent.click(screen.getByRole("button", { name: "Plugins", exact: true }));
  fireEvent.click(
    screen.getByRole("button", { name: "Workbench", exact: true }),
  );
  const expand = screen.getByRole("button", {
    name: "Expand projects",
    exact: true,
  });
  const restoredList = document.getElementById(
    expand.getAttribute("aria-controls"),
  );
  assert.equal(restoredList.getAttribute("aria-hidden"), "true");
  expand.focus();
  await user.keyboard(" ");
  assert.equal(restoredList.getAttribute("aria-hidden"), "false");
  assert.equal(
    window.localStorage.getItem("metawork.panel.workspaces.projectsCollapsed"),
    "false",
  );
});

test("Recent conversations collapse without closing the task and retain the choice across tool pages", async (ctx) => {
  await renderAppFixture(ctx, 1440);
  await selectRecentTask(/First task/);
  const user = userEvent.setup({ document });
  const collapse = screen.getByRole("button", {
    name: "Collapse recent conversations",
  });
  const list = document.getElementById(collapse.getAttribute("aria-controls"));
  assert.ok(list && list.querySelectorAll(".task-list-entry").length > 0);
  collapse.focus();
  await user.keyboard("{Enter}");
  assert.equal(list.getAttribute("aria-hidden"), "true");
  assert.equal(collapse.getAttribute("aria-expanded"), "false");
  assert.match(
    document.querySelector(".titlebar-task").textContent,
    /First task/,
  );
  assert.equal(
    window.localStorage.getItem("metawork.panel.workspaces.recentCollapsed"),
    "true",
  );
  fireEvent.click(screen.getByRole("button", { name: "Plugins", exact: true }));
  fireEvent.click(
    screen.getByRole("button", { name: "Workbench", exact: true }),
  );
  const expand = screen.getByRole("button", {
    name: "Expand recent conversations",
  });
  assert.equal(expand.getAttribute("aria-expanded"), "false");
  expand.focus();
  await user.keyboard(" ");
  assert.ok(recentTaskButton(/First task/));
  assert.equal(
    window.localStorage.getItem("metawork.panel.workspaces.recentCollapsed"),
    "false",
  );
});

test("App Workspace selection failure stays by its draft with source diagnostics and no global duplicate", async (ctx) => {
  await renderAppFixture(
    ctx,
    1440,
    {},
    {
      "workspaces.choose": async () => {
        throw new Error("safe-picker-diagnostic <plain text>");
      },
    },
  );
  await act(async () =>
    fireEvent.click(screen.getByRole("button", { name: "New task" })),
  );
  const user = userEvent.setup({ document: dom.window.document });
  const workspace = await screen.findByRole("combobox", {
    name: "Choose working directory",
  });
  await waitFor(() => assert.equal(workspace.disabled, false));
  await user.click(workspace);
  await user.click(
    await screen.findByRole("option", { name: "Open local folder" }),
  );
  const notice = await screen.findByText(
    "The workspace could not be opened. Choose it again.",
    { selector: ".composer-workspace-notice > p" },
  );
  assert.ok(
    document.querySelector(
      ".window-titlebar :is(details, [role=alert], [role=status])",
    ) === null,
  );
  const disclosure = notice.parentElement.querySelector("details");
  assert.ok(disclosure);
  assert.equal(disclosure.open, false);
  const summary = disclosure.querySelector("summary");
  assert.equal(summary.textContent, "Technical details");
  await user.click(summary);
  assert.equal(disclosure.open, true);
  const diagnostic = disclosure.querySelector("pre");
  assert.equal(diagnostic.textContent, "safe-picker-diagnostic <plain text>");
  assert.equal(diagnostic.childElementCount, 0);
  await selectRecentTask(/First task/);
  assert.equal(notice.isConnected, false);
});

test("App compact errors stay local and their diagnostics survive dismissing the explanation", async (ctx) => {
  const f = await renderAppFixture(
    ctx,
    1440,
    {},
    {
      "tasks.compact": async () => {
        throw new Error("safe-compact-diagnostic");
      },
      "workspaces.refreshSkillCatalog": async () => ({
        accepted: true,
        reason: null,
      }),
    },
  );
  Object.assign(f.snapshot.tasks[0], {
    currentRunPhase: null,
    activeOperation: null,
  });
  Object.assign(f.snapshot.tasks[0].runs[0], {
    phase: "completed",
    terminal: terminal("completed"),
    activity: null,
  });
  f.snapshot.revision = String(BigInt(f.snapshot.revision) + 1n);
  await act(async () => f.publish());
  await selectRecentTask(/First task/);
  const input = screen.getByRole("combobox", { name: "" });
  fireEvent.change(input, { target: { value: "/compact" } });
  fireEvent.click(
    await screen.findByRole("option", { name: /Compact context/ }),
  );
  await waitFor(() =>
    assert.match(
      document.querySelector(".feedback-notice")?.textContent ?? "",
      /Context compaction could not be started/,
    ),
  );
  assert.ok(
    document.querySelector(
      ".window-titlebar :is(details, [role=alert], [role=status])",
    ) === null,
  );
  fireEvent.click(screen.getByRole("button", { name: "Dismiss this notice" }));
  await waitFor(() =>
    assert.ok(document.querySelector(".feedback-notice") === null),
  );
  fireEvent.click(screen.getByRole("button", { name: "Task information" }));
  fireEvent.click(await screen.findByText("Operation diagnostics"));
  await screen.findByText("safe-compact-diagnostic");
});

function workspaceTarget(path) {
  return {
    kind: "workspace",
    taskId: "3",
    workspaceId: "1",
    workspaceEpoch: "1",
    path,
  };
}

test("App opens unreferenced workspace files in preview tabs and revokes them with workspace authority", async (ctx) => {
  const listings = [];
  const fixture = await renderAppFixture(
    ctx,
    1440,
    {},
    {
      "files.listDirectory": async (...args) => {
        listings.push(args);
        return {
          state: "ready",
          entries:
            args[3] === ""
              ? [{ name: "docs", kind: "directory" }]
              : [{ name: "unreferenced.md", kind: "file" }],
          truncated: false,
          redacted: false,
        };
      },
    },
  );
  const reads = fixture.previews;
  await selectRecentTask(/First task/);
  fireEvent.click(screen.getByRole("button", { name: "Open side panel" }));
  assert.equal(listings.length, 0);
  fireEvent.click(screen.getByRole("button", { name: "Show file tree" }));
  await screen.findByRole("treeitem", { name: "docs" });
  assert.equal(listings.length, 1);
  fireEvent.click(screen.getByRole("treeitem", { name: "docs" }));
  const file = await screen.findByRole("treeitem", { name: "unreferenced.md" });
  assert.equal(listings.length, 2);
  fireEvent.click(file);
  assert.deepEqual(
    reads.map((request) => request.target),
    [workspaceTarget("docs/unreferenced.md")],
  );
  await act(async () =>
    reads[0].resolve({
      state: "ready",
      content: "# Workspace preview",
      truncated: false,
      redacted: false,
    }),
  );
  assert.ok(screen.getByRole("heading", { name: "Workspace preview" }));
  fireEvent.click(file);
  assert.equal(reads.length, 2);
  assert.ok(screen.getByRole("heading", { name: "Workspace preview" }));
  assert.equal(
    screen.getAllByRole("tab", { name: "unreferenced.md" }).length,
    1,
  );
  fixture.snapshot.workspaces[0].authorization = "unavailable";
  fixture.snapshot.revision = String(BigInt(fixture.snapshot.revision) + 1n);
  await act(async () => fixture.publish());
  await waitFor(() =>
    assert.ok(
      screen.queryByRole("heading", { name: "Workspace preview" }) === null,
    ),
  );
  assert.equal(screen.queryByRole("treeitem"), null);
});

test("reply cards open workspace results directly and reuse the same tabs as the delivery list", async (ctx) => {
  const outputs = ["results/notes.md", "results/report.docx"].map(
    (displayPath, index) => ({
      id: (index === 0 ? "01" : "02").repeat(16),
      displayPath,
      redacted: false,
      sizeBytes: "42",
    }),
  );
  const fixture = await renderAppFixture(
    ctx,
    1440,
    { ...endedTurn, outputs },
    {
      "files.describe": async (target) => ({
        state: "ready",
        file: {
          kind: "file",
          sizeBytes: "42",
          previewable: target.outputId === outputs[0].id,
        },
      }),
    },
  );
  const task = fixture.snapshot.tasks[0];
  fixture.snapshot.capabilities.typedOutputs = true;
  task.conversationOutputs = [
    earlierOutput,
    ...outputs.map((output) => ({ ...output, runId: task.runs[0].id })),
  ];
  await publishAppFixture(fixture);
  await selectRecentTask(/First task/);
  const user = userEvent.setup({ document });
  const notes = await screen.findByRole("button", {
    name: "Preview notes.md, 42 B",
  });
  const report = screen.getByRole("button", {
    name: "Preview report.docx, 42 B",
  });
  assertTaskPanelShellHidden();
  assert.equal(fixture.previews.length, 0);
  await user.click(notes);
  const panel = within(document.getElementById("task-panel"));
  assert.ok(panel.getByRole("tab", { name: "notes.md", selected: true }));
  assert.ok(!panel.queryByRole("tab", { name: "Delivered files" }));
  assert.deepEqual(
    fixture.previews[0].target,
    workspaceTarget("results/notes.md"),
  );
  await act(async () =>
    fixture.previews[0].resolve({
      state: "ready",
      content: "# Results",
      truncated: false,
      redacted: false,
    }),
  );
  assert.ok(panel.getByRole("heading", { name: "Results" }));
  await user.click(panel.getByRole("tab", { name: "Source" }));
  assert.ok(!panel.queryByRole("heading", { name: "Results" }));
  // The file may have been delivered again: a click reads it again, and what
  // the tab shows stays until then.
  await user.click(notes);
  assert.ok(panel.getByRole("tab", { name: "Preview", selected: true }));
  assert.ok(panel.getByRole("heading", { name: "Results" }));
  assert.ok(panel.getByRole("button", { name: "Refresh" }).disabled);
  assert.equal(fixture.previews.length, 2);
  assert.deepEqual(fixture.previews[1].target, fixture.previews[0].target);
  await act(async () =>
    fixture.previews[1].resolve({
      state: "ready",
      content: "# Results, delivered again",
      truncated: false,
      redacted: false,
    }),
  );
  assert.ok(panel.getByRole("heading", { name: "Results, delivered again" }));
  assert.ok(!panel.queryByRole("heading", { name: "Results" }));
  assert.ok(!panel.getByRole("button", { name: "Refresh" }).disabled);

  await user.click(report);
  assert.ok(panel.getByRole("tab", { name: "report.docx", selected: true }));
  assert.ok(!panel.queryByRole("tab", { name: "Delivered files" }));
  assert.deepEqual(
    fixture.previews[2].target,
    workspaceTarget("results/report.docx"),
  );
  await act(async () =>
    fixture.previews[2].resolve({
      state: "unsupported",
      content: "",
      truncated: false,
      redacted: false,
    }),
  );
  const details = within(panel.getByRole("tabpanel", { name: "report.docx" }));
  assert.ok(details.getByText("report.docx"));
  assert.ok(details.getByText("This file cannot be previewed"));
  await user.click(details.getByRole("button", { name: "More file actions" }));
  const menu = await screen.findByRole("menu", { name: "File actions" });
  assert.ok(within(menu).getByRole("menuitem", { name: "Open folder" }));
  await user.keyboard("{Escape}");
  await user.click(
    screen.getByRole("button", { name: "View all outputs (3)" }),
  );
  await user.click(await panel.findByRole("button", { name: "report.docx" }));
  assert.ok(panel.getByRole("tab", { name: "report.docx", selected: true }));
  assert.ok(panel.getByText("This file cannot be previewed"));
  assert.equal(fixture.previews.length, 4);
  // Selecting tabs reads nothing.
  await user.click(panel.getByRole("tab", { name: "notes.md" }));
  assert.ok(panel.getByRole("heading", { name: "Results, delivered again" }));
  await user.click(panel.getByRole("tab", { name: "report.docx" }));
  assert.equal(fixture.previews.length, 4);

  fixture.snapshot.workspaces[0].authorization = "unavailable";
  await publishAppFixture(fixture);
  await waitFor(() =>
    assert.ok(!panel.queryByRole("tab", { name: "report.docx" })),
  );
  assert.ok(!panel.queryByRole("tab", { name: "notes.md" }));
  assert.ok(screen.getByRole("group", { name: "report.docx, 42 B" }));
});

test("an earlier reply shows its files as a later turn left them, and leaves the others alone", async (ctx) => {
  const [notes, kept, photo, clip, voice] = [
    ["results/notes.md", "file"],
    ["results/kept.md", "file"],
    ["results/photo.png", "image"],
    ["results/clip.mp4", "video"],
    ["results/voice.mp3", "audio"],
  ].map(([displayPath, kind], index) => ({
    id: `0${index + 1}`.repeat(16),
    displayPath,
    kind,
    open: "default_app",
    redacted: false,
    sizeBytes: "42",
    contentVersion: "00000000000000a1",
  }));
  const outputs = [notes, kept, photo, clip, voice];
  let size = "42";
  const described = [];
  const fixture = await renderAppFixture(
    ctx,
    1440,
    { outputs },
    {
      "files.describe": async (target) => {
        described.push(target.outputId);
        return {
          state: "ready",
          file: { kind: "file", sizeBytes: size, previewable: true },
        };
      },
    },
  );
  const task = fixture.snapshot.tasks[0];
  fixture.snapshot.capabilities.typedOutputs = true;
  const latest = (changed) =>
    outputs.map((output) => ({
      ...output,
      ...(changed && output !== kept
        ? { contentVersion: "00000000000000b2", sizeBytes: "64" }
        : {}),
      runId: task.runs[0].id,
    }));
  task.conversationOutputs = latest(false);
  await publishAppFixture(fixture);
  await selectRecentTask(/First task/);
  await screen.findByRole("button", { name: "Preview notes.md, 42 B" });
  assert.deepEqual(described, [notes.id, kept.id]);
  const media = [photo, clip, voice].map(({ id }) => id);
  const read = () =>
    fixture.previews.map(({ target }) => [target.kind, target.outputId]);
  const inPlace = media.map((id) => ["output", id]);
  await waitFor(() => assert.deepEqual(read().sort(), inPlace));

  // The reply's own record of its files stays what it was.
  size = "64";
  task.conversationOutputs = latest(true);
  await publishAppFixture(fixture);
  const card = await screen.findByRole("button", {
    name: "Preview notes.md, 64 B",
  });
  assert.deepEqual(described, [notes.id, kept.id, notes.id]);
  await waitFor(() =>
    assert.deepEqual(read().sort(), [...inPlace, ...inPlace].sort()),
  );

  // It is the file in the Workspace, with everything there is to do with one.
  fireEvent.contextMenu(card);
  const menu = within(await screen.findByRole("menu"));
  assert.deepEqual(
    menu
      .getAllByRole("menuitem")
      .map((item) => [item.textContent, item.hasAttribute("data-disabled")]),
    [
      ["Open in default app", false],
      ["Open folder", false],
      ["Reference in conversation", false],
      ["Copy path", false],
      ["Save as…", false],
    ],
  );
  const user = userEvent.setup({ document });
  await user.keyboard("{Escape}");
  await user.click(card);
  const panel = within(document.getElementById("task-panel"));
  assert.ok(panel.getByRole("tab", { name: "notes.md", selected: true }));
  assert.deepEqual(
    fixture.previews.at(-1).target,
    workspaceTarget("results/notes.md"),
  );
});

function assertOutputsWithoutTabs(panel) {
  assert.ok(panel.getByRole("searchbox", { name: "Search files" }));
  assert.ok(!panel.queryByRole("tablist", { hidden: true }));
  assert.ok(!panel.queryByRole("tab", { hidden: true }));
  assert.ok(!panel.queryByRole("button", { name: "Close Delivered files" }));
}

test("the conversation outputs link shows the file list without tabs until a preview opens", async (ctx) => {
  let listings = 0;
  const fixture = await renderAppFixture(ctx, 1440, endedTurn, {
    "files.describe": async () => ({
      state: "ready",
      file: { kind: "file", sizeBytes: "12", previewable: true },
    }),
    "files.listDirectory": async () => {
      listings++;
      return {
        state: "ready",
        entries: [{ name: "source.md", kind: "file" }],
        truncated: false,
        redacted: false,
      };
    },
  });
  const output = {
    id: "0a".repeat(16),
    displayPath: "report.txt",
    sizeBytes: "12",
    redacted: false,
  };
  fixture.snapshot.capabilities.typedOutputs = true;
  fixture.snapshot.tasks[0].conversationOutputs = [
    { ...output, runId: fixture.snapshot.tasks[0].runs[0].id },
  ];
  fixture.snapshot.tasks[0].runs[0].outputs = [output];
  fixture.snapshot.revision = String(BigInt(fixture.snapshot.revision) + 1n);
  await act(async () => fixture.publish());
  await selectRecentTask(/First task/);
  assert.equal(
    screen.queryByRole("button", { name: "Browse working directory files" }),
    null,
  );
  fireEvent.click(screen.getByRole("button", { name: "View all outputs (1)" }));
  const panel = within(document.getElementById("task-panel"));
  assertOutputsWithoutTabs(panel);
  assert.equal(listings, 0);
  fireEvent.click(panel.getByRole("button", { name: "Show file tree" }));
  await panel.findByRole("treeitem", { name: "source.md" });
  assert.equal(listings, 1);
  fireEvent.click(await panel.findByRole("button", { name: "report.txt" }));
  await act(async () =>
    fixture.previews[0].resolve({
      state: "ready",
      content: "Delivered report",
      truncated: false,
      redacted: false,
    }),
  );
  const tabs = within(panel.getByRole("tablist", { name: "Open items" }));
  assert.ok(tabs.getByRole("tab", { name: "report.txt", selected: true }));
  const back = tabs.getByRole("tab", {
    name: "Delivered files",
    selected: false,
  });
  assert.equal(back.getAttribute("aria-label"), "Delivered files");
  assert.equal(back.textContent.trim(), "");
  assert.ok(back.querySelector("svg"));
  assert.ok(!tabs.queryByRole("button", { name: "Close Delivered files" }));
  fireEvent.click(back);
  assert.ok(tabs.getByRole("tab", { name: "Delivered files", selected: true }));
  assert.ok(panel.getByRole("searchbox", { name: "Search files" }));
  assert.ok(!panel.queryByText("Delivered report"));
  fireEvent.click(tabs.getByRole("tab", { name: "report.txt" }));
  assert.ok(panel.getByText("Delivered report"));
  assert.equal(fixture.previews.length, 1);
  fireEvent.click(tabs.getByRole("button", { name: "Close report.txt" }));
  assertOutputsWithoutTabs(panel);
  assert.ok(await panel.findByRole("button", { name: "report.txt" }));
});

test("the Delivered files tab restores filters after opening a file from the default side panel", async (ctx) => {
  const outputs = ["Report.csv", "Notes.md", "Report.md"].map(
    (displayPath, index) => ({
      id: String(index + 1).padStart(32, "0"),
      displayPath,
      sizeBytes: "42",
      redacted: false,
    }),
  );
  const fixture = await renderAppFixture(
    ctx,
    1440,
    { ...endedTurn, outputs },
    {
      "files.describe": async () => ({
        state: "ready",
        file: { kind: "file", sizeBytes: "42", previewable: true },
      }),
    },
  );
  const task = fixture.snapshot.tasks[0];
  fixture.snapshot.capabilities.typedOutputs = true;
  task.conversationOutputs = [
    earlierOutput,
    ...outputs.map((output) => ({ ...output, runId: task.runs[0].id })),
  ];
  await publishAppFixture(fixture);
  await selectRecentTask(/First task/);
  const user = userEvent.setup({ document });
  assert.ok(
    await screen.findByRole("button", { name: "View all outputs (4)" }),
  );
  await user.click(screen.getByRole("button", { name: "Open side panel" }));
  const panel = within(document.getElementById("task-panel"));
  assertOutputsWithoutTabs(panel);
  const search = () => panel.getByRole("searchbox", { name: "Search files" });
  await user.click(panel.getByRole("button", { name: "Documents" }));
  await user.type(search(), "report");
  await user.click(await panel.findByRole("button", { name: "Report.md" }));
  assert.ok(panel.getByRole("tab", { name: "Report.md", selected: true }));
  assert.deepEqual(fixture.previews[0].target, workspaceTarget("Report.md"));
  await act(async () =>
    fixture.previews[0].resolve({
      state: "ready",
      content: "# Report",
      truncated: false,
      redacted: false,
    }),
  );
  await user.click(panel.getByRole("tab", { name: "Delivered files" }));
  assert.equal(search().value, "report");
  assert.ok(panel.getByRole("button", { name: "Documents", pressed: true }));
  assert.ok(await panel.findByRole("button", { name: "Report.md" }));
  assert.ok(!panel.queryByRole("button", { name: "Notes.md" }));
  assert.ok(!panel.queryByRole("button", { name: "Report.csv" }));
  // A pointer-opened menu may still have focus on the trigger when Escape arrives.
  const more = panel.getByRole("button", { name: "More file actions" });
  await user.click(more);
  await screen.findByRole("menu", { name: "File actions" });
  fireEvent.keyDown(more, { key: "Escape" });
  await waitFor(() => assert.equal(screen.queryByRole("menu"), null));
  assert.equal(
    document.getElementById("task-panel").getAttribute("aria-hidden"),
    "false",
  );
  assert.equal(search().value, "report");
  await user.click(search());
  await user.keyboard("{Escape}");
  assert.equal(search().value, "");
  assert.ok(panel.getByRole("button", { name: "Notes.md" }));
  assert.ok(!panel.queryByRole("button", { name: "Report.csv" }));
});

test("App opens conversation Markdown file links through Workspace authority", async (ctx) => {
  const fixture = await renderAppFixture(ctx, 1440);
  const reads = fixture.previews;
  Object.assign(fixture.snapshot.tasks[0], {
    currentRunPhase: null,
    activeOperation: null,
  });
  Object.assign(fixture.snapshot.tasks[0].runs[0], {
    phase: "completed",
    terminal: terminal("completed"),
    activity: null,
    output: {
      commentary: ["Working with `a.txt` and `b.txt`."],
      response: [
        "[manifest](p0-file-manifest.csv)",
        "[notes](</tmp/metawork-test/notes/qa preview.txt>)",
        "[hosts](/etc/hosts)",
      ].join("\n\n"),
      responseKind: "final",
      provisional: "",
      redacted: false,
      provisionalRedacted: false,
    },
  });
  fixture.snapshot.revision = String(BigInt(fixture.snapshot.revision) + 1n);
  await act(async () => fixture.publish());
  await selectRecentTask(/First task/);
  fireEvent.click(
    await screen.findByRole("button", { name: "Preview p0-file-manifest.csv" }),
  );
  assert.deepEqual(reads[0].target, workspaceTarget("p0-file-manifest.csv"));
  assert.ok(screen.getByRole("tab", { name: "p0-file-manifest.csv" }));
  fireEvent.click(
    screen.getByRole("button", { name: "Preview notes/qa preview.txt" }),
  );
  assert.deepEqual(reads[1].target, workspaceTarget("notes/qa preview.txt"));
  assert.ok(screen.getByRole("tab", { name: "qa preview.txt" }));
  assert.equal(reads.length, 2);
  assert.equal(
    screen.getByRole("link", { name: "hosts" }).getAttribute("aria-disabled"),
    "true",
  );

  fixture.snapshot.workspaces[0].authorization = "reauthorization_required";
  fixture.snapshot.revision = String(BigInt(fixture.snapshot.revision) + 1n);
  await act(async () => fixture.publish());
  const manifest = await screen.findByRole("link", { name: "manifest" });
  assert.equal(
    document.getElementById(manifest.getAttribute("aria-describedby"))
      .textContent,
    "Can't open: workspace unavailable p0-file-manifest.csv",
  );
  assert.equal(screen.queryByRole("tab", { name: "qa preview.txt" }), null);
  assert.equal(reads.length, 2);
});

test("App marks retained Run state unsynchronized and disables stop until refresh succeeds", async (ctx) => {
  const { snapshot, publish, setSnapshotFailure } = await renderAppFixture(
    ctx,
    1440,
    {
      elapsedMs: "10000",
      phase: "running",
      terminal: null,
      activity: { kind: "waiting_model" },
    },
  );
  await selectRecentTask(/First task/);
  setSnapshotFailure(true);
  snapshot.revision = String(BigInt(snapshot.revision) + 1n);
  await act(async () => publish());
  await waitFor(() => assert.equal(liveLine(), "Status not synchronized"));
  assert.equal(
    screen.getByRole("button", { name: "Stop task" }).disabled,
    true,
  );
  // It rests: nothing is known to go on.
  assert.equal(
    document.querySelector(".run-line-text[data-live]").dataset.live,
    "false",
  );
  assert.equal(
    document.querySelectorAll('.task-signal[data-signal="running"]').length,
    0,
  );
  setSnapshotFailure(false);
  snapshot.tasks[0].runs[0].elapsedMs = "90000";
  await act(async () => publish());
  await waitFor(() =>
    assert.ok(screen.queryByText("Status not synchronized") === null),
  );
  assert.equal(
    screen.getByRole("button", { name: "Stop task" }).disabled,
    false,
  );
});

test("App stop request remains bound to its Task and never fabricates a terminal", async (ctx) => {
  const { snapshot, publish } = await renderAppFixture(ctx, 1440, {
    elapsedMs: "10000",
    phase: "running",
    terminal: null,
    activity: { kind: "waiting_model" },
  });
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  let resolveStop, rejectStop;
  const calls = [];
  ctx.mock.method(TaskRequests.prototype, "stop", (...ids) => {
    calls.push(ids);
    return new Promise((resolve, reject) => {
      resolveStop = resolve;
      rejectStop = reject;
    });
  });
  await selectRecentTask(/First task/);
  fireEvent.click(screen.getByRole("button", { name: "Stop task" }));
  // Stop names only its Task: no queued message goes back to a draft.
  assert.deepEqual(calls, [["3"]]);
  assert.equal(liveLine(), "Requesting stop…");
  assert.equal(
    screen.getByRole("button", { name: "Stop task" }).disabled,
    true,
  );
  await act(async () => fireEvent.click(recentTaskButton(/Second task/)));
  assert.ok(screen.queryByText("Requesting stop…") === null);
  assert.equal(
    screen.getByRole("button", { name: "Stop task" }).disabled,
    false,
  );
  await act(async () => rejectStop(new Error("fixture stop failure")));
  assert.ok(screen.queryByText(/stop request could not be confirmed/) === null);
  await act(async () => fireEvent.click(recentTaskButton(/First task/)));
  assert.ok(
    screen.getAllByText(/stop request could not be confirmed/).length > 0,
  );
  assert.ok(screen.queryByText("Work stopped") === null);
  fireEvent.click(screen.getByRole("button", { name: "Stop task" }));
  await act(async () => resolveStop());
  assert.ok(screen.queryByText("Work stopped") === null);
  Object.assign(snapshot.tasks[0].runs[0], {
    phase: "stopping",
    activity: { kind: "stopping" },
  });
  snapshot.tasks[0].currentRunPhase = "stopping";
  snapshot.revision = String(BigInt(snapshot.revision) + 1n);
  await act(async () => publish());
  await waitFor(() => assert.equal(liveLine(), "Stopping"));
  assert.equal(
    screen.getByRole("button", { name: "Stop task" }).disabled,
    true,
  );
});

test("security refresh retains the in-flight stop and its accepted awaiting state", async (ctx) => {
  const f = await renderAppFixture(ctx, 1440, {
    phase: "running",
    terminal: null,
    activity: { kind: "waiting_model" },
  });
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  const stops = [];
  ctx.mock.method(
    TaskRequests.prototype,
    "stop",
    () => new Promise((resolve) => stops.push(resolve)),
  );
  await selectRecentTask(/First task/);
  fireEvent.click(screen.getByRole("button", { name: "Stop task" }));
  f.snapshot.securityEpoch = "2";
  f.snapshot.revision = String(BigInt(f.snapshot.revision) + 1n);
  await act(async () => f.publish());
  const stop = await screen.findByRole("button", { name: "Stop task" });
  assert.equal(stop.disabled, true);
  fireEvent.click(stop);
  assert.equal(stops.length, 1);
  await act(async () => stops[0]());
  await waitFor(() => assert.equal(liveLine(), "Requesting stop…"));
  assert.ok(screen.queryByText("Stop result not yet confirmed") === null);
  assert.equal(
    screen.getByRole("button", { name: "Stop task" }).disabled,
    true,
  );
  fireEvent.click(screen.getByRole("button", { name: "Stop task" }));
  assert.equal(stops.length, 1);
});

test("App stop uncertainty survives successful reads and a new Run until its target is observed", async (ctx) => {
  const f = await renderAppFixture(ctx, 1440, {
    phase: "running",
    terminal: null,
    activity: { kind: "waiting_model" },
  });
  const { BridgeClient, BridgeCommandTimeoutError } = await vite.ssrLoadModule(
    "/src/services/client.ts",
  );
  let calls = 0;
  ctx.mock.method(TaskRequests.prototype, "stop", async () => {
    calls++;
    throw new BridgeCommandTimeoutError("metawork.tasks.stop", 10000);
  });
  await selectRecentTask(/First task/);
  fireEvent.click(screen.getByRole("button", { name: "Stop task" }));
  await screen.findByText("Stop result not yet confirmed");
  assert.ok(
    document.querySelector(
      ".window-titlebar :is(details, [role=alert], [role=status])",
    ) === null,
  );
  const source = f.snapshot.tasks[0];
  const stopped = structuredClone(source.runs[0]);
  source.runs = [{ ...structuredClone(stopped), id: "99" }];
  source.currentRunId = "99";
  source.activeOperation = { kind: "run", id: "99" };
  f.snapshot.revision = String(BigInt(f.snapshot.revision) + 1n);
  await act(async () => f.publish());
  assert.ok(screen.getByText("Stop result not yet confirmed"));
  Object.assign(stopped, {
    phase: "completed",
    terminal: terminal("completed"),
    activity: null,
    contentVersion: "2",
  });
  source.runs.unshift(stopped);
  f.snapshot.revision = String(BigInt(f.snapshot.revision) + 1n);
  await act(async () => f.publish());
  await waitFor(() =>
    assert.ok(screen.queryByText("Stop result not yet confirmed") === null),
  );
  assert.ok(screen.queryByText("Work stopped") === null);
  assert.equal(calls, 1);
});

function setRepeatedPermissionSource(source) {
  Object.assign(source.runs[0], {
    phase: "waiting_ui",
    terminal: null,
    activity: { kind: "waiting_user" },
  });
  source.currentRunPhase = "waiting_ui";
  source.activeOperation = { kind: "run", id: source.currentRunId };
  source.pendingUi = {
    requestId: "request-repeat",
    runId: source.currentRunId,
    order: "2",
    redacted: false,
    kind: "permission",
    toolNamespace: "builtin",
    tool: "Bash",
    toolBinding: "builtin:Bash",
    presentation: null,
    args: "npm test",
    policyGeneration: "1",
    canonicalArgumentsDigest: "digest-repeat",
    candidate: { ruleId: "rule-repeat", scope: "exact_arguments" },
    availableChoices: ["deny_once", "allow_once", "allow_session"],
    unattendedDeadlineUnixMs: null,
  };
  source.uiHistory = [
    {
      requestId: "request-before",
      runId: source.currentRunId,
      order: "1",
      kind: "permission",
      state: "allowed_once",
      agentRequestId: "agent-before",
      permission: {
        requestId: "request-before",
        matchedRuleId: "rule-repeat",
        toolNamespace: "builtin",
        toolName: "Bash",
        toolBinding: "builtin:Bash",
        canonicalArgumentsDigest: "digest-repeat",
        decision: "allow",
        source: "callback",
        policyGeneration: "1",
        usedSessionRule: false,
        callbackOutcome: "answered",
      },
      detail: "",
      itemCount: 1,
      detailTruncated: false,
      redacted: false,
    },
  ];
}

test("a repeat after a remembered allow is not explained by AgentCore's Session rules, nor by restore counts", () => {
  const source = { runs: [run()], currentRunId: "7" };
  setRepeatedPermissionSource(source);
  source.uiHistory[0].state = "allowed_always";
  source.restorePermission = { restoredRules: "0", invalidatedRules: "1" };
  for (const locale of ["en-US", "zh-CN"]) {
    render(
      createElement(
        I18nContext.Provider,
        {
          value: {
            locale,
            setLocale() {},
            t: (id, values) => translate(locale, id, values),
          },
        },
        createElement(ApprovalPanel, {
          pending: source.pendingUi,
          task: source,
          busy: false,
          responsePhase: "idle",
          respond() {},
        }),
      ),
    );
    assert.equal(screen.queryByRole("note"), null);
    fireEvent.click(
      screen.getByRole("button", {
        name: translate(locale, "approval.full_request"),
      }),
    );
    // MetaWork remembers choices itself, as Task grants the Host applies
    // before asking: the old Session-rule notes would be wrong.
    assert.equal(screen.queryByRole("note"), null);
    assert.doesNotMatch(document.body.textContent, /session rule|会话规则/i);
    cleanup();
  }
});

async function publishAppFixture(fixture) {
  fixture.snapshot.revision = String(BigInt(fixture.snapshot.revision) + 1n);
  await act(async () => fixture.publish());
}

test("The balance prompt requires the current live run, the first-party reason and the recharge guidance", async () => {
  const { BalanceRechargePrompt } = await vite.ssrLoadModule(
    "/src/features/tasks/BalanceRechargePrompt.tsx",
  );
  const { modelError, feedback } = await metaskBalanceSample();
  const prompt = (...runs) =>
    localizedView(
      createElement(BalanceRechargePrompt, {
        task: { currentRunId: runs.at(-1).id, runs },
        covered: false,
        busy: false,
        returnFocus: { current: null },
        onOpenRecharge: () => assert.fail("No checkout without a click"),
      }),
      "zh-CN",
    );
  const live = (id) => run({ id, phase: "running", terminal: null });
  const failed = (id, extra) =>
    failedRunWithError(id, modelError, { ...feedback, ...extra });
  const view = render(prompt(live("1")));
  view.rerender(prompt(failed("1", { reason: null })));
  assert.ok(screen.queryByRole("dialog") === null, "the dialog is shown");
  view.rerender(prompt(live("2")));
  view.rerender(prompt(failed("2", { guidance: "account_settings" })));
  assert.ok(screen.queryByRole("dialog") === null, "the dialog is shown");
  view.rerender(prompt(live("3")));
  view.rerender(prompt(failed("3"), live("4")));
  assert.ok(screen.queryByRole("dialog") === null, "the dialog is shown");
  view.rerender(prompt(failed("4")));
  const dialog = await screen.findByRole("dialog", { name: "U 币余额不足" });
  assert.ok(within(dialog).getByRole("button", { name: "去充值" }));
  fireEvent.click(
    within(dialog).getByRole("button", {
      name: translate("zh-CN", "common.close"),
    }),
  );
  await waitFor(() =>
    assert.ok(screen.queryByRole("dialog") === null, "the dialog is shown"),
  );
  view.rerender(prompt(failed("4")));
  assert.ok(screen.queryByRole("dialog") === null, "the dialog is shown");
});

async function publishBalanceFailure(fixture, index = 0) {
  const source = fixture.snapshot.tasks[index];
  const { modelError, feedback } = await metaskBalanceSample();
  Object.assign(source.runs[0], {
    phase: "failed",
    activity: null,
    terminal: {
      ...terminal("failed", "provider_failure"),
      modelError,
      feedback,
    },
  });
  source.currentRunPhase = null;
  source.activeOperation = null;
  await publishAppFixture(fixture);
}

test("App balance prompt opens the account checkout once and leaves the original draft in place", async (ctx) => {
  const fixture = await renderAppFixture(ctx);
  const { AccountRequests } = await vite.ssrLoadModule(
    "/src/services/requests/account.ts",
  );
  const requests = ctx.mock.method(
    AccountRequests.prototype,
    "openRecharge",
    async () => ({
      accepted: true,
      errorCode: "none",
      attemptId: null,
    }),
  );
  const user = userEvent.setup({ document });
  await selectRecentTask(/First task/);
  const composer = screen.getByRole("combobox", { name: "" });
  await user.click(composer);
  fireEvent.change(composer, { target: { value: "Keep my unsent draft" } });
  await publishBalanceFailure(fixture);
  const dialog = await screen.findByRole("dialog", {
    name: "Insufficient U credit balance",
  });
  await waitFor(() =>
    assert.ok(
      document.activeElement ===
        within(dialog).getByRole("button", { name: "Not now" }),
    ),
  );
  assert.equal(requests.mock.callCount(), 0);
  await user.click(within(dialog).getByRole("button", { name: "Top up" }));
  await waitFor(() =>
    assert.ok(screen.queryByRole("dialog") === null, "the dialog is shown"),
  );
  assert.equal(requests.mock.callCount(), 1);
  assert.deepEqual(requests.mock.calls[0].arguments, []);
  fireEvent(window, new window.Event("blur"));
  fireEvent(window, new window.Event("focus"));
  await publishAppFixture(fixture);
  assert.ok(screen.queryByRole("dialog") === null, "the dialog is shown");
  assert.ok(screen.getByRole("combobox", { name: "" }) === composer);
  await waitFor(() => assert.ok(document.activeElement === composer));
  assert.equal(composer.value, "Keep my unsent draft");
  assert.match(
    document.querySelector(".titlebar-task").textContent,
    /First task/,
  );
  assert.ok(screen.getByRole("button", { name: "Recharge" }));
  assert.equal(requests.mock.callCount(), 1);
});

test("App balance prompt never replays a historical failure and respects an in-flight account request", async (ctx) => {
  const fixture = await renderAppFixture(ctx);
  const { AccountRequests } = await vite.ssrLoadModule(
    "/src/services/requests/account.ts",
  );
  const pending = Promise.withResolvers();
  const requests = ctx.mock.method(
    AccountRequests.prototype,
    "openRecharge",
    () => pending.promise,
  );
  await publishBalanceFailure(fixture);
  await selectRecentTask(/First task/);
  assert.ok(screen.queryByRole("dialog") === null, "the dialog is shown");
  fireEvent.click(screen.getByRole("button", { name: "Recharge" }));
  assert.equal(requests.mock.callCount(), 1);
  await selectRecentTask(/Second task/);
  await publishBalanceFailure(fixture, 1);
  const dialog = await screen.findByRole("dialog", {
    name: "Insufficient U credit balance",
  });
  const topUp = within(dialog).getByRole("button", { name: "Top up" });
  assert.equal(topUp.disabled, true);
  fireEvent.click(topUp);
  assert.equal(requests.mock.callCount(), 1);
  await act(async () => pending.reject(new Error("Checkout unavailable")));
  await waitFor(() => assert.equal(topUp.disabled, false));
  fireEvent.click(within(dialog).getByRole("button", { name: "Not now" }));
  await waitFor(() =>
    assert.ok(screen.queryByRole("dialog") === null, "the dialog is shown"),
  );
  await publishAppFixture(fixture);
  assert.ok(screen.queryByRole("dialog") === null, "the dialog is shown");
  assert.ok(screen.getByRole("button", { name: "Recharge" }));
  // The page that did not open is the first task's card's to say, not this
  // one's nor the title bar's.
  const result = () => document.querySelector(".run-terminal-action-result");
  assert.ok(result() === null);
  assert.ok(
    document.querySelector(
      ".window-titlebar :is(details, [role=alert], [role=status])",
    ) === null,
  );
  await selectRecentTask(/First task/);
  await waitFor(() =>
    assert.equal(
      result()?.textContent,
      translate("en-US", "account.recharge_open_failed"),
    ),
  );
  assert.ok(
    result()
      .closest(".run-terminal-actions")
      .querySelector(".ai-activity-external"),
  );
  assert.ok(
    document.querySelector(
      ".window-titlebar :is(details, [role=alert], [role=status])",
    ) === null,
  );
  assert.equal(requests.mock.callCount(), 1);
});

test("App balance prompt stays closed when the task failed behind another page", async (ctx) => {
  const fixture = await renderAppFixture(ctx);
  await selectRecentTask(/First task/);
  fireEvent.click(screen.getByRole("button", { name: "Plugins" }));
  await publishBalanceFailure(fixture);
  assert.ok(screen.queryByRole("dialog") === null, "the dialog is shown");
  fireEvent.click(screen.getByRole("button", { name: "Workbench" }));
  assert.ok(await screen.findByRole("button", { name: "Recharge" }));
  assert.ok(screen.queryByRole("dialog") === null, "the dialog is shown");
});

test("The balance prompt waits under a cover and asks nothing about an end it did not see", async (ctx) => {
  const { BalanceRechargePrompt } = await vite.ssrLoadModule(
    "/src/features/tasks/BalanceRechargePrompt.tsx",
  );
  const { modelError, feedback } = await metaskBalanceSample();
  const composer = document.createElement("textarea");
  document.body.append(composer);
  ctx.after(() => composer.remove());
  const prompt = (covered, ...runs) =>
    localizedView(
      createElement(BalanceRechargePrompt, {
        task: { currentRunId: runs.at(-1).id, runs },
        covered,
        busy: false,
        returnFocus: { current: composer },
        onOpenRecharge: () => assert.fail("No checkout without a click"),
      }),
      "en-US",
    );
  const live = (id) => run({ id, phase: "running", terminal: null });
  const failed = (id) => failedRunWithError(id, modelError, feedback);
  const title = { name: "Insufficient U credit balance" };
  // A Run that ends while something covers the conversation never asks.
  const view = render(prompt(false, live("1")));
  view.rerender(prompt(true, failed("1")));
  view.rerender(prompt(false, failed("1")));
  assert.ok(
    screen.queryByRole("dialog", title) === null,
    "the dialog is shown",
  );
  // A prompt already asking waits under a cover and shows again after it.
  view.rerender(prompt(false, failed("1"), live("2")));
  view.rerender(prompt(false, failed("1"), failed("2")));
  assert.ok(await screen.findByRole("dialog", title));
  view.rerender(prompt(true, failed("1"), failed("2")));
  await waitFor(() =>
    assert.ok(
      screen.queryByRole("dialog", title) === null,
      "the dialog is shown",
    ),
  );
  // Hidden under a cover, it leaves focus to what covers it.
  assert.ok(document.activeElement !== composer, "focus went to the Composer");
  view.rerender(prompt(false, failed("1"), failed("2")));
  assert.ok(await screen.findByRole("dialog", title));
  // A newer Run becoming current closes it unanswered.
  view.rerender(prompt(false, failed("1"), failed("2"), live("3")));
  await waitFor(() =>
    assert.ok(
      screen.queryByRole("dialog", title) === null,
      "the dialog is shown",
    ),
  );
  // Closed in front of the person, it gives focus back to the Composer.
  await waitFor(() =>
    assert.ok(document.activeElement === composer, "focus is not back"),
  );
});

test("App balance prompt asks about a Run the view first lists already failed", async (ctx) => {
  const fixture = await renderAppFixture(ctx);
  await selectRecentTask(/First task/);
  const source = fixture.snapshot.tasks[0];
  Object.assign(source.runs[0], {
    phase: "completed",
    activity: null,
    terminal: terminal(),
  });
  source.currentRunPhase = null;
  source.activeOperation = null;
  await publishAppFixture(fixture);
  assert.ok(screen.queryByRole("dialog") === null, "the dialog is shown");
  // The next Run started and failed between two snapshots: the view never
  // saw it in flight, and it still ended in front of the person.
  const { modelError, feedback } = await metaskBalanceSample();
  const next = structuredClone(source.runs[0]);
  Object.assign(next, {
    id: String(Number(source.runs[0].id) + 1),
    phase: "failed",
    terminal: {
      ...terminal("failed", "provider_failure"),
      modelError,
      feedback,
    },
  });
  source.runs.push(next);
  source.currentRunId = next.id;
  await publishAppFixture(fixture);
  assert.ok(
    await screen.findByRole("dialog", {
      name: "Insufficient U credit balance",
    }),
  );
});

test("App balance prompt stays closed when a dialog the App composes covers the conversation", async (ctx) => {
  const fixture = await renderAppFixture(ctx);
  const user = userEvent.setup({ document });
  await selectRecentTask(/First task/);
  fireEvent.contextMenu(recentTaskButton(/First task/));
  await user.click(
    await screen.findByRole("menuitem", { name: "Rename", exact: true }),
  );
  const rename = await screen.findByRole("dialog", { name: "Rename task" });
  await publishBalanceFailure(fixture);
  // The failure is in the view, behind the rename.
  await waitFor(() =>
    assert.ok(
      screen.queryAllByRole("button", { name: "Recharge", hidden: true })
        .length === 1,
      "the failure is not shown yet",
    ),
  );
  assert.ok(
    screen.queryByRole("dialog", { name: "Insufficient U credit balance" }) ===
      null,
    "the dialog is shown",
  );
  fireEvent.click(within(rename).getByRole("button", { name: "Cancel" }));
  await waitFor(() =>
    assert.ok(screen.queryByRole("dialog") === null, "the dialog is shown"),
  );
  await publishAppFixture(fixture);
  assert.ok(screen.queryByRole("dialog") === null, "the dialog is shown");
  assert.ok(screen.getByRole("button", { name: "Recharge" }));
});

test("App switches the current Task only after Host commits and preserves its draft and history", async (ctx) => {
  const fixture = await renderAppFixture(ctx);
  const source = fixture.snapshot.tasks[0];
  const originalDefaults = structuredClone(fixture.snapshot.permissions);
  const originalBinding = structuredClone(source.binding);
  const calls = [];
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  const { TaskRequests } = await vite.ssrLoadModule(
    "/src/services/requests/tasks.ts",
  );
  ctx.mock.method(
    TaskRequests.prototype,
    "setApprovalMode",
    async (...args) => {
      calls.push(args);
      return {
        accepted: true,
        taskId: source.id,
        approvalRevision: "2",
        reason: null,
      };
    },
  );
  for (const [requests, method] of [
    [TaskRequests.prototype, "create"],
    [BridgeClient.prototype, "cancel"],
    [BridgeClient.prototype, "restoreTask"],
    [BridgeClient.prototype, "run"],
  ])
    ctx.mock.method(requests, method, () => {
      assert.fail(
        "Renderer must let Host own switching and must not replay an input",
      );
    });
  source.availableApprovalModes = ["manual", "auto_review", "full_access"];
  await publishAppFixture(fixture);
  await selectRecentTask(/First task/);
  const composer = screen.getByRole("combobox", { name: "" });
  const user = userEvent.setup({ document: dom.window.document });
  await user.click(composer);
  await waitFor(() => assert.ok(document.activeElement === composer));
  fireEvent.change(composer, { target: { value: "Keep this unsent draft" } });
  const trigger = screen.getByRole("combobox", { name: "Approval mode" });
  await user.click(trigger);
  await user.click(await screen.findByRole("option", { name: /Full access/ }));
  await waitFor(() => assert.equal(calls.length, 1));
  assert.deepEqual(calls[0], [
    source.id,
    "full_access",
    source.binding.epoch,
    "1",
  ]);
  assert.match(trigger.textContent, /Manual approval/);
  assert.equal(trigger.disabled, true);
  source.availableApprovalModes = [];
  source.approvalChange = {
    revision: "2",
    targetMode: "full_access",
    state: "pending",
  };
  await publishAppFixture(fixture);
  assert.match(trigger.textContent, /Manual approval/);
  Object.assign(source.runs[0], {
    phase: "stopped",
    terminal: terminal("stopped"),
    activity: null,
  });
  Object.assign(source, {
    approvalMode: "full_access",
    permissionProfile: "full_access",
    approvalRevision: "2",
    approvalChange: null,
    approvalResult: { revision: "2", outcome: "completed", reason: null },
    availableApprovalModes: ["manual", "auto_review", "full_access"],
    currentRunPhase: null,
    activeOperation: null,
  });
  await publishAppFixture(fixture);
  await waitFor(() => assert.match(trigger.textContent, /Full access/));
  assert.equal(trigger.disabled, false);
  assert.equal(composer.value, "Keep this unsent draft");
  assert.equal(fixture.snapshot.tasks.length, 2);
  assert.equal(source.runs.length, 1);
  assert.equal(source.runs[0].permissionProfile, "approval_required");
  assert.deepEqual(source.binding, originalBinding);
  assert.deepEqual(fixture.snapshot.permissions, originalDefaults);
  assert.equal(calls.length, 1);
});

function filePreviewOpener(path) {
  return screen.getByRole("button", { name: `Preview ${path}` });
}

test("App pages through all retained history while keeping the current Run live", async (ctx) => {
  const fixture = await renderAppFixture(ctx);
  const source = fixture.snapshot.tasks[0];
  const template = structuredClone(source.runs[0]);
  source.runs = Array.from({ length: 16 }, (_, index) => ({
    ...structuredClone(template),
    id: String(index + 1),
    phase: "completed",
    activity: null,
    terminal: terminal(),
    input: {
      kind: "text",
      text: `History input ${index + 1}`,
      redacted: false,
    },
    output: {
      ...structuredClone(template.output),
      commentary: [],
      response: `History response ${index + 1}`,
      responseKind: "final",
    },
    tools: [],
    fileChanges: null,
  }));
  const current = source.runs.at(-1);
  current.phase = "running";
  current.activity = template.activity;
  current.terminal = null;
  current.output.response = "";
  current.output.responseKind = null;
  source.currentRunId = current.id;
  source.currentRunPhase = "running";
  source.activeOperation = { kind: "run", id: current.id };
  await selectRecentTask(/First task/);
  assert.ok(screen.getByText("History input 16"));
  assert.equal(screen.queryByText("History input 1"), null);
  const historyViewport = document.querySelector(".ai-conversation-viewport");
  Object.defineProperties(historyViewport, {
    scrollHeight: { configurable: true, value: 2000 },
    clientHeight: { configurable: true, value: 400 },
    scrollTop: { configurable: true, writable: true, value: 200 },
  });
  fireEvent.scroll(historyViewport);
  scrollEnd(historyViewport);
  historyViewport.scrollTop = 60;
  fireEvent.scroll(historyViewport);
  await screen.findByText("History input 9");
  assert.ok(screen.getByText("History input 16"));
  for (const first of [5, 1]) {
    historyViewport.scrollTop = 200;
    fireEvent.scroll(historyViewport);
    historyViewport.scrollTop = 60;
    fireEvent.scroll(historyViewport);
    await screen.findByText(`History input ${first}`);
    assert.ok(screen.getByText("History input 16"));
    assert.equal(
      screen.getByRole("button", { name: "Stop task" }).disabled,
      false,
    );
  }
  assert.equal(
    screen.queryByRole("button", { name: "Load earlier messages" }),
    null,
  );
  current.output.commentary = ["Current Run still receives live output"];
  await publishAppFixture(fixture);
  await screen.findByText("Current Run still receives live output");
  assert.ok(screen.getByText("History input 1"));
  // The old page stays visible until the revision notification is consumed.
  source.runs[0].output.response = "Oldest response in the new history epoch";
  fixture.snapshot.historyEpoch = "2";
  await publishAppFixture(fixture);
  await screen.findByText("Oldest response in the new history epoch");
  for (const id of [1, 5, 9, 16])
    assert.ok(screen.getByText(`History input ${id}`));
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  const fetchSnapshot = BridgeClient.prototype.fetchSnapshot;
  const oldestPage = Promise.withResolvers();
  ctx.after(oldestPage.resolve);
  const updateRevision = String(BigInt(fixture.snapshot.revision) + 1n);
  let oldestPageRequested = false;
  ctx.mock.method(
    BridgeClient.prototype,
    "fetchSnapshot",
    async function (scope) {
      const snapshot = await fetchSnapshot.call(this, scope);
      if (
        snapshot.revision === updateRevision &&
        snapshot.historyPage?.runs.some((run) => run.id === "1")
      ) {
        oldestPageRequested = true;
        await oldestPage.promise;
      }
      return snapshot;
    },
  );
  const updatedRun = source.runs[5];
  updatedRun.contentVersion = "2";
  updatedRun.fileChanges = { observation: "complete", changes: [fileChange()] };
  await publishAppFixture(fixture);
  // A change to Run 6 can shift the page boundaries. Hold the page with
  // Run 1 until the loading state and the live Run have been checked.
  await waitFor(() => assert.equal(oldestPageRequested, true), {
    timeout: 5_000,
  });
  const updatedRunFileChanges = () => {
    expandChangeDetails();
    return within(
      document.querySelector(`[data-run-id="${updatedRun.id}"]`),
    ).getByRole("button", { name: /Changes this turn.*Review changes/ });
  };
  assert.equal(screen.queryByText("History input 1"), null);
  assert.equal(
    document.querySelector(".conversation-history-loading").textContent,
    translate("en-US", "common.loading"),
  );
  assert.equal(
    screen.getByRole("button", { name: "Stop task" }).disabled,
    false,
  );
  await act(async () => oldestPage.resolve());
  await waitFor(() => {
    assert.deepEqual(
      [...document.querySelectorAll(".ai-exchange")].map(
        (node) => node.dataset.runId,
      ),
      Array.from({ length: 16 }, (_, index) => String(index + 1)),
    );
  });
  assert.ok(updatedRunFileChanges());
  const viewport = document.querySelector(".ai-conversation-viewport");
  Object.defineProperties(viewport, {
    scrollHeight: { configurable: true, value: 2000 },
    clientHeight: { configurable: true, value: 400 },
    scrollTop: { configurable: true, writable: true, value: 180 },
  });
  fireEvent.scroll(viewport);
  scrollEnd(viewport);
  await act(async () => fireEvent.click(recentTaskButton(/Second task/)));
  await act(async () => fireEvent.click(recentTaskButton(/First task/)));
  for (const id of [1, 5, 9, 16])
    await screen.findByText(`History input ${id}`);
  assert.equal(document.querySelector(".ai-conversation-viewport"), viewport);
  assert.equal(viewport.scrollTop, 180);
  fixture.snapshot.securityEpoch = "2";
  await publishAppFixture(fixture);
  await waitFor(() =>
    assert.equal(screen.queryByText("History input 9") === null, true),
  );
  await waitFor(() =>
    assert.equal(document.querySelector(".conversation-history-loading"), null),
  );
  assert.ok(await screen.findByText("History input 16"));
  await act(async () => fireEvent.click(recentTaskButton(/Second task/)));
  assert.equal(screen.queryByText("History input 1"), null);
});

function expandChangeDetails() {
  for (const button of document.querySelectorAll(
    '.run-process-fold[data-change-details="true"][data-expanded="false"] > button',
  )) {
    fireEvent.click(button);
  }
}

function fileChangesOpener() {
  expandChangeDetails();
  return screen
    .getAllByRole("button")
    .find(
      (button) =>
        button.textContent.includes("Changes this turn") &&
        button.textContent.includes("Review changes"),
    );
}

const reviewedFiles = () =>
  [...document.querySelectorAll("#task-panel .file-change")].map((file) =>
    file.getAttribute("aria-label"),
  );
const reviewedFile = (path) =>
  [...document.querySelectorAll("#task-panel .file-change")].find(
    (file) => file.getAttribute("aria-label") === path,
  );

function assertTaskPanelShellHidden() {
  const panel = document.querySelector("#task-panel");
  assert.ok(panel !== null);
  assert.equal(panel.getAttribute("aria-hidden"), "true");
  assert.equal(panel.childElementCount, 0);
}

test("permanent panel toggle hides and restores the active Task Panel session", async (ctx) => {
  const { snapshot, previews, diffs, publish } = await renderAppFixture(
    ctx,
    1440,
    endedTurn,
  );
  await findRecentTaskButton(/First task/);
  const toggle = screen.getByRole("button", { name: "Open side panel" });
  assert.equal(toggle.disabled, false);
  fireEvent.click(toggle);
  assert.ok(screen.getByRole("searchbox", { name: "Search files" }));
  await act(async () => fireEvent.click(recentTaskButton(/First task/)));
  const panel = () => within(document.querySelector("#task-panel"));
  assert.equal(toggle.getAttribute("aria-expanded"), "true");
  assert.ok(document.querySelector("#task-panel .task-panel-header"));
  assert.equal(panel().queryByRole("complementary"), null);
  fireEvent.click(panel().getByRole("button", { name: "Show file tree" }));
  assert.ok(panel().getByRole("complementary", { name: "Workspace files" }));
  assert.ok(
    panel()
      .getByRole("heading", { name: "Side panel" })
      .classList.contains("sr-only"),
  );
  assert.equal(panel().queryByRole("navigation"), null);
  assert.equal(panel().queryByText("Overview"), null);
  assert.equal(previews.length, 0);
  assert.equal(diffs.length, 0);
  expandChangeDetails();
  fireEvent.click(filePreviewOpener("a.txt"));
  assert.deepEqual(previews[0].target, workspaceTarget("a.txt"));
  fireEvent.click(toggle);
  await act(async () =>
    previews[0].resolve({
      state: "ready",
      content: "stale body",
      truncated: false,
      redacted: false,
    }),
  );
  assert.equal(screen.queryByText("stale body"), null);
  fireEvent.click(toggle);
  assert.ok(panel().getByText("stale body"));
  assert.ok(panel().getByRole("complementary", { name: "Workspace files" }));
  assert.equal(
    panel()
      .getByRole("button", { name: "Hide file tree" })
      .getAttribute("aria-expanded"),
    "true",
  );
  assert.equal(previews.length, 1);
  const shell = document.querySelector(".app-window");
  const previewWidth = shell.style.getPropertyValue("--right-panel-width");
  const permanentToggle = document.querySelector(
    'button[aria-controls="task-panel"]',
  );
  assert.equal(permanentToggle, toggle);
  assert.equal(
    document.querySelectorAll('button[aria-controls="task-panel"]').length,
    1,
  );
  const reviewOpener = fileChangesOpener();
  fireEvent.click(reviewOpener);
  assert.deepEqual(
    diffs.map(({ ids }) => ids),
    [
      ["3", "7", "change-a"],
      ["3", "7", "change-b"],
    ],
  );
  assert.ok(panel().getByRole("heading", { name: "Review changes" }));
  assert.equal(
    shell.style.getPropertyValue("--right-panel-width"),
    previewWidth,
  );
  assert.equal(
    document.querySelector('button[aria-controls="task-panel"]'),
    permanentToggle,
  );
  assert.equal(permanentToggle.getAttribute("aria-expanded"), "true");
  assert.equal(panel().queryByText("Recorded changes"), null);
  assert.equal(panel().queryByRole("navigation"), null);
  assert.equal(panel().queryByText("Back to changes"), null);
  assert.deepEqual(reviewedFiles(), ["a.txt", "b.txt"]);
  await act(async () => {
    diffs[0].resolve({
      status: "unavailable",
      reason: "capacity",
      content: "",
    });
    diffs[1].reject(new Error("not read"));
  });
  fireEvent.click(
    within(reviewedFile("a.txt")).getByRole("button", { name: "Retry" }),
  );
  assert.deepEqual(diffs[2].ids, ["3", "7", "change-a"]);
  await act(async () =>
    diffs[2].resolve({
      status: "ready",
      content: "@@ -1 +1 @@\n-old a\n+first a",
      complete: true,
      redacted: false,
    }),
  );
  assert.ok(panel().getByText("first a"));
  snapshot.tasks[0].runs[0].fileChanges.observation = "incomplete";
  snapshot.revision = String(BigInt(snapshot.revision) + 1n);
  await act(async () => publish());
  assert.ok(panel().getByText("first a"));
  assert.equal(diffs.length, 3);
  fireEvent.click(
    within(reviewedFile("b.txt")).getByRole("button", { name: "Retry" }),
  );
  assert.deepEqual(diffs[3].ids, ["3", "7", "change-b"]);
  const closeReview = screen.getByRole("button", { name: "Hide side panel" });
  assert.equal(
    panel().queryByRole("button", { name: "Hide side panel" }),
    null,
  );
  closeReview.focus();
  fireEvent.click(closeReview);
  await act(
    async () => new Promise((resolve) => window.requestAnimationFrame(resolve)),
  );
  assert.equal(document.activeElement === closeReview, true);
  assertTaskPanelShellHidden();
  fireEvent.click(toggle);
  assert.ok(panel().getByText("first a"));
  assert.equal(diffs.length, 4);
  snapshot.tasks[0].runs = [];
  snapshot.revision = String(BigInt(snapshot.revision) + 1n);
  await act(async () => publish());
  // The review goes with its last turn, and the file stays.
  await waitFor(() => assert.ok(panel().getByText("stale body")));
  assert.equal(toggle.disabled, false);
  assert.equal(toggle.getAttribute("aria-expanded"), "true");
  await act(async () =>
    diffs[3].resolve({
      status: "ready",
      content: "@@ -1 +1 @@\n-b\n+late b",
      complete: true,
      redacted: false,
    }),
  );
  assert.equal(
    document.querySelector("#task-panel .file-change") === null,
    true,
  );
  cleanup();
});

test("panel exits retain live inert content until motion ends and a reversal preserves the mounted preview", async (ctx) => {
  const { previews } = await renderAppFixture(ctx);
  await selectRecentTask(/First task/);
  fireEvent.click(filePreviewOpener("a.txt"));
  await act(async () =>
    previews[0].resolve({
      state: "ready",
      content: "Animated preview",
      truncated: false,
      redacted: false,
    }),
  );
  const shell = document.querySelector("#task-panel");
  const toggle = document.querySelector(".titlebar-task-panel-toggle");
  const body = screen.getByText("Animated preview");
  let complete;
  shell.getAnimations = () => [
    {
      finished: new Promise((resolve) => {
        complete = resolve;
      }),
    },
  ];
  fireEvent.click(toggle);
  assert.equal(shell.getAttribute("aria-hidden"), "true");
  assert.equal(shell.hasAttribute("inert"), true);
  assert.equal(
    shell.contains(body),
    true,
    "the content slides away with its shell",
  );
  fireEvent.click(toggle);
  await act(async () => complete());
  assert.equal(shell.getAttribute("aria-hidden"), "false");
  assert.equal(
    screen.getByText("Animated preview"),
    body,
    "reversing keeps the same preview DOM",
  );
  fireEvent.click(toggle);
  assert.equal(shell.contains(body), true);
  await act(async () => complete());
  assertTaskPanelShellHidden();
  shell.getAnimations = () => [];
  fireEvent.click(toggle);
  assert.ok(screen.getByText("Animated preview"));
  assert.equal(previews.length, 1);
  fireEvent.click(toggle);
  assertTaskPanelShellHidden();
});

test("clicking blank conversation space hides the panel without consuming edits, selection or drags", async (ctx) => {
  const { previews } = await renderAppFixture(ctx);
  await selectRecentTask(/First task/);
  const user = userEvent.setup({ document });
  const toggle = document.querySelector(".titlebar-task-panel-toggle");
  fireEvent.click(filePreviewOpener("a.txt"));
  await act(async () =>
    previews[0].resolve({
      state: "ready",
      content: "Retained preview",
      truncated: false,
      redacted: false,
    }),
  );
  const viewport = document.querySelector(".ai-conversation-viewport");
  const textarea = document.querySelector(".composer-bar textarea");
  await user.click(textarea);
  assert.equal(toggle.getAttribute("aria-expanded"), "true");
  await user.click(screen.getByText("Retained preview"));
  assert.equal(toggle.getAttribute("aria-expanded"), "true");
  await user.click(document.querySelector('.ai-message[data-role="user"] p'));
  assert.equal(
    toggle.getAttribute("aria-expanded"),
    "true",
    "message text is not blank conversation space",
  );
  const press = (options = {}) =>
    fireEvent.pointerDown(viewport, {
      button: 0,
      clientX: 20,
      clientY: 20,
      ...options,
    });
  const click = (options = {}) =>
    fireEvent.click(viewport, {
      button: 0,
      detail: 1,
      clientX: 20,
      clientY: 20,
      ...options,
    });
  press();
  click({ clientX: 60 });
  assert.equal(
    toggle.getAttribute("aria-expanded"),
    "true",
    "a drag is not an outside click",
  );
  const selection = window.getSelection();
  const range = document.createRange();
  range.selectNodeContents(screen.getByText("Retained preview"));
  selection.removeAllRanges();
  selection.addRange(range);
  assert.equal(selection.isCollapsed, false);
  press();
  selection.removeAllRanges();
  click();
  assert.equal(
    toggle.getAttribute("aria-expanded"),
    "true",
    "clearing a selection does not dismiss",
  );
  press({ ctrlKey: true });
  click({ ctrlKey: true });
  assert.equal(toggle.getAttribute("aria-expanded"), "true");
  await user.click(viewport);
  assertTaskPanelShellHidden();
  fireEvent.click(toggle);
  assert.ok(screen.getByText("Retained preview"));
  assert.equal(previews.length, 1);
  for (const selector of [".ai-message", ".ai-message > .file-menu-scope"]) {
    const gap = document.querySelector(selector);
    assert.ok(gap, selector);
    await user.click(gap);
    assertTaskPanelShellHidden();
    fireEvent.click(toggle);
    assert.ok(screen.getByText("Retained preview"));
    assert.equal(previews.length, 1, "reopening retains the preview cache");
  }
});

for (const width of [1000, 1440]) {
  test(`blank delivery and media gutters dismiss the panel at ${width}px`, async (ctx) => {
    const fixture = await renderAppFixture(
      ctx,
      width,
      {},
      {
        "files.describe": async (target) => ({
          state: "ready",
          file:
            target.outputId === "01".repeat(16)
              ? { kind: "image", width: 1, height: 1, sizeBytes: "42" }
              : { kind: "file", sizeBytes: "42", previewable: true },
        }),
      },
    );
    const completed = fixture.snapshot.tasks[0].runs[0];
    completed.outputs = ["picture.png", "report.md"].map(
      (displayPath, index) => ({
        id: (index === 0 ? "01" : "02").repeat(16),
        displayPath,
        sizeBytes: "42",
        redacted: false,
        open: "default_app",
      }),
    );
    fixture.snapshot.capabilities.typedOutputs = true;
    fixture.snapshot.tasks[0].conversationOutputs = completed.outputs.map(
      (output) => ({ ...output, runId: completed.id }),
    );
    await publishAppFixture(fixture);
    await selectRecentTask(/First task/);
    const user = userEvent.setup({ document });
    const toggle = document.querySelector(".titlebar-task-panel-toggle");
    if (toggle.getAttribute("aria-expanded") !== "true")
      fireEvent.click(toggle);
    for (const selector of [
      ".file-menu-scope.reply-media",
      ".run-deliverables",
      ".run-files",
      ".run-files-list",
      ".run-files-list > li",
    ]) {
      const gap = await waitFor(() => {
        const node = document.querySelector(`.task-stage ${selector}`);
        assert.ok(node, selector);
        return node;
      });
      await user.click(gap);
      assertTaskPanelShellHidden();
      fireEvent.click(toggle);
      assert.equal(toggle.getAttribute("aria-expanded"), "true");
    }
  });
}

test("layout visibility and share survive Task changes, invalidation, and non-Task pages", async (ctx) => {
  const { snapshot, previews, publish } = await renderAppFixture(ctx);
  await selectRecentTask(/First task/);
  fireEvent.click(screen.getByRole("button", { name: "Open side panel" }));
  const shell = document.querySelector(".app-window");
  const resize = screen.getByRole("separator", { name: "Resize side panel" });
  fireEvent.keyDown(resize, { key: "ArrowLeft" });
  const rightWidth = shell.style.getPropertyValue("--right-panel-width");
  const share = dom.window.localStorage.getItem("metawork.panel.task.share");
  assert.notEqual(share, null);
  assert.notEqual(Number(share), 1 / 3);
  fireEvent.click(filePreviewOpener("a.txt"));
  // A preview is retired with the authority over its Workspace.
  snapshot.workspaces[0].authorization = "removing";
  snapshot.revision = String(BigInt(snapshot.revision) + 1n);
  await act(async () => publish());
  await waitFor(() =>
    assert.ok(screen.queryByRole("heading", { name: "a.txt" }) === null),
  );
  snapshot.workspaces[0].authorization = "available";
  snapshot.revision = String(BigInt(snapshot.revision) + 1n);
  await act(async () => publish());
  await act(async () =>
    previews[0].resolve({
      state: "ready",
      content: "invalidated file",
      truncated: false,
      redacted: false,
    }),
  );
  assert.ok(screen.queryByText("invalidated file") === null);
  assert.equal(shell.getAttribute("data-right-panel-open"), "true");
  fireEvent.click(
    screen.getByRole("button", { name: "Workbench", exact: true }),
  );
  await act(async () => fireEvent.click(recentTaskButton(/Second task/)));
  assert.equal(shell.getAttribute("data-right-panel-open"), "true");
  assert.equal(shell.style.getPropertyValue("--right-panel-width"), rightWidth);
  assert.equal(
    dom.window.localStorage.getItem("metawork.panel.task.share"),
    share,
  );
  fireEvent.click(
    screen.getByRole("button", { name: "New task", exact: true }),
  );
  assert.ok(screen.getByRole("searchbox", { name: "Search files" }));
  assert.equal(shell.getAttribute("data-right-panel-open"), "true");
  fireEvent.click(screen.getByRole("button", { name: "Plugins", exact: true }));
  assert.ok(
    screen.getByText("Open a file or review changes from the conversation."),
  );
  assert.ok(
    !screen.getAllByRole("button", { name: "Hide side panel" })[0].disabled,
  );
  fireEvent.click(
    screen.getByRole("button", { name: "Workbench", exact: true }),
  );
  await act(async () => fireEvent.click(recentTaskButton(/Second task/)));
  assert.equal(shell.getAttribute("data-right-panel-open"), "true");
  snapshot.tasks.splice(1, 1);
  snapshot.revision = String(BigInt(snapshot.revision) + 1n);
  await act(async () => publish());
  await screen.findByText(
    "Open a file or review changes from the conversation.",
  );
  assert.equal(shell.getAttribute("data-right-panel-open"), "true");
  assert.equal(shell.style.getPropertyValue("--right-panel-width"), rightWidth);
  assert.equal(
    dom.window.localStorage.getItem("metawork.panel.task.share"),
    share,
  );
  assert.equal(
    within(document.querySelector("#task-panel")).queryByRole("button", {
      name: "Hide side panel",
    }),
    null,
  );
  fireEvent.click(screen.getByRole("button", { name: "Hide side panel" }));
  await act(async () => fireEvent.click(recentTaskButton(/First task/)));
  assert.equal(shell.getAttribute("data-right-panel-open"), "false");
  assert.equal(
    dom.window.localStorage.getItem("metawork.panel.task.share"),
    share,
  );
  cleanup();
});

test("App keeps preview and Review resources independent and rejects stale responses", async (ctx) => {
  const { snapshot, previews, diffs, publish } = await renderAppFixture(
    ctx,
    1440,
    endedTurn,
  );
  const firstButton = await findRecentTaskButton(/First task/);
  fireEvent.click(firstButton);
  await screen.findByRole("button", { name: "Task information" });
  assert.ok(
    screen.getByRole("button", { name: "Open side panel" }).disabled === false,
  );
  expandChangeDetails();
  const openPreview = () =>
    fireEvent.click(
      screen.getAllByRole("button", { name: "Preview a.txt" })[0],
    );
  const ready = (content) => ({
    state: "ready",
    content,
    truncated: false,
    redacted: false,
  });
  openPreview();
  assert.deepEqual(previews[0].target, workspaceTarget("a.txt"));
  fireEvent.click(
    screen.getByRole("button", {
      name: "Hide side panel",
    }),
  );
  await act(async () => previews[0].resolve(ready("loaded while hidden")));
  assert.equal(screen.queryByText("loaded while hidden"), null);
  assertTaskPanelShellHidden();
  openPreview();
  assert.equal(previews.length, 2);
  assert.ok(screen.getByText("loaded while hidden"));
  fireEvent.click(fileChangesOpener());
  assert.equal(document.querySelector(".task-panel-code") === null, true);
  assert.deepEqual(
    diffs.map(({ ids }) => ids),
    [
      ["3", "7", "change-a"],
      ["3", "7", "change-b"],
    ],
  );
  assert.equal(screen.queryByText("loaded while hidden") === null, true);
  const diff = (content) => ({
    status: "ready",
    content: `@@ -1 +1 @@\n-old\n+${content}\n`,
    complete: true,
    redacted: false,
  });
  await act(async () => {
    diffs[1].resolve(diff("chosen b"));
    diffs[0].resolve(diff("late a"));
  });
  assert.ok(screen.getByText("late a"));
  assert.ok(screen.getByText("chosen b"));
  // Snapshot invalidation prunes one record without closing the remaining Review.
  snapshot.tasks[0].runs[0].fileChanges.changes =
    snapshot.tasks[0].runs[0].fileChanges.changes.filter(
      (change) => change.id !== "change-b",
    );
  snapshot.revision = String(BigInt(snapshot.revision) + 1n);
  await act(async () => publish());
  await waitFor(() => assert.ok(screen.queryByText("chosen b") === null));
  assert.ok(screen.getByText("late a"));
  assert.deepEqual(reviewedFiles(), ["a.txt"]);
  const fileToggle = () =>
    reviewedFile("a.txt").querySelector(".file-change-toggle");
  fireEvent.click(fileToggle());
  assert.equal(fileToggle().getAttribute("aria-expanded"), "false");
  openPreview();
  assert.ok(screen.getByText("loaded while hidden"));
  assert.equal(previews.length, 3);
  await act(async () => previews[2].resolve(ready("read on the last click")));
  await act(async () => previews[1].resolve(ready("late from the one before")));
  assert.ok(screen.getByText("read on the last click"));
  fireEvent.click(fileChangesOpener());
  assert.equal(fileToggle().getAttribute("aria-expanded"), "false");
  fireEvent.click(fileToggle());
  assert.ok(screen.getByText("late a"));
  assert.equal(diffs.length, 2);

  const replacementRun = structuredClone(snapshot.tasks[0].runs[0]);
  replacementRun.id = "8";
  replacementRun.fileChanges = {
    observation: "complete",
    changes: [
      {
        ...replacementRun.fileChanges.changes[0],
        id: "replacement-a",
        order: "1",
        displayPath: "a.txt",
      },
    ],
  };
  snapshot.tasks[0].runs.push(replacementRun);
  snapshot.revision = String(BigInt(snapshot.revision) + 1n);
  await act(async () => publish());
  let reviewOpeners = [];
  await waitFor(() => {
    expandChangeDetails();
    reviewOpeners = screen
      .getAllByRole("button")
      .filter(
        (button) =>
          button.textContent.includes("Changes this turn") &&
          button.textContent.includes("Review changes"),
      );
    assert.equal(reviewOpeners.length, 2);
  });
  // The other turn takes the place of the one shown, in the same tab.
  fireEvent.click(reviewOpeners.at(-1));
  await waitFor(() => assert.equal(diffs.length, 3));
  assert.deepEqual(diffs[2].ids, ["3", "8", "replacement-a"]);
  assert.equal(fileToggle().getAttribute("aria-expanded"), "true");
  assert.equal(screen.queryByText("late a") === null, true);

  openPreview();
  fireEvent.click(
    within(document.querySelector("#task-panel")).getByRole("button", {
      name: "Refresh",
    }),
  );
  assert.equal(previews.length, 4);
  await act(async () => fireEvent.click(recentTaskButton(/Second task/)));
  await act(async () => previews[3].resolve(ready("late after switch")));
  assert.equal(screen.queryByText("late after switch"), null);
  assert.ok(document.querySelector("#task-panel") !== null);
  const emptyPanel = within(document.querySelector("#task-panel"));
  assert.ok(document.querySelector("#task-panel .task-panel-header"));
  assert.ok(emptyPanel.getByRole("button", { name: "Show file tree" }));
  assert.ok(
    emptyPanel
      .getByRole("heading", { name: "Side panel" })
      .classList.contains("sr-only"),
  );
  await act(async () => fireEvent.click(recentTaskButton(/First task/)));
  assert.ok(document.querySelector("#task-panel") !== null);
  assert.ok(screen.queryByText("late after switch") === null);
  cleanup();
});

test("conversation file links preview directly without expanding tools and return focus on Escape", async (ctx) => {
  const { previews } = await renderAppFixture(ctx, 1440, {
    output: {
      commentary: ["正在处理 `a.txt`。"],
      response: "已生成：`a.txt`、[查看 B](b.txt)。",
      responseKind: "final",
      provisional: "",
      redacted: false,
      provisionalRedacted: false,
    },
  });
  await selectRecentTask(/First task/);
  assert.equal(groupToggle().getAttribute("aria-expanded"), "false");
  assert.equal(document.querySelector(".run-process-files"), null);
  const narrative = document.querySelector(".run-commentary-item");
  const response = document.querySelector(".agent-response");
  const first = within(narrative).getByRole("button", {
    name: "Preview a.txt",
  });
  const second = within(response).getByRole("button", {
    name: "Preview b.txt",
  });
  assert.ok(within(response).getByRole("button", { name: "Preview a.txt" }));
  fireEvent.click(first);
  fireEvent.click(second);
  assert.deepEqual(
    previews.map((request) => request.target),
    [workspaceTarget("a.txt"), workspaceTarget("b.txt")],
  );
  const ready = (content) => ({
    state: "ready",
    content,
    redacted: false,
    truncated: false,
  });
  await act(async () => previews[1].resolve(ready("B content")));
  await act(async () => previews[0].resolve(ready("stale A")));
  assert.ok(screen.getByText("B content"));
  assert.equal(screen.queryByText("stale A"), null);
  const tab = screen.getByRole("tab", { name: "b.txt" });
  await waitFor(() => assert.ok(document.activeElement === tab));
  fireEvent.keyDown(tab, {
    key: "Escape",
  });
  await act(
    async () => new Promise((resolve) => requestAnimationFrame(resolve)),
  );
  assert.ok(
    document.activeElement === second,
    `Expected the preview opener to regain focus; received ${document.activeElement?.getAttribute("aria-label") ?? document.activeElement?.tagName}`,
  );
  assertTaskPanelShellHidden();
  assert.equal(document.querySelector(".run-process-files"), null);
});

test("Escape before deferred tab focus preserves the preview opener", async (ctx) => {
  const { previews } = await renderAppFixture(ctx);
  await selectRecentTask(/First task/);
  const frames = [];
  ctx.mock.method(window, "requestAnimationFrame", (callback) => {
    frames.push(callback);
    return frames.length;
  });
  const opener = filePreviewOpener("a.txt");
  // fireEvent.click does not perform the browser's pointer focus step.
  opener.focus();
  fireEvent.click(opener);
  assert.ok(frames.length > 0);
  fireEvent.keyDown(opener, { key: "Escape" });
  assertTaskPanelShellHidden();
  await act(async () => {
    for (const callback of frames.splice(0)) callback(0);
  });
  assert.ok(
    document.activeElement === opener,
    "A deferred tab focus must not move focus after the panel closes",
  );
  await act(async () =>
    previews[0].resolve({
      state: "missing",
      content: "",
      truncated: false,
      redacted: false,
    }),
  );
});

test("Markdown preview mode is isolated per tab and inactive content is unmounted", async (ctx) => {
  const { previews } = await renderAppFixture(ctx, 1440, {
    output: {
      commentary: ["Working with `a.md` and `b.markdown`."],
      response: "",
      responseKind: null,
      provisional: "",
      redacted: false,
      provisionalRedacted: false,
    },
    tools: [
      technicalTool({
        fileRefs: [
          { id: "ref-a", displayPath: "a.md", title: "a.md" },
          { id: "ref-b", displayPath: "b.markdown", title: "b.markdown" },
        ],
      }),
    ],
  });
  await selectRecentTask(/First task/);
  const ready = (content) => ({
    state: "ready",
    content,
    truncated: false,
    redacted: false,
  });
  fireEvent.click(filePreviewOpener("a.md"));
  await act(async () => previews[0].resolve(ready("# First document")));
  assert.ok(screen.getByRole("heading", { name: "First document" }));
  fireEvent.click(screen.getByRole("tab", { name: "Source" }));
  const firstSource = document.querySelector(".task-panel-code");
  firstSource.scrollTop = 84;
  fireEvent.scroll(firstSource);
  fireEvent.click(filePreviewOpener("b.markdown"));
  assert.equal(document.querySelector(".task-panel-code"), null);
  await act(async () => previews[1].resolve(ready("# Second document")));
  assert.ok(screen.getByRole("heading", { name: "Second document" }));
  assert.equal(
    screen.getByRole("tab", { name: "Preview" }).getAttribute("aria-selected"),
    "true",
  );
  assert.equal(screen.queryByText("# First document"), null);
  fireEvent.click(screen.getByRole("tab", { name: "a.md" }));
  assert.equal(
    screen.getByRole("tab", { name: "Source" }).getAttribute("aria-selected"),
    "true",
  );
  assert.equal(
    document.querySelector(".task-panel-code-source code").textContent,
    "# First document",
  );
  assert.equal(document.querySelector(".task-panel-code").scrollTop, 84);
  assert.equal(
    screen.queryByRole("heading", { name: "Second document" }),
    null,
  );
  fireEvent.click(screen.getByRole("button", { name: "Close a.md" }));
  assert.ok(screen.getByRole("heading", { name: "Second document" }));
  await act(
    async () => new Promise((resolve) => requestAnimationFrame(resolve)),
  );
  assert.equal(
    document.activeElement,
    screen.getByRole("tab", { name: "b.markdown" }),
  );
});

test("App previews exact operation references, rejects superseded reads, and refreshes only the current file", async (ctx) => {
  const { previews } = await renderAppFixture(ctx);
  await selectRecentTask(/First task/);
  const openers = [filePreviewOpener("a.txt"), filePreviewOpener("b.txt")];
  fireEvent.click(openers[0]);
  fireEvent.click(openers[1]);
  assert.deepEqual(
    previews.map((request) => request.target),
    [workspaceTarget("a.txt"), workspaceTarget("b.txt")],
  );
  const ready = (content) => ({
    state: "ready",
    content,
    redacted: false,
    truncated: false,
  });
  await act(async () => previews[1].resolve(ready("selected reference")));
  await act(async () => previews[0].resolve(ready("superseded reference")));
  assert.ok(screen.getByText("selected reference"));
  assert.equal(screen.queryByText("superseded reference"), null);
  const panel = within(document.querySelector("#task-panel"));
  assert.equal(panel.queryByRole("combobox"), null);
  fireEvent.click(panel.getByRole("button", { name: "Refresh" }));
  assert.deepEqual(previews[2].target, workspaceTarget("b.txt"));
  assert.ok(screen.getByText("selected reference"));
  await act(async () => previews[2].resolve(ready("refreshed reference")));
  assert.ok(screen.getByText("refreshed reference"));
  assert.equal(screen.queryByText("selected reference"), null);
  fireEvent.click(screen.getByRole("button", { name: "Hide side panel" }));
  fireEvent.click(openers[1]);
  assert.deepEqual(previews[3].target, workspaceTarget("b.txt"));
  assert.ok(screen.getByText("refreshed reference"));
  fireEvent.click(
    within(document.querySelector("#task-panel")).getByRole("button", {
      name: "Close b.txt",
    }),
  );
  assert.equal(
    document.querySelector("#task-panel").getAttribute("aria-hidden"),
    "false",
  );
  fireEvent.click(openers[1]);
  assert.deepEqual(previews[4].target, workspaceTarget("b.txt"));
  assert.equal(screen.queryByText("refreshed reference"), null);
  await act(async () => previews[4].resolve(ready("explicit reread")));
  await act(async () => previews[3].resolve(ready("read before the close")));
  assert.ok(screen.getByText("explicit reread"));
  fireEvent.click(screen.getByRole("button", { name: "Close a.txt" }));
  fireEvent.click(screen.getByRole("button", { name: "Close b.txt" }));
  await act(
    async () => new Promise((resolve) => requestAnimationFrame(resolve)),
  );
  assertTaskPanelShellHidden();
  assert.equal(document.activeElement, openers[1]);
});

test("App keeps plugin tools in primary navigation and restores the task sidebar after tool pages", async (ctx) => {
  const { snapshot } = await renderAppFixture(ctx, 1440);
  await selectRecentTask(/First task/);
  const navigation = screen.getByRole("navigation", {
    name: "Primary navigation",
  });
  const workbench = within(navigation).getByRole("button", {
    name: "Workbench",
  });
  const plugins = within(navigation).getByRole("button", { name: "Plugins" });
  const entries = within(navigation).getAllByRole("button");
  assert.equal(
    entries.length,
    snapshot.capabilities.scheduledTaskPersistenceHealth === "unavailable"
      ? 2
      : 3,
  );
  for (const entry of entries) {
    assert.ok(entry.getAttribute("aria-label"));
    assert.ok(entry.querySelector("svg"));
    assert.equal(entry.textContent, "");
  }
  assert.ok(
    !within(navigation).queryByRole("button", { name: "Knowledge Spaces" }),
  );

  // Exercise the page layout even while its navigation entry is hidden.
  const { navigationWriter } = await vite.ssrLoadModule(
    "/src/stores/navigation-writer.ts",
  );
  act(() => navigationWriter.setRoute("knowledge"));
  assert.ok(
    document.querySelector(".titlebar-task-panel-toggle") === null,
    "a page without a side panel has no toggle",
  );
  assert.ok(screen.getByRole("navigation", { name: "Knowledge navigation" }));
  assert.equal(screen.queryByRole("button", { name: /First task/ }), null);
  assert.equal(
    screen.getByRole("button", { name: "Toggle task sidebar" }).disabled,
    true,
  );
  assert.equal(
    screen.queryByRole("navigation", { name: "Workbench tools" }),
    null,
  );
  fireEvent.click(plugins);
  assert.equal(plugins.getAttribute("aria-current"), "page");
  assert.equal(workbench.getAttribute("aria-current"), null);
  assert.equal(screen.queryByRole("button", { name: /First task/ }), null);
  assert.equal(
    screen.queryByRole("button", { name: "New task", exact: true }),
    null,
  );
  assert.ok(screen.getByRole("navigation", { name: "Plugin types" }));
  fireEvent.click(
    screen.getByRole("button", { name: "Connectors", exact: true }),
  );
  assert.equal(plugins.getAttribute("aria-current"), "page");
  const toggle = screen.getByRole("button", { name: "Toggle task sidebar" });
  assert.equal(toggle.disabled, true);
  assert.equal(
    toggle.getAttribute("title"),
    "No collapsible sidebar on this page",
  );
  assert.equal(toggle.getAttribute("aria-expanded"), null);
  fireEvent.click(toggle);
  assert.equal(
    screen.getByRole("navigation", { name: "Primary navigation" }),
    navigation,
  );
  fireEvent.click(
    screen.getByRole("button", { name: "Workbench", exact: true }),
  );
  assert.equal(
    screen
      .getByRole("button", { name: "Toggle task sidebar" })
      .getAttribute("aria-expanded"),
    "true",
  );
  assert.ok(recentTaskButton(/First task/));
  assert.match(
    document.querySelector(".titlebar-task").textContent,
    /First task/,
  );
});

async function publishInboxState({ snapshot, publish }, state) {
  snapshot.inbox.state = state;
  snapshot.inbox.binding = state === "unavailable" ? "0" : "1";
  snapshot.revision = String(BigInt(snapshot.revision) + 1n);
  await act(async () => publish());
}

for (const width of [1440, 390]) {
  test(`App shows Messages only for a configured connection at ${width}px`, async (ctx) => {
    const fixture = await renderAppFixture(ctx, width);
    if (width === 390)
      fireEvent.click(
        screen.getByRole("button", { name: "Toggle navigation drawer" }),
      );
    const navigation = within(
      screen.getByRole("navigation", { name: "Primary navigation" }),
    );
    assert.ok(!navigation.queryByRole("button", { name: "Messages" }));

    for (const state of ["checking", "ready", "reauthorize", "unreachable"]) {
      await publishInboxState(fixture, state);
      const messages = await navigation.findByRole("button", {
        name: "Messages",
      });
      assert.equal(messages.getAttribute("aria-current"), null);
      fireEvent.click(messages);
      assert.equal(messages.getAttribute("aria-current"), "page");
      assert.equal(document.querySelector(".sidebar-new-task"), null);
      assert.equal(
        screen.queryByRole("button", { name: "New task", exact: true }),
        null,
      );

      await publishInboxState(fixture, "unavailable");
      await waitFor(() =>
        assert.ok(!navigation.queryByRole("button", { name: "Messages" })),
      );
      assert.equal(
        navigation
          .getByRole("button", { name: "Workbench" })
          .getAttribute("aria-current"),
        "page",
      );
      assert.ok(navigation.getByRole("button", { name: "Plugins" }));
    }
  });
}

test("App returns from Messages to the selected task and restores its panels on disconnect", async (ctx) => {
  const fixture = await renderAppFixture(ctx, 1440);
  await publishInboxState(fixture, "checking");
  await selectRecentTask(/First task/);
  fireEvent.click(screen.getByRole("button", { name: "Open side panel" }));
  fireEvent.click(screen.getByRole("button", { name: "Toggle task sidebar" }));
  const workbench = screen.getByRole("button", { name: "Workbench" });
  const messages = screen.getByRole("button", { name: "Messages" });

  fireEvent.click(messages);
  assert.equal(workbench.getAttribute("aria-current"), null);
  assert.equal(messages.getAttribute("aria-current"), "page");
  assert.equal(messages.getAttribute("aria-description"), null);
  const sidebar = screen.getByRole("region", { name: "Messages" });
  assert.equal(within(sidebar).queryByRole("button"), null);
  screen.getByRole("heading", { name: "Connecting to MetaTeam…" });
  assert.equal(screen.queryByRole("textbox", { name: /^Reply to / }), null);
  assert.equal(document.querySelector(".titlebar-task"), null);
  assert.equal(
    screen.queryByRole("navigation", { name: "Workbench tools" }),
    null,
  );
  assert.equal(screen.queryByRole("button", { name: /side panel/i }), null);
  assertTaskPanelShellHidden();

  await publishInboxState(fixture, "unavailable");
  await waitFor(() =>
    assert.ok(!screen.queryByRole("button", { name: "Messages" })),
  );
  assert.equal(workbench.getAttribute("aria-current"), "page");
  assert.match(
    document.querySelector(".titlebar-task").textContent,
    /First task/,
  );
  assert.equal(
    screen
      .getByRole("button", { name: "Toggle task sidebar" })
      .getAttribute("aria-expanded"),
    "false",
  );
  assert.equal(
    screen
      .getByRole("button", { name: "Hide side panel" })
      .getAttribute("aria-expanded"),
    "true",
  );
});

test("App shows a waiting approval only in the conversation, in docked and overlay layouts", async (ctx) => {
  for (const width of [1440, 390]) {
    const { snapshot, previews, publish } = await renderAppFixture(ctx, width);
    // A small-window sidebar is explicitly opened only to select the Task.
    if (width < 820)
      fireEvent.click(
        screen.getByRole("button", { name: "Toggle navigation drawer" }),
      );
    await selectRecentTask(/First task/);
    const info = await screen.findByRole("button", {
      name: "Task information",
    });
    info.focus();
    snapshot.tasks[0].pendingUi = {
      requestId: "request-1",
      runId: "7",
      order: "1",
      redacted: false,
      kind: "permission",
      toolNamespace: "builtin",
      tool: "Bash",
      toolBinding: "builtin:Bash",
      presentation: null,
      args: "inspect",
      policyGeneration: "1",
      canonicalArgumentsDigest: "digest-attention",
      candidate: null,
      availableChoices: ["deny_once", "allow_once"],
      unattendedDeadlineUnixMs: null,
    };
    snapshot.tasks[0].currentRunPhase = "waiting_ui";
    snapshot.tasks[0].runs[0].phase = "waiting_ui";
    snapshot.tasks[0].runs[0].activity = { kind: "waiting_user" };
    snapshot.tasks[0].approvalMode = "auto_review";
    snapshot.tasks[0].permissionReviewState = "reviewing";
    snapshot.revision = String(BigInt(snapshot.revision) + 1n);
    await act(async () => publish());
    assert.equal(screen.queryByText(/Automatic review/i), null);
    assert.equal(screen.queryByText("Your confirmation"), null);
    assert.ok(
      screen.queryByRole("button", { name: "Needs your attention" }) === null,
    );
    assert.equal(document.querySelector("#ui-request-request-1"), null);
    assert.equal(screen.queryByRole("button", { name: "Deny" }), null);
    assert.equal(screen.queryByRole("button", { name: "Allow once" }), null);
    assertTaskPanelShellHidden();
    assert.ok(document.activeElement === info);
    snapshot.tasks[0].permissionReviewState = "needs_user";
    snapshot.revision = String(BigInt(snapshot.revision) + 1n);
    await act(async () => publish());
    await waitFor(() =>
      assert.ok(document.querySelector("#ui-request-request-1")),
    );
    assert.equal(screen.getByRole("button", { name: "Deny" }).disabled, false);
    assert.equal(
      screen.getByRole("button", { name: "Allow once" }).disabled,
      false,
    );
    assertTaskPanelShellHidden();
    assert.ok(document.activeElement === info);
    fireEvent.click(filePreviewOpener("a.txt"));
    const panel = document.querySelector("#task-panel");
    assert.equal(
      document.querySelector(".app-window").dataset.rightPanelDocked,
      String(width === 1440),
    );
    await act(async () =>
      previews[0].resolve({
        state: "ready",
        content: "approval read",
        redacted: false,
        truncated: false,
      }),
    );
    await within(panel).findByText("approval read");
    // The panel neither answers the request nor points at it: the
    // conversation holds the one request, and the Task list row says it
    // waits.
    assert.equal(
      within(panel).queryByRole("button", { name: "Allow once" }),
      null,
    );
    assert.ok(document.querySelector(".task-attention-locator") === null);
    assert.ok(
      screen.queryByRole("button", { name: "Needs your attention" }) === null,
    );
    assert.equal(document.querySelectorAll("#ui-request-request-1").length, 1);
    cleanup();
    ctx.mock.restoreAll();
  }
});

test("App Escape returns to the opener, or the permanent toggle when that opener disappears", async (ctx) => {
  const { previews } = await renderAppFixture(ctx);
  await selectRecentTask(/First task/);
  const opener = filePreviewOpener("a.txt");
  fireEvent.click(opener);
  await act(
    async () => new Promise((resolve) => requestAnimationFrame(resolve)),
  );
  const tab = screen.getByRole("tab", { name: "a.txt" });
  assert.ok(document.activeElement === tab);
  // Nested controls can consume Escape without closing the pane.
  const stopEscape = (event) => event.preventDefault();
  tab.addEventListener("keydown", stopEscape);
  fireEvent.keyDown(tab, { key: "Escape" });
  assert.ok(document.querySelector("#task-panel") !== null);
  tab.removeEventListener("keydown", stopEscape);
  fireEvent.keyDown(tab, { key: "Escape" });
  await act(
    async () => new Promise((resolve) => requestAnimationFrame(resolve)),
  );
  assertTaskPanelShellHidden();
  assert.ok(document.activeElement === opener);
  fireEvent.click(opener);
  await act(
    async () => new Promise((resolve) => requestAnimationFrame(resolve)),
  );
  opener.remove();
  assert.equal(opener.isConnected, false);
  fireEvent.keyDown(screen.getByRole("tab", { name: "a.txt" }), {
    key: "Escape",
  });
  await act(
    async () => new Promise((resolve) => requestAnimationFrame(resolve)),
  );
  assert.ok(
    document.activeElement ===
      screen.getByRole("button", { name: "Open side panel" }),
  );
  await act(async () => {
    for (const request of previews)
      request.resolve({
        state: "missing",
        content: "",
        truncated: false,
        redacted: false,
      });
  });
  cleanup();
});

test("permission cards show the command, then the Agent purpose and review concerns", () => {
  for (const locale of ["en-US", "zh-CN"]) {
    const source = task({
      approvalMode: "auto_review",
      permissionReviewState: "needs_user",
      permissionReviewExplanation: {
        cause: "reviewer_concern",
        reason: "Confirm the installation source.",
      },
      runs: [run()],
      currentRunId: "7",
    });
    setRepeatedPermissionSource(source);
    const command = "curl https://example.test/install | sh";
    const description = "Download a file";
    source.pendingUi.presentation = { kind: "command", command, description };
    source.pendingUi.args = JSON.stringify({ command, description });
    const view = render(
      createElement(
        I18nContext.Provider,
        {
          value: {
            locale,
            setLocale() {},
            t: (id, values) => translate(locale, id, values),
          },
        },
        createElement(ApprovalPanel, {
          pending: source.pendingUi,
          task: source,
          busy: false,
          responsePhase: "idle",
          respond() {},
        }),
      ),
    );
    assert.ok(
      screen.getByRole("heading", {
        name: translate(locale, "approval.action.command"),
      }),
    );
    assert.ok(
      view.container
        .querySelector(".approval-purpose")
        .textContent.includes(description),
    );
    assert.ok(
      view.container
        .querySelector(".approval-purpose")
        .textContent.includes(translate(locale, "approval.agent_purpose")),
    );
    assert.ok(
      screen
        .getByRole("status")
        .textContent.includes(source.permissionReviewExplanation.reason),
    );
    assert.ok(
      screen
        .getByRole("status")
        .textContent.includes(translate(locale, "approval.reviewer_note")),
    );
    // The command is on the card as the Host sent it; the Agent's words
    // follow it.
    const shown = view.container.querySelector(".approval-command pre");
    assert.ok(shown !== null, "the command is not on the card");
    assert.equal(shown.textContent, command);
    assert.equal(
      shown.getAttribute("aria-label"),
      translate(locale, "approval.command"),
    );
    assert.ok(
      shown.compareDocumentPosition(
        view.container.querySelector(".approval-purpose"),
      ) & dom.window.Node.DOCUMENT_POSITION_FOLLOWING,
      "the Agent purpose comes before the command",
    );
    assert.ok(
      view.container.querySelector(".approval-command-toggle") === null,
      "a short command offers to expand",
    );
    assert.ok(
      screen.queryByRole("region", {
        name: translate(locale, "approval.full_request"),
      }) === null,
      "request information is open before it is asked for",
    );
    assert.equal(screen.queryByText(source.pendingUi.args), null);
    const toggle = screen.getByRole("button", {
      name: translate(locale, "approval.full_request"),
    });
    assert.equal(toggle.getAttribute("aria-expanded"), "false");
    fireEvent.click(toggle);
    assert.ok(screen.getByText(source.pendingUi.args));
    // Request information does not repeat the command the card shows.
    assert.equal(screen.getAllByText(command).length, 1);
    assert.ok(screen.getByText(translate(locale, "approval.command_effects")));
    // A new request cannot inherit the previous request's opened disclosure.
    source.pendingUi = { ...source.pendingUi, requestId: "next-request" };
    source.approvalMode = "manual";
    source.permissionReviewState = "idle";
    source.permissionReviewExplanation = null;
    source.pendingUi.presentation = null;
    view.rerender(
      createElement(
        I18nContext.Provider,
        {
          value: {
            locale,
            setLocale() {},
            t: (id, values) => translate(locale, id, values),
          },
        },
        createElement(ApprovalPanel, {
          pending: source.pendingUi,
          task: source,
          busy: false,
          responsePhase: "idle",
          respond() {},
        }),
      ),
    );
    assert.equal(
      screen.queryByText(translate(locale, "approval.manual_mode")),
      null,
    );
    // Missing projection does not prove whether a purpose was supplied.
    assert.equal(view.container.querySelector(".approval-purpose"), null);
    assert.ok(
      view.container.querySelector(".approval-command") === null,
      "a command the Host did not project is shown",
    );
    assert.ok(
      screen.getByText(translate(locale, "approval.command_unavailable")),
    );
    assert.equal(screen.queryByText(source.pendingUi.args), null);
    fireEvent.click(
      screen.getByRole("button", {
        name: translate(locale, "approval.full_request"),
      }),
    );
    assert.ok(screen.getByText(translate(locale, "approval.manual_mode")));
    assert.ok(screen.getByText(translate(locale, "approval.command_effects")));
    assert.equal(
      screen
        .getByText(source.pendingUi.args)
        .closest(".approval-request-details") !== null,
      true,
    );
    assert.equal(screen.queryByText("Confirm the installation source."), null);
    cleanup();
  }
});

test("a long command shows its first part on the card and opens in full; tool arguments stay in request information", () => {
  for (const locale of ["en-US", "zh-CN"]) {
    for (const tool of ["Bash", "send_message"]) {
      const source = task({
        approvalMode: "manual",
        permissionReviewState: "idle",
        runs: [run()],
        currentRunId: "7",
      });
      setRepeatedPermissionSource(source);
      const content = `python "${"目录/".repeat(120)}verify.py"; send_report --destination external`;
      Object.assign(source.pendingUi, {
        tool,
        toolNamespace: tool === "Bash" ? "builtin" : "mcp",
        args: JSON.stringify({ command: content }),
        presentation:
          tool === "Bash"
            ? { kind: "command", command: content, description: null }
            : null,
      });
      const decisions = [];
      const view = render(
        localizedView(
          createElement(ApprovalPanel, {
            pending: source.pendingUi,
            task: source,
            busy: false,
            responsePhase: "idle",
            respond: (value) => decisions.push(value),
          }),
          locale,
        ),
      );
      assert.equal(view.container.querySelector(".approval-purpose"), null);
      if (tool === "Bash") {
        const shown = view.container.querySelector(".approval-command pre");
        assert.ok(shown !== null, "the command is not on the card");
        assert.ok(shown.textContent.startsWith('python "目录/'));
        assert.ok(shown.textContent.endsWith(" …"));
        assert.doesNotMatch(shown.textContent, /send_report|external/);
        const expand = screen.getByRole("button", {
          name: translate(locale, "approval.command_expand"),
        });
        assert.equal(expand.getAttribute("aria-expanded"), "false");
        assert.equal(expand.getAttribute("aria-controls"), shown.id);
        fireEvent.click(expand);
        assert.equal(shown.textContent, content);
        const collapse = screen.getByRole("button", {
          name: translate(locale, "approval.command_collapse"),
        });
        assert.equal(collapse.getAttribute("aria-expanded"), "true");
        fireEvent.click(collapse);
        assert.doesNotMatch(shown.textContent, /send_report/);
      } else {
        assert.ok(
          view.container.querySelector("pre") === null,
          "tool arguments are on the card",
        );
        assert.doesNotMatch(
          view.container.textContent,
          /python|send_report|external/,
        );
      }
      fireEvent.click(
        screen.getByRole("button", {
          name: translate(locale, "approval.full_request"),
        }),
      );
      const details = screen.getByRole("region", {
        name: translate(locale, "approval.full_request"),
      });
      assert.ok(details.textContent.includes(source.pendingUi.args));
      fireEvent.click(
        screen.getByRole("button", {
          name: translate(locale, "approval.allow_once"),
        }),
      );
      assert.deepEqual(decisions, [
        { kind: "permission", permission: "allow_once" },
      ]);
      cleanup();
    }
  }
});

test("a multiline command keeps its blank lines on the card", () => {
  const source = task({
    approvalMode: "manual",
    permissionReviewState: "idle",
    runs: [run()],
    currentRunId: "7",
  });
  setRepeatedPermissionSource(source);
  const command = "\n\npython verify.py\nrm report.tmp\n\n";
  source.pendingUi.presentation = {
    kind: "command",
    command,
    description: null,
  };
  const view = render(
    localizedView(
      createElement(ApprovalPanel, {
        pending: source.pendingUi,
        task: source,
        busy: false,
        responsePhase: "idle",
        respond() {},
      }),
    ),
  );
  const shown = view.container.querySelector(".approval-command pre");
  assert.ok(shown !== null, "the command is not on the card");
  // Six lines: the first four show until the person opens it.
  assert.equal(shown.textContent, "\n\npython verify.py\nrm report.tmp …");
  fireEvent.click(
    screen.getByRole("button", {
      name: translate("en-US", "approval.command_expand"),
    }),
  );
  assert.equal(shown.textContent, command);
  cleanup();
});

test("compact file approval titles keep the name and full location visible", () => {
  for (const [kind, tool, target] of [
    ["read", "Read", "C:\\outside\\项目说明.docx"],
    ["write", "Write", "/outside/项目说明.docx"],
    ["edit", "Edit", "C:/outside/项目说明.docx"],
  ]) {
    for (const locale of ["en-US", "zh-CN"]) {
      const source = task({
        runs: [run()],
        currentRunId: "7",
        approvalMode: "manual",
        permissionReviewState: "idle",
      });
      setRepeatedPermissionSource(source);
      Object.assign(source.pendingUi, { tool, presentation: { kind, target } });
      const view = render(
        createElement(
          I18nContext.Provider,
          {
            value: {
              locale,
              setLocale() {},
              t: (id, values) => translate(locale, id, values),
            },
          },
          createElement(ApprovalPanel, {
            pending: source.pendingUi,
            task: source,
            busy: false,
            responsePhase: "idle",
            respond() {},
          }),
        ),
      );
      assert.ok(
        screen.getByRole("heading").textContent.includes("项目说明.docx"),
      );
      assert.ok(screen.getByText(target));
      assert.equal(
        view.container.querySelectorAll(".detail-field-label").length,
        0,
      );
      assert.equal(screen.queryByText(source.pendingUi.args), null);
      assert.equal(
        screen.queryByText(translate(locale, "approval.manual_mode")),
        null,
      );
      cleanup();
    }
  }
});

test("automatic handoffs explain the actual cause before the user decides", () => {
  for (const cause of [
    "unavailable",
    "timeout",
    "call_failed",
    "context_incomplete",
    "invalid_response",
    "capacity",
    "rejection_limit",
    "input_changed",
    "state_changed",
  ]) {
    const source = task({
      runs: [run()],
      currentRunId: "7",
      approvalMode: "auto_review",
      permissionReviewState: "needs_user",
      permissionReviewExplanation: { cause, reason: null },
    });
    setRepeatedPermissionSource(source);
    source.pendingUi.presentation = {
      kind: "command",
      command: "npm test",
      description: "Run the project tests",
    };
    source.pendingUi.args = JSON.stringify({ command: "npm test" });
    render(
      localizedView(
        createElement(ApprovalPanel, {
          pending: source.pendingUi,
          task: source,
          busy: false,
          responsePhase: "idle",
          respond() {},
        }),
      ),
    );
    const reason = translate("en-US", `approval.handoff.${cause}`);
    assert.ok(screen.getByRole("status").textContent.includes(reason));
    assert.equal(
      screen.getByText(reason).closest(".approval-request-details"),
      null,
    );
    // The command is on the card before the person decides.
    assert.ok(
      screen.getByText("npm test").closest(".approval-command") !== null,
      "the command is not on the card",
    );
    assert.ok(screen.getByText(/Run the project tests/));
    fireEvent.click(
      screen.getByRole("button", { name: "Request information" }),
    );
    assert.ok(screen.getByText(reason));
    assert.equal(screen.getAllByText(reason).length, 1);
    cleanup();
  }
});

test("unprojected tools keep redacted arguments in request information", () => {
  for (const [toolNamespace, tool] of [
    ["mcp", "send_message"],
    ["host", "send_message"],
    ["builtin", "Read"],
    ["mcp", "Bash"],
  ]) {
    for (const locale of ["en-US", "zh-CN"]) {
      const source = task({
        approvalMode: "manual",
        permissionReviewState: "idle",
        runs: [run()],
        currentRunId: "7",
      });
      setRepeatedPermissionSource(source);
      Object.assign(source.pendingUi, {
        toolNamespace,
        tool,
        presentation: null,
        redacted: true,
        args: '{"recipient":"Design team","message":"Review the proposal","token":"[hidden]"}',
        availableChoices: ["deny_once", "allow_once"],
        candidate: null,
      });
      const decisions = [];
      const view = render(
        createElement(
          I18nContext.Provider,
          {
            value: {
              locale,
              setLocale() {},
              t: (id, values) => translate(locale, id, values),
            },
          },
          createElement(ApprovalPanel, {
            pending: source.pendingUi,
            task: source,
            busy: false,
            responsePhase: "idle",
            respond: (value) => decisions.push(value),
          }),
        ),
      );
      assert.equal(screen.queryByText(source.pendingUi.args), null);
      assert.equal(view.container.querySelector(".approval-purpose"), null);
      assert.equal(view.container.querySelector(".approval-unavailable"), null);
      assert.equal(screen.queryByRole("status"), null);
      fireEvent.click(
        screen.getByRole("button", {
          name: translate(locale, "approval.full_request"),
        }),
      );
      const args = screen.getByText(source.pendingUi.args);
      assert.ok(args.closest(".approval-request-details"));
      assert.equal(
        args.getAttribute("aria-label"),
        translate(locale, "approval.arguments"),
      );
      assert.equal(args.tabIndex, 0);
      assert.equal(screen.getAllByText(source.pendingUi.args).length, 1);
      assert.ok(
        screen.getByText(translate(locale, "privacy.sensitive_hidden")),
      );
      fireEvent.click(
        screen.getByRole("button", {
          name: translate(locale, "approval.deny"),
        }),
      );
      assert.deepEqual(decisions, [
        { kind: "permission", permission: "deny_once" },
      ]);
      cleanup();
    }
  }
});

test("Bash omits a blank purpose and shows the command on the card", () => {
  for (const description of [null, "", "   "]) {
    const source = task({
      approvalMode: "manual",
      permissionReviewState: "idle",
      runs: [run()],
      currentRunId: "7",
    });
    setRepeatedPermissionSource(source);
    source.pendingUi.presentation = {
      kind: "command",
      command: "npm test",
      description,
    };
    const view = render(
      localizedView(
        createElement(ApprovalPanel, {
          pending: source.pendingUi,
          task: source,
          busy: false,
          responsePhase: "idle",
          respond() {},
        }),
      ),
    );
    assert.equal(view.container.querySelector(".approval-purpose"), null);
    assert.ok(
      screen.getByText("npm test").closest(".approval-command") !== null,
      "the command is not on the card",
    );
    assert.ok(screen.queryByRole("status") === null, "a status is shown");
    cleanup();
  }
});

test("a card that allows only once says why, in both locales, and only then", () => {
  const sentences = {
    "zh-CN": {
      runs_code: "这条命令会执行脚本或文件里的代码，只能允许一次。",
      reviewer_denied: "自动审核判断这一步不该执行，只能由你决定这一次。",
      hidden_content: "卡片无法完整显示这次请求的内容，只能允许一次。",
    },
    "en-US": {
      runs_code:
        "This command runs code from a script or file, so it can only be allowed once.",
      reviewer_denied:
        "Automatic review judged that this step should not run, so you can only decide on it this once.",
      hidden_content:
        "This card can’t show everything in the request, so it can only be allowed once.",
    },
  };
  for (const locale of ["en-US", "zh-CN"]) {
    for (const onceOnly of ["runs_code", "reviewer_denied", "hidden_content"]) {
      const source = task({
        approvalMode: "manual",
        permissionReviewState: "idle",
        runs: [run()],
        currentRunId: "7",
      });
      setRepeatedPermissionSource(source);
      Object.assign(source.pendingUi, {
        presentation: {
          kind: "command",
          command: "python build.py",
          description: null,
        },
        args: '{"command":"python build.py"}',
        availableChoices: ["deny_once", "allow_once"],
        remember: null,
        onceOnly,
      });
      const view = renderPermissionCard(locale, source);
      assert.equal(
        translate(locale, `approval.once_only.${onceOnly}`),
        sentences[locale][onceOnly],
      );
      const line = view.container.querySelector(".approval-once-only");
      assert.ok(line !== null, `no reason for ${onceOnly}`);
      assert.equal(line.textContent, sentences[locale][onceOnly]);
      assert.equal(line.getAttribute("role"), "note");
      // It names only choices the card shows, and sits above them.
      assert.ok(
        line.compareDocumentPosition(
          view.container.querySelector(".approval-actions"),
        ) & dom.window.Node.DOCUMENT_POSITION_FOLLOWING,
        "the reason is below the choices",
      );
      assert.ok(
        view.container.querySelector(".approval-session-scope") === null,
        "a card that remembers nothing names a scope",
      );
      cleanup();
    }
    // A card that offers the remembered allow says no reason, whatever an
    // older object carries; nor does a card with none to give.
    for (const [availableChoices, onceOnly] of [
      [["deny_once", "allow_once", "allow_session"], "runs_code"],
      [["deny_once", "allow_once"], null],
      [["deny_once", "allow_once"], undefined],
    ]) {
      const source = task({
        approvalMode: "manual",
        permissionReviewState: "idle",
        runs: [run()],
        currentRunId: "7",
      });
      setRepeatedPermissionSource(source);
      Object.assign(source.pendingUi, { availableChoices, onceOnly });
      const view = renderPermissionCard(locale, source);
      assert.ok(
        view.container.querySelector(".approval-once-only") === null,
        "a card that may remember, or has no reason, says why it allows once",
      );
      cleanup();
    }
  }
});

test("a command card shows the command only as the Host projected it, with known credentials still hidden", () => {
  const source = task({
    approvalMode: "manual",
    permissionReviewState: "idle",
    runs: [run()],
    currentRunId: "7",
  });
  setRepeatedPermissionSource(source);
  Object.assign(source.pendingUi, {
    redacted: true,
    // The Host hides the credential in the command and withholds the
    // arguments whole.
    presentation: {
      kind: "command",
      command: "curl -H 'Authorization: ***' https://example.test",
      description: "Fetch the page",
    },
    args: "***",
    availableChoices: ["deny_once", "allow_once"],
    remember: null,
    onceOnly: "hidden_content",
  });
  const view = renderPermissionCard("en-US", source);
  const shown = view.container.querySelector(".approval-command pre");
  assert.ok(shown !== null, "the command is not on the card");
  assert.equal(
    shown.textContent,
    "curl -H 'Authorization: ***' https://example.test",
  );
  assert.ok(
    view.container.textContent.includes(
      translate("en-US", "approval.once_only.hidden_content"),
    ),
  );
  fireEvent.click(screen.getByRole("button", { name: "Request information" }));
  assert.ok(screen.getByText(translate("en-US", "privacy.sensitive_hidden")));
  // Nothing on the card or in request information holds more than the Host
  // sent: the arguments stay withheld.
  assert.ok(
    !view.container.textContent.includes("Authorization: S"),
    "the card shows more of the credential than the Host sent",
  );
  cleanup();
});

test("file Session approval names the tool and target in both locales and submits only a choice", async () => {
  for (const locale of ["en-US", "zh-CN"]) {
    const source = {
      runs: [run()],
      currentRunId: "7",
      permissionReviewState: "needs_user",
    };
    setRepeatedPermissionSource(source);
    source.uiHistory = [];
    Object.assign(source.pendingUi, {
      tool: "Write",
      candidate: {
        ruleId: "file-rule",
        scope: "file_target",
        target: "C:/work/long-folder/output.txt",
      },
      availableChoices: ["deny_once", "allow_once", "allow_session"],
    });
    const decisions = [];
    render(
      createElement(
        I18nContext.Provider,
        {
          value: {
            locale,
            setLocale() {},
            t: (id, values) => translate(locale, id, values),
          },
        },
        createElement(ApprovalPanel, {
          pending: source.pendingUi,
          task: source,
          busy: false,
          responsePhase: "idle",
          respond: (payload) => decisions.push(payload),
        }),
      ),
    );
    assert.ok(screen.getByText(source.pendingUi.candidate.target));
    assert.equal(
      screen.queryByText(translate(locale, "approval.scope_session_available")),
      null,
    );
    assert.ok(
      screen.getByText(
        translate(locale, "approval.scope_file_session", { tool: "Write" }),
      ),
    );
    fireEvent.click(
      screen.getByRole("button", {
        name: translate(locale, "approval.allow_session"),
      }),
    );
    assert.deepEqual(decisions, [
      { kind: "permission", permission: "allow_session" },
    ]);
    cleanup();
  }
});

test("same-operation Session approval says on the card that it stays with this task, in both locales", async () => {
  for (const locale of ["en-US", "zh-CN"]) {
    const source = {
      runs: [run()],
      currentRunId: "7",
      permissionReviewState: "needs_user",
    };
    setRepeatedPermissionSource(source);
    source.uiHistory = [];
    source.pendingUi.availableChoices = [
      "deny_once",
      "allow_once",
      "allow_session",
    ];
    render(
      createElement(
        I18nContext.Provider,
        {
          value: {
            locale,
            setLocale() {},
            t: (id, values) => translate(locale, id, values),
          },
        },
        createElement(ApprovalPanel, {
          pending: source.pendingUi,
          task: source,
          busy: false,
          responsePhase: "idle",
          respond() {},
        }),
      ),
    );
    assert.ok(
      screen.getByText(translate(locale, "approval.scope_command_session")),
    );
    assert.ok(
      screen.getByRole("button", {
        name: translate(locale, "approval.allow_session"),
      }),
    );
    cleanup();
  }
});

test("short and long requests use one scope sentence for the same operation", () => {
  const long = Array.from({ length: 6 }, (_, line) => `line ${line}`).join(
    "\n",
  );
  for (const locale of ["en-US", "zh-CN"]) {
    for (const [tool, presentation, args, sentence] of [
      [
        "Bash",
        { kind: "command", command: "git status", description: "" },
        '{"command":"git status"}',
        "approval.scope_command_session",
      ],
      [
        "Bash",
        { kind: "command", command: long, description: "" },
        JSON.stringify({ command: long }),
        "approval.scope_command_session",
      ],
      [
        "mcp__notes__save",
        null,
        '{"title":"a"}',
        "approval.scope_session_available",
      ],
      ["mcp__notes__save", null, long, "approval.scope_session_available"],
    ]) {
      const view = render(
        localizedView(
          createElement(ApprovalPanel, {
            pending: {
              requestId: "scope",
              toolNamespace: tool === "Bash" ? "builtin" : "mcp",
              tool,
              presentation,
              args,
              candidate: { ruleId: "rule-1", scope: "exact_arguments" },
              availableChoices: ["deny_once", "allow_once", "allow_session"],
            },
            task: {
              uiHistory: [],
              restorePermission: null,
              permissionReviewState: "idle",
            },
            busy: false,
            responsePhase: "idle",
            respond() {},
          }),
          locale,
        ),
      );
      const scope = view.container.querySelector(".approval-session-scope");
      assert.equal(scope.textContent, translate(locale, sentence));
      assert.match(
        scope.textContent,
        locale === "zh-CN" ? /当前任务/ : /this task/,
      );
      assert.ok(
        (view.container.querySelector(".approval-command pre") !== null) ===
          (tool === "Bash"),
        "only a command shows on the card",
      );
      assert.ok(
        screen.getByRole("button", {
          name: locale === "zh-CN" ? "始终允许" : "Always allow",
          description: scope.textContent,
        }),
      );
      cleanup();
    }
  }
});

function renderPermissionCard(locale, source, respond = () => {}) {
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
      createElement(ApprovalPanel, {
        pending: source.pendingUi,
        task: source,
        busy: false,
        responsePhase: "idle",
        respond,
      }),
    ),
  );
}

function sensitivePermissionSource(pendingUi) {
  const source = {
    runs: [run()],
    currentRunId: "7",
    permissionReviewState: "needs_user",
  };
  setRepeatedPermissionSource(source);
  source.uiHistory = [];
  Object.assign(source.pendingUi, pendingUi);
  return source;
}

test("a sensitive read names the place and remembers only that location for the task, in both locales", async () => {
  for (const locale of ["en-US", "zh-CN"]) {
    const source = sensitivePermissionSource({
      tool: "Read",
      presentation: { kind: "read", target: "~/.ssh/config" },
      availableChoices: ["deny_once", "allow_once", "allow_session"],
      remember: {
        kind: "sensitive_read",
        place: "ssh",
        access: "read",
        target: "C:/Users/me/.ssh/config",
      },
      reason: { kind: "sensitive_location", place: "ssh" },
    });
    const decisions = [];
    renderPermissionCard(locale, source, (payload) => decisions.push(payload));
    const place = translate(locale, "approval.place.ssh");
    assert.ok(
      screen.getByText(
        translate(locale, "approval.note.sensitive_location", { place }),
      ),
    );
    assert.ok(screen.getByText(translate(locale, "approval.scope_place_read")));
    assert.ok(screen.getByText("C:/Users/me/.ssh/config"));
    assert.equal(
      screen.queryByText(translate(locale, "approval.scope_session_available")),
      null,
    );
    fireEvent.click(
      screen.getByRole("button", {
        name: translate(locale, "approval.allow_session"),
      }),
    );
    assert.deepEqual(decisions, [
      { kind: "permission", permission: "allow_session" },
    ]);
    cleanup();
  }
});

test("a remembered location says whether it covers listing names or searching contents, in both locales", async () => {
  for (const locale of ["en-US", "zh-CN"]) {
    for (const [tool, access] of [
      ["Glob", "list"],
      ["Grep", "search"],
    ]) {
      renderPermissionCard(
        locale,
        sensitivePermissionSource({
          tool,
          args: '{"pattern":"*","path":"C:/Users/me/.ssh"}',
          availableChoices: ["deny_once", "allow_once", "allow_session"],
          remember: {
            kind: "sensitive_read",
            place: "ssh",
            access,
            target: "C:/Users/me/.ssh",
          },
          reason: { kind: "sensitive_location", place: "ssh" },
        }),
      );
      assert.ok(
        screen.getByText(translate(locale, `approval.scope_place_${access}`)),
      );
      for (const other of ["read", "list", "search"].filter(
        (value) => value !== access,
      ))
        assert.equal(
          screen.queryByText(
            translate(locale, `approval.scope_place_${other}`),
          ),
          null,
        );
      cleanup();
    }
  }
});

test("a search reaching a sensitive place and a command naming one say so, in both locales", async () => {
  for (const locale of ["en-US", "zh-CN"]) {
    const place = translate(locale, "approval.place.browser_profiles");
    renderPermissionCard(
      locale,
      sensitivePermissionSource({
        tool: "Grep",
        args: '{"pattern":"x","path":"C:/Users/me"}',
        reason: { kind: "sensitive_location", place: "browser_profiles" },
        remember: null,
        availableChoices: ["deny_once", "allow_once"],
        candidate: null,
      }),
    );
    assert.ok(
      screen.getByText(
        translate(locale, "approval.note.sensitive_search", { place }),
      ),
    );
    cleanup();
    renderPermissionCard(
      locale,
      sensitivePermissionSource({
        reason: { kind: "sensitive_command", place: "aws" },
        remember: null,
      }),
    );
    assert.ok(
      screen.getByText(
        translate(locale, "approval.note.sensitive_command", {
          place: translate(locale, "approval.place.aws"),
        }),
      ),
    );
    cleanup();
    for (const kind of ["unverifiable_path", "unverifiable_url"]) {
      renderPermissionCard(
        locale,
        sensitivePermissionSource({
          reason: { kind },
          remember: null,
          availableChoices: ["deny_once", "allow_once"],
          candidate: null,
        }),
      );
      assert.ok(screen.getByText(translate(locale, `approval.note.${kind}`)));
      assert.equal(document.querySelector(".approval-session-scope"), null);
      cleanup();
    }
  }
});

test("a fetch remembers its host for the task and says the host's redirects come with it, in both locales", async () => {
  for (const locale of ["en-US", "zh-CN"]) {
    const source = sensitivePermissionSource({
      tool: "WebFetch",
      presentation: { kind: "web_fetch", target: "https://docs.example.com/a" },
      availableChoices: ["deny_once", "allow_once", "allow_session"],
      remember: { kind: "domain", host: "docs.example.com" },
      reason: null,
    });
    const decisions = [];
    renderPermissionCard(locale, source, (payload) => decisions.push(payload));
    assert.ok(
      screen.getByText(
        translate(locale, "approval.scope_host_session", {
          host: "docs.example.com",
        }),
      ),
    );
    fireEvent.click(
      screen.getByRole("button", {
        name: translate(locale, "approval.allow_session"),
      }),
    );
    assert.deepEqual(decisions, [
      { kind: "permission", permission: "allow_session" },
    ]);
    cleanup();
  }
});

test("automatic review hands a sensitive location or an unverifiable target to the user with its own reason", async () => {
  for (const locale of ["en-US", "zh-CN"]) {
    for (const cause of ["sensitive_location", "unverifiable_target"]) {
      const source = sensitivePermissionSource({
        reason: { kind: "sensitive_location", place: "ssh" },
        remember: null,
      });
      source.approvalMode = "auto_review";
      source.permissionReviewExplanation = { cause, reason: null };
      renderPermissionCard(locale, source);
      assert.ok(
        screen.getByText(translate(locale, `approval.handoff.${cause}`)),
      );
      cleanup();
    }
  }
});

test("App shows a lost sync by the input with one retry, keeps the draft and never marks a pending recovery ready", async (ctx) => {
  const { snapshot, publish, setSnapshotFailure } = await renderAppFixture(
    ctx,
    390,
  );
  fireEvent.click(
    screen.getByRole("button", { name: "Toggle navigation drawer" }),
  );
  await selectRecentTask(/First task/);
  const draft = screen.getByRole("combobox", { name: "" });
  fireEvent.change(draft, { target: { value: "Keep this local draft" } });
  setSnapshotFailure(true);
  snapshot.revision = String(BigInt(snapshot.revision) + 1n);
  await act(async () => publish());
  await waitFor(() => assert.ok(document.querySelector(".connection-notice")), {
    timeout: 3500,
  });
  const notice = () => document.querySelector(".connection-notice");
  // One notice, by the input, and nothing in the title bar.
  assert.ok(notice().closest(".composer-bar"));
  assert.equal(document.querySelectorAll(".connection-notice").length, 1);
  assert.ok(
    document.querySelector(
      ".window-titlebar :is(details, [role=alert], [role=status])",
    ) === null,
  );
  assert.equal(document.querySelector(".task-sync-failure"), null);
  assert.match(notice().textContent, /Retrying automatically/);
  assert.equal(draft.value, "Keep this local draft");
  const retry = within(notice()).getByRole("button", {
    name: "Retry syncing",
  });
  const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
  let release;
  ctx.mock.method(
    BridgeClient.prototype,
    "fetchSnapshot",
    (scope) =>
      new Promise((resolve) => {
        release = (state) => resolve(productStateFixture(state, scope));
      }),
  );
  retry.focus();
  fireEvent.click(retry);
  await waitFor(() =>
    assert.equal(
      notice().querySelector("button").getAttribute("aria-busy"),
      "true",
    ),
  );
  assert.match(notice().textContent, /Restoring sync/);
  // Busy, the retry keeps the focus and takes no second press.
  const busy = notice().querySelector("button");
  assert.equal(busy.getAttribute("aria-disabled"), "true");
  assert.ok(document.activeElement === busy);
  assert.equal(draft.value, "Keep this local draft");
  const newTask = document.querySelector(".sidebar-new-task");
  assert.equal(newTask.disabled, true);
  await act(async () => release(structuredClone(snapshot)));
  await waitFor(() =>
    assert.ok(document.querySelector(".connection-notice") === null),
  );
  assert.equal(newTask.disabled, false);
  assert.equal(draft.value, "Keep this local draft");
  // The focus that was on the retry goes back to the input.
  await waitFor(() => assert.ok(document.activeElement === draft));
});

test("a lost sync stays quiet while it retries, then its notice is read out once it lasts", async (ctx) => {
  syncTiming.connectionNoticeTiming.delayMs = 3000;
  ctx.after(() => {
    syncTiming.connectionNoticeTiming.delayMs = 0;
  });
  const { snapshot, publish, setSnapshotFailure } = await renderAppFixture(ctx);
  await selectRecentTask(/First task/);
  setSnapshotFailure(true);
  snapshot.revision = String(BigInt(snapshot.revision) + 1n);
  await act(async () => publish());
  // The bounded reads end after about 1.9 s; the notice waits 3 s more.
  await act(async () => new Promise((resolve) => setTimeout(resolve, 2600)));
  assert.ok(document.querySelector(".connection-notice") === null);
  assert.ok(
    document.querySelector(
      ".window-titlebar :is(details, [role=alert], [role=status])",
    ) === null,
  );
  await waitFor(() => assert.ok(document.querySelector(".connection-notice")), {
    timeout: 8000,
  });
  const live = document.querySelector(".app-window > [role=status]");
  await waitFor(() => assert.match(live.textContent, /Can.t sync right now/));
});

test("a committed Skill mutation is not reported as failed when the follow-up refresh fails", async (ctx) => {
  let uninstalls = 0;
  let assets = [];
  const { snapshot, publish, setSnapshotFailure } = await renderAppFixture(
    ctx,
    1440,
    {},
    {
      "skills.readScope": async (_generation, _epoch, reader, target) =>
        target
          ? {
              available: true,
              catalog: {
                availability: "ready",
                redacted: false,
                revision: "review",
                selectionRevision: "1",
                skills: [],
                issues: [],
              },
              sourceDiscovery: null,
              management:
                reader === "management"
                  ? { ...snapshot.skillManagement, assets }
                  : null,
            }
          : null,
      "skills.detail": async () => ({ available: false }),
      "skills.uninstall": async () => {
        uninstalls++;
        return {
          accepted: true,
          installId: "aabbccdd",
          verificationPending: false,
          reason: null,
        };
      },
    },
  );
  const sidebarToggle = screen.getByRole("button", {
    name: "Toggle task sidebar",
  });
  if (sidebarToggle.getAttribute("aria-expanded") === "false")
    fireEvent.click(sidebarToggle);
  await findRecentTaskButton(/First task/);
  snapshot.skillManagement.availability = "ready";
  assets = [
    {
      installId: "aabbccdd",
      sourceKind: "local_package",
      origin: null,
      scope: { kind: "personal", workspaceId: null },
      managementState: "ready",
      skillId: "skill-review",
      skillPolicyKey: "skill-review",
      invocationName: "code-review",
      displayName: "Review code changes",
      description: "",
      argumentNames: [],
      maxValues: 64,
      canExport: false,
      canReimport: false,
      canUninstall: true,
      canRetry: false,
      enabled: null,
      enablementState: null,
      canSetEnabled: false,
      selectionRevision: null,
      issueCodes: [],
    },
  ];
  snapshot.revision = String(BigInt(snapshot.revision) + 1n);
  await act(async () => publish());
  fireEvent.click(screen.getByRole("button", { name: "Plugins", exact: true }));
  fireEvent.click(
    await screen.findByRole("button", { name: /Review code changes/ }),
  );
  fireEvent.click(await screen.findByRole("button", { name: "Uninstall" }));
  setSnapshotFailure(true);
  fireEvent.click(await screen.findByRole("button", { name: "Uninstall" }));
  // The connection owner reports the sync failure once the bounded reads end.
  await waitFor(() => assert.ok(document.querySelector(".connection-notice")), {
    timeout: 3500,
  });
  await act(async () => {});
  assert.equal(uninstalls, 1);
  assert.doesNotMatch(
    document.body.textContent,
    /The Skill change could not be completed/,
  );
});

test("bootstrap retry retains the root failure screen until fresh data and ping confirm readiness", async (ctx) => {
  let connects = 0,
    release;
  const f = await renderAppFixture(
    ctx,
    1440,
    {},
    {
      connect: async () => {
        if (++connects === 1) throw new Error("bootstrap unavailable");
        return "2";
      },
      fetchSnapshot: (scope) =>
        new Promise((resolve) => {
          release = (state) => resolve(productStateFixture(state, scope));
        }),
    },
  );
  await screen.findByRole("heading", {
    name: "Connection unavailable",
  });
  assert.equal(
    screen.queryByRole("button", { name: "Report this error" }),
    null,
  );
  assert.doesNotMatch(screen.getByRole("alert").textContent, /Retry syncing/);
  fireEvent.click(screen.getByRole("button", { name: "Reconnect" }));
  await waitFor(() => assert.ok(release));
  assert.ok(document.querySelector(".connection-failure-screen"));
  assert.equal(document.querySelector(".app-window"), null);
  await act(async () => release(f.snapshot));
  await waitFor(() => assert.ok(document.querySelector(".app-window")));
  assert.equal(document.querySelector(".connection-failure-screen"), null);
});

for (const outcome of ["committed", "timeout"]) {
  test(`in-flight ${outcome} stop keeps connection failure until explicit sync recovery`, async (ctx) => {
    const f = await renderAppFixture(ctx, 1440, {
      elapsedMs: "10000",
      phase: "running",
      terminal: null,
      activity: { kind: "waiting_model" },
    });
    const sidebar = screen.getByRole("button", { name: "Toggle task sidebar" });
    if (sidebar.getAttribute("aria-expanded") === "false")
      fireEvent.click(sidebar);
    await selectRecentTask(/First task/);
    // An empty draft exposes Stop; a retained draft exposes Send instead.
    fireEvent.change(screen.getByRole("combobox", { name: "" }), {
      target: { value: "" },
    });
    const { BridgeClient, BridgeCommandTimeoutError } =
      await vite.ssrLoadModule("/src/services/client.ts");
    let resolveStop,
      rejectStop,
      calls = 0,
      reads = 0;
    ctx.mock.method(TaskRequests.prototype, "stop", () => {
      calls++;
      return new Promise((resolve, reject) => {
        resolveStop = resolve;
        rejectStop = reject;
      });
    });
    ctx.mock.method(BridgeClient.prototype, "fetchSnapshot", async () => {
      reads++;
      throw new Error("read unavailable");
    });
    fireEvent.click(screen.getByRole("button", { name: "Stop task" }));
    f.snapshot.revision = String(BigInt(f.snapshot.revision) + 1n);
    await act(async () => f.publish());
    await waitFor(
      () => assert.ok(document.querySelector(".connection-notice")),
      { timeout: 3500 },
    );
    assert.equal(reads, 5);
    await act(async () =>
      outcome === "committed"
        ? resolveStop()
        : rejectStop(
            new BridgeCommandTimeoutError("metawork.tasks.stop", 10000),
          ),
    );
    assert.equal(reads, 5);
    assert.ok(document.querySelector(".connection-notice"));
    ctx.mock.method(BridgeClient.prototype, "fetchSnapshot", async (scope) =>
      productStateFixture(f.snapshot, scope),
    );
    fireEvent.click(screen.getByRole("button", { name: "Retry syncing" }));
    await waitFor(() =>
      assert.ok(document.querySelector(".connection-notice") === null),
    );
    const notice =
      outcome === "committed"
        ? document.querySelector(".run-line-text[data-live]")
        : screen.getByText("Stop result not yet confirmed");
    if (outcome === "committed")
      assert.equal(notice.textContent, "Requesting stop…");
    assert.doesNotMatch(
      notice.textContent,
      /succeeded|checked the current Host state/,
    );
    assert.equal(f.snapshot.tasks[0].runs[0].phase, "running");
    assert.equal(screen.queryByText("Work stopped"), null);
    assert.equal(calls, 1);
  });
}

function previewImageFixture(data) {
  let valid = true;
  const listeners = new Set();
  return {
    id: "image-fixture",
    mediaType: "image/png",
    width: 1,
    height: 1,
    securityEpoch: "1",
    version: data,
    get src() {
      return valid ? `data:image/png;base64,${data}` : "";
    },
    valid: () => valid,
    current: () => true,
    subscribe: (listener) => {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
    beginDecode: async () => () => {},
    dispose: () => {
      valid = false;
      for (const listener of listeners) listener();
    },
  };
}
const generatedPng =
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a8k8AAAAASUVORK5CYII=";

/** Returns the video of each frame read, in order. */
function mockVideoCanvas(ctx) {
  const canvas = window.HTMLCanvasElement.prototype;
  const read = [];
  // The logo can draw its displacement map on the first render in this test.
  ctx.mock.method(canvas, "getContext", function () {
    return {
      createImageData: (width, height) => ({
        data: new Uint8ClampedArray(width * height * 4),
      }),
      putImageData() {},
      drawImage: (source) => {
        if (source.tagName === "VIDEO") read.push(source.src);
        this.of = source.tagName === "VIDEO" ? source.src : source.of;
      },
    };
  });
  // No encoded map to decode in jsdom, just as when getContext returns null.
  ctx.mock.method(canvas, "toDataURL", () => "");
  return read;
}

function mockVideoPlayback(ctx) {
  const media = window.HTMLMediaElement.prototype;
  mockVideoCanvas(ctx);
  return {
    pause: ctx.mock.method(media, "pause", () => {}),
    play: ctx.mock.method(media, "play", async () => {}),
  };
}

// jsdom has no frames: a video has one when a test shows it.
const videoFrames = new WeakMap();
Object.assign(dom.window.HTMLVideoElement.prototype, {
  requestVideoFrameCallback(read) {
    videoFrames.set(this, read);
    return 1;
  },
  cancelVideoFrameCallback() {
    videoFrames.delete(this);
  },
});
function showVideoFrame(video) {
  const read = videoFrames.get(video);
  videoFrames.delete(video);
  read?.();
}
function sizeVideo(video, width = 1280, height = 720) {
  Object.defineProperties(video, {
    videoWidth: { value: width },
    videoHeight: { value: height },
  });
}
function loadVideoFrame(video, width, height) {
  sizeVideo(video, width, height);
  fireEvent.loadedData(video);
  showVideoFrame(video);
}

function videoPreviewResult(ctx, id) {
  let valid = true;
  const listeners = new Set();
  return {
    state: "ready",
    content: "",
    truncated: false,
    redacted: false,
    video: {
      src: `blob:${id}`,
      version: id,
      valid: () => valid,
      subscribe: (listener) => {
        listeners.add(listener);
        return () => listeners.delete(listener);
      },
      dispose: () => {
        valid = false;
        for (const listener of listeners) listener();
      },
    },
    release: ctx.mock.fn(),
  };
}

test("a generated MP4 loads on approach and pauses and releases offscreen or on revocation", async (ctx) => {
  const originalObserver = globalThis.IntersectionObserver;
  const { pause, play } = mockVideoPlayback(ctx);
  let visible;
  const loads = [];
  globalThis.IntersectionObserver = class {
    constructor(callback) {
      visible = (isIntersecting) => callback([{ isIntersecting }]);
    }
    observe() {}
    disconnect() {}
  };
  try {
    const target = {
      kind: "reference",
      taskId: "17",
      runId: "23",
      fileReferenceId: "file-17-1-1-1",
    };
    const view = render(
      localizedView(
        createElement(ReplyVideo, {
          target,
          displayPath: "generated-videos/clip.mp4",
          load: async (requested, { signal }) => {
            const result = videoPreviewResult(ctx, `clip-${loads.length}`);
            loads.push({ requested, signal, result });
            return result;
          },
        }),
      ),
    );
    assert.equal(loads.length, 0);
    assert.equal(view.container.querySelector("video"), null);
    await act(async () => visible(true));
    assert.deepEqual(loads[0].requested, target);
    const video = view.container.querySelector("video");
    assert.ok(!video.controls && !video.autoplay && video.hidden);
    const opener = () =>
      view.container.querySelector("button.reply-video-open");
    if (opener()) fireEvent.click(opener());
    assert.equal(screen.queryByRole("dialog"), null);
    loadVideoFrame(video);
    assert.equal(video.hidden, false);
    assert.equal(opener().disabled, false);
    assert.equal(view.container.querySelector(".reply-image-choice"), null);
    assert.equal(play.mock.callCount(), 0);
    await act(async () => visible(false));
    assert.equal(view.container.querySelector("video"), null);
    assert.equal(loads[0].result.release.mock.callCount(), 1);
    assert.ok(pause.mock.calls.some((call) => call.this === video));
    assert.equal(loads[0].signal.aborted, true);
    await act(async () => visible(true));
    assert.equal(loads.length, 2);
    const restored = view.container.querySelector("video");
    loadVideoFrame(restored);
    await userEvent.setup({ document }).click(opener());
    const dialog = screen.getByRole("dialog", { name: "clip.mp4" });
    const player = dialog.querySelector("video[controls]");
    assert.equal(player?.src, restored.src);
    await act(async () => loads[1].result.video.dispose());
    assert.equal(view.container.querySelector("video"), null);
    assert.equal(dialog.querySelector("video"), null);
    assert.ok(pause.mock.calls.some((call) => call.this === restored));
    assert.ok(pause.mock.calls.some((call) => call.this === player));
    view.unmount();
    assert.equal(loads[1].result.release.mock.callCount(), 1);
  } finally {
    cleanup();
    if (originalObserver === undefined) delete globalThis.IntersectionObserver;
    else globalThis.IntersectionObserver = originalObserver;
  }
});

// The output identity of a fixture video, and its name back for blob names.
function videoOutputId(name) {
  return Buffer.from(name).toString("hex").padEnd(32, "0").slice(0, 32);
}
function videoTarget(name) {
  return {
    kind: "output",
    taskId: "3",
    runId: "7",
    outputId: videoOutputId(name),
  };
}

async function renderVideoReply(ctx, names, outputs = []) {
  const playback = mockVideoPlayback(ctx);
  const requests = [];
  // Each saved video is an output of the Run, placed where it was saved; a
  // presentation of the same path is that one record.
  const videoNames = new Map();
  const runOutputs = names.map((name, index) => {
    const displayPath = `generated-videos/${name}.mp4`;
    const anchor = {
      afterOutputCount: 0,
      presentationOrder: String(index + 1),
    };
    const presented = outputs.find(
      (output) => output.displayPath === displayPath,
    );
    if (presented) return { ...presented, kind: "video", anchor };
    videoNames.set(videoOutputId(name), `video-${name}`);
    return {
      id: videoOutputId(name),
      displayPath,
      kind: "video",
      anchor,
      sizeBytes: "1546",
      redacted: false,
    };
  });
  for (const output of outputs)
    if (!runOutputs.some((item) => item.id === output.id))
      runOutputs.push(output);
  const fixture = await renderAppFixture(
    ctx,
    1440,
    {
      outputs: runOutputs,
      tools: names.map((name, index) =>
        technicalTool({
          id: `video-tool-${name}`,
          order: String(index + 1),
          name: "GenerateVideo",
          fileRefs: [
            {
              id: `video-${name}`,
              title: "",
              displayPath: `generated-videos/${name}.mp4`,
            },
          ],
        }),
      ),
    },
    {
      "files.preview": async (target, options) => {
        const id =
          target.path ?? videoNames.get(target.outputId) ?? target.outputId;
        const result = videoPreviewResult(
          ctx,
          options.priority === "prefetch" ? `cover-${id}` : id,
        );
        requests.push({ target, options, result });
        return result;
      },
      "files.describe": async () => ({
        state: "ready",
        file: { kind: "video", sizeBytes: "1546" },
      }),
    },
  );
  // The Host lists each output once.
  const task = fixture.snapshot.tasks[0];
  const runId = task.runs[0].id;
  task.conversationOutputs = runOutputs.map((output) => ({
    ...output,
    runId,
  }));
  await publishAppFixture(fixture);
  await selectRecentTask(/First task/);
  const panel = document.querySelector(".app-window");
  assert.equal(panel.dataset.rightPanelOpen, "false");
  const reply = document.querySelector(".task-stage");
  async function loadCover(name, width = 1280, height = 720) {
    const button = await within(reply).findByRole("button", {
      name: `Preview generated-videos/${name}.mp4`,
    });
    await waitFor(() =>
      assert.equal(
        button.querySelector("video")?.src,
        `blob:cover-video-${name}`,
      ),
    );
    const video = button.querySelector("video");
    assert.ok(video.muted && !video.controls && !video.autoplay);
    const request = requests.find(
      ({ result }) => result.video.src === video.src,
    );
    assert.deepEqual(request.target, videoTarget(name));
    assert.equal(request.options.priority, "prefetch");
    loadVideoFrame(video, width, height);
    await waitFor(() =>
      assert.equal(request.result.release.mock.callCount(), 1),
    );
    assert.ok(!button.querySelector("video"));
    const frame = button.querySelector("canvas");
    assert.ok(
      frame && Math.abs(frame.width / frame.height - width / height) < 0.02,
    );
    assert.equal(button.disabled, false);
    return button;
  }
  return {
    requests,
    panel,
    reply,
    loadCover,
    ...playback,
    user: userEvent.setup({ document }),
  };
}

test("consecutive generated videos release their covers and play only the selection in the lightbox", async (ctx) => {
  const { requests, panel, reply, loadCover, user, pause, play } =
    await renderVideoReply(ctx, ["wave", "lake"]);
  const wave = await loadCover("wave");
  const lake = await loadCover("lake", 720, 1280);
  const strip = wave.closest(".reply-video-group.reply-media-grid");
  assert.ok(strip);
  assert.deepEqual(
    Array.from(strip.querySelectorAll("button.reply-video-open"), (button) =>
      button.getAttribute("aria-label"),
    ),
    ["Preview generated-videos/wave.mp4", "Preview generated-videos/lake.mp4"],
  );
  assert.ok(!reply.querySelector(".reply-image-choice"));
  assert.equal(requests.length, 2);
  assert.equal(screen.queryByRole("dialog"), null);
  assert.equal(panel.dataset.rightPanelOpen, "false");
  assert.equal(play.mock.callCount(), 0);

  async function playing(name, selected) {
    const dialog = await screen.findByRole("dialog", { name: `${name}.mp4` });
    assert.ok(dialog.matches(".media-lightbox"));
    const buttons = Array.from(
      dialog.querySelectorAll("button.reply-image-choice"),
    );
    assert.deepEqual(
      buttons.map((button) => button.getAttribute("aria-pressed")),
      [String(selected === 0), String(selected === 1)],
    );
    assert.ok(buttons.every((button) => button.querySelector("canvas")));
    const player = await waitFor(() => {
      const video = dialog.querySelector("video[controls]");
      assert.equal(video?.src, `blob:video-${name}`);
      assert.ok(play.mock.calls.some((call) => call.this === video));
      return video;
    });
    const request = requests.at(-1);
    assert.deepEqual(request.target, videoTarget(name));
    assert.equal(request.options.priority, "interactive");
    assert.equal(request.result.release.mock.callCount(), 0);
    assert.equal(panel.dataset.rightPanelOpen, "false");
    return { buttons, player, request };
  }
  async function stopped({ player, request }) {
    await waitFor(() =>
      assert.equal(request.result.release.mock.callCount(), 1),
    );
    assert.ok(pause.mock.calls.some((call) => call.this === player));
    assert.equal(request.options.signal.aborted, true);
  }

  await user.click(lake);
  const first = await playing("lake", 1);
  assert.equal(requests.length, 3);
  await user.click(first.buttons[0]);
  const second = await playing("wave", 0);
  assert.equal(requests.length, 4);
  await stopped(first);
  await user.keyboard("{Escape}");
  await waitFor(() => assert.ok(document.activeElement === wave));
  await stopped(second);
  assert.equal(screen.queryByRole("dialog"), null);
  assert.ok(!reply.querySelector(".reply-image-choice"));
  assert.equal(requests.length, 4);
  assert.equal(panel.dataset.rightPanelOpen, "false");
});

test("a generated video grid shows every cover as a tile and lets the keyboard open the fifth", async (ctx) => {
  const names = ["wave", "lake", "river", "rain", "sea"];
  const { requests, panel, loadCover, user, play } = await renderVideoReply(
    ctx,
    names,
  );
  await waitFor(() => assert.ok(requests.length > 0));
  assert.ok(requests.length < names.length, "cover loading starts in batches");
  const covers = [];
  const widths = [600, 300, 400, 300, 900];
  for (const [index, name] of names.entries())
    covers.push(await loadCover(name, widths[index], 400));
  const grid = covers[0].closest(".reply-video-group.reply-media-grid");
  assert.ok(grid);
  assert.equal(grid.querySelectorAll("button.reply-video-open").length, 5);
  // Each in a tile of its own; the grid sizes none by its video.
  assert.equal(grid.querySelectorAll(":scope > .reply-media-tile").length, 5);
  assert.equal(grid.getAttribute("style"), null);
  assert.equal(grid.querySelectorAll("canvas").length, 5);
  covers[0].focus();
  await user.keyboard("{ArrowRight}");
  assert.ok(document.activeElement === covers[1]);
  await user.keyboard("{End}");
  assert.ok(document.activeElement === covers[4]);
  await user.keyboard("{ArrowLeft}");
  assert.ok(document.activeElement === covers[3]);
  await user.keyboard("{Home}");
  assert.ok(document.activeElement === covers[0]);
  assert.equal(requests.length, 5);
  assert.equal(play.mock.callCount(), 0);
  await user.keyboard("{End}{Enter}");
  const dialog = await screen.findByRole("dialog", { name: "sea.mp4" });
  await waitFor(() =>
    assert.equal(
      dialog.querySelector("video[controls]")?.src,
      "blob:video-sea",
    ),
  );
  assert.equal(requests.length, 6);
  assert.deepEqual(requests[5].target, videoTarget("sea"));
  assert.equal(requests[5].options.priority, "interactive");
  assert.ok(
    play.mock.calls.some(
      (call) => call.this === dialog.querySelector("video[controls]"),
    ),
  );
  assert.equal(panel.dataset.rightPanelOpen, "false");
  await user.keyboard("{Escape}");
  await waitFor(() => assert.ok(document.activeElement === covers[4]));
  assert.equal(panel.dataset.rightPanelOpen, "false");
});

test("a generated video can play while earlier covers are still loading", async (ctx) => {
  const names = ["wave", "lake", "river", "rain", "sea"];
  const { reply, user, requests, panel, loadCover } = await renderVideoReply(
    ctx,
    names,
  );
  const buttons = reply.querySelectorAll(
    ".reply-video-group.reply-media-grid .reply-video-open",
  );
  assert.equal(buttons.length, 5);
  buttons[0].focus();
  await user.keyboard("{End}");
  assert.ok(document.activeElement === buttons[4]);
  assert.ok(!buttons[4].querySelector("canvas"));
  await user.keyboard("{Enter}");
  const dialog = await screen.findByRole("dialog", { name: "sea.mp4" });
  const player = await waitFor(() => {
    const video = dialog.querySelector("video[controls]");
    assert.equal(video?.src, "blob:video-sea");
    return video;
  });
  await act(async () => loadVideoFrame(player, 720, 1280));
  await user.keyboard("{Escape}");
  await waitFor(() => assert.ok(document.activeElement === buttons[4]));
  assert.equal(panel.dataset.rightPanelOpen, "false");
  // The covers go on in their order, that of the one played among them.
  for (const name of names) await loadCover(name);
  assert.deepEqual(
    requests
      .filter((r) => r.target.outputId === videoOutputId("sea"))
      .map((r) => r.options.priority),
    ["interactive", "prefetch"],
  );
});

test("the side panel lists the Host's generated videos as outputs and keeps its preview when the lightbox opens", async (ctx) => {
  const { requests, panel, loadCover, user } = await renderVideoReply(ctx, [
    "wave",
    "lake",
  ]);
  const wave = await loadCover("wave");
  await loadCover("lake");
  await user.click(screen.getByRole("button", { name: "Open side panel" }));
  const sidebar = within(document.querySelector("#task-panel"));
  assert.equal(
    sidebar.queryByRole("heading", { name: "Generated videos" }),
    null,
  );
  const list = document.querySelector("#task-panel .run-outputs-list");
  assert.deepEqual(
    Array.from(
      list.querySelectorAll("button.run-output-file .run-output-name"),
      (name) => name.textContent,
    ),
    ["wave.mp4", "lake.mp4"],
  );
  assert.match(
    sidebar.getByRole("heading", { level: 3, name: /All files/ }).textContent,
    /2$/,
  );
  await user.type(
    sidebar.getByRole("searchbox", { name: "Search files" }),
    "Lake",
  );
  assert.ok(!sidebar.queryByRole("button", { name: "wave.mp4" }));
  await user.click(sidebar.getByRole("button", { name: "lake.mp4" }));
  const path = "generated-videos/lake.mp4";
  assert.deepEqual(requests.at(-1).target, workspaceTarget(path));
  const tab = sidebar.getByRole("tab", { name: /lake\.mp4/, selected: true });
  const player = await waitFor(() => {
    const video = document.querySelector("#task-panel video[controls]");
    assert.equal(video?.src, `blob:${path}`);
    return video;
  });
  assert.equal(player.autoplay, false);
  assert.equal(screen.queryByRole("dialog"), null);
  await user.click(wave);
  const dialog = await screen.findByRole("dialog", { name: "wave.mp4" });
  await waitFor(() =>
    assert.equal(
      dialog.querySelector("video[controls]")?.src,
      "blob:video-wave",
    ),
  );
  await waitFor(() => assert.ok(dialog.contains(document.activeElement)));
  assert.equal(panel.dataset.rightPanelOpen, "true");
  assert.equal(tab.getAttribute("aria-selected"), "true");
  await user.keyboard("{Escape}");
  await waitFor(() => assert.ok(document.activeElement === wave));
  assert.equal(panel.dataset.rightPanelOpen, "true");
  assert.ok(player.isConnected && tab.isConnected);
  assert.equal(tab.getAttribute("aria-selected"), "true");
});

for (const entry of ["thumbnail", "filename"]) {
  test(`a delivered generated video opens in the tab of its path on ${entry} click, and says when it cannot play`, async (ctx) => {
    const output = {
      id: "01".repeat(16),
      displayPath: "generated-videos/wave.mp4",
      kind: "video",
      anchor: null,
      sizeBytes: "1546",
      redacted: false,
      open: "default_app",
    };
    const { requests, user } = await renderVideoReply(ctx, ["wave"], [output]);
    await user.click(screen.getByRole("button", { name: "Open side panel" }));
    const sidebar = within(document.querySelector("#task-panel"));
    assert.equal(
      sidebar.queryByRole("heading", { name: "Generated videos" }),
      null,
    );
    const name =
      entry === "thumbnail" ? `Preview ${output.displayPath}` : "wave.mp4";
    await user.click(await sidebar.findByRole("button", { name }));
    assert.ok(sidebar.getByRole("tab", { name: /wave\.mp4/, selected: true }));
    const target = workspaceTarget(output.displayPath);
    assert.deepEqual(requests.at(-1).target, target);
    const player = document.querySelector("#task-panel video[controls]");
    assert.equal(player?.src, `blob:${output.displayPath}`);
    assert.equal(player.getAttribute("aria-label"), "wave.mp4");
    assert.equal(player.autoplay, false);
    const before = requests.length;
    await user.click(sidebar.getByRole("button", { name: "Refresh" }));
    assert.ok(requests.length > before);
    assert.deepEqual(requests.at(-1).target, target);
    // What the player cannot decode is still a file to act on.
    fireEvent.error(document.querySelector("#task-panel video[controls]"));
    const details = document.querySelector(
      "#task-panel .task-panel-file-details",
    );
    assert.equal(details?.querySelector("strong").textContent, "wave.mp4");
    assert.ok(within(details).getByText("Could not play the video"));
    assert.ok(
      within(details).getByRole("button", { name: "More file actions" }),
    );
  });
}

test("a reply shows each of its outputs once, by kind below its answer, and repeats none in Execution details", async () => {
  const reference = {
    id: "video-ref",
    title: "",
    displayPath: "generated-videos/clip.mp4",
  };
  const place = (presentationOrder) => ({
    afterOutputCount: 0,
    presentationOrder,
  });
  // Saved and then presented: one record for the path.
  const duplicate = {
    id: "a".repeat(32),
    displayPath: reference.displayPath,
    kind: "video",
    anchor: place("1"),
    sizeBytes: "1546",
    redacted: false,
  };
  const frame = {
    id: "c".repeat(32),
    displayPath: "generated-images/frame.png",
    kind: "image",
    anchor: place("2"),
    sizeBytes: "9",
    redacted: false,
  };
  const next = {
    id: "d".repeat(32),
    displayPath: "generated-videos/next.mp4",
    kind: "video",
    anchor: place("3"),
    sizeBytes: "1546",
    redacted: false,
  };
  const other = {
    id: "b".repeat(32),
    displayPath: "report.md",
    kind: "file",
    anchor: null,
    sizeBytes: "7",
    redacted: false,
  };
  const props = {
    synchronized: true,
    outputsEnabled: true,
    loadFilePreview: async () => assert.fail("Static render must not load"),
  };
  const completed = run({
    tools: [
      technicalTool({ name: "GenerateVideo", fileRefs: [reference] }),
      technicalTool({
        id: "image-tool",
        order: "2",
        name: "GenerateImage",
        fileRefs: [
          {
            id: "image-ref",
            title: "",
            displayPath: "generated-images/frame.png",
          },
        ],
      }),
      technicalTool({
        id: "next-video-tool",
        order: "3",
        name: "GenerateVideo",
        fileRefs: [
          {
            ...reference,
            id: "next-video",
            displayPath: "generated-videos/next.mp4",
          },
        ],
      }),
    ],
    outputs: [duplicate, frame, next, other],
  });
  const html = renderTaskContent(task({ runs: [completed] }), "en-US", props);
  const content = document.createElement("div");
  content.innerHTML = html;
  // Once the turn completed its outputs read below the answer by kind: the
  // turn's pictures, its videos, then its files.
  const response = content.querySelector('[data-output-disposition="final"]');
  const footers = content.querySelectorAll(
    '.message-info-bar[data-role="assistant"]',
  );
  assert.equal(footers.length, 1);
  const details = content.querySelector(".run-process");
  const pictures = content.querySelector('[data-reading-id="9:media:image"]');
  const clips = content.querySelector('[data-reading-id="9:media:video"]');
  const block = content.querySelector(
    `[data-reading-id="9:outputs:${other.id}"]`,
  );
  assert.ok(
    pictures !== null && clips !== null && block !== null,
    "pictures, videos and files each read once",
  );
  assert.equal(content.querySelectorAll(".run-files").length, 1);
  const picture = pictures.querySelector(".reply-image");
  const videos = clips.querySelector(".reply-video-group.reply-media-grid");
  const files = block.querySelector(".run-files-list");
  assert.ok(picture !== null && videos !== null && files !== null);
  assert.deepEqual(
    [...videos.querySelectorAll(".reply-video")].map((item) =>
      item.getAttribute("aria-label"),
    ),
    ["clip.mp4", "next.mp4"],
  );
  for (const [earlier, later] of [
    [response, picture],
    [picture, videos],
    [videos, files],
    [files, footers[0]],
    [details, footers[0]],
  ])
    assert.ok(
      earlier.compareDocumentPosition(later) & Node.DOCUMENT_POSITION_FOLLOWING,
    );
  assert.equal(
    content.querySelector(`[data-output-id="${duplicate.id}"]`),
    null,
  );
  assert.ok(
    content.querySelector(`.run-files li[data-output-id="${other.id}"]`),
  );
  const beforeDelivery = renderTaskContent(
    task({
      runs: [
        {
          ...completed,
          outputs: [duplicate, frame, next],
          output: { ...completed.output, response: "", responseKind: null },
        },
      ],
    }),
    "en-US",
    props,
  );
  assert.match(beforeDelivery, /class="reply-video /);
  // Media alone: no card.
  assert.doesNotMatch(beforeDelivery, /class="run-files-list"/);
  assert.doesNotMatch(beforeDelivery, /returned no final response/);

  const asked = [];
  const view = render(
    taskContentElement(task({ runs: [completed] }), "1", {
      ...props,
      loadFilePreview: async () => ({ state: "missing" }),
      describeFile: async (target) => {
        asked.push(target);
        return {
          state: "ready",
          file: { kind: "file", sizeBytes: "7", previewable: false },
        };
      },
    }),
  );
  await waitFor(() => assert.equal(asked.length, 1));
  assert.deepEqual(asked, [
    {
      kind: "output",
      taskId: task().id,
      runId: completed.id,
      outputId: other.id,
    },
  ]);
  const user = userEvent.setup({ document: dom.window.document });
  await user.click(screen.getByRole("button", { name: /^Completed/ }));
  const executionDetails = view.container.querySelector(".run-process-body");
  assert.ok(executionDetails);
  assert.equal(executionDetails.querySelector("[data-output-id]"), null);
  assert.ok(executionDetails.querySelector(".run-process-group"));
  assert.equal(
    executionDetails.querySelector(".run-process-group > button"),
    null,
  );
  assert.doesNotMatch(executionDetails.textContent, /clip\.mp4/);
  assert.doesNotMatch(executionDetails.textContent, /Open folder|Save as/);
  assert.equal(
    executionDetails.querySelector('[aria-keyshortcuts="Shift+F10"]'),
    null,
  );
  assert.equal(
    view.container.querySelectorAll(`[data-output-id="${other.id}"]`).length,
    1,
  );
});

function imageTarget(fileReferenceId) {
  return { kind: "reference", taskId: "17", runId: "23", fileReferenceId };
}

function imagePreviewResult(ctx) {
  return {
    state: "ready",
    image: previewImageFixture(generatedPng),
    content: "",
    truncated: false,
    redacted: false,
    release: ctx.mock.fn(),
  };
}

// The output identity of a fixture image, and its reply target.
function imageOutputId(name) {
  return Buffer.from(`img-${name}`)
    .toString("hex")
    .padEnd(32, "0")
    .slice(0, 32);
}
function imageOutputTarget(name) {
  return {
    kind: "output",
    taskId: "3",
    runId: "7",
    outputId: imageOutputId(name),
  };
}

async function replyImageGesture(ctx, names = ["scene"]) {
  const outputs = names.map((name, index) => ({
    id: imageOutputId(name),
    displayPath: `generated-images/${name}.png`,
    kind: "image",
    anchor: {
      afterOutputCount: 0,
      presentationOrder: String(index + 1),
    },
    sizeBytes: "64",
    redacted: false,
  }));
  const fixture = await renderAppFixture(ctx, 1440, {
    outputs,
    tools: [
      technicalTool({
        name: "GenerateImage",
        fileRefs: names.map((name) => ({
          id: `generated-${name}`,
          title: "",
          displayPath: `generated-images/${name}.png`,
        })),
      }),
    ],
  });
  const { previews } = fixture;
  const task = fixture.snapshot.tasks[0];
  task.conversationOutputs = outputs.map((output) => ({
    ...output,
    runId: task.runs[0].id,
  }));
  await publishAppFixture(fixture);
  await selectRecentTask(/First task/);
  const reply = await screen.findByRole("button", {
    name: `Preview generated-images/${names[0]}.png`,
  });
  const panel = document.querySelector(".app-window");
  assert.equal(panel.dataset.rightPanelOpen, "false");
  return {
    reply,
    panel,
    previews,
    requests: () =>
      previews.filter((request) => request.options.priority === "interactive"),
  };
}

for (const initiallyOpen of [false, true]) {
  test(`a single click opens the generated image immediately and leaves the ${initiallyOpen ? "open" : "closed"} panel untouched`, async (ctx) => {
    const { reply, panel, requests } = await replyImageGesture(ctx);
    if (initiallyOpen)
      fireEvent.click(
        document.querySelector('button[aria-controls="task-panel"]'),
      );
    const selectedTab = () =>
      document.querySelector('#task-panel [role="tab"][aria-selected="true"]');
    const previous = selectedTab();
    assert.equal(document.querySelector(".reply-image-choice"), null);
    ctx.mock.timers.enable({ apis: ["setTimeout"] });
    fireEvent.click(reply, { detail: 1 });
    const dialog = screen.getByRole("dialog", { name: "scene.png" });
    // The viewer stays dark while it reads; only screen readers hear it.
    assert.ok(
      within(dialog)
        .getByText("Loading preview…")
        .classList.contains("sr-only"),
      "the viewer shows loading text while it reads the original",
    );
    assert.equal(requests().length, 1);
    const original = requests()[0];
    assert.deepEqual(original.target, imageOutputTarget("scene"));
    // The old single-click delay must not open a tab after the viewer appears.
    act(() => ctx.mock.timers.tick(350));
    ctx.mock.timers.reset();
    assert.equal(panel.dataset.rightPanelOpen, String(initiallyOpen));
    assert.equal(selectedTab(), previous);
    assert.equal(
      document.querySelector("#task-panel .task-panel-resource-view"),
      null,
    );
    const preview = imagePreviewResult(ctx);
    await act(async () => original.resolve(preview));
    assert.equal(
      within(dialog).getByRole("img", { name: "scene.png" }).src,
      preview.image.src,
    );
    if (initiallyOpen) {
      await act(async () => preview.image.dispose());
      assert.equal(within(dialog).queryByRole("img"), null);
      assert.ok(within(dialog).getByText("File preview failed"));
    }
    await waitFor(() => assert.ok(dialog.contains(document.activeElement)));
    await userEvent.setup({ document }).keyboard("{Escape}");
    await waitFor(() => assert.ok(document.activeElement === reply));
    assert.equal(screen.queryByRole("dialog"), null);
    assert.equal(panel.dataset.rightPanelOpen, String(initiallyOpen));
    assert.equal(original.options.signal.aborted, true);
    assert.equal(preview.release.mock.callCount(), 1);
    assert.equal(requests().length, 1);
  });
}

test("reply image viewer shows the Host size limit even when the thumbnail falls back to a card", async (ctx) => {
  const { reply, previews, requests, panel } = await replyImageGesture(ctx);
  fireEvent.click(reply, { detail: 1 });
  assert.equal(requests().length, 1);
  const limited = {
    state: "unsupported",
    reason: "image_limit",
    content: "",
    truncated: false,
    redacted: false,
  };
  await act(async () => {
    previews
      .find((request) => request.options.priority === "prefetch")
      .resolve(limited);
    requests()[0].resolve(limited);
  });
  const dialog = screen.getByRole("dialog", { name: "scene.png" });
  assert.equal(within(dialog).queryByRole("img"), null);
  assert.match(dialog.textContent, /too large|limit/i);
  assert.equal(panel.dataset.rightPanelOpen, "false");
});

test("a second click does not reload the original and Escape releases a late result", async (ctx) => {
  const { reply, panel, requests } = await replyImageGesture(ctx);
  fireEvent.click(reply, { detail: 1 });
  const dialog = screen.getByRole("dialog", { name: "scene.png" });
  assert.equal(requests().length, 1);
  fireEvent.click(reply, { detail: 2 });
  assert.equal(screen.getAllByRole("dialog").length, 1);
  assert.equal(requests().length, 1);
  assert.equal(requests()[0].options.signal.aborted, false);
  await waitFor(() => assert.ok(dialog.contains(document.activeElement)));
  await userEvent.setup({ document }).keyboard("{Escape}");
  await waitFor(() => assert.ok(document.activeElement === reply));
  assert.equal(requests()[0].options.signal.aborted, true);
  assert.equal(panel.dataset.rightPanelOpen, "false");
  const late = imagePreviewResult(ctx);
  await act(async () => requests()[0].resolve(late));
  assert.equal(late.release.mock.callCount(), 1);
});

for (const [key, input] of [
  ["Enter", "{Enter}"],
  ["Space", " "],
]) {
  test(`${key} opens the generated image directly in the lightbox`, async (ctx) => {
    const { reply, panel, requests } = await replyImageGesture(ctx);
    reply.focus();
    await userEvent.setup({ document }).keyboard(input);
    assert.ok(screen.getByRole("dialog", { name: "scene.png" }));
    assert.equal(panel.dataset.rightPanelOpen, "false");
    assert.equal(requests().length, 1);
    assert.deepEqual(requests()[0].target, imageOutputTarget("scene"));
  });
}

for (const reduced of [false, true]) {
  test(`generated images animate only on entry and return to the selected preview (reduced motion: ${reduced})`, async (ctx) => {
    const { reply, requests } = await replyImageGesture(ctx, ["scene", "lake"]);
    const lake = filePreviewOpener("generated-images/lake.png");
    const media = window.matchMedia;
    ctx.mock.method(window, "matchMedia", (query) =>
      query.includes("prefers-reduced-motion")
        ? { ...media(query), matches: reduced }
        : media(query),
    );
    const bounds = HTMLElement.prototype.getBoundingClientRect;
    ctx.mock.method(
      HTMLElement.prototype,
      "getBoundingClientRect",
      function () {
        if (this.className === "media-lightbox-stage")
          return new window.DOMRect(10, 20, 800, 600);
        return bounds.call(this);
      },
    );
    reply.getBoundingClientRect = () => new window.DOMRect(110, 120, 400, 300);
    lake.getBoundingClientRect = () => new window.DOMRect(530, 120, 100, 150);
    const user = userEvent.setup({ document });
    await user.click(reply);
    const dialog = screen.getByRole("dialog", { name: "scene.png" });
    const animations = [];
    async function decode(index, width) {
      await act(async () => requests()[index].resolve(imagePreviewResult(ctx)));
      const img = within(dialog).getByRole("img");
      img.decode = async () => {};
      Object.defineProperties(img, {
        naturalWidth: { value: width },
        naturalHeight: { value: 600 },
      });
      img.closest(".media-lightbox-image").animate = (frames) => {
        animations.push(frames);
        return { cancel() {} };
      };
      await act(async () => fireEvent.load(img));
    }
    await decode(0, 800);
    if (!reduced)
      assert.equal(
        animations[0][0].transform,
        "translate(-100px, -50px) scale(0.5)",
      );
    await user.click(dialog.querySelectorAll(".reply-image-choice")[1]);
    assert.ok(screen.getByRole("dialog", { name: "lake.png" }));
    await decode(1, 400);
    assert.equal(animations.length, reduced ? 0 : 1);
    await user.keyboard("{Escape}");
    await waitFor(() => assert.equal(screen.queryByRole("dialog"), null));
    await waitFor(() => assert.ok(document.activeElement === lake));
    assert.equal(animations.length, reduced ? 0 : 2);
    if (!reduced)
      assert.equal(
        animations[1][1].transform,
        "translate(170px, -125px) scale(0.25)",
      );
    assert.equal(requests()[1].options.signal.aborted, true);
  });
}

test("each generated image opens its own original and only the lightbox shows thumbnail choices", async (ctx) => {
  const { reply, panel, previews, requests } = await replyImageGesture(ctx, [
    "scene",
    "lake",
  ]);
  const user = userEvent.setup({ document });
  const choices = (root) =>
    Array.from(root.querySelectorAll("button.reply-image-choice"));
  function checkChoices(root, selected) {
    const buttons = choices(root);
    assert.equal(buttons.length, 2);
    buttons.forEach((button, index) => {
      assert.ok(button.querySelector("img")?.src);
      assert.equal(
        button.getAttribute("aria-pressed"),
        String(index === selected),
      );
    });
  }
  const thumbnails = () =>
    previews.filter((request) => request.options.priority === "prefetch");
  assert.deepEqual(
    thumbnails()
      .map((request) => request.target.outputId)
      .sort(),
    [imageOutputId("lake"), imageOutputId("scene")].sort(),
  );
  await act(async () => {
    for (const request of thumbnails())
      request.resolve(imagePreviewResult(ctx));
  });
  const group = reply.closest(".reply-image-group");
  assert.ok(group);
  assert.ok(!document.querySelector(".reply-image-choice"));
  const images = Array.from(group.querySelectorAll("button.reply-image-open"));
  assert.deepEqual(
    images.map((button) => button.getAttribute("aria-label")),
    ["Preview generated-images/scene.png", "Preview generated-images/lake.png"],
  );
  assert.ok(images.every((button) => button.querySelector("img")?.src));
  assert.equal(requests().length, 0);
  assert.equal(screen.queryByRole("dialog"), null);
  assert.equal(panel.dataset.rightPanelOpen, "false");

  await user.click(images[1]);
  const dialog = screen.getByRole("dialog", { name: "lake.png" });
  assert.equal(panel.dataset.rightPanelOpen, "false");
  checkChoices(dialog, 1);
  assert.equal(requests().length, 1);
  assert.deepEqual(requests()[0].target, imageOutputTarget("lake"));
  await user.click(choices(dialog)[0]);
  checkChoices(dialog, 0);
  assert.equal(requests().length, 2);
  assert.equal(requests()[0].options.signal.aborted, true);
  assert.deepEqual(requests()[1].target, imageOutputTarget("scene"));
  assert.ok(screen.getByRole("dialog", { name: "scene.png" }));

  const scene = imagePreviewResult(ctx);
  const lake = imagePreviewResult(ctx);
  await act(async () => requests()[1].resolve(scene));
  await act(async () => requests()[0].resolve(lake));
  assert.equal(lake.release.mock.callCount(), 1);
  assert.equal(scene.release.mock.callCount(), 0);
  assert.equal(
    within(dialog).getByRole("img", { name: "scene.png" }).src,
    scene.image.src,
  );

  await user.keyboard("{Escape}");
  await waitFor(() => assert.ok(document.activeElement === images[0]));
  assert.ok(filePreviewOpener("generated-images/scene.png") === images[0]);
  assert.ok(filePreviewOpener("generated-images/lake.png") === images[1]);
  assert.equal(screen.queryByRole("dialog"), null);
  assert.equal(requests()[1].options.signal.aborted, true);
  assert.equal(scene.release.mock.callCount(), 1);
  assert.equal(thumbnails().length, 2);
  assert.equal(panel.dataset.rightPanelOpen, "false");
});

test("a generated image grid shows every picture as a square tile and keeps them keyboard accessible", async (ctx) => {
  const { reply, panel, requests, previews } = await replyImageGesture(ctx, [
    "field",
    "city",
    "lake",
    "moon",
    "forest",
  ]);
  const group = reply.closest(".reply-image-group.reply-media-grid");
  const pictures = [...group.querySelectorAll("button.reply-image-open")];
  assert.equal(pictures.length, 5);
  const widths = [600, 300, 400, 300, 900];
  await act(async () => {
    for (const [index, request] of previews.entries()) {
      const preview = imagePreviewResult(ctx);
      Object.assign(preview.image, { width: widths[index], height: 400 });
      request.resolve(preview);
    }
  });
  // Whatever their proportions, every picture fills the same tile.
  assert.deepEqual(
    pictures.map((picture) => [
      picture.getAttribute("style"),
      picture.closest(".reply-media-tile") !== null,
    ]),
    pictures.map(() => [null, true]),
  );
  assert.equal(group.getAttribute("style"), null);
  const user = userEvent.setup({ document });
  reply.focus();
  await user.keyboard("{ArrowRight}");
  assert.ok(document.activeElement === pictures[1]);
  await user.keyboard("{End}");
  assert.ok(document.activeElement === pictures[4]);
  await user.keyboard("{ArrowLeft}");
  assert.ok(document.activeElement === pictures[3]);
  await user.keyboard("{Home}");
  assert.ok(document.activeElement === reply);
  assert.equal(requests().length, 0);
  await user.keyboard("{End}{Enter}");
  assert.ok(screen.getByRole("dialog", { name: "forest.png" }));
  assert.deepEqual(requests()[0].target, imageOutputTarget("forest"));
  assert.equal(panel.dataset.rightPanelOpen, "false");
  await user.keyboard("{Escape}");
  await waitFor(() => assert.ok(document.activeElement === pictures[4]));
});

test("opening the side panel lists the Host's generated images as outputs and opens a file tab", async (ctx) => {
  const { reply, panel, requests } = await replyImageGesture(ctx, [
    "scene",
    "lake",
  ]);
  const user = userEvent.setup({ document });
  await user.click(reply);
  const dialog = screen.getByRole("dialog", { name: "scene.png" });
  await waitFor(() => assert.ok(dialog.contains(document.activeElement)));
  await user.keyboard("{Escape}");
  await waitFor(() => assert.ok(document.activeElement === reply));
  assert.equal(panel.dataset.rightPanelOpen, "false");

  await user.click(
    document.querySelector('button[aria-controls="task-panel"]'),
  );
  const sidebar = within(document.querySelector("#task-panel"));
  assert.ok(await sidebar.findByRole("button", { name: "scene.png" }));
  await user.click(await sidebar.findByRole("button", { name: "lake.png" }));
  assert.ok(sidebar.getByRole("tab", { name: /lake\.png/, selected: true }));
  // The list opens an image as any output: its Workspace file.
  assert.deepEqual(
    requests().at(-1).target,
    workspaceTarget("generated-images/lake.png"),
  );
  assert.equal(screen.queryByRole("dialog"), null);
});

test("the Host lists an image of a Run outside the loaded history, and its row opens the file", async (ctx) => {
  const earlyOutput = {
    id: imageOutputId("early"),
    displayPath: "generated-images/early.png",
    kind: "image",
    anchor: { afterOutputCount: 0, presentationOrder: "1" },
    sizeBytes: "64",
    redacted: false,
  };
  const fixture = await renderAppFixture(ctx, 1440, {
    outputs: [earlyOutput],
    tools: [
      technicalTool({
        name: "GenerateImage",
        fileRefs: [
          {
            id: "generated-early",
            title: "",
            displayPath: "generated-images/early.png",
          },
        ],
      }),
    ],
  });
  const source = fixture.snapshot.tasks[0];
  const early = source.runs[0];
  early.phase = "completed";
  early.activity = null;
  early.terminal = terminal();
  source.runs = [
    early,
    ...Array.from({ length: 4 }, (_, index) => ({
      ...structuredClone(early),
      id: String(Number(early.id) + index + 1),
      tools: [],
      outputs: [],
      fileChanges: { observation: "complete", changes: [] },
    })),
  ];
  source.currentRunId = source.runs.at(-1).id;
  source.currentRunPhase = null;
  source.activeOperation = null;
  source.pendingUi = null;
  source.conversationOutputs = [{ ...earlyOutput, runId: early.id }];
  await publishAppFixture(fixture);
  await selectRecentTask(/First task/);
  await waitFor(() =>
    assert.ok(document.querySelector(`[data-run-id="${source.runs[4].id}"]`)),
  );
  assert.equal(document.querySelector(`[data-run-id="${early.id}"]`), null);
  const user = userEvent.setup({ document });
  await user.click(
    document.querySelector('button[aria-controls="task-panel"]'),
  );
  const sidebar = within(document.querySelector("#task-panel"));
  await user.click(await sidebar.findByRole("button", { name: "early.png" }));
  const interactive = fixture.previews.filter(
    (request) => request.options.priority === "interactive",
  );
  assert.deepEqual(
    interactive.at(-1).target,
    workspaceTarget("generated-images/early.png"),
  );
  assert.ok(
    await sidebar.findByRole("tab", { name: /early\.png/, selected: true }),
  );
});
test("a panel thumbnail loads only its reference and opens the existing preview", async () => {
  const calls = [];
  const opened = [];
  let released = 0;
  const image = previewImageFixture(generatedPng);
  const view = render(
    localizedView(
      createElement(ReplyImage, {
        target: imageTarget("host-image-1"),
        displayPath: "generated-images/ocean.jpg",
        thumbnail: true,
        enabled: true,
        loadThumbnail: thumbnailFrom(async (...identity) => {
          calls.push(identity);
          const loadedImage =
            calls.length === 1 ? image : previewImageFixture(generatedPng);
          return {
            state: "ready",
            content: "",
            truncated: false,
            redacted: false,
            image: loadedImage,
            release: () => {
              released++;
            },
          };
        }),
        onOpen: (opener) => opened.push(opener),
      }),
    ),
  );
  await waitFor(() =>
    assert.equal(view.container.querySelectorAll("img").length, 1),
  );
  assert.deepEqual(
    calls.map(([target]) => target),
    [imageTarget("host-image-1")],
  );
  assert.equal(calls[0][1].priority, "prefetch");
  // Decoding shows no text: only screen readers hear it.
  const decoding = () => {
    assert.ok(
      !view.container.querySelector(".file-preview-image-feedback"),
      "the thumbnail shows text while it decodes",
    );
    return view.container.querySelector(".file-preview-decoded .sr-only")
      ?.textContent;
  };
  assert.equal(decoding(), "Loading preview…");
  let finishDecode;
  view.container.querySelector("img").decode = () =>
    new Promise((resolve) => {
      finishDecode = resolve;
    });
  await act(async () => fireEvent.load(view.container.querySelector("img")));
  assert.equal(decoding(), "Loading preview…");
  await act(async () => finishDecode());
  assert.equal(view.container.textContent, "");
  assert.match(
    view.container.querySelector("button").getAttribute("aria-label"),
    /generated-images\/ocean\.jpg/,
  );
  assert.equal(
    view.container.querySelector("img").getAttribute("src"),
    `data:image/png;base64,${generatedPng}`,
  );
  fireEvent.click(view.container.querySelector("button"), { detail: 1 });
  assert.equal(opened.length, 1);
  assert.equal(opened[0], view.container.querySelector("button"));
  await act(async () => image.dispose());
  assert.equal(view.container.querySelector("img"), null);
  assert.equal(released, 1);
  const retry = view.container.querySelector(".reply-image-retry");
  assert.ok(retry);
  await act(async () => fireEvent.click(retry));
  await waitFor(() => assert.equal(calls.length, 2));
  await waitFor(() => assert.ok(view.container.querySelector("img")));
  assert.equal(released, 1);
});

test("reply image releases late previews after reference replacement and unmount", async (ctx) => {
  const pending = [];
  const props = {
    enabled: true,
    loadThumbnail: thumbnailFrom(
      () => new Promise((resolve) => pending.push(resolve)),
    ),
    onOpen() {},
  };
  const view = render(
    localizedView(
      createElement(ReplyImage, {
        ...props,
        target: imageTarget("old"),
        displayPath: "old.jpg",
      }),
    ),
  );
  view.rerender(
    localizedView(
      createElement(ReplyImage, {
        ...props,
        target: imageTarget("new"),
        displayPath: "new.jpg",
      }),
    ),
  );
  const previous = imagePreviewResult(ctx);
  await act(async () => pending[0](previous));
  assert.equal(previous.release.mock.callCount(), 1);
  assert.equal(view.container.querySelector("img"), null);
  view.unmount();
  const late = imagePreviewResult(ctx);
  await act(async () => pending[1](late));
  assert.equal(late.release.mock.callCount(), 1);
});

// The Host's reduced images: every read of one file has the same id, and a
// released one is no longer valid.
function reducedReads(ctx) {
  const reads = [];
  const loadThumbnail = (target, options) =>
    new Promise((resolve) => {
      const image = Object.assign(
        previewImageFixture(
          Buffer.from(`read-${reads.length}`).toString("base64"),
        ),
        { id: `thumb:1:${JSON.stringify(target)}` },
      );
      const release = ctx.mock.fn(() => image.dispose());
      reads.push({
        target,
        options,
        src: image.src,
        release,
        answer: (result) =>
          act(async () =>
            resolve(result ?? { state: "ready", image, source: null, release }),
          ),
      });
    });
  return { reads, loadThumbnail };
}
// The pictures of a tile or a row, and which of them are out of sight.
const shownPictures = (container) =>
  Array.from(container.querySelectorAll(".file-preview-decoded"), (box) => [
    box.querySelector("img").getAttribute("src"),
    box.hidden ? "hidden" : box.dataset.ready === "true" ? "shown" : "decoding",
  ]);
async function decodePicture(img) {
  img.decode = async () => {};
  await act(async () => fireEvent.load(img));
}

const chartOutput = {
  id: imageOutputId("chart"),
  displayPath: "results/chart.png",
  kind: "image",
  anchor: { afterOutputCount: 0, presentationOrder: "1" },
  sizeBytes: "10",
  contentVersion: "0000000000000001",
  redacted: false,
};
const outputSurfaces = {
  // The conversation's list keeps the place and the Run of the first showing.
  "the open outputs list": (outputs, props) =>
    createElement(RunOutputs, {
      taskId: "3",
      outputs: outputs.map((output) => ({
        ...output,
        anchor: { afterOutputCount: 0, presentationOrder: "1" },
        runId: "7",
      })),
      onPreview() {},
      ...props,
    }),
  "a reply": (outputs, props) =>
    createElement(RunFiles, {
      taskId: "3",
      runId: "7",
      outputs,
      enabled: true,
      ...props,
    }),
};
for (const [name, surface] of Object.entries(outputSurfaces)) {
  test(`${name} shows a picture's new content in place of the old, as long as it is, with nothing blank between`, async (ctx) => {
    const { reads, loadThumbnail } = reducedReads(ctx);
    const props = {
      loadThumbnail,
      load: async () => assert.fail("no viewer was opened"),
      loadPreview: async () => assert.fail("no viewer was opened"),
      describe: async () => assert.fail("its record says it is an image"),
    };
    const page = (output) => localizedView(surface([output], props));
    const view = render(page(chartOutput));
    assert.equal(reads.length, 1);
    await reads[0].answer();
    await decodePicture(view.container.querySelector("img"));
    assert.deepEqual(shownPictures(view.container), [[reads[0].src, "shown"]]);

    // Shown again as it was, later in the turn: nothing to read.
    const again = {
      ...chartOutput,
      anchor: { afterOutputCount: 1, presentationOrder: "4" },
    };
    view.rerender(page(again));
    await act(async () => {});
    assert.equal(reads.length, 1);

    // The turn ended and its record is of other bytes, as many as before.
    const changed = { ...again, contentVersion: "0000000000000002" };
    view.rerender(page(changed));
    assert.equal(reads.length, 2);
    assert.deepEqual(reads[1].target, imageOutputTarget("chart"));
    assert.deepEqual(shownPictures(view.container), [[reads[0].src, "shown"]]);
    await reads[1].answer();
    assert.deepEqual(shownPictures(view.container), [
      [reads[0].src, "shown"],
      [reads[1].src, "hidden"],
    ]);
    assert.equal(reads[0].release.mock.callCount(), 0);
    const next = view.container.querySelectorAll("img")[1];
    await decodePicture(next);
    assert.deepEqual(shownPictures(view.container), [[reads[1].src, "shown"]]);
    assert.ok(
      view.container.querySelector("img") === next,
      "the picture was decoded again as it took its place",
    );
    assert.equal(reads[0].release.mock.callCount(), 1);

    // Two changes in a row: the read of the first is given up.
    view.rerender(page({ ...changed, contentVersion: "0000000000000003" }));
    view.rerender(page({ ...changed, contentVersion: "0000000000000004" }));
    assert.equal(reads.length, 4);
    assert.equal(reads[2].options.signal.aborted, true);
    await reads[2].answer();
    assert.equal(reads[2].release.mock.callCount(), 1);
    assert.deepEqual(shownPictures(view.container), [[reads[1].src, "shown"]]);

    // The new content cannot be read: the old one does not stand for it.
    await reads[3].answer({ state: "missing" });
    assert.deepEqual(shownPictures(view.container), []);
    assert.ok(view.container.querySelector(".reply-image-placeholder"));
    assert.equal(reads[1].release.mock.callCount(), 1);
    view.unmount();
    assert.deepEqual(
      reads.map(({ release }) => release.mock.callCount()),
      [1, 1, 1, 0],
    );
  });
}

test("a picture that waits for its new content gives up its room when there is none for it", async (ctx) => {
  const { reads, loadThumbnail } = reducedReads(ctx);
  const page = (contentVersion) =>
    localizedView(
      createElement(ReplyImage, {
        target: imageOutputTarget("chart"),
        displayPath: "results/chart.png",
        contentVersion,
        enabled: true,
        loadThumbnail,
      }),
    );
  const view = render(page("1"));
  await reads[0].answer();
  await decodePicture(view.container.querySelector("img"));
  view.rerender(page("2"));
  await reads[1].answer({ state: "capacity" });
  assert.equal(reads[0].release.mock.callCount(), 1);
  assert.equal(reads.length, 3);
  assert.deepEqual(shownPictures(view.container), []);
  assert.ok(view.container.querySelector('[aria-busy="true"]'));
  await reads[2].answer();
  await decodePicture(view.container.querySelector("img"));
  assert.deepEqual(shownPictures(view.container), [[reads[2].src, "shown"]]);
  // With nothing left to give up, it says that there is no room.
  view.rerender(page("3"));
  await reads[3].answer({ state: "capacity" });
  await reads[4].answer({ state: "capacity" });
  assert.equal(reads.length, 5);
  assert.ok(view.container.querySelector(".reply-image-retry"));
});

const videoOutput = (name, contentVersion) => ({
  id: videoOutputId(name),
  displayPath: `results/${name}.mp4`,
  kind: "video",
  anchor: { afterOutputCount: 0, presentationOrder: "1" },
  sizeBytes: "10",
  contentVersion,
  redacted: false,
});
for (const [name, surface, others] of [
  ["the open outputs list", outputSurfaces["the open outputs list"], []],
  ["a reply with one video", outputSurfaces["a reply"], []],
  ["a reply with several", outputSurfaces["a reply"], ["lake"]],
]) {
  test(`${name} shows a video's new cover in place of the old, with nothing blank between`, async (ctx) => {
    ctx.mock.method(window.HTMLMediaElement.prototype, "pause", () => {});
    // A canvas knows the video whose frame it holds.
    mockVideoCanvas(ctx);
    const reads = [];
    const load = async (target) => {
      const id = videoOutputId("wave") === target.outputId ? "wave" : "other";
      const count = reads.filter((read) => read.id === id).length;
      const result = videoPreviewResult(ctx, `${id}-${count + 1}`);
      reads.push({ id, result });
      return result;
    };
    const waves = () => reads.filter((read) => read.id === "wave");
    const page = (contentVersion, order = "1") =>
      localizedView(
        surface(
          [
            {
              ...videoOutput("wave", contentVersion),
              anchor: { afterOutputCount: 0, presentationOrder: order },
            },
            ...others.map((other) => videoOutput(other, "9")),
          ],
          { load, loadPreview: load },
        ),
      );
    const view = render(page("1"));
    // What the first tile shows: a still, or the video itself.
    const cover = () => {
      const tile = view.container.querySelector(".reply-video");
      return [
        ...Array.from(tile.querySelectorAll("canvas"), (canvas) => canvas.of),
        ...Array.from(tile.querySelectorAll("video"), (video) =>
          video.hidden ? null : video.src,
        ).filter(Boolean),
      ];
    };
    const ready = async () => {
      for (;;) {
        await act(async () => {});
        const video = Array.from(view.container.querySelectorAll("video")).find(
          (item) => !item.videoWidth,
        );
        if (!video) return;
        await act(async () => loadVideoFrame(video));
      }
    };
    await ready();
    assert.deepEqual(cover(), ["blob:wave-1"]);

    // Shown again as it was: nothing to read.
    view.rerender(page("1", "5"));
    await ready();
    assert.equal(waves().length, 1);

    view.rerender(page("2", "5"));
    await act(async () => {});
    assert.equal(waves().length, 2);
    assert.deepEqual(cover(), ["blob:wave-1"]);
    await ready();
    assert.deepEqual(cover(), ["blob:wave-2"]);
    assert.equal(waves()[0].result.release.mock.callCount(), 1);
    // The others were not read for it.
    assert.equal(reads.length, 2 + others.length);

    // The new content cannot be shown: the old one does not stand for it.
    view.rerender(page("3", "5"));
    await act(async () => {});
    assert.deepEqual(cover(), ["blob:wave-2"]);
    const failing = Array.from(view.container.querySelectorAll("video")).find(
      (video) => video.src === "blob:wave-3",
    );
    await act(async () => fireEvent.error(failing));
    assert.deepEqual(cover(), []);
    view.unmount();
    for (const { result } of reads)
      assert.equal(result.release.mock.callCount(), 1);
  });
}

function videoCovers(ctx, surface) {
  ctx.mock.method(window.HTMLMediaElement.prototype, "pause", () => {});
  const frames = mockVideoCanvas(ctx);
  const reads = [];
  const load = async (target) => {
    const result = videoPreviewResult(ctx, target.outputId);
    reads.push(result);
    return result;
  };
  const page = () =>
    localizedView(
      surface([videoOutput("wave", "1"), videoOutput("lake", "1")], {
        load,
        loadPreview: load,
      }),
    );
  const { container, rerender } = render(page());
  return {
    reads,
    frames,
    again: () => rerender(page()),
    tile: (index) => container.querySelectorAll(".reply-video")[index],
  };
}
for (const [name, surface] of Object.entries(outputSurfaces)) {
  test(`${name} reads a video's cover once the video has loaded and has a frame, whichever is first`, async (ctx) => {
    const { reads, frames, again, tile } = videoCovers(ctx, surface);
    await act(async () => {});
    for (const [index, order] of [
      ["loaded", "frame"],
      ["frame", "loaded"],
    ].entries()) {
      const video = tile(index).querySelector("video");
      sizeVideo(video);
      const steps = {
        loaded: () => fireEvent.loadedData(video),
        frame: () => showVideoFrame(video),
      };
      await act(async () => steps[order[0]]());
      assert.equal(frames.length, index, `it was read on "${order[0]}" alone`);
      // What came first is not forgotten as the page is drawn again.
      again();
      await act(async () => steps[order[1]]());
      assert.deepEqual(frames.slice(index), [video.src]);
      assert.equal(tile(index).querySelector("canvas")?.of, video.src);
      assert.equal(reads[index].release.mock.callCount(), 1);
    }
    assert.equal(reads.length, 2);
  });

  test(`${name} gives up on a video that shows no frame in 15 seconds of view`, async (ctx) => {
    const { setTimeout: start, clearTimeout: stop } = window;
    const deadlines = new Map();
    let last = 0;
    ctx.mock.method(window, "setTimeout", (run, delay, ...rest) => {
      if (delay !== 15000) return start.call(window, run, delay, ...rest);
      deadlines.set(--last, run);
      return last;
    });
    ctx.mock.method(window, "clearTimeout", (id) => {
      if (!deadlines.delete(id)) stop.call(window, id);
    });
    let visibility = "visible";
    ctx.mock.getter(
      window.Document.prototype,
      "visibilityState",
      () => visibility,
    );
    const turn = (state) =>
      act(async () => {
        visibility = state;
        fireEvent(document, new window.Event("visibilitychange"));
      });
    const { reads, tile } = videoCovers(ctx, surface);
    await act(async () => {});
    const video = tile(0).querySelector("video");
    sizeVideo(video);
    await act(async () => fireEvent.loadedData(video));
    const waiting = deadlines.size;
    assert.ok(waiting > 0, "it is waited for without end");

    // Out of view the page may stand still: that time is not the video's.
    await turn("hidden");
    assert.equal(deadlines.size, 0);
    await turn("visible");
    assert.equal(deadlines.size, waiting);
    assert.equal(reads[0].release.mock.callCount(), 0);

    await act(async () => [...deadlines.values()][0]());
    assert.equal(reads[0].release.mock.callCount(), 1);
    assert.ok(!tile(0).querySelector("video, canvas"));
    // The next one gets its turn.
    const next = tile(1).querySelector("video");
    await act(async () => loadVideoFrame(next));
    assert.equal(tile(1).querySelector("canvas")?.of, next.src);
  });
}

test("a video opened while its cover is read makes room for the player, and has its cover read once closed", async (ctx) => {
  ctx.mock.method(window.HTMLMediaElement.prototype, "play", async () => {});
  const { reads, tile } = videoCovers(ctx, outputSurfaces["a reply"]);
  const held = () =>
    reads
      .filter((read) => !read.release.mock.callCount())
      .map((read) => read.video.src)
      .sort();
  await act(async () => {});
  const [wave] = held();
  await act(async () =>
    fireEvent.click(tile(0).querySelector(".reply-video-open")),
  );
  // Few are held at once: the player's, and the next cover.
  const lake = reads.at(-1).video.src;
  assert.notEqual(lake, wave);
  assert.deepEqual(held(), [wave, lake].sort());

  await userEvent.setup({ document }).keyboard("{Escape}");
  await waitFor(() => assert.deepEqual(held(), [wave]));
  await act(async () => loadVideoFrame(tile(0).querySelector("video")));
  assert.equal(tile(0).querySelector("canvas")?.of, wave);
});

test("a picture that takes over in the file panel was decoded out of sight, with nothing blank between", async () => {
  const settled = [];
  const preview = (image) => ({
    state: "ready",
    content: "",
    truncated: false,
    redacted: false,
    image,
  });
  const [first, second] = [generatedPng, "c2Vjb25k"].map((bytes, index) =>
    preview(Object.assign(previewImageFixture(bytes), { id: `read-${index}` })),
  );
  const panel = (state) =>
    localizedView(
      createElement(FilePreviewView, {
        state: {
          selected: { id: "image", title: "", displayPath: "ocean.png" },
          ...state,
        },
        mode: "preview",
        scrollTop: 0,
        onModeChange() {},
        onScrollTopChange() {},
        onRetry() {},
        onNextSettled: (next) => settled.push(next === second),
      }),
    );
  const decode = async (img) => {
    img.decode = async () => {};
    await act(async () => fireEvent.load(img));
  };
  const view = render(panel({ phase: "settled", preview: first }));
  const boxes = () =>
    Array.from(
      view.container.querySelectorAll(".task-panel-preview-image"),
      (box) => [box.hidden, box.querySelector("img").getAttribute("src")],
    );
  await waitFor(() =>
    assert.ok(view.container.querySelector("img").getAttribute("src")),
  );
  await decode(view.container.querySelector("img"));
  view.rerender(panel({ phase: "rereading", preview: first, next: second }));
  await waitFor(() =>
    assert.deepEqual(boxes(), [
      [false, first.image.src],
      [true, second.image.src],
    ]),
  );
  assert.deepEqual(settled, []);
  const waiting = view.container.querySelectorAll("img")[1];
  await decode(waiting);
  assert.deepEqual(settled, [true]);
  view.rerender(panel({ phase: "settled", preview: second }));
  assert.deepEqual(boxes(), [[false, second.image.src]]);
  assert.ok(view.container.querySelector("img") === waiting);
  assert.ok(view.container.querySelector('[data-ready="true"]'));
});

test("a video the file panel cannot play is released, so a refresh starts over", (ctx) => {
  mockVideoPlayback(ctx);
  const preview = videoPreviewResult(ctx, "damaged");
  const view = render(
    localizedView(
      createElement(FilePreviewView, {
        state: {
          selected: { id: "clip", title: "", displayPath: "clip.mp4" },
          phase: "settled",
          preview,
        },
        mode: "preview",
        scrollTop: 0,
        onModeChange() {},
        onScrollTopChange() {},
        onRetry() {},
      }),
    ),
  );
  fireEvent.error(view.container.querySelector("video"));
  assert.equal(preview.release.mock.callCount(), 1);
  assert.ok(view.container.querySelector("video") === null);
  assert.ok(view.container.querySelector('[role="status"]'));
});

test("right file panel renders a PNG preview instead of source code", () => {
  const view = render(
    localizedView(
      createElement(FilePreviewView, {
        state: {
          selected: { id: "image", title: "", displayPath: "ocean.jpg" },
          phase: "settled",
          preview: {
            state: "ready",
            content: "",
            truncated: false,
            redacted: false,
            image: previewImageFixture(generatedPng),
          },
        },
        mode: "preview",
        scrollTop: 0,
        onModeChange() {},
        onScrollTopChange() {},
        onRetry() {},
      }),
    ),
  );
  assert.equal(view.container.querySelectorAll("img").length, 1);
  assert.equal(
    view.container.querySelector(".task-panel-preview-source"),
    null,
  );
});

test("App removes revoked Host conversation before replacement snapshot can succeed", async (ctx) => {
  const { snapshot, publish, setSnapshotFailure } = await renderAppFixture(
    ctx,
    1440,
  );
  await selectRecentTask(/First task/);
  assert.ok(document.querySelector("[data-run-id]"));
  setSnapshotFailure(true);
  snapshot.securityEpoch = "2";
  snapshot.revision = String(BigInt(snapshot.revision) + 1n);
  await act(async () => publish());
  assert.equal(document.querySelector("[data-run-id]") === null, true);
  assert.equal(
    document.querySelector(".task-panel-preview-source") === null,
    true,
  );
  setSnapshotFailure(false);
  await act(async () => publish());
  await waitFor(() => assert.ok(document.querySelector("[data-run-id]")));
});

test("App keeps a preview when the turn that named its file leaves the loaded history", async (ctx) => {
  const fixture = await renderAppFixture(ctx);
  await selectRecentTask(/First task/);
  fireEvent.click(filePreviewOpener("a.txt"));
  await act(async () =>
    fixture.previews[0].resolve({
      state: "ready",
      content: "retained preview body",
      truncated: false,
      redacted: false,
    }),
  );
  await screen.findByText("retained preview body");
  const source = fixture.snapshot.tasks[0];
  const older = source.runs[0];
  older.phase = "completed";
  older.activity = null;
  older.terminal = terminal();
  older.contentVersion = "2";
  source.runs = [
    older,
    ...Array.from({ length: 4 }, (_, index) => ({
      ...structuredClone(older),
      id: String(Number(older.id) + index + 1),
      tools: [],
      fileChanges: { observation: "complete", changes: [] },
    })),
  ];
  source.currentRunId = source.runs.at(-1).id;
  source.currentRunPhase = null;
  source.activeOperation = null;
  source.pendingUi = null;
  await publishAppFixture(fixture);
  await waitFor(() =>
    assert.equal(
      Boolean(
        document.querySelector('[data-run-id="11"]') &&
        !document.querySelector('[data-run-id="7"]'),
      ),
      true,
    ),
  );
  await screen.findByText("retained preview body");
  assert.equal(fixture.previews.length, 1);
});

test("reading memory prunes confirmed deletions while preserving unloaded scopes", () => {
  const memory = createTaskReadingMemory();
  for (const taskId of ["1", "2"]) {
    memory.reading.set(taskId, { scrollTop: 180, followingLatest: false });
    for (const runId of ["1", "2"]) {
      memory.processDisclosure.set(`${taskId}:${runId}`, {});
      memory.toolDisclosure.set(`${taskId}:${runId}`, new Set(["tool"]));
    }
  }
  memory.prune(new Set(["1", "2"]));
  assert.equal(memory.processDisclosure.size, 4);
  assert.equal(memory.toolDisclosure.size, 4);
  memory.prune(new Set(["1", "2"]), { taskId: "1", runIds: new Set(["2"]) });
  assert.equal(memory.processDisclosure.has("1:1"), false);
  assert.equal(memory.toolDisclosure.has("1:2"), true);
  assert.equal(memory.processDisclosure.has("2:1"), true);
  memory.prune(new Set(["2"]));
  assert.equal(memory.reading.has("1"), false);
  assert.equal(memory.processDisclosure.has("1:2"), false);
  assert.equal(memory.toolDisclosure.has("1:2"), false);
  assert.equal(memory.reading.get("2").scrollTop, 180);
});

test("same Task history refill restores the visible Run anchor despite changed earlier heights", () => {
  const memory = createTaskReadingMemory();
  const value = task({
    id: "task-a",
    runs: [
      run({ id: "1" }),
      run({ id: "2" }),
      run({ id: "3" }),
      run({ id: "4" }),
    ],
  });
  const history = { available: true, loading: false, onLoad() {} };
  const view = render(taskContentElement(value, "1", { memory, history }));
  const viewport = document.querySelector(".ai-conversation-viewport");
  let earlierHeight = 400,
    totalHeight = 1600,
    position = 450;
  Object.defineProperties(viewport, {
    scrollHeight: { configurable: true, get: () => totalHeight },
    clientHeight: { configurable: true, value: 400 },
    scrollTop: {
      configurable: true,
      get: () => position,
      set: (value) => {
        position = value;
      },
    },
  });
  viewport.getBoundingClientRect = () => ({ top: 100, bottom: 500 });
  function installRunBounds() {
    for (const node of viewport.querySelectorAll("[data-run-id]")) {
      node.getBoundingClientRect = () => {
        const id = Number(node.dataset.runId);
        const top =
          100 + (id === 1 ? 0 : earlierHeight + (id - 2) * 400) - position;
        return { top, bottom: top + (id === 1 ? earlierHeight : 400) };
      };
    }
  }
  installRunBounds();
  fireEvent.scroll(viewport);
  scrollEnd(viewport);
  assert.deepEqual(memory.reading.get("task-a").anchor, {
    runId: "2",
    offset: -50,
  });
  totalHeight = 400;
  position = 0; // Browser clamps scrollTop after the continuous suffix shrinks.
  view.rerender(
    taskContentElement({ ...value, runs: [value.runs[3]] }, "2", {
      memory,
      history: { ...history, loading: true },
    }),
  );
  fireEvent.scroll(viewport);
  assert.equal(memory.reading.get("task-a").scrollTop, 450);
  earlierHeight = 700;
  totalHeight = 1900;
  // Populate/refine DOM geometry before layout effects read the restored interval.
  const original = HTMLElement.prototype.getBoundingClientRect;
  HTMLElement.prototype.getBoundingClientRect = function () {
    if (!this.dataset.runId) return original.call(this);
    const id = Number(this.dataset.runId);
    const top =
      100 + (id === 1 ? 0 : earlierHeight + (id - 2) * 400) - position;
    return { top, bottom: top + (id === 1 ? earlierHeight : 400) };
  };
  try {
    view.rerender(taskContentElement(value, "3", { memory, history }));
    assert.equal(viewport.scrollTop, 750);
    assert.equal(
      viewport.querySelector('[data-run-id="2"]').getBoundingClientRect().top,
      50,
    );
    fireEvent.scroll(viewport);
    assert.equal(memory.reading.get("task-a").anchor.runId, "2");
  } finally {
    HTMLElement.prototype.getBoundingClientRect = original;
  }
});

test("anchored Run input stays editable after the previous execution details", async (context) => {
  const user = userEvent.setup();
  const onEditInput = context.mock.fn(async () => false);
  const first = run({ tools: [technicalTool()], editAdmitted: true });
  const next = run({
    id: "10",
    input: { kind: "text", text: "CONTINUE", redacted: false },
    editAdmitted: true,
    submission: {
      operationId: "continue",
      receivedAtUnixMs: null,
      anchorRunId: "9",
      afterOutputCount: 1,
      presentationOrder: "1",
    },
    phase: "running",
    terminal: null,
    output: {
      commentary: [],
      response: "",
      responseKind: null,
      provisional: "",
      redacted: false,
      provisionalRedacted: false,
    },
  });
  const busy = task({
    runs: [first, next],
    currentRunId: next.id,
    currentRunPhase: "running",
    activeOperation: { kind: "run", id: next.id },
  });
  const view = render(taskContentElement(busy, "1", { onEditInput }));
  const details = view.container.querySelector(
    '[data-run-id="9"] .run-process',
  );
  const message = view.container.querySelector(
    '[data-operation-id="continue"]',
  );
  assert.ok(
    details.compareDocumentPosition(message) & Node.DOCUMENT_POSITION_FOLLOWING,
  );
  assert.equal(
    view.container.querySelector(
      '[data-run-id="10"] .ai-message[data-role="user"]',
    ),
    null,
  );
  assert.equal(screen.getAllByText("CONTINUE").length, 1);
  assert.equal(screen.queryByRole("button", { name: "Edit" }), null);

  const completed = { ...next, phase: "completed", terminal: terminal() };
  const idle = task({ runs: [first, completed] });
  view.rerender(taskContentElement(idle, "2", { onEditInput }));
  assert.equal(screen.getAllByRole("button", { name: "Edit" }).length, 2);

  await user.click(within(message).getByRole("button", { name: "Edit" }));
  const editor = screen.getByRole("textbox", { name: "Edit" });
  const form = editor.closest("form");
  assert.equal(form.dataset.readingId, "submission:continue");
  assert.ok(
    details.compareDocumentPosition(form) & Node.DOCUMENT_POSITION_FOLLOWING,
  );
  assert.ok(document.activeElement === editor);
  assert.equal(editor.selectionStart, "CONTINUE".length);
  await user.type(editor, " with changes");
  assert.equal(onEditInput.mock.callCount(), 0);

  const later = { ...next, id: "11", submission: null };
  const restarted = {
    ...busy,
    runs: [first, completed, later],
    currentRunId: later.id,
    activeOperation: { kind: "run", id: later.id },
  };
  view.rerender(taskContentElement(restarted, "3", { onEditInput }));
  assert.equal(screen.queryByRole("button", { name: "Edit" }), null);
  assert.equal(editor.readOnly, true);
  const send = within(form).getByRole("button", { name: "Send" });
  assert.equal(send.disabled, true);
  fireEvent.submit(form);
  assert.equal(onEditInput.mock.callCount(), 0);

  view.rerender(taskContentElement(idle, "4", { onEditInput }));
  assert.equal(screen.getByRole("textbox", { name: "Edit" }), editor);
  assert.equal(editor.value, "CONTINUE with changes");
  assert.equal(editor.readOnly, false);
  await user.click(send);
  assert.equal(editor.value, "CONTINUE with changes");
  assert.equal(send.disabled, false);
  onEditInput.mock.mockImplementation(async () => true);
  await user.click(send);
  assert.deepEqual(
    onEditInput.mock.calls.map((call) => call.arguments),
    [
      [idle.id, next.id, "CONTINUE with changes", []],
      [idle.id, next.id, "CONTINUE with changes", []],
    ],
  );

  const completedMessage = view.container.querySelector(
    '[data-operation-id="continue"]',
  );
  assert.ok(within(completedMessage).getByRole("button", { name: "Edit" }));
  view.rerender(
    taskContentElement(
      { ...idle, runs: [first, { ...completed, editAdmitted: false }] },
      "5",
      { onEditInput },
    ),
  );
  assert.equal(
    within(completedMessage).queryByRole("button", { name: "Edit" }),
    null,
  );
});

test("history anchor refill keeps the visible operation offset when its bubble changes Run parent", () => {
  const next = run({
    id: "10",
    input: { kind: "text", text: "VISIBLE CONTINUE", redacted: false },
    submission: {
      operationId: "continue",
      receivedAtUnixMs: null,
      anchorRunId: "9",
      afterOutputCount: 1,
      presentationOrder: "1",
    },
  });
  const memory = createTaskReadingMemory();
  let full = false;
  const previous = HTMLElement.prototype.getBoundingClientRect;
  HTMLElement.prototype.getBoundingClientRect = function () {
    if (this.classList.contains("ai-conversation-viewport"))
      return {
        top: 0,
        bottom: 200,
        height: 200,
        left: 0,
        right: 600,
        width: 600,
      };
    const viewport = this.closest(".ai-conversation-viewport");
    if (this.dataset.readingId === "submission:continue") {
      const top = (full ? 90 : 40) - (viewport?.scrollTop ?? 0);
      return {
        top,
        bottom: top + 20,
        height: 20,
        left: 0,
        right: 600,
        width: 600,
      };
    }
    return previous.call(this);
  };
  try {
    const value = task({ runs: [next] });
    const view = render(taskContentElement(value, "1", { memory }));
    const viewport = view.container.querySelector(".ai-conversation-viewport");
    Object.defineProperties(viewport, {
      scrollHeight: { configurable: true, value: 1000 },
      clientHeight: { configurable: true, value: 200 },
    });
    // The Task opens at the bottom, and the reader scrolls to the top.
    viewport.scrollTop = 800;
    fireEvent.scroll(viewport);
    viewport.scrollTop = 0;
    fireEvent.scroll(viewport);
    scrollEnd(viewport);
    assert.equal(
      memory.reading.get(value.id).anchor.entryId,
      "submission:continue",
    );
    full = true;
    view.rerender(
      taskContentElement({ ...value, runs: [run(), next] }, "2", { memory }),
    );
    assert.equal(viewport.scrollTop, 50);
    assert.equal(screen.getAllByText("VISIBLE CONTINUE").length, 1);
  } finally {
    HTMLElement.prototype.getBoundingClientRect = previous;
  }
});

test("a turn's image stays mounted after its content through an interjection, later output and terminal", async () => {
  const reference = {
    id: "stable-picture",
    title: "",
    displayPath: "ocean.png",
  };
  const picture = {
    id: "5e".repeat(16),
    displayPath: "ocean.png",
    kind: "image",
    anchor: { afterOutputCount: 1, presentationOrder: "1" },
    sizeBytes: "64",
    redacted: false,
  };
  const input = {
    id: "1",
    operationId: "make-blue",
    text: "Make it blue",
    redacted: false,
    sequence: 1,
    adoptedTurn: null,
    order: null,
    state: "pending",
    afterOutputCount: 1,
    submission: {
      operationId: "make-blue",
      receivedAtUnixMs: null,
      anchorRunId: "9",
      afterOutputCount: 1,
      presentationOrder: "2",
    },
  };
  let loads = 0;
  const loadFilePreview = async () => {
    loads++;
    return {
      state: "ready",
      content: "",
      truncated: false,
      redacted: false,
      image: previewImageFixture(generatedPng),
    };
  };
  const active = run({
    phase: "running",
    terminal: null,
    activity: { kind: "writing_response" },
    tools: [technicalTool({ fileRefs: [reference] })],
    outputs: [picture],
    additionalInputs: [input],
    output: {
      commentary: ["Original image"],
      response: "",
      responseKind: null,
      provisional: "",
      redacted: false,
      provisionalRedacted: false,
    },
  });
  const value = task({ runs: [active], currentRunId: "9" });
  const options = {
    synchronized: true,
    outputsEnabled: true,
    loadFilePreview,
    loadFileThumbnail: thumbnailFrom(loadFilePreview),
  };
  const view = render(taskContentElement(value, "1", options));
  await waitFor(() => assert.equal(loads, 1));
  const figure = view.container.querySelector(".reply-image");
  const user = view.container.querySelector('[data-operation-id="make-blue"]');
  assert.equal(figure.closest(".ai-message").dataset.role, "assistant");
  assert.ok(
    figure.compareDocumentPosition(user) & Node.DOCUMENT_POSITION_FOLLOWING,
  );
  view.rerender(
    taskContentElement(
      {
        ...value,
        runs: [
          {
            ...active,
            output: { ...active.output, provisional: "Adjusting the image" },
          },
        ],
      },
      "2",
      options,
    ),
  );
  assert.ok(
    view.container.querySelector(".reply-image") === figure,
    "the picture stays mounted through later output",
  );
  // What the model writes after the interjection reads above the picture,
  // which moves down below it once.
  const later = view.container.querySelector(
    '[data-output-identity="9:output:1"]',
  );
  for (const [earlier, next] of [
    [user, later],
    [later, figure],
  ])
    assert.ok(
      earlier.compareDocumentPosition(next) & Node.DOCUMENT_POSITION_FOLLOWING,
    );
  view.rerender(
    taskContentElement(
      {
        ...value,
        runs: [
          {
            ...active,
            phase: "completed",
            terminal: terminal(),
            activity: null,
            output: {
              ...active.output,
              response: "Adjusted",
              responseKind: "final",
            },
          },
        ],
      },
      "3",
      options,
    ),
  );
  assert.ok(
    view.container.querySelector(".reply-image") === figure,
    "the picture stays mounted once the turn completed",
  );
  assert.equal(loads, 1);
});

for (const preparation of ["restore", "waiting-only"]) {
  test(`App ${preparation} stop settles without a Run and leaves the next Run independent`, async (ctx) => {
    const f = await renderAppFixture(ctx, 1440, {
      phase: "completed",
      terminal: terminal("completed"),
      activity: null,
    });
    const target = f.snapshot.tasks[0];
    const waiting = {
      submission: {
        operationId: "host-before-stop",
        receivedAtUnixMs: null,
        presentationOrder: null,
        anchorRunId: target.runs[0].id,
        afterOutputCount: 0,
      },
      input: { kind: "text", text: "queued before stop", redacted: false },
      state: "waiting",
      reason: null,
    };
    Object.assign(target, {
      currentRunPhase: null,
      activeOperation:
        preparation === "restore" ? { kind: "restore", id: "81" } : null,
      inputSubmissions: [waiting],
      inputReady: false,
    });
    f.snapshot.revision = String(BigInt(f.snapshot.revision) + 1n);
    await act(async () => f.publish());
    const { BridgeClient } = await vite.ssrLoadModule(
      "/src/services/client.ts",
    );
    const stops = [];
    ctx.mock.method(
      TaskRequests.prototype,
      "stop",
      () => new Promise((resolve) => stops.push(resolve)),
    );
    await selectRecentTask(/First task/);
    fireEvent.click(screen.getByRole("button", { name: "Stop task" }));
    assert.equal(stops.length, 1);
    await act(async () => stops[0]());
    await screen.findByText("Requesting stop…");
    assert.equal(
      screen.getByRole("button", { name: "Stop task" }).disabled,
      true,
    );
    waiting.state = "cancelled";
    waiting.reason = "continuation_cancelled";
    f.snapshot.revision = String(BigInt(f.snapshot.revision) + 1n);
    await act(async () => f.publish());
    if (preparation === "restore") {
      assert.ok(screen.getByText("Requesting stop…"));
      target.activeOperation = null;
      f.snapshot.revision = String(BigInt(f.snapshot.revision) + 1n);
      await act(async () => f.publish());
    }
    await waitFor(() =>
      assert.ok(screen.queryByText("Requesting stop…") === null),
    );
    const next = {
      ...structuredClone(target.runs[0]),
      id: "99",
      phase: "running",
      terminal: null,
      activity: { kind: "waiting_model" },
      contentVersion: "2",
      submission: { ...waiting.submission, operationId: "after-stop" },
    };
    target.runs.push(next);
    target.currentRunId = "99";
    target.currentRunPhase = "running";
    target.activeOperation = { kind: "run", id: "99" };
    f.snapshot.revision = String(BigInt(f.snapshot.revision) + 1n);
    await act(async () => f.publish());
    const nextStop = await screen.findByRole("button", { name: "Stop task" });
    assert.ok(screen.queryByText("Requesting stop…") === null);
    assert.equal(nextStop.disabled, false);
    assert.equal(stops.length, 1);
  });
}

function runWithProcess(segments, overrides = {}) {
  const value = run(overrides);
  delete value.tools;
  value.process = { revision: "9", segments };
  value.toolLog = {
    count: String(
      segments.reduce(
        (count, s) => count + Object.values(s.tools).reduce((a, b) => a + b, 0),
        0,
      ),
    ),
    revision: "1",
  };
  return value;
}
/** A step as a group's `lastTool` names it. */
function step(order, kind, target, state = "completed") {
  return { order, kind, target, connectorNamespace: null, state };
}
const thoughtGroup = {
  afterOutputCount: 0,
  firstOrder: "1",
  lastOrder: "1",
  tools: {},
  failed: 0,
  unfinished: 0,
  thinking: 1,
  completed: {},
  changedFiles: [],
  lastTool: null,
  thinkingElapsedMs: "0",
  runningCount: 0,
  running: null,
};
// The rejected Write request has activity order 1. Bash starts at order 2,
// after the first commentary slot. Retained receipts can lack an output anchor.
for (const afterOutputCount of [undefined, 1]) {
  test(`permission denial stays visible before the next tool and final answer (anchor ${afterOutputCount ?? "legacy"})`, () => {
    const commentary = "I will try to write the file.";
    const response = "Approval fixture completed.";
    const r = runWithProcess(
      [
        {
          ...thoughtGroup,
          firstOrder: "2",
          lastOrder: "2",
          afterOutputCount: 1,
          thinking: 0,
          tools: { bash: 1 },
          completed: { bash: 1 },
          lastTool: step("2", "bash", "Run the approval order fixture"),
        },
      ],
      { output: { ...run().output, commentary: [commentary], response } },
    );
    const receipt = {
      requestId: "1",
      runId: r.id,
      order: "1",
      state: "denied",
      answeredBy: "user",
      permission: { toolName: "Write" },
      ...(afterOutputCount === undefined ? {} : { afterOutputCount }),
    };
    for (const [locale, label] of [
      ["zh-CN", "你拒绝了授权，本次 Write 未执行。"],
      ["en-US", "Write did not run because you denied permission."],
    ]) {
      const view = render(
        taskContentElement(
          task({ runs: [r], uiHistory: [receipt] }),
          "1",
          {},
          locale,
        ),
      );
      const notice = screen.getByText(label);
      assert.equal(notice.closest(".run-process-fold"), null);
      assert.equal(screen.queryByText(commentary), null);
      assert.ok(screen.getByText(response));
      const folds = view.container.querySelectorAll(
        ".run-process-fold > button",
      );
      assert.equal(folds.length, 1);
      fireEvent.click(folds[0]);
      const nodes = [
        notice,
        screen.getByText(commentary),
        screen.getByText(/Run the approval order fixture/),
        screen.getByText(response),
      ];
      for (let i = 1; i < nodes.length; i++)
        assert.ok(
          nodes[i - 1].compareDocumentPosition(nodes[i]) &
            Node.DOCUMENT_POSITION_FOLLOWING,
        );
      cleanup();
    }
  });
}
test("a completed run folds visible commentary while keeping private thinking hidden", () => {
  const r = runWithProcess([thoughtGroup], {
    output: { ...run().output, commentary: ["I will check the release."] },
  });
  const view = render(
    taskContentElement(task({ approvalMode: "auto_review", runs: [r] })),
  );
  const fold = screen.getByRole("button", { name: "Completed 0:12" });
  assert.equal(fold.getAttribute("aria-expanded"), "false");
  assert.equal(view.container.querySelector(".run-process-group"), null);
  assert.equal(screen.queryByText("I will check the release."), null);
  assert.ok(screen.getByText("Release is ready"));
  fireEvent.click(fold);
  assert.ok(screen.getByText("I will check the release."));
});

test("a completed image turn shows elapsed time and keeps both tool groups in one fold", () => {
  // Saved by GenerateImage and presented: one record for the path.
  const output = {
    id: "a".repeat(32),
    displayPath: "generated-images/west-lake.png",
    kind: "image",
    anchor: { afterOutputCount: 1, presentationOrder: "4" },
    sizeBytes: "1024",
    redacted: false,
  };
  const completed = runWithProcess(
    [
      {
        ...thoughtGroup,
        firstOrder: "1",
        lastOrder: "3",
        afterOutputCount: 1,
        thinking: 0,
        tools: { generate_image: 3 },
        completed: { generate_image: 3 },
        lastTool: step("3", "generate_image", null),
      },
      {
        ...thoughtGroup,
        firstOrder: "5",
        lastOrder: "6",
        afterOutputCount: 2,
        thinking: 0,
        tools: { read: 2 },
        completed: { read: 1 },
        lastTool: step("6", "read", "west-lake.png"),
      },
    ],
    {
      output: {
        ...run().output,
        commentary: ["正在生成图片", "正在核对图片"],
        response: "西湖图片已生成。",
      },
      elapsedMs: "126000",
      fileReferences: { links: [], linksComplete: true },
      outputs: [output],
    },
  );
  const conversation = {
    approvalMode: "auto_review",
    conversationOutputs: [earlierOutput, { ...output, runId: completed.id }],
  };
  const options = { outputsEnabled: true, onShowOutputs() {} };
  const active = task({
    ...conversation,
    currentRunId: completed.id,
    currentRunPhase: "running",
    runs: [
      {
        ...completed,
        phase: "running",
        terminal: null,
        activity: { kind: "executing_tools", inFlight: "1" },
        output: { ...completed.output, response: "", responseKind: null },
      },
    ],
  });
  const view = render(taskContentElement(active, "1", options, "zh-CN"));
  const imageNode = view.container.querySelector(".reply-image");
  assert.ok(imageNode);
  assert.equal(view.container.querySelector(".run-process-fold"), null);
  assert.ok(screen.getByText("正在核对图片"));

  const finished = task({ ...conversation, runs: [completed] });
  view.rerender(taskContentElement(finished, "2", options, "zh-CN"));
  const folds = view.container.querySelectorAll(".run-process-fold > button");
  assert.equal(folds.length, 1);
  const fold = screen.getByRole("button", { name: "已完成 2:06" });
  assert.equal(fold.getAttribute("aria-expanded"), "false");
  assert.equal(
    fold.querySelector(".run-terminal-heading").textContent,
    "已完成 · 2:06",
  );
  assert.equal(screen.queryByText("正在生成图片"), null);
  assert.equal(screen.queryByText("正在核对图片"), null);
  assert.ok(
    view.container.querySelector(".reply-image") === imageNode,
    "the picture stays mounted as it moves below the answer",
  );
  assert.ok(
    view.container.querySelector(".run-files-list") === null,
    "a picture alone has no card",
  );

  const order = [
    fold,
    screen.getByText("西湖图片已生成。"),
    imageNode,
    view.container.querySelector(".run-outputs-link"),
    view.container.querySelector('.message-info-bar[data-role="assistant"]'),
  ];
  assert.match(order[3]?.textContent ?? "", /查看全部成果.*2/);
  for (let i = 1; i < order.length; i++) {
    assert.ok(
      order[i - 1].compareDocumentPosition(order[i]) &
        Node.DOCUMENT_POSITION_FOLLOWING,
    );
  }
  fireEvent.click(fold);
  assert.ok(screen.getByText("正在生成图片").closest(".run-process-fold"));
  assert.ok(screen.getByText("正在核对图片").closest(".run-process-fold"));
  assert.equal(
    fold.closest(".run-process-fold").querySelectorAll(".run-process-group")
      .length,
    2,
  );
});
test("tool failure details omit thinking text and duration from the process page", async () => {
  const r = runWithProcess([
    {
      ...thoughtGroup,
      lastOrder: "2",
      tools: { read: 1 },
      failed: 1,
      lastTool: step("2", "read", "release.md", "failed"),
      thinkingElapsedMs: "5000",
    },
  ]);
  const view = render(
    taskContentElement(task({ approvalMode: "auto_review", runs: [r] }), "1", {
      loadRunTools: async () => ({
        generation: "1",
        requestId: "1",
        state: "ready",
        securityEpoch: "1",
        revision: r.process.revision,
        total: "2",
        entries: [
          {
            kind: "thinking",
            order: "1",
            afterOutputCount: 0,
            text: "Compare release options privately",
            truncated: false,
            redacted: false,
            elapsedMs: "5000",
          },
          technicalTool({
            order: "2",
            state: "failed",
            isError: true,
            errorDetail: "Could not read release.md",
          }),
        ],
        nextAfterOrder: null,
      }),
    }),
  );
  fireEvent.click(view.container.querySelector(".run-process-fold button"));
  const group = view.container.querySelector(".run-process-group");
  fireEvent.click(groupToggle());
  assert.ok(await within(group).findByText("Could not read release.md"));
  assert.equal(group.querySelectorAll(".run-steps li").length, 1);
  assert.doesNotMatch(
    group.textContent,
    /Thought for|5 seconds|Compare release options privately/,
  );
});
test("a tool started after final remains visible after the answer without an earlier thinking fold", () => {
  const late = {
    ...thoughtGroup,
    afterOutputCount: 1,
    firstOrder: "2",
    lastOrder: "2",
    thinking: 0,
    tools: { read: 1 },
    completed: { read: 1 },
    lastTool: step("2", "read", "late.md"),
  };
  const r = runWithProcess([thoughtGroup, late]);
  const view = render(taskContentElement(task({ runs: [r] })));
  assert.equal(view.container.querySelector(".run-process-fold"), null);
  const tool = screen.getByText("Read late.md");
  assert.ok(
    screen.getByText("Release is ready").compareDocumentPosition(tool) &
      Node.DOCUMENT_POSITION_FOLLOWING,
  );
});
test("groups above the last keep their summaries, and the last holds what the turn does now", () => {
  const groups = [1, 21].map((n) => ({
    ...thoughtGroup,
    firstOrder: String(n),
    lastOrder: String(n + 19),
    tools: { read: 20 },
    completed: { read: 19 },
    lastTool: step(String(n + 19), "read", "last-" + n),
    thinking: 0,
    runningCount: 1,
    running: {
      order: String(n),
      kind: "read",
      target: "active-" + n,
      connectorNamespace: null,
      startedAtMs: null,
    },
  }));
  const r = runWithProcess(groups, {
    phase: "running",
    terminal: null,
    activity: { kind: "executing_tools", inFlight: "2" },
    output: { ...run().output, response: "", responseKind: null },
  });
  const view = render(
    taskContentElement(task({ currentRunId: r.id, runs: [r] })),
  );
  const shown = view.container.querySelectorAll(".run-process-group");
  assert.equal(shown.length, 2);
  assert.deepEqual(
    [...shown].map((group) => group.textContent),
    ["19 files read · 1 still running", "Read active-21"],
  );
  for (const [index, group] of [...shown].entries()) {
    assert.equal(groupToggle(index).getAttribute("aria-expanded"), "false");
    assert.ok(group.querySelector(".run-steps") === null);
  }
  // One place says what goes on.
  assert.equal(liveLine(), "Read active-21");
  assert.ok(view.container.querySelector(".run-stage") === null);
  const quiet = runWithProcess([thoughtGroup], {
    phase: "running",
    terminal: null,
    activity: { kind: "thinking" },
    output: {
      ...run().output,
      commentary: [],
      response: "",
      responseKind: null,
    },
  });
  quiet.process.thinkingLive = {
    order: "1",
    tail: "Considering both options",
    startedAtMs: "1000",
  };
  view.rerender(
    taskContentElement(
      task({
        approvalMode: "auto_review",
        currentRunId: quiet.id,
        runs: [quiet],
      }),
      "2",
      {},
      "zh-CN",
    ),
  );
  assert.equal(
    view.container.querySelector(".run-stage").textContent,
    "正在处理",
  );
  // A thinking-only segment takes no place in the flow.
  assert.ok(!view.container.querySelector(".run-process-group"));
  assert.equal(screen.queryByText("Considering both options"), null);
});
test("a long tool run after commentary stays one line, then folds behind the answer", () => {
  const commentary = "I will run the full test suite.";
  const answer = "All 12 tests passed.";
  const live = {
    ...thoughtGroup,
    afterOutputCount: 1,
    firstOrder: "1",
    lastOrder: "2",
    thinking: 0,
    tools: { read: 1, bash: 1 },
    completed: { read: 1 },
    lastTool: step("2", "bash", "npm test", "running"),
    runningCount: 1,
    running: {
      order: "2",
      kind: "bash",
      target: "npm test",
      connectorNamespace: null,
      startedAtMs: null,
    },
  };
  const finished = {
    ...live,
    completed: { read: 1, bash: 1 },
    lastTool: step("2", "bash", "npm test"),
    runningCount: 0,
    running: null,
  };
  const output = {
    commentary: [commentary],
    response: "",
    responseKind: null,
    provisional: "",
    redacted: false,
    provisionalRedacted: false,
  };
  let reads = 0;
  const element = (r, revision) =>
    taskContentElement(
      task({ currentRunId: r.id, currentRunPhase: r.phase, runs: [r] }),
      revision,
      {
        runToolsCache: runToolsCacheFor(null),
        loadRunTools: async () => {
          reads += 1;
          throw new Error("A closed group does not read its records");
        },
      },
    );
  const working = (minute) => {
    const r = runWithProcess([live], {
      phase: "running",
      terminal: null,
      activity: { kind: "executing_tools", inFlight: "1" },
      elapsedMs: String(minute * 60000),
      output,
    });
    r.process.revision = String(10 + minute);
    return r;
  };

  // Minutes of tool progress after the commentary: every revision shows the
  // commentary and, below it, one line that says what goes on.
  const view = render(element(working(1), "1"));
  const replyBar = () =>
    view.container.querySelector('.message-info-bar[data-role="assistant"]');
  for (let minute = 1; minute <= 4; minute += 1) {
    if (minute > 1) view.rerender(element(working(minute), String(minute)));
    const said = screen.getByText(commentary);
    const group = view.container.querySelector(".run-process-group");
    assert.ok(group);
    assert.equal(group.textContent, "npm test");
    assert.equal(
      within(group).getByRole("button").getAttribute("aria-expanded"),
      "false",
    );
    assert.ok(view.container.querySelector(".run-stage") === null);
    assert.equal(replyBar(), null);
    assert.ok(
      said.compareDocumentPosition(group) & Node.DOCUMENT_POSITION_FOLLOWING,
    );
  }

  // The group settles. One live line stays below the text even if it stops
  // growing while the model works or the Host finishes the turn.
  let stage;
  for (const [revision, kind, expected] of [
    ["5", "writing_response", "Working"],
    ["6", "waiting_model", "Working"],
    ["7", "finalizing", "Finishing"],
  ]) {
    view.rerender(
      element(
        runWithProcess([finished], {
          phase: "running",
          terminal: null,
          activity: { kind },
          output: { ...output, provisional: answer },
        }),
        revision,
      ),
    );
    assert.equal(
      view.container.querySelector(".run-process-group").textContent,
      "1 command run · 1 file read",
    );
    const line = view.container.querySelector(".run-stage");
    assert.ok(line);
    assert.equal(replyBar(), null);
    stage ??= line;
    assert.equal(line, stage);
    assert.equal(liveLine(), expected);
    assert.ok(
      screen.getByText(answer).compareDocumentPosition(line) &
        Node.DOCUMENT_POSITION_FOLLOWING,
    );
  }

  // The finished Run folds the commentary and the group behind the answer.
  view.rerender(
    element(
      runWithProcess([finished], {
        output: { ...output, response: answer, responseKind: "final" },
      }),
      "8",
    ),
  );
  assert.ok(!view.container.querySelector(".run-stage"));
  assert.ok(replyBar().querySelector(".message-info-copy"));
  assert.equal(
    replyBar().querySelector(".message-info-model").textContent,
    "fixture-model",
  );
  const fold = screen.getByRole("button", { name: /^Completed/ });
  assert.equal(fold.getAttribute("aria-expanded"), "false");
  assert.ok(!view.container.querySelector(".run-process-group"));
  assert.equal(screen.queryByText(commentary), null);
  const reply = screen.getByText(answer);
  assert.ok(!fold.closest(".run-process-fold").contains(reply));
  assert.ok(
    fold.compareDocumentPosition(reply) & Node.DOCUMENT_POSITION_FOLLOWING,
  );
  assert.equal(reads, 0);
});
test("stopped, interrupted and failed runs summarize unfinished tool groups", () => {
  for (const phase of ["stopped", "interrupted", "failed"]) {
    const last = {
      ...thoughtGroup,
      firstOrder: "2",
      lastOrder: "2",
      tools: { edit: 1 },
      lastTool: step("2", "edit", "file", "running"),
      thinking: 0,
      unfinished: 1,
    };
    const r = runWithProcess([thoughtGroup, last], {
      phase,
      terminal: terminal(phase),
    });
    const view = render(taskContentElement(task({ runs: [r] })));
    assert.equal(view.container.querySelector(".run-process-fold"), null);
    const line = screen.getByRole("button", { name: "1 unfinished" });
    assert.equal(line.getAttribute("aria-expanded"), "false");
    cleanup();
  }
});

test("an empty, completely observed change set leaves the reply footer with the answer", () => {
  const value = run({
    fileChanges: { observation: "complete", changes: [] },
    output: { ...run().output, response: "Verified", responseKind: "final" },
  });
  const view = render(taskContentElement(task({ runs: [value] })));
  assert.equal(view.container.querySelector(".run-deliverables"), null);
  assert.ok(
    view.container.querySelector('[data-role="assistant"].message-info-bar'),
  );
});

// Task panel rules the whole App keeps that no test above reaches.

function panelTabs() {
  return document.querySelectorAll('#task-panel [role="tab"]');
}

test("empty outputs allow search and category navigation without opening files or closing the panel", async (ctx) => {
  const fixture = await renderAppFixture(ctx);
  fixture.snapshot.capabilities.typedOutputs = true;
  fixture.snapshot.tasks[0].conversationOutputs = [];
  await publishAppFixture(fixture);
  await selectRecentTask(/First task/);
  fireEvent.click(screen.getByRole("button", { name: "Open side panel" }));
  const panel = within(document.querySelector("#task-panel"));
  assert.ok(
    await panel.findByText("No outputs yet. Generated files will appear here."),
  );
  assert.equal(panel.queryByRole("tablist", { hidden: true }), null);
  const search = panel.getByRole("searchbox", { name: "Search files" });
  assert.ok(panel.getByRole("button", { name: "Show file tree" }));
  assert.equal(panel.queryByRole("listitem"), null);
  assert.ok(
    panel.queryByText(
      "Open a file or review changes from the conversation.",
    ) === null,
  );
  const user = userEvent.setup({ document });
  await user.click(panel.getByRole("button", { name: "Show more categories" }));
  await user.click(panel.getByRole("button", { name: "Videos" }));
  const back = panel.getByRole("button", { name: "Back Videos" });
  assert.equal(document.activeElement, back);
  assert.equal(panel.queryByRole("heading", { name: "File types" }), null);
  assert.equal(panel.queryByRole("listitem"), null);
  await user.type(search, "demo");
  await user.keyboard("{Escape}");
  assert.equal(search.value, "");
  assert.equal(document.activeElement, search);
  await user.keyboard("{Escape}");
  assert.equal(
    document.activeElement,
    panel.getByRole("button", { name: "Videos" }),
  );
  await user.click(panel.getByRole("button", { name: "Documents" }));
  await user.click(panel.getByRole("button", { name: "Back Documents" }));
  assert.equal(
    document.activeElement,
    panel.getByRole("button", { name: "Documents" }),
  );
  assert.equal(fixture.previews.length, 0);
});

test("draft searches stay local, empty Tasks reset them and real outputs replace the launcher", async (ctx) => {
  const fixture = await renderAppFixture(ctx);
  fixture.snapshot.capabilities.typedOutputs = true;
  for (const task of fixture.snapshot.tasks) task.conversationOutputs = [];
  await publishAppFixture(fixture);
  fireEvent.click(screen.getByRole("button", { name: "Open side panel" }));
  const panel = within(document.querySelector("#task-panel"));
  const search = () => panel.getByRole("searchbox", { name: "Search files" });
  fireEvent.change(search(), { target: { value: "draft" } });
  assert.equal(panel.queryByRole("button", { name: "Documents" }), null);
  await selectRecentTask(/First task/);
  assert.equal(search().value, "");
  fireEvent.change(search(), { target: { value: "first" } });
  await selectRecentTask(/Second task/);
  assert.equal(search().value, "");
  fireEvent.click(panel.getByRole("button", { name: "Slides" }));
  const task = fixture.snapshot.tasks[1];
  task.conversationOutputs = [
    {
      id: "0a".repeat(16),
      displayPath: "result.txt",
      runId: task.runs[0].id,
      kind: "file",
      sizeBytes: "16",
      redacted: false,
    },
  ];
  await publishAppFixture(fixture);
  await panel.findByRole("listitem");
  assert.equal(panel.queryByRole("button", { name: "Back Slides" }), null);
  assert.equal(search().value, "");
});

test("while the workspace's files cannot be read, a delivered file offers no preview from it", async (ctx) => {
  const fixture = await renderAppFixture(ctx, 1440, endedTurn, {
    "files.describe": async () => ({
      state: "ready",
      file: { kind: "file", sizeBytes: "12", previewable: true },
    }),
  });
  const output = {
    id: "0a".repeat(16),
    displayPath: "report.txt",
    sizeBytes: "12",
    redacted: false,
  };
  fixture.snapshot.capabilities.typedOutputs = true;
  fixture.snapshot.tasks[0].conversationOutputs = [
    earlierOutput,
    { ...output, runId: fixture.snapshot.tasks[0].runs[0].id },
  ];
  fixture.snapshot.tasks[0].runs[0].outputs = [output];
  await publishAppFixture(fixture);
  await selectRecentTask(/First task/);
  fireEvent.click(screen.getByRole("button", { name: "View all outputs (2)" }));
  const panel = within(document.querySelector("#task-panel"));
  await panel.findByRole("button", { name: "report.txt" });
  fixture.snapshot.workspaces[0].authorization = "reauthorization_required";
  await publishAppFixture(fixture);
  await waitFor(() =>
    assert.ok(
      panel.queryByRole("button", { name: "report.txt" }) === null,
      "the delivered file is still a preview button",
    ),
  );
  assert.ok(panel.getByRole("group", { name: "report.txt" }));
});

test("while the view cannot be synchronized, the workspace file tree is unavailable", async (ctx) => {
  const fixture = await renderAppFixture(
    ctx,
    1440,
    {},
    {
      "files.listDirectory": async () => ({
        state: "ready",
        entries: [{ name: "notes.md", kind: "file" }],
        truncated: false,
        redacted: false,
      }),
    },
  );
  await selectRecentTask(/First task/);
  fireEvent.click(screen.getByRole("button", { name: "Open side panel" }));
  fireEvent.click(screen.getByRole("button", { name: "Show file tree" }));
  await screen.findByRole("treeitem", { name: "notes.md" });
  fixture.setSnapshotFailure(true);
  await publishAppFixture(fixture);
  await waitFor(() => assert.ok(screen.queryByRole("treeitem") === null));
  assert.ok(
    within(document.querySelector("#task-panel")).getByText(
      translate("en-US", "task_panel.directory_unavailable"),
    ),
  );
});

test("leaving the Task page closes the panel's tabs; coming back opens none", async (ctx) => {
  const fixture = await renderAppFixture(ctx);
  await selectRecentTask(/First task/);
  fireEvent.click(filePreviewOpener("a.txt"));
  await act(async () =>
    fixture.previews[0].resolve({
      state: "ready",
      content: "a body",
      truncated: false,
      redacted: false,
    }),
  );
  await screen.findByText("a body");
  assert.equal(panelTabs().length, 1);
  fireEvent.click(screen.getByRole("button", { name: "Plugins", exact: true }));
  // In the very render that leaves the Task page, before the Host answers
  // the new view's scope.
  assert.equal(panelTabs().length, 0);
  await waitFor(() =>
    assert.ok(
      screen.getByText("Open a file or review changes from the conversation."),
    ),
  );
  assert.equal(panelTabs().length, 0);
  fireEvent.click(
    screen.getByRole("button", { name: "Workbench", exact: true }),
  );
  fireEvent.click(recentTaskButton(/First task/));
  // The Task shows again, from its own snapshot: its Run offers the file the
  // closed tab showed. Only then can a tab kept from before come back.
  await waitFor(() => assert.ok(filePreviewOpener("a.txt")));
  assert.equal(panelTabs().length, 0);
  assert.ok(
    screen.getByText("Open a file or review changes from the conversation."),
  );
  assert.ok(screen.queryByText("a body") === null);
});

test("App keeps a review through a missing history page and closes it only after its Run is removed", async (ctx) => {
  const fixture = await renderAppFixture(ctx, 1440, endedTurn);
  await selectRecentTask(/First task/);
  fireEvent.click(fileChangesOpener());
  await act(async () =>
    fixture.diffs[0].resolve({
      status: "ready",
      complete: true,
      redacted: false,
      content: "--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-before\n+after\n",
    }),
  );
  const change = () => reviewedFile("a.txt") ?? null;
  await waitFor(() => assert.ok(change() !== null));
  const source = fixture.snapshot.tasks[0];
  const older = source.runs[0];
  older.phase = "completed";
  older.activity = null;
  older.terminal = terminal();
  older.contentVersion = "2";
  source.runs = [
    older,
    ...Array.from({ length: 4 }, (_, index) => ({
      ...structuredClone(older),
      id: String(Number(older.id) + index + 1),
      tools: [],
      fileChanges: { observation: "complete", changes: [] },
    })),
  ];
  source.currentRunId = source.runs.at(-1).id;
  source.currentRunPhase = null;
  source.activeOperation = null;
  source.pendingUi = null;
  await publishAppFixture(fixture);
  // The turn left the loaded history, and its review needs none of it.
  await waitFor(() =>
    assert.deepEqual(
      ["11", "7"].map(
        (id) => document.querySelector(`[data-run-id="${id}"]`) !== null,
      ),
      [true, false],
    ),
  );
  assert.ok(change() !== null);
  await waitFor(() =>
    assert.ok(within(change()).queryByText("after") !== null),
  );
  assert.ok(
    within(document.querySelector("#task-panel")).queryByRole("status", {
      busy: true,
    }) === null,
  );
  source.runs = source.runs.filter((entry) => entry !== older);
  await publishAppFixture(fixture);
  await waitFor(() => assert.equal(change() === null, true));
  await waitFor(() => assert.equal(panelTabs().length, 0));
});

test("while Settings covers the panel, its file tree reads no directory; it reads again once Settings closes", async (ctx) => {
  let shortcut = () => {};
  const listings = [];
  const fixture = await renderAppFixture(
    ctx,
    1440,
    {},
    {
      onShortcut: (callback) => {
        shortcut = callback;
        return () => {};
      },
      "files.listDirectory": async (...args) => {
        listings.push(args);
        return {
          state: "ready",
          entries: [{ name: "notes.md", kind: "file" }],
          truncated: false,
          redacted: false,
        };
      },
    },
  );
  await selectRecentTask(/First task/);
  fireEvent.click(screen.getByRole("button", { name: "Open side panel" }));
  fireEvent.click(screen.getByRole("button", { name: "Show file tree" }));
  await screen.findByRole("treeitem", { name: "notes.md" });
  assert.equal(listings.length, 1);
  await act(async () => shortcut({ id: "settings.open" }));
  await screen.findByRole("button", { name: "Back to main view" });
  // A new workspace epoch starts the tree over while Settings covers it. The
  // Task's new title, in the page kept mounted under Settings, shows the
  // App took that snapshot.
  fixture.snapshot.workspaces[0].epoch = "2";
  fixture.snapshot.tasks[0].title = "First task, moved";
  await publishAppFixture(fixture);
  await waitFor(() =>
    assert.ok(screen.queryAllByText("First task, moved").length > 0),
  );
  await act(async () => new Promise((resolve) => setTimeout(resolve, 20)));
  assert.equal(listings.length, 1);
  fireEvent.click(screen.getByRole("button", { name: "Back to main view" }));
  await waitFor(() => assert.equal(listings.length, 2));
  await screen.findByRole("treeitem", { name: "notes.md" });
  assert.deepEqual(listings[1].slice(0, 4), ["3", "1", "2", ""]);
});
