import { fixtureModelSelection } from "./test-support/fixture-model-selection.mjs";
import { readFixtureCheckpoint } from "./test-support/checkpoint-history.mjs";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { readdir, readFile, stat } from "node:fs/promises";
import { join } from "node:path";

// Real Application/Bridge/Product/canonical Core; only model replies are
// fixtures. A new Task keeps its Conversation as an AgentCore saved session:
// the model is given the earlier turns again after a cold restart, and the
// MetaCodes CLI named by `cli` continues the same session.
export async function runSavedSessionVertical({
  invoke,
  snapshot,
  poll,
  provider,
  textSse,
  workspaceId,
  workspaceEpoch,
  workspaceRoot,
  catalog,
  historyPath,
  checkpointRoot,
  stateRoot,
  cli,
}) {
  const evidence = {
    scope:
      "Real Application/Bridge/Product/canonical Core with scripted model replies",
    cases: [],
  };
  const read = async (id) =>
    (await snapshot({ taskId: id })).tasks.find((task) => task.id === id);
  const modelSnapshot = await snapshot();
  const created = await invoke("metawork.tasks.create", {
    projectId: null,
    workspace: {
      kind: "manual",
      workspaceId,
      expectedWorkspaceEpoch: workspaceEpoch,
    },
    modelSelection: fixtureModelSelection(modelSnapshot),
    expectedSkillCatalogRevision: catalog.revision,
    expectedSkillSelectionRevision: catalog.selectionRevision,
    approvalMode: "manual",
  });
  assert.equal(created.accepted, true, JSON.stringify(created));
  const taskId = created.taskId;
  // A title of the user's own, so no automatic title request is made.
  await invoke("metawork.tasks.rename", { taskId, title: "Saved session" });

  // The Task names its saved session before it has run.
  const named = await poll(
    async () =>
      (await readFixtureCheckpoint(historyPath, taskId))?.savedSessionId,
    20_000,
    "saved session id in Task history",
  );
  assert.match(named, /^[0-9a-f]{24}$/);
  evidence.savedSessionId = named;

  // The Core's requests for this Task carry the user texts in order.
  function conversation(request) {
    return request.messages
      .map((message) => `${message.role}:${JSON.stringify(message.content)}`)
      .join("\n");
  }
  function expectTurns(request, turns) {
    const seen = conversation(request);
    let from = 0;
    for (const turn of turns) {
      const at = seen.indexOf(turn, from);
      assert.ok(at >= 0, `the model was not given "${turn}" in order`);
      from = at + turn.length;
    }
  }
  async function turn(operationId, text, answer, runCount) {
    const before = provider.requests.length;
    provider.enqueue(textSse(operationId, answer));
    assert.equal(
      (
        await invoke("metawork.tasks.sendInput", {
          taskId,
          operationId,
          input: { kind: "text", text },
        })
      ).outcome,
      "accepted",
    );
    await poll(
      async () => {
        const task = await read(taskId);
        return (
          task?.activeOperation === null &&
          task.runs.length === runCount &&
          task.runs.at(-1)?.terminal?.outcome === "completed"
        );
      },
      30_000,
      `saved session Run ${runCount} completed`,
    );
    // The Run counts as restorable once the saved session is confirmed to
    // hold it: a record with no blob, naming the same session.
    const record = await poll(
      async () => {
        const task = await readFixtureCheckpoint(historyPath, taskId);
        return task?.checkpointAnchor === "available" &&
          task.checkpoint?.session.last_run_id ===
            (await read(taskId)).runs.at(-1).id
          ? task
          : null;
      },
      20_000,
      `saved session record for Run ${runCount}`,
    );
    assert.equal(record.checkpoint.blob, null);
    assert.equal(record.checkpoint.session.logical_session_id, named);
    assert.equal(record.savedSessionId, named);
    return provider.requests.slice(before).at(-1);
  }

  await turn("saved-first", "remember kiwi", "noted kiwi", 1);
  expectTurns(
    await turn("saved-second", "which fruit was it", "it was kiwi", 2),
    ["remember kiwi", "noted kiwi", "which fruit was it"],
  );
  // A manual compaction changes the Conversation without a Run. AgentCore
  // writes the saved session after it too, and the record moves to it.
  provider.enqueue(textSse("saved-compact", "kiwi was the fruit"));
  const bindingEpoch = (await read(taskId)).binding.epoch;
  const compacting = await invoke("metawork.tasks.compact", {
    taskId,
    expectedBindingEpoch: bindingEpoch,
  });
  assert.equal(compacting.accepted, true, JSON.stringify(compacting));
  const compact = await poll(
    async () => {
      const current = (await read(taskId)).compacts.find(
        (item) => item.operationId === compacting.operationId,
      );
      return current &&
        !["queued", "compacting", "stopping"].includes(current.phase)
        ? current
        : null;
    },
    30_000,
    "saved session compaction",
  );
  assert.ok(
    ["compacted", "no_change", "degraded"].includes(compact.phase),
    JSON.stringify(compact),
  );
  const compacted = await poll(
    async () => {
      const task = await readFixtureCheckpoint(historyPath, taskId);
      return task?.checkpoint?.anchor.terminal.kind === "compact" ? task : null;
    },
    20_000,
    "saved session record for the compaction",
  );
  assert.equal(compacted.checkpoint.blob, null);
  assert.equal(compacted.checkpoint.session.logical_session_id, named);
  evidence.compactPhase = compact.phase;
  const transcript = await savedTranscript(stateRoot, named);
  assert.ok(transcript.bytes > 0);
  // Nothing was exported: the Task has no checkpoint directory.
  await assert.rejects(stat(join(checkpointRoot, taskId)), { code: "ENOENT" });
  evidence.transcriptPath = transcript.path;
  evidence.cases.push(
    "two Runs and a manual compaction covered by a record without a blob; saved session written; no checkpoint exported",
  );

  return {
    evidence,
    // With the application stopped, nothing else holds the session.
    async continueInCli() {
      if (!cli) {
        evidence.cases.push("METACODES_BIN not set: CLI continuation not run");
        return;
      }
      const request = await cliTurn({
        cli,
        stateRoot,
        workspaceRoot,
        sessionId: named,
        prompt: "and the colour",
        answer: "green",
      });
      expectTurns(request, [
        "remember kiwi",
        "noted kiwi",
        "which fruit was it",
        "it was kiwi",
        "and the colour",
      ]);
      evidence.cli = true;
      evidence.cases.push(
        "MetaCodes CLI --resume continued the Task's session and was given both turns",
      );
    },
    async verifyRestart() {
      // History is Product's own and is there before anything is restored.
      const restored = await read(taskId);
      assert.equal(restored.runs.length, 2);
      const turns = [
        "remember kiwi",
        "noted kiwi",
        "which fruit was it",
        "it was kiwi",
        ...(evidence.cli ? ["and the colour", "green"] : []),
        "say it once more",
      ];
      // The next message has the Host reopen the saved session by id.
      expectTurns(
        await turn("saved-restarted", "say it once more", "kiwi", 3),
        turns,
      );
      await assert.rejects(stat(join(checkpointRoot, taskId)), {
        code: "ENOENT",
      });
      evidence.cases.push(
        evidence.cli
          ? "after a cold restart the model was given the application's turns and the CLI's"
          : "after a cold restart the model was given both earlier turns",
      );
      await invoke("metawork.tasks.delete", { taskId });
      await poll(
        async () =>
          !(await snapshot()).tasks.some((task) => task.id === taskId),
        30_000,
        "saved session Task deleted",
      );
      await assert.rejects(stat(transcript.path), { code: "ENOENT" });
      evidence.cases.push(
        "deleting the Task removed its saved session under the dedicated agentcore state_dir",
      );
    },
  };
}

async function savedTranscript(stateRoot, sessionId) {
  for (const project of await readdir(join(stateRoot, "projects"))) {
    const path = join(
      stateRoot,
      "projects",
      project,
      sessionId,
      "transcript.jsonl",
    );
    try {
      return { path, bytes: (await readFile(path)).length };
    } catch (error) {
      if (error.code !== "ENOENT") throw error;
    }
  }
  throw new Error(`no saved session ${sessionId} under ${stateRoot}`);
}

// `--resume` is the CLI's REPL, which reads its lines from a pipe as it does
// from a terminal. The CLI gets a provider of its own: it also asks the
// endpoint for a model list, which the application's fixture refuses.
async function cliTurn({
  cli,
  stateRoot,
  workspaceRoot,
  sessionId,
  prompt,
  answer,
}) {
  let received = null;
  const server = createServer((request, response) => {
    const chunks = [];
    request.on("data", (chunk) => chunks.push(chunk));
    request.on("end", () => {
      if (request.method !== "POST" || request.url !== "/v1/messages") {
        response.writeHead(404);
        response.end();
        return;
      }
      received = JSON.parse(Buffer.concat(chunks).toString("utf8"));
      response.writeHead(200, { "content-type": "text/event-stream" });
      response.end(anthropicText(answer));
    });
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  try {
    const child = spawn(
      cli,
      [
        "--state-dir",
        stateRoot,
        "--base-url",
        `http://127.0.0.1:${server.address().port}/v1/messages`,
        "--api-key",
        "saved-session-vertical-key",
        "--resume",
        sessionId,
      ],
      { cwd: workspaceRoot, stdio: ["pipe", "ignore", "pipe"] },
    );
    let stderr = "";
    child.stderr.setEncoding("utf8");
    child.stderr.on("data", (chunk) => (stderr += chunk));
    child.stdin.end(`${prompt}\n/exit\n`);
    const code = await new Promise((resolve, reject) => {
      const timer = setTimeout(() => child.kill("SIGKILL"), 60_000);
      child.on("error", reject);
      child.on("close", (status) => {
        clearTimeout(timer);
        resolve(status);
      });
    });
    assert.equal(code, 0, `the MetaCodes CLI exited with ${code}: ${stderr}`);
    assert.ok(received, `the MetaCodes CLI sent no request: ${stderr}`);
    return received;
  } finally {
    server.close();
  }
}

function anthropicText(text) {
  return [
    {
      type: "message_start",
      message: {
        id: "saved-session-cli",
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
      delta: { type: "text_delta", text },
    },
    { type: "content_block_stop", index: 0 },
    {
      type: "message_delta",
      delta: { stop_reason: "end_turn" },
      usage: { output_tokens: 1 },
    },
    { type: "message_stop" },
  ]
    .map((event) => `event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`)
    .join("");
}
