// A local Anthropic Messages provider for the edit-after-restore test. It
// answers every turn with one short reply and reports whatever input usage
// the test last asked for, which is what Core decides a compaction by. After
// `steps <count> <at> <tokens>` the next turn first makes that many Bash
// calls, and only the call numbered <at> reports <tokens>. After
// `refuse summaries` a summary is answered with an error.
// Each line on stdin is answered with one line: the turns the last turn
// request carried, in order, and how many summaries were asked for so far.
import { createServer } from "node:http";
import { createInterface } from "node:readline";
import { protocolTextSse, protocolToolSse } from "./provider_protocol.mjs";

const marker = /\b(?:Turn|Edited) \d\d\b/g;
let inputTokens = 1;
let steps = { count: 0, at: 0, tokens: 0 };
let step = 0;
let calls = 0;
let turns = [];
let summaries = 0;
let refuseSummaries = false;

const server = createServer((request, response) => {
  const chunks = [];
  request.on("data", (chunk) => chunks.push(chunk));
  request.on("end", () => {
    const body = Buffer.concat(chunks).toString("utf8");
    const { messages = [], tools = [] } = JSON.parse(body);
    if (tools.length === 0 && refuseSummaries) {
      response.writeHead(400, { "content-type": "application/json" });
      response.end('{"error":{"message":"no summary today"}}');
      return;
    }
    response.writeHead(200, { "content-type": "text/event-stream" });
    if (tools.length === 0) {
      summaries += 1;
      response.end(protocolTextSse("anthropic", "Summary of the older turns."));
      return;
    }
    turns = JSON.stringify(messages).match(marker) ?? [];
    const working = step < steps.count;
    const reported = working && (step += 1) === steps.at;
    if (working) calls += 1;
    const reply = working
      ? protocolToolSse("anthropic", calls, "Bash", {
          command: `echo step ${calls}`,
        })
      : protocolTextSse("anthropic", "Answered.");
    response.end(
      reply.replace(
        '"input_tokens":1',
        `"input_tokens":${reported ? steps.tokens : inputTokens}`,
      ),
    );
  });
});

const commands = createInterface({ input: process.stdin });
commands.on("line", (line) => {
  const [command, ...values] = line.split(" ");
  if (command === "usage") inputTokens = Number(values[0]);
  if (command === "refuse") refuseSummaries = true;
  if (command === "steps") {
    const [count, at, tokens] = values.map(Number);
    steps = { count, at, tokens };
    step = 0;
  }
  process.stdout.write(
    JSON.stringify({ turns: turns.join(","), summaries }) + "\n",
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
