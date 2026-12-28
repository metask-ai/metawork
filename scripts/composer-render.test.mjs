import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { createServer } from "vite";
import {
  decodedTaskFields,
  hostFixture,
} from "./test-support/host-fixture.mjs";

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});

const { ComposerFooter } = await vite.ssrLoadModule(
  "/src/features/composer/ComposerFooter.tsx",
);
const { MessageQueue } = await vite.ssrLoadModule(
  "/src/features/composer/MessageQueue.tsx",
);
const { AppShell, resolveAppColumns } = await vite.ssrLoadModule(
  "/src/app/AppShell.tsx",
);
import {
  runToolsCacheFor,
  withToolSummaries,
} from "./test-support/run-tools-fixture.mjs";
const { TaskContent } = await vite.ssrLoadModule(
  "/src/features/tasks/TaskContent.tsx",
);
const { TaskWorkspace } = await vite.ssrLoadModule(
  "/src/features/tasks/NewTaskView.tsx",
);
const { NewTaskApprovalModeMenu } = await vite.ssrLoadModule(
  "/src/features/approvals/ApprovalModeMenu.tsx",
);
const { TaskList } = await vite.ssrLoadModule(
  "/src/features/tasks/TaskList.tsx",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");

test.after(async () => {
  await vite.close();
});

const base = {
  textareaRef: { current: null },
  archived: false,
  closing: false,
  unavailable: false,
  unavailableReason: null,
  draft: { kind: "text", quotes: [], text: "" },
  attachmentsEnabled: false,
  attachmentMaxFileBytes: "3750000",
  attachmentBusy: false,
  attachmentError: null,
  attachmentModelWarning: null,
  skillCatalog: {
    availability: "ready",
    redacted: false,
    revision: "4",
    selectionRevision: "1",
    skills: [],
    issues: [],
  },
  slashCommands: [],
  composeDisabled: false,
  canSubmit: false,
  runInFlight: false,
  accessRequired: false,
  workspaceLabel: "Choose working directory",
  workspaceTitle: "Choose working directory",
  workspaceOptions: [
    {
      id: "automatic",
      label: "No working directory",
      triggerLabel: "Choose working directory",
      authorization: "available",
    },
  ],
  selectedWorkspaceOptionId: "automatic",
  workspaceEditable: true,
  modelLabel: "Claude Sonnet 4",
  modelOptions: [
    { selectionId: "claude-sonnet-4", displayName: "Claude Sonnet 4" },
  ],
  selectedModelId: "claude-sonnet-4",
  modelEditable: true,
  modelSelectionDisabled: false,
  modelSelectionPending: false,
  modelContextTitle: "Default model",
  actionDisabled: false,
  stopAction: null,
  stopDisabled: false,
  onDraftChange() {},
  onChooseAttachments() {},
  onRemoveAttachment() {},
  onSubmit() {},
  onStop() {},
  onSlashCommand() {},
  onRefreshSkillCatalog() {},
  onConfirmAccess() {},
  onSelectWorkspace() {},
  onSelectModel() {},
};

test("detached Conversation recovery stays invisible until normal send", () => {
  const required = render({
    unavailable: true,
    unavailableReason: "session_recovery_required",
    draft: { kind: "text", quotes: [], text: "Continue" },
    canSubmit: true,
  });
  assert.doesNotMatch(required, /conversation-recovery/);
  assert.doesNotMatch(required, /Restore conversation/);
  assert.match(required, /placeholder="Work with MetaWork"/);
  assert.match(required, /aria-label="Send"/);

  const restoring = render({
    unavailable: true,
    unavailableReason: "session_recovery_in_progress",
    composeDisabled: true,
  });
  assert.doesNotMatch(restoring, /Restoring conversation/);
  assert.match(restoring.match(/<textarea[^>]*>/)?.[0] ?? "", /disabled/);
  assert.match(restoring, /placeholder="Work with MetaWork"/);

  const failed = render({
    unavailable: true,
    unavailableReason: "session_recovery_failed",
    draft: {
      kind: "text",
      quotes: [],
      text: "Retry without a recovery control",
    },
    canSubmit: true,
  });
  assert.doesNotMatch(failed, /Try again|Restore conversation/);
  assert.match(failed, /placeholder="Work with MetaWork"/);
  assert.match(failed, /aria-label="Send"/);
});

function relativeLuminance(hex) {
  const channels = hex
    .match(/[0-9a-f]{2}/gi)
    .map((channel) => Number.parseInt(channel, 16) / 255)
    .map((channel) =>
      channel <= 0.04045 ? channel / 12.92 : ((channel + 0.055) / 1.055) ** 2.4,
    );
  return 0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2];
}

function contrastRatio(foreground, background) {
  const foregroundLuminance = relativeLuminance(foreground);
  const backgroundLuminance = relativeLuminance(background);
  return (
    (Math.max(foregroundLuminance, backgroundLuminance) + 0.05) /
    (Math.min(foregroundLuminance, backgroundLuminance) + 0.05)
  );
}

function hasBooleanAttribute(markup, name) {
  return new RegExp(`\\b${name}=""`).test(markup);
}

test("composer explains how a text model can inspect an attached image", () => {
  assert.match(
    render({ attachmentModelWarning: "image" }),
    /This model cannot view images directly/,
  );
  assert.doesNotMatch(render(), /This model cannot view images directly/);
  assert.equal(
    translate("zh-CN", "attachment.model_warning.image"),
    "当前模型不能直接查看图片，需要时会通过视觉模型看图",
  );
});

function render(props = {}) {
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
      createElement(ComposerFooter, { ...base, ...props }),
    ),
  );
}

function renderShell(
  rightPanel,
  rightPanelOpen = false,
  left = undefined,
  contextVisible = true,
) {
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
      createElement(
        AppShell,
        {
          taskTitle: "New task",
          contextVisible,
          status: "Connected",
          onSearch() {},
          onNewTask() {},
          newTaskDisabled: false,
          navigation:
            left === null
              ? undefined
              : () => createElement("nav", null, "Primary navigation"),
          left:
            left === null
              ? null
              : () => left ?? createElement("p", null, "Tasks"),
          rightPanel,
          rightPanelOpen,
          onToggleRightPanel() {},
          onDismissRightPanel() {},
        },
        createElement("p", null, "Composer stage"),
      ),
    ),
  );
}

function renderCompletedSurface(
  assistant = "Release is ready",
  input = {
    kind: "text",
    text: "Inspect the release",
    redacted: false,
  },
  compacts = [],
  {
    pendingUi = null,
    recordingIncomplete = false,
    inputSubmissions = [],
    uiHistory = [],
    conversationCoverage = "included",
    forgotten = false,
    contextCompacted = false,
    outputs = [],
    outputsEnabled = false,
    loadAttachmentThumbnail,
    onOpenSentAttachment,
  } = {},
) {
  const task = {
    id: "3",
    inputSubmissions,
    runs: [
      {
        id: "9",
        conversationCoverage,
        editAdmitted: false,
        recovery: null,
        forgotten,
        contextCompacted,
        phase: pendingUi ? "waiting_ui" : "completed",
        execution: {
          generation: "1",
          protocol: "anthropic_messages",
          model: "fixture-model",
        },
        input,
        additionalInputs: [],
        outputs,
        output: {
          commentary: [],
          response: assistant,
          responseKind: assistant ? "final" : null,
          provisional: "",
          redacted: false,
          provisionalRedacted: false,
        },
        activity: pendingUi ? { kind: "waiting_user" } : null,
        submittedAtUnixMs: null,
        finishedAtUnixMs: null,
        instructions: null,
        memory: null,
        terminal: pendingUi
          ? null
          : {
              outcome: "completed",
              cause: null,
              diagnosticDisposition: "absent",
              recordingIncomplete,
              feedback: { guidance: "none", reason: null },
              environmentFault: null,
              modelError: null,
              executionLoss: null,
            },
        usage: { input: "12", output: "5", cacheRead: "0", cacheCreation: "0" },
        tools: [
          {
            id: "tool-1",
            order: "1",
            name: "Read",
            state: "completed",
            elapsedMs: "4",
            input: "fixture.txt",
            progress: "",
            content: "ready",
            isError: false,
            redacted: false,
            inputTruncated: false,
            progressTruncated: false,
            contentTruncated: false,
            fileRefs: [],
          },
        ],
      },
    ],
    compacts,
    pendingUi,
    uiHistory,
  };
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
      createElement(TaskContent, {
        synchronized: true,
        task: withToolSummaries(task),
        runToolsCache: runToolsCacheFor(task),
        revision: "1",
        responseDisabled: false,
        fileChangesEnabled: false,
        outputsEnabled,
        onContinueRun() {},
        onPreviewFile() {},
        loadAttachmentThumbnail,
        onOpenSentAttachment,
        onReviewFileChanges() {},
        onRespond() {},
        renderPendingUi() {
          return createElement("div", null, "Pending decision");
        },
      }),
    ),
  );
}

function renderNewTaskView(composer = null, overrides = {}) {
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
      createElement(TaskWorkspace, {
        newTask: true,
        hasWorkspace: true,
        starterConfig: overrides.starterConfig,
        composer:
          composer ??
          createElement(ComposerFooter, {
            ...base,
            approvalModeControl: createElement(NewTaskApprovalModeMenu, {
              approvalModes: [],
              approvalMode: "manual",
              disabled: false,
              onApprovalModeChange() {},
              ...overrides,
            }),
          }),
      }),
    ),
  );
}

test("terminal responses expose response and code copy without copying process UI", () => {
  const markup = renderCompletedSurface(
    "Answer\n\n```ts\nconst answer = 42;\n```",
  );
  assert.match(markup, /data-latest="true"/);
  assert.match(markup, /aria-label="Copy input"/);
  assert.match(markup, /aria-label="Copy response"/);
  assert.match(markup, /aria-label="Copy code"/);
  assert.equal((markup.match(/class="sr-only"/g) ?? []).length, 3);
  assert.equal((markup.match(/data-copy-state="idle"/g) ?? []).length, 3);
});

test("code copy keeps its band outside the code scrollport so scrollbars cannot run under it", async () => {
  // A layout-width scrollbar (WebView2) spans its scroll container's full
  // height, so the action must sit above the scrollport, not in its padding.
  const markup = renderCompletedSurface(
    "Answer\n\n```ts\nconst answer = 42;\n```",
  );
  assert.match(
    markup,
    /<div class="code-block-copyable"><button[^>]*aria-label="Copy code"[^>]*>.*?<\/button><pre class="code-block-preview" tabindex="0"/s,
  );

  const stylesheet = await readFile(
    new URL("../frontend/src/index.css", import.meta.url),
    "utf8",
  );
  const rule = (selector) => {
    const escaped = selector.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    const body = stylesheet.match(new RegExp(`\\n${escaped} \\{([^}]*)\\}`));
    assert.ok(body, `missing ${selector}`);
    return Object.fromEntries(
      body[1]
        .split(";")
        .map((declaration) => declaration.trim())
        .filter(Boolean)
        .map((declaration) => {
          const colon = declaration.indexOf(":");
          return [
            declaration.slice(0, colon).trim(),
            declaration.slice(colon + 1).trim(),
          ];
        }),
    );
  };
  const preview = rule(".code-block-preview");
  const band = rule(".code-block-copyable");
  const scrollport = rule(".code-block-copyable .code-block-preview");
  const action = rule(".code-block-copy-action");

  assert.equal(band.position, "relative");
  assert.equal(scrollport["padding-top"], "0");
  assert.equal(action.position, "absolute");
  assert.ok(
    Number.parseFloat(action.top) + Number.parseFloat(action.height) <=
      Number.parseFloat(band["padding-top"]),
    "the copy action must fit inside the non-scrolling band",
  );
  // Moving the band out of the scrollport must not grow the block.
  assert.equal(
    scrollport["max-height"],
    `calc(${preview["max-height"]} - ${band["padding-top"]})`,
  );
  // The scrollport stays the keyboard target; its ring still frames the block.
  assert.match(
    stylesheet,
    /\.code-block-copyable:has\(> \.code-block-preview:focus-visible\) \{[^}]*outline: auto/,
  );
  assert.match(
    stylesheet,
    /\.code-block-copyable > \.code-block-preview:focus-visible \{[^}]*outline: none/,
  );
});

function renderTaskList(tasks, props = {}) {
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
      createElement(TaskList, {
        tasks,
        workspaces: [],
        activeTaskId: null,
        onSelectTask() {},
        ...props,
        workspaces: (props.workspaces ?? []).map((workspace) => ({
          projectEntry: workspace.kind === "manual",
          ...workspace,
        })),
        tasks: tasks.map((task) => ({
          projectId: props.workspaces?.some(
            (workspace) =>
              workspace.id === task.workspaceId && workspace.kind === "manual",
          )
            ? task.workspaceId
            : null,
          ...task,
        })),
      }),
    ),
  );
}

function tag(markup, className) {
  return markup.match(
    new RegExp(`<(?:button|textarea)[^>]*class="[^"]*${className}[^"]*"[^>]*>`),
  )?.[0];
}

test("New task opens as an editable Composer with its execution context", () => {
  const markup = render();
  assert.match(markup, /<textarea/);
  assert.match(markup, />Claude Sonnet 4</);
  assert.match(markup, />Choose working directory</);
  assert.doesNotMatch(markup, />Default</);
  assert.match(markup, /composer-workspace-context/);
  assert.equal(
    hasBooleanAttribute(markup.match(/<textarea[^>]*>/)?.[0] ?? "", "disabled"),
    false,
  );
  assert.doesNotMatch(markup, /composer-start/);
});

test("candidate model catalogs never imply a committed default", () => {
  const markup = render({
    modelLabel: "Choose a model",
    modelOptions: [
      { selectionId: "candidate-model", displayName: "Candidate model" },
    ],
    selectedModelId: "",
    modelSelectionDisabled: true,
    modelSelectionPending: true,
  });
  const trigger =
    markup.match(
      /<button[^>]*class="[^"]*composer-model-trigger[^"]*"[^>]*>/,
    )?.[0] ?? "";
  assert.match(trigger, /role="combobox"/);
  assert.match(trigger, /disabled=""/);
  assert.match(trigger, /data-placeholder=""/);
  assert.match(trigger, /aria-busy="true"/);
  assert.match(markup, />Choose a model</);
  assert.doesNotMatch(markup, />Candidate model</);
});

test("disabled model selection does not invent a pending state", () => {
  const markup = render({
    modelSelectionDisabled: true,
    modelSelectionPending: false,
  });
  const trigger =
    markup.match(
      /<button[^>]*class="[^"]*composer-model-trigger[^"]*"[^>]*>/,
    )?.[0] ?? "";
  assert.match(trigger, /disabled=""/);
  assert.doesNotMatch(trigger, /aria-busy/);
});

test("model selection keeps its exact identity when display metadata is absent", () => {
  const markup = render({
    modelLabel: "deepseek-v4",
    modelOptions: [{ selectionId: "deepseek-v4", displayName: "" }],
    selectedModelId: "deepseek-v4",
  });
  assert.match(markup, />deepseek-v4</);
  assert.doesNotMatch(markup, />Available model</);
});

test("App places the brand before the sidebar and Search controls", () => {
  const markup = renderShell(null);
  const leading = markup.indexOf('class="titlebar-leading-actions"');
  const brand = markup.indexOf('aria-label="MetaWork"');
  const sidebar = markup.indexOf('aria-label="Toggle task sidebar"');
  const search = markup.indexOf('aria-label="Search"');
  const context = markup.indexOf('class="titlebar-context"');
  assert.ok(leading >= 0 && brand > leading && sidebar > brand);
  assert.ok(search > sidebar && context > search);
  assert.equal(markup.match(/aria-label="MetaWork"/g)?.length, 1);
  assert.doesNotMatch(markup, /<kbd>.*K<\/kbd>/);
  assert.doesNotMatch(markup, /<span>Search<\/span>/);
  assert.doesNotMatch(markup, /title="Search"/);
});

test("a closed empty side panel reserves no space but keeps its layout toggle", () => {
  const markup = renderShell(null);
  assert.match(markup, /id="task-panel"/);
  assert.match(markup, /aria-hidden="true"/);
  assert.match(markup, /aria-controls="task-panel"/);
  assert.match(markup, /aria-label="Open side panel"/);
  const openEmpty = renderShell(null, true);
  assert.match(openEmpty, /id="task-panel"/);
  assert.match(openEmpty, /data-right-panel-open="true"/);
  assert.match(openEmpty, /aria-label="Hide side panel"/);
  assert.match(markup, /data-right-panel-open="false"/);
});

test("a closed Task Panel keeps its shell but unmounts its content", () => {
  const closed = renderShell(createElement("p", null, "Private panel body"));
  assert.match(closed, /id="task-panel"/);
  assert.match(closed, /aria-hidden="true"/);
  assert.doesNotMatch(closed, /Private panel body/);

  const open = renderShell(
    createElement("p", null, "Private panel body"),
    true,
  );
  assert.match(open, /aria-hidden="false"/);
  assert.match(open, /Private panel body/);
  assert.match(open, /aria-label="Resize side panel"/);
});

test("bounded proportional columns preserve both docked minimums", () => {
  const resolve = (viewportWidth, leftOpen, leftWidth = 320) =>
    resolveAppColumns({
      containerWidth: viewportWidth,
      leftOpen,
      leftWidth,
      navigationWidth: 56,
      rightOpen: true,
      rightShare: 1 / 3,
    });

  assert.deepEqual(resolve(1440, true), {
    dockedLeftWidth: 376,
    dockedListWidth: 320,
    leftMaximum: 480,
    availableWidth: 1064,
    docked: true,
    middleWidth: 704,
    rightWidth: 360,
    rightMinimum: 360,
    rightMaximum: 704,
    rightShare: 1 / 3,
  });
  assert.deepEqual(resolve(1200, true), {
    dockedLeftWidth: 376,
    dockedListWidth: 320,
    leftMaximum: 480,
    availableWidth: 824,
    docked: true,
    middleWidth: 464,
    rightWidth: 360,
    rightMinimum: 360,
    rightMaximum: 464,
    rightShare: 1 / 3,
  });
  assert.deepEqual(
    {
      docked: resolve(1256, true, 480).docked,
      middleWidth: resolve(1256, true, 480).middleWidth,
      rightWidth: resolve(1256, true, 480).rightWidth,
    },
    { docked: true, middleWidth: 360, rightWidth: 360 },
  );
  assert.deepEqual(
    {
      docked: resolve(960, false).docked,
      middleWidth: resolve(960, false).middleWidth,
      rightWidth: resolve(960, false).rightWidth,
    },
    { docked: true, middleWidth: 544, rightWidth: 360 },
  );
  assert.equal(resolve(1200, true, 480).docked, false);
  assert.equal(resolve(960, true).docked, false);
  assert.equal(resolve(820, true, 480).middleWidth, 360);
  assert.equal(resolve(390, true).dockedLeftWidth, 0);

  const ultrawide = resolve(2560, true);
  assert.equal(ultrawide.docked, true);
  assert.equal(ultrawide.rightWidth, 728);
  assert.equal(ultrawide.middleWidth, 1456);
});

test("Settings uses the global stage without retaining the Task sidebar", () => {
  const markup = renderShell(null, false, null);
  assert.doesNotMatch(markup, /id="workspace-sidebar"/);
  assert.doesNotMatch(markup, /aria-controls="workspace-sidebar"/);
  assert.match(markup, /data-left-open="false"/);
});

test("Assistant reply is primary and completed does not add a redundant outcome", () => {
  const markup = renderCompletedSurface();
  assert.match(markup, /class="ai-conversation"/);
  assert.match(markup, /class="ai-message(?: [^"]*)?" data-role="user"/);
  assert.match(
    markup,
    /class="ai-message run-assistant-output" data-role="assistant"/,
  );
  assert.match(markup, /Release is ready/);
  assert.doesNotMatch(markup, /Read|Work completed/);
  const empty = renderCompletedSurface("");
  assert.match(empty, /This turn returned no final response/);
  assert.doesNotMatch(empty, /Work completed/);
});

test("a completed response with a recording gap shows the Host warning once", () => {
  const markup = renderCompletedSurface("Release is ready", undefined, [], {
    recordingIncomplete: true,
  });
  assert.match(markup, /Release is ready/);
  assert.equal(
    (
      markup.match(
        /Some process details or response content were not fully retained/g,
      ) ?? []
    ).length,
    1,
  );
  assert.doesNotMatch(
    markup,
    /Work failed|This turn returned no final response/,
  );
});

test("pending UI follows the unified Assistant output without technical history", () => {
  const markup = renderCompletedSurface(
    "Review this before continuing",
    undefined,
    [],
    {
      uiHistory: [
        {
          requestId: "request-resolved",
          runId: "9",
          order: "2",
          kind: "permission",
          state: "allowed_once",
          agentRequestId: "agent-request-resolved",
          permission: null,
          detail: "allowed",
          itemCount: 1,
          detailTruncated: false,
          redacted: false,
        },
      ],
      pendingUi: {
        requestId: "request-pending",
        runId: "9",
        order: "3",
        redacted: false,
        kind: "permission",
        tool: "Bash",
        presentation: null,
        args: "npm test",
        availableChoices: ["deny_once", "allow_once"],
      },
    },
  );
  const assistant = markup.indexOf("Review this before continuing");
  const pending = markup.indexOf("Pending decision");
  assert.ok(assistant < pending);
  assert.match(markup, />Waiting for you</);
  // The running Run keeps its tool group as a closed summary row.
  assert.match(markup, /run-process-group" data-expanded="false"/);
  assert.match(markup, />1 file read</);
  assert.doesNotMatch(markup, /run-steps/);
  assert.doesNotMatch(markup, /fixture\.txt|>ready<|Resolved decision/);
});

test("Task content keeps Tool and Run metadata out of the reading flow", () => {
  const markup = renderCompletedSurface();
  assert.match(markup, /Inspect the release/);
  assert.match(markup, /Release is ready/);
  assert.doesNotMatch(markup, /Read|fixture\.txt|tokens|runId/);
});

test("a turn the model no longer remembers says so beside its owning Run", () => {
  const markup = renderCompletedSurface(
    "The interrupted response remains visible",
    undefined,
    [],
    { conversationCoverage: "excluded", forgotten: true },
  );
  const exchange = markup.search(/class="ai-exchange(?: |")/);
  const input = markup.indexOf("Inspect the release", exchange);
  const notice = markup.indexOf(
    "The model does not remember this turn. If it still matters, describe it again.",
    exchange,
  );
  assert.ok(exchange >= 0 && input > exchange && notice > input);
  assert.equal(
    (markup.match(/run-conversation-coverage-notice/g) ?? []).length,
    1,
  );
  assert.doesNotMatch(markup.slice(0, exchange), /projection-notice/);
});

test("Task content displays the selected Skill and message body", () => {
  const markup = renderCompletedSurface("Review complete", {
    kind: "skill",
    skillId: "builtin.review",
    catalogRevision: "17",
    invocationName: "review",
    displayName: "Review",
    argumentValues: ["src/main.zig"],
    redacted: false,
  });
  assert.match(markup, /skill-message-tag/);
  assert.match(markup, />Review<\/span>/);
  assert.match(markup, />src\/main\.zig</);
});

test("Task content renders multimodal history as metadata-only attachment chips", () => {
  const markup = renderCompletedSurface("Analysis complete", {
    kind: "multimodal",
    text: "Inspect these files",
    attachments: [
      {
        kind: "image",
        format: "png",
        displayName: "diagram.png",
        mediaType: "image/png",
        sizeBytes: "2048",
        media: false,
        redacted: false,
      },
      {
        kind: "image",
        format: "webp",
        displayName: "brief.webp",
        mediaType: "image/webp",
        sizeBytes: "4096",
        media: false,
        redacted: false,
      },
    ],
    redacted: false,
  });

  assert.match(markup, /task-input-attachments/);
  assert.match(markup, /diagram\.png/);
  assert.match(markup, /brief\.webp/);
  assert.match(markup, /2 KB/);
  // An image sent before its identity was recorded keeps the format label and
  // stays static: no box is reserved and nothing is offered to click.
  assert.doesNotMatch(markup, /attachment-thumbnail/);
  assert.match(markup, />PNG</);
  assert.doesNotMatch(markup, /attachmentToken|token|file:\/\/|\/Users\//);
});

test("a sent image chip reserves the same box and keeps the rest static", () => {
  const attachment = (overrides) => ({
    kind: "image",
    format: "png",
    displayName: "diagram.png",
    sizeBytes: "2048",
    media: true,
    redacted: false,
    ...overrides,
  });
  const markup = renderCompletedSurface(
    "Analysis complete",
    {
      kind: "multimodal",
      text: "Inspect these files",
      attachments: [
        attachment({}),
        // Above the published derivation ceiling: the chip still shows what
        // was attached but offers no entry that is certain to fail.
        attachment({
          displayName: "huge.jpg",
          format: "jpeg",
          sizeBytes: String(64 * 1024 * 1024 + 1),
        }),
        // No media to ask for, a redacted record, and a plain file each keep
        // the static chip.
        attachment({ displayName: "legacy.png", media: false }),
        attachment({ displayName: "secret.png", redacted: true }),
        {
          kind: "file",
          displayName: "notes.txt",
          sizeBytes: "12",
          redacted: false,
        },
      ],
      redacted: false,
    },
    [],
    {
      loadAttachmentThumbnail: () => Promise.resolve({ state: "error" }),
      onOpenSentAttachment() {},
    },
  );
  assert.equal(markup.match(/class="attachment-thumbnail"/g)?.length, 2);
  // The viewer entry follows the original, not its thumbnail: the chip
  // within the viewer ceiling opens before, or without, a decoded thumbnail.
  assert.equal(markup.match(/attachment-thumbnail-open/g)?.length, 1);
  assert.match(
    markup,
    /attachment-thumbnail-open[^>]*aria-label="[^"]*diagram\.png"/,
  );
  assert.match(markup, /diagram\.png/);
  assert.match(markup, /legacy\.png/);
  assert.match(markup, /lucide-file-text/);
  // The identity itself never reaches the transcript.
  assert.doesNotMatch(markup, /originalName|thumbnailName|file:\/\/|\/Users\//);
});

test("Task content marks redacted Text and Skill inputs consistently", () => {
  const text = renderCompletedSurface("Review complete", {
    kind: "text",
    text: "Inspect [redacted]",
    redacted: true,
  });
  const skill = renderCompletedSurface("Review complete", {
    kind: "skill",
    skillId: "builtin.review",
    catalogRevision: "8",
    invocationName: "review",
    displayName: "Review",
    argumentValues: ["[redacted]"],
    redacted: true,
  });

  assert.match(text, /Sensitive values were hidden/);
  assert.match(skill, /Sensitive values were hidden/);
});

test("a compaction leaves one line that closes its turn, with no size and nothing to press", () => {
  const manual = (phase, cause = null) => ({
    operationId: "11",
    afterRunId: "9",
    conversationCoverage: "included",
    phase,
    cause,
    beforeContextTokens: "10000",
    afterContextTokens: "4000",
    usage: { input: "5", output: "2", cacheRead: "0", cacheCreation: "0" },
  });
  const line =
    /<p class="conversation-compaction" data-state="([a-z]+)" role="status">(.*?)<\/p>/g;
  const lines = (compacts, options) => {
    const markup = renderCompletedSurface(
      "Release is ready",
      undefined,
      compacts,
      options,
    );
    assert.doesNotMatch(markup, /10000|4000|10K|4K/);
    const found = [...markup.matchAll(line)];
    for (const match of found) {
      assert.doesNotMatch(match[2], /<button|<a /);
      assert.ok(match.index > markup.indexOf("Release is ready"));
    }
    return found.map((match) => [
      match[1],
      match[2].match(/<span>(.*?)<\/span>/)[1],
    ]);
  };
  const done = [["compacted", "Context compacted"]];
  assert.deepEqual(lines([]), []);
  assert.deepEqual(lines([manual("compacted")]), done);
  assert.deepEqual(lines([], { contextCompacted: true }), done);
  assert.deepEqual(
    lines([manual("compacted")], { contextCompacted: true }),
    done,
  );
  assert.deepEqual(lines([manual("compacting")]), [
    ["compacting", "Compacting context…"],
  ]);
  assert.deepEqual(lines([manual("failed", "agent_failure")]), [
    ["failed", "Context compaction failed"],
  ]);
  assert.deepEqual(lines([manual("no_change")]), []);
});

test("new Task places the Composer after the outcome prompt", () => {
  const markup = renderNewTaskView(
    createElement("footer", { "data-test": "draft-composer" }, "Composer"),
  );
  const prompt = markup.indexOf("What would you like to do today?");
  const composer = markup.indexOf('data-test="draft-composer"');
  assert.ok(prompt >= 0 && composer > prompt);
  assert.match(
    markup,
    /class="new-task-greeting">What would you like to do today\?<\/h2>/,
  );
  assert.doesNotMatch(markup, /new-task-infinity|<canvas|METAWORK/);
  assert.doesNotMatch(markup, /task-examples|task-example/);
});

test("new Task renders compact capability starters above the Composer and gates scheduled automation", () => {
  const full = renderNewTaskView(
    createElement("footer", { "data-test": "draft-composer" }, "Composer"),
    {
      starterConfig: {
        disabled: false,
        contextBlocked: false,
        scheduledTasksAvailable: true,
        targetTextareaRef: { current: null },
        onApplyPrompt() {
          return true;
        },
      },
    },
  );
  const automation = full.indexOf("Scheduled automation");
  const plugins = full.indexOf("Plugin collaboration");
  const workspace = full.indexOf("Local workspace");
  const composer = full.indexOf('data-test="draft-composer"');
  assert.ok(automation >= 0 && plugins > automation && workspace > plugins);
  assert.ok(composer > workspace);
  assert.match(full, /Run on a schedule/);
  assert.match(full, /Use skills and connectors/);
  assert.match(full, /Analyze and edit files/);
  assert.doesNotMatch(full, /capability-card-arrow/);

  const withoutSchedule = renderNewTaskView(
    createElement("footer", { "data-test": "draft-composer" }, "Composer"),
    {
      starterConfig: {
        disabled: false,
        contextBlocked: true,
        scheduledTasksAvailable: false,
        targetTextareaRef: { current: null },
        onApplyPrompt() {
          return true;
        },
      },
    },
  );
  assert.equal(withoutSchedule.includes("Scheduled automation"), false);
  assert.match(withoutSchedule, /data-hidden="true"/);
});

test("new Task keeps its approval choice inside the Composer toolbar without details", () => {
  for (const [mode, label] of [
    ["manual", "Manual approval"],
    ["auto_review", "Automatic approval"],
    ["full_access", "Full access"],
  ]) {
    const markup = renderNewTaskView(null, {
      approvalModes: ["manual", "auto_review", "full_access"],
      approvalMode: mode,
    });
    assert.match(markup, /aria-label="Approval mode"/);
    assert.ok(markup.includes(label));
    assert.ok(
      markup.indexOf('id="new-task-permission-profile"') >
        markup.indexOf('class="ai-composer-toolbar"'),
    );
    assert.doesNotMatch(
      markup,
      /new-task-permission"|permission-policy-boundary|Remembered across restarts|additional usage charges|AgentCore protections/,
    );
  }
});

test("approval surfaces keep a usable narrow mode selector and dark parameter contrast", async () => {
  const css = await readFile(
    join(process.cwd(), "frontend/src/index.css"),
    "utf8",
  );
  assert.match(css, /\.task-approval-trigger\s*\{[^}]*min-height:\s*44px/);
  assert.match(
    css,
    /\.dark \.ai-intervention \.code-block-preview\s*\{[^}]*color:\s*var\(--ui-content-primary\);[^}]*background:\s*var\(--ui-surface-panel-2\)/,
  );
  assert.match(
    css,
    /\.ai-intervention button:focus-visible\s*\{[^}]*outline:\s*2px solid var\(--ui-focus-ring\)/,
  );
});

test("New task keeps the titlebar quiet while a real Task retains context", () => {
  const quiet = renderShell(null, false, undefined, false);
  assert.doesNotMatch(quiet, /No workspace|New task/);

  const contextual = renderShell(null, false, undefined, true);
  assert.doesNotMatch(contextual, /No workspace/);
  assert.match(contextual, /New task/);
});

test("App semantic text colors meet WCAG AA contrast", async () => {
  const tokens = await readFile(
    join(process.cwd(), "frontend/src/styles/metask-tokens.css"),
    "utf8",
  );
  const color = (name) => {
    const match = tokens.match(new RegExp(`${name}:\\s*(#[0-9a-f]{6})`, "i"));
    assert.ok(match, `Missing color token: ${name}`);
    return match[1];
  };
  const surfaces = [
    "--metask-light-canvas",
    "--metask-light-raised",
    "--metask-light-panel",
    "--metask-light-panel-2",
  ].map(color);
  const foregrounds = [
    "--metask-light-text",
    "--metask-light-text-muted",
    "--metask-primary-deep",
    "--metask-state-warning-ink",
  ].map(color);
  const pairs = surfaces.flatMap((background) =>
    foregrounds.map((foreground) => [foreground, background]),
  );
  for (const [foreground, background] of pairs) {
    assert.ok(
      contrastRatio(foreground, background) >= 4.5,
      `${foreground} on ${background} falls below WCAG AA`,
    );
  }
});

test("a new Task draft is editable before its first send", () => {
  const markup = render({
    draft: { kind: "text", quotes: [], text: "Ship the release" },
    canSubmit: true,
    workspaceLabel: "alpha",
    workspaceTitle: "/repo/alpha",
    workspaceOptions: [
      {
        id: "1",
        label: "alpha",
        authorization: "available",
      },
    ],
    selectedWorkspaceOptionId: "1",
  });
  assert.match(markup, /<textarea/);
  assert.match(markup, />Ship the release</);
  assert.equal(
    hasBooleanAttribute(markup.match(/<textarea[^>]*>/)?.[0] ?? "", "disabled"),
    false,
  );
  assert.doesNotMatch(tag(markup, "composer-send") ?? "", /disabled/);
});

test("an active Run with content shows only Send", () => {
  const markup = render({
    draft: { kind: "text", quotes: [], text: "Keep working" },
    stopAction: "run",
  });
  assert.doesNotMatch(markup, /aria-label="Stop task"|composer-stop/);
  assert.match(markup, /class="[^\"]*composer-send/);
});

test("a whitespace-only draft shows Stop when running and disabled Send when idle", () => {
  const draft = { kind: "text", quotes: [], text: " \n" };
  for (const stopAction of ["run", "compact"]) {
    const markup = render({ draft, stopAction });
    assert.match(markup, /composer-stop/);
    assert.doesNotMatch(markup, /aria-label="Send"/);
  }
  const idle = render({ draft });
  assert.match(
    idle,
    /<button(?=[^>]*aria-label="Send")(?=[^>]*disabled)[^>]*>/,
  );
  assert.doesNotMatch(idle, /composer-stop/);
});

test("drafts with content that is not yet sendable keep disabled Send", () => {
  const drafts = [
    {
      kind: "multimodal",
      quotes: [],
      text: "",
      attachments: [
        {
          kind: "file",
          token: "draft-file",
          displayName: "notes.txt",
          sizeBytes: "12",
        },
      ],
    },
    {
      kind: "skill",
      quotes: [],
      skillId: "review",
      invocationName: "review",
      displayName: "Review",
      catalogRevision: "4",
      selectionRevision: "1",
      argumentNames: [],
      argumentValues: [],
      maxValues: 0,
    },
  ];
  for (const draft of drafts) {
    for (const stopAction of ["run", "compact"]) {
      const markup = render({ draft, stopAction, canSubmit: false });
      assert.match(
        markup,
        /<button(?=[^>]*aria-label="Send")(?=[^>]*disabled)[^>]*>/,
      );
      assert.doesNotMatch(markup, /composer-stop/);
    }
  }
});

test("image chips reserve a thumbnail box and only offer a viewer within the Host ceiling", () => {
  const draft = {
    kind: "multimodal",
    quotes: [],
    text: "Check these",
    attachments: [
      {
        kind: "image",
        format: "png",
        token: "a".repeat(48),
        displayName: "small.png",
        sizeBytes: "2048",
      },
      {
        kind: "image",
        format: "jpeg",
        token: "b".repeat(48),
        displayName: "huge.jpg",
        sizeBytes: String(64 * 1024 * 1024 + 1),
      },
      // Past the WebView limits the viewer shows a fit of it, so it opens.
      {
        kind: "image",
        format: "png",
        token: "d".repeat(48),
        displayName: "large.png",
        sizeBytes: String(10 * 1024 * 1024 + 1),
      },
      {
        kind: "file",
        token: "c".repeat(48),
        displayName: "notes.txt",
        sizeBytes: "12",
      },
    ],
  };
  const markup = render({
    draft,
    attachmentsEnabled: true,
    onOpenAttachment: () => {},
  });
  // Every image reserves the box; a plain file keeps the generic icon.
  assert.equal(markup.match(/class="attachment-thumbnail"/g)?.length, 3);
  assert.match(markup, /small\.png/);
  assert.match(markup, /huge\.jpg/);
  assert.match(markup, /lucide-file-text/);
  // The viewer entry depends on the original alone: present before any
  // thumbnail decoded, and never for an original past the derivation limit.
  assert.equal(markup.match(/attachment-thumbnail-open/g)?.length, 2);
  assert.match(
    markup,
    /attachment-thumbnail-open[^>]*aria-label="[^"]*small\.png"/,
  );
  // Chips still carry no path, hash or upload progress.
  assert.doesNotMatch(markup, /file:\/\/|\/Users\/|sha256|progress/);
});

test("image chips fall back to the format label with no thumbnail loader", () => {
  const markup = render({
    draft: {
      kind: "multimodal",
      quotes: [],
      text: "",
      attachments: [
        {
          kind: "image",
          format: "webp",
          token: "d".repeat(48),
          displayName: "shot.webp",
          sizeBytes: "900",
        },
      ],
    },
    attachmentsEnabled: true,
  });
  assert.match(markup, /composer-attachment-kind[^>]*>WEBP</);
});

test("an unavailable workspace preserves editable text and offers folder reselection", () => {
  const markup = render({
    draft: { kind: "text", quotes: [], text: "Keep this draft" },
    accessRequired: true,
    workspaceLabel: "/repo/alpha",
    workspaceTitle: "/repo/alpha",
  });
  assert.match(markup, />Keep this draft</);
  assert.match(markup, /data-state="reauthorization-required"/);
  assert.equal(
    hasBooleanAttribute(markup.match(/<textarea[^>]*>/)?.[0] ?? "", "disabled"),
    false,
  );
  assert.match(tag(markup, "composer-send") ?? "", /disabled/);
});

test("Composer puts Workspace selection before the model only for a new Task", () => {
  const draft = render();
  const toolbar = draft.indexOf('class="composer-context-actions"');
  const selection = draft.indexOf('class="composer-workspace-context"');
  const model = draft.indexOf('class="composer-model-actions"');
  assert.ok(toolbar >= 0 && toolbar < selection && selection < model);

  const conversation = render({
    workspaceEditable: false,
    workspaceLabel: "/repo/metawork",
    workspaceTitle: "/repo/metawork",
  });
  assert.doesNotMatch(
    conversation,
    /composer-workspace-context|\/repo\/metawork/,
  );
});

test("only non-composable Task states disable the Composer", () => {
  const markup = render({
    archived: true,
    composeDisabled: true,
    modelLabel: null,
  });
  assert.match(markup.match(/<textarea[^>]*>/)?.[0] ?? "", /disabled/);
  assert.match(markup, /Restore this task to continue/);
  assert.doesNotMatch(markup, />Claude Sonnet 4</);
});

test("a poisoned Session shows a neutral unavailable Composer placeholder", () => {
  const markup = render({
    unavailable: true,
    unavailableReason: "session_poisoned",
    composeDisabled: true,
  });
  assert.match(markup.match(/<textarea[^>]*>/)?.[0] ?? "", /disabled/);
  assert.match(markup, /This task cannot continue right now/);
  assert.doesNotMatch(markup, /End this task and start a new one/);
});

test("a Conversation that is lost says so in the Composer, and one that only cannot go on now does not", () => {
  const lost =
    /This task(?:'|&#x27;)s conversation can(?:'|&#x27;)t be recovered, so it can(?:'|&#x27;)t go on\. You can still view and copy it; start a new task to continue/;
  const placeholder = (unavailableReason) =>
    render({ unavailable: true, unavailableReason }).match(
      /<textarea[^>]*>/,
    )?.[0] ?? "";
  const { continuationUnavailableReason: reported } = decodedTaskFields(
    hostFixture("conversation-lost"),
    { atRest: true },
  );
  assert.match(placeholder(reported), lost);
  assert.doesNotMatch(placeholder(reported), /right now/);
  for (const reason of [
    "checkpoint_unavailable",
    "persistence_unavailable",
    "runtime_unavailable",
    "authority_unavailable",
    "workspace_unavailable",
  ]) {
    assert.match(placeholder(reason), /This task cannot continue right now/);
    assert.doesNotMatch(placeholder(reason), lost);
  }
});

test("execution target incompatibility does not mislabel the Conversation as lost", () => {
  const markup = render({
    unavailable: true,
    unavailableReason: "execution_rebind_required",
    composeDisabled: true,
  });
  assert.match(
    markup,
    /The current execution cannot run this conversation\. Switch to an account or connection that supports the task model/,
  );
  assert.doesNotMatch(markup, /End this task and start a new one/);
});

test("a restart-detached Task keeps the Composer ready for send-time recovery", () => {
  const markup = render({
    unavailable: true,
    unavailableReason: "session_recovery_required",
    composeDisabled: false,
  });
  assert.equal(
    hasBooleanAttribute(markup.match(/<textarea[^>]*>/)?.[0] ?? "", "disabled"),
    false,
  );
  assert.match(markup, /Work with MetaWork/);
  assert.doesNotMatch(markup, />Restore conversation</);
  assert.doesNotMatch(markup, /start a new one to continue/);
});

test("terminal state takes precedence over archive state in Composer guidance", () => {
  assert.match(
    render({
      archived: true,
      closing: true,
      composeDisabled: true,
    }),
    /This task is ending/,
  );
});

test("Task list shows tasks from different workspaces without workspace controls", () => {
  const task = (id, title, workspaceId, recentOrder) => ({
    id,
    title,
    workspaceId,
    lifecycle: "open",
    deletionStatus: "idle",
    continuationAvailable: true,
    archived: false,
    unreadCompletionRunId: null,
    currentRunId: "0",
    currentRunPhase: null,
    activeOperation: null,
    recentOrder,
    inputSubmissions: [],
    runs: [],
    compacts: [],
    pendingUi: null,
    uiHistory: [],
  });
  const archived = task("3", "Archived task", "workspace-b", "3");
  archived.archived = true;
  const markup = renderTaskList(
    [
      task("1", "Alpha task", "workspace-a", "2"),
      task("2", "Beta task", "workspace-b", "1"),
      archived,
    ],
    {},
  );

  assert.match(markup, /Alpha task/);
  assert.match(markup, /Beta task/);
  assert.doesNotMatch(markup, /Archived task/);
  assert.doesNotMatch(markup, /aria-label="Archived"/);
  assert.doesNotMatch(markup, /aria-label="Pinned"/);
  assert.doesNotMatch(markup, /<h3/);
  assert.doesNotMatch(markup, /workspace-card|workspace-picker|>Add</);
});

test("Task list keeps duplicate titles free of workspace metadata", () => {
  const task = (id, workspaceId) => ({
    id,
    title: "Review changes",
    workspaceId,
    lifecycle: "open",
    deletionStatus: "idle",
    continuationAvailable: true,
    archived: false,
    unreadCompletionRunId: null,
    currentRunId: "0",
    currentRunPhase: null,
    activeOperation: null,
    recentOrder: id,
    inputSubmissions: [],
    runs: [],
    compacts: [],
    pendingUi: null,
    uiHistory: [],
  });
  const markup = renderTaskList([
    task("2", "workspace-a"),
    task("1", "workspace-b"),
  ]);

  assert.equal(
    (markup.match(/class="task-list-title-text">Review changes<\/span>/g) ?? [])
      .length,
    2,
  );
  assert.doesNotMatch(
    markup,
    /task-list-meta|\/repo\/alpha|\/repo\/beta|Default/,
  );
});

test("project and recent rows consume the Host navigation signal", () => {
  const cases = [
    {
      latestTerminal: { outcome: "stopped", cause: "resource_limit" },
      signal: null,
    },
    {
      latestTerminal: { outcome: "cancelled", cause: "timeout" },
      signal: null,
    },
    {
      latestTerminal: { outcome: "interrupted", cause: "session_close" },
      signal: "interrupted",
    },
    {
      latestTerminal: { outcome: "completed", cause: null },
      lastCompactPhase: "failed",
      signal: null,
    },
  ];
  for (const facts of cases) {
    const markup = renderTaskList(
      [
        {
          id: "3",
          workspaceId: "1",
          recentOrder: "1",
          title: "Review task",
          archived: false,
          currentRunPhase: null,
          activeOperation: null,
          unreadCompletionRunId: null,
          activeCompactPhase: null,
          ...facts,
        },
      ],
      {
        workspaces: [
          {
            id: "1",
            kind: "manual",
            displayName: "Project",
            canonicalRoot: "/project",
            recentOrder: "1",
          },
        ],
      },
    );
    assert.equal((markup.match(/data-task-id="3"/g) ?? []).length, 2);
    assert.equal(
      (markup.match(/data-signal="interrupted"/g) ?? []).length,
      facts.signal === "interrupted" ? 2 : 0,
    );
    assert.doesNotMatch(markup, /data-signal="failed"/);
    if (facts.signal === "interrupted")
      assert.match(markup, /aria-label="Interrupted"/);
  }
});

function runningTaskLists() {
  const tasks = ["1", "2", "3", "4"].map((id) => ({
    id,
    workspaceId: "1",
    title: `Task ${id}`,
    recentOrder: id,
    currentRunPhase: "running",
    signal: "running",
  }));
  const workspaces = [
    { id: "1", kind: "manual", displayName: "Project", recentOrder: "1" },
  ];
  function expectRows(expected, activeTaskId = null) {
    const markup = renderTaskList(tasks, { workspaces, activeTaskId });
    const ids = [...markup.matchAll(/data-task-id="(\d+)"/g)].map((m) => m[1]);
    assert.deepEqual(ids, [...expected, ...expected]);
  }
  return { tasks, expectRows };
}

test("stopping one of four running tasks preserves both lists", () => {
  const { tasks, expectRows } = runningTaskLists();
  expectRows(["4", "3", "2", "1"]);
  tasks[2].currentRunPhase = "stopping";
  expectRows(["4", "3", "2", "1"]);
  Object.assign(tasks[2], { currentRunPhase: null, signal: null });
  expectRows(["4", "3", "2", "1"]);
});

test("new results and manual waits lead both lists and viewing preserves order", () => {
  const { tasks, expectRows } = runningTaskLists();
  Object.assign(tasks[0], {
    currentRunPhase: null,
    signal: null,
    unreadCompletionRunId: "9",
    recentOrder: "5",
  });
  expectRows(["1", "4", "3", "2"]);
  tasks[0].unreadCompletionRunId = null;
  expectRows(["1", "4", "3", "2"], "1");

  Object.assign(tasks[1], {
    currentRunPhase: "waiting_ui",
    signal: "attention",
    recentOrder: "6",
  });
  expectRows(["2", "1", "4", "3"], "1");
});

test("Manual projects repeat their tasks while automatic tasks stay global", () => {
  const task = (id, workspaceId, overrides = {}) => ({
    id,
    title: `Task ${id}`,
    signal: null,
    workspaceId,
    archived: false,
    unreadCompletionRunId: null,
    currentRunPhase: null,
    activeOperation: null,
    recentOrder: id,
    inputSubmissions: [],
    runs: [],
    compacts: [],
    ...overrides,
  });
  const workspaces = [
    {
      id: "automatic",
      kind: "automatic",
      displayName: "Default",
      canonicalRoot: "/custom-default/random-task-directory",
      recentOrder: "0",
    },
    {
      id: "alpha",
      kind: "manual",
      displayName: "Same directory name",
      canonicalRoot: "/repo/alpha",
      recentOrder: "9007199254740993",
    },
    {
      id: "beta",
      kind: "manual",
      displayName: "Same directory name",
      canonicalRoot: "/repo/beta",
      recentOrder: "9007199254740994",
    },
    {
      id: "empty",
      kind: "manual",
      displayName: "Empty project",
      canonicalRoot: "/repo/empty",
      recentOrder: "1",
    },
  ];
  const tasks = [
    task("1", "automatic"),
    task("2", "alpha", {
      signal: "attention",
      currentRunPhase: "waiting_ui",
      permissionReviewState: "needs_user",
    }),
    task("3", "alpha", { signal: "running", currentRunPhase: "running" }),
    task("4", "alpha"),
    task("5", "beta", { archived: true }),
    task("6", "alpha", { unreadCompletionRunId: "9" }),
  ];
  const markup = renderTaskList(tasks, {
    workspaces,
    activeTaskId: "2",
  });
  const projectsStart = markup.indexOf('class="task-projects"');
  const tasksStart = markup.lastIndexOf(
    'class="task-list-heading task-recent-heading"',
  );
  assert.ok(projectsStart < tasksStart, "Projects appear above global tasks");
  const projects = markup.slice(projectsStart, tasksStart);
  const alpha = projects.slice(
    projects.indexOf('data-workspace-id="alpha"'),
    projects.indexOf('data-workspace-id="empty"'),
  );
  assert.doesNotMatch(markup, />5 tasks</);
  assert.equal((markup.match(/data-task-id="1"/g) ?? []).length, 1);
  for (const id of ["2", "3", "4", "6"])
    assert.equal(
      (markup.match(new RegExp(`data-task-id="${id}"`, "g")) ?? []).length,
      2,
    );
  assert.doesNotMatch(
    markup,
    /data-task-id="5"|data-workspace-id="automatic"|custom-default/,
  );
  assert.deepEqual(
    [...alpha.matchAll(/data-task-id="([^"]+)"/g)].map((match) => match[1]),
    ["6", "4", "3", "2"],
  );
  assert.ok(
    projects.indexOf('data-workspace-id="beta"') <
      projects.indexOf('data-workspace-id="alpha"'),
  );
  assert.match(projects, /title="\/repo\/alpha"/);
  assert.match(projects, /title="\/repo\/beta"/);
  assert.match(projects, /Archived tasks are hidden/);
  assert.match(projects, /No tasks in this project yet/);
  assert.equal((markup.match(/aria-current="page"/g) ?? []).length, 1);
  assert.match(alpha, /data-task-id="2"[^>]*aria-current="page"/);
  assert.equal((markup.match(/aria-label="Needs approval"/g) ?? []).length, 2);
  assert.equal((markup.match(/task-notification-dot/g) ?? []).length, 2);

  const suppressed = renderTaskList(tasks, {
    workspaces,
    suppressedCompletionTaskId: "6",
    synchronized: false,
  });
  assert.doesNotMatch(
    suppressed,
    /task-notification-dot|aria-label="Needs approval"|aria-label="Running"/,
  );
});

test("Redacted project paths do not appear in directory titles", () => {
  const markup = renderTaskList([], {
    workspaces: [
      {
        id: "1",
        kind: "manual",
        displayName: "Project",
        canonicalRoot: "/private/path",
        recentOrder: "1",
        redacted: true,
      },
    ],
  });
  assert.match(markup, /title="Project"/);
  assert.doesNotMatch(markup, /\/private\/path/);
});

test("Task list states how many saved Tasks this version kept unopened", () => {
  assert.doesNotMatch(renderTaskList([]), /can't open/);
  const markup = renderTaskList([], { retainedTaskCount: 2 });
  assert.match(
    markup,
    /Tasks this version can&#x27;t open: 2\. They are kept unchanged\./,
  );
});

test("New tasks and conversations share the same composer dock and autosized input", async () => {
  const css = await readFile(
    new URL("../frontend/src/index.css", import.meta.url),
    "utf8",
  );
  assert.match(
    css,
    /\.new-task-view,\s*\.composer-bar\s*\{[^}]*padding-bottom: 18px;/,
  );
  assert.doesNotMatch(
    css,
    /\.new-task-content\s+\.ai-composer(?:\s+textarea)?\s*\{[^}]*(?:min-height|border-radius|padding-top):/,
  );
  assert.doesNotMatch(css, /composer-dock-in/);
  assert.match(css, /\.composer-message > textarea\s*\{[^}]*flex: auto;/);
});

test("Navigation and task titles share the reading size without bold selection", async () => {
  const stylesheet = await readFile(
    new URL("../frontend/src/index.css", import.meta.url),
    "utf8",
  );
  const tokens = await readFile(
    new URL("../frontend/src/styles/metask-tokens.css", import.meta.url),
    "utf8",
  );
  assert.match(tokens, /--metask-text-reading: 14px;/);
  assert.match(tokens, /--text-reading: var\(--metask-text-reading\);/);
  for (const selector of [
    ".primary-navigation-label",
    ".sidebar-action",
    ".workspace-sidebar .section-label",
    ".task-project-heading",
    ".task-list-title",
  ]) {
    const rules = stylesheet
      .split(selector + " {")
      .map((block) => block.split("}")[0])
      .slice(1);
    assert.ok(
      rules.some(
        (block) =>
          block.includes("font-size: var(--text-reading);") &&
          block.includes("font-weight: 400;"),
      ),
      selector,
    );
  }
  assert.doesNotMatch(stylesheet, /\.task-group/);
  assert.doesNotMatch(
    stylesheet,
    /\.task-list-item\[aria-current="page"\] \.task-list-title\s*\{[^}]*font-weight:/,
  );
});

test("Account identity and its menu stay compact without shrinking the hit target", async () => {
  const stylesheet = await readFile(
    new URL("../frontend/src/index.css", import.meta.url),
    "utf8",
  );

  assert.match(
    stylesheet,
    /\.account-identity\s*\{[^}]*padding: 4px 0 calc\(4px \+ env\(safe-area-inset-bottom, 0px\)\);/s,
  );
  assert.match(
    stylesheet,
    /\.account-identity-trigger\s*\{[^}]*min-width: 44px;[^}]*min-height: 44px;/s,
  );
  // The update marker is a 44 × 44 icon button, styled by one rule, with
  // no text to overflow it.
  const updateMarkerRules = stylesheet.match(
    /^\.account-update-trigger\s*\{[^}]*\}/gm,
  );
  assert.equal(updateMarkerRules?.length, 1);
  assert.match(updateMarkerRules[0], /^\s*width: 44px;/m);
  assert.match(updateMarkerRules[0], /^\s*height: 44px;/m);
  assert.match(updateMarkerRules[0], /flex-shrink: 0;/);
  assert.doesNotMatch(stylesheet, /\.account-update-trigger\s*>\s*span/);
  assert.match(
    stylesheet,
    /\.account-menu\s*\{[^}]*width: min\(224px, calc\(100vw - 24px\)\);/s,
  );
  assert.match(
    stylesheet,
    /\.account-menu-heading\s*\{[^}]*padding: 8px 9px;/s,
  );
  assert.match(
    stylesheet,
    /\.account-menu-heading \.account-avatar\s*\{[^}]*width: 36px;[^}]*height: 36px;/s,
  );
});

test("New task Composer shares the conversation model trigger width budget", async () => {
  const stylesheet = await readFile(
    new URL("../frontend/src/index.css", import.meta.url),
    "utf8",
  );

  assert.doesNotMatch(
    stylesheet,
    /\.new-task-content\s+\.composer-model-context\s*\{[^}]*max-width:/s,
  );
  assert.match(
    stylesheet,
    /\.composer-model-trigger\s*\{[^}]*max-width:\s*min\(280px,\s*100%\);/s,
  );
  assert.match(
    stylesheet,
    /\.composer-model-actions\s*\{[^}]*max-width:\s*50%;/s,
  );
});

test("Task list keeps compact row density without group-owned spacing", async () => {
  const stylesheet = await readFile(
    new URL("../frontend/src/index.css", import.meta.url),
    "utf8",
  );

  assert.match(stylesheet, /\.task-list-entry\s*\{[^}]*margin-top: 1px;/s);
  assert.match(
    stylesheet,
    /\.task-list-heading \+ \.task-list-entry\s*\{[^}]*margin-top: 4px;/s,
  );
  assert.match(stylesheet, /\.task-list-title\s*\{[^}]*line-height: 20px;/s);
  assert.doesNotMatch(stylesheet, /\.task-group/);
});

test("Task completion dot consumes only the canonical unread receipt", () => {
  const completed = {
    id: "1",
    title: "Completed task",
    workspaceId: "workspace-a",
    lifecycle: "open",
    deletionStatus: "idle",
    continuationAvailable: true,
    archived: false,
    unreadCompletionRunId: "9",
    currentRunId: "0",
    currentRunPhase: null,
    activeOperation: null,
    recentOrder: "1",
    inputSubmissions: [],
    runs: [
      {
        id: "9",
        terminal: { outcome: "completed", cause: null },
      },
    ],
    compacts: [],
    pendingUi: null,
    uiHistory: [],
  };

  assert.match(renderTaskList([completed]), /task-notification-dot/);
  assert.doesNotMatch(
    renderTaskList([completed], { suppressedCompletionTaskId: "1" }),
    /task-notification-dot/,
  );
  assert.doesNotMatch(
    renderTaskList([{ ...completed, unreadCompletionRunId: null }]),
    /task-notification-dot/,
  );
});

test("the primary action follows draft presence independently of send readiness", () => {
  const markup = render({
    draft: { kind: "text", quotes: [], text: "follow up" },
    stopAction: "run",
    runInFlight: true,
    canSubmit: true,
  });
  assert.doesNotMatch(markup, /aria-label="Stop task"/);
  assert.match(markup, /aria-label="Send"/);
  assert.doesNotMatch(markup, /composer-draft-note|await adoption/);
  const stopping = render({
    draft: { kind: "text", quotes: [], text: "follow up" },
    stopAction: "run",
    stopDisabled: true,
    runInFlight: true,
    canSubmit: false,
    sendDisabledReason: "input.stopping",
  });
  assert.doesNotMatch(stopping, /aria-label="Stop task"/);
  assert.match(
    stopping,
    /<button(?=[^>]*aria-label="Send")(?=[^>]*disabled)[^>]*>/,
  );
  const empty = render({
    draft: { kind: "text", quotes: [], text: "" },
    stopAction: "run",
    runInFlight: true,
  });
  assert.match(empty, /aria-label="Stop task"/);
  assert.doesNotMatch(empty, /aria-label="Send"/);
  assert.doesNotMatch(empty, /composer-draft-note|await adoption/);
});

test("Task shows only explicit delivered Output records and hides redacted paths", () => {
  const output = {
    id: "01".repeat(16),
    displayPath: "results/年度报告.docx",
    kind: "file",
    anchor: null,
    sizeBytes: "42",
    redacted: false,
  };
  const empty = renderCompletedSurface();
  assert.doesNotMatch(empty, /class="run-files"/);
  const disabled = renderCompletedSurface("Final report", undefined, [], {
    outputs: [output],
  });
  assert.doesNotMatch(disabled, /class="run-files"/);
  const visible = renderCompletedSurface("Final report", undefined, [], {
    outputs: [output],
    outputsEnabled: true,
  });
  assert.match(visible, /class="run-files"/);
  assert.match(visible, /年度报告.docx/);
  // Its size is what the file holds now, so nothing is said before it is read.
  assert.doesNotMatch(visible, /42/);
  assert.doesNotMatch(visible, /href="(?:file:|results)/);
  assert.doesNotMatch(visible, /SHA-256|sha256|locator/);
  const hidden = renderCompletedSurface("Final report", undefined, [], {
    outputs: [{ ...output, displayPath: "", redacted: true }],
    outputsEnabled: true,
  });
  assert.match(hidden, /File path hidden/);
  assert.doesNotMatch(hidden, /年度报告|results\//);
});

test("a waiting retry reads as Retry in the queue and can only be removed", () => {
  const row = (input) =>
    renderToStaticMarkup(
      createElement(
        I18nContext.Provider,
        {
          value: {
            locale: "en-US",
            setLocale() {},
            t: (id, values) => translate("en-US", id, values),
          },
        },
        createElement(MessageQueue, {
          messages: [
            {
              submission: {
                operationId: "waiting",
                receivedAtUnixMs: null,
                presentationOrder: null,
                anchorRunId: "1",
                afterOutputCount: 0,
              },
              input,
              state: "waiting",
              reason: null,
              queue: {
                phase: "queued",
                insertBlocker: null,
                insertNotice: null,
              },
            },
          ],
          draft: { kind: "text", quotes: [], text: "" },
          draftOf: () => null,
          onAction() {},
        }),
      ),
    );
  const labels = (html) =>
    [...html.matchAll(/aria-label="([^"]+)"/g)].map((match) => match[1]);
  const retry = row({ kind: "retry" });
  assert.match(retry, /<p class="composer-queue-text">Retry<\/p>/);
  assert.deepEqual(labels(retry), ["Queued messages", "Delete"]);
  assert.deepEqual(
    labels(row({ kind: "text", text: "hello", redacted: false })).length,
    5,
  );
});

test("the first queued message says that it waits for the history, where that is what it waits for", () => {
  const list = (historyUnconfirmed, phase = "queued", runInFlight = false) =>
    renderToStaticMarkup(
      createElement(
        I18nContext.Provider,
        {
          value: {
            locale: "en-US",
            setLocale() {},
            t: (id, values) => translate("en-US", id, values),
          },
        },
        createElement(MessageQueue, {
          messages: ["first", "second"].map((operationId) => ({
            submission: {
              operationId,
              receivedAtUnixMs: null,
              presentationOrder: null,
              anchorRunId: null,
              afterOutputCount: 0,
            },
            input: { kind: "text", text: operationId, redacted: false },
            state: "waiting",
            reason: null,
            queue: { phase, insertBlocker: null, insertNotice: null },
          })),
          draft: { kind: "text", quotes: [], text: "" },
          draftOf: () => null,
          historyUnconfirmed,
          runInFlight,
          onAction() {},
        }),
      ),
    );
  const note = translate("en-US", "input.waiting_for_history");
  const said = list(true).split(note);
  assert.equal(said.length, 2);
  assert.match(said[0], />first</);
  assert.doesNotMatch(said[0], />second</);
  for (const html of [
    list(false),
    list(true, "starting"),
    list(true, "queued", true),
  ])
    assert.ok(!html.includes(note));
  // While a Run is in flight, that is why it is not stopped for one of them.
  const interrupts = (html) =>
    html
      .match(/<button[^>]*>/g)
      .filter((button) =>
        button.includes(
          `aria-label="${translate("en-US", "queue.interrupt")}"`,
        ),
      );
  const held = translate("en-US", "queue.interrupt_history_unconfirmed");
  for (const unconfirmed of [false, true]) {
    const buttons = interrupts(list(unconfirmed, "queued", true));
    assert.equal(buttons.length, 2);
    for (const button of buttons) {
      assert.equal(button.includes(`title="${held}"`), unconfirmed);
      assert.equal(/ disabled(=|\s|>)/.test(button), unconfirmed);
    }
  }
});

test("A failed queued resume names the Task blocking its Session", () => {
  const fixture = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/session-pressure.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  const markup = renderCompletedSurface("Release is ready", undefined, [], {
    inputSubmissions: [fixture.submission],
  });
  assert.match(markup, /task.*7.*could not close/);
  assert.match(markup, /Keep my draft/);
});
