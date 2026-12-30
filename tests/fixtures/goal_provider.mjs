// A local Anthropic Messages provider for the goal test. A turn AgentCore
// begins toward the goal uses one tool while `tools <count>` lasts, and none
// after that. A message that says "Deny me" asks to write a file, and one that
// says "Background" leaves a command running; any other is answered at once.
// Between `hold` and `release` no turn toward the goal is answered, and
// `arrived` is answered once one is held. Each line on stdin is answered with a
// line saying what was asked so far.
import { createServer } from "node:http";
import { createInterface } from "node:readline";
import { protocolTextSse, protocolToolSse } from "./provider_protocol.mjs";

const parts = (content) =>
  typeof content === "string" ? [{ type: "text", text: content }] : content;

let tools = 0;
let rounds = 0;
let messages = 0;
let objective = "";
let calls = 0;
let held = null;
let awaited = false;

const report = () =>
  process.stdout.write(JSON.stringify({ rounds, messages, objective }) + "\n");

const server = createServer((request, response) => {
  const chunks = [];
  request.on("data", (chunk) => chunks.push(chunk));
  request.on("end", () => {
    const body = JSON.parse(Buffer.concat(chunks).toString("utf8"));
    const last = parts((body.messages ?? []).at(-1)?.content ?? "");
    const call = (tool, input) =>
      protocolToolSse("anthropic", (calls += 1), tool, input);
    const said = last.map((part) => part.text ?? "").join("\n");
    const goal = said.match(/active goal\.\n<objective>\n([\s\S]*?)\n<\/obj/);
    let reply = protocolTextSse("anthropic", "Answered.");
    if (last.some((part) => part.type === "tool_result")) {
      // The turn ends once its tool has answered.
    } else if (goal) {
      rounds += 1;
      objective = goal[1];
      if (tools > 0) {
        tools -= 1;
        reply = call("Bash", { command: "echo ran >> count.txt" });
      }
    } else {
      messages += 1;
      if (said.includes("Deny me"))
        reply = call("Bash", { command: "echo ran >> count.txt" });
      if (said.includes("Background"))
        reply = call("Bash", { command: "sleep 30", run_in_background: true });
    }
    const answer = () => {
      response.writeHead(200, { "content-type": "text/event-stream" });
      response.end(reply);
    };
    if (goal && held) {
      held.push(answer);
      if (awaited) report();
      awaited = false;
    } else answer();
  });
});

const commands = createInterface({ input: process.stdin });
commands.on("line", (line) => {
  const [command, value] = line.split(" ");
  if (command === "tools") tools = Number(value);
  if (command === "hold") held = [];
  if (command === "release") {
    for (const answer of held ?? []) answer();
    held = null;
  }
  if (command === "arrived" && !held?.length) awaited = true;
  else report();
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
