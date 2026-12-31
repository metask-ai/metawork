import { createServer } from "node:http";
import {
  appendFileSync,
  existsSync,
  readFileSync,
  mkdirSync,
  renameSync,
  symlinkSync,
} from "node:fs";
import { dirname, join } from "node:path";
import {
  besideConversation,
  protocolTextSse,
  protocolToolSse,
} from "./provider_protocol.mjs";

// One listener, two independent protocols. Only synthetic credentials are accepted.
const [tracePath, mode = "success", imageReadLimit] = process.argv.slice(2);
if (mode === "output-junction") {
  const outside = join(dirname(tracePath), "outside");
  mkdirSync(outside);
  symlinkSync(
    outside,
    join(dirname(tracePath), "generated-images"),
    "junction",
  );
}
if (mode === "output-root-junction") {
  const base = dirname(tracePath);
  const outside = join(base, "outside");
  mkdirSync(join(outside, "nested"), { recursive: true });
  renameSync(join(base, "redirect"), join(base, "original"));
  symlinkSync(outside, join(base, "redirect"), "junction");
}
let png = readFileSync(
  new URL(
    `../../src/agent/testdata/generated.${mode === "jpeg" ? "jpg" : mode === "webp" ? "webp" : "png"}`,
    import.meta.url,
  ),
);
if (mode === "read-large") {
  // A valid ancillary PNG chunk reaches the canonical Core raw-image ceiling.
  const size = Number(imageReadLimit);
  const data = Buffer.alloc(size - png.length - 12, 120);
  data.write("Fixture\0");
  const chunk = Buffer.alloc(data.length + 12);
  chunk.writeUInt32BE(data.length);
  chunk.write("tEXt", 4);
  data.copy(chunk, 8);
  let crc = 0xffffffff;
  for (const byte of chunk.subarray(4, -4)) {
    crc ^= byte;
    for (let bit = 0; bit < 8; bit++)
      crc = (crc >>> 1) ^ (crc & 1 ? 0xedb88320 : 0);
  }
  chunk.writeUInt32BE((crc ^ 0xffffffff) >>> 0, chunk.length - 4);
  png = Buffer.concat([png.subarray(0, -12), chunk, png.subarray(-12)]);
}
const trace = (event) =>
  appendFileSync(tracePath, `${JSON.stringify(event)}\n`);
const mp4 = mode.startsWith("video")
  ? readFileSync(new URL("./generated-video.mp4", import.meta.url))
  : null;
const mp3 = mode.startsWith("audio")
  ? readFileSync(new URL("./generated-audio.mp3", import.meta.url))
  : null;
let active = 0;
let imageCalls = 0;
let dialogueCalls = 0;
let videoPolls = 0;
let videosCreated = 0;
let pictureDownloads = 0;
// Where a "picture" mode's answer says its picture is: the test's transport
// brings the made-up HTTPS origin here.
const picturePath = "/out/a.png?Expires=1&Signature=synthetic-signature";
let videoDownloads = 0;
const pending = [];
let paired = false;
// The gateway's own error answer (writeOAIError): JSON, code null.
function gatewayError(response, status, type, message) {
  response.writeHead(status, { "content-type": "application/json" });
  return response.end(
    JSON.stringify({ error: { message, type, code: null } }) + "\n",
  );
}
// An Anthropic answer that asks for one tool call, asking for `calls` of the
// same side by side.
function withParallelCalls(body, calls) {
  const events = body
    .trim()
    .split("\n\n")
    .map((line) => JSON.parse(line.slice(6)));
  const call = events.slice(1, 4);
  for (let index = 1; index < calls; index++)
    events.splice(
      1 + 3 * index,
      0,
      ...call.map((event) => ({
        ...event,
        index,
        ...(event.content_block && {
          content_block: {
            ...event.content_block,
            id: `parallel_${index + 1}`,
          },
        }),
      })),
    );
  return events.map((event) => `data: ${JSON.stringify(event)}\n\n`).join("");
}
// The whole create request, byte for byte: seedance-2.0-fast's parameters,
// lowercase resolution, an audio field only to turn the sound off.
// "video-lengths" asks for a length, a shape and no sound: first a length the
// model list rules out, then one it allows.
const askedLengths = [30, 10];
const videoCreateBody = JSON.stringify({
  model: "seedance-2.0-fast",
  input: { prompt: "A black screen" },
  parameters:
    mode === "video-lengths"
      ? {
          duration: askedLengths[1],
          resolution: "720p",
          ratio: "9:16",
          audio: false,
        }
      : { duration: 5, resolution: "720p", ratio: "16:9" },
});
// The whole audio request: the gateway refuses any field besides these.
const audioCreateBody = JSON.stringify({
  model: "seed-audio-1.5",
  generation_mode: "audio_generation",
  prompt: "One voice says hello.",
  response_format: "mp3",
});
// Where a finished audio job says its file is, on a server that is no part
// of the gateway: the test's transport brings the made-up HTTPS origin here.
const audioPath = "/out/a.mp3?Expires=1&Signature=synthetic-signature";
let audioPolls = 0;
let audioDownloads = 0;
function audioJob(request, response, body) {
  if (!mp3 || request.headers.authorization !== "Bearer synthetic-image-key")
    throw Error("audio credential or fixture mode");
  const id = "aud_fixture";
  const answer = (status, value) => {
    response.writeHead(status, { "content-type": "application/json" });
    return response.end(JSON.stringify(value));
  };
  if (request.method === "POST" && request.url === "/v1/audio/generations") {
    if (body !== audioCreateBody) throw Error(`audio payload ${body}`);
    trace({ kind: "audio_create" });
    if (mode === "audio-lost") return request.socket.destroy();
    return answer(202, { id, object: "audio.generation", status: "queued" });
  }
  if (request.method !== "GET" || body || !request.url.endsWith(`/${id}`))
    throw Error("audio read");
  trace({ kind: "audio_poll" });
  audioPolls++;
  if (mode === "audio-poll-hold" || (mode === "audio-poll" && audioPolls === 1))
    return answer(200, { id, status: "processing", files: [] });
  // A passing failure of the query itself.
  if (mode === "audio-poll" && audioPolls === 2) return answer(502, {});
  return answer(200, {
    id,
    status: "completed",
    duration_ms: 1000,
    files: [
      {
        type: "audio",
        role: "audio",
        url: `https://files.fixture.invalid${audioPath}`,
        duration_ms: 1000,
      },
    ],
  });
}
function audioFile(request, response) {
  audioDownloads++;
  trace({
    kind: "audio_download",
    method: request.method,
    // Nothing the caller holds may come along.
    credentials: Boolean(
      request.headers.authorization ||
      request.headers["proxy-authorization"] ||
      request.headers.cookie ||
      request.headers["x-api-key"],
    ),
    acceptEncoding: request.headersDistinct["accept-encoding"],
  });
  if (mode === "audio-expired") {
    response.writeHead(403);
    return response.end("<Error><Code>AccessDenied</Code></Error>");
  }
  const send = (bytes, length = bytes.length) => {
    response.writeHead(200, {
      "content-type": "application/octet-stream",
      "content-length": length,
    });
    return response.write(bytes);
  };
  if (mode === "audio-page") {
    send(Buffer.from("<html>Not the file</html>"));
    return response.end();
  }
  // Said to be past the limit, and never sent.
  if (mode === "audio-large") return send(mp3, 65 * 1024 * 1024);
  const half = mp3.subarray(0, mp3.length >> 1);
  if (mode === "audio-broken" && audioDownloads === 1) {
    send(half, mp3.length);
    return setTimeout(() => request.socket.destroy(), 20);
  }
  if (mode === "audio-hold") {
    response.on("close", () => trace({ kind: "audio_closed" }));
    return send(half, mp3.length);
  }
  send(mp3);
  return response.end();
}
function image(response) {
  response.writeHead(200, { "content-type": "application/json" });
  response.end(
    JSON.stringify({
      data: [
        {
          b64_json: png.toString("base64"),
          path: "../../escape.png",
          filename: "server-controlled.png",
        },
      ],
    }),
  );
}
// The picture's own server, no part of the gateway.
function picture(request, response) {
  pictureDownloads++;
  trace({
    kind: "picture_download",
    method: request.method,
    // Nothing the caller holds may come along.
    credentials: Boolean(
      request.headers.authorization ||
      request.headers["proxy-authorization"] ||
      request.headers.cookie ||
      request.headers["x-api-key"],
    ),
    acceptEncoding: request.headersDistinct["accept-encoding"],
  });
  if (mode === "picture-missing") {
    response.writeHead(404);
    return response.end("<Error><Code>NoSuchKey</Code></Error>");
  }
  if (mode === "picture-redirect") {
    response.writeHead(302, {
      location: `http://127.0.0.1:${server.address().port}/forbidden`,
    });
    return response.end();
  }
  response.writeHead(200, {
    "content-type": "image/png",
    "content-length": png.length,
  });
  const half = png.subarray(0, png.length >> 1);
  if (mode === "picture-broken" && pictureDownloads === 1)
    return response.write(half, () => request.socket.destroy());
  if (mode === "picture-hold") {
    response.on("close", () => trace({ kind: "picture_closed" }));
    return response.write(half);
  }
  response.end(png);
}
const server = createServer(async (request, response) => {
  try {
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    if (request.url === picturePath) return picture(request, response);
    if (request.url === audioPath) return audioFile(request, response);
    if (request.url.startsWith("/v1/audio/generations"))
      return audioJob(request, response, Buffer.concat(chunks).toString());
    if (request.url === "/v1/videos" || request.url.startsWith("/v1/videos/")) {
      const videoAcceptEncoding = request.headersDistinct["accept-encoding"];
      const videoToken =
        mode.startsWith("video-product") && request.method === "GET"
          ? "synthetic-image-key-b"
          : "synthetic-image-key";
      if (!mp4 || request.headers.authorization !== `Bearer ${videoToken}`)
        throw Error("video credential or fixture mode");
      const [, second = ""] =
        /^\/v1\/videos\/video_fixture(_2)?(?:\/|$)/.exec(request.url) ?? [];
      const id = `video_fixture${second}`;
      if (request.method === "POST" && request.url === "/v1/videos") {
        const video = Buffer.concat(chunks).toString();
        if (video !== videoCreateBody) throw Error(`video payload ${video}`);
        trace({ kind: "video_create", videoAcceptEncoding });
        if (mode === "video-hold") {
          setTimeout(() => response.destroy(), 10_000).unref();
          return;
        }
        if (mode === "video-repeat") return request.socket.destroy();
        response.writeHead(200, { "content-type": "application/json" });
        const created =
          mode === "video-product-pair" && videosCreated++ ? `${id}_2` : id;
        return response.end(
          JSON.stringify({ task_id: created, status: "queued" }),
        );
      }
      if (request.method !== "GET" || chunks.length)
        throw Error("video read method");
      if (request.url === `/v1/videos/${id}`) {
        trace({ kind: "video_poll", videoAcceptEncoding });
        videoPolls++;
        if (mode === "video-repeat-poll-missing") {
          response.writeHead(404);
          return response.end();
        }
        if (mode === "video-poll-connection" && videoPolls === 1)
          return request.socket.destroy();
        if (mode === "video-poll-retry") {
          if (videoPolls <= 2) {
            response.writeHead(videoPolls === 1 ? 429 : 502);
            return response.end();
          }
        }
        if (mode === "video-poll-backoff") {
          response.writeHead(429);
          return response.end();
        }
        response.writeHead(200, { "content-type": "application/json" });
        // The second of two is not made before the test says so.
        if (second && !existsSync(join(dirname(tracePath), "second-video")))
          return response.end(JSON.stringify({ id, status: "in_progress" }));
        return response.end(
          JSON.stringify({
            id,
            status: "completed",
            metadata: { url: "https://ignored.invalid/clip.mp4" },
            ...(mode === "video-lengths" && { seconds: 10.04, ratio: "9:16" }),
          }),
        );
      }
      if (request.url !== `/v1/videos/${id}/content`)
        throw Error("video read path");
      trace({ kind: "video_download", videoAcceptEncoding });
      videoDownloads++;
      // A job the gateway reports complete before it can serve the video.
      if (mode === "video-download-not-ready" && videoDownloads <= 2)
        return gatewayError(
          response,
          409,
          "invalid_request_error",
          "video is not ready",
        );
      if (mode === "video-download-missing")
        return gatewayError(
          response,
          404,
          "invalid_request_error",
          "video task not found",
        );
      if (mode === "video-repeat-download-reset") {
        const marker = join(dirname(tracePath), "reset-video-download");
        const socket = request.socket;
        const reset = setInterval(() => {
          if (!existsSync(marker)) return;
          clearInterval(reset);
          trace({ kind: "video_reset" });
          socket.resetAndDestroy();
        }, 10);
        const timeout = setTimeout(() => response.destroy(), 5000);
        response.on("close", () => {
          clearTimeout(timeout);
          clearInterval(reset);
        });
        response.writeHead(200, {
          "content-type": "video/mp4",
          "content-length": mp4.length,
        });
        return response.write(mp4.subarray(0, 64));
      }
      if (mode === "video-download-failed")
        return gatewayError(
          response,
          502,
          "server_error",
          "upstream video fetch failed",
        );
      if (mode === "video-download-short") {
        response.writeHead(200, {
          "content-type": "video/mp4",
          "content-length": mp4.length + 1024,
          connection: "close",
        });
        return response.end(mp4);
      }
      if (mode === "video-download-hold") {
        response.writeHead(200, { "content-type": "video/mp4" });
        response.write(mp4);
        response.write(Buffer.alloc(128 * 1024));
        setTimeout(() => response.destroy(), 10_000).unref();
        return;
      }
      response.writeHead(200, {
        "content-type": "video/mp4",
        "content-length": mp4.length,
      });
      return response.end(mp4);
    }
    const payload = JSON.parse(Buffer.concat(chunks));
    if (request.method !== "POST") throw Error("unexpected method");
    if (request.url === "/v1/images/generations") {
      if (
        request.headers.authorization !==
        (mode === "rotated"
          ? "Bearer synthetic-image-key-b"
          : "Bearer synthetic-image-key")
      )
        throw Error("image credential");
      if (
        !["fixture-image", "qwen-image-3.0-pro"].includes(payload.model) ||
        payload.n !== 1 ||
        payload.response_format !== "url" ||
        typeof payload.prompt !== "string"
      )
        throw Error("image payload");
      active++;
      imageCalls++;
      trace({
        kind: "image",
        method: request.method,
        path: request.url,
        // The start of each picture says which one it is.
        payload: payload.images
          ? {
              ...payload,
              images: payload.images.map((url) => url.slice(0, 64)),
            }
          : payload,
        credentialMatched: true,
        active,
        imageCalls,
      });
      response.on("close", () => {
        active--;
        trace({ kind: "image_closed", active });
      });
      if (mode === "hold") return;
      if (mode === "deadline-mixed" && imageCalls === 1) return;
      // A request after the first pair, which waited for its memory, is
      // answered at once.
      if (mode === "concurrent-quota" && paired) return image(response);
      if (["concurrent", "concurrent-quota", "cross-session"].includes(mode)) {
        pending.push(response);
        if (pending.length === 2) {
          paired = true;
          pending.splice(0).forEach(image);
        }
        return;
      }
      if (mode === "drop-first" && imageCalls === 1)
        return request.socket.destroy();
      if (mode === "reject") {
        response.writeHead(403);
        return response.end("synthetic-image-key");
      }
      const rejection = {
        "reject-401": 401,
        "reject-429": 429,
        "reject-503": 503,
      }[mode];
      if (rejection) {
        trace({ kind: "image_rejected", status: rejection });
        response.writeHead(rejection, { "retry-after": "1" });
        return response.end("synthetic-image-key");
      }
      if (mode === "redirect") {
        response.writeHead(302, {
          location: `http://127.0.0.1:${server.address().port}/forbidden`,
        });
        return response.end();
      }
      if (mode === "url")
        return response.end(
          JSON.stringify({
            data: [
              { url: `http://127.0.0.1:${server.address().port}/forbidden` },
            ],
          }),
        );
      if (mode.startsWith("picture")) {
        const url = {
          "picture-data": `data:image/png;base64,${png.toString("base64")}`,
          "picture-http": `http://pictures.fixture.invalid${picturePath}`,
        }[mode];
        response.writeHead(200, { "content-type": "application/json" });
        return response.end(
          JSON.stringify({
            data: [
              {
                b64_json: "",
                url: url ?? `https://pictures.fixture.invalid${picturePath}`,
              },
            ],
          }),
        );
      }
      if (mode === "bad-json") return response.end("{");
      if (mode === "bad-base64")
        return response.end(JSON.stringify({ data: [{ b64_json: "!!!" }] }));
      if (mode === "oversized") return response.end("x".repeat(140 * 1024));
      return image(response);
    }
    // A Session from before PresentFiles calls DeliverFile once; the same
    // conversation, restored under PresentFiles, then only answers. Either
    // protocol carries the earlier call in its history.
    if (mode === "present-legacy-name") {
      const protocol =
        request.url === "/v1/chat/completions"
          ? "chat"
          : request.url === "/v1/messages"
            ? "anthropic"
            : null;
      if (!protocol) throw Error("unexpected target");
      const offered = (payload.tools ?? []).map(
        (tool) => tool.function?.name ?? tool.name,
      );
      const history = payload.messages.flatMap((message) =>
        protocol === "chat"
          ? (message.tool_calls ?? []).map((call) => call.function.name)
          : Array.isArray(message.content)
            ? message.content
                .filter((part) => part.type === "tool_use")
                .map((part) => part.name)
            : [],
      );
      const resultCount = payload.messages.flatMap((message) =>
        protocol === "chat"
          ? message.role === "tool"
            ? [message]
            : []
          : Array.isArray(message.content)
            ? message.content.filter((part) => part.type === "tool_result")
            : [],
      ).length;
      trace({
        kind: "present-legacy",
        protocol,
        offered,
        offered_legacy: offered.includes("DeliverFile"),
        history,
        results: resultCount,
      });
      response.writeHead(200, { "content-type": "text/event-stream" });
      return response.end(
        offered.includes("DeliverFile") && !history.length
          ? protocolToolSse(protocol, payload.messages.length, "DeliverFile", {
              path: "result.docx",
            })
          : protocolTextSse(protocol, "legacy presentation fixture completed"),
      );
    }
    if (request.url !== "/v1/messages") throw Error("unexpected target");
    // Two identical path-less Reads in one turn, as a model sent them in
    // 0.3.9: each asks for permission with the same name and arguments.
    if (mode === "identical-reads") {
      const blocks = payload.messages.flatMap((m) =>
        typeof m.content === "string"
          ? [{ type: "text", text: m.content }]
          : m.content,
      );
      const results = blocks.filter((p) => p.type === "tool_result");
      trace({
        kind: "dialogue_request",
        stream: payload.stream === true,
        reads: blocks.filter((p) => p.type === "tool_use" && p.name === "Read")
          .length,
        results: results.map((result) => ({
          id: result.tool_use_id,
          is_error: result.is_error === true,
          text: (typeof result.content === "string"
            ? result.content
            : (result.content ?? [])
                .filter((p) => p.type === "text")
                .map((p) => p.text)
                .join("")
          ).slice(0, 200),
        })),
      });
      response.writeHead(200, { "content-type": "text/event-stream" });
      if (besideConversation(payload))
        return response.end(protocolTextSse("anthropic", "Fixture title"));
      if (results.length !== 0 || blocks.some((p) => p.type === "tool_use"))
        return response.end(protocolTextSse("anthropic", "Reads answered."));
      const reads = ["identical_read_1", "identical_read_2"].flatMap(
        (id, index) => [
          {
            type: "content_block_start",
            index,
            content_block: { type: "tool_use", id, name: "Read", input: {} },
          },
          {
            type: "content_block_delta",
            index,
            delta: { type: "input_json_delta", partial_json: "{}" },
          },
          { type: "content_block_stop", index },
        ],
      );
      return response.end(
        [
          {
            type: "message_start",
            message: {
              id: "identical_reads",
              role: "assistant",
              model: "fixture",
              usage: { input_tokens: 1, output_tokens: 0 },
            },
          },
          ...reads,
          {
            type: "message_delta",
            delta: { stop_reason: "tool_use" },
            usage: { output_tokens: 1 },
          },
          { type: "message_stop" },
        ]
          .map((event) => `data: ${JSON.stringify(event)}\n\n`)
          .join(""),
      );
    }
    if (
      mode === "attachment-formats" ||
      mode === "image-rejected" ||
      mode === "tool-image-rejected"
    ) {
      // Each image part's declared media type next to the format its own
      // leading bytes show, the check AgentCore makes before sending it.
      const sniff = (bytes) =>
        bytes.subarray(0, 8).equals(Buffer.from("89504e470d0a1a0a", "hex"))
          ? "image/png"
          : bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff
            ? "image/jpeg"
            : bytes.subarray(0, 4).toString("latin1") === "RIFF" &&
                bytes.subarray(8, 12).toString("latin1") === "WEBP"
              ? "image/webp"
              : /^GIF8[79]a/.test(bytes.subarray(0, 6).toString("latin1"))
                ? "image/gif"
                : "unknown";
      const messageBlocks = payload.messages.flatMap((m) =>
        typeof m.content === "string"
          ? [{ type: "text", text: m.content }]
          : m.content,
      );
      // A tool result's own content, an image a Read returned included.
      const blocks = messageBlocks.flatMap((p) =>
        p.type !== "tool_result"
          ? [p]
          : typeof p.content === "string"
            ? [{ type: "text", text: p.content }]
            : (p.content ?? []),
      );
      const images = blocks.filter((p) => p.type === "image");
      const texts = blocks.filter((p) => p.type === "text").map((p) => p.text);
      if (
        mode === "tool-image-rejected" &&
        !besideConversation(payload) &&
        !messageBlocks.some((p) => p.type === "tool_use")
      ) {
        trace({ kind: "dialogue_request", images: images.length });
        response.writeHead(200, { "content-type": "text/event-stream" });
        return response.end(
          protocolToolSse("anthropic", payload.messages.length, "Read", {
            file_path: join(dirname(tracePath), "page.png"),
          }),
        );
      }
      for (const image of images) {
        const bytes = Buffer.from(image.source?.data ?? "", "base64");
        trace({
          kind: "image_part",
          media_type: image.source?.media_type,
          sniffed: sniff(bytes),
          bytes: bytes.length,
        });
      }
      if (
        (mode === "image-rejected" || mode === "tool-image-rejected") &&
        images.length !== 0
      ) {
        trace({ kind: "image_rejected" });
        response.writeHead(400, { "content-type": "application/json" });
        return response.end(
          JSON.stringify({
            type: "error",
            error: {
              type: "invalid_request_error",
              message:
                "The request failed because the image format is not supported by the API.",
            },
          }),
        );
      }
      // The notes AgentCore puts in place of an image the provider rejected:
      // one in the user's message, one in a tool's result.
      trace({
        kind: "dialogue_request",
        images: images.length,
        removed_image_notes: texts.filter((t) =>
          t.startsWith(
            "[The provider rejected an image attached to this message",
          ),
        ).length,
        removed_tool_image_notes: texts.filter((t) =>
          t.startsWith("[The provider rejected the image this tool returned"),
        ).length,
      });
      response.writeHead(200, { "content-type": "text/event-stream" });
      if (besideConversation(payload))
        return response.end(protocolTextSse("anthropic", "Fixture title"));
      return response.end(protocolTextSse("anthropic", "Images received."));
    }
    if (mode === "read-office") {
      const blocks = payload.messages.flatMap((m) =>
        typeof m.content === "string"
          ? [{ type: "text", text: m.content }]
          : m.content,
      );
      const references = blocks
        .filter((p) => p.type === "text")
        .flatMap((p) =>
          [...p.text.matchAll(/file_path=("(?:[^"\\]|\\.)*")/g)].map((m) =>
            JSON.parse(m[1]),
          ),
        );
      const path = references.at(-1);
      const format = path?.split(".").at(-1);
      // One check per page, in reading order.
      const expected = {
        docx: [
          (page) =>
            JSON.stringify(page.outline) ===
              '{"paragraphs":2,"tables":1,"headings":[]}' &&
            JSON.stringify(page.items) === '[{"p":1,"t":"表前"}]',
          (page) =>
            JSON.stringify(page.items) ===
            '[{"p":2,"table":1,"r":1,"cells":["表内"]}]',
        ],
        xlsx: [
          (page) =>
            JSON.stringify(page.sheets) ===
              '[{"name":"数据","range":"B3:G3","rows":1}]' &&
            JSON.stringify(page.blocks) ===
              '[{"sheet":"数据","rows":[{"r":3,"B":"A&B","E":{"f":"1+1","v":"2"},"F":{"f":"E3+1"},"G":"inline"}]}]',
        ],
        pptx: [
          (page) =>
            page.slideCount === 2 &&
            JSON.stringify(page.slides) === '[{"slide":1,"text":["首页"]}]',
          (page) =>
            JSON.stringify(page.slides) === '[{"slide":2,"text":["末页"]}]',
        ],
      }[format];
      if (!expected || !payload.tools.some((t) => t.name === "ReadOffice"))
        throw Error("missing Office attachment or tool");
      const uses = blocks.filter(
        (p) =>
          p.type === "tool_use" &&
          p.name === "ReadOffice" &&
          p.input.path === path,
      );
      let args = { path, limit: 1 };
      if (uses.length) {
        const returned = blocks.findLast(
          (p) => p.type === "tool_result" && p.tool_use_id === uses.at(-1).id,
        );
        const body =
          typeof returned?.content === "string"
            ? returned.content
            : returned?.content?.[0]?.text;
        const page = JSON.parse(body);
        if (
          page.status !== "ok" ||
          page.format !== format ||
          !expected[uses.length - 1](page)
        )
          throw Error("unexpected Office page: " + body);
        if (uses.length === expected.length) {
          if (page.nextCursor !== null) throw Error("nonterminal last page");
          trace({ kind: "office_pages_verified", format, pages: uses.length });
          response.writeHead(200, { "content-type": "text/event-stream" });
          return response.end(protocolTextSse("anthropic", "Read all pages."));
        }
        if (!page.nextCursor) throw Error("missing page cursor");
        args.cursor = page.nextCursor;
      }
      response.writeHead(200, { "content-type": "text/event-stream" });
      return response.end(
        protocolToolSse(
          "anthropic",
          payload.messages.length,
          "ReadOffice",
          args,
        ),
      );
    }
    if (mode === "office-restore") {
      // A checkpoint taken under an earlier ReadOffice declaration, then
      // restored: phase 1 reads two pages, phase 2 uses the current
      // arguments, an out-of-range limit, the phase 1 cursor and a
      // recorded-style call.
      const messages = payload.messages;
      const flat = messages.flatMap((m) =>
        typeof m.content === "string"
          ? [{ type: "text", text: m.content }]
          : m.content,
      );
      const boundary = messages.findLastIndex(
        (m) =>
          m.role === "user" &&
          (typeof m.content === "string" ||
            m.content.some((p) => p.type === "text")),
      );
      const turn = JSON.stringify(messages[boundary]);
      const phase = turn.includes("OFFICE PHASE1")
        ? "phase1"
        : turn.includes("OFFICE PHASE2")
          ? "phase2"
          : turn.includes("Write the checkpoint fixture.")
            ? "write"
            : "other";
      const turnUses = messages
        .slice(boundary)
        .flatMap((m) => (Array.isArray(m.content) ? m.content : []))
        .filter((p) => p.type === "tool_use");
      const officeUses = flat.filter(
        (p) => p.type === "tool_use" && p.name === "ReadOffice",
      );
      const resultText = (r) =>
        typeof r.content === "string" ? r.content : r.content?.[0]?.text;
      const officeResults = officeUses.map((u) =>
        flat.find((p) => p.type === "tool_result" && p.tool_use_id === u.id),
      );
      const last = messages.at(-1);
      for (const r of Array.isArray(last.content) ? last.content : [])
        if (r.type === "tool_result")
          trace({
            kind: "office_result",
            phase,
            content: (resultText(r) ?? "").slice(0, 400),
          });
      const office = payload.tools.find((t) => t.name === "ReadOffice");
      trace({
        kind: "office_request",
        phase,
        description: office?.description,
        historyOfficeInputs: officeUses.map((u) => u.input),
      });
      const cursorOf = (r) => JSON.parse(resultText(r)).nextCursor;
      const plan = {
        write: [
          {
            name: "Write",
            args: {
              file_path: join(dirname(tracePath), "checkpoint-grant.txt"),
              content: "checkpoint authority",
            },
          },
        ],
        phase1: [
          { name: "ReadOffice", args: { path: "dense.xlsx", limit: 2 } },
          {
            name: "ReadOffice",
            args: () => ({
              path: "dense.xlsx",
              cursor: cursorOf(officeResults.at(-1)),
              limit: 2,
            }),
          },
        ],
        phase2: [
          {
            name: "ReadOffice",
            args: { path: "dense.xlsx", sheet: "数据", range: "A1:B2" },
          },
          { name: "ReadOffice", args: { path: "dense.xlsx", limit: 500 } },
          {
            name: "ReadOffice",
            args: () => ({
              path: "dense.xlsx",
              cursor: cursorOf(officeResults[0]),
              limit: 2,
            }),
          },
          { name: "ReadOffice", args: { path: "dense.xlsx", limit: 2 } },
        ],
        other: [],
      }[phase];
      response.writeHead(200, { "content-type": "text/event-stream" });
      const step = plan[turnUses.length];
      if (!step)
        return response.end(protocolTextSse("anthropic", "fixture completed"));
      const args = typeof step.args === "function" ? step.args() : step.args;
      return response.end(
        protocolToolSse("anthropic", messages.length, step.name, args),
      );
    }
    if (mode === "view-image") {
      const blocks = payload.messages.flatMap((m) =>
        typeof m.content === "string"
          ? [{ type: "text", text: m.content }]
          : m.content,
      );
      const text = blocks
        .filter((p) => p.type === "text")
        .map((p) => p.text)
        .join("\n");
      const image = blocks.find((p) => p.type === "image");
      if (besideConversation(payload) && payload.model === "fixture-vision") {
        if (text === "Hold the request") {
          trace({ kind: "vision_hold" });
          response.on("close", () => trace({ kind: "vision_cancelled" }));
          return;
        }
        const general = text === "Describe the image.";
        const partial = text === "Read the heading again.";
        if (
          payload.stream !== true ||
          request.headers["x-api-key"] !== "synthetic-dialogue-key" ||
          image?.source?.media_type !== "image/png" ||
          Buffer.from(image.source.data, "base64").readUInt32BE(0) !==
            0x89504e47 ||
          !(general || partial || text === "Read the heading.") ||
          payload.thinking !== undefined ||
          payload.max_tokens !== 8192
        )
          throw Error("vision request");
        trace({ kind: general ? "vision_thinking_only" : "vision_request" });
        response.writeHead(200, { "content-type": "text/event-stream" });
        return response.end(
          [
            {
              type: "message_start",
              message: {
                usage: {
                  input_tokens: 81,
                  output_tokens: 1,
                  cache_read_input_tokens: 7,
                  cache_creation_input_tokens: 3,
                },
              },
            },
            {
              type: "content_block_start",
              index: 0,
              content_block: general
                ? { type: "thinking", thinking: "fixture reasoning" }
                : { type: "text", text: "Heading reads Orchid." },
            },
            {
              type: "message_delta",
              delta: {
                stop_reason: general || partial ? "max_tokens" : "end_turn",
              },
              usage: { output_tokens: general || partial ? 8192 : 6 },
            },
          ]
            .map((event) => `data: ${JSON.stringify(event)}\n\n`)
            .join(""),
        );
      }
      if (request.headers.authorization !== "Bearer synthetic-dialogue-key")
        throw Error("primary credential");
      response.writeHead(200, { "content-type": "text/event-stream" });
      if (payload.model === "fixture-vision") {
        if (text.includes("Inspect and wait")) {
          const path = blocks.find(
            (p) => p.type === "tool_use" && p.name === "ViewImage",
          ).input.path;
          return response.end(
            protocolToolSse("anthropic", payload.messages.length, "ViewImage", {
              path,
              question: "Hold the request",
            }),
          );
        }
        if (!text.includes("The heading is Orchid."))
          throw Error("missing first turn");
        if (text.includes("Inspect without a question")) {
          const last = payload.messages.at(-1).content;
          const result =
            Array.isArray(last) && last.find((p) => p.type === "tool_result");
          const path = blocks.find(
            (p) => p.type === "tool_use" && p.name === "ViewImage",
          ).input.path;
          if (!result)
            return response.end(
              protocolToolSse(
                "anthropic",
                payload.messages.length,
                "ViewImage",
                { path, question: null },
              ),
            );
          const answer = JSON.stringify(result.content);
          if (answer.includes("output_limit")) {
            trace({ kind: "empty_description_rejected" });
            return response.end(
              protocolToolSse(
                "anthropic",
                payload.messages.length,
                "ViewImage",
                { path, extra: true },
              ),
            );
          }
          if (
            !answer.includes("invalid_arguments") ||
            !answer.includes("nonempty string path")
          )
            throw Error("invalid arguments result " + answer);
          trace({ kind: "invalid_arguments_reported" });
          return response.end(
            protocolTextSse("anthropic", "Inspection failed."),
          );
        }
        if (image) {
          trace({ kind: "direct_image" });
        } else {
          if (!text.includes("继续")) throw Error("continuation");
          trace({ kind: "continued_history" });
        }
        return response.end(protocolTextSse("anthropic", "History preserved."));
      }
      if (text.includes("Continue without vision.")) {
        const original = payload.messages.find(
          (m) =>
            m.role === "user" &&
            JSON.stringify(m.content).includes("Direct image"),
        );
        if (
          payload.model !== "claude-sonnet-4-20250514" ||
          image ||
          !JSON.stringify(original?.content ?? "").includes(
            "[an image from an earlier message was omitted: this model does not support image input]",
          )
        )
          throw Error("text model lost the historical image placeholder");
        trace({ kind: "text_model_history" });
        return response.end(
          protocolTextSse("anthropic", "Text turn completed."),
        );
      }
      if (
        image ||
        !text.includes("这是一张图片，你无法直接查看") ||
        !payload.tools.some((t) => t.name === "ViewImage")
      )
        throw Error("unsupported primary received wrong input");
      const results = blocks.filter((p) => p.type === "tool_result");
      const result = results.at(-1);
      if (result) {
        const content =
          typeof result.content === "string"
            ? result.content
            : result.content[0].text;
        const description = JSON.parse(content);
        if (
          description.description !== "Heading reads Orchid." ||
          description.model !== "fixture-vision" ||
          description.truncated !== (results.length === 2)
        )
          throw Error("vision tool result " + JSON.stringify(result));
        if (results.length === 1) {
          const args = blocks.find(
            (p) => p.type === "tool_use" && p.name === "ViewImage",
          ).input;
          return response.end(
            protocolToolSse("anthropic", payload.messages.length, "ViewImage", {
              path: args.path,
              question: "Read the heading again.",
            }),
          );
        }
        trace({ kind: "fixture_vision_answer" });
        return response.end(
          protocolTextSse("anthropic", "The heading is Orchid."),
        );
      }
      const match = /file_path=("(?:[^"\\]|\\.)*")/.exec(text);
      if (!match) throw Error("original reference");
      return response.end(
        protocolToolSse("anthropic", payload.messages.length, "ViewImage", {
          path: JSON.parse(match[1]),
          question: "Read the heading.",
        }),
      );
    }
    const expectedDialogueKey =
      mode === "main-rotated" && dialogueCalls > 0
        ? "synthetic-dialogue-key-b"
        : "synthetic-dialogue-key";
    if (request.headers.authorization !== `Bearer ${expectedDialogueKey}`)
      throw Error("dialogue credential");
    dialogueCalls++;
    const encoded = JSON.stringify(payload);
    const explicitImageRead =
      mode === "read-large" &&
      payload.messages.some(
        (message) =>
          Array.isArray(message.content) &&
          message.content.some(
            (part) => part.type === "tool_use" && part.name === "Read",
          ),
      );
    if (
      encoded.includes("synthetic-image-key") ||
      encoded.includes("synthetic-signature") ||
      (!explicitImageRead && encoded.includes(png.toString("base64")))
    )
      throw Error("image secret/body leaked to conversation");
    const declaration = payload.tools.find(
      (tool) => tool.name === "GenerateImage",
    );
    // Checkpoint probes begin in the real, pre-image product tool set. Each
    // fresh user turn requests Write so a restored grant is observable.
    const restoreProbe = mode === "restore";
    if (
      (!declaration && !restoreProbe) ||
      (declaration &&
        (![
          '["prompt","aspect_ratio","images"]',
          // A release before it took pictures.
          restoreProbe && '["prompt","aspect_ratio"]',
        ].includes(
          JSON.stringify(Object.keys(declaration.input_schema.properties)),
        ) ||
          declaration.input_schema.additionalProperties !== false ||
          JSON.stringify(declaration.input_schema.required) !== '["prompt"]'))
    )
      throw Error("tool schema");
    const messages = payload.messages;
    const last = messages.at(-1);
    const results = Array.isArray(last.content)
      ? last.content.filter((part) => part.type === "tool_result")
      : [];
    const images = results.flatMap((result) =>
      Array.isArray(result.content)
        ? result.content.filter((part) => part.type === "image")
        : [],
    );
    for (const image of images) {
      if (
        mode !== "read-large" ||
        image.source?.media_type !== "image/png" ||
        !Buffer.from(image.source.data, "base64").equals(png)
      )
        throw Error("model image mismatch");
      trace({ kind: "model_image", bytes: png.length });
    }
    trace({
      kind: "provider",
      schema: declaration?.input_schema,
      results: images.length ? "[image result verified]" : results,
    });
    if (
      [
        "vision-service-failed",
        "vision-usage-empty",
        "vision-usage-partial",
      ].includes(mode)
    ) {
      response.writeHead(200, { "content-type": "text/event-stream" });
      if (!results.length)
        return response.end(
          protocolToolSse("anthropic", messages.length, "ViewImage", {
            path: "fixture.png",
          }),
        );
      const [result] = results;
      const body = JSON.parse(result.content);
      if (mode === "vision-service-failed") {
        if (
          !result.is_error ||
          JSON.parse(body.error.detail).status !== "service_failed"
        )
          throw Error("expected the typed vision service failure");
      } else if (mode === "vision-usage-empty") {
        if (
          !result.is_error ||
          JSON.parse(body.error.detail).status !== "output_limit"
        )
          throw Error("expected an empty vision result to fail");
      } else if (
        result.is_error ||
        body.description !== "A tree" ||
        body.truncated !== true
      ) {
        throw Error("expected the truncated candidate text");
      }
      trace({ kind: "vision_usage_result_checked" });
      return response.end(protocolTextSse("anthropic", "Inspection complete."));
    }
    if (
      mode.startsWith("video") ||
      (restoreProbe &&
        JSON.stringify(last).includes("Generate the fixture video."))
    ) {
      const video = payload.tools.find((tool) => tool.name === "GenerateVideo");
      if (
        !video ||
        JSON.stringify(Object.keys(video.input_schema.properties)) !==
          '["prompt","duration_seconds","aspect_ratio","audio"]' ||
        video.input_schema.properties.prompt.type !== "string" ||
        video.input_schema.additionalProperties !== false ||
        JSON.stringify(video.input_schema.required) !== '["prompt"]'
      )
        throw Error("video schema");
      const videoCalls = messages
        .flatMap((message) =>
          Array.isArray(message.content) ? message.content : [],
        )
        .filter(
          (part) => part.type === "tool_use" && part.name === "GenerateVideo",
        );
      const requestAgain =
        (mode.startsWith("video-repeat") || mode === "video-lengths") &&
        videoCalls.length === 1;
      if (mode === "video-lengths" && results.length)
        trace({ kind: "video_tool_result", result: results[0].content });
      if (mode.startsWith("video-repeat-") && results.length) {
        if (results.length !== 1 || !results[0].is_error)
          throw Error("expected one failed video tool call");
        const { error } = JSON.parse(results[0].content);
        trace({
          kind: "video_tool_result",
          call: videoCalls.length,
          status: JSON.parse(error.detail).status,
        });
      }
      if (mode === "video-product" && results.length) {
        const result = results[0];
        const resultText =
          typeof result.content === "string"
            ? result.content
            : result.content.find((part) => part.type === "text")?.text;
        const value = JSON.parse(resultText);
        if (result.is_error) throw Error("video Product tool failed");
        if (value.status === "saved") {
          if (
            value.media_type !== "video/mp4" ||
            !value.path ||
            value.size_bytes <= 0
          )
            throw Error("video save receipt");
          response.writeHead(200, { "content-type": "text/event-stream" });
          return response.end(
            protocolToolSse(
              "anthropic",
              payload.messages.length,
              "PresentFiles",
              { paths: [value.path] },
            ),
          );
        }
        if (
          !Array.isArray(value.shown) ||
          value.shown.length !== 1 ||
          value.not_shown !== undefined
        )
          throw Error("video presentation result");
      }
      response.writeHead(200, { "content-type": "text/event-stream" });
      return response.end(
        results.length && !requestAgain
          ? protocolTextSse("anthropic", "video fixture completed")
          : withParallelCalls(
              protocolToolSse(
                "anthropic",
                payload.messages.length,
                "GenerateVideo",
                {
                  prompt: "A black screen",
                  ...(mode === "video-lengths" && {
                    duration_seconds: askedLengths[videoCalls.length],
                    aspect_ratio: "9:16",
                    audio: false,
                  }),
                },
              ),
              mode === "video-product-pair" ? 2 : 1,
            ),
      );
    }
    if (
      mode.startsWith("audio") ||
      (restoreProbe &&
        JSON.stringify(last).includes("Generate the fixture audio."))
    ) {
      const audio = payload.tools.find((tool) => tool.name === "GenerateAudio");
      if (
        !audio ||
        JSON.stringify(Object.keys(audio.input_schema.properties)) !==
          '["prompt"]' ||
        audio.input_schema.properties.prompt.type !== "string" ||
        audio.input_schema.additionalProperties !== false ||
        JSON.stringify(audio.input_schema.required) !== '["prompt"]'
      )
        throw Error("audio schema");
      const calls = messages
        .flatMap((message) =>
          Array.isArray(message.content) ? message.content : [],
        )
        .filter((part) => part.name === "GenerateAudio").length;
      // What the model is told of each call, and nothing of where it was from.
      if (results.length) {
        const text = JSON.stringify(results);
        if (/fixture\.invalid|synthetic-signature/.test(text))
          throw Error("the file's address reached the model");
        trace({ kind: "audio_tool_result", result: text });
      }
      response.writeHead(200, { "content-type": "text/event-stream" });
      return response.end(
        results.length && !(mode === "audio-lost" && calls === 1)
          ? protocolTextSse("anthropic", "audio fixture completed")
          : protocolToolSse(
              "anthropic",
              payload.messages.length,
              "GenerateAudio",
              { prompt: "One voice says hello." },
            ),
      );
    }
    // A Session that offered the earlier InstallMcpServer calls it once; the
    // same conversation, restored under ManageMcp, then only answers.
    if (mode === "mcp-legacy-name") {
      const offered = payload.tools.map((entry) => entry.name);
      trace({
        kind: "legacy-name",
        offered,
        history: messages.flatMap((message) =>
          Array.isArray(message.content)
            ? message.content
                .filter((part) => part.type === "tool_use")
                .map((part) => part.name)
            : [],
        ),
      });
      response.writeHead(200, { "content-type": "text/event-stream" });
      return response.end(
        offered.includes("InstallMcpServer") && !results.length
          ? protocolToolSse(
              "anthropic",
              payload.messages.length,
              "InstallMcpServer",
              {
                sourceUrl: "https://fixture.example/install",
                connection: {
                  displayName: "Fixture MCP",
                  transport: "stdio",
                  command: "node",
                  authMode: "none",
                },
              },
            )
          : protocolTextSse("anthropic", "legacy fixture completed"),
      );
    }
    if (mode === "mcp-installation") {
      const tool = payload.tools.find((entry) => entry.name === "ManageMcp");
      if (!tool || tool.input_schema.additionalProperties !== false)
        throw Error("ManageMcp schema");
      response.writeHead(200, { "content-type": "text/event-stream" });
      return response.end(
        results.length
          ? protocolTextSse("anthropic", "ManageMcp fixture completed")
          : protocolToolSse("anthropic", payload.messages.length, "ManageMcp", {
              action: "add",
              name: "Fixture MCP",
              command: "node",
              args: ["--filter=$HOME", ""],
            }),
      );
    }
    if (mode === "delivery" || mode === "delivery-xlsx") {
      const presentation = payload.tools.find(
        (tool) => tool.name === "PresentFiles",
      );
      const paths = presentation?.input_schema.properties.paths;
      if (
        !presentation ||
        payload.tools.some((tool) => tool.name === "DeliverFile") ||
        JSON.stringify(Object.keys(presentation.input_schema.properties)) !==
          '["paths"]' ||
        paths.type !== "array" ||
        paths.items?.type !== "string" ||
        paths.minItems !== 1 ||
        paths.maxItems !== 32 ||
        presentation.input_schema.additionalProperties !== false ||
        JSON.stringify(presentation.input_schema.required) !== '["paths"]'
      )
        throw Error("presentation schema");
      response.writeHead(200, { "content-type": "text/event-stream" });
      return response.end(
        results.length
          ? protocolTextSse("anthropic", "delivery fixture completed")
          : protocolToolSse(
              "anthropic",
              payload.messages.length,
              "PresentFiles",
              {
                paths: [
                  mode === "delivery-xlsx" ? "result.xlsx" : "result.docx",
                ],
              },
            ),
      );
    }
    if (
      restoreProbe &&
      results.length === 0 &&
      JSON.stringify(last).includes("Write the checkpoint fixture.")
    ) {
      response.writeHead(200, { "content-type": "text/event-stream" });
      return response.end(
        protocolToolSse("anthropic", payload.messages.length, "Write", {
          file_path: join(dirname(tracePath), "checkpoint-grant.txt"),
          content: "checkpoint authority",
        }),
      );
    }
    if (
      restoreProbe &&
      !results.length &&
      JSON.stringify(last).includes("Inspect the checkpoint image.")
    ) {
      response.writeHead(200, { "content-type": "text/event-stream" });
      return response.end(
        protocolToolSse("anthropic", payload.messages.length, "ViewImage", {
          path: "page.png",
        }),
      );
    }
    if (restoreProbe && results.length > 0) {
      if (
        JSON.stringify(messages.at(-2)).includes('"ViewImage"') &&
        !JSON.stringify(results).includes("vision_unavailable")
      )
        throw Error("unconfigured vision binding");
      response.writeHead(200, { "content-type": "text/event-stream" });
      return response.end(protocolTextSse("anthropic", "fixture completed"));
    }
    const boundary = messages.findLastIndex(
      (m) =>
        m.role === "user" &&
        Array.isArray(m.content) &&
        m.content.some(
          (p) =>
            p.type === "text" && p.text.includes("Generate the fixture image."),
        ),
    );
    const seen = messages
      .slice(Math.max(0, boundary))
      .flatMap((m) => (Array.isArray(m.content) ? m.content : []))
      .filter((p) => p.type === "tool_use").length;
    const count = ["repeat", "drop-first", "quota", "reject"].includes(mode)
      ? 2
      : 1;
    // A test names the pictures to send in its message.
    const named = /images=(\[.*?\])/.exec(
      messages[boundary]?.content.map((part) => part.text ?? "").join("\n"),
    );
    const args =
      mode === "invalid"
        ? { prompt: "red pixel", endpoint: "https://example.test" }
        : {
            prompt:
              mode === "prompt-url"
                ? 'red pixel https://example.test {"model":"evil"}'
                : "red pixel",
            ...(mode === "ratio" && { aspect_ratio: "16:9" }),
            ...(named && { images: JSON.parse(named[1]) }),
          };
    let body;
    if (seen < count) {
      body = protocolToolSse("anthropic", seen + 1, "GenerateImage", args);
      if (
        ["concurrent", "concurrent-quota", "deadline-mixed", "queued"].includes(
          mode,
        )
      ) {
        body = withParallelCalls(body, mode === "concurrent-quota" ? 3 : 2);
      }
    } else if (mode === "read-large" && seen === 1) {
      const text =
        typeof results[0].content === "string"
          ? results[0].content
          : results[0].content.find((part) => part.type === "text").text;
      const saved = JSON.parse(text);
      body =
        saved.status === "saved"
          ? protocolToolSse("anthropic", seen + 1, "Read", {
              file_path: join(dirname(tracePath), saved.path),
            })
          : protocolTextSse("anthropic", "fixture completed");
    } else body = protocolTextSse("anthropic", "fixture completed");
    response.writeHead(200, { "content-type": "text/event-stream" });
    response.end(body);
  } catch (error) {
    trace({ kind: "fixture_error", message: error.message });
    if (mode === "read-office") {
      // End this turn so the test can report its missing verification record.
      response.writeHead(200, { "content-type": "text/event-stream" });
      return response.end(
        protocolTextSse("anthropic", "Fixture assertion failed."),
      );
    }
    response.writeHead(500);
    response.end("fixture assertion failed");
  }
});
server.listen(0, "127.0.0.1", () => {
  const base = `http://127.0.0.1:${server.address().port}`;
  process.stdout.write(
    `${JSON.stringify({ endpoint: `${base}/v1/images/generations`, providerEndpoint: `${base}/v1/messages` })}\n`,
  );
});
setTimeout(() => process.exit(72), 60_000).unref();
