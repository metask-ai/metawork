import assert from "node:assert/strict";
import test from "node:test";
import { withToolSummary } from "./test-support/run-tools-fixture.mjs";

import {
  deriveAssistantOutputParts,
  deriveRunReadingFlow,
  deriveTaskReadingPlan,
  localReadingAnchor,
} from "../frontend/src/features/tasks/assistant-output.ts";
import {
  goalStretches,
  goalStretchStart,
} from "../frontend/src/features/tasks/goal-stretch.ts";

function input(id, afterOutputCount) {
  return {
    id,
    afterOutputCount,
    text: `input ${id}`,
    redacted: false,
    operationId: `send-${id}`,
    sequence: Number(id),
    adoptedTurn: null,
    order: null,
    state: "pending",
  };
}

function readingOrder(out, inputs) {
  return deriveRunReadingFlow("7", out, inputs).map((entry) =>
    entry.kind === "input"
      ? `user:${entry.input.id}`
      : entry.parts.map((part) => part.ordinal),
  );
}

test("submission anchors interleave ordinary input without fragmenting adjacent output", () => {
  const out = output({ commentary: ["Earlier", "More"], provisional: "Tail" });
  assert.deepEqual(readingOrder(out, []), [[0, 1, 2]]);
  assert.deepEqual(readingOrder(out, [input("1", 1), input("2", 1)]), [
    [0],
    "user:1",
    "user:2",
    [1, 2],
  ]);
  assert.deepEqual(readingOrder(out, [input("1", 0)]), ["user:1", [0, 1, 2]]);
});

test("a denied operation keeps its output slot before later commentary and tools", () => {
  const out = output({
    commentary: ["Before approval", "Before Bash"],
    responseKind: "final",
    response: "Done",
  });
  const flow = deriveRunReadingFlow(
    "7",
    out,
    [],
    [],
    [],
    [{ firstOrder: "2", afterOutputCount: 2, lastTool: { kind: "bash" } }],
    [{ requestId: "1", order: "1", afterOutputCount: 1, toolName: "Write" }],
  );
  assert.deepEqual(
    flow.map((entry) =>
      entry.kind === "assistant"
        ? entry.parts.map((part) => part.content)
        : entry.kind,
    ),
    [
      ["Before approval"],
      "permission-denied",
      ["Before Bash"],
      "group",
      ["Done"],
    ],
  );
});

test("a group is given the answered requests its steps may name, by its range or before it", () => {
  const segments = [
    { firstOrder: "1", lastOrder: "1", afterOutputCount: 0, lastTool: null },
    {
      firstOrder: "3",
      lastOrder: "5",
      afterOutputCount: 0,
      lastTool: { kind: "bash" },
    },
    {
      firstOrder: "8",
      lastOrder: "10",
      afterOutputCount: 1,
      lastTool: { kind: "write" },
    },
  ];
  const flowOf = (shown = segments) =>
    deriveRunReadingFlow(
      "7",
      output({ commentary: ["Before", "Between"] }),
      [],
      [],
      [],
      shown,
      [],
      null,
      ["2", "4", "6", "12"].map((order) => ({
        requestId: `request-${order}`,
        order,
        toolName: "Bash",
      })),
    );
  const kept = (flow) =>
    flow
      .filter((entry) => entry.kind === "group")
      .map((group) => group.handled.map((item) => item.order));
  // In its group's range; before its group's first call; between groups,
  // with the next; after every group, with the last.
  assert.deepEqual(kept(flowOf()), [
    ["2", "4"],
    ["6", "12"],
  ]);
  assert.equal(
    flowOf().some((entry) => entry.kind === "permission-handled"),
    false,
  );
  // A Run whose process shows no group still shows them, on one line.
  assert.deepEqual(
    flowOf([segments[0]])
      .filter((entry) => entry.kind === "permission-handled")
      .map((entry) => entry.handled.length),
    [4],
  );
});

test("the reading plan shows what review and MetaWork's rules decided, and leaves a person's own allow out", () => {
  const record = (index, fields) => ({
    requestId: `request-${index}`,
    runId: "7",
    order: String(index),
    kind: "permission",
    answeredBy: "user",
    review: null,
    reviewReason: null,
    agentRequestId: `agent-${index}`,
    permission: { toolName: "Bash" },
    detail: "{}",
    itemCount: 1,
    detailTruncated: false,
    redacted: false,
    ...fields,
  });
  const reviewed = (outcome) => ({
    outcome,
    cause: null,
    reason: null,
    durationMs: "1000",
    usage: null,
  });
  const plan = deriveTaskReadingPlan({
    runs: [projectedRun("7", { output: output() })],
    uiHistory: [
      record(1, { state: "denied", answeredBy: "reviewer" }),
      record(2, { state: "denied", answeredBy: "policy" }),
      record(3, { state: "denied_session", answeredBy: "user" }),
      record(4, { state: "allowed_once", answeredBy: "reviewer" }),
      record(5, { state: "allowed_once", answeredBy: "policy" }),
      record(6, {
        state: "allowed_once",
        review: reviewed("needs_user"),
      }),
      record(7, { state: "allowed_once", review: reviewed("superseded") }),
      // A person's own answers: never reviewed, or no review at all.
      record(8, { state: "allowed_once", review: reviewed("not_started") }),
      record(9, { state: "allowed_always" }),
      record(10, { state: "cancelled", answeredBy: null }),
    ],
    inputSubmissions: [],
  });
  assert.deepEqual(
    plan.runs[0].denials.map((denial) => [denial.order, denial.answeredBy]),
    [
      ["1", "reviewer"],
      ["2", "policy"],
      ["3", "user"],
    ],
  );
  assert.deepEqual(
    plan.runs[0].handled.map((item) => item.order),
    ["4", "5", "6", "7"],
  );
});

test("discarded tails and decreasing anchors cannot reverse user submissions", () => {
  const inputs = [input("1", 1), input("2", 0), input("3", 257)];
  assert.deepEqual(readingOrder(output(), inputs), [
    "user:1",
    "user:2",
    "user:3",
  ]);
  assert.deepEqual(readingOrder(output({ provisional: "Retry" }), inputs), [
    [0],
    "user:1",
    "user:2",
    "user:3",
  ]);
});

test("empty sanitized slots and redacted tails retain their reading positions", () => {
  const out = output({
    commentary: ["Earlier", ""],
    provisionalRedacted: true,
  });
  const flow = deriveRunReadingFlow("7", out, [input("1", 2)]);
  assert.deepEqual(readingOrder(out, [input("1", 2)]), [[0, 1], "user:1", [2]]);
  assert.equal(flow[2].redacted, true);
  assert.equal(flow[0].redacted, false);
  assert.equal(flow[2].parts[0].disposition, "provisional");
});

test("adoption and tail classification do not change reading block identities", () => {
  const before = deriveRunReadingFlow(
    "7",
    output({ commentary: ["Earlier"], provisional: "Answer" }),
    [input("1", 1)],
  );
  const after = deriveRunReadingFlow(
    "7",
    output({
      commentary: ["Earlier"],
      response: "Answer",
      responseKind: "final",
    }),
    [{ ...input("1", 1), state: "adopted", adoptedTurn: 2, order: "4" }],
  );
  assert.deepEqual(
    before.map((entry) => entry.identity),
    after.map((entry) => entry.identity),
  );
  assert.equal(before[2].parts[0].identity, after[2].parts[0].identity);
});

function output(overrides = {}) {
  return {
    commentary: [],
    response: "",
    responseKind: null,
    provisional: "",
    redacted: false,
    provisionalRedacted: false,
    ...overrides,
  };
}

test("a provisional tail keeps its identity when classified as commentary", () => {
  const provisional = deriveAssistantOutputParts(
    "7",
    output({ provisional: "Checking" }),
  );
  const commentary = deriveAssistantOutputParts(
    "7",
    output({ commentary: ["Checking"] }),
  );

  assert.deepEqual(provisional, [
    {
      identity: "7:output:0",
      ordinal: 0,
      content: "Checking",
      disposition: "provisional",
    },
  ]);
  assert.equal(commentary[0].identity, provisional[0].identity);
  assert.equal(commentary[0].disposition, "commentary");
});

test("a provisional tail keeps its identity when classified as a response", () => {
  const provisional = deriveAssistantOutputParts(
    "9",
    output({
      commentary: ["Worked"],
      provisional: "Ready",
    }),
  );
  const response = deriveAssistantOutputParts(
    "9",
    output({
      commentary: ["Worked"],
      response: "Ready",
      responseKind: "final",
    }),
  );

  assert.equal(provisional[1].identity, "9:output:1");
  assert.equal(response[1].identity, provisional[1].identity);
  assert.equal(response[1].disposition, "final");
});

test("empty commentary retains its ordinal without producing a false tail", () => {
  const parts = deriveAssistantOutputParts(
    "11",
    output({ commentary: ["Visible", ""], provisional: "Next" }),
  );

  assert.deepEqual(
    parts.map(({ identity, ordinal, disposition }) => ({
      identity,
      ordinal,
      disposition,
    })),
    [
      { identity: "11:output:0", ordinal: 0, disposition: "commentary" },
      { identity: "11:output:1", ordinal: 1, disposition: "commentary" },
      { identity: "11:output:2", ordinal: 2, disposition: "provisional" },
    ],
  );
});

test("redacted provisional output retains a tail identity and discard removes it", () => {
  const redacted = deriveAssistantOutputParts(
    "13",
    output({ provisionalRedacted: true }),
  );
  const discarded = deriveAssistantOutputParts("13", output());

  assert.deepEqual(redacted, [
    {
      identity: "13:output:0",
      ordinal: 0,
      content: "",
      disposition: "provisional",
    },
  ]);
  assert.deepEqual(discarded, []);
});

test("an empty classified response retains the canonical output ordinal", () => {
  const parts = deriveAssistantOutputParts(
    "15",
    output({ commentary: ["Done"], responseKind: "partial" }),
  );

  assert.deepEqual(parts[1], {
    identity: "15:output:1",
    ordinal: 1,
    content: "",
    disposition: "partial",
  });
});

function positionedInput(id, anchor, order) {
  const value = input(id, anchor);
  value.submission = {
    operationId: value.operationId,
    receivedAtUnixMs: null,
    anchorRunId: "7",
    afterOutputCount: anchor,
    presentationOrder: order,
  };
  return value;
}
// An image output of the Run, placed where the reply had reached.
function image(id, anchor, order) {
  return {
    id,
    displayPath: `${id}.png`,
    kind: "image",
    anchor: { afterOutputCount: anchor, presentationOrder: order },
    sizeBytes: "1",
    redacted: false,
  };
}
// Outputs read as their kind when they share one, else as "outputs".
function outputsLabel(outputs) {
  const kinds = new Set(outputs.map((item) => item.kind));
  const kind = kinds.size === 1 ? [...kinds][0] : "outputs";
  return `${kind}:${outputs.map((item) => item.id).join("+")}`;
}
function flowLabels(flow) {
  return flow.map((entry) =>
    entry.kind === "assistant"
      ? entry.parts.map((part) => part.ordinal)
      : entry.kind === "outputs"
        ? outputsLabel(entry.outputs)
        : entry.kind === "media"
          ? `${entry.media}s:${entry.outputs.map((item) => item.id).join("+")}`
          : entry.kind === "input"
            ? `user:${entry.input.id}`
            : entry.kind,
  );
}
function projectedRun(id, overrides = {}) {
  const view = withToolSummary({
    id,
    submission: null,
    phase: "completed",
    terminal: { outcome: "completed" },
    activity: null,
    tools: [],
    outputs: [],
    additionalInputs: [],
    input: { kind: "text", text: `root ${id}`, redacted: false },
    output: output({ response: "done", responseKind: "final" }),
    ...overrides,
  });
  if (overrides.media) view.outputs = overrides.media;
  return view;
}

test("what a turn showed stays above an interjection until the turn answers it", () => {
  const shown = image("old", 1, "1");
  const plan = (state, overrides = {}) =>
    flowLabels(
      deriveTaskReadingPlan({
        runs: [
          projectedRun("7", {
            phase: "running",
            terminal: null,
            output: output({ commentary: ["original"], ...overrides }),
            media: [shown],
            additionalInputs: [
              { ...positionedInput("1", 1, "2"), state, order: "100" },
            ],
          }),
        ],
        inputSubmissions: [],
      }).runs[0].flow,
    );
  // Not taken in yet: the turn goes on above it.
  assert.deepEqual(plan("pending"), [
    [0],
    "supplement",
    "images:old",
    "user:1",
  ]);
  // Taken in: what the turn does now follows it, and moves nothing.
  assert.deepEqual(plan("adopted"), [
    [0],
    "images:old",
    "user:1",
    "supplement",
  ]);
  // Its answer reads above the picture, which moves once.
  assert.deepEqual(plan("adopted", { provisional: "adjusting" }), [
    [0],
    "user:1",
    [1],
    "supplement",
    "images:old",
  ]);
});

test("generated media follows its assistant text in terminal Runs", () => {
  const video = {
    id: "clip",
    displayPath: "clip.mp4",
    kind: "video",
    anchor: { afterOutputCount: 0, presentationOrder: "2" },
    sizeBytes: "1",
    redacted: false,
  };
  for (const responseKind of ["final", "partial"]) {
    const run = projectedRun("7", {
      output: output({
        commentary: ["Generating"],
        response: "Done",
        responseKind,
      }),
      media: [video, image("picture", 0, "1")],
      additionalInputs: [positionedInput("1", 2, "3")],
    });
    assert.deepEqual(
      flowLabels(
        deriveTaskReadingPlan({ runs: [run], inputSubmissions: [] }).runs[0]
          .flow,
      ),
      ["fold", [1], "images:picture", "videos:clip", "supplement", "user:1"],
    );
  }
});

// A Run that searched, presented a report and a screenshot, then drew a chart
// and a clip: every output carries a kind and a place, never how it was made.
function presentedRun(phase, extra = {}) {
  const place = (anchor, order) => ({
    afterOutputCount: anchor,
    presentationOrder: order,
  });
  const value = projectedRun("7", {
    phase,
    terminal: phase === "running" ? null : { outcome: phase },
    output: output({
      commentary: ["Searching", "Drawing"],
      ...(phase === "running"
        ? { provisional: "Here" }
        : { response: "Here", responseKind: "final" }),
    }),
    media: [
      {
        id: "report",
        displayPath: "report.pdf",
        kind: "file",
        anchor: place(1, "3"),
        sizeBytes: "9",
        redacted: false,
      },
      image("shot", 1, "4"),
      image("chart", 2, "7"),
      { ...image("clip", 2, "8"), displayPath: "clip.mp4", kind: "video" },
    ],
    ...extra,
  });
  value.process.segments = [processSegment("2", 1), processSegment("6", 2)];
  return value;
}
const readingPlan = (run) =>
  deriveTaskReadingPlan({ runs: [run], inputSubmissions: [] }).runs[0].flow;

test("a turn's files, images and videos read after everything it wrote, running, stopped and done", () => {
  const working = readingPlan(presentedRun("running"));
  // What the turn does now follows its text; the turn's one image component,
  // its video component and its files read below, wherever they were shown.
  assert.deepEqual(flowLabels(working), [
    [0],
    "group",
    [1],
    "group",
    [2],
    "supplement",
    "images:shot+chart",
    "videos:clip",
    "file:report",
  ]);
  const done = readingPlan(presentedRun("completed"));
  // Images, then videos, then files, below the answer.
  assert.deepEqual(flowLabels(done), [
    "fold",
    [2],
    "images:shot+chart",
    "videos:clip",
    "file:report",
    "supplement",
  ]);
  // The components keep their identities when the turn ends, and so what
  // they already show.
  const audio = {
    ...image("speech", 2, "9"),
    displayPath: "speech.mp3",
    kind: "audio",
  };
  const spoken = presentedRun("running");
  spoken.outputs = [audio, ...spoken.outputs];
  assert.deepEqual(flowLabels(readingPlan(spoken)).slice(-4), [
    "images:shot+chart",
    "videos:clip",
    "audios:speech",
    "file:report",
  ]);
  // One that is being made has its place before there is a file.
  const making = presentedRun("running");
  making.outputs = [];
  making.process.segments[1].tools = { generate_audio: 1 };
  assert.deepEqual(flowLabels(readingPlan(making)).slice(-2), [
    "supplement",
    "audios:",
  ]);
  for (const entry of done.filter(({ kind }) =>
    ["media", "outputs"].includes(kind),
  ))
    assert.ok(
      working.some(({ identity }) => identity === entry.identity),
      `${entry.identity} is another component once the turn ends`,
    );
  // A Run that stopped leaves them where they were, then says how it ended.
  assert.deepEqual(flowLabels(readingPlan(presentedRun("stopped"))).slice(-4), [
    "images:shot+chart",
    "videos:clip",
    "file:report",
    "supplement",
  ]);
});

test("what a turn changed is told only once it ended, and without completing at the end of its work", () => {
  const fileChanges = { observation: "complete", changes: [{ id: "1" }] };
  const labels = (phase) =>
    flowLabels(readingPlan(presentedRun(phase, { fileChanges })));
  assert.equal(labels("running").includes("changes"), false);
  // The finished turn tells it inside its fold.
  assert.equal(labels("completed").includes("changes"), false);
  for (const phase of ["stopped", "failed", "interrupted", "cancelled"])
    assert.deepEqual(labels(phase).slice(4, 7), [
      [2],
      "changes",
      "images:shot+chart",
    ]);
});

test("the turn knows the group its work ends on, and forgets it once a text or an answered message follows", () => {
  const work = (overrides) => {
    const value = presentedRun("running", { media: [], ...overrides });
    const [plan] = deriveTaskReadingPlan({
      runs: [value],
      inputSubmissions: [],
    }).runs;
    return plan.lastWork?.identity ?? null;
  };
  const commentary = ["Searching", "Drawing"];
  assert.equal(work({ output: output({ commentary }) }), "7:group:6");
  assert.equal(
    work({ output: output({ commentary, provisional: "Here" }) }),
    "7:output:2",
  );
  const message = positionedInput("1", 2, "9");
  assert.equal(
    work({
      output: output({ commentary }),
      additionalInputs: [{ ...message, state: "pending" }],
    }),
    "7:group:6",
  );
  assert.notEqual(
    work({
      output: output({ commentary }),
      additionalInputs: [{ ...message, state: "adopted" }],
    }),
    "7:group:6",
  );
});

test("a turn's files read together and keep the first one's identity as more arrive", () => {
  const two = [
    { ...image("a", 1, "3"), kind: "file" },
    { ...image("b", 1, "4"), kind: "file" },
  ];
  const run = (media) => {
    const value = presentedRun("running", { media });
    value.process.segments = [processSegment("2", 1)];
    return value;
  };
  const first = readingPlan(run(two.slice(0, 1)));
  const both = readingPlan(run(two));
  assert.deepEqual(flowLabels(both), [
    [0],
    "group",
    [1],
    [2],
    "supplement",
    "file:a+b",
  ]);
  assert.equal(
    both.find((entry) => entry.kind === "outputs").identity,
    first.find((entry) => entry.kind === "outputs").identity,
  );
  // An image shown between them reads in the turn's images instead.
  const split = [two[0], image("c", 1, "4"), { ...two[1], id: "b" }];
  split[2].anchor = { afterOutputCount: 1, presentationOrder: "5" };
  assert.deepEqual(
    flowLabels(readingPlan(run(split))).filter((label) =>
      String(label).includes(":"),
    ),
    ["images:c", "file:a+b"],
  );
});

test("a file presented twice in one turn reads once", () => {
  // The Host keeps one record per path.
  const again = {
    id: "report",
    displayPath: "report.pdf",
    kind: "file",
    anchor: { afterOutputCount: 2, presentationOrder: "7" },
    sizeBytes: "9",
    redacted: false,
  };
  const working = readingPlan(
    presentedRun("running", { media: [again, image("shot", 1, "4")] }),
  );
  assert.deepEqual(
    flowLabels(working).filter((label) => String(label).includes(":")),
    ["images:shot", "file:report"],
  );
});

test("two generated and two presented images of one turn read as one component of four", () => {
  // Nothing in an output says how it was made: these are four images.
  const media = [
    { ...image("g1", 1, "3"), displayPath: "generated-images/one.png" },
    { ...image("d1", 1, "4"), displayPath: "downloads/one.jpg" },
    { ...image("g2", 2, "7"), displayPath: "generated-images/two.png" },
    { ...image("d2", 2, "8"), displayPath: "downloads/two.jpg" },
  ];
  const done = readingPlan(presentedRun("completed", { media }));
  assert.deepEqual(flowLabels(done), [
    "fold",
    [2],
    "images:g1+d1+g2+d2",
    "supplement",
  ]);
});

test("an output with no place reads at the end of its kind: a file at the end of the reply, an image among the turn's images", () => {
  const extra = (phase) => ({
    media: [
      image("placed", 1, "3"),
      // An earlier output this Run updated, and a delivery from older
      // history with no kind yet.
      { ...image("earlier", 1, "1"), anchor: null, updated: true },
      {
        ...image("legacy", 1, "1"),
        displayPath: "legacy.bin",
        kind: null,
        anchor: null,
      },
    ],
    additionalInputs: phase === "failed" ? [positionedInput("1", 3, "9")] : [],
  });
  const failed = readingPlan(presentedRun("failed", extra("failed")));
  assert.deepEqual(flowLabels(failed), [
    [0],
    "group",
    [1],
    "group",
    [2],
    "images:placed+earlier",
    "null:legacy",
    "supplement",
    "user:1",
  ]);
  const done = readingPlan(presentedRun("completed", extra("completed")));
  assert.deepEqual(
    flowLabels(done).filter((label) => String(label).includes(":")),
    ["images:placed+earlier", "null:legacy"],
  );
});

test("message anchors survive discard followed by slot reuse", () => {
  const user = positionedInput("1", 1, "2");
  assert.deepEqual(flowLabels(deriveRunReadingFlow("7", output(), [user])), [
    "user:1",
  ]);
  assert.deepEqual(
    flowLabels(
      deriveRunReadingFlow(
        "7",
        output({ commentary: ["a", "b"], provisional: "retry" }),
        [user],
      ),
    ),
    [[0], "user:1", [1, 2]],
  );
});

test("local confirmation keeps its logical position and operation identity beside images", () => {
  const ref = image("old", 1, "10");
  const run = projectedRun("7", {
    phase: "running",
    terminal: null,
    output: output({ commentary: ["original"] }),
    media: [ref],
  });
  const task = { runs: [run], inputSubmissions: [] };
  const local = { operationId: "send-1", anchor: localReadingAnchor(task, 0) };
  const before = deriveRunReadingFlow("7", run.output, [], [], [local]);
  const after = deriveRunReadingFlow("7", run.output, [
    positionedInput("1", 1, "11"),
  ]);
  assert.deepEqual(
    before.map((entry) => entry.identity),
    after.map((entry) => entry.identity),
  );
});

test("terminal supplements precede trailing messages and missing anchor pages cannot hide roots", () => {
  const next = projectedRun("8", {
    submission: {
      operationId: "continue",
      anchorRunId: "7",
      afterOutputCount: 1,
      presentationOrder: "1",
      receivedAtUnixMs: null,
    },
  });
  const paged = deriveTaskReadingPlan({ runs: [next], inputSubmissions: [] });
  assert.equal(paged.runs[0].showRoot, true);
  const full = deriveTaskReadingPlan({
    runs: [projectedRun("7"), next],
    inputSubmissions: [],
  });
  assert.equal(full.runs[1].showRoot, false);
  assert.deepEqual(
    full.runs[0].flow.map((entry) => entry.kind),
    ["assistant", "supplement", "submission"],
  );
  assert.equal(full.runs[0].flow.at(-1).identity, "submission:continue");
});

test("legacy images follow Run text and precede details and old or new continuation messages", () => {
  const pictures = ["old-a", "old-b"].map((id) => ({
    ...image(id, 0, "1"),
    anchor: null,
  }));
  for (const presentationOrder of [null, "1"]) {
    const previous = projectedRun("7", {
      output: output({
        commentary: ["Earlier"],
        response: "ANSWER1",
        responseKind: "final",
      }),
      additionalInputs: [{ ...input("1", 1), state: "adopted" }],
      media: pictures,
    });
    const next = projectedRun("8", {
      submission: {
        operationId: "continue",
        anchorRunId: "7",
        afterOutputCount: 2,
        presentationOrder,
        receivedAtUnixMs: null,
      },
    });
    const plan = deriveTaskReadingPlan({
      runs: [previous, next],
      inputSubmissions: [],
    });
    assert.deepEqual(flowLabels(plan.runs[0].flow), [
      "user:1",
      "fold",
      [1],
      "images:old-a+old-b",
      "supplement",
      "submission",
    ]);
    assert.deepEqual(
      plan.runs[0].flow
        .filter((entry) => entry.kind === "media")
        .map((entry) => entry.identity),
      ["7:media:image"],
    );
    assert.equal(plan.runs[1].showRoot, false);
  }
});

function processSegment(order, anchor) {
  return {
    firstOrder: order,
    lastOrder: order,
    afterOutputCount: anchor,
    tools: { read: 1 },
    lastTool: { kind: "read", target: null },
    failed: 0,
    unfinished: 0,
    thinking: 0,
    thinkingElapsedMs: "0",
    running: null,
    runningCount: 0,
  };
}
function workedRun(extra = {}) {
  const value = projectedRun("7", {
    output: output({
      commentary: ["Checking", "Working"],
      response: "Answer",
      responseKind: "final",
    }),
    ...extra,
  });
  value.process.segments = [processSegment("1", 1), processSegment("3", 2)];
  return value;
}

test("a message queued while a Run worked reads after that Run's answer", () => {
  // Sent before the answer had text, with an attachment, so it waited and
  // became the next Run's root instead of joining this one.
  const next = projectedRun("8", {
    submission: {
      operationId: "queued",
      anchorRunId: "7",
      afterOutputCount: 1,
      presentationOrder: "4",
      receivedAtUnixMs: null,
    },
  });
  const plan = deriveTaskReadingPlan({
    runs: [workedRun(), next],
    inputSubmissions: [],
  });
  assert.deepEqual(
    plan.runs[0].flow.map((entry) => entry.kind),
    ["fold", "assistant", "supplement", "submission"],
  );
  assert.equal(plan.runs[0].flow[1].parts.at(-1).content, "Answer");
  assert.equal(plan.runs[1].showRoot, false);
});

test("a follow-up moved to a new Run reads after the previous answer", () => {
  const moved = {
    ...positionedInput("1", 2, "4"),
    sequence: 1,
    state: "transferred",
    transferredToRunId: "8",
  };
  const plan = deriveTaskReadingPlan({
    runs: [
      workedRun({ additionalInputs: [moved] }),
      projectedRun("8", {
        submission: moved.submission,
        output: output({ response: "Short answer", responseKind: "final" }),
      }),
    ],
    inputSubmissions: [],
  });
  assert.deepEqual(
    plan.runs[0].flow.map((entry) => entry.kind),
    ["fold", "assistant", "supplement", "input"],
  );
});

test("a finished Run's supplement reads above a message it never took in, even with its work after that message", () => {
  // Sent after the answer, and the Run still worked after it: the reply,
  // its supplement and its status bar end above the message.
  const unread = { ...positionedInput("1", 3, "4"), state: "unadopted" };
  const value = workedRun({ additionalInputs: [unread] });
  value.process.segments.push(processSegment("5", 3));
  const { flow } = deriveTaskReadingPlan({
    runs: [value],
    inputSubmissions: [],
  }).runs[0];
  assert.deepEqual(
    flow.map((entry) => entry.kind),
    ["fold", "assistant", "supplement", "input", "group"],
  );
});

test("an interjection the Run took in stays where it happened", () => {
  const adopted = { ...positionedInput("1", 1, "2"), state: "adopted" };
  const { flow } = deriveTaskReadingPlan({
    runs: [workedRun({ additionalInputs: [adopted] })],
    inputSubmissions: [],
  }).runs[0];
  assert.deepEqual(
    flow.map((entry) => entry.kind),
    ["input", "fold", "assistant", "supplement"],
  );
});

test("folded commentary has its own identity, so only the answer carries the reply footer", () => {
  const solo = projectedRun("9", {
    output: output({
      commentary: ["Long summary"],
      response: "Short",
      responseKind: "final",
    }),
  });
  solo.process.segments = [];
  const { flow } = deriveTaskReadingPlan({
    runs: [solo],
    inputSubmissions: [],
  }).runs[0];
  const fold = flow.find((entry) => entry.kind === "fold");
  const answer = flow.find((entry) => entry.kind === "assistant");
  assert.ok(fold && answer);
  assert.notEqual(fold.entries[0].identity, answer.identity);
});

test("legacy image-only Runs place the image and details before trailing input", () => {
  const plan = deriveTaskReadingPlan({
    inputSubmissions: [],
    runs: [
      projectedRun("7", {
        output: output(),
        additionalInputs: [input("1", 0)],
        media: [{ ...image("old", 0, "1"), anchor: null }],
      }),
    ],
  });
  assert.deepEqual(flowLabels(plan.runs[0].flow), [
    "images:old",
    "supplement",
    "user:1",
  ]);
});

test("a user interjection stays visible before the single completed fold", () => {
  const r = projectedRun("7", {
    output: output({
      commentary: ["Checking", "Resuming"],
      response: "Ready",
      responseKind: "final",
    }),
    additionalInputs: [{ ...positionedInput("1", 1, "2"), state: "adopted" }],
  });
  const segment = (order, anchor) => ({
    firstOrder: order,
    lastOrder: order,
    afterOutputCount: anchor,
    tools: { read: 1 },
    lastTool: { kind: "read", target: null },
    failed: 0,
    unfinished: 0,
    thinking: 0,
    thinkingElapsedMs: "0",
    running: null,
    runningCount: 0,
  });
  r.process.segments = [segment("1", 1), segment("3", 2)];
  const { flow } = deriveTaskReadingPlan({ runs: [r], inputSubmissions: [] })
    .runs[0];
  assert.deepEqual(
    flow.map((entry) => entry.kind),
    ["input", "fold", "assistant", "supplement"],
  );
  assert.deepEqual(flowLabels(flow[1].entries), [[0], "group", [1], "group"]);
  assert.equal(flow[2].parts[0].content, "Ready");
});

// Turns the Task went through by itself toward its goal (goal-stretch.ts).

const goalRound = (id, overrides = {}) =>
  projectedRun(id, {
    input: { kind: "goal" },
    elapsedMs: "1000",
    ...overrides,
  });
const goalTurn = (id, overrides = {}) =>
  projectedRun(id, { elapsedMs: "5000", ...overrides });
const failed = { phase: "failed", terminal: { outcome: "failed" } };
const working = { phase: "running", terminal: null, elapsedMs: null };
function stretchesOf(
  task,
  { parted = () => false, partial = false, inUse = null } = {},
) {
  const cache = new WeakMap();
  const plans = new WeakMap();
  const read = (next = task) =>
    goalStretches(
      deriveTaskReadingPlan({ inputSubmissions: [], ...next }, [], plans).runs,
      { parted, partial, inUse, cache },
    );
  return { read, stretches: read() };
}
const members = (stretches) =>
  [...new Set(stretches.values())].map((stretch) =>
    stretch.plans.map(({ run }) => run.id).join("+"),
  );

test("rounds read on from the turn before them until the user says something or one does not end well", () => {
  const queued = {
    input: { kind: "text", text: "wait", redacted: false },
    state: "cancelled",
    queue: null,
    submission: {
      operationId: "q",
      anchorRunId: "2",
      afterOutputCount: 1,
      presentationOrder: "9",
    },
  };
  const inserted = {
    additionalInputs: [{ ...positionedInput("1", 0, "2"), state: "adopted" }],
  };
  for (const [name, task, expected, options] of [
    ["one turn", { runs: [goalTurn("1")] }, []],
    [
      "rounds",
      { runs: [goalTurn("1"), goalRound("2"), goalRound("3")] },
      ["1+2+3"],
    ],
    [
      "one still works",
      { runs: [goalTurn("1"), goalRound("2", working)] },
      ["1+2"],
    ],
    [
      "another message",
      { runs: [goalTurn("1"), goalRound("2"), goalTurn("3"), goalRound("4")] },
      ["1+2", "3+4"],
    ],
    [
      "said in a round",
      {
        runs: [
          goalTurn("1"),
          goalRound("2"),
          goalRound("3", inserted),
          goalRound("4"),
          goalRound("5"),
        ],
      },
      ["1+2", "4+5"],
    ],
    [
      "a stopped message under a round",
      {
        runs: [goalTurn("1"), goalRound("2"), goalRound("3"), goalRound("4")],
        inputSubmissions: [queued],
      },
      ["1+2", "3+4"],
    ],
    [
      "a failed round, and the retry of it",
      {
        runs: [
          goalTurn("1"),
          goalRound("2", failed),
          goalRound("3", { input: { kind: "retry" } }),
          goalRound("4"),
        ],
      },
      ["1+2", "3+4"],
    ],
    [
      "written elsewhere",
      { runs: [goalTurn("1"), goalRound("2"), goalRound("3")] },
      ["2+3"],
      { parted: (id) => id === "1" },
    ],
  ])
    assert.deepEqual(
      members(stretchesOf(task, options).stretches),
      expected,
      name,
    );
});

test("a stretch tells the time of the turns it folds, and none where some are not loaded", () => {
  const runs = [goalTurn("1"), goalRound("2")];
  const time = (next, options) =>
    stretchesOf({ runs: next }, options).stretches.get("1").elapsedMs;
  assert.equal(time(runs), 6000n);
  assert.equal(time([...runs, goalRound("3", working)]), 6000n);
  assert.equal(time([...runs, goalRound("3", failed)]), 6000n);
  assert.equal(time([goalTurn("1", { elapsedMs: null }), runs[1]]), null);
  assert.equal(time(runs, { partial: true }), null);
  // Nothing new, and nothing is drawn again.
  const { stretches, read } = stretchesOf({ runs });
  assert.ok(read().get("2") === stretches.get("2"), "the same stretch");
});

test("what the turns handed over reads after the last reply, a file once, as it was left last", () => {
  const file = (id, displayPath, order = "3") => ({
    id,
    displayPath,
    kind: "file",
    anchor: { afterOutputCount: 1, presentationOrder: order },
    sizeBytes: "9",
    redacted: false,
  });
  const first = goalTurn("1", {
    media: [file("t1", "table.xlsx"), image("shot", 1, "4")],
  });
  const second = goalRound("2", {
    media: [file("t2", "table.xlsx"), file("n", "notes.md", "4")],
  });
  const flowOf = (...last) =>
    stretchesOf({ runs: [first, second, ...last] }).stretches.get("1").flow;
  const owners = (flow) =>
    flow
      .find((entry) => entry.kind === "outputs")
      .outputs.map((one) => one.runId);
  const done = flowOf();
  assert.deepEqual(flowLabels(done), [
    [0],
    "images:shot",
    "file:t2+n",
    "supplement",
  ]);
  assert.equal(done[1].run.id, "1");
  assert.deepEqual(owners(done), ["2", "2"]);
  // While the next round works they stay below what it does.
  const next = flowOf(
    goalRound("3", { ...working, output: output({ provisional: "On it" }) }),
  );
  assert.deepEqual(flowLabels(next), [
    [0],
    "supplement",
    "images:shot",
    "file:t2+n",
  ]);
  // They keep their identity, and so the reader's place among them.
  const outputs = (flow) => flow.find((entry) => entry.kind === "outputs");
  assert.equal(outputs(next).identity, outputs(done).identity);
});

test("a picture that is open stays under its turn, and moves with the others once it is not", () => {
  const runs = [
    goalTurn("1", { media: [image("a", 1, "3")] }),
    goalRound("2", { media: [image("b", 1, "3")] }),
    goalRound("3", { media: [image("c", 1, "3")] }),
  ];
  const read = (inUse) => {
    const { flow, kept } = stretchesOf({ runs }, { inUse }).stretches.get("1");
    return [
      flowLabels(flow).filter((label) => String(label).includes(":")),
      kept,
    ];
  };
  assert.deepEqual(read(null), [["images:a", "images:b", "images:c"], null]);
  // What read there with it stays as well: nothing around it changes.
  const [moved, kept] = read("2");
  assert.deepEqual(moved, ["images:c"]);
  assert.equal(kept.runId, "2");
  assert.deepEqual(
    kept.media.map((entry) => entry.identity),
    ["1:media:image", "2:media:image"],
  );
  assert.deepEqual(read("3"), read(null));
});

test("a stretch a page cuts is loaded down to where it began", () => {
  const entry = (id, excerpt = "", phase = "completed") => ({
    id,
    excerpt,
    phase,
  });
  const round = goalRound("5");
  const start = (manifest, first = round) =>
    goalStretchStart([...manifest, entry("5"), entry("6")], first);
  assert.equal(start([entry("2", "a"), entry("3", "goal"), entry("4")]), "3");
  // A retry has no words either, and the turn it retried ended the one before.
  assert.equal(
    start([entry("2", "a"), entry("3", "", "failed"), entry("4")]),
    "4",
  );
  assert.equal(start([entry("4", "b", "failed")]), null);
  assert.equal(start([]), null);
  assert.equal(start([entry("4", "b")], goalTurn("5")), null);
  assert.equal(goalStretchStart([entry("4", "b")], undefined), null);
});
