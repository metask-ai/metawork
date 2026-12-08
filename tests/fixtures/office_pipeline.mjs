import { createServer } from "node:http";
import { appendFileSync, existsSync, writeFileSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { windowsPowerShell } from "../../scripts/test-support/windows-powershell.mjs";
import { protocolTextSse, protocolToolSse } from "./provider_protocol.mjs";

const [tracePath, mode, componentHost] = process.argv.slice(2);
const workspace = dirname(tracePath);
const skillResources = mode.startsWith("skill-resource-");
const trace = (value) =>
  appendFileSync(tracePath, JSON.stringify(value) + "\n");
let requests = 0;
const send = (event) =>
  `event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`;
function start() {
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
      delta: { type: "text_delta", text: "Checking the requested operation. " },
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
  if (mode === "slow-stop")
    return process.platform === "win32"
      ? windowsPowerShell(`[Console]::Write('round-${requests}')`)
      : `printf 'round-${requests}'`;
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
const officeReferences = {
  "skill-resource-docx": ["references/docx.md", "# Word paragraphs and tables"],
  "skill-resource-pptx": ["references/pptx.md", "# PowerPoint layouts and shapes"],
  "skill-resource-xlsx": ["references/xlsx.md", "# Excel formulas and cell types"],
};
let referenceReadId;
function skillResponse(payload, results) {
  const office = officeReferences[mode];
  const [reference, marker] = office ?? ["qa-reference.txt", "QA028_DIRECTORY_REFERENCE_7429"];
  const returnedReference = results.find((r) => r.tool_use_id === referenceReadId && !r.is_error);
  if (returnedReference && strings(returnedReference.content).join("\n").includes(marker)) {
    trace({ kind: "skill-resource-read", success: true, reference });
    return protocolTextSse("anthropic", office ? marker : "QA_SKILL_OK_7429 " + marker);
  }
  const content = strings(payload.messages).join("\n");
  const directory = content.match(/Skill resource directory: ([^\r\n]+)/)?.[1];
  let name, input;
  if (!directory && mode !== "skill-resource-typed" && requests === 1) {
    name = "Skill";
    input = { name: office ? "office" : "qa-resource-context" };
  } else {
    if (!directory || directory.includes("${") || !content.includes(reference))
      throw Error("Missing Skill resource directory or reference in context");
    if (!office && !directory.includes("activation-"))
      throw Error("Managed Skill did not supply its materialized directory");
    if (office && Object.values(officeReferences).some(([, heading]) => content.includes(heading)))
      throw Error("Format reference was inlined before Read");
    if (referenceReadId || requests > 3) throw Error("Skill resource read did not complete");
    referenceReadId = "resource-" + requests;
    name = "Read";
    input = { file_path: join(directory, reference) };
    trace({ kind: "skill-resource-path", supplied_by_context: true, reference });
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
    if (mode === "office-dependencies") {
      if (!payload.tools.some((tool) => tool.name === "LoadOfficeDependencies"))
        throw Error("Missing Office dependency tool");
      let body;
      if (results.length === 0) {
        body = protocolToolSse("anthropic", "dependencies-" + requests, "LoadOfficeDependencies", {});
      } else {
        const value = JSON.parse(results.at(-1).content);
        if (value.status === "ready" && !value.python) throw Error("Missing managed interpreter");
        if (value.status !== "ready" && (value.status !== "awaiting_confirmation" || !value.requestId || value.python))
          throw Error("Unexpected Office request");
        body = protocolTextSse("anthropic", value.status);
      }
      response.writeHead(200, { "content-type": "text/event-stream" });
      return response.end(body);
    }
    if (mode === "boundary-auth") {
      response.writeHead(401, { "content-type": "application/json" });
      return response.end(JSON.stringify({ error: { type: "authentication_error", message: "Boundary fixture authentication failure" } }));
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
    if (mode === "slow-stop") {
      if (requests > 1) {
        if (results.length !== 1 || results[0].is_error)
          throw Error("missing long-run tool result");
        const result = JSON.parse(results[0].content);
        if (result.exit_code !== 0 || result.stdout !== `round-${requests - 1}`)
          throw Error("long-run tool result mismatch");
      }
      const lastRequest = 501;
      if (requests === lastRequest) {
        response.writeHead(200, { "content-type": "text/event-stream" });
        return response.end(protocolTextSse("anthropic", "Long run completed."));
      }
      if (requests > lastRequest) throw Error("unexpected long-run replay");
    }
    if (results.length && mode !== "slow-stop") {
      const failed = ["nonzero", "deny"].includes(mode);
      const result = results.at(-1);
      if (mode === "deny") {
        if (!result.is_error) throw Error("denied operation was not refused");
      } else if (mode === "bash-background" || managed) {
        if (result.is_error || JSON.parse(result.content).status !== "started")
          throw Error("background Bash command did not start");
        if (managed) trace({ kind: "generation-restart", ...await managed.verify() });
      } else {
        // Bash invocation success and the child process exit are distinct.
        // A nonzero process exit remains a structured Bash result.
        const bash = JSON.parse(result.content);
        const expectedExit = mode === "nonzero" ? 7 : 0;
        if (
          result.is_error ||
          bash.schema_version !== "metacodes.bash-result.v2" ||
          bash.exit_code !== expectedExit
        )
          throw Error(`unexpected process exit classification: expected ${expectedExit}, got ${bash.exit_code}, is_error=${!!result.is_error}, stderr=${bash.stderr?.slice(0, 1024)}`);
        if (mode === "bash-search" && bash.stdout.trim() !== "1:needle")
          throw Error("Bash search missed the workspace fixture");
        if (["success", "nonzero", "retry", "multi-run"].includes(mode)) {
          const expectedOutput = mode === "nonzero"
            ? "controlled-exit-7"
            : "controlled-office-tool";
          if (bash.stdout !== expectedOutput || bash.stderr !== "" ||
              readFileSync(join(workspace, "operation.txt"), "utf8") !== expectedOutput)
            throw Error("unexpected controlled process output");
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
            timeout: managed ? 90000 : 10000,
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
