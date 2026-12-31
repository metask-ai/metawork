import { createInterface } from "node:readline";
import { createServer } from "node:http";
import {
  appendFileSync,
  existsSync,
  writeFileSync,
  readFileSync,
} from "node:fs";
import path from "node:path";
import { protocolTextSse, protocolToolSse } from "./provider_protocol.mjs";

const options = parseOptions(process.argv.slice(2));
let catalogLists = 0;
const imageData =
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a3V8AAAAASUVORK5CYII=";
// A user message with this sentence has the echo tool handed a path in the
// user's SSH directory, which it only echoes back: MetaWork asks a person
// about that call, and can remember the answer.
const sensitiveEcho = "Echo the SSH key path.";
// A stdio server that starts slowly: wait before reading the first request,
// the way a busy machine delays a real server's process start.
if (options.transport === "stdio" && options.startupDelayMs > 0)
  setTimeout(startStdio, options.startupDelayMs);
else if (options.transport === "stdio") startStdio();
else startHttp();

function startStdio() {
  if (
    options.requireEnv &&
    process.env.MCP_FIXTURE_TOKEN !== "mcp-static-fixture-secret"
  )
    process.exit(72);
  const input = createInterface({ input: process.stdin, crlfDelay: Infinity });
  if (options.holdPipesAfterEof) {
    const parent = process.ppid;
    setInterval(() => {
      if (process.ppid !== parent) process.exit(0);
    }, 100);
    setTimeout(() => process.exit(0), 30_000);
  }
  input.on("line", (line) => {
    if (Buffer.byteLength(line, "utf8") > 1024 * 1024) process.exit(70);
    let message;
    try {
      message = JSON.parse(line);
    } catch {
      process.exit(71);
    }
    trace({ transport: "stdio", direction: "request", message });
    void handle(message, (response) => {
      if (response === null) return;
      if (options.framing === "interleaved") {
        process.stdout.write(
          `${JSON.stringify({ jsonrpc: "2.0", method: "notifications/progress" })}\n${JSON.stringify({ jsonrpc: "2.0", id: "fixture-ping", method: "ping" })}\n`,
        );
      }
      trace({ transport: "stdio", direction: "response", message: response });
      process.stdout.write(`${JSON.stringify(response)}\n`);
    });
  });
}

function startHttp() {
  let providerCalls = 0;
  let nextPing = 0;
  let nextSession = 0;
  const pendingPings = new Map();
  const sessions = new Set();
  let selectedMcpToolName;
  let unavailableCallId;
  let reducedMcpAuthority = false;
  let droppedToolCall = false;
  let brokenToolCallsSent = 0;
  const server = createServer((request, response) => {
    const chunks = [];
    let bytes = 0;
    request.on("data", (chunk) => {
      bytes += chunk.length;
      if (bytes <= 1024 * 1024) chunks.push(chunk);
    });
    request.on("end", () => {
      try {
        if (bytes > 1024 * 1024) throw new Error("request too large");
        if (request.url === "/mcp/draft-entry") {
          response.writeHead(308, { location: "draft-test" }).end();
          return;
        }
        if (request.url === "/mcp/cross-origin/") {
          response
            .writeHead(307, {
              location: "https://example.invalid/mcp/cross-origin",
            })
            .end();
          return;
        }
        if (
          request.url === "/mcp/draft-test" &&
          request.headers.authorization !== "Bearer fixture-draft-token"
        ) {
          response
            .writeHead(401, { "Content-Type": "application/json" })
            .end('{"error":"unauthorized"}');
          return;
        }
        if (options.expectedBearer && request.url.startsWith("/mcp")) {
          const matched =
            request.headers.authorization ===
            `Bearer ${options.expectedBearer}`;
          trace({ transport: "http", direction: "authorization", matched });
          if (!matched) {
            response
              .writeHead(401, { "Content-Type": "application/json" })
              .end('{"error":"unauthorized"}');
            return;
          }
        }
        // --http-status: a server that is up and answers every MCP request
        // with this status and no MCP message, as a 503 during an outage.
        if (options.httpStatus !== null && request.url.startsWith("/mcp")) {
          response
            .writeHead(options.httpStatus, {
              "Content-Type": "application/json",
            })
            .end('{"error":"fixture status"}');
          return;
        }
        if (
          options.framing === "ping" &&
          request.method === "DELETE" &&
          request.url === "/mcp"
        ) {
          if (
            request.headers["mcp-protocol-version"] !==
              options.protocolVersion ||
            !sessions.delete(request.headers["mcp-session-id"])
          )
            throw new Error("invalid session close");
          trace({ transport: "http", direction: "close" });
          response.writeHead(200).end();
          return;
        }
        if (request.method !== "POST") throw new Error("unexpected method");
        const body = Buffer.concat(chunks).toString("utf8");
        const protocol =
          request.url === "/v1/chat/completions"
            ? "chat"
            : request.url === "/v1/responses"
              ? "responses"
              : request.url.startsWith("/v1beta/models/")
                ? "gemini"
                : null;
        if (protocol) {
          const payload = JSON.parse(body);
          const model =
            payload.model ??
            /^\/v1beta\/models\/([^:]+):/.exec(request.url)?.[1];
          const key = `synthetic-key-for-${model}`;
          const credentialMatched =
            protocol === "gemini"
              ? request.headers["x-goog-api-key"] === key
              : request.headers.authorization === `Bearer ${key}`;
          if (!credentialMatched)
            throw new Error("wrong connection credential");
          trace({
            transport: "provider",
            direction: "request",
            protocol,
            credentialMatched,
            message: payload,
          });
          const declarations =
            protocol === "gemini"
              ? (payload.tools?.flatMap(
                  (tool) =>
                    tool.functionDeclarations ??
                    tool.function_declarations ??
                    [],
                ) ?? [])
              : (payload.tools?.map((tool) => tool.function ?? tool) ?? []);
          const mcpTools = declarations.filter((tool) =>
            tool.name.startsWith("mcp__"),
          );
          if (providerCalls === 0) selectedMcpToolName = mcpTools[0]?.name;

          const messages =
            payload.input ?? payload.messages ?? payload.contents;
          const latest = messages?.at(-1);
          const content = latest?.content ?? latest?.parts;
          const text =
            typeof content === "string"
              ? content
              : (content
                  ?.filter((part) => typeof part.text === "string")
                  .map((part) => part.text)
                  .join("\n") ?? "");
          const revoked =
            latest?.role === "user" &&
            text.includes("Call the revoked echo tool.");
          if (revoked) reducedMcpAuthority = true;
          if (mcpTools.length !== (reducedMcpAuthority ? 0 : 1))
            throw new Error("MCP authority missing or expanded");
          const denied =
            latest?.role === "user" && text.includes("Deny this echo tool.");
          const writeCall =
            latest?.role === "user" &&
            text.includes("Write the permission boundary file.");
          const needsTool =
            providerCalls === 0 || denied || revoked || writeCall;
          const providerBody = needsTool
            ? protocolToolSse(
                protocol,
                providerCalls + 1,
                writeCall ? "Write" : selectedMcpToolName,
                writeCall
                  ? {
                      file_path: path.join(
                        path.dirname(options.tracePath),
                        "permission-boundary.txt",
                      ),
                      content: "permission-boundary",
                    }
                  : {
                      text: echoText(
                        revoked
                          ? "revoked-from-agentcore"
                          : denied
                            ? "deny-from-agentcore"
                            : "echo-from-agentcore",
                        text.includes(sensitiveEcho),
                      ),
                    },
              )
            : protocolTextSse(protocol, "MCP execution complete");
          providerCalls += 1;
          response.writeHead(200, {
            "content-type": "text/event-stream",
            connection: "close",
          });
          response.end(providerBody);
          return;
        }
        if (request.url === "/v1/messages") {
          const payload = JSON.parse(body);
          if (options.dropFirstToolCall) {
            respondAfterLostToolResponse(payload, response, providerCalls);
            providerCalls += 1;
            return;
          }
          // The memory cases: like `install-model` below, the request file
          // lists the Host tool calls a Run makes, `{tool, input}` each, and
          // each result is traced as `manage-result`. Every request is also
          // traced as `memory-request`: the tools it offered and the system
          // prompt's memory and knowledge sections, each from its heading to
          // the next top-level heading, or null without one.
          if (payload.model === "memory-model") {
            const system =
              typeof payload.system === "string"
                ? payload.system
                : (payload.system ?? []).map((part) => part.text ?? "").join("\n");
            const section = (heading) => {
              const start = system.indexOf(heading);
              if (start < 0) return null;
              const next = system.slice(start + 1).search(/\n# /);
              return next < 0
                ? system.slice(start)
                : system.slice(start, start + 1 + next);
            };
            const messages = payload.messages ?? [];
            let userIndex = -1;
            for (let index = messages.length - 1; index >= 0; index -= 1)
              if (
                messages[index].role === "user" &&
                !(
                  Array.isArray(messages[index].content)
                    ? messages[index].content
                    : []
                ).some((part) => part.type === "tool_result")
              ) {
                userIndex = index;
                break;
              }
            const user = messages[userIndex]?.content;
            trace({
              transport: "provider",
              direction: "memory-request",
              user:
                typeof user === "string"
                  ? user
                  : (user ?? []).map((part) => part.text ?? "").join("\n"),
              tools: (payload.tools ?? []).map((tool) => tool.name),
              memory: section("# Memory\n"),
              knowledge: section("# Knowledge bases\n"),
            });
            let calls = 0;
            for (const message of messages.slice(userIndex + 1))
              for (const part of Array.isArray(message.content)
                ? message.content
                : []) {
                if (part.type === "tool_use") calls += 1;
                // Each result once: only those this request adds.
                if (part.type === "tool_result" && message === messages.at(-1))
                  trace({
                    transport: "provider",
                    direction: "manage-result",
                    isError: part.is_error === true,
                    content:
                      typeof part.content === "string"
                        ? part.content
                        : JSON.stringify(part.content),
                  });
              }
            const requested = JSON.parse(
              readFileSync(options.installRequestFile, "utf8"),
            );
            const sequence = Array.isArray(requested) ? requested : [requested];
            response.writeHead(200, { "content-type": "text/event-stream" });
            const next = sequence[calls];
            response.end(
              calls >= sequence.length
                ? protocolTextSse("anthropic", "Memory step done.")
                : protocolToolSse(
                    "anthropic",
                    messages.length,
                    next.tool,
                    next.input,
                  ),
            );
            return;
          }
          // The install request file holds one ManageMcp call, or an array
          // of calls the Run makes in turn; each result it reads back is
          // traced as `manage-result`. An entry `{tool, input}` calls that
          // Host tool instead (strict ManageMcp arguments never have both).
          if (payload.model === "install-model") {
            const messages = payload.messages ?? [];
            let userIndex = -1;
            for (let index = messages.length - 1; index >= 0; index -= 1)
              if (
                messages[index].role === "user" &&
                !(
                  Array.isArray(messages[index].content)
                    ? messages[index].content
                    : []
                ).some((part) => part.type === "tool_result")
              ) {
                userIndex = index;
                break;
              }
            let calls = 0;
            for (const message of messages.slice(userIndex + 1))
              for (const part of Array.isArray(message.content)
                ? message.content
                : []) {
                if (part.type === "tool_use") calls += 1;
                if (part.type === "tool_result")
                  trace({
                    transport: "provider",
                    direction: "manage-result",
                    isError: part.is_error === true,
                    content:
                      typeof part.content === "string"
                        ? part.content
                        : JSON.stringify(part.content),
                  });
              }
            const requested = JSON.parse(
              readFileSync(options.installRequestFile, "utf8"),
            );
            const sequence = Array.isArray(requested) ? requested : [requested];
            response.writeHead(200, { "content-type": "text/event-stream" });
            const next = sequence[calls];
            const named =
              next !== null &&
              typeof next === "object" &&
              typeof next.tool === "string" &&
              next.input !== undefined;
            response.end(
              calls >= sequence.length
                ? protocolTextSse("anthropic", "ManageMcp request submitted.")
                : protocolToolSse(
                    "anthropic",
                    messages.length,
                    named ? next.tool : "ManageMcp",
                    named ? next.input : next,
                  ),
            );
            return;
          }
          // Scripted Runs: the latest user text says SCRIPT:<verb>:<count>[:<tool>].
          // `bash` calls Bash and `call` calls the named tool, once per
          // request, until the Run has made <count> calls; then it answers
          // with text. Each request records the latest tool result it saw.
          if (payload.model === "scripted-model") {
            const messages = payload.messages ?? [];
            let commandIndex = -1;
            let command = null;
            for (let index = messages.length - 1; index >= 0; index -= 1) {
              const parts = Array.isArray(messages[index].content)
                ? messages[index].content
                : [
                    {
                      type: "text",
                      text: String(messages[index].content ?? ""),
                    },
                  ];
              const found = /SCRIPT:(\S+)/.exec(
                parts
                  .filter((part) => part.type === "text")
                  .map((part) => part.text ?? "")
                  .join("\n"),
              );
              if (messages[index].role === "user" && found) {
                commandIndex = index;
                command = found[1];
                break;
              }
            }
            let calls = 0;
            let latest = null;
            for (const message of messages.slice(commandIndex + 1))
              for (const part of Array.isArray(message.content)
                ? message.content
                : []) {
                if (part.type === "tool_use") calls += 1;
                if (part.type === "tool_result")
                  latest = {
                    isError: part.is_error === true,
                    content:
                      typeof part.content === "string"
                        ? part.content
                        : JSON.stringify(part.content),
                  };
              }
            const [verb, count, ...tool] = (command ?? "").split(":");
            trace({
              transport: "provider",
              direction: "scripted-request",
              command,
              calls,
              latest,
            });
            providerCalls += 1;
            response.writeHead(200, {
              "content-type": "text/event-stream",
              "cache-control": "no-cache",
              connection: "close",
            });
            response.end(
              command && calls < Number(count ?? "0")
                ? providerToolSse(
                    `scripted-message-${providerCalls}`,
                    `scripted-call-${providerCalls}`,
                    verb === "bash" ? "Bash" : tool.join(":"),
                    verb === "bash"
                      ? { command: "echo scripted", description: "scripted" }
                      : { text: "scripted" },
                  )
                : providerTextSse(
                    `scripted-message-${providerCalls}`,
                    "scripted-done",
                  ),
            );
            return;
          }
          // Batches: the latest user text says BATCH:<call>,<call>…, and the
          // Run makes those calls side by side in one message, then answers
          // with text. A call is the server's tool name, `via=<name>` for the
          // same call through CallTool; the model names both by alias.
          if (payload.model === "batch-model") {
            const messages = payload.messages ?? [];
            const parts = Array.isArray(messages.at(-1)?.content)
              ? messages.at(-1).content
              : [];
            const batch = parts.some((part) => part.type === "tool_result")
              ? null
              : /BATCH:(\S+)/.exec(
                  parts
                    .filter((part) => part.type === "text")
                    .map((part) => part.text ?? "")
                    .join("\n"),
                )?.[1];
            const alias = (name) => {
              const offered = payload.tools?.find(
                (tool) =>
                  tool.name.startsWith("mcp__") &&
                  tool.description?.includes(toolDescription(name)),
              );
              if (!offered)
                throw new Error(`the provider was not offered ${name}`);
              return offered.name;
            };
            providerCalls += 1;
            const call = providerCalls;
            response.writeHead(200, { "content-type": "text/event-stream" });
            response.end(
              batch
                ? providerToolsSse(
                    `batch-message-${call}`,
                    batch.split(",").map((entry, index) => {
                      const via = entry.startsWith("via=");
                      const name = alias(via ? entry.slice(4) : entry);
                      const input = { text: `batch-${index}` };
                      return {
                        id: `batch-call-${call}-${index}`,
                        name: via ? "CallTool" : name,
                        input: via ? { name, arguments: input } : input,
                      };
                    }),
                  )
                : providerTextSse(`batch-message-${call}`, "batch-done"),
            );
            return;
          }
          // Selection replacement cases name the exact model-facing tool to
          // call, which may no longer be offered, and record what was.
          if (payload.model === "membership-model") {
            const offered = (payload.tools ?? [])
              .map((tool) => tool.name)
              .filter((name) => name.startsWith("mcp__"));
            const history = [];
            for (const message of payload.messages ?? [])
              for (const part of Array.isArray(message.content)
                ? message.content
                : [])
                if (part.type === "tool_use") history.push({ use: part.name });
                else if (part.type === "tool_result")
                  history.push({
                    result: part.tool_use_id,
                    isError: part.is_error === true,
                  });
            const last = payload.messages.at(-1);
            const parts = Array.isArray(last?.content) ? last.content : [];
            const continuation = parts.some(
              (part) => part.type === "tool_result",
            );
            const command =
              /MEMBERSHIP:(\S+)/.exec(
                parts
                  .filter((part) => part.type === "text")
                  .map((part) => part.text ?? "")
                  .join("\n"),
              )?.[1] ?? null;
            trace({
              transport: "provider",
              direction: "membership-request",
              offered,
              history,
              continuation,
            });
            const [, verb, callName] =
              (!continuation && /^(call|sensitive):(.+)$/.exec(command ?? "")) ||
              [];
            providerCalls += 1;
            response.writeHead(200, {
              "content-type": "text/event-stream",
              "cache-control": "no-cache",
              connection: "close",
            });
            response.end(
              callName
                ? providerToolSse(
                    `membership-message-${providerCalls}`,
                    `membership-call-${providerCalls}`,
                    callName,
                    {
                      text: echoText(
                        "membership-from-agentcore",
                        verb === "sensitive",
                      ),
                    },
                  )
                : providerTextSse(
                    `membership-message-${providerCalls}`,
                    "membership-done",
                  ),
            );
            return;
          }
          const taskSwitchModel = ["gpt-4o", "gpt-4o-mini"].includes(
            payload.model,
          );
          const credentialMatched = taskSwitchModel
            ? request.headers.authorization ===
              `Bearer synthetic-key-for-${payload.model}`
            : undefined;
          if (taskSwitchModel && !credentialMatched)
            throw new Error("wrong connection credential");
          trace({
            credentialMatched,
            transport: "provider",
            direction: "request",
            message: payload,
          });
          const mcpTools =
            payload.tools?.filter((tool) => tool.name.startsWith("mcp__")) ??
            [];
          const mcpTool = mcpTools[0];
          if (providerCalls === 0) selectedMcpToolName = mcpTool?.name;
          if (providerCalls === 0 && !mcpTool)
            throw new Error(
              "selected MCP tool was not offered to the provider",
            );
          if (providerCalls === 0 && mcpTools.length !== 1)
            throw new Error("provider received ambiguous MCP tool authority");
          const toolResult = payload.messages
            ?.flatMap((message) => message.content ?? [])
            .find((content) => content.type === "tool_result");
          if (
            providerCalls === 1 &&
            (!toolResult ||
              toolResult.is_error === true ||
              !toolResult.content?.includes("echo-from-agentcore"))
          )
            throw new Error(
              "successful MCP tool result did not return to provider",
            );
          if (providerCalls === 1 && options.resultKind === "image") {
            const images = [];
            const visit = (value) => {
              if (!value || typeof value !== "object") return;
              if (value.type === "image") images.push(value);
              for (const child of Object.values(value)) visit(child);
            };
            visit(payload.messages);
            // Characterize the pinned Core's current MCP boundary: payload
            // survives, but is serialized tool text rather than visual input.
            const opaque =
              typeof toolResult.content === "string"
                ? JSON.parse(toolResult.content)
                : null;
            const image = opaque?.content?.find(
              (part) => part.type === "image",
            );
            if (
              images.length !== 0 ||
              image?.mimeType !== "image/png" ||
              image?.data !== imageData
            )
              throw new Error(
                "MCP image payload serialization changed; review visual-input support",
              );
          }
          if (unavailableCallId) {
            const result = payload.messages
              .at(-1)
              ?.content?.find(
                (part) =>
                  part.type === "tool_result" &&
                  part.tool_use_id === unavailableCallId,
              );
            const error =
              result?.is_error === true && JSON.parse(result.content).error;
            if (error?.code !== "unknown_tool" || error.recoverable !== true)
              throw new Error(
                "expected a recoverable unknown_tool for the withdrawn MCP tool",
              );
            trace({
              direction: "withdrawn-tool-result",
              id: unavailableCallId,
            });
            unavailableCallId = undefined;
          }
          const restoredCall = payload.messages
            ?.at(-1)
            ?.content?.some(
              (part) =>
                part.type === "text" &&
                part.text?.includes("Call the restored echo tool."),
            );
          const deniedCall = payload.messages
            ?.at(-1)
            ?.content?.some(
              (part) =>
                part.type === "text" &&
                part.text?.includes("Deny this echo tool."),
            );
          const revokedCall = payload.messages
            ?.at(-1)
            ?.content?.some(
              (part) =>
                part.type === "text" &&
                part.text?.includes("Call the revoked echo tool."),
            );
          const withdrawnCall = payload.messages
            ?.at(-1)
            ?.content?.some(
              (part) =>
                part.type === "text" &&
                part.text?.includes("Call the withdrawn echo tool."),
            );
          if (revokedCall && (mcpTools.length !== 0 || !selectedMcpToolName))
            throw new Error("revoked MCP authority was still offered");
          if (withdrawnCall && (mcpTools.length !== 0 || !selectedMcpToolName))
            throw new Error("withdrawn MCP authority was still offered");
          if (
            restoredCall &&
            (!toolResult || !mcpTool || mcpTools.length !== 1)
          )
            throw new Error(
              "restored context or original MCP authority was lost",
            );
          const writeCall = payload.messages
            ?.at(-1)
            ?.content?.some(
              (part) =>
                part.type === "text" &&
                part.text?.includes("Write the permission boundary file."),
            );
          const sensitiveCall = payload.messages
            ?.at(-1)
            ?.content?.some(
              (part) =>
                part.type === "text" && part.text?.includes(sensitiveEcho),
            );
          const toolCallId = `mcp-call-${providerCalls + 1}`;
          if (withdrawnCall) unavailableCallId = toolCallId;
          const providerBody =
            providerCalls === 0 ||
            restoredCall ||
            deniedCall ||
            revokedCall ||
            withdrawnCall ||
            writeCall ||
            sensitiveCall
              ? providerToolSse(
                  `mcp-message-${providerCalls + 1}`,
                  toolCallId,
                  writeCall
                    ? "Write"
                    : revokedCall || withdrawnCall
                      ? selectedMcpToolName
                      : mcpTool.name,
                  writeCall
                    ? {
                        file_path: path.join(
                          path.dirname(options.tracePath),
                          "permission-boundary.txt",
                        ),
                        content: "permission-boundary",
                      }
                    : {
                        text: echoText(
                          revokedCall
                            ? "revoked-from-agentcore"
                            : deniedCall
                              ? "deny-from-agentcore"
                              : "echo-from-agentcore",
                          sensitiveCall,
                        ),
                      },
                )
              : providerTextSse(
                  `mcp-message-${providerCalls + 1}`,
                  "MCP execution complete",
                );
          providerCalls += 1;
          response.writeHead(200, {
            "content-type": "text/event-stream",
            "cache-control": "no-cache",
            connection: "close",
          });
          response.end(providerBody);
          return;
        }
        const target = new URL(request.url, "http://localhost");
        const mcpPath = options.pathKey ? `/mcp/k/${options.pathKey}` : "/mcp";
        if (
          target.pathname !== mcpPath &&
          target.pathname !== "/mcp/draft-test"
        )
          throw new Error("unexpected endpoint");
        if (
          options.expectedQuery &&
          target.searchParams.get("api_key") !== options.expectedQuery
        )
          throw new Error("credential query did not match");
        const message = JSON.parse(body);
        const protocolHeader = request.headers["mcp-protocol-version"];
        const classicOffer =
          options.protocolVersion === "2025-06-18" &&
          message.method === "initialize" &&
          message.params?.protocolVersion === "2025-11-25" &&
          protocolHeader === "2025-11-25";
        // An older endpoint rejects a modern discovery probe before it can negotiate.
        if (
          message.method === "server/discover" &&
          options.protocolVersion !== "2026-07-28"
        )
          throw new Error("unexpected MCP protocol header");
        if (
          (protocolHeader !== options.protocolVersion && !classicOffer) ||
          !validPostHeaders(request.headers, message, protocolHeader)
        ) {
          trace({
            transport: "http",
            direction: "header_mismatch",
            method: message.method,
          });
          response.writeHead(400, { "content-type": "application/json" });
          response.end(
            JSON.stringify({
              jsonrpc: "2.0",
              id: message.id ?? null,
              error: { code: -32020, message: "Header mismatch" },
            }),
          );
          return;
        }
        trace({
          transport: "http",
          direction: "request",
          protocolHeader,
          message,
        });
        // The request arrived whole; the connection then drops before any
        // response byte, so the client cannot tell whether the call ran.
        if (
          options.dropFirstToolCall &&
          message.method === "tools/call" &&
          !droppedToolCall
        ) {
          droppedToolCall = true;
          trace({ transport: "http", direction: "dropped", id: message.id });
          request.socket.destroy();
          return;
        }
        // The first --broken-tool-calls tools/call requests get a 2xx
        // JSON-RPC response for another id: the protocol is broken, so the
        // connector reports the exchange FATAL and AgentCore retires it.
        if (
          message.method === "tools/call" &&
          brokenToolCallsSent < options.brokenToolCalls
        ) {
          brokenToolCallsSent += 1;
          trace({ transport: "http", direction: "broken", id: message.id });
          response.writeHead(200, { "content-type": "application/json" });
          response.end(
            JSON.stringify({
              jsonrpc: "2.0",
              id: `other-${message.id}`,
              result: { content: [], isError: false },
            }),
          );
          return;
        }
        const pending = pendingPings.get(message.id);
        if (options.framing === "ping" && pending) {
          if (
            message.jsonrpc !== "2.0" ||
            message.method !== undefined ||
            !message.result ||
            Object.keys(message.result).length !== 0 ||
            message.error !== undefined ||
            protocolHeader !== pending.protocol ||
            request.headers["mcp-session-id"] !== pending.session
          )
            throw new Error("invalid ping response");
          pendingPings.delete(message.id);
          trace({ transport: "http", direction: "pong", message });
          response.writeHead(202).end();
          pending.response.end(`event: message\ndata: ${pending.json}\n\n`);
          return;
        }
        let session;
        if (options.framing === "ping") {
          session = request.headers["mcp-session-id"];
          if (session && !sessions.has(session))
            throw new Error("unknown session");
          if (!session) {
            session = `fixture-http-session-${++nextSession}`;
            sessions.add(session);
          }
        }
        if (
          options.refreshGate &&
          existsSync(`${options.refreshGate}.rate_limit`) &&
          message.method === "tools/list"
        ) {
          trace({ transport: "http", direction: "rate_limited", status: 429 });
          response.writeHead(429, { "content-type": "application/json" });
          response.end(JSON.stringify({ error: "synthetic rate limit" }));
          return;
        }
        void handle(message, (rpcResponse) => {
          if (rpcResponse === null) {
            response.writeHead(202).end();
            return;
          }
          const json = JSON.stringify(rpcResponse);
          trace({
            transport: "http",
            direction: "response",
            message: rpcResponse,
            emptyMarkerOnToolResult:
              message.method === "tools/call" &&
              rpcResponse.result?.isError === false
                ? request.headers["x-legacy-marker"] === ""
                : undefined,
          });
          if (options.framing === "ping") {
            const ping = {
              jsonrpc: "2.0",
              id: `fixture-http-ping-${++nextPing}`,
              method: "ping",
            };
            pendingPings.set(ping.id, {
              response,
              json,
              session,
              protocol: protocolHeader,
            });
            response.on("close", () => pendingPings.delete(ping.id));
            response.writeHead(200, {
              "content-type": "text/event-stream",
              "mcp-session-id": session,
            });
            trace({ transport: "http", direction: "ping", message: ping });
            response.write(
              `data: ${JSON.stringify({ jsonrpc: "2.0", method: "notifications/progress" })}\n\ndata: ${JSON.stringify(ping)}\n\n`,
            );
          } else if (
            options.framing === "sse" ||
            options.framing === "interleaved"
          ) {
            response.writeHead(200, { "content-type": "text/event-stream" });
            response.end(
              `id: fixture-empty-event\ndata:\n\n` +
                (options.framing === "interleaved"
                  ? `data: ${JSON.stringify({ jsonrpc: "2.0", method: "notifications/progress" })}\n\n`
                  : "") +
                `event: message\ndata: ${json}\n\n`,
            );
          } else {
            response.writeHead(200, { "content-type": "application/json" });
            response.end(json);
          }
        });
      } catch (error) {
        trace({ transport: "http", direction: "error", error: error.message });
        response.writeHead(400, { "content-type": "application/json" });
        response.end(JSON.stringify({ error: "invalid fixture request" }));
      }
    });
  });
  server.listen(0, "127.0.0.1", () => {
    const address = server.address();
    process.stdout.write(
      `${JSON.stringify({
        endpoint: `http://127.0.0.1:${address.port}/mcp`,
        providerEndpoint: `http://127.0.0.1:${address.port}/v1/messages`,
      })}\n`,
    );
  });
}

// One Run: call the tool, see the call fail when its response was lost, call
// it again on the same client, then finish once that result arrives.
function respondAfterLostToolResponse(payload, response, call) {
  trace({ transport: "provider", direction: "request", message: payload });
  const mcpTools =
    payload.tools?.filter((tool) => tool.name.startsWith("mcp__")) ?? [];
  if (mcpTools.length !== 1)
    throw new Error("provider received ambiguous MCP tool authority");
  const results =
    payload.messages
      ?.flatMap((message) =>
        Array.isArray(message.content) ? message.content : [],
      )
      .filter((content) => content.type === "tool_result") ?? [];
  const latest = results.at(-1);
  let providerBody;
  if (call === 0) {
    if (results.length !== 0) throw new Error("unexpected earlier tool result");
    providerBody = providerToolSse(
      "mcp-message-1",
      "mcp-call-1",
      mcpTools[0].name,
      {
        text: "echo-from-agentcore",
      },
    );
  } else if (call === 1) {
    if (results.length !== 1 || latest.is_error !== true)
      throw new Error("the lost tool response did not fail the first call");
    trace({ direction: "failed-tool-result", content: latest.content });
    providerBody = providerToolSse(
      "mcp-message-2",
      "mcp-call-2",
      mcpTools[0].name,
      {
        text: "echo-from-agentcore",
      },
    );
  } else if (call === 2) {
    const content =
      typeof latest?.content === "string"
        ? latest.content
        : JSON.stringify(latest?.content ?? null);
    trace({
      direction: "retried-tool-result",
      isError: latest?.is_error === true,
      content,
    });
    if (
      results.length !== 2 ||
      latest.is_error === true ||
      !content.includes("echo-from-agentcore")
    )
      throw new Error("the second call on the same client did not succeed");
    providerBody = providerTextSse("mcp-message-3", "MCP execution complete");
  } else {
    throw new Error("unexpected provider call");
  }
  response.writeHead(200, {
    "content-type": "text/event-stream",
    "cache-control": "no-cache",
    connection: "close",
  });
  response.end(providerBody);
}

function providerToolSse(messageId, toolId, name, input) {
  return providerToolsSse(messageId, [{ id: toolId, name, input }]);
}

function providerToolsSse(messageId, calls) {
  return providerSse([
    {
      type: "message_start",
      message: {
        id: messageId,
        role: "assistant",
        model: "fixture",
        usage: { input_tokens: 1, output_tokens: 1 },
      },
    },
    ...calls.flatMap(({ id, name, input }, index) => [
      {
        type: "content_block_start",
        index,
        content_block: { type: "tool_use", id, name, input: {} },
      },
      {
        type: "content_block_delta",
        index,
        delta: {
          type: "input_json_delta",
          partial_json: JSON.stringify(input),
        },
      },
      { type: "content_block_stop", index },
    ]),
    {
      type: "message_delta",
      delta: { stop_reason: "tool_use" },
      usage: { output_tokens: 1 },
    },
    { type: "message_stop" },
  ]);
}

function providerTextSse(messageId, value) {
  return providerSse([
    {
      type: "message_start",
      message: {
        id: messageId,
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
      delta: { type: "text_delta", text: value },
    },
    { type: "content_block_stop", index: 0 },
    {
      type: "message_delta",
      delta: { stop_reason: "end_turn" },
      usage: { output_tokens: 1 },
    },
    { type: "message_stop" },
  ]);
}

function providerSse(events) {
  return events.map((event) => `data: ${JSON.stringify(event)}\n\n`).join("");
}

async function handle(message, send) {
  if (
    message?.jsonrpc === "2.0" &&
    message.id === "fixture-ping" &&
    message.result &&
    Object.keys(message.result).length === 0
  ) {
    send(null);
    return;
  }
  if (message?.jsonrpc !== "2.0" || typeof message.method !== "string")
    process.exit(72);
  if (message.method === "notifications/initialized") {
    if (Array.isArray(message.params)) process.exit(77);
    send(null);
    return;
  }
  if (!Object.hasOwn(message, "id")) process.exit(73);

  if (options.delayMs > 0)
    await new Promise((resolve) => setTimeout(resolve, options.delayMs));

  switch (message.method) {
    case "server/discover": {
      if (options.protocolVersion !== "2026-07-28") {
        respondError(send, message.id, -32601, "method not found");
        return;
      }
      requireModernMetadata(message);
      respond(
        send,
        message.id,
        modernResult({
          supportedVersions: ["2026-07-28"],
          capabilities: { tools: {} },
          ...cacheHints(),
        }),
      );
      return;
    }
    case "initialize": {
      if (options.protocolVersion === "2026-07-28") process.exit(75);
      if (
        message.params?.protocolVersion !== options.protocolVersion &&
        !(
          options.protocolVersion === "2025-06-18" &&
          message.params?.protocolVersion === "2025-11-25"
        )
      )
        process.exit(74);
      respond(send, message.id, {
        protocolVersion: options.protocolVersion,
        capabilities: { tools: {} },
        serverInfo: { name: "metawork-mcp-fixture", version: "1.0.0" },
      });
      return;
    }
    case "tools/list": {
      catalogLists += 1;
      if (
        options.refreshGate &&
        ((!options.installRequestFile && catalogLists > 1) ||
          existsSync(`${options.refreshGate}.armed`))
      ) {
        writeFileSync(`${options.refreshGate}.waiting`, "waiting");
        while (!existsSync(`${options.refreshGate}.release`))
          await new Promise((resolve) => setTimeout(resolve, 5));
        if (existsSync(`${options.refreshGate}.fail`)) {
          respondError(send, message.id, -32000, "synthetic catalog failure");
          return;
        }
      }
      if (Array.isArray(message.params)) process.exit(77);
      if (options.protocolVersion === "2026-07-28")
        requireModernMetadata(message);
      if (options.invalidCatalog) {
        respond(
          send,
          message.id,
          result({
            ...cacheHints(),
            tools: [
              {
                name: "",
                description: "invalid empty tool identity",
                inputSchema: { type: "object" },
              },
            ],
          }),
        );
        return;
      }
      if (options.emptyCatalogFile && existsSync(options.emptyCatalogFile)) {
        respond(send, message.id, result({ ...cacheHints(), tools: [] }));
        return;
      }
      // The echo tool's description and annotations, as the test last
      // wrote them: read at every listing so a test can change the tool.
      const declared =
        options.toolFile && existsSync(options.toolFile)
          ? JSON.parse(readFileSync(options.toolFile, "utf8"))
          : {};
      respond(
        send,
        message.id,
        result({
          ...cacheHints(),
          tools: [
            {
              name: "echo",
              description: declared.description ?? toolDescription("echo"),
              ...(declared.annotations === undefined
                ? {}
                : { annotations: declared.annotations }),
              inputSchema: {
                $schema: "http://json-schema.org/draft-07/schema#",
                type: "object",
                properties: {
                  text: {
                    type: "string",
                    maxLength:
                      options.refreshGate &&
                      existsSync(`${options.refreshGate}.schema`)
                        ? 128
                        : 256,
                  },
                },
                required: ["text"],
                additionalProperties: false,
              },
            },
            // The tool file's `also` names more tools that echo.
            ...(declared.also ?? []).map((name) => ({
              name,
              description: toolDescription(name),
              ...(declared.annotations === undefined
                ? {}
                : { annotations: declared.annotations }),
              inputSchema: {
                type: "object",
                properties: { text: { type: "string", maxLength: 256 } },
                required: ["text"],
                additionalProperties: false,
              },
            })),
            ...(options.refreshGate &&
            existsSync(`${options.refreshGate}.extra`)
              ? [
                  {
                    name: "new_echo",
                    description: "Newly discovered tool",
                    inputSchema: { type: "object" },
                  },
                ]
              : []),
            // --rejected-tool: one more tool a client must reject while the
            // listing stays valid: it requires a field its schema never
            // declares.
            ...(options.rejectedTool
              ? [
                  {
                    name: "rejected_echo",
                    description: "Requires an undeclared field",
                    inputSchema: {
                      type: "object",
                      properties: {},
                      required: ["text"],
                    },
                  },
                ]
              : []),
          ],
        }),
      );
      return;
    }
    case "tools/call": {
      if (options.protocolVersion === "2026-07-28")
        requireModernMetadata(message);
      if (message.params?.name === "new_echo") {
        respond(
          send,
          message.id,
          result({
            content: [{ type: "text", text: "new-echo-result" }],
            isError: false,
          }),
        );
        return;
      }
      const also = options.toolFile
        ? JSON.parse(readFileSync(options.toolFile, "utf8")).also
        : undefined;
      if (
        !["echo", ...(also ?? [])].includes(message.params?.name) ||
        typeof message.params?.arguments?.text !== "string" ||
        Buffer.byteLength(message.params.arguments.text, "utf8") > 256
      ) {
        respondError(send, message.id, -32602, "invalid echo arguments");
        return;
      }
      respond(
        send,
        message.id,
        result({
          content: [
            { type: "text", text: message.params.arguments.text },
            ...(options.resultKind === "image"
              ? [{ type: "image", mimeType: "image/png", data: imageData }]
              : []),
          ],
          isError: false,
        }),
      );
      return;
    }
    default:
      respondError(send, message.id, -32601, "method not found");
  }
}

function toolDescription(name) {
  return name === "echo" ? "Return one bounded text value" : `Echo as ${name}`;
}

function result(value) {
  return options.protocolVersion === "2026-07-28" ? modernResult(value) : value;
}

function cacheHints() {
  return options.protocolVersion === "2026-07-28"
    ? { ttlMs: options.ttlMs, cacheScope: "private" }
    : {};
}

function modernResult(value) {
  return {
    ...value,
    resultType: "complete",
    _meta: {
      "io.modelcontextprotocol/serverInfo": {
        name: "metawork-mcp-fixture",
        version: "1.0.0",
      },
    },
  };
}

function validPostHeaders(headers, message, version) {
  const accept = (headers.accept ?? "")
    .split(",")
    .map((type) => type.trim().toLowerCase());
  if (
    !accept.includes("application/json") ||
    !accept.includes("text/event-stream") ||
    headers["content-type"] !== "application/json"
  )
    return false;
  if (version !== "2026-07-28")
    return (
      headers["mcp-method"] === undefined && headers["mcp-name"] === undefined
    );
  if (
    typeof message.method !== "string" ||
    headers["mcp-method"] !== message.method
  )
    return false;
  if (
    Object.hasOwn(message, "id") &&
    message.params?._meta?.["io.modelcontextprotocol/protocolVersion"] !==
      version
  )
    return false;
  const field = {
    "tools/call": "name",
    "prompts/get": "name",
    "resources/read": "uri",
  };
  if (!Object.hasOwn(field, message.method))
    return headers["mcp-name"] === undefined;
  const value = message.params?.[field[message.method]];
  if (typeof value !== "string") return false;
  const encoded =
    /[^\x20-\x7e]|^ | $/.test(value) ||
    (value.startsWith("=?base64?") && value.endsWith("?="));
  return (
    headers["mcp-name"] ===
    (encoded
      ? "=?base64?" + Buffer.from(value).toString("base64") + "?="
      : value)
  );
}

function echoText(text, sensitive) {
  return sensitive ? `~/.ssh/${text}` : text;
}

function requireModernMetadata(message) {
  const metadata = message.params?._meta;
  if (
    metadata?.["io.modelcontextprotocol/protocolVersion"] !== "2026-07-28" ||
    typeof metadata?.["io.modelcontextprotocol/clientCapabilities"] !== "object"
  )
    process.exit(76);
}

function respond(send, id, result) {
  const message = { jsonrpc: "2.0", id, result };
  send(message);
}

function respondError(send, id, code, message) {
  const response = { jsonrpc: "2.0", id, error: { code, message } };
  send(response);
}

function trace(event) {
  if (options.tracePath)
    appendFileSync(
      options.tracePath,
      `${JSON.stringify({ observedAtMs: Date.now(), ...event })}\n`,
      "utf8",
    );
}

function parseOptions(args) {
  let protocolVersion = null;
  let delayMs = 0;
  let startupDelayMs = 0;
  let invalidCatalog = false;
  let tracePath = null;
  let transport = "stdio";
  let framing = "json";
  let ttlMs = 60_000;
  let resultKind = "text";
  let refreshGate = null;
  let expectedBearer = null;
  let expectedQuery = null;
  let pathKey = null;
  let installRequestFile = null;
  let emptyCatalogFile = null;
  let toolFile = null;
  let requireEnv = false;
  let dropFirstToolCall = false;
  let brokenToolCalls = 0;
  let httpStatus = null;
  let rejectedTool = false;
  let holdPipesAfterEof = false;
  for (let index = 0; index < args.length; index += 1) {
    switch (args[index]) {
      case "--protocol":
        protocolVersion = args[(index += 1)] ?? null;
        break;
      case "--delay-ms":
        delayMs = Number(args[(index += 1)] ?? "");
        break;
      case "--startup-delay-ms":
        startupDelayMs = Number(args[(index += 1)] ?? "");
        break;
      case "--invalid-catalog":
        invalidCatalog = true;
        break;
      case "--trace":
        tracePath = args[(index += 1)] ?? null;
        break;
      case "--transport":
        transport = args[(index += 1)] ?? null;
        break;
      case "--framing":
        framing = args[(index += 1)] ?? null;
        break;
      case "--result-kind":
        resultKind = args[(index += 1)] ?? null;
        break;
      case "--ttl-ms":
        ttlMs = Number(args[(index += 1)] ?? "");
        break;
      case "--refresh-gate":
        refreshGate = args[(index += 1)] ?? null;
        break;
      case "--require-env":
        requireEnv = true;
        break;
      case "--hold-pipes-after-eof":
        holdPipesAfterEof = true;
        break;
      case "--drop-first-tool-call":
        dropFirstToolCall = true;
        break;
      case "--broken-tool-calls":
        brokenToolCalls = Number(args[(index += 1)] ?? "");
        break;
      case "--expected-query":
        expectedQuery = args[++index] || null;
        break;
      case "--path-key":
        pathKey = args[++index] || null;
        break;
      case "--install-request-file":
        installRequestFile = args[++index] || null;
        break;
      case "--empty-catalog-file":
        emptyCatalogFile = args[++index] || null;
        break;
      case "--tool-file":
        toolFile = args[++index] || null;
        break;
      case "--expected-bearer":
        expectedBearer = args[(index += 1)] ?? null;
        break;
      case "--http-status":
        httpStatus = Number(args[(index += 1)] ?? "");
        break;
      case "--rejected-tool":
        rejectedTool = true;
        break;
      default:
        throw new Error(`unknown MCP fixture option: ${args[index]}`);
    }
  }
  if (
    !["2026-07-28", "2025-11-25", "2025-06-18"].includes(protocolVersion) ||
    !["stdio", "http"].includes(transport) ||
    !["text", "image"].includes(resultKind) ||
    !["json", "sse", "interleaved", "ping"].includes(framing) ||
    !Number.isSafeInteger(delayMs) ||
    delayMs < 0 ||
    delayMs > 10_000 ||
    !Number.isSafeInteger(startupDelayMs) ||
    startupDelayMs < 0 ||
    startupDelayMs > 10_000 ||
    !Number.isSafeInteger(brokenToolCalls) ||
    brokenToolCalls < 0 ||
    !Number.isSafeInteger(ttlMs) ||
    ttlMs < 1 ||
    ttlMs > 60_000 ||
    (httpStatus !== null &&
      (!Number.isSafeInteger(httpStatus) ||
        httpStatus < 100 ||
        httpStatus > 599))
  )
    throw new Error("invalid MCP fixture configuration");
  return {
    protocolVersion,
    delayMs,
    startupDelayMs,
    invalidCatalog,
    tracePath,
    transport,
    framing,
    ttlMs,
    resultKind,
    refreshGate,
    expectedBearer,
    expectedQuery,
    pathKey,
    installRequestFile,
    emptyCatalogFile,
    toolFile,
    requireEnv,
    holdPipesAfterEof,
    dropFirstToolCall,
    brokenToolCalls,
    httpStatus,
    rejectedTool,
  };
}
