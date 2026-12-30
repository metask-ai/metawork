import { createServer } from "node:http";
import { appendFileSync, existsSync, writeFileSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { windowsPowerShell } from "../../scripts/test-support/windows-powershell.mjs";
import { protocolTextSse } from "./provider_protocol.mjs";

const [tracePath, mode, componentHost] = process.argv.slice(2);
const workspace = dirname(tracePath);
const skillResources = mode.startsWith("skill-resource-");
const trace = (value) =>
  appendFileSync(tracePath, JSON.stringify(value) + "\n");
let requests = 0;
let commands = 0;
let lastCommandRequest = 0;
let commandIssuedAt;
let backgroundIssuedAt;
let backgroundJobId;
let backgroundPrefix;
const backgroundWaitMs = mode === "auto-background-timeout" ? 1000 : 60000;
const shellCrash = (code) =>
  code === -1073741819 || code === 3221225477
    ? ", shell crashed (0xC0000005), not command result"
    : "";
const backgroundExitDetail = (value, prefix) =>
  `status=${value.status ?? "missing"}, exit_code=${value.exit_code ?? "missing"}, prefix_stdout_present=${prefix.stdout.length > 0}, prefix_stderr_present=${prefix.stderr.length > 0}${shellCrash(value.exit_code)}`;
const logWait = (phase, startedAt, status) =>
  console.error(
    `Office Bash timing mode=${mode} phase=${phase} elapsed_ms=${Math.round(performance.now() - startedAt)} status=${status}`,
  );
const send = (event) =>
  `event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`;
function start(text = "Checking the requested operation. ") {
  return [
    {
      type: "message_start",
      message: {
        id: "office-pipeline",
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
  ];
}
const managed = mode === "managed-interpreter" ?
  await (await import("./office_component_restart.mjs")).prepareRestart(componentHost, workspace) : null;
function command() {
  if (managed) return managed.command;
  if (mode === "bash-search") return "rg -n needle existing.txt";
  if (mode === "bash-write")
    return "echo updated > existing.txt; echo created > created.txt";
  if (mode === "bash-background") return "echo done > background.txt";
  if (mode === "auto-background-slow" || mode === "auto-background-timeout") {
    const timedOut = mode === "auto-background-timeout";
    if (process.platform === "win32")
      return windowsPowerShell(
        `[Threading.Thread]::Sleep(16000); ${timedOut
          ? "while (-not [IO.File]::Exists('stop-background')) { [Threading.Thread]::Sleep(100) }"
          : "[IO.File]::WriteAllText('operation.txt', 'controlled-office-tool'); [Console]::Write([IO.File]::ReadAllText('operation.txt'))"}`,
      );
    return `sleep 16; ${timedOut
      ? "while [ ! -f stop-background ]; do sleep 0.1; done"
      : "printf 'controlled-office-tool' > operation.txt; cat operation.txt"}`;
  }
  if (mode === "slow-stop")
    return process.platform === "win32"
      ? windowsPowerShell(`[Console]::Write('round-${lastCommandRequest}')`)
      : `printf 'round-${lastCommandRequest}'`;
  if (mode === "nonzero")
    return process.platform === "win32"
      ? windowsPowerShell("[IO.File]::WriteAllText('operation.txt', 'controlled-exit-7'); [Console]::Write([IO.File]::ReadAllText('operation.txt')); exit 7")
      : "printf 'controlled-exit-7' > operation.txt; cat operation.txt; exit 7";
  if (mode === "deny")
    return process.platform === "win32"
      ? windowsPowerShell("[IO.File]::WriteAllText('denied.txt', 'must-not-execute')")
      : "printf 'must-not-execute' > denied.txt";
  return process.platform === "win32"
    ? windowsPowerShell("[IO.File]::WriteAllText('operation.txt', 'controlled-office-tool'); [Console]::Write([IO.File]::ReadAllText('operation.txt'))")
    : "printf 'controlled-office-tool' > operation.txt; cat operation.txt";
}
function strings(value) {
  if (typeof value === "string") return [value];
  if (Array.isArray(value)) return value.flatMap(strings);
  if (value && typeof value === "object")
    return Object.values(value).flatMap(strings);
  return [];
}
function skillResponse(payload, results) {
  const marker = "QA028_DIRECTORY_REFERENCE_7429";
  if (
    results.some(
      (r) => !r.is_error && strings(r.content).join("\n").includes(marker),
    )
  ) {
    trace({ kind: "skill-resource-read", success: true });
    return protocolTextSse("anthropic", "QA_SKILL_OK_7429 " + marker);
  }
  const content = strings(payload.messages).join("\n");
  const directory = content.match(/Skill resource directory: ([^\r\n]+)/)?.[1];
  let name, input;
  if (!directory && mode === "skill-resource-tool" && requests === 1) {
    name = "Skill";
    input = { name: "qa-resource-context" };
  } else {
    if (
      !directory ||
      !directory.includes("activation-") ||
      directory.includes("${")
    )
      throw Error("Skill did not supply its materialized directory");
    if (requests > 3) throw Error("Skill resource read did not complete");
    name = "Read";
    input = { file_path: join(directory, "qa-reference.txt") };
    trace({ kind: "skill-resource-path", supplied_by_context: true });
  }
  return [
    ...start(),
    { type: "content_block_stop", index: 0 },
    {
      type: "content_block_start",
      index: 1,
      content_block: {
        type: "tool_use",
        id: "resource-" + requests,
        name,
        input: {},
      },
    },
    {
      type: "content_block_delta",
      index: 1,
      delta: { type: "input_json_delta", partial_json: JSON.stringify(input) },
    },
    { type: "content_block_stop", index: 1 },
    {
      type: "message_delta",
      delta: { stop_reason: "tool_use" },
      usage: { output_tokens: 1 },
    },
    { type: "message_stop" },
  ]
    .map(send)
    .join("");
}
const server = createServer(async (request, response) => {
  try {
    const chunks = [];
    let bytes = 0;
    for await (const chunk of request) {
      bytes += chunk.length;
      if (bytes > 2 * 1024 * 1024) throw Error("fixture request budget");
      chunks.push(chunk);
    }
    const payload = JSON.parse(Buffer.concat(chunks));
    if (request.method !== "POST" || request.url !== "/v1/messages")
      throw Error("fixture target");
    if (!Array.isArray(payload.tools)) {
      response.writeHead(200, { "content-type": "text/event-stream" });
      return response.end(protocolTextSse("anthropic", "Office pipeline task"));
    }
    requests++;
    const last = payload.messages.at(-1);
    const results = Array.isArray(last.content)
      ? last.content.filter((part) => part.type === "tool_result")
      : [];
    trace({ kind: "request", requests, results });
    if (mode === "boundary-auth") {
      // Longer in every field than MetaWork takes a model error.
      const long = "Boundary fixture authentication failure. ".repeat(36);
      response.writeHead(401, { "content-type": "application/json", "request-id": "r".repeat(200) });
      return response.end(JSON.stringify({ error: { type: "t".repeat(200), message: long } }));
    }
    if (mode === "fixture-error") throw Error("Controlled fixture assertion");
    if (skillResources) {
      const body = skillResponse(payload, results);
      response.writeHead(200, { "content-type": "text/event-stream" });
      return response.end(body);
    }
    if (mode === "retry" && requests === 1) {
      response.writeHead(503, { "content-type": "application/json" });
      return response.end(
        JSON.stringify({
          type: "error",
          error: { type: "overloaded_error", message: "Controlled retry" },
        }),
      );
    }
    if (mode === "cancel") {
      response.writeHead(200, { "content-type": "text/event-stream" });
      for (const event of start()) response.write(send(event));
      return; // Product cancellation must close this actual streaming request.
    }
    if (mode === "consumer-starvation") {
      response.writeHead(200, { "content-type": "text/event-stream" });
      const events = start();
      for (let index = 0; index < 256; index++)
        events.push({
          type: "content_block_delta",
          index: 0,
          delta: { type: "text_delta", text: "Synthetic stream chunk. " },
        });
      events.push(
        { type: "content_block_stop", index: 0 },
        {
          type: "message_delta",
          delta: { stop_reason: "end_turn" },
          usage: { output_tokens: 256 },
        },
        { type: "message_stop" },
      );
      response.end(events.map(send).join(""));
      writeFileSync(join(workspace, "starvation-ready"), "ready");
      return;
    }
    // Every attempt is interrupted after visible output, so the Run exhausts
    // the free per-request re-issue and the whole Host stream retry budget and
    // still has to close as a clean provider failure. Interrupting a fixed
    // count instead would stop failing whenever that budget grows.
    if (mode === "stream-interruption") {
      response.writeHead(200, { "content-type": "text/event-stream" });
      for (const event of start()) response.write(send(event));
      const timer = setTimeout(() => response.destroy(), 100);
      response.on("close", () => clearTimeout(timer));
      return;
    }
    let bash;
    let backgroundResult = false;
    let backgroundSegments;
    if (results.length && mode !== "deny" && mode !== "bash-background" && !managed) {
      const result = results.at(-1);
      const value = JSON.parse(result.content);
      if (backgroundJobId) {
        const exitDetail = backgroundExitDetail(value, backgroundPrefix);
        logWait("background", backgroundIssuedAt, value.status ?? "invalid");
        trace({
          kind: "bash-background-wait", status: value.status ?? "invalid",
          is_error: !!result.is_error, returned_on: value.returned_on ?? "missing",
          waited_ms: value.waited_ms ?? -1,
        });
        if (mode === "auto-background-timeout" && value.status !== "exited")
          writeFileSync(join(workspace, "stop-background"), "");
        if (result.is_error)
          throw Error(`BashOutput tool error: ${exitDetail}`);
        if (value.job_id !== backgroundJobId)
          throw Error(`BashOutput returned a different job_id: ${exitDetail}`);
        if (value.stdout_truncated !== false || value.stderr_truncated !== false)
          throw Error(`BashOutput returned truncated output: ${exitDetail}`);
        if (value.status === "running") {
          if (value.returned_on !== "deadline" || !Number.isInteger(value.waited_ms) ||
              value.waited_ms < backgroundWaitMs - 100)
            throw Error(`BashOutput returned before wait deadline: returned_on=${value.returned_on ?? "missing"}, waited_ms=${value.waited_ms ?? "missing"}, ${exitDetail}`);
          throw Error(`BashOutput did not exit within ${backgroundWaitMs} ms: ${exitDetail}`);
        }
        if (value.status !== "exited")
          throw Error(`BashOutput did not exit: ${exitDetail}`);
        if (typeof value.stdout !== "string" || typeof value.stderr !== "string")
          throw Error(`BashOutput exited without output channels: ${exitDetail}`);
        backgroundJobId = undefined;
        backgroundSegments = {
          prefixStdout: backgroundPrefix.stdout,
          prefixStderr: backgroundPrefix.stderr,
          suffixStdout: value.stdout,
          suffixStderr: value.stderr,
        };
        backgroundPrefix = undefined;
        bash = {
          ...value,
          stdout: backgroundSegments.prefixStdout + backgroundSegments.suffixStdout,
          stderr: backgroundSegments.prefixStderr + backgroundSegments.suffixStderr,
        };
        backgroundResult = true;
      } else {
        logWait("command", commandIssuedAt,
          value.auto_backgrounded === true ? "auto_backgrounded" : result.is_error ? "error" : "exited");
        if (value.auto_backgrounded === true) {
          if (result.is_error || typeof value.job_id !== "string" || !value.job_id)
            throw Error("Bash auto background result has no valid job_id");
          if (typeof value.partial_stdout !== "string" || typeof value.partial_stderr !== "string")
            throw Error("Bash auto background result has no valid output prefix");
          const truncatedMarker = /\n\.\.\. \[\d+ lines truncated\] \.\.\.\n$/;
          if (
            (value.partial_stdout_truncated !== undefined && value.partial_stdout_truncated !== false) ||
            (value.partial_stderr_truncated !== undefined && value.partial_stderr_truncated !== false) ||
            truncatedMarker.test(value.partial_stdout) || truncatedMarker.test(value.partial_stderr)
          )
            throw Error("Bash auto background result has truncated output prefix");
          backgroundJobId = value.job_id;
          backgroundPrefix = { stdout: value.partial_stdout, stderr: value.partial_stderr };
          trace({ kind: "bash-auto-backgrounded" });
          const events = [
            ...start(""),
            { type: "content_block_stop", index: 0 },
            {
              type: "content_block_start", index: 1,
              content_block: { type: "tool_use", id: "bash-output-" + requests, name: "BashOutput", input: {} },
            },
            {
              type: "content_block_delta", index: 1,
              delta: { type: "input_json_delta", partial_json: JSON.stringify({ job_id: backgroundJobId, wait_ms: backgroundWaitMs }) },
            },
            { type: "content_block_stop", index: 1 },
            { type: "message_delta", delta: { stop_reason: "tool_use" }, usage: { output_tokens: 1 } },
            { type: "message_stop" },
          ];
          response.writeHead(200, { "content-type": "text/event-stream" });
          backgroundIssuedAt = performance.now();
          return response.end(events.map(send).join(""));
        }
        bash = value;
      }
    }
    if (mode === "slow-stop") {
      if (requests > 1) {
        if (results.length !== 1 || results[0].is_error)
          throw Error("missing long-run tool result");
        if (bash.exit_code !== 0 || bash.stdout !== `round-${lastCommandRequest}`)
          throw Error(`long-run tool result mismatch${backgroundResult ? `: ${backgroundExitDetail(bash, { stdout: backgroundSegments.prefixStdout, stderr: backgroundSegments.prefixStderr })}` : ""}`);
      }
      const lastCommand = 500;
      if (commands === lastCommand) {
        response.writeHead(200, { "content-type": "text/event-stream" });
        return response.end(protocolTextSse("anthropic", "Long run completed."));
      }
      if (commands > lastCommand) throw Error("unexpected long-run replay");
    }
    if (results.length && mode !== "slow-stop") {
      const failed = ["nonzero", "deny"].includes(mode);
      const result = results.at(-1);
      if (mode === "deny") {
        logWait("command", commandIssuedAt, result.is_error ? "denied" : "unexpected");
        if (!result.is_error) throw Error("denied operation was not refused");
      } else if (mode === "bash-background" || managed) {
        logWait("command", commandIssuedAt, result.is_error ? "error" : "started");
        if (result.is_error || JSON.parse(result.content).status !== "started")
          throw Error("background Bash command did not start");
        if (managed) trace({ kind: "generation-restart", ...await managed.verify() });
      } else {
        // Bash invocation success and the child process exit are distinct.
        // A nonzero process exit remains a structured Bash result.
        const expectedExit = mode === "nonzero" ? 7 : 0;
        const exitDetail = backgroundResult
          ? backgroundExitDetail(bash, { stdout: backgroundSegments.prefixStdout, stderr: backgroundSegments.prefixStderr })
          : `exit_code=${bash.exit_code ?? "missing"}${shellCrash(bash.exit_code)}`;
        if (
          result.is_error ||
          (backgroundResult
            ? bash.status !== "exited"
            : bash.schema_version !== "metacodes.bash-result.v2") ||
          bash.exit_code !== expectedExit
        )
          throw Error(`unexpected process exit classification: expected ${expectedExit}, ${exitDetail}, is_error=${!!result.is_error}, status=${bash.status ?? "direct"}, stderr=${bash.stderr?.slice(0, 1024)}, content=${String(result.content).slice(0, 1024)}`);
        if (mode === "bash-search" && bash.stdout.trim() !== "1:needle")
          throw Error(`Bash search missed the workspace fixture${backgroundResult ? `: ${exitDetail}` : ""}`);
        if (["success", "nonzero", "retry", "multi-run", "auto-background-slow"].includes(mode)) {
          const expectedOutput = mode === "nonzero"
            ? "controlled-exit-7"
            : "controlled-office-tool";
          const outputFile = join(workspace, "operation.txt");
          const fileOutput = existsSync(outputFile) ? readFileSync(outputFile, "utf8") : null;
          const mismatches = [
            ...(bash.stdout === expectedOutput ? [] : ["stdout"]),
            ...(bash.stderr === "" ? [] : ["stderr"]),
            ...(fileOutput === expectedOutput ? [] : ["file"]),
          ];
          if (mismatches.length)
            throw Error(`unexpected controlled process output: mismatch=${mismatches.join(",")}, expected_len=${expectedOutput.length}, stdout_len=${typeof bash.stdout === "string" ? bash.stdout.length : "missing"}, stderr_len=${typeof bash.stderr === "string" ? bash.stderr.length : "missing"}, file_len=${fileOutput?.length ?? "missing"}${backgroundSegments ? `, ${backgroundExitDetail(bash, { stdout: backgroundSegments.prefixStdout, stderr: backgroundSegments.prefixStderr })}, prefix_stdout_len=${backgroundSegments.prefixStdout.length}, suffix_stdout_len=${typeof backgroundSegments.suffixStdout === "string" ? backgroundSegments.suffixStdout.length : "missing"}, prefix_stderr_len=${backgroundSegments.prefixStderr.length}, suffix_stderr_len=${typeof backgroundSegments.suffixStderr === "string" ? backgroundSegments.suffixStderr.length : "missing"}` : ""}, stderr=${String(bash.stderr ?? "").slice(0, 1024)}`);
        }
      }
      if (mode === "deny" && existsSync(join(workspace, "denied.txt")))
        throw Error("denied operation executed");
      response.writeHead(200, { "content-type": "text/event-stream" });
      return response.end(
        protocolTextSse(
          "anthropic",
          failed
            ? "The controlled tool failed as expected."
            : "The controlled tool completed.",
        ),
      );
    }
    commands++;
    lastCommandRequest = requests;
    const events = [
      ...start(),
      { type: "content_block_stop", index: 0 },
      {
        type: "content_block_start",
        index: 1,
        content_block: {
          type: "tool_use",
          id: "bash-" + requests,
          name: "Bash",
          input: {},
        },
      },
      {
        type: "content_block_delta",
        index: 1,
        delta: {
          type: "input_json_delta",
          partial_json: JSON.stringify({
            command: command(),
            // A managed background launch keeps its own bound. Otherwise no
            // timeout: the case is how a command's exit is classified, not a
            // clock, and the Bash tool's own default bounds a hang. A 10 s
            // bound here ended a slow PowerShell start on a loaded runner as
            // a Bash timeout, with nothing wrong in what the case checks.
            ...(managed && { timeout: 90000 }),
            ...((mode === "bash-background" || managed) && { run_in_background: true }),
          }),
        },
      },
      { type: "content_block_stop", index: 1 },
      {
        type: "message_delta",
        delta: { stop_reason: "tool_use" },
        usage: { output_tokens: 1 },
      },
      { type: "message_stop" },
    ];
    response.writeHead(200, { "content-type": "text/event-stream" });
    commandIssuedAt = performance.now();
    response.end(events.map(send).join(""));
  } catch (error) {
    trace({ kind: "fixture_error", type: error.name, reason: error.message });
    // A broken fixture must fail the test, rather than trigger Provider retries.
    if (!response.headersSent) {
      response.writeHead(400, { "content-type": "application/json" });
      response.end(JSON.stringify({
        type: "error",
        error: { type: "invalid_request_error", message: "Office fixture assertion failed" },
      }));
    } else response.end();
  }
});
// A test panic must not leave an orphan holding the Zig runner's stderr pipe.
process.stdin.resume();
process.stdin.on("end", () => {
  server.closeAllConnections();
  server.close(() => process.exit(0));
});
server.listen(0, "127.0.0.1", () =>
  process.stdout.write(
    JSON.stringify({
      endpoint: `http://127.0.0.1:${server.address().port}/v1/messages`,
    }) + "\n",
  ),
);
