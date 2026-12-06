// Saved session acceptance against the installed AgentCore package.
//
// One Agent process creates a saved session and runs a turn; a second process
// opens it by id and runs another, as the application does after a restart.
// A third exports that session the way a feedback report carries it and
// continues the copy AgentCore saves from the export.
// The provider is a loopback server, so each request shows what the model was
// given. A Claude Code session file and a Codex one are imported, listed, read
// back and continued. With METACODES_BIN naming a MetaCodes CLI, the CLI
// continues the session in between and saves one of its own for the Agent to
// open.
import { createServer } from "node:http";
import { spawn } from "node:child_process";
import assert from "node:assert/strict";
import {
  mkdir,
  mkdtemp,
  readdir,
  readFile,
  realpath,
  rm,
  writeFile,
} from "node:fs/promises";
import { tmpdir } from "node:os";
import { fileURLToPath } from "node:url";
import path from "node:path";
import process from "node:process";
import { resolveAgentCorePackage } from "./agentcore-package.mjs";
import { runChild } from "./run-child-process.mjs";
import { protocolTextSse } from "../tests/fixtures/provider_protocol.mjs";

const repositoryRoot = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  "..",
);
const bundle = await resolveAgentCorePackage(repositoryRoot);
const cli = process.env.METACODES_BIN;

const scratch = await realpath(
  await mkdtemp(path.join(tmpdir(), "metawork-saved-session-")),
);
const stateRoot = path.join(scratch, "state");
const workspace = path.join(scratch, "workspace");
await mkdir(stateRoot);
await mkdir(workspace);

const requests = [];
const answers = [];
let requestError = null;
const server = createServer(async (request, response) => {
  try {
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    // The CLI also asks the endpoint for its model list; it has none.
    if (request.method !== "POST") {
      response.writeHead(404);
      response.end();
      return;
    }
    // The Agent speaks Chat Completions here and the CLI Messages; a saved
    // session belongs to neither.
    const protocol = {
      "/v1/chat/completions": "chat",
      "/v1/messages": "anthropic",
    }[request.url];
    assert.ok(protocol, `unexpected provider path ${request.url}`);
    requests.push(JSON.parse(Buffer.concat(chunks).toString("utf8")));
    const answer = answers.shift();
    assert.ok(answer, "the provider received a request no step expected");
    response.writeHead(200, { "content-type": "text/event-stream" });
    response.end(protocolTextSse(protocol, answer));
  } catch (error) {
    requestError = error;
    console.error(error);
    response.writeHead(400);
    response.end();
  }
});
await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
const origin = `http://127.0.0.1:${server.address().port}`;
const endpoint = `${origin}/v1/chat/completions`;

function conversation(request) {
  return request.messages
    .filter((message) => message.role !== "system")
    .map((message) => `${message.role}:${JSON.stringify(message.content)}`)
    .join("\n");
}

function expectTurns(request, turns) {
  const seen = conversation(request);
  let from = 0;
  for (const turn of turns) {
    const at = seen.indexOf(turn, from);
    assert.ok(at >= 0, `the model was not given "${turn}" in order:\n${seen}`);
    from = at + turn.length;
  }
}

let step = 0;
/**
 * `subject` is the saved session `open` names, or the source `import` reads
 * from the file at `importPath`.
 */
async function agent(mode, prompt, answer, subject, importPath) {
  step += 1;
  const resultPath = path.join(scratch, `result-${step}.txt`);
  answers.push(answer);
  await runChild(
    "zig",
    [
      "build",
      "test-agent-saved-session",
      `-Dtarget=${bundle.target}`,
      "--",
      mode,
      endpoint,
      stateRoot,
      workspace,
      prompt,
      resultPath,
      ...(subject ? [subject] : []),
      ...(importPath ? [importPath] : []),
    ],
    {
      cwd: repositoryRoot,
      label: `Agent saved session ${mode}`,
      env: {
        ...process.env,
        RG_BIN: path.join(bundle.root, bundle.manifest.runtime_assets[0].path),
      },
    },
  );
  if (requestError) throw requestError;
  const [head, ...transcript] = (await readFile(resultPath, "utf8"))
    .trim()
    .split("\n");
  const [id, saved, maskedLines] = head.split(" ");
  assert.match(id, /^[0-9a-f]{24}$/);
  return {
    id,
    saved: Number(saved),
    maskedLines: Number(maskedLines),
    transcript,
    exportDir: `${resultPath}.export`,
  };
}

// What each agent writes for one exchange with a tool call in it, in the
// shape AgentCore's importer reads. Text the agent itself injects at the
// start of a turn is there to be dropped.
const claudeCodeSession = [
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
      id: "m1",
      role: "assistant",
      content: [{ type: "thinking", thinking: "look", signature: "s" }],
    },
  },
  {
    type: "assistant",
    message: {
      id: "m1",
      role: "assistant",
      content: [
        {
          type: "tool_use",
          id: "toolu_1",
          name: "Grep",
          input: { pattern: "plum" },
        },
      ],
    },
  },
  {
    type: "user",
    message: {
      role: "user",
      content: [
        {
          type: "tool_result",
          tool_use_id: "toolu_1",
          content: [{ type: "text", text: "notes.md" }],
          is_error: false,
        },
      ],
    },
  },
  {
    type: "assistant",
    message: {
      role: "assistant",
      content: [{ type: "text", text: "only notes.md mentions plum" }],
    },
  },
];
const codexSession = [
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
    payload: { type: "reasoning", summary: [], encrypted_content: "gAAA" },
  },
  {
    type: "response_item",
    payload: {
      type: "message",
      role: "assistant",
      content: [{ type: "output_text", text: "renamed fig to date" }],
    },
  },
];
async function sessionFile(name, records) {
  const file = path.join(scratch, name);
  await writeFile(
    file,
    records.map((record) => JSON.stringify(record)).join("\n") + "\n",
  );
  return file;
}

// Print mode starts a session; `--resume` is the REPL, which reads its lines
// from a pipe as it does from a terminal.
async function metacodes(prompt, answer, resumeId) {
  answers.push(answer);
  const child = spawn(
    cli,
    [
      "--state-dir",
      stateRoot,
      "--base-url",
      `${origin}/v1/messages`,
      "--api-key",
      "saved-session-test-key",
      ...(resumeId ? ["--resume", resumeId] : ["-p", prompt]),
    ],
    { cwd: workspace, stdio: ["pipe", "ignore", "inherit"] },
  );
  child.stdin.end(resumeId ? `${prompt}\n/exit\n` : "");
  const code = await new Promise((resolve, reject) => {
    const timer = setTimeout(() => child.kill("SIGKILL"), 60_000);
    child.on("error", reject);
    child.on("close", (status) => {
      clearTimeout(timer);
      resolve(status);
    });
  });
  assert.equal(code, 0, `the MetaCodes CLI exited with ${code}`);
  if (requestError) throw requestError;
}

async function savedSessionIds() {
  const ids = [];
  for (const project of await readdir(path.join(stateRoot, "projects")))
    for (const name of await readdir(path.join(stateRoot, "projects", project)))
      if (/^[0-9a-f]{24}$/.test(name)) ids.push(name);
  return ids;
}

try {
  // A Task's first two turns, in one Agent process each side of a restart.
  const created = await agent("create", "remember kiwi", "noted kiwi");
  assert.equal(created.saved, 2);
  const reopened = await agent(
    "open",
    "which fruit was it",
    "it was kiwi",
    created.id,
  );
  assert.equal(reopened.id, created.id);
  assert.equal(reopened.saved, 4);
  expectTurns(requests[1], [
    "remember kiwi",
    "noted kiwi",
    "which fruit was it",
  ]);

  // A Claude Code session becomes a saved session of the directory: listed,
  // read back without what Claude Code injected or thought, and continued
  // with its history in front of the model.
  const fromClaude = await agent(
    "import",
    "and which mention fig",
    "none mention fig",
    "claude-code",
    await sessionFile("claude-code.jsonl", claudeCodeSession),
  );
  assert.deepEqual(fromClaude.transcript, [
    "0 user text which files mention plum",
    '1 assistant tool_use Grep{"pattern":"plum"}',
    "2 user tool_result notes.md",
    "3 assistant text only notes.md mentions plum",
  ]);
  assert.equal(fromClaude.saved, 6);
  expectTurns(requests.at(-1), [
    "which files mention plum",
    "notes.md",
    "only notes.md mentions plum",
    "and which mention fig",
  ]);
  assert.equal(conversation(requests.at(-1)).includes("injected"), false);

  // A Codex session likewise, in the same directory beside it.
  const fromCodex = await agent(
    "import",
    "what was renamed",
    "fig became date",
    "codex",
    await sessionFile("rollout-codex.jsonl", codexSession),
  );
  assert.notEqual(fromCodex.id, fromClaude.id);
  assert.deepEqual(fromCodex.transcript, [
    "0 user text rename fig to date",
    "1 assistant text renamed fig to date",
  ]);
  assert.equal(fromCodex.saved, 4);
  expectTurns(requests.at(-1), [
    "rename fig to date",
    "renamed fig to date",
    "what was renamed",
  ]);
  assert.equal(conversation(requests.at(-1)).includes("You are Codex"), false);
  const imported = [fromClaude.id, fromCodex.id];

  // The session as a feedback report carries it: masked files, which
  // AgentCore saves again as a session of its own.
  const secret = "sk-abcdefgh12345678";
  const withSecret = await agent(
    "open",
    `the key was ${secret}`,
    "noted the key",
    created.id,
  );
  assert.equal(withSecret.saved, 6);
  const report = await agent(
    "report",
    "what did the report hold",
    "kiwi and a masked key",
    created.id,
  );
  assert.notEqual(report.id, created.id);
  assert.equal(report.saved, 8);
  assert.equal(report.maskedLines, 1);
  const exported = await readFile(
    path.join(report.exportDir, "transcript.jsonl"),
    "utf8",
  );
  assert.ok(exported.includes("remember kiwi"));
  assert.ok(!exported.includes(secret), "the export still holds the key");
  assert.deepEqual((await readdir(report.exportDir)).sort(), [
    "meta.json",
    "transcript.jsonl",
  ]);
  expectTurns(requests.at(-1), [
    "remember kiwi",
    "noted kiwi",
    "which fruit was it",
    "it was kiwi",
    "noted the key",
    "what did the report hold",
  ]);
  assert.ok(
    !conversation(requests.at(-1)).includes(secret),
    "the reported session gave the model the key",
  );

  if (cli) {
    // The CLI continues the Agent's session and sees both turns.
    await metacodes("and the colour", "green", created.id);
    expectTurns(requests.at(-1), [
      "remember kiwi",
      "noted kiwi",
      "which fruit was it",
      "it was kiwi",
      "noted the key",
      "and the colour",
    ]);
    // The Agent opens it again and sees the CLI's turn.
    const afterCli = await agent(
      "open",
      "say it once more",
      "green kiwi",
      created.id,
    );
    assert.equal(afterCli.saved, 10);
    expectTurns(requests.at(-1), [
      "and the colour",
      "green",
      "say it once more",
    ]);

    // A session the CLI started is one the Agent opens and continues.
    await metacodes("remember plum", "noted plum");
    const started = (await savedSessionIds()).filter(
      (id) =>
        id !== created.id && id !== report.id && !imported.includes(id),
    );
    assert.equal(started.length, 1);
    const continued = await agent(
      "open",
      "which fruit did the CLI hear",
      "plum",
      started[0],
    );
    assert.equal(continued.saved, 4);
    expectTurns(requests.at(-1), [
      "remember plum",
      "noted plum",
      "which fruit did the CLI hear",
    ]);
  } else {
    console.log(
      "METACODES_BIN is not set: the MetaCodes CLI half of the acceptance was not run",
    );
  }
  assert.equal(answers.length, 0);
  console.log(
    `saved session ${created.id}: ${requests.length} provider requests carried the earlier turns`,
  );
} finally {
  server.close();
  await rm(scratch, { recursive: true, force: true });
}
