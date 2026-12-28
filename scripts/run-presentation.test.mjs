import assert from "node:assert/strict";
import test from "node:test";

import {
  deriveRunPresentation,
  formatModelErrorDetailsText,
  formatRunFinishedTime,
  modelErrorDetailFields,
  modelErrorDetailsCollapsed,
  modelErrorMessageVisible,
  runElapsedSeconds,
} from "../frontend/src/features/tasks/run-presentation.ts";
import { withToolSummary } from "./test-support/run-tools-fixture.mjs";

function terminal(outcome, cause = null) {
  return {
    outcome,
    cause,
    diagnosticDisposition: "absent",
    recordingIncomplete: false,
    feedback: { guidance: "none", reason: null },
    environmentFault: null,
    modelError: null,
    executionLoss: null,
  };
}

test("elapsed time uses the snapshot receipt rather than component mount or event count", () => {
  assert.equal(runElapsedSeconds("120000", 1000, 1500), 120n);
  assert.equal(runElapsedSeconds("120000", 1000, 15000), 134n);
  assert.equal(runElapsedSeconds("120000", 1000, 500), 120n);
  assert.equal(
    runElapsedSeconds("18446744073709551615", 0, 1000),
    18446744073709552n,
  );
});

test("finished time uses a locale-aware relative label with an absolute value", () => {
  const finishedAt = new Date(2026, 8, 11, 10, 25).getTime();
  const now = finishedAt + 4 * 24 * 60 * 60 * 1000;
  const english = formatRunFinishedTime("en-US", String(finishedAt), now);
  assert.equal(english.relative, "4 days ago");
  assert.equal(english.dateTime, new Date(finishedAt).toISOString());
  assert.ok(english.absolute.includes("2026"));
  assert.equal(
    formatRunFinishedTime("zh-CN", String(finishedAt), now).relative,
    "4天前",
  );
  assert.equal(
    formatRunFinishedTime("en-US", String(finishedAt), finishedAt + 30000)
      .relative,
    "Just now",
  );
  assert.equal(
    formatRunFinishedTime("zh-CN", String(finishedAt), finishedAt + 30000)
      .relative,
    "刚刚",
  );
  assert.equal(formatRunFinishedTime("en-US", null, now), null);
});

function run(overrides = {}) {
  return withToolSummary({
    id: "7",
    conversationCoverage: "included",
    editAdmitted: false,
    recovery: null,
    forgotten: false,
    contextCompacted: false,
    phase: "running",
    permissionProfile: "approval_required",
    permissionInteraction: "interactive",
    execution: {
      generation: "1",
      protocol: "anthropic_messages",
      model: "fixture-model",
    },
    input: { kind: "text", text: "Build it", redacted: false },
    output: {
      commentary: [],
      response: "",
      responseKind: null,
      provisional: "",
      redacted: false,
      provisionalRedacted: false,
    },
    activity: { kind: "waiting_model" },
    submittedAtUnixMs: null,
    finishedAtUnixMs: null,
    instructions: null,
    memory: null,
    terminal: null,
    usage: { input: "0", output: "0", cacheRead: "0", cacheCreation: "0" },
    additionalInputs: [],
    tools: [],
    fileChanges: null,
    outputs: [],
    ...overrides,
  });
}

function tool(id, order, state = "completed") {
  return {
    id,
    order,
    name: `Tool ${id}`,
    input: "",
    progress: "",
    content: "",
    state,
    isError: state === "failed",
    elapsedMs: state === "running" ? "0" : "12",
    inputTruncated: false,
    progressTruncated: false,
    contentTruncated: false,
    redacted: false,
    fileRefs: [],
  };
}

test("active Runs always derive one safe current activity without opening technical details", () => {
  const presentation = deriveRunPresentation(
    run({ phase: "waiting_ui", activity: null }),
  );
  assert.equal(presentation.active, true);
  assert.deepEqual(presentation.activity, { kind: "waiting_user" });
});

test("commentary remains narrative content instead of technical process evidence", () => {
  const presentation = deriveRunPresentation(
    run({
      output: {
        commentary: ["Inspecting the workspace"],
        response: "",
        responseKind: null,
        provisional: "",
        redacted: false,
        provisionalRedacted: false,
      },
      activity: { kind: "thinking" },
    }),
  );
  assert.deepEqual(presentation.activity, { kind: "thinking" });
});

test("presentation reads the Tool summary without deriving activity from records", () => {
  const presentation = deriveRunPresentation(
    run({
      activity: { kind: "executing_tools", inFlight: "1" },
      tools: [tool("later", "2"), tool("current", "1", "running")],
    }),
  );
  assert.equal("tools" in presentation, false);
  assert.deepEqual(presentation.activity, {
    kind: "executing_tools",
    inFlight: "1",
  });

  const ambiguous = deriveRunPresentation(
    run({
      activity: { kind: "executing_tools", inFlight: "2" },
      tools: [tool("one", "1", "running"), tool("two", "2", "running")],
    }),
  );
  assert.deepEqual(ambiguous.activity, {
    kind: "executing_tools",
    inFlight: "2",
  });

  for (const inFlight of ["2", null]) {
    const inconsistent = deriveRunPresentation(
      run({
        activity: { kind: "executing_tools", inFlight },
        tools: [tool("current", "1", "running")],
      }),
    );
    assert.deepEqual(inconsistent.activity, {
      kind: "executing_tools",
      inFlight,
    });
  }
  const degraded = deriveRunPresentation(
    run({
      activity: { kind: "waiting_model" },
      tools: [tool("old", "1", "running")],
    }),
  );
});

test("successful final response retains Tool evidence without a duplicate notice", () => {
  const presentation = deriveRunPresentation(
    run({
      phase: "completed",
      output: {
        commentary: ["Checked the workspace"],
        response: "Done",
        responseKind: "final",
        provisional: "",
        redacted: false,
        provisionalRedacted: false,
      },
      activity: null,
      terminal: terminal("completed"),
      tools: [tool("read", "1")],
    }),
  );
  assert.equal(presentation.showTerminalNotice, false);
});

test("a completed Run with a recording gap keeps a visible notice without becoming failed", () => {
  const value = run({
    phase: "completed",
    activity: null,
    terminal: { ...terminal("completed"), recordingIncomplete: true },
    output: {
      commentary: [],
      response: "Done",
      responseKind: "final",
      provisional: "",
      redacted: false,
      provisionalRedacted: false,
    },
  });
  assert.equal(deriveRunPresentation(value).showTerminalNotice, true);
  assert.equal(value.terminal.outcome, "completed");
  assert.equal(value.output.responseKind, "final");
});

test("a completed Run whose reply is a video or audio it shows needs no missing-response notice", () => {
  const video = (anchor, redacted = false) => ({
    id: "01".repeat(16),
    displayPath: redacted ? "" : "generated-videos/clip.mp4",
    kind: "video",
    anchor,
    sizeBytes: "42",
    redacted,
  });
  const completed = (outputs) =>
    deriveRunPresentation(
      run({
        phase: "completed",
        activity: null,
        terminal: terminal("completed"),
        outputs,
      }),
    ).showTerminalNotice;
  const placed = { afterOutputCount: "0", presentationOrder: "1" };
  assert.equal(completed([video(placed)]), false);
  assert.equal(completed([{ ...video(placed), kind: "audio" }]), false);
  // An output with no place, a hidden one, or a file is no reply.
  assert.equal(completed([video(null)]), true);
  assert.equal(completed([video(placed, true)]), true);
  assert.equal(completed([{ ...video(placed), kind: "file" }]), true);
});

test("failure, missing response, and partial response keep truthful terminal treatment", () => {
  const failed = deriveRunPresentation(
    run({
      phase: "failed",
      activity: null,
      terminal: terminal("failed", "agent_failure"),
    }),
  );
  assert.equal(failed.showTerminalNotice, true);

  const partial = deriveRunPresentation(
    run({
      phase: "interrupted",
      output: {
        commentary: [],
        response: "Incomplete",
        responseKind: "partial",
        provisional: "",
        redacted: false,
        provisionalRedacted: false,
      },
      activity: null,
      terminal: terminal("interrupted"),
    }),
  );
  assert.equal(partial.responseVisible, true);
  assert.equal(partial.showTerminalNotice, true);
});

test("modelErrorDetailsCollapsed collapses only core transport/network failures and keeps provider timeout explanations visible", () => {
  const baseTransport = {
    httpStatus: null,
    code: null,
    type: null,
    hostRedacted: false,
  };

  for (const category of ["connection", "stream_interrupted"]) {
    assert.equal(
      modelErrorDetailsCollapsed({ ...baseTransport, category }),
      true,
      category,
    );
    assert.equal(
      modelErrorDetailsCollapsed(
        { ...baseTransport, category, httpStatus: 200 },
        null,
      ),
      true,
      `${category} after accepted HTTP 200 stream stays collapsed`,
    );
    assert.equal(
      modelErrorDetailsCollapsed(
        { ...baseTransport, category },
        "metask_insufficient_balance",
      ),
      false,
      `${category} with metask reason stays visible`,
    );
  }

  // Core head stall (httpStatus null) and body stall (httpStatus 200) have no code/type.
  assert.equal(
    modelErrorDetailsCollapsed({ ...baseTransport, category: "timeout" }),
    true,
    "core head timeout collapses",
  );
  assert.equal(
    modelErrorDetailsCollapsed({
      ...baseTransport,
      category: "timeout",
      httpStatus: 200,
    }),
    true,
    "core body stall timeout collapses",
  );
  // Core transport timeouts never set code/type, so any non-empty code or type
  // marks a provider-authored timeout even when host redaction masks it.
  assert.equal(
    modelErrorDetailsCollapsed({
      category: "timeout",
      httpStatus: 200,
      code: "***",
      type: null,
      hostRedacted: true,
    }),
    false,
    "timeout with non-empty masked code stays directly visible",
  );
  assert.equal(
    modelErrorDetailsCollapsed({
      category: "timeout",
      httpStatus: 200,
      code: null,
      type: "****",
      hostRedacted: true,
    }),
    false,
    "timeout with non-empty masked type stays directly visible",
  );
  assert.equal(
    modelErrorDetailsCollapsed({
      category: "timeout",
      httpStatus: 200,
      code: "   ",
      type: "  ",
      hostRedacted: false,
    }),
    true,
    "timeout with whitespace-only code/type collapses",
  );

  // Provider-authored timeouts (HTTP 408/504 or in-stream timeout code/type) stay directly visible.
  for (const providerTimeout of [
    { ...baseTransport, category: "timeout", httpStatus: 504 },
    { ...baseTransport, category: "timeout", httpStatus: 408 },
    {
      ...baseTransport,
      category: "timeout",
      httpStatus: 200,
      code: "timeout_error",
      type: "timeout_error",
    },
    {
      ...baseTransport,
      category: "timeout",
      httpStatus: 200,
      code: "request_timeout",
    },
    {
      ...baseTransport,
      category: "timeout",
      httpStatus: 200,
      code: "DEADLINE_EXCEEDED",
    },
    {
      ...baseTransport,
      category: "timeout",
      httpStatus: 200,
      code: "ModelTimeoutException",
    },
    {
      ...baseTransport,
      category: "timeout",
      httpStatus: 200,
      type: "timeout_error",
    },
  ]) {
    assert.equal(
      modelErrorDetailsCollapsed(providerTimeout),
      false,
      JSON.stringify(providerTimeout),
    );
  }

  for (const category of [
    "payment_required",
    "not_found",
    "invalid_request",
    "context_window",
    "output_limit",
    "authentication",
    "permission",
    "rate_limited",
    "overloaded",
    "server_error",
    "unknown",
  ]) {
    assert.equal(
      modelErrorDetailsCollapsed({ ...baseTransport, category }),
      false,
      category,
    );
  }
});

test("modelErrorMessageVisible hides empty, whitespace-only, and fully masked messages", () => {
  assert.equal(
    modelErrorMessageVisible({ message: "", hostRedacted: false }),
    false,
  );
  assert.equal(
    modelErrorMessageVisible({ message: "   \n\t  ", hostRedacted: false }),
    false,
  );
  assert.equal(
    modelErrorMessageVisible({ message: "**** ***", hostRedacted: true }),
    false,
  );
  assert.equal(
    modelErrorMessageVisible({ message: "**** quota", hostRedacted: true }),
    true,
  );
  assert.equal(
    modelErrorMessageVisible({
      message: "Could not reach the model endpoint: ConnectionRefused.",
      hostRedacted: false,
    }),
    true,
  );
});

test("modelErrorDetailFields keeps visible fields, drops masked code/requestId and attempts-only records, and formats copy text", () => {
  const fields = modelErrorDetailFields({
    message:
      "No response head within 120023 ms (limit 120000 ms); the client closed the connection.",
    hostRedacted: false,
    code: null,
    httpStatus: null,
    requestId: "  ",
    attempts: "3",
  });
  assert.deepEqual(fields, [
    {
      key: "message",
      value:
        "No response head within 120023 ms (limit 120000 ms); the client closed the connection.",
    },
    { key: "attempts", value: "3" },
  ]);

  const text = formatModelErrorDetailsText(fields, {
    message: "原始信息",
    code: "错误码",
    httpStatus: "HTTP 状态",
    requestId: "请求 ID",
    attempts: "尝试次数",
  });
  assert.equal(
    text,
    [
      "原始信息: No response head within 120023 ms (limit 120000 ms); the client closed the connection.",
      "尝试次数: 3",
    ].join("\n"),
  );

  // Only attempts left (even attempts === "1") yields no detail disclosure.
  assert.deepEqual(
    modelErrorDetailFields({
      message: "   ",
      hostRedacted: false,
      code: null,
      httpStatus: null,
      requestId: null,
      attempts: "1",
    }),
    [],
  );
  assert.deepEqual(
    modelErrorDetailFields({
      message: "***",
      hostRedacted: true,
      code: "***",
      httpStatus: null,
      requestId: "**** ???",
      attempts: "1",
    }),
    [],
  );

  // Masked code and requestId are omitted alongside visible message/status.
  assert.deepEqual(
    modelErrorDetailFields({
      message: "The connection dropped while the response was streaming.",
      hostRedacted: true,
      code: "***",
      httpStatus: 200,
      requestId: "**** ****",
      attempts: "2",
    }),
    [
      {
        key: "message",
        value: "The connection dropped while the response was streaming.",
      },
      { key: "httpStatus", value: "200" },
      { key: "attempts", value: "2" },
    ],
  );

  assert.deepEqual(
    modelErrorDetailFields({
      message: "**** ****",
      hostRedacted: true,
      code: "timeout_error",
      httpStatus: 200,
      requestId: "req-42",
      attempts: "2",
    }),
    [
      { key: "code", value: "timeout_error" },
      { key: "httpStatus", value: "200" },
      { key: "requestId", value: "req-42" },
      { key: "attempts", value: "2" },
    ],
  );
});
