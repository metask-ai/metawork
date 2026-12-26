// A local Anthropic Messages provider for the edit-after-restore test. It
// answers every turn with one short reply and reports whatever input usage
// the test last asked for, which is what Core decides a compaction by. After
// `steps <count> <at> <tokens>` the next turn first makes that many Bash
// calls, and only the call numbered <at> reports <tokens>. After
// `write <path>` the next turn first makes one Write call for that path. After
// `refuse summaries` a summary is answered with an error, and between `fail`
// and `answer` so is every turn. After `hold` a turn is reported at once and
// answered only by `release`.
// Each line on stdin is answered with one line: the turns the last turn
// request carried, in order, and how many summaries were asked for so far.
// `request` is also told which turns the summary in that request was made of.
// A summary names them as #01, which is not the way a turn is said.
import { createServer } from "node:http";
import { createInterface } from "node:readline";
import { protocolTextSse, protocolToolSse } from "./provider_protocol.mjs";

const marker = /\b(?:Turn|Edited) \d\d\b/g;
const summaryOf = (text) => {
  const names = text.match(/Summary of the older turns\.((?: #\d\d)*)/)?.[1];
  return names?.match(/#\d\d/g) ?? [];
};
let inputTokens = 1;
let steps = { count: 0, at: 0, tokens: 0 };
let step = 0;
let calls = 0;
let writing = null;
let turns = [];
let summaries = 0;
let summarized = [];
let held = null;
let refuseSummaries = false;
let failing = false;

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
    if (tools.length !== 0 && failing) {
      response.writeHead(400, { "content-type": "application/json" });
      response.end('{"error":{"message":"no answer today"}}');
      return;
    }
    response.writeHead(200, { "content-type": "text/event-stream" });
    if (tools.length === 0) {
      summaries += 1;
      const older = JSON.stringify(messages);
      const made = [...summaryOf(older), ...(older.match(marker) ?? [])];
      const names = made.map((turn) => ` #${turn.slice(-2)}`).join("");
      response.end(
        protocolTextSse("anthropic", `Summary of the older turns.${names}`),
      );
      return;
    }
    const carried = JSON.stringify(messages);
    turns = carried.match(marker) ?? [];
    summarized = summaryOf(carried);
    const working = step < steps.count;
    const reported = working && (step += 1) === steps.at;
    const file_path = working ? null : writing;
    if (file_path !== null) writing = null;
    if (working || file_path !== null) calls += 1;
    const reply = working
      ? protocolToolSse("anthropic", calls, "Bash", {
          command: `echo step ${calls}`,
        })
      : file_path !== null
        ? protocolToolSse("anthropic", calls, "Write", {
            file_path,
            content: `step ${calls}`,
          })
        : protocolTextSse("anthropic", "Answered.");
    const answer = () =>
      response.end(
        reply.replace(
          '"input_tokens":1',
          `"input_tokens":${reported ? steps.tokens : inputTokens}`,
        ),
      );
    if (held) held.push(answer);
    else answer();
  });
});

const commands = createInterface({ input: process.stdin });
commands.on("line", (line) => {
  const [command, ...values] = line.split(" ");
  if (command === "usage") inputTokens = Number(values[0]);
  if (command === "hold") held = [];
  if (command === "release") {
    for (const answer of held ?? []) answer();
    held = null;
  }
  if (command === "refuse") refuseSummaries = true;
  if (command === "write") writing = line.slice("write ".length);
  if (command === "fail") failing = true;
  if (command === "answer") failing = false;
  if (command === "steps") {
    const [count, at, tokens] = values.map(Number);
    steps = { count, at, tokens };
    step = 0;
  }
  process.stdout.write(
    JSON.stringify({
      turns: turns.join(","),
      summaries,
      ...(command === "request" ? { summarized: summarized.join(",") } : {}),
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
