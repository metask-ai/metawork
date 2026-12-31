// A local Anthropic Messages provider for a Task's Office request. On each
// user turn the model calls LoadPythonRuntime; given its answer it says
// what it got and ends the turn. Every answer is traced for the test.
import { createServer } from "node:http";
import { appendFileSync } from "node:fs";
import { protocolTextSse } from "./provider_protocol.mjs";

const [tracePath] = process.argv.slice(2);
const trace = (value) =>
  appendFileSync(tracePath, JSON.stringify(value) + "\n");
const send = (event) =>
  `event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`;
let requests = 0;

function toolCall() {
  return [
    {
      type: "message_start",
      message: {
        id: "office-request-" + requests,
        role: "assistant",
        model: "fixture",
        usage: { input_tokens: 1, output_tokens: 1 },
      },
    },
    {
      type: "content_block_start",
      index: 0,
      content_block: {
        type: "tool_use",
        id: "dependencies-" + requests,
        name: "LoadPythonRuntime",
        input: {},
      },
    },
    {
      type: "content_block_delta",
      index: 0,
      delta: { type: "input_json_delta", partial_json: "{}" },
    },
    { type: "content_block_stop", index: 0 },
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
    for await (const chunk of request) chunks.push(chunk);
    const payload = JSON.parse(Buffer.concat(chunks));
    if (request.method !== "POST" || request.url !== "/v1/messages")
      throw Error("fixture target");
    response.writeHead(200, { "content-type": "text/event-stream" });
    if (!Array.isArray(payload.tools))
      return response.end(protocolTextSse("anthropic", "Office request task"));
    requests++;
    const last = payload.messages.at(-1);
    const results = Array.isArray(last.content)
      ? last.content.filter((part) => part.type === "tool_result")
      : [];
    if (results.length === 0) {
      const text = Array.isArray(last.content)
        ? last.content
            .filter((part) => part.type === "text")
            .map((part) => part.text)
            .join("\n")
        : last.content;
      // What LoadPythonRuntime answered before the user's words came in.
      const told = payload.messages
        .flatMap((message) =>
          Array.isArray(message.content) ? message.content : [],
        )
        .filter((part) => part.type === "tool_result")
        .map((part) => JSON.stringify(part.content));
      trace({ kind: "turn", text, told });
      return response.end(toolCall());
    }
    const result = results.at(-1);
    const content = Array.isArray(result.content)
      ? result.content.map((part) => part.text ?? "").join("")
      : result.content;
    trace({ kind: "dependencies", error: !!result.is_error, content });
    return response.end(
      protocolTextSse("anthropic", "Office dependencies: " + content),
    );
  } catch (error) {
    trace({ kind: "fixture_error", reason: error.message });
    if (!response.headersSent) {
      response.writeHead(400, { "content-type": "application/json" });
      response.end(
        JSON.stringify({
          type: "error",
          error: { type: "invalid_request_error", message: "fixture" },
        }),
      );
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
