// A local Anthropic Messages provider for the stall-gate integration test.
// - "Stall probe." emits the same Bash command with identical output on every
//   turn until AgentCore's stall_gate stops the Run.
// - "Progress probe N." emits N distinct Bash commands (each printing a unique
//   step number), then ends the turn normally.
// - Any other prompt receives a normal short reply.
import { createServer } from "node:http";
import { protocolTextSse, protocolToolSse } from "./provider_protocol.mjs";

function text(content) {
  return typeof content === "string"
    ? content
    : content
        .filter((part) => part.type === "text")
        .map((part) => part.text ?? "")
        .join("\n");
}

const server = createServer((request, response) => {
  const chunks = [];
  request.on("data", (chunk) => chunks.push(chunk));
  request.on("end", () => {
    try {
      const payload = JSON.parse(Buffer.concat(chunks).toString("utf8"));
      const messages = payload.messages ?? [];
      const start = messages.findLastIndex(
        (message) => message.role === "user" && text(message.content),
      );
      const prompt = start < 0 ? "" : text(messages[start].content);
      const done = messages
        .slice(start + 1)
        .filter((message) => message.role === "assistant")
        .flatMap((message) =>
          Array.isArray(message.content) ? message.content : [],
        )
        .filter((part) => part.type === "tool_use").length;
      response.writeHead(200, { "content-type": "text/event-stream" });

      if (prompt.includes("Stall probe.")) {
        // Safety cap in case stall_gate is broken: never run 1000 turns.
        if (done >= 20) {
          response.end(protocolTextSse("anthropic", "Unexpectedly reached 20 turns."));
          return;
        }
        response.end(
          protocolToolSse("anthropic", messages.length, "Bash", {
            command: 'printf "stalled-output"',
          }),
        );
        return;
      }

      const progress = /Progress probe (\d+)\./.exec(prompt);
      if (progress) {
        const total = Number(progress[1]);
        if (done >= total) {
          response.end(protocolTextSse("anthropic", `Completed ${total} steps.`));
          return;
        }
        const step = done + 1;
        response.end(
          protocolToolSse("anthropic", messages.length, "Bash", {
            command: `printf "step-${step}-unique-output"`,
          }),
        );
        return;
      }

      response.end(protocolTextSse("anthropic", "Recovered cleanly."));
    } catch (error) {
      response.writeHead(400, { "content-type": "application/json" });
      response.end(
        JSON.stringify({
          type: "error",
          error: {
            type: "invalid_request_error",
            message: `Stall gate fixture failed: ${error.message}`,
          },
        }),
      );
    }
  });
});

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
