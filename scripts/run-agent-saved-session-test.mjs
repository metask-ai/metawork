// Saved session acceptance against the installed AgentCore package.
//
// One Agent process creates a saved session and runs a turn; a second process
// opens it by id and runs another, as the application does after a restart.
// The provider is a loopback server, so each request shows what the model was
// given. With METACODES_BIN naming a MetaCodes CLI, the CLI continues the
// session in between and saves one of its own for the Agent to open.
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
async function agent(mode, prompt, answer, savedId) {
  step += 1;
  const resultPath = path.join(scratch, `result-${step}.txt`);
  if (answer !== null) answers.push(answer);
  const childEnv = {
    ...process.env,
    RG_BIN: path.join(bundle.root, bundle.manifest.runtime_assets[0].path),
  };
  delete childEnv.METACODES_HOME;
  await runChild(
    "zig",
    [
      "build",
      "test-agent-saved-session",
      `-Dtarget=${bundle.target}`,
      "--",
      mode,
      stateRoot,
      endpoint,
      workspace,
      prompt,
      resultPath,
      ...(savedId ? [savedId] : []),
    ],
    {
      cwd: repositoryRoot,
      label: `Agent saved session ${mode}`,
      env: childEnv,
    },
  );
  if (requestError) throw requestError;
  const [id, saved] = (await readFile(resultPath, "utf8")).trim().split(" ");
  assert.match(id, /^[0-9a-f]{24}$/);
  return { id, saved: Number(saved) };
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

  if (cli) {
    // The CLI continues the Agent's session and sees both turns.
    await metacodes("and the colour", "green", created.id);
    expectTurns(requests.at(-1), [
      "remember kiwi",
      "noted kiwi",
      "which fruit was it",
      "it was kiwi",
      "and the colour",
    ]);
    // The Agent opens it again and sees the CLI's turn.
    const afterCli = await agent(
      "open",
      "say it once more",
      "green kiwi",
      created.id,
    );
    assert.equal(afterCli.saved, 8);
    expectTurns(requests.at(-1), [
      "and the colour",
      "green",
      "say it once more",
    ]);

    // A session the CLI started is one the Agent opens and continues.
    await metacodes("remember plum", "noted plum");
    const started = (await savedSessionIds()).filter((id) => id !== created.id);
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

    await agent("delete", "-", null, created.id);
    assert.deepEqual(await savedSessionIds(), [started[0]]);
  } else {
    console.log(
      "METACODES_BIN is not set: the MetaCodes CLI half of the acceptance was not run",
    );
    await agent("delete", "-", null, created.id);
    assert.deepEqual(await savedSessionIds(), []);
  }
  assert.equal(answers.length, 0);
  console.log(
    `saved session ${created.id}: ${requests.length} provider requests carried the earlier turns`,
  );
} finally {
  server.close();
  await rm(scratch, { recursive: true, force: true });
}
