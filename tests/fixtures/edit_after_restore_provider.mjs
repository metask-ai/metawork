// A local Anthropic Messages provider for the edit-after-restore test. It
// answers every turn with one short reply and reports whatever input usage
// the test last asked for, which is what Core decides a compaction by. After
// `steps <count> <at> <tokens>` the next turn first makes that many Bash
// calls, and only the call numbered <at> reports <tokens>. After
// `write <path>` the next turn first makes one Write call for that path, and
// after `call <tool> <input>` one of the tool whose name is or begins with that,
// followed by one for each `then <tool> <input>` said after it.
// Between `cut` and `mend` the connection breaks in the middle of every answer
// that is no tool call. After `half` the next such answer stops in its middle,
// and no more of it comes. After `refuse summaries` a summary is answered with an
// error, and between `fail` and `answer` so is every turn. After `hold` a turn
// is reported at once and answered only by `release`; after `hold <count>` that
// many are answered first.
// Each line on stdin is answered with one line: the turns the last turn
// request carried, in order, and how many summaries were asked for so far.
// `request` is also told which turns the summary in that request was made of.
// A summary names them as #01, which is not the way a turn is said. `carried
// <text>` is answered with whether the last turn request held it, and whether
// the result of a tool did, and `offered <tool>` with whether it could call one
// whose name begins with that.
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
let calling = [];
let cutting = false;
let halving = false;
let turns = [];
let summaries = 0;
let summarized = [];
let held = null;
let free = 0;
let refuseSummaries = false;
let failing = false;
let last = {};
const textOf = (content) =>
  typeof content === "string"
    ? content
    : (content ?? []).map((part) => part.text ?? "").join("\n");
const resultsOf = ({ messages = [] }) =>
  messages
    .flatMap(({ content }) => (Array.isArray(content) ? content : []))
    .filter((part) => part.type === "tool_result" && part.is_error !== true)
    .map((part) => textOf(part.content));

const server = createServer((request, response) => {
  const chunks = [];
  request.on("data", (chunk) => chunks.push(chunk));
  request.on("end", () => {
    const body = Buffer.concat(chunks).toString("utf8");
    const payload = JSON.parse(body);
    const { messages = [], tools = [] } = payload;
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
    const next = calling[0];
    const tool =
      next &&
      (tools.find(({ name }) => name === next.tool) ??
        tools.find(({ name }) => name.startsWith(next.tool)));
    if (tools.length !== 0 && next && !tool) {
      response.writeHead(400, { "content-type": "application/json" });
      response.end('{"error":{"message":"that tool was not offered"}}');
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
    last = payload;
    const carried = JSON.stringify(messages);
    turns = carried.match(marker) ?? [];
    summarized = summaryOf(carried);
    const working = step < steps.count;
    const reported = working && (step += 1) === steps.at;
    const file_path = working ? null : writing;
    if (file_path !== null) writing = null;
    const called = working || file_path !== null ? undefined : calling.shift();
    if (working || file_path !== null || called) calls += 1;
    else if (cutting || halving) {
      const partly = protocolTextSse("anthropic", "Partly answered");
      response.write(
        partly.slice(0, partly.indexOf("event: content_block_stop")),
      );
      if (cutting) setImmediate(() => response.destroy());
      halving = false;
      return;
    }
    const reply = working
      ? protocolToolSse("anthropic", calls, "Bash", {
          command: `echo step ${calls}`,
        })
      : file_path !== null
        ? protocolToolSse("anthropic", calls, "Write", {
            file_path,
            content: `step ${calls}`,
          })
        : called
          ? protocolToolSse("anthropic", calls, tool.name, called.input)
          : protocolTextSse("anthropic", "Answered.");
    const answer = () =>
      response.end(
        reply.replace(
          '"input_tokens":1',
          `"input_tokens":${reported ? steps.tokens : inputTokens}`,
        ),
      );
    if (held && free === 0) held.push(answer);
    else {
      if (held) free -= 1;
      answer();
    }
  });
});

const commands = createInterface({ input: process.stdin });
commands.on("line", (line) => {
  const [command, ...values] = line.split(" ");
  if (command === "usage") inputTokens = Number(values[0]);
  if (command === "hold") {
    held = [];
    free = Number(values[0] ?? 0);
  }
  if (command === "release") {
    for (const answer of held ?? []) answer();
    held = null;
  }
  if (command === "refuse") refuseSummaries = true;
  if (command === "write") writing = line.slice("write ".length);
  if (command === "call") calling = [];
  if (command === "call" || command === "then")
    calling.push({
      tool: values[0],
      input: JSON.parse(line.slice(`${command} ${values[0]} `.length)),
    });
  if (command === "cut") cutting = true;
  if (command === "mend") cutting = false;
  if (command === "half") halving = true;
  if (command === "carried") {
    const text = line.slice("carried ".length);
    process.stdout.write(
      JSON.stringify({
        anywhere: JSON.stringify(last).includes(
          JSON.stringify(text).slice(1, -1),
        ),
        result: resultsOf(last).some((result) => result.includes(text)),
      }) + "\n",
    );
    return;
  }
  if (command === "offered") {
    process.stdout.write(
      `${(last.tools ?? []).some(({ name }) => name.startsWith(values[0]))}\n`,
    );
    return;
  }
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
