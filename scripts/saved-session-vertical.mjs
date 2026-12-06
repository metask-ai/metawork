import { fixtureModelSelection } from "./test-support/fixture-model-selection.mjs";
import { readFixtureCheckpoint } from "./test-support/checkpoint-history.mjs";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { readdir, readFile, stat, writeFile } from "node:fs/promises";
import { join } from "node:path";

// What Claude Code and Codex each write for one exchange, in the shape
// AgentCore's importer reads. The text they inject themselves is there to be
// dropped.
const importedSessions = {
  "claude-code": {
    file: "claude-code-session.jsonl",
    records: [
      { type: "queue-operation", operation: "enqueue" },
      {
        type: "user",
        message: {
          role: "user",
          content:
            "<system-reminder>injected</system-reminder>\nwhich files mention plum",
        },
      },
      {
        type: "assistant",
        message: {
          role: "assistant",
          content: [{ type: "text", text: "only notes.md mentions plum" }],
        },
      },
    ],
    turns: ["which files mention plum", "only notes.md mentions plum"],
    injected: "injected",
    prompt: "and which mention fig",
    answer: "none mention fig",
  },
  codex: {
    file: "rollout-codex-session.jsonl",
    records: [
      { timestamp: "t", type: "session_meta", payload: { id: "x", cwd: "/p" } },
      {
        type: "response_item",
        payload: {
          type: "message",
          role: "developer",
          content: [{ type: "input_text", text: "You are Codex" }],
        },
      },
      {
        type: "response_item",
        payload: {
          type: "message",
          role: "user",
          content: [{ type: "input_text", text: "rename fig to date" }],
        },
      },
      {
        type: "response_item",
        payload: {
          type: "message",
          role: "assistant",
          content: [{ type: "output_text", text: "renamed fig to date" }],
        },
      },
    ],
    turns: ["rename fig to date", "renamed fig to date"],
    injected: "You are Codex",
    prompt: "what was renamed",
    answer: "fig became date",
  },
};

/** Writes the two session files to import, outside the Workspace. */
export async function writeImportedSessionFiles(directory) {
  const paths = {};
  for (const [source, session] of Object.entries(importedSessions)) {
    const path = join(directory, session.file);
    await writeFile(
      path,
      session.records.map((record) => JSON.stringify(record)).join("\n") + "\n",
    );
    paths[source === "claude-code" ? "claudeCode" : source] = path;
  }
  return paths;
}

// Real Application/Bridge/Product/canonical Core; only model replies are
// fixtures. A new Task keeps its Conversation as an AgentCore saved session:
// the model is given the earlier turns again after a cold restart, and the
// MetaCodes CLI named by `cli` continues the same session. A Claude Code and
// a Codex session are imported, and a session the CLI started is opened; each
// becomes a Task that shows the session's messages and continues it.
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
    // Which Task each part of the scope left behind, for a reader of the UI.
    tasks: {},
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
  evidence.tasks.created = taskId;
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
  function turn(operationId, text, answer, runCount) {
    return turnOf(taskId, named, operationId, text, answer, runCount);
  }
  async function turnOf(id, sessionId, operationId, text, answer, runCount) {
    const before = provider.requests.length;
    provider.enqueue(textSse(operationId, answer));
    assert.equal(
      (
        await invoke("metawork.tasks.sendInput", {
          taskId: id,
          operationId,
          input: { kind: "text", text },
        })
      ).outcome,
      "accepted",
    );
    await poll(
      async () => {
        const task = await read(id);
        return (
          task?.activeOperation === null &&
          task.runs.length === runCount &&
          task.runs.at(-1)?.terminal?.outcome === "completed"
        );
      },
      30_000,
      `saved session Run ${runCount} of Task ${id} completed`,
    );
    // The Run counts as restorable once the saved session is confirmed to
    // hold it: a record with no blob, naming the same session.
    const record = await poll(
      async () => {
        const task = await readFixtureCheckpoint(historyPath, id);
        return task?.checkpointAnchor === "available" &&
          task.checkpoint?.session.last_run_id ===
            (await read(id)).runs.at(-1).id
          ? task
          : null;
      },
      20_000,
      `saved session record for Run ${runCount} of Task ${id}`,
    );
    assert.equal(record.checkpoint.blob, null);
    assert.equal(record.checkpoint.session.logical_session_id, sessionId);
    assert.equal(record.savedSessionId, sessionId);
    return provider.requests.slice(before).at(-1);
  }

  // The window's own connection; every launch starts it at one.
  let nextRequest = 1;
  async function savedSessionCommand(command, payload) {
    const key = { generation: "1", requestId: String(nextRequest++) };
    const answer = await invoke(command, { ...key, ...payload });
    assert.equal(answer.generation, key.generation, JSON.stringify(answer));
    assert.equal(answer.requestId, key.requestId, JSON.stringify(answer));
    assert.equal(answer.state, "ready", JSON.stringify(answer));
    return answer.result;
  }
  const workspace = { workspaceId, expectedWorkspaceEpoch: workspaceEpoch };
  /** Everything a reader of the Task is shown of its saved session. */
  async function transcriptOf(id) {
    const texts = [];
    for (const segment of (await read(id)).transcriptSegments) {
      const page = await savedSessionCommand("metawork.tasks.transcript", {
        taskId: id,
        fromIndex: segment.fromIndex,
        toIndex: segment.toIndex,
        before: null,
        limit: 24,
      });
      for (const message of page.messages)
        for (const block of message.blocks)
          texts.push(`${message.role}:${block.text}`);
    }
    return texts;
  }
  /** The Task that continues `session`, which the Host is to create. */
  async function taskOnSession(session) {
    const request = {
      savedSession: { sessionId: session.sessionId, title: session.title },
      projectId: null,
      workspace: { kind: "manual", ...workspace },
      modelSelection: fixtureModelSelection(await snapshot()),
      expectedSkillCatalogRevision: null,
      expectedSkillSelectionRevision: null,
      approvalMode: "manual",
    };
    const opened = await invoke("metawork.tasks.create", request);
    assert.equal(opened.accepted, true, JSON.stringify(opened));
    assert.equal(opened.existing, undefined);
    // One Conversation, one Task: asked again, the Host names the same one.
    const again = await invoke("metawork.tasks.create", request);
    assert.equal(again.taskId, opened.taskId);
    assert.equal(again.existing, true);
    assert.equal(
      (await readFixtureCheckpoint(historyPath, opened.taskId)).savedSessionId,
      session.sessionId,
    );
    // Named after the session, so no title is asked of the model.
    await invoke("metawork.tasks.rename", {
      taskId: opened.taskId,
      title: `Continued ${session.sessionId.slice(-6)}`,
    });
    return opened.taskId;
  }
  /**
   * A Task opened on a session shows what the session holds, continues it
   * with that history in front of the model, and then shows only what its
   * own Run did not produce.
   */
  async function continueSession(session, expected, prompt, answer) {
    const id = await taskOnSession(session);
    assert.deepEqual((await read(id)).transcriptSegments, [
      { beforeRunId: null, fromIndex: "0", toIndex: null },
    ]);
    const shown = await transcriptOf(id);
    assert.deepEqual(
      shown,
      expected.flatMap((text, index) => [
        `${index % 2 === 0 ? "user" : "assistant"}:${text}`,
      ]),
    );
    const request = await turnOf(
      id,
      session.sessionId,
      `continued-${session.sessionId.slice(-6)}`,
      prompt,
      answer,
      1,
    );
    expectTurns(request, [...expected, prompt]);
    const run = (await read(id)).runs[0];
    const held = String(expected.length);
    assert.deepEqual(
      await poll(
        async () => {
          const segments = (await read(id)).transcriptSegments;
          return segments.length === 2 ? segments : null;
        },
        20_000,
        "transcript segments around the Task's first Run",
      ),
      [
        { beforeRunId: run.id, fromIndex: "0", toIndex: held },
        {
          beforeRunId: null,
          fromIndex: String(expected.length + 2),
          toIndex: null,
        },
      ],
    );
    // The Run's own turn is the Run's to show, not the session's.
    assert.deepEqual(await transcriptOf(id), shown);
    return { id, request };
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

  let cliStartedSession = null;
  return {
    evidence,
    /**
     * The window's file dialog answers with the session file of `source`;
     * the Host imports it into the Workspace and the Task continues it.
     */
    async importSession(source) {
      const fixture = importedSessions[source];
      const imported = await savedSessionCommand(
        "metawork.tasks.importSession",
        { ...workspace, source },
      );
      assert.match(imported.session.sessionId, /^[0-9a-f]{24}$/);
      assert.equal(imported.session.taskId, null);
      assert.equal(Number(imported.session.messageCount), fixture.turns.length);
      // No path came back with it.
      assert.equal(JSON.stringify(imported).includes(fixture.file), false);
      const listed = await savedSessionCommand("metawork.tasks.savedSessions", {
        ...workspace,
      });
      // The directory lists it beside the first Task's own session.
      assert.equal(
        listed.sessions.find((entry) => entry.sessionId === named)?.taskId,
        taskId,
      );
      assert.equal(
        listed.sessions.find(
          (entry) => entry.sessionId === imported.session.sessionId,
        )?.taskId,
        null,
      );
      const { id, request } = await continueSession(
        imported.session,
        fixture.turns,
        fixture.prompt,
        fixture.answer,
      );
      assert.equal(conversation(request).includes(fixture.injected), false);
      assert.equal(
        (
          await savedSessionCommand("metawork.tasks.savedSessions", {
            ...workspace,
          })
        ).sessions.find(
          (entry) => entry.sessionId === imported.session.sessionId,
        ).taskId,
        id,
      );
      evidence.tasks[source] = id;
      evidence.cases.push(
        `a ${source} session file was imported, shown from the saved session and continued with its turns in the request`,
      );
    },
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
      // And a conversation the CLI starts on its own in the same directory.
      const before = new Set(await savedSessionIds(stateRoot));
      await cliTurn({
        cli,
        stateRoot,
        workspaceRoot,
        sessionId: null,
        prompt: "remember plum",
        answer: "noted plum",
      });
      const started = (await savedSessionIds(stateRoot)).filter(
        (id) => !before.has(id),
      );
      assert.equal(started.length, 1);
      cliStartedSession = started[0];
    },
    /** The session the CLI started is listed, opened and continued. */
    async openCliSession() {
      if (!cliStartedSession) {
        evidence.cases.push("METACODES_BIN not set: no CLI session to open");
        return;
      }
      const listed = await savedSessionCommand("metawork.tasks.savedSessions", {
        ...workspace,
      });
      const entry = listed.sessions.find(
        (session) => session.sessionId === cliStartedSession,
      );
      assert.ok(entry, JSON.stringify(listed));
      assert.equal(entry.taskId, null);
      assert.equal(entry.messageCount, "2");
      evidence.tasks.cli = (
        await continueSession(
          entry,
          ["remember plum", "noted plum"],
          "which fruit did the CLI hear",
          "plum",
        )
      ).id;
      evidence.cases.push(
        "a session the MetaCodes CLI started was listed, opened as a Task and continued",
      );
    },
    async verifyRestart() {
      // History is Product's own and is there before anything is restored.
      const restored = await read(taskId);
      assert.equal(restored.runs.length, 2);
      // What the CLI added is not Product's: it is read from the saved
      // session, after the last Run, without restoring anything.
      assert.deepEqual(restored.transcriptSegments, [
        { beforeRunId: null, fromIndex: "4", toIndex: null },
      ]);
      assert.deepEqual(
        await transcriptOf(taskId),
        evidence.cli ? ["user:and the colour", "assistant:green"] : [],
      );
      if (evidence.cli)
        evidence.cases.push(
          "opening the Task after the CLI's turn shows that turn below the Task's own Runs",
        );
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
    },
  };
}

async function savedSessionIds(stateRoot) {
  const ids = [];
  for (const project of await readdir(join(stateRoot, "projects")))
    for (const name of await readdir(join(stateRoot, "projects", project)))
      if (/^[0-9a-f]{24}$/.test(name)) ids.push(name);
  return ids;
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
// from a terminal; without a session to resume, print mode starts one. The
// CLI gets a provider of its own: it also asks the endpoint for a model list,
// which the application's fixture refuses.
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
        ...(sessionId ? ["--resume", sessionId] : ["-p", prompt]),
      ],
      { cwd: workspaceRoot, stdio: ["pipe", "ignore", "pipe"] },
    );
    let stderr = "";
    child.stderr.setEncoding("utf8");
    child.stderr.on("data", (chunk) => (stderr += chunk));
    child.stdin.end(sessionId ? `${prompt}\n/exit\n` : "");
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
