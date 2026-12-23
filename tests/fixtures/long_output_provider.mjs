// A local Anthropic Messages provider for the deleted-Task test. What a turn
// says decides what the model does with it: "long <name>" runs a command whose
// output is too long to stay in the conversation, "read" asks AgentCore for
// the middle of that output, which no preview shows. Each line on stdin names
// an output and is answered with one line: whether the last tool result had
// the middle of it.
import { createServer } from "node:http";
import { createInterface } from "node:readline";
import { protocolTextSse, protocolToolSse } from "./provider_protocol.mjs";

const lines = 20_000;
/// Within the lines numbered 9000 to 9999.
const middle = 150_000;
let calls = 0;
let last = "";

const server = createServer((request, response) => {
  const chunks = [];
  request.on("data", (chunk) => chunks.push(chunk));
  request.on("end", () => {
    const { messages = [] } = JSON.parse(Buffer.concat(chunks).toString());
    response.writeHead(200, { "content-type": "text/event-stream" });
    const content = messages.at(-1).content;
    const results = Array.isArray(content)
      ? content.filter((block) => block.type === "tool_result")
      : [];
    if (results.length !== 0) {
      last = JSON.stringify(results);
      response.end(protocolTextSse("anthropic", "Answered."));
      return;
    }
    const said = JSON.stringify(content);
    calls += 1;
    const [, name] = said.match(/long (\w+)/) ?? [];
    const artifact = JSON.stringify(messages).match(
      /artifact_id[^a-z0-9]+((?:sha256:)?[a-f0-9]{64})/,
    );
    response.end(
      name
        ? protocolToolSse("anthropic", calls, "Bash", {
            command: `seq -f "${name} line %.0f" 1 ${lines}`,
          })
        : protocolToolSse("anthropic", calls, "ReadArtifact", {
            artifact_id: artifact?.[1] ?? "none",
            offset: middle,
          }),
    );
  });
});

const commands = createInterface({ input: process.stdin });
commands.on("line", (name) => {
  process.stdout.write(
    JSON.stringify({
      middle: new RegExp(`${name} line 9\\d{3}\\b`).test(last),
      result: last.slice(0, 1500),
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
