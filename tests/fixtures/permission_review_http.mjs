import { createServer } from "node:http";

const stream = (events) =>
  events.map((event) => `data: ${JSON.stringify(event)}\n\n`).join("");

// Synthetic requests only. No model service, credentials or proposed tools run.
// `holding`: what the server had sent on the response it now holds, or -1
// while it holds none.
const state = { calls: 0, active: 0, cancelled: 0, holding: -1 };
let holder = null;
const server = createServer(async (request, response) => {
  if (request.url === "/state") {
    response.end(JSON.stringify(state));
    return;
  }
  try {
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    const body = JSON.parse(Buffer.concat(chunks));
    if (
      request.url !== "/v1/messages" ||
      request.method !== "POST" ||
      request.headers["x-api-key"] !== "synthetic-review-key" ||
      body.model !== "fixture-review" ||
      body.max_tokens !== Number(process.argv[2]) ||
      body.tools !== undefined
    )
      throw Error("unexpected request");
    const mode = JSON.parse(body.messages[0].content).evidence.user_intent;
    state.calls++;
    state.active++;
    response.once("close", () => {
      state.active--;
      if (mode === "hold" || mode === "partial-hold") state.cancelled++;
      if (holder === response) {
        holder = null;
        state.holding = -1;
      }
    });
    if (mode === "hold") {
      holder = response;
      state.holding = 0;
      return;
    }
    if (mode === "partial-hold") {
      const before = response.socket.bytesWritten;
      response.writeHead(200, { "content-type": "text/event-stream" });
      const half = stream([{ type: "message_start", message: {} }]);
      response.write(half, () => {
        if (response.destroyed) return;
        holder = response;
        state.holding = response.socket.bytesWritten - before;
      });
      return;
    }
    if (mode === "reject-503") {
      response.writeHead(503, { "content-type": "application/json" });
      response.end('{"error":{"type":"overloaded_error"}}');
      return;
    }
    const text = '{"decision":"allow_once","reason":"synthetic local request"}';
    const parts =
      mode === "split-json"
        ? [text.slice(0, 17), text.slice(17)]
        : [mode === "invalid-json" ? text.slice(0, -1) : text];
    response.writeHead(200, { "content-type": "text/event-stream" });
    response.end(
      stream([
        {
          type: "content_block_start",
          index: 0,
          content_block: { type: "text", text: "" },
        },
        ...parts.map((part) => ({
          type: "content_block_delta",
          index: 0,
          delta: { type: "text_delta", text: part },
        })),
        {
          type: "message_delta",
          delta: { stop_reason: "end_turn" },
          usage: { input_tokens: 3, output_tokens: 8 },
        },
      ]),
    );
  } catch {
    response.writeHead(400);
    response.end();
  }
});
server.listen(0, "127.0.0.1", () => {
  const base = `http://127.0.0.1:${server.address().port}`;
  process.stdout.write(`${JSON.stringify({ base })}\n`);
});
