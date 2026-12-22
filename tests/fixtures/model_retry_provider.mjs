// A local Anthropic Messages provider for the failed-request retry test.
// The first request gets one Bash command. Every request that carries its
// result is cut off after some visible text until the test writes `recover`
// to stdin; from then on it is answered. "Next question." is answered as it
// comes. Each line on stdin is answered with a line saying what was asked.
// Core re-issues a cut stream itself, with a note added, before the Run
// fails: the request that failed it is the last one that was cut off.
import { createServer } from "node:http";
import { createInterface } from "node:readline";
import { protocolTextSse, protocolToolSse } from "./provider_protocol.mjs";

function parts(content) {
  return typeof content === "string"
    ? [{ type: "text", text: content }]
    : content;
}

let failing = true;
const failed = [];
const retried = [];
let tools = 0;

const server = createServer((request, response) => {
  const chunks = [];
  request.on("data", (chunk) => chunks.push(chunk));
  request.on("end", () => {
    const body = Buffer.concat(chunks).toString("utf8");
    const messages = JSON.parse(body).messages ?? [];
    response.writeHead(200, { "content-type": "text/event-stream" });
    if (body.includes("Next question.")) {
      response.end(protocolTextSse("anthropic", "Answered the next message."));
      return;
    }
    const answered = messages.some((message) =>
      parts(message.content).some((part) => part.type === "tool_result"),
    );
    if (!answered) {
      tools += 1;
      response.end(
        protocolToolSse("anthropic", messages.length, "Bash", {
          command: "echo ran >> count.txt",
        }),
      );
      return;
    }
    if (failing) {
      failed.push(body);
      const reply = protocolTextSse("anthropic", "Partly answered");
      response.write(
        reply.slice(0, reply.indexOf("event: content_block_stop")),
      );
      setImmediate(() => response.destroy());
      return;
    }
    retried.push(body);
    response.end(protocolTextSse("anthropic", "Finished after the retry."));
  });
});

const commands = createInterface({ input: process.stdin });
commands.on("line", (line) => {
  if (line === "recover") failing = false;
  process.stdout.write(
    JSON.stringify({
      tools,
      failed: failed.length,
      retried: retried.length,
      identical: retried.every((body) => body === failed.at(-1)),
    }) + "\n",
  );
});
commands.on("close", () => {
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
