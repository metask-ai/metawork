import assert from "node:assert/strict";
import test from "node:test";

import { BridgeClient, utf8Parts } from "../frontend/src/services/client.ts";
import { decodeFeedbackDescription } from "../frontend/src/contracts/feedback.ts";
import {
  buildTranscript,
  transcriptPreviewCharacters,
} from "../frontend/src/features/feedback/transcript.ts";

const key = "11111111-2222-4333-8444-555555555555";

function bridgeWith(invoke) {
  return { invoke, on: () => () => undefined };
}

const connected = {
  accepted: true,
  contractId: "metawork.renderer-bridge",
  contractRevision: 1,
  generation: "3",
  error: null,
  attachmentInput: { mode: "native_paths", maxChunkBytes: "131072" },
};

test("a connection failure is reported without an App connection or a session", async () => {
  const calls = [];
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return { requestId: payload.requestId, state: "sent", reportId: "FB-1" };
    }),
  });
  const result = await client.submitFeedback({
    kind: "error",
    description: "",
    key,
    diagnostics: { source: "connection", code: "connection.failed" },
  });
  assert.equal(result.state, "sent");
  assert.equal(calls.length, 1);
  assert.equal(calls[0].command, "metawork.feedback.submit");
  assert.equal("generation" in calls[0].payload, false);
  await assert.rejects(
    client.submitFeedback({
      kind: "bug",
      description: "x",
      key,
      transcript: "{}\n",
    }),
    /Host connection is unavailable/,
  );
  assert.equal(calls.length, 1);
});

test("a session larger than one Bridge message is staged in parts and then exported", async () => {
  const staged = [];
  const submitted = [];
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      if (command === "metawork.events.connect") return connected;
      if (command === "metawork.feedback.stage") {
        assert.equal(
          Number(payload.offset),
          staged.join("").length === 0 ? 0 : Buffer.byteLength(staged.join("")),
        );
        staged.push(payload.text);
        return { stagedBytes: String(Buffer.byteLength(staged.join(""))) };
      }
      submitted.push(payload);
      return { requestId: payload.requestId, state: "saved", reportId: null };
    }),
  });
  await client.connect();
  const line =
    JSON.stringify({
      role: "user",
      blocks: [{ type: "text", text: "汉字".repeat(40_000) }],
    }) + "\n";
  const transcript = line.repeat(8);
  assert.ok(Buffer.byteLength(transcript) > 1024 * 1024);
  const result = await client.submitFeedback(
    { kind: "bug", description: "long", key, transcript },
    "archive",
  );
  assert.equal(result.state, "saved");
  assert.ok(staged.length > 1);
  for (const part of staged) assert.ok(Buffer.byteLength(part) <= 128 * 1024);
  assert.equal(staged.join(""), transcript);
  assert.equal(
    submitted[0].transcriptBytes,
    String(Buffer.byteLength(transcript)),
  );
  assert.equal(submitted[0].delivery, "archive");
  assert.equal("transcript" in submitted[0], false);
});

test("UTF-8 parts never split a character", () => {
  const bytes = new TextEncoder().encode("a😀b汉".repeat(10));
  const parts = utf8Parts(bytes, 5);
  assert.ok(parts.every((part) => part.length <= 5 && part.length > 0));
  assert.equal(
    parts
      .map((part) => new TextDecoder("utf-8", { fatal: true }).decode(part))
      .join(""),
    "a😀b汉".repeat(10),
  );
});

function run(id) {
  return {
    id,
    input: { kind: "text", text: `ask ${id}`, redacted: false },
    additionalInputs: [],
    toolLog: { count: "0", revision: "0" },
    output: { commentary: [], response: `answer ${id}`, provisional: "" },
  };
}

function previewText({ turns, first, last }) {
  return turns
    .slice(first - 1, last)
    .flat()
    .map((row) => row.text)
    .join("\n");
}

test("a transcript covers every Run of the Task, not only the loaded page", async () => {
  const ids = ["1", "2", "3", "4", "5", "6", "7", "8"];
  const scopes = [];
  const read = async (scope) => {
    scopes.push(scope.beforeRunId);
    const end =
      scope.beforeRunId === null ? ids.length : ids.indexOf(scope.beforeRunId);
    const runs = ids.slice(Math.max(0, end - 4), end).map(run);
    return {
      securityEpoch: "1",
      historyEpoch: "1",
      taskPage: {
        runManifest: ids.map((id) => ({ id, contentVersion: "1" })),
        task: { id: "9", runs: scope.beforeRunId === null ? runs : [] },
      },
      historyPage:
        scope.beforeRunId === null
          ? null
          : { beforeRunId: scope.beforeRunId, nextBeforeRunId: null, runs },
    };
  };
  const { text, excerpt } = await buildTranscript("9", read, async () => {
    throw new Error("no tools");
  });
  const users = text
    .trim()
    .split("\n")
    .map((line) => JSON.parse(line))
    .filter((message) => message.role === "user")
    .map((message) => message.blocks[0].text);
  assert.deepEqual(
    users,
    ids.map((id) => `ask ${id}`),
  );
  assert.deepEqual(scopes, [null, "5"]);
  assert.equal(excerpt.first, 4);
  assert.equal(excerpt.last, 8);
  assert.equal(excerpt.turns.length, 8);
  assert.doesNotMatch(previewText(excerpt), /ask [123]/);
  assert.match(previewText(excerpt), /ask 4.*answer 8/s);
});

test("a retry's turn in a transcript has its reply and no user line", async () => {
  const runs = ["1", "2"].map(run);
  runs[1].input = { kind: "retry" };
  const read = async () => ({
    taskPage: { task: { id: "9", runs }, runManifest: runs },
  });
  const { text, excerpt } = await buildTranscript("9", read, async () => {
    throw new Error("no tools");
  });
  assert.deepEqual(
    text
      .trim()
      .split("\n")
      .map((line) => JSON.parse(line).role),
    ["user", "assistant", "assistant"],
  );
  assert.deepEqual(excerpt.turns[1], [{ role: "assistant", text: "answer 2" }]);
});

test("a transcript keeps what each message quoted apart from its words", async () => {
  const runs = ["1"].map(run);
  runs[0].input.quotes = [
    { source: "assistant", text: "use port 3000" },
    { source: "user", text: "ship it" },
  ];
  runs[0].additionalInputs.push({
    state: "adopted",
    text: "follow-up",
    quotes: [{ source: "inbox", text: "a report" }],
  });
  const read = async () => ({
    taskPage: { task: { id: "9", runs }, runManifest: runs },
  });
  const { text } = await buildTranscript("9", read, async () => {
    throw new Error("no tools");
  });
  assert.deepEqual(
    text
      .trim()
      .split("\n")
      .map((line) => JSON.parse(line))
      .filter((message) => message.role === "user")
      .map((message) => message.blocks.map((block) => block.text)),
    [
      ["[quote: assistant]\nuse port 3000", "[quote: user]\nship it", "ask 1"],
      ["[quote: inbox]\na report", "follow-up"],
    ],
  );
});

test("historical previews count Runs, including additional inputs and tools, and preserve the full transcript", async () => {
  const runs = ["1", "2", "3", "4", "5", "6", "7", "8"].map(run);
  runs[5].additionalInputs.push({ state: "adopted", text: "follow-up" });
  runs[5].toolLog.count = "1";
  const read = async () => ({
    taskPage: { task: { id: "9", runs }, runManifest: runs },
  });
  const record = {
    id: "read",
    name: "Read",
    input: "file",
    content: "read result",
    isError: false,
  };
  const tools = async () => ({ entries: [record], nextAfterOrder: null });
  const { text, excerpt } = await buildTranscript("9", read, tools, "6");
  assert.deepEqual(
    [excerpt.first, excerpt.last, excerpt.turns.length],
    [2, 6, 8],
  );
  assert.match(
    previewText(excerpt),
    /ask 2.*follow-up.*read result.*answer 6/s,
  );
  assert.doesNotMatch(previewText(excerpt), /ask 1|ask 7|ask 8/);
  assert.deepEqual(excerpt.turns[5], [
    { role: "user", text: "ask 6" },
    { role: "user", text: "follow-up" },
    { role: "tool_input", tool: record, text: "file" },
    { role: "tool_output", tool: record, text: "read result" },
    { role: "assistant", text: "answer 6" },
  ]);
  assert.match(text, /"type":"tool_use".*"type":"tool_result"/s);
  assert.match(text, /ask 1.*answer 8/s);
  const early = await buildTranscript("9", read, tools, "2");
  assert.deepEqual([early.excerpt.first, early.excerpt.last], [1, 2]);
  assert.doesNotMatch(previewText(early.excerpt), /ask 3/);
  assert.equal(early.text, text);

  runs[4].output.response = "x".repeat(transcriptPreviewCharacters);
  const large = await buildTranscript("9", read, tools, "6");
  assert.equal(large.excerpt.first, 6);
  assert.match(previewText(large.excerpt), /ask 6/);
  assert.doesNotMatch(previewText(large.excerpt), /ask 5/);
  assert.ok(large.text.length > transcriptPreviewCharacters);
});

test("a report the service refused as too large is exported with the same key and whole session", async () => {
  // Host staging rules: a part must continue the staged bytes; offset 0
  // starts the transcript over.
  const staging = new Map();
  const submitted = [];
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      if (command === "metawork.events.connect") return connected;
      if (command === "metawork.feedback.stage") {
        const current =
          payload.offset === "0" ? "" : (staging.get(payload.key) ?? "");
        if (Number(payload.offset) !== Buffer.byteLength(current))
          throw new Error("staging offset rejected");
        staging.set(payload.key, current + payload.text);
        return {
          stagedBytes: String(Buffer.byteLength(staging.get(payload.key))),
        };
      }
      assert.equal(
        payload.transcriptBytes,
        String(Buffer.byteLength(staging.get(payload.key))),
      );
      submitted.push({ ...payload, staged: staging.get(payload.key) });
      return payload.delivery === "upload"
        ? { requestId: payload.requestId, state: "too_large", reportId: null }
        : { requestId: payload.requestId, state: "saved", reportId: null };
    }),
  });
  await client.connect();
  const transcript = "x".repeat(1_126_400);
  const report = { kind: "bug", description: "long", key, transcript };
  assert.equal((await client.submitFeedback(report)).state, "too_large");
  assert.equal((await client.submitFeedback(report, "archive")).state, "saved");
  assert.equal((await client.submitFeedback(report)).state, "too_large");
  assert.deepEqual(
    submitted.map((item) => [
      item.delivery,
      item.key,
      item.staged === transcript,
    ]),
    [
      ["upload", key, true],
      ["archive", key, true],
      ["upload", key, true],
    ],
  );
});

test("the description names the crash summary while untaken and whether logs hold detail", () => {
  assert.deepEqual(
    decodeFeedbackDescription({
      crashBytes: "120",
      detailLogs: false,
      automaticReports: true,
    }),
    { crashBytes: "120", detailLogs: false, automaticReports: true },
  );
  assert.deepEqual(
    decodeFeedbackDescription({
      crashBytes: null,
      detailLogs: true,
      automaticReports: false,
    }),
    { crashBytes: null, detailLogs: true, automaticReports: false },
  );
  assert.throws(() => decodeFeedbackDescription({ crashBytes: "120" }));
  assert.throws(() =>
    decodeFeedbackDescription({ crashBytes: null, detailLogs: "yes" }),
  );
  assert.throws(() =>
    decodeFeedbackDescription({
      crashBytes: null,
      crashTaskId: null,
      detailLogs: false,
    }),
  );
});

test("a report names its Task and Run, and an automatic one says so", async () => {
  const calls = [];
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push(payload);
      return { requestId: payload.requestId, state: "sent", reportId: "FB-1" };
    }),
  });
  await client.submitFeedback({
    kind: "bug",
    description: "wrong file",
    key,
    taskId: "3",
    runId: "7",
  });
  await client.submitFeedback({
    kind: "error",
    description: "",
    key,
    crash: true,
    automatic: true,
  });
  assert.equal(calls[0].taskId, "3");
  assert.equal(calls[0].runId, "7");
  assert.equal("automatic" in calls[0], false);
  assert.equal(calls[1].automatic, true);
  assert.equal(calls[1].crash, true);
  assert.equal("taskId" in calls[1], false);
});
