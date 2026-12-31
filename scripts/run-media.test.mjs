import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";
import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";
import { deriveTaskReadingPlan } from "../frontend/src/features/tasks/assistant-output.ts";
import {
  leftMedia,
  mediaCall,
  mediaCallFailure,
  mediaTiles,
} from "../frontend/src/features/tasks/media-calls.ts";
import { translate } from "../frontend/src/i18n/runtime.ts";
import { decodeRunProcessPage } from "../frontend/src/contracts/decode-contracts.ts";
import { RunToolsCache } from "../frontend/src/features/tasks/run-tools.ts";
import {
  failedAnswer,
  processToolsFixture,
  runToolsCacheFor,
  withToolSummary,
} from "./test-support/run-tools-fixture.mjs";

const dom = new JSDOM("<!doctype html><html><body></body></html>", {
  pretendToBeVisual: true,
  url: "http://localhost/",
});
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
  CSS: { escape: (value) => value },
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});

const { act, cleanup, render, waitFor } =
  await import("./renderer-testing-library.mjs");
const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { FileMenuProvider } = await vite.ssrLoadModule(
  "/src/components/FileMenu.tsx",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { RunMedia } = await vite.ssrLoadModule(
  "/src/features/tasks/RunMedia.tsx",
);
const { RunProcess } = await vite.ssrLoadModule(
  "/src/features/tasks/RunProcess.tsx",
);
test.after(() => vite.close());
test.afterEach(() => cleanup());

const en = (id, values) => translate("en-US", id, values);

// One GenerateImage call as its Tool record says, started at `order`.
function generation(order, state, values = {}) {
  const saved = state === "saved";
  return {
    afterOutputCount: 1,
    bash: null,
    presentation: null,
    errorDetail: null,
    mcpToolName: null,
    connectorNamespace: null,
    approvalRequestId: null,
    id: `call-${order}`,
    order: String(order),
    name: "GenerateImage",
    input: '{"prompt":"the sea"}',
    progress: "",
    content: saved
      ? `{"status":"saved","path":"generated-images/${order}.png"}`
      : "",
    state: saved ? "completed" : state,
    isError: state === "failed",
    elapsedMs: "1",
    inputTruncated: false,
    progressTruncated: false,
    contentTruncated: false,
    redacted: false,
    fileRefs: saved
      ? [
          {
            id: `ref-${order}`,
            title: "",
            displayPath: `generated-images/${order}.png`,
          },
        ]
      : [],
    ...values,
  };
}
const failedWith = (order, result) =>
  generation(order, "failed", failedAnswer(JSON.stringify(result)));

// An image output, registered when its call or presentation finished.
function image(id, path, order) {
  return {
    id,
    displayPath: path,
    kind: "image",
    anchor: { afterOutputCount: 1, presentationOrder: String(order) },
    sizeBytes: "1",
    redacted: false,
  };
}
const generated = (order, registered) =>
  image(`out-${order}`, `generated-images/${order}.png`, registered);

const tileLabels = (tiles) =>
  tiles.map((tile) =>
    "output" in tile
      ? `${tile.key}=${tile.output.id}`
      : `${tile.key}=${tile.call.state}`,
  );

test("each generation holds its tile from its start, in the order the calls started, and its image takes that tile", () => {
  const calls = [
    generation(2, "running"),
    generation(3, "running"),
    generation(4, "running"),
  ].map(mediaCall);
  assert.deepEqual(tileLabels(mediaTiles([], calls, false)), [
    "call:2=generating",
    "call:3=generating",
    "call:4=generating",
  ]);
  // The third finishes first: its image fills its own tile, in place.
  const third = [calls[0], calls[1], mediaCall(generation(4, "saved"))];
  assert.deepEqual(tileLabels(mediaTiles([generated(4, 5)], third, false)), [
    "call:2=generating",
    "call:3=generating",
    "call:4=out-4",
  ]);
  // Then the first: still in the order the calls started, not finished.
  const done = [
    mediaCall(generation(2, "saved")),
    calls[1],
    mediaCall(generation(4, "saved")),
  ];
  assert.deepEqual(
    tileLabels(mediaTiles([generated(4, 5), generated(2, 6)], done, false)),
    ["call:2=out-2", "call:3=generating", "call:4=out-4"],
  );
  // Saved, but its file not registered yet: still on its way.
  assert.deepEqual(
    tileLabels(mediaTiles([], [mediaCall(generation(2, "saved"))], false)),
    ["call:2=generating"],
  );
});

test("an image no generation made joins where it was registered", () => {
  const calls = [generation(2, "running"), generation(6, "running")].map(
    mediaCall,
  );
  const presented = image("shown", "downloads/one.jpg", 4);
  assert.deepEqual(tileLabels(mediaTiles([presented], calls, false)), [
    "call:2=generating",
    "output:shown=shown",
    "call:6=generating",
  ]);
  // Without the calls, every image reads where the Host placed it.
  assert.deepEqual(
    tileLabels(
      mediaTiles([generated(6, 7), presented, generated(2, 9)], null, true),
    ),
    ["output:shown=shown", "output:out-6=out-6", "output:out-2=out-2"],
  );
  // A path saved twice shows once, where it was saved last.
  const again = [
    mediaCall(generation(2, "saved")),
    mediaCall(
      generation(5, "saved", {
        fileRefs: [
          { id: "r", title: "", displayPath: "generated-images/2.png" },
        ],
      }),
    ),
  ];
  assert.deepEqual(tileLabels(mediaTiles([generated(2, 6)], again, true)), [
    "call:5=out-2",
  ]);
});

test("a renamed image stays in the tile of the call that made it, and a deleted one leaves none", () => {
  // The file a call saved and its output have one identity.
  const calls = [2, 3, 4, 5].map((order) =>
    mediaCall(
      generation(order, "saved", {
        fileRefs: [
          {
            id: `out-${order}`,
            title: "",
            displayPath: `generated-images/${order}.png`,
          },
        ],
      }),
    ),
  );
  // They finished in another order than they started.
  const saved = [generated(5, 6), generated(3, 7), generated(2, 8)];
  const tiles = ["call:2=out-2", "call:3=out-3", "call:5=out-5"];
  assert.deepEqual(tileLabels(mediaTiles(saved, calls, true)), tiles);
  const renamed = saved.map((item) =>
    item.id === "out-5"
      ? item
      : { ...item, displayPath: `menu/${item.id}.png` },
  );
  assert.deepEqual(tileLabels(mediaTiles(renamed, calls, true)), tiles);
  // While the turn works its new name, shown by the model, is a file more.
  const shown = [...saved, image("shown", "menu/2.png", 9)];
  assert.deepEqual(tileLabels(mediaTiles(shown, calls.slice(0, 2), false)), [
    "call:2=out-2",
    "call:3=out-3",
    "output:out-5=out-5",
    "output:shown=shown",
  ]);
});

test("a failed or stopped generation says why while the turn works, and leaves no tile once it ended", () => {
  const calls = [
    mediaCall(generation(2, "saved")),
    mediaCall(failedWith(3, { status: "provider_rejected" })),
    mediaCall(failedWith(4, { status: "cancelled" })),
    mediaCall(generation(5, "running")),
  ];
  const outputs = [generated(2, 6)];
  assert.deepEqual(tileLabels(mediaTiles(outputs, calls, false)), [
    "call:2=out-2",
    "call:3=failed",
    "call:4=stopped",
    "call:5=generating",
  ]);
  // Completed, stopped, failed or interrupted alike: images only.
  assert.deepEqual(tileLabels(mediaTiles(outputs, calls, true)), [
    "call:2=out-2",
  ]);
  // None succeeded: nothing to show.
  assert.deepEqual(mediaTiles([], calls.slice(1), true), []);
});

test("a file the turn ended without reads after the files it has, in two plain words of each language", () => {
  const ended = mediaTiles([generated(2, 6), generated(3, 7)], null, true);
  assert.deepEqual(
    tileLabels([
      ...ended,
      ...leftMedia({
        making: 2,
        unanswered: 1,
        lost: 1,
        waitingForWorkspace: 1,
        savedWaitingForWorkspace: 1,
      }),
    ]),
    [
      "output:out-2=out-2",
      "output:out-3=out-3",
      "making:0=making",
      "making:1=making",
      "unanswered:0=unanswered",
      "waitingForWorkspace:0=waitingForWorkspace",
      "savedWaitingForWorkspace:0=savedWaitingForWorkspace",
      "lost:0=lost",
    ],
  );
  assert.deepEqual(leftMedia(undefined), []);
  assert.deepEqual(
    leftMedia({
      making: 0,
      unanswered: 0,
      lost: 0,
      waitingForWorkspace: 0,
      savedWaitingForWorkspace: 0,
    }),
    [],
  );
  const zh = (id) => translate("zh-CN", id);
  assert.equal(
    zh("media.making"),
    "还在生成。提交后停不了，做完会放在这里，照常扣费",
  );
  assert.equal(
    zh("media.unanswered"),
    "已提交，暂时取不到结果。会自动接着取，请不要重新生成",
  );
  assert.equal(zh("media.lost"), "没能取回");
  assert.match(zh("media.waitingForWorkspace"), /提交满 24 小时后就取不到了/);
  assert.match(
    zh("media.savedWaitingForWorkspace"),
    /关闭 MetaWork 前放回原处/,
  );
  assert.match(en("media.making"), /^Still generating\. .*charged as usual$/);
  assert.equal(en("media.lost"), "Couldn't be retrieved");
});

test("a call that left its file to the Host has the Host's one tile while the turn works, then the file's", () => {
  const calls = [
    mediaCall(generation(2, "saved", { content: '{"status":"submitted"}' })),
    mediaCall(generation(3, "running")),
  ];
  const none = { waitingForWorkspace: 0, savedWaitingForWorkspace: 0, lost: 0 };
  const shown = (outputs, left) =>
    tileLabels([...mediaTiles(outputs, calls, false), ...leftMedia(left)]);
  assert.deepEqual(shown([], { ...none, making: 0, unanswered: 1 }), [
    "call:3=generating",
    "unanswered:0=unanswered",
  ]);
  // It came while the turn still works.
  assert.deepEqual(shown([generated(9, 6)], undefined), [
    "call:3=generating",
    "output:out-9=out-9",
  ]);
});

test("a generation's failure reads as the reason its result names, and as a plain failure without one", () => {
  const says = (result) =>
    [en, (id) => translate("zh-CN", id)].map((t) =>
      t(mediaCallFailure(mediaCall(failedWith(3, result)))),
    );
  const failed = { status: "provider_rejected" };
  assert.deepEqual(says({ ...failed, reason: "insufficient_balance" }), [
    "Insufficient balance",
    "余额不足",
  ]);
  assert.deepEqual(
    says({ ...failed, reason: "quota_exhausted" })[1],
    "授权额度已用完",
  );
  assert.deepEqual(
    says({ ...failed, reason: "content_rejected" })[1],
    "内容不符合服务商要求",
  );
  assert.deepEqual(
    says({ status: "outcome_unknown", reason: "timeout" })[1],
    "生成超时",
  );
  assert.deepEqual(
    says({ status: "not_sent", reason: "previous_outcome_unknown" }),
    [
      "Not sent: an earlier one hasn't arrived yet",
      "前面有一个还没拿到，这个没有提交",
    ],
  );
  assert.deepEqual(
    says(
      JSON.parse(
        readFileSync(
          new URL(
            "../frontend/src/contracts/__fixtures__/image-not-sent.fixture",
            import.meta.url,
          ),
          "utf8",
        ),
      ),
    ),
    [
      "Not sent: couldn't find out where the shared folder is",
      "未发送：查不清共享文件夹在哪里",
    ],
  );
  // Before the Host names reasons, after a reason this version does not
  // know, and from a result that is not readable: a plain failure.
  for (const result of [
    failed,
    { status: "output_failed", reason: "cleanup_incomplete" },
    { ...failed, reason: "something_new" },
  ])
    assert.deepEqual(says(result), ["Generation failed", "生成失败"]);
  assert.equal(
    mediaCallFailure(mediaCall(generation(3, "failed", { content: "{" }))),
    "media.failed",
  );
  assert.deepEqual(says({ status: "cancelled" }), ["Stopped", "已停止"]);
});

// ---- Where a turn's images read --------------------------------------

function output(values = {}) {
  return {
    commentary: [],
    response: "",
    responseKind: null,
    provisional: "",
    redacted: false,
    provisionalRedacted: false,
    ...values,
  };
}
function interjection(id, anchor, order, state = "adopted") {
  const operationId = `send-${id}`;
  return {
    id,
    afterOutputCount: anchor,
    text: `input ${id}`,
    redacted: false,
    operationId,
    sequence: Number(id),
    adoptedTurn: null,
    order: null,
    state,
    submission: {
      operationId,
      receivedAtUnixMs: null,
      anchorRunId: "7",
      afterOutputCount: anchor,
      presentationOrder: order,
    },
  };
}
function turn({ phase = "running", tools, outputs = [], ...values }) {
  const run = withToolSummary({
    id: "7",
    submission: null,
    phase,
    terminal: phase === "running" ? null : { outcome: phase },
    activity: null,
    tools,
    additionalInputs: [],
    input: { kind: "text", text: "draw the sea", redacted: false },
    output: output(),
    ...values,
  });
  run.outputs = outputs;
  // The generations ran after the first sentence.
  for (const segment of run.process.segments) segment.afterOutputCount = 1;
  return run;
}
const flowOf = (run) =>
  deriveTaskReadingPlan({ runs: [run], inputSubmissions: [] }).runs[0].flow;
const labels = (flow) =>
  flow.map((entry) =>
    entry.kind === "assistant"
      ? entry.parts.map((part) => part.ordinal)
      : entry.kind === "media"
        ? `${entry.identity}[${entry.outputs.map((item) => item.id)}]`
        : entry.kind === "input"
          ? `user:${entry.input.id}`
          : entry.kind,
  );

test("a turn's images read after its content from the first generation on, and stay there once it completed", () => {
  const drawing = output({ commentary: ["Drawing"] });
  const started = turn({ output: drawing, tools: [generation(2, "running")] });
  assert.deepEqual(labels(flowOf(started)), [
    [0],
    "group",
    "supplement",
    "7:media:image[]",
  ]);
  // What the model writes next, and what it does, read above it.
  const writing = turn({
    output: { ...drawing, provisional: "Here it is" },
    tools: [generation(2, "saved")],
    outputs: [generated(2, 3)],
  });
  assert.deepEqual(labels(flowOf(writing)), [
    [0],
    "group",
    [1],
    "supplement",
    "7:media:image[out-2]",
  ]);
  // Completed: the same component, still after the answer and above the
  // reply's status bar.
  const done = turn({
    phase: "completed",
    output: { ...drawing, response: "Here it is", responseKind: "final" },
    tools: [generation(2, "saved")],
    outputs: [generated(2, 3)],
  });
  assert.deepEqual(labels(flowOf(done)), [
    "fold",
    [1],
    "7:media:image[out-2]",
    "supplement",
  ]);
  // Nothing generated: a turn that ended shows no component.
  for (const phase of ["completed", "stopped", "failed", "interrupted"])
    assert.equal(
      flowOf(
        turn({
          phase,
          output: { ...drawing, response: "Sorry", responseKind: "final" },
          tools: [failedWith(2, { status: "provider_rejected" })],
        }),
      ).some((entry) => entry.kind === "media"),
      false,
      phase,
    );
});

test("a turn that ended with no file at all still shows what it ended without, by kind", () => {
  const ended = (mediaJobs) =>
    labels(
      flowOf(
        turn({
          phase: "stopped",
          output: output({ commentary: ["Drawing"] }),
          tools: [failedWith(2, { status: "outcome_unknown" })],
          mediaJobs,
        }),
      ),
    );
  const none = {
    making: 0,
    unanswered: 0,
    lost: 0,
    waitingForWorkspace: 0,
    savedWaitingForWorkspace: 0,
  };
  assert.deepEqual(ended({ video: { ...none, making: 1 }, audio: none }), [
    [0],
    "group",
    "7:media:video[]",
    "supplement",
  ]);
  assert.deepEqual(
    ended({ video: { ...none, lost: 1 }, audio: { ...none, making: 2 } }),
    [[0], "group", "7:media:video[]", "7:media:audio[]", "supplement"],
  );
  assert.equal(
    ended(undefined).some((entry) => String(entry).includes("media")),
    false,
  );
});

test("after an interjection the model's reply reads above the images, which move down once", () => {
  const drawing = output({ commentary: ["Drawing"] });
  const tools = [generation(2, "running")];
  const interjected = turn({
    output: drawing,
    tools,
    additionalInputs: [interjection("1", 1, "3")],
  });
  assert.deepEqual(labels(flowOf(interjected)), [
    [0],
    "group",
    "7:media:image[]",
    "user:1",
    "supplement",
  ]);
  const answered = turn({
    output: { ...drawing, provisional: "Made it bluer" },
    tools,
    additionalInputs: [interjection("1", 1, "3")],
  });
  assert.deepEqual(labels(flowOf(answered)), [
    [0],
    "group",
    "user:1",
    [1],
    "supplement",
    "7:media:image[]",
  ]);
});

// ---- The component ------------------------------------------------------

function view(child) {
  return createElement(
    I18nContext.Provider,
    { value: { locale: "en-US", setLocale: () => {}, t: en } },
    createElement(
      FileMenuProvider,
      {
        value: {
          connected: true,
          canReference: true,
          perform: async () => null,
        },
      },
      child,
    ),
  );
}
const picture = (id) => ({
  state: "ready",
  image: {
    id,
    mediaType: "image/png",
    width: 1024,
    height: 576,
    original: null,
    securityEpoch: "1",
    src: `data:image/png;base64,${id}`,
    valid: () => true,
    current: () => true,
    subscribe: () => () => {},
    beginDecode: async () => () => {},
  },
  source: null,
  release: () => {},
});
function media(run) {
  const task = { id: "3", runs: [run] };
  const { process } = withToolSummary(run);
  return view(
    createElement(RunMedia, {
      kind: "image",
      taskId: "3",
      runId: "7",
      outputs: run.outputs,
      segments: run.process.segments,
      toolSource: {
        taskId: "3",
        runId: "7",
        securityEpoch: "1",
        cache: runToolsCacheFor(task, "1"),
        revision: process.revision,
      },
      active: run.phase === "running",
      enabled: true,
      load: async () => assert.fail("a tile shows the reduced image"),
      loadThumbnail: async (target) => picture(target.outputId),
    }),
  );
}
const tiles = (container) => [
  ...container.querySelectorAll(".reply-media-grid > .reply-media-tile"),
];

test("a placeholder says it is generating, without progress or time, and its image replaces it in place", async () => {
  const tools = [generation(2, "running"), generation(3, "running")];
  const mounted = render(media(turn({ tools })));
  await waitFor(() => assert.equal(tiles(mounted.container).length, 2));
  const [first, second] = tiles(mounted.container);
  for (const tile of [first, second]) {
    const status = tile.querySelector(".reply-media-status");
    assert.equal(status.getAttribute("aria-busy"), "true");
    assert.equal(status.dataset.state, "generating");
    // Read aloud as generating an image; shown as generating, and nothing
    // that pretends to know how far along it is.
    assert.equal(
      status.querySelector(".sr-only").textContent,
      "Generating an image",
    );
    assert.equal(
      status.querySelector('[aria-hidden="true"]').textContent,
      "Generating",
    );
    assert.doesNotMatch(status.textContent, /\d/);
  }
  // The second call finishes first; its picture fills its own tile.
  mounted.rerender(
    media(
      turn({
        tools: [tools[0], generation(3, "saved")],
        outputs: [generated(3, 4)],
      }),
    ),
  );
  await waitFor(() => assert.ok(second.querySelector("img")));
  const after = tiles(mounted.container);
  assert.equal(after.length, 2);
  assert.ok(after[0] === first, "the first tile stays");
  assert.ok(after[1] === second, "the same tile, not a new one");
  assert.ok(first.querySelector(".reply-media-status"));
  assert.equal(
    second.querySelector("button.reply-image-open").getAttribute("aria-label"),
    "Preview generated-images/3.png",
  );
});

test("a failed tile says why while the turn works and is gone once it ended, with nothing left when none succeeded", async () => {
  const tools = [
    generation(2, "saved"),
    failedWith(3, {
      status: "provider_rejected",
      reason: "insufficient_balance",
    }),
    failedWith(4, { status: "provider_rejected" }),
    failedWith(5, { status: "cancelled" }),
  ];
  const outputs = [generated(2, 6)];
  const mounted = render(media(turn({ tools, outputs })));
  await waitFor(() => assert.equal(tiles(mounted.container).length, 4));
  assert.deepEqual(
    tiles(mounted.container)
      .slice(1)
      .map((tile) => tile.textContent),
    ["Generation failedInsufficient balance", "Generation failed", "Stopped"],
  );
  for (const phase of ["completed", "stopped"]) {
    mounted.rerender(media(turn({ phase, tools, outputs })));
    await waitFor(() => assert.equal(tiles(mounted.container).length, 1));
    assert.ok(
      tiles(mounted.container)[0].querySelector("button.reply-image-open"),
    );
  }
  mounted.rerender(media(turn({ phase: "failed", tools: tools.slice(1) })));
  await waitFor(() => assert.equal(tiles(mounted.container).length, 0));
});

test("a failed step's process row says why in words, never its result's JSON, which its details keep", async () => {
  const viewed = generation(4, "failed", {
    id: "view-4",
    name: "ViewImage",
    content: '{"status":"size_limit"}',
  });
  const run = turn({
    phase: "completed",
    tools: [
      failedWith(2, { status: "provider_rejected", reason: "quota_exhausted" }),
      failedWith(3, { status: "provider_rejected" }),
      viewed,
    ],
  });
  const props = (expandedToolIds) => ({
    segment: run.process.segments[0],
    toolSource: {
      taskId: "3",
      runId: "7",
      securityEpoch: "1",
      cache: runToolsCacheFor({ id: "3", runs: [run] }, "1"),
      revision: run.process.revision,
    },
    connectorNames: new Map(),
    approvals: new Map(),
    expanded: true,
    onExpandedChange: () => {},
    expandedToolIds,
    onToolExpandedChange: () => {},
  });
  const mounted = render(view(createElement(RunProcess, props(new Set()))));
  await waitFor(() =>
    assert.equal(mounted.container.querySelectorAll("li").length, 3),
  );
  const rows = () => [...mounted.container.querySelectorAll("li")];
  const reasons = rows().map(
    (row) => row.querySelector(".run-step-reason")?.textContent ?? "",
  );
  assert.deepEqual(reasons, [
    "Authorized quota used up",
    "Generation failed",
    "Image too large to view",
  ]);
  for (const row of rows()) assert.doesNotMatch(row.textContent, /[{}"]/);
  // Opened, the step still shows what the tool returned.
  mounted.rerender(view(createElement(RunProcess, props(new Set(["view-4"])))));
  const detail = rows()[2].querySelector('[role="region"]');
  assert.ok(detail !== null, "the step's details are open");
  assert.match(detail.textContent, /\{"status":"size_limit"\}/);
  await act(async () => {});
});

test("a generation stopped with its turn reads as stopped, never as failed, and a failed one still says so", async () => {
  // The record as the Host writes it, read by the real decoder.
  const [stopped] = decodeRunProcessPage(
    {
      generation: "1",
      requestId: "1",
      state: "ready",
      securityEpoch: "1",
      revision: "1",
      total: "1",
      entries: [processToolsFixture.stoppedTool],
      nextAfterOrder: null,
    },
    "0",
  ).entries;
  const group = (tool, read = tool) => {
    const run = turn({ phase: "cancelled", tools: [tool] });
    return render(
      view(
        createElement(RunProcess, {
          segment: run.process.segments[0],
          toolSource: {
            taskId: "3",
            runId: "7",
            securityEpoch: "1",
            loader: () => new Promise(() => {}),
            cache: read
              ? runToolsCacheFor(
                  { id: "3", runs: [turn({ tools: [read] })] },
                  "1",
                )
              : new RunToolsCache(),
            revision: run.process.revision,
          },
          connectorNames: new Map(),
          approvals: new Map(),
          stopped: true,
          onExpandedChange: () => {},
          expandedToolIds: new Set(),
          onToolExpandedChange: () => {},
        }),
      ),
    ).container;
  };
  const said = (container, name) =>
    container.querySelector(name)?.textContent ?? null;
  for (const name of ["GenerateImage", "GenerateVideo", "GenerateAudio"]) {
    const container = group({ ...stopped, name });
    assert.equal(said(container, ".run-step-state"), "Stopped", name);
    assert.equal(said(container, ".run-step-reason"), null);
    assert.doesNotMatch(container.textContent, /didn't work|failed/, name);
    cleanup();
  }
  // Until its record is read, the group's line does not say which it was: not
  // read at all, or last read while the step still ran.
  const running = {
    ...stopped,
    state: "running",
    isError: false,
    content: "",
    errorDetail: null,
  };
  for (const read of [null, running]) {
    const unread = group(stopped, read);
    assert.ok(said(unread, ".run-line-body"));
    assert.doesNotMatch(unread.textContent, /didn't work|failed/);
    cleanup();
  }
  const failed = group(
    failedWith(2, {
      status: "provider_rejected",
      reason: "insufficient_balance",
    }),
  );
  assert.match(said(failed, ".run-line-body"), /didn't work$/);
  assert.equal(said(failed, ".run-step-failed"), "didn't work");
  assert.equal(said(failed, ".run-step-reason"), "Insufficient balance");
  await act(async () => {});
});
