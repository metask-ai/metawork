import assert from "node:assert/strict";
import test from "node:test";
import { toolFailure } from "../frontend/src/features/tasks/tool-failure.ts";
import { translate } from "../frontend/src/i18n/runtime.ts";
import { failedAnswer } from "./test-support/run-tools-fixture.mjs";

// A failed step as its Tool record says, with the result the tool wrote.
function failed(name, content, values = {}) {
  return {
    afterOutputCount: 0,
    bash: null,
    presentation: null,
    errorDetail: null,
    mcpToolName: null,
    connectorNamespace: null,
    approvalRequestId: null,
    id: `tool-${name}`,
    order: "3",
    name,
    input: "{}",
    progress: "",
    content,
    state: "failed",
    isError: true,
    elapsedMs: "1",
    inputTruncated: false,
    progressTruncated: false,
    contentTruncated: false,
    redacted: false,
    fileRefs: [],
    ...values,
  };
}
/** The same for a Host tool, whose answer comes in AgentCore's envelope. */
const answered = (name, answer, values) =>
  failed(name, "", { ...failedAnswer(answer), ...values });
const kinds = {
  ViewImage: "view_image",
  GenerateImage: "generate_image",
  GenerateVideo: "generate_video",
  GenerateAudio: "generate_audio",
  ManageMcp: "manage_mcp",
  PresentFiles: "deliver_file",
  ReadOffice: "other",
  LoadPythonRuntime: "other",
  ManageScheduledTasks: "scheduled_tasks",
  ManageMemory: "memory",
  Bash: "bash",
  mcp__notes__search: "mcp",
};
// What the row shows after its verb, in one locale.
function row(tool, locale = "zh-CN") {
  const why = toolFailure(tool, kinds[tool.name]);
  return (
    why &&
    ("text" in why ? why.text : translate(locale, why.message, why.values))
  );
}

test("a failed step's row never shows its result's JSON, whatever the tool", () => {
  for (const tool of [
    failed("ViewImage", '{"status":"size_limit"}'),
    failed("GenerateImage", '{"status":"capacity"}'),
    failed("GenerateVideo", '{"status":"provider_rejected","http_status":402}'),
    failed(
      "ManageMcp",
      '{"status":"exists","name":"notes","message":"A server with this name already exists."}',
    ),
    failed("PresentFiles", '{"error":"files cannot be shown in this task"}'),
    failed(
      "ReadOffice",
      '{"status":"missing","message":"No file exists at this path."}',
    ),
    failed("mcp__notes__search", '[{"type":"text","text":"boom"}]'),
    // Cut short, it is still JSON to a reader.
    failed("ViewImage", '{"status":"size_li', { contentTruncated: true }),
    // Pretty-printed across lines.
    failed("ManageMcp", '{\n  "status": "busy"\n}'),
  ])
    for (const locale of ["zh-CN", "en-US"]) {
      const text = row(tool, locale);
      assert.ok(text, `${tool.name} says something`);
      assert.doesNotMatch(text, /[{}[\]"]/, `${tool.name}: ${text}`);
    }
});

test("ViewImage says why it could not view an image", () => {
  const says = (status) => row(failed("ViewImage", JSON.stringify({ status })));
  assert.deepEqual(
    [
      "size_limit",
      "unsupported_format",
      "missing",
      "path_denied",
      "vision_unavailable",
      "cancelled",
    ].map(says),
    [
      "图片太大，无法查看",
      "不支持的图片格式",
      "找不到这张图片",
      "没有权限查看这个位置",
      "当前不能查看图片",
      "已停止",
    ],
  );
  for (const other of [
    "service_failed",
    "output_limit",
    "provider_rejected",
    "new",
  ])
    assert.equal(says(other), "查看失败", other);
  assert.equal(
    row(failed("ViewImage", '{"status":"size_limit"}'), "en-US"),
    "Image too large to view",
  );
});

test("a generation says the reason its result names, a plain failure without one, and stopped when its turn was", () => {
  const says = (result) =>
    row(answered("GenerateImage", JSON.stringify(result)));
  assert.equal(
    says({ status: "provider_rejected", reason: "insufficient_balance" }),
    "余额不足",
  );
  assert.equal(
    says({ status: "outcome_unknown", reason: "timeout" }),
    "生成超时",
  );
  assert.equal(says({ status: "capacity" }), "生成失败");
  assert.equal(
    says({ status: "provider_rejected", reason: "new" }),
    "生成失败",
  );
  assert.equal(says({ status: "cancelled" }), "已停止");
  // The Host gives a reason for every unknown outcome but a stopped one's.
  for (const name of ["GenerateImage", "GenerateVideo", "GenerateAudio"])
    assert.equal(row(answered(name, '{"status":"outcome_unknown"}')), "已停止");
  assert.equal(says({ status: "outcome_unknown", reason: "new" }), "生成失败");
  assert.equal(
    row(
      answered(
        "GenerateVideo",
        '{"status":"provider_rejected","reason":"quota_exhausted"}',
      ),
    ),
    "授权额度已用完",
  );
  // A video the Host would not submit after one whose outcome is unknown.
  const unsent = answered(
    "GenerateVideo",
    '{"status":"not_sent","reason":"previous_outcome_unknown"}',
  );
  assert.equal(row(unsent), "上一个视频结果未知，未重复提交");
  assert.equal(
    row(unsent, "en-US"),
    "Not sent: the previous video's outcome is unknown",
  );
  const unspoken = answered(
    "GenerateAudio",
    '{"status":"not_sent","reason":"previous_outcome_unknown"}',
  );
  assert.equal(row(unspoken), "上一段音频结果未知，未重复提交");
  assert.equal(
    row(unspoken, "en-US"),
    "Not sent: the previous audio's outcome is unknown",
  );
  assert.equal(
    row(answered("GenerateAudio", '{"status":"download_failed"}')),
    "生成失败",
  );
});

test("other Host tools say a plain failure, stopped when cancelled, and nothing twice", () => {
  for (const [name, content] of [
    [
      "ManageMcp",
      '{"status":"not_found","name":"x","message":"No server has this name."}',
    ],
    [
      "ReadOffice",
      '{"status":"encrypted","message":"The file is password-protected."}',
    ],
    [
      "PresentFiles",
      '{"error":"paths must list 1 to 32 workspace-relative file paths"}',
    ],
    ["LoadPythonRuntime", '{"status":"unavailable"}'],
  ])
    assert.equal(row(answered(name, content)), "失败", name);
  assert.equal(
    row(
      answered(
        "ReadOffice",
        '{"status":"cancelled","message":"The read was cancelled."}',
      ),
    ),
    "已停止",
  );
  // The step's own line already gives the Host's reason for a refusal.
  const refused = answered(
    "ManageScheduledTasks",
    '{"status":"refused","reason":"limit_reached","message":"MetaWork already keeps 16 scheduled tasks"}',
    {
      presentation: {
        kind: "scheduled_tasks",
        action: "create",
        result: { status: "refused", reason: "limit_reached" },
      },
    },
  );
  assert.equal(row(refused), null);
  // Without that line, it is a plain failure like the rest.
  assert.equal(row({ ...refused, presentation: null }), "失败");
});

test("a plain-text failure still reads as its first line", () => {
  assert.equal(
    row(
      failed("Bash", "", {
        bash: {
          command: "npm test",
          description: null,
          result: {
            exitCode: 1,
            stdout: "",
            stderr: "Error: cannot find module\n    at x",
            stdoutIncomplete: false,
            stderrIncomplete: false,
          },
        },
      }),
    ),
    "Error: cannot find module",
  );
  assert.equal(
    row(
      failed("Bash", "", {
        bash: {
          command: "false",
          description: null,
          result: {
            exitCode: 2,
            stdout: "",
            stderr: "",
            stdoutIncomplete: false,
            stderrIncomplete: false,
          },
        },
      }),
      "en-US",
    ),
    translate("en-US", "process.exit", { code: 2 }),
  );
  assert.equal(
    row(
      failed("mcp__notes__search", '{"error":{"detail":"x"}}', {
        errorDetail: "Server timed out",
      }),
    ),
    "Server timed out",
  );
  assert.equal(
    row(failed("mcp__notes__search", "[ERROR] upstream refused\nmore")),
    "[ERROR] upstream refused",
  );
  // A step that did not fail says nothing.
  assert.equal(
    row({
      ...failed("ViewImage", '{"status":"described"}'),
      state: "completed",
      isError: false,
    }),
    null,
  );
});
