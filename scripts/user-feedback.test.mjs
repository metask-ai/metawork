import assert from "node:assert/strict";
import test from "node:test";

import { BridgeClient } from "../frontend/src/bridge/client.ts";
import { utf8Parts } from "../frontend/src/bridge/feedback.ts";
import { buildTranscript } from "../frontend/src/features/feedback/transcript.ts";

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

test("a connection failure is reported without a Workbench connection or a session", async () => {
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
  const transcript = await buildTranscript("9", read, async () => {
    throw new Error("no tools");
  });
  const users = transcript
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

test("a saved session is exported by the Host and submitted by name, never staged from the Renderer", async () => {
  const calls = [];
  let exported = {
    state: "ready",
    files: [
      { name: "transcript.jsonl", bytes: "120", maskedLines: "1" },
      { name: "meta.json", bytes: "19", maskedLines: "0" },
    ],
  };
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      if (command === "metawork.events.connect") return connected;
      calls.push({ command, payload });
      if (command === "metawork.feedback.exportSession")
        return { requestId: payload.requestId, ...exported };
      if (command === "metawork.feedback.previewSession")
        return { text: '{"role":"user"}\n', truncated: true };
      return { requestId: payload.requestId, state: "sent", reportId: "FB-1" };
    }),
  });
  await assert.rejects(
    client.exportFeedbackSession(key, "9"),
    /Host connection is unavailable/,
  );
  await assert.rejects(
    client.submitFeedback({
      kind: "bug",
      description: "x",
      key,
      session: true,
    }),
    /Host connection is unavailable/,
  );
  assert.equal(calls.length, 0);
  await client.connect();

  const session = await client.exportFeedbackSession(key, "9");
  assert.equal(session.state, "ready");
  assert.deepEqual(
    session.files.map((file) => file.name),
    ["transcript.jsonl", "meta.json"],
  );
  assert.deepEqual(
    { ...calls[0].payload, requestId: "" },
    {
      generation: "3",
      requestId: "",
      key,
      taskId: "9",
    },
  );
  assert.deepEqual(
    await client.previewFeedbackSession(key, "transcript.jsonl"),
    {
      text: '{"role":"user"}\n',
      truncated: true,
    },
  );
  assert.deepEqual(calls[1].payload, {
    generation: "3",
    key,
    name: "transcript.jsonl",
  });

  const result = await client.submitFeedback({
    kind: "bug",
    description: "x",
    key,
    session: true,
  });
  assert.equal(result.state, "sent");
  assert.deepEqual(
    calls.map((call) => call.command),
    [
      "metawork.feedback.exportSession",
      "metawork.feedback.previewSession",
      "metawork.feedback.submit",
    ],
  );
  assert.equal(calls[2].payload.session, true);
  assert.equal("transcriptBytes" in calls[2].payload, false);

  // Only a ready session names files, each a file AgentCore writes, once.
  for (const invalid of [
    { state: "ready", files: [] },
    {
      state: "none",
      files: [{ name: "transcript.jsonl", bytes: "1", maskedLines: "0" }],
    },
    {
      state: "ready",
      files: [{ name: "checkpoint.bin", bytes: "1", maskedLines: "0" }],
    },
    {
      state: "ready",
      files: [
        { name: "meta.json", bytes: "1", maskedLines: "0" },
        { name: "meta.json", bytes: "1", maskedLines: "0" },
      ],
    },
    { state: "exported", files: [] },
  ]) {
    exported = invalid;
    await assert.rejects(client.exportFeedbackSession(key, "9"));
  }
  for (const state of ["none", "missing", "too_large", "unavailable"]) {
    exported = { state, files: [] };
    assert.equal((await client.exportFeedbackSession(key, "9")).state, state);
  }
});

test("a report is reproduced by the Host, which answers the saved session and what the report says of itself", async () => {
  const calls = [];
  const origin = {
    reportId: "FB-20261206-XBB5TQ5P",
    kind: "bug",
    createdAt: "2026-12-06T05:39:40.077Z",
    version: "0.3.4",
    model: "glm-5.3",
    client: [{ name: "os", value: "macos" }],
    diagnostics: [{ name: "http_status", value: "429" }],
  };
  let answer = {
    state: "imported",
    sessionId: "000001a2431a8119c7b05379",
    messageCount: "2",
    report: origin,
  };
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      if (command === "metawork.events.connect") return connected;
      calls.push({ command, payload });
      return { requestId: payload.requestId, ...answer };
    }),
  });
  await assert.rejects(
    client.reproduceFeedback(origin.reportId, "7", "1"),
    /Host connection is unavailable/,
  );
  await client.connect();

  const reproduced = await client.reproduceFeedback(origin.reportId, "7", "1");
  assert.equal(reproduced.state, "imported");
  assert.equal(reproduced.sessionId, "000001a2431a8119c7b05379");
  assert.deepEqual(reproduced.report, origin);
  assert.equal(calls[0].command, "metawork.feedback.reproduce");
  // The request names the report and the folder; no token passes through.
  assert.deepEqual(Object.keys(calls[0].payload).sort(), [
    "expectedWorkspaceEpoch",
    "generation",
    "reportId",
    "requestId",
    "workspaceId",
  ]);
  assert.equal(calls[0].payload.reportId, origin.reportId);
  assert.equal(calls[0].payload.workspaceId, "7");

  for (const state of [
    "no_token",
    "workspace_unavailable",
    "token_refused",
    "not_found",
    "no_session",
    "invalid",
    "too_large",
    "unavailable",
  ]) {
    answer = { state, sessionId: null, messageCount: null, report: null };
    assert.equal(
      (await client.reproduceFeedback(origin.reportId, "7", "1")).state,
      state,
    );
  }
  // An answer for another report, a failure that names a session, or an
  // imported one that names none is not an answer.
  for (const invalid of [
    {
      state: "imported",
      sessionId: "000001a2431a8119c7b05379",
      messageCount: "2",
      report: { ...origin, reportId: "FB-20261206-OTHERONE" },
    },
    {
      state: "not_found",
      sessionId: "000001a2431a8119c7b05379",
      messageCount: null,
      report: null,
    },
    { state: "imported", sessionId: null, messageCount: null, report: null },
    {
      state: "imported",
      sessionId: "../../etc",
      messageCount: "2",
      report: origin,
    },
    {
      state: "imported",
      sessionId: "000001a2431a8119c7b05379",
      messageCount: "2",
      report: { ...origin, kind: "crash" },
    },
  ]) {
    answer = invalid;
    await assert.rejects(client.reproduceFeedback(origin.reportId, "7", "1"));
  }
});
