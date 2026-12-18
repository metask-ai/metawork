import { createServer } from "node:http";
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { crc32 } from "node:zlib";
import {
  mkdir,
  mkdtemp,
  readFile,
  realpath,
  rm,
  symlink,
  writeFile,
} from "node:fs/promises";
import { tmpdir } from "node:os";
import { fileURLToPath } from "node:url";
import path from "node:path";
import process from "node:process";
import { resolveAgentCorePackage } from "./agentcore-package.mjs";
import { runChild } from "./run-child-process.mjs";

const repositoryRoot = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  "..",
);
const [flag] = process.argv.slice(2);
if (process.argv.length > 3 || (flag !== undefined && flag !== "--host"))
  throw new Error(
    "usage: node scripts/run-agentcore-provider-test.mjs [--host]",
  );
const hostMode = flag === "--host";
const bundle = await resolveAgentCorePackage(repositoryRoot);

const providers = [
  {
    name: "responses",
    code: "wire.PROVIDER_OPENAI",
    protocol: "wire.OPENAI_PROTOCOL_RESPONSES",
    apiKey: "responses-provider-test-key",
    model: "gpt-4o",
    path: "/v1/responses",
    baseUrlSuffix: "/v1/responses",
    authorization: "Bearer responses-provider-test-key",
    bodyOk(payload) {
      return (
        payload.model === this.model &&
        payload.input?.some(
          (message) =>
            message.role === "user" &&
            (message.content === "Reply with one short sentence." ||
              message.content?.some(
                (part) =>
                  part.type === "input_text" &&
                  part.text === "Reply with one short sentence.",
              )),
        )
      );
    },
    response: [
      {
        type: "response.created",
        response: { id: "resp_fixture", status: "in_progress" },
      },
      {
        type: "response.output_item.added",
        output_index: 0,
        item: {
          type: "message",
          id: "msg_fixture",
          role: "assistant",
          content: [],
        },
      },
      {
        type: "response.content_part.added",
        output_index: 0,
        content_index: 0,
        part: { type: "output_text", text: "", annotations: [] },
      },
      {
        type: "response.output_text.delta",
        output_index: 0,
        content_index: 0,
        delta: "responses provider test",
      },
      {
        type: "response.completed",
        response: {
          id: "resp_fixture",
          status: "completed",
          output: [
            {
              type: "message",
              id: "msg_fixture",
              role: "assistant",
              content: [
                {
                  type: "output_text",
                  text: "responses provider test",
                  annotations: [],
                },
              ],
            },
          ],
          usage: { input_tokens: 1, output_tokens: 1, total_tokens: 2 },
        },
      },
    ],
  },
  {
    name: "anthropic",
    code: "wire.PROVIDER_ANTHROPIC",
    apiKey: "anthropic-provider-test-key",
    // Keep the wire protocol and model family independent: AgentCore must
    // admit known vision models even when they use an Anthropic-compatible
    // endpoint rather than a Claude model name.
    model: "gpt-5.6-sol",
    path: "/v1/messages",
    baseUrlSuffix: "/v1/messages",
    authorization: "Bearer anthropic-provider-test-key",
    anthropicVersion: "2023-06-01",
    bodyOk(payload) {
      return (
        payload.model === this.model &&
        Array.isArray(payload.messages) &&
        payload.messages.some(
          (message) =>
            message?.role === "user" &&
            (message.content === "Reply with one short sentence." ||
              message.content?.some?.(
                (content) =>
                  content?.type === "text" &&
                  content.text === "Reply with one short sentence.",
              )),
        )
      );
    },
    response: [
      {
        type: "message_start",
        message: {
          id: "anthropic-provider-test-message",
          role: "assistant",
          model: "fixture",
          usage: { input_tokens: 1, output_tokens: 1 },
        },
      },
      {
        type: "content_block_start",
        index: 0,
        content_block: { type: "text", text: "" },
      },
      {
        type: "content_block_delta",
        index: 0,
        delta: { type: "text_delta", text: "anthropic provider test" },
      },
      { type: "content_block_stop", index: 0 },
      {
        type: "message_delta",
        delta: { stop_reason: "end_turn" },
        usage: { output_tokens: 1 },
      },
      { type: "message_stop" },
    ],
  },
  {
    name: "openai",
    code: "wire.PROVIDER_OPENAI",
    apiKey: "openai-provider-test-key",
    model: "gpt-4o",
    path: "/v1/chat/completions",
    baseUrlSuffix: "/v1/chat/completions",
    authorization: "Bearer openai-provider-test-key",
    bodyOk(payload) {
      return (
        payload.model === this.model &&
        Array.isArray(payload.messages) &&
        payload.messages.some(
          (message) =>
            message?.role === "user" &&
            message.content === "Reply with one short sentence.",
        )
      );
    },
    response: [
      { choices: [{ delta: { content: "openai provider test" } }] },
      { choices: [{ delta: {}, finish_reason: "stop" }] },
      "[DONE]",
    ],
  },
  {
    name: "gemini",
    code: "wire.PROVIDER_GEMINI",
    apiKey: "gemini-provider-test-key",
    model: "gemini-2.5-flash",
    path: "/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse",
    baseUrlSuffix: "",
    googleKey: "gemini-provider-test-key",
    bodyOk(payload) {
      return (
        Array.isArray(payload.contents) &&
        payload.contents.length === 1 &&
        payload.contents[0]?.role === "user" &&
        payload.contents[0]?.parts?.[0]?.text ===
          "Reply with one short sentence."
      );
    },
    response: [
      {
        candidates: [
          { content: { role: "model", parts: [{ text: "gemini " }] } },
        ],
      },
      {
        candidates: [
          {
            content: { role: "model", parts: [{ text: "provider test" }] },
            finishReason: "STOP",
          },
        ],
        usageMetadata: { promptTokenCount: 3, candidatesTokenCount: 2 },
      },
    ],
  },
];

// These are transport fixtures, not a test of a remote model's visual reasoning.
const png =
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC";
const gif = "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7";
// A valid PNG with a large ancillary text chunk exercises checkpoint string
// limits without a large pixel allocation or a checked-in binary fixture.
const pngBytes = Buffer.from(png, "base64");
const ancillary = Buffer.concat([
  Buffer.from("Comment\0"),
  Buffer.alloc(800 * 1024, 65),
]);
const ancillaryHeader = Buffer.alloc(8);
ancillaryHeader.writeUInt32BE(ancillary.length);
ancillaryHeader.write("tEXt", 4);
const ancillaryCrc = Buffer.alloc(4);
ancillaryCrc.writeUInt32BE(
  crc32(Buffer.concat([ancillaryHeader.subarray(4), ancillary])),
);
const largePng = Buffer.concat([
  pngBytes.subarray(0, -12),
  ancillaryHeader,
  ancillary,
  ancillaryCrc,
  pngBytes.subarray(-12),
]).toString("base64");
function mediaIdentity(mime, data) {
  return {
    mime,
    bytes: data.length,
    sha256: createHash("sha256").update(data).digest("hex"),
  };
}
function userParts(provider, payload) {
  const messages = payload.input ?? payload.messages ?? payload.contents;
  return messages
    .filter((message) => message.role === "user")
    .map((message) => {
      const parts = message.content ?? message.parts;
      if (typeof parts === "string") return [{ text: parts }];
      return parts.map((part) => {
        if (typeof part.text === "string") return { text: part.text };
        if (part.type === "image")
          return mediaIdentity(part.source.media_type, part.source.data);
        if (part.type === "image_url" || part.type === "input_image") {
          const url =
            typeof part.image_url === "string"
              ? part.image_url
              : part.image_url.url;
          const match = /^data:([^;]+);base64,(.+)$/.exec(url);
          assert.ok(match, `${provider.name}: expected inline image`);
          return mediaIdentity(match[1], match[2]);
        }
        const inline = part.inlineData ?? part.inline_data;
        assert.ok(inline, `${provider.name}: unexpected content part`);
        return mediaIdentity(inline.mimeType ?? inline.mime_type, inline.data);
      });
    });
}

function systemPrompt(payload) {
  const content =
    payload.instructions ??
    payload.system ??
    payload.systemInstruction?.parts ??
    payload.system_instruction?.parts ??
    (payload.input ?? payload.messages ?? [])
      .filter((message) => message.role === "system")
      .map((message) => message.content);
  return typeof content === "string"
    ? content
    : (content ?? [])
        .flat(Infinity)
        .map((part) => (typeof part === "string" ? part : part.text))
        .join("\n");
}

// The Windows download constraints are a host `host:` section, not a kernel
// replacement, so the only proof they take effect is their text arriving in the
// system content the provider is actually sent. This asserts that the section is
// present exactly on the platform whose shell it constrains; whether the
// resulting commands avoid a local security product's modal prompt is not
// observable here, and no assertion claims it.
function assertHostDownloadGuidance(prompt) {
  const expected = [
    "Windows network downloads: fetch bytes with `curl.exe`",
    "bare `curl` is a PowerShell alias for `Invoke-WebRequest`",
    "If one of them is unavoidable, pass `-UseBasicParsing`",
    "Fetch several files in one command rather than one command per file.",
  ];
  for (const fragment of expected)
    if (process.platform === "win32")
      assert.ok(
        prompt.includes(fragment),
        `Windows download guidance must reach the provider: ${fragment}`,
      );
    else
      assert.ok(
        !prompt.includes(fragment),
        `Windows-only guidance must not reach a ${process.platform} provider: ${fragment}`,
      );
}

// The result guidance is a host section on every platform. As with the
// download constraints, only its arrival in the system content is observable
// here, not which files a model then presents.
function assertHostOutputsGuidance(prompt) {
  const expected = [
    "Process updates may be folded. Only the final reply stays visible. Make it self-contained and include the conclusion and important findings. Do not reply with just 'Done'.",
    "Results for the user: present with PresentFiles every file the user has to open to use this turn's result",
    "Do not present process files, even ones created in this turn",
    "it neither requires nor implies a quality check",
    "When several files make up the result, present all of them, in one call when they are ready together.",
  ];
  for (const fragment of expected)
    assert.ok(
      prompt.includes(fragment),
      `Result guidance must reach the provider: ${fragment}`,
    );
  assert.ok(
    !prompt.includes("answers the request"),
    "Result guidance must not ask for a delivery order",
  );
  if (process.platform === "win32")
    assert.ok(
      prompt.indexOf("Windows network downloads:") <
        prompt.indexOf("Results for the user:"),
      "Result guidance must render after the Windows download constraints",
    );
}

function assertHostIdentity(payload, child) {
  const prompt = systemPrompt(payload);
  if (!child) {
    const efficiency = prompt.indexOf("# Output efficiency");
    const finalReply = prompt.indexOf("Process updates may be folded.");
    const progress = prompt.indexOf("# Keeping the user informed");
    assert.ok(!prompt.includes("Never for single-step tasks"));
    assert.ok(
      efficiency >= 0 && efficiency < finalReply && finalReply < progress,
      "Final reply guidance must follow output efficiency before the next kernel section",
    );
  }
  assertHostDownloadGuidance(prompt);
  assertHostOutputsGuidance(prompt);
  assert.ok(
    prompt.includes(
      child
        ? "你是 MetaWork 内执行当前委派任务的子代理。"
        : "你是 MetaWork 内的 AI 助手。",
    ),
  );
  assert.ok(!prompt.includes("Metask AgentCore"));
  assert.ok(prompt.includes("不主动介绍底层执行内核、模型名称或模型厂商"));
  assert.ok(prompt.includes("仅在用户明确询问相关技术信息时"));
  assert.ok(
    prompt.includes(`You are powered by the model ${activeProvider.model}.`),
  );
  assert.ok(prompt.includes("Platform:"));
  assert.ok(prompt.includes("Primary working directory:"));
  // Only reject obsolete product identity, not legitimate mentions in history.
  assert.ok(!prompt.includes("MetaCode is a local, single-binary CLI agent"));
  if (child) assert.ok(!prompt.includes("你是 MetaWork 内的 AI 助手。"));
  else assert.ok(prompt.includes("When you encounter an obstacle"));
}

const probeStartedAt = new Date();

function calendarDate(instant, utc) {
  const year = utc ? instant.getUTCFullYear() : instant.getFullYear();
  const month = (utc ? instant.getUTCMonth() : instant.getMonth()) + 1;
  const day = utc ? instant.getUTCDate() : instant.getDate();
  return `${year}-${String(month).padStart(2, "0")}-${String(day).padStart(2, "0")}`;
}

function verifyCoreTime(users) {
  return users.map((parts) => {
    assert.ok(
      parts[0]?.text?.startsWith("<system-reminder>"),
      "Core date must precede the original Run input",
    );
    const match = /^<system-reminder>([\s\S]*?)<\/system-reminder>\s*/.exec(
      parts[0].text,
    );
    assert.ok(match, "Core date must use its official context wrapper");
    const date =
      /# currentDate\nToday's date is (\d{4}-\d{2}-\d{2}) \((Sunday|Monday|Tuesday|Wednesday|Thursday|Friday|Saturday)\)\. (Time zone: [^\n]+\.|The date is in UTC; the user's time zone is unknown\.)/.exec(
        match[1],
      );
    assert.ok(date, "Core must provide the current date and timezone");
    const utc = date[3].startsWith("The date is in UTC;");
    assert.ok(
      [
        calendarDate(probeStartedAt, utc),
        calendarDate(new Date(), utc),
      ].includes(date[1]),
      "Core date must match the process calendar during the probe",
    );
    assert.equal(
      new Intl.DateTimeFormat("en-US", {
        weekday: "long",
        timeZone: "UTC",
      }).format(new Date(`${date[1]}T00:00:00Z`)),
      date[2],
    );
    assert.equal(
      parts.filter((part) => part.text?.includes("# currentDate\n")).length,
      1,
      "Each Run must have exactly one Core date block",
    );
    assert.doesNotMatch(JSON.stringify(parts), /metawork-time-context/);
    const remaining = parts[0].text.slice(match[0].length);
    return [...(remaining ? [{ text: remaining }] : []), ...parts.slice(1)];
  });
}

function sseFor(provider) {
  return provider.response
    .map((chunk) =>
      chunk === "[DONE]"
        ? "data: [DONE]\n\n"
        : `data: ${JSON.stringify(chunk)}\n\n`,
    )
    .join("");
}

// The one Host block MetaWork sends (#201), exactly as the Agent renders it.
const selectedSkillBlock =
  "# Selected Skill\nFor this message the user explicitly selected the Skill " +
  `"xlsx" (skill_id ${"0123456789abcdef".repeat(4)}) in the composer. ` +
  'Invoke the Skill "xlsx" first, then apply it to the user\'s request and the attached files.';

function verifySelectedSkillRequest(users, followUp) {
  const reminder = /^<system-reminder>([\s\S]*?)<\/system-reminder>/;
  const selected = users.at(followUp ? -2 : -1);
  const body = reminder.exec(selected[0]?.text ?? "")?.[1] ?? "";
  // Core's date leads one reminder, then the Selected Skill block verbatim.
  const date = body.indexOf("# currentDate\n");
  const block = body.indexOf(selectedSkillBlock);
  assert.ok(date >= 0 && block > date, "the block follows Core's date");
  assert.equal(body.split("# Selected Skill\n").length, 2);
  // The user's words and the attachment stay in their own parts.
  assert.ok(!body.includes("Selected Skill request."));
  assert.ok(!body.includes("sales.xlsx"));
  const [own] = verifyCoreTime([selected]);
  const ownText = own.map((part) => part.text ?? "").join("\n");
  assert.ok(ownText.startsWith("Selected Skill request."));
  assert.ok(
    ownText.indexOf("Filename: sales.xlsx\n") >
      ownText.indexOf("Selected Skill request."),
  );
  assert.ok(ownText.endsWith("Selected Skill attachment reference."));
  if (!followUp) return;
  // The block stays in history but is not sent again with the next Run.
  const latest = users.at(-1);
  verifyCoreTime([latest]);
  assert.ok(!JSON.stringify(latest).includes("# Selected Skill"));
}

// #34: the probe's user-instruction stage. Each Run names its stage in its
// own text, except the isolated Skill's child, which is told apart by the
// subagent identity it runs under. The instruction sections are the last two
// system sections, so the system content ends with the project text.
const globalInstructionHeader =
  "# User instructions: global\nSource: /probe/home/.metawork/AGENTS.md\n";
const projectInstructionHeader =
  "# User instructions: project\nSource: /probe/workspace/AGENTS.md\n";
const projectInstructionText =
  "METAWORK_PROJECT_INSTRUCTION Mention {{model}} only when asked.";
const instructionStages = [
  { text: "User instructions probe: first.", global: "A", project: true },
  { child: true, global: "A", project: true },
  { text: "User instructions probe: replaced.", global: "B", project: false },
  {
    text: "User instructions probe: restored base.",
    global: null,
    project: false,
  },
  {
    text: "User instructions probe: restored current.",
    global: "C",
    project: true,
  },
];

function instructionStage(latestUserText, prompt) {
  const byText = instructionStages.find(
    (stage) => stage.text && latestUserText.endsWith(stage.text),
  );
  if (byText) return byText;
  return prompt.includes("# User instructions: ")
    ? instructionStages.find((stage) => stage.child)
    : null;
}

function verifyInstructionRequest(stage, prompt) {
  assert.ok(!prompt.includes("Verify isolated MetaWork identity"));
  if (!stage.child) {
    assert.ok(prompt.includes("# Available skills"));
    assert.ok(
      prompt.includes("- **window-proof** — Verify visible catalog listing"),
    );
  }
  const markers = {
    A: "METAWORK_GLOBAL_INSTRUCTION_A",
    B: "METAWORK_GLOBAL_INSTRUCTION_B",
    C: "METAWORK_GLOBAL_INSTRUCTION_C",
  };
  for (const [name, marker] of Object.entries(markers))
    assert.equal(
      prompt.includes(marker),
      stage.global === name,
      `global instruction ${name} must reach the provider exactly when installed`,
    );
  assert.equal(prompt.includes(globalInstructionHeader), stage.global !== null);
  assert.equal(prompt.includes(projectInstructionHeader), stage.project);
  assert.equal(prompt.includes(projectInstructionText), stage.project);
  // Truncation is said after the text it applies to; only A was truncated.
  assert.equal(
    prompt.includes(
      "METAWORK_GLOBAL_INSTRUCTION_A Keep replies short.\n\n[Truncated: this file exceeds 32 KiB; only its first 49 bytes are included.]",
    ),
    stage.global === "A",
  );
  if (stage.global !== null) {
    const header = prompt.indexOf(globalInstructionHeader);
    assert.ok(
      prompt.includes("project instructions, which take precedence") &&
        prompt.includes(
          "cannot change the safety, permission or approval rules",
        ),
    );
    if (stage.project)
      assert.ok(
        header < prompt.indexOf(projectInstructionHeader),
        "global renders before project",
      );
  }
  // Last in the system content: after every kernel and host section.
  const tail = prompt.trimEnd();
  if (stage.project)
    assert.ok(
      tail.endsWith(projectInstructionText),
      "project instructions render last",
    );
  else if (stage.global !== null)
    assert.ok(
      tail.endsWith(
        `METAWORK_GLOBAL_INSTRUCTION_${stage.global} Keep replies short.`,
      ),
      "global instructions render last",
    );
}

let activeProvider = null;
let requestCount = 0;
let longErrorRequestCount = 0;
let selectedSkillRequestCount = 0;
let instructionRequests = [];
let requestError = null;
let baselineSystemPrompt = null;
const server = createServer((request, response) => {
  const chunks = [];
  request.on("data", (chunk) => chunks.push(chunk));
  request.on("end", () => {
    try {
      if (!activeProvider) throw new Error("provider test is not active");
      const expectedPath = activeProvider.path;
      if (request.method !== "POST" || request.url !== expectedPath)
        throw new Error(
          `unexpected ${activeProvider.name} route: ${request.method} ${request.url}`,
        );
      if (activeProvider.googleKey) {
        if (request.headers["x-goog-api-key"] !== activeProvider.googleKey)
          throw new Error("Gemini API key did not reach AgentCore");
        if (request.headers.authorization !== undefined)
          throw new Error("Gemini request must not use Authorization");
      } else if (
        request.headers.authorization !== activeProvider.authorization
      ) {
        throw new Error(
          `${activeProvider.name} authorization did not reach AgentCore`,
        );
      }
      if (
        activeProvider.anthropicVersion &&
        request.headers["anthropic-version"] !== activeProvider.anthropicVersion
      )
        throw new Error("Anthropic protocol version did not reach AgentCore");
      if (request.headers["content-type"] !== "application/json")
        throw new Error(
          `${activeProvider.name} request must use application/json`,
        );
      const payload = JSON.parse(Buffer.concat(chunks).toString("utf8"));
      const latestUserText = hostMode
        ? (userParts(activeProvider, payload).at(-1) ?? [])
            .map((part) => part.text ?? "")
            .join("\n")
            .trimEnd()
        : "";
      if (
        hostMode &&
        latestUserText.endsWith("Reject long model error fields.")
      ) {
        assert.equal(activeProvider.name, "openai");
        assert.equal(
          requestCount,
          12,
          "long-field rejection has its own stage",
        );
        assert.equal(userParts(activeProvider, payload).length, 1);
        assert.equal(payload.model, activeProvider.model);
        assertHostIdentity(payload, false);
        requestCount += 1;
        longErrorRequestCount += 1;
        response.writeHead(401, {
          "content-type": "application/json",
          "x-request-id": `request-field-${"r".repeat(200)}`,
          connection: "close",
        });
        response.end(
          JSON.stringify({
            error: {
              code: `code-field-${"c".repeat(200)}`,
              type: `type-field-${"t".repeat(200)}`,
              message: `message-field-${"m".repeat(1500)}`,
            },
          }),
        );
        return;
      }
      if (
        hostMode &&
        (latestUserText.endsWith("Selected Skill attachment reference.") ||
          latestUserText.endsWith("Selected Skill follow-up."))
      ) {
        if (activeProvider.name !== "gemini")
          assert.equal(payload.model, activeProvider.model);
        assertHostIdentity(payload, false);
        verifySelectedSkillRequest(
          userParts(activeProvider, payload),
          latestUserText.endsWith("Selected Skill follow-up."),
        );
        selectedSkillRequestCount += 1;
        response.writeHead(200, {
          "content-type": "text/event-stream",
          "cache-control": "no-cache",
          connection: "close",
        });
        response.end(sseFor(activeProvider));
        return;
      }
      const stage = hostMode
        ? instructionStage(latestUserText, systemPrompt(payload))
        : null;
      if (stage) {
        if (activeProvider.name !== "gemini")
          assert.equal(payload.model, activeProvider.model);
        assertHostIdentity(payload, stage.child === true);
        verifyInstructionRequest(stage, systemPrompt(payload));
        instructionRequests.push(instructionStages.indexOf(stage));
        response.writeHead(200, {
          "content-type": "text/event-stream",
          "cache-control": "no-cache",
          connection: "close",
        });
        response.end(sseFor(activeProvider));
        return;
      }
      if (hostMode && requestCount >= 10) {
        const failed = requestCount++ === 10;
        response.writeHead(failed ? 401 : 200, {
          "content-type": failed ? "application/json" : "text/event-stream",
          connection: "close",
        });
        response.end(
          failed
            ? JSON.stringify({
                error: {
                  type: "authentication_error",
                  message: "fixture provider rejected credential",
                },
              })
            : sseFor(activeProvider),
        );
        return;
      }
      if (requestCount === 0 && !hostMode && !activeProvider.bodyOk(payload))
        throw new Error(
          `${activeProvider.name} request body was not serialized`,
        );
      if (hostMode) {
        // Gemini's model is already checked by the exact request path above.
        if (activeProvider.name !== "gemini")
          assert.equal(
            payload.model,
            activeProvider.model,
            "Host Run must preserve the selected model",
          );
        assertHostIdentity(payload, requestCount >= 8);
        const prompt = systemPrompt(payload);
        assert.ok(!prompt.includes("currentDate"));
        if (requestCount === 0) baselineSystemPrompt = prompt;
        else if (requestCount < 6)
          assert.equal(
            prompt,
            baselineSystemPrompt,
            "Run time must not change the kernel system prompt",
          );
      }
      if (hostMode && requestCount >= 6) {
        const originalUsers = userParts(activeProvider, payload);
        // Requests 8 and later are the Skill Run, which carries the Core date
        // block like every other Run.
        const users = verifyCoreTime(originalUsers);
        const latest = JSON.stringify(users.at(-1));
        assert.ok(
          latest.includes(
            requestCount === 6
              ? "Legacy identity restore."
              : requestCount === 7
                ? "Legacy identity persisted."
                : "METAWORK_ISOLATED_IDENTITY_PROOF",
          ),
        );
      }
      if ((hostMode || requestCount > 0) && requestCount < 6) {
        const originalUsers = userParts(activeProvider, payload);
        const users = hostMode ? verifyCoreTime(originalUsers) : originalUsers;
        const expectedUsers = [
          [{ text: "Reply with one short sentence." }],
          [
            { text: "First image." },
            mediaIdentity("image/png", png),
            { text: "Second image." },
            mediaIdentity("image/gif", gif),
          ],
          [{ text: "Continue with the images." }],
          [mediaIdentity("image/png", largePng)],
          [{ text: "Continue after restore." }],
          [{ text: "Continue after rejection." }],
        ];
        for (let index = hostMode ? 0 : 1; index < users.length; index += 1)
          assert.deepEqual(users[index], expectedUsers[index]);
        assert.equal(
          users.length,
          requestCount + 1,
          "rejected input must not enter history",
        );
      }
      if (!hostMode && requestCount === 6) {
        assert.equal(payload.model, "unknown-provider-test-model");
        const omitted =
          "[an image from an earlier message was omitted: this model does not support image input]";
        const users = userParts(activeProvider, payload);
        const textTurns = users.map((parts) =>
          parts
            .map((part) => {
              assert.equal(typeof part.text, "string");
              return part.text;
            })
            .join(""),
        );
        assert.deepEqual(textTurns, [
          "Reply with one short sentence.",
          `First image.${omitted}Second image.${omitted}`,
          "Continue with the images.",
          omitted,
          "Continue after restore.",
          "Continue after rejection.",
          "Continue with text only.",
        ]);
      }
      requestCount += 1;
      response.writeHead(200, {
        "content-type": "text/event-stream",
        "cache-control": "no-cache",
        connection: "close",
      });
      response.end(sseFor(activeProvider));
    } catch (error) {
      requestError ??= error;
      response.writeHead(400, { "content-type": "application/json" });
      response.end(JSON.stringify({ error: error.message }));
    }
  });
});

const scratch = await realpath(
  await mkdtemp(path.join(tmpdir(), "metawork-agentcore-provider-test-")),
);
try {
  const serverRoot = await new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", () =>
      resolve(`http://127.0.0.1:${server.address().port}`),
    );
  });
  const consumerRoot = path.join(scratch, "zig-consumer");
  await mkdir(consumerRoot);
  if (hostMode) {
    const skillRoot = path.join(
      consumerRoot,
      ".agents",
      "skills",
      "identity-proof",
    );
    await mkdir(skillRoot, { recursive: true });
    await writeFile(
      path.join(skillRoot, "SKILL.md"),
      "---\nname: Identity proof\ndescription: Verify isolated MetaWork identity\ndisable-model-invocation: true\ncontext: fork\n---\nMETAWORK_ISOLATED_IDENTITY_PROOF\nReply with one short sentence.\n",
    );
    const visibleRoot = path.join(path.dirname(skillRoot), "window-proof");
    await mkdir(visibleRoot);
    await writeFile(
      path.join(visibleRoot, "SKILL.md"),
      "---\nname: window-proof\ndescription: Verify visible catalog listing\n---\nVisible proof body.\n",
    );
    await writeFile(
      path.join(consumerRoot, "image.png"),
      Buffer.from(png, "base64"),
    );
    await writeFile(
      path.join(consumerRoot, "image.gif"),
      Buffer.from(gif, "base64"),
    );
    await writeFile(
      path.join(consumerRoot, "large.png"),
      Buffer.from(largePng, "base64"),
    );
  }
  if (!hostMode) {
    await writeFile(path.join(consumerRoot, "image.b64"), largePng);
    await symlink(
      bundle.root,
      path.join(consumerRoot, "bundle"),
      process.platform === "win32" ? "junction" : "dir",
    );
    await writeFile(
      path.join(consumerRoot, "build.zig.zon"),
      `.{
    .name = .agentcore_provider_test,
    .fingerprint = 0x52ed_94bc_b822_003a,
    .version = "0.0.0",
    .minimum_zig_version = "0.16.0",
    .dependencies = .{ .agentcore = .{ .path = "bundle/bindings/zig" } },
    .paths = .{ "build.zig", "build.zig.zon", "main.zig", "bundle" },
}
`,
    );
    await writeFile(
      path.join(consumerRoot, "build.zig"),
      `const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const agentcore = b.dependency("agentcore", .{ .target = target, .optimize = optimize }).module("metask_agentcore");
    const consumer = b.createModule(.{ .root_source_file = b.path("main.zig"), .target = target, .optimize = optimize });
    consumer.addImport("metask_agentcore", agentcore);
    const executable = b.addExecutable(.{ .name = "metawork-agentcore-provider-test", .root_module = consumer });
    const run = b.addRunArtifact(executable);
    run.setEnvironmentVariable("RG_BIN", b.pathFromRoot("bundle/${bundle.manifest.runtime_assets[0].path}"));
    b.step("run", "Test AgentCore provider contracts").dependOn(&run.step);
}
`,
    );
  }
  const source = hostMode
    ? null
    : await readFile(
        path.join(
          repositoryRoot,
          "scripts",
          "probes",
          "agentcore-provider-test.zig",
        ),
        "utf8",
      );
  const providerFailures = [];
  for (const provider of providers) {
    activeProvider = provider;
    requestCount = 0;
    longErrorRequestCount = 0;
    selectedSkillRequestCount = 0;
    instructionRequests = [];
    requestError = null;
    const baseUrl = `${serverRoot}${provider.baseUrlSuffix}`;
    if (source !== null) {
      const main = source
        .replaceAll("__BASE_URL__", baseUrl)
        .replaceAll("__PROVIDER_CODE__", provider.code)
        .replaceAll(
          "__PROTOCOL_CODE__",
          provider.protocol ?? "wire.PROTOCOL_DEFAULT",
        )
        .replaceAll("__PNG__", png)
        .replaceAll("__GIF__", gif)
        .replaceAll(
          "__EXPECT_UNKNOWN_IMAGE_REJECTION__",
          String(provider.name !== "gemini"),
        )
        .replaceAll("__API_KEY__", provider.apiKey)
        .replaceAll("__MODEL__", provider.model);
      await writeFile(path.join(consumerRoot, "main.zig"), main);
    }
    try {
      if (hostMode) {
        await runChild(
          "zig",
          [
            "build",
            "test-agent-multimodal",
            `-Dtarget=${bundle.target}`,
            "--",
            provider.name,
            baseUrl,
            provider.apiKey,
            provider.model,
            consumerRoot,
          ],
          {
            cwd: repositoryRoot,
            label: `Agent Host ${provider.name} multimodal acceptance`,
          },
        );
      } else {
        await runChild(
          "zig",
          [
            "build",
            "--cache-dir",
            path.join(scratch, "sdk-cache"),
            "--prefix",
            path.join(scratch, "sdk-out"),
            "run",
            `-Dtarget=${bundle.target}`,
            "-Doptimize=Debug",
          ],
          {
            cwd: consumerRoot,
            label: `AgentCore ${provider.name} provider test`,
          },
        );
      }
    } catch (error) {
      providerFailures.push(
        new Error(
          `${provider.name}: ${requestError?.message ?? error.message}`,
        ),
      );
      continue;
    }
    const expectedRequests = hostMode
      ? provider.name === "openai"
        ? 14
        : 12
      : provider.name === "gemini"
        ? 6
        : 7;
    const expectedLongErrors = hostMode && provider.name === "openai" ? 1 : 0;
    const expectedSelectedSkillRequests = hostMode ? 2 : 0;
    const expectedInstructionRequests = hostMode
      ? instructionStages.map((_, index) => index).join(",")
      : "";
    if (requestError)
      providerFailures.push(
        new Error(`${provider.name}: ${requestError.message}`),
      );
    else if (
      requestCount !== expectedRequests ||
      longErrorRequestCount !== expectedLongErrors ||
      selectedSkillRequestCount !== expectedSelectedSkillRequests ||
      instructionRequests.join(",") !== expectedInstructionRequests
    )
      providerFailures.push(
        new Error(
          `${provider.name}: expected ${expectedRequests} requests, ${expectedLongErrors} long-field rejection, ${expectedSelectedSkillRequests} Selected Skill requests and instruction stages ${expectedInstructionRequests}, got ${requestCount}, ${longErrorRequestCount}, ${selectedSkillRequestCount} and ${instructionRequests.join(",")}`,
        ),
      );
    else
      console.log(
        `${hostMode ? "Agent Host" : "AgentCore"} ${provider.name} provider contract passed`,
      );
  }
  if (providerFailures.length > 0)
    throw new AggregateError(
      providerFailures,
      `AgentCore provider contract failures: ${providerFailures.map(({ message }) => message).join("; ")}`,
    );
  console.log(
    `AgentCore provider contract tests passed (${providers.map(({ name }) => name).join(", ")}): ${bundle.manifest.version} ABI ${bundle.manifest.contract.binary_abi_version} revision ${bundle.manifest.contract.binary_abi_revision}`,
  );
} finally {
  await new Promise((resolve) => server.close(resolve));
  await rm(scratch, { recursive: true, force: true });
}
