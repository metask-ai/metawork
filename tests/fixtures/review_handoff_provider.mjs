// A local Anthropic Messages provider for the review handoff integration
// test. "Review handoff probe N." asks for N writes, one at a time, each to
// its own file outside the Workspace (step-1.txt, step-2.txt, ...), then
// ends the turn. "Review handoff batch." asks at once for such a write, a read
// of notes.txt in the Workspace and a second write; the request after it must
// tell the model that neither write ran, what the read found, and then what
// the user inserted. Every other request gets one short reply.
import { createServer } from "node:http";
import { join } from "node:path";
import { protocolTextSse, protocolToolSse } from "./provider_protocol.mjs";

const [outsideDirectory] = process.argv.slice(2);

function text(content) {
  return typeof content === "string"
    ? content
    : content
        .filter((part) => part.type === "text")
        .map((part) => part.text ?? "")
        .join("\n");
}

const batch = [
  {
    name: "Write",
    input: {
      file_path: join(outsideDirectory, "step-1.txt"),
      content: "step 1",
    },
  },
  { name: "Read", input: { file_path: "notes.txt" } },
  {
    name: "Write",
    input: {
      file_path: join(outsideDirectory, "step-2.txt"),
      content: "step 2",
    },
  },
];

function batchSse() {
  return [
    {
      type: "message_start",
      message: {
        id: "batch",
        role: "assistant",
        model: "fixture",
        usage: { input_tokens: 1, output_tokens: 0 },
      },
    },
    ...batch.flatMap(({ name, input }, index) => [
      {
        type: "content_block_start",
        index,
        content_block: {
          type: "tool_use",
          id: `batch_${index}`,
          name,
          input: {},
        },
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
  ]
    .map((event) => `data: ${JSON.stringify(event)}\n\n`)
    .join("");
}

// What the model reads after the batch: each write reported as not run and
// not declined, the read done, then the inserted message.
function checkAfterBatch(messages) {
  const after = messages.slice(
    messages.findLastIndex((message) => message.role === "assistant") + 1,
  );
  const parts = after.flatMap((message) =>
    typeof message.content === "string"
      ? [{ type: "text", text: message.content }]
      : message.content,
  );
  const result = (index) =>
    JSON.stringify(
      parts.find((part) => part.tool_use_id === `batch_${index}`)?.content,
    );
  for (const index of [0, 2])
    if (!/did not run.*did not decline/.test(result(index)))
      throw new Error(`write ${index} reads ${result(index)}`);
  if (!result(1).includes("kept notes"))
    throw new Error(`the read says ${result(1)}`);
  const last = parts.at(-1);
  if (last.type !== "text" || !last.text.includes("never mind, leave it"))
    throw new Error(`the turn ends with ${JSON.stringify(last)}`);
}

const server = createServer((request, response) => {
  const chunks = [];
  request.on("data", (chunk) => chunks.push(chunk));
  request.on("end", () => {
    try {
      const payload = JSON.parse(Buffer.concat(chunks).toString("utf8"));
      const messages = payload.messages ?? [];
      const batched = messages.findLastIndex((message) =>
        text(message.content).includes("Review handoff batch."),
      );
      if (batched >= 0) {
        const asked = messages.length > batched + 1;
        if (asked) checkAfterBatch(messages);
        response.writeHead(200, { "content-type": "text/event-stream" });
        response.end(
          asked ? protocolTextSse("anthropic", "Left it.") : batchSse(),
        );
        return;
      }
      // The user's own words, not a tool result: where this turn began.
      const start = messages.findLastIndex(
        (message) => message.role === "user" && text(message.content),
      );
      const probe = /Review handoff probe (\d+)\./.exec(
        start < 0 ? "" : text(messages[start].content),
      );
      const done = messages
        .slice(start + 1)
        .filter((message) => message.role === "assistant")
        .flatMap((message) =>
          Array.isArray(message.content) ? message.content : [],
        )
        .filter((part) => part.type === "tool_use").length;
      response.writeHead(200, { "content-type": "text/event-stream" });
      if (!probe || done >= Number(probe[1])) {
        response.end(protocolTextSse("anthropic", "Done."));
        return;
      }
      const step = done + 1;
      response.end(
        protocolToolSse("anthropic", messages.length, "Write", {
          file_path: join(outsideDirectory, `step-${step}.txt`),
          content: `step ${step}`,
        }),
      );
    } catch (error) {
      // A broken fixture must fail the test, rather than trigger retries.
      response.writeHead(400, { "content-type": "application/json" });
      response.end(
        JSON.stringify({
          type: "error",
          error: {
            type: "invalid_request_error",
            message: `Review handoff fixture failed: ${error.message}`,
          },
        }),
      );
    }
  });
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
