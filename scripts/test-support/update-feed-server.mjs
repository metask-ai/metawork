// A loopback update feed for acceptance builds (*-updatetest). The app under
// test reaches it through NATIVE_SDK_UPDATES_FEED_URL, set to
//   http://127.0.0.1:<port>/{channel}/{target}/native-update.json
// and the feeds it serves name archives at http://127.0.0.1:<port>/archive/<file>
// (scripts/sign-update.mjs test-feed). Everything it serves comes from one
// directory; nothing outside it is ever read.
//
//   node scripts/test-support/update-feed-server.mjs <directory> <port> [<request log>]
//
// The test script steers it between scenarios with loopback POSTs:
//   POST /control?feed=<file>      the feed every target gets ("" for 404)
//   POST /control?archive=<mode>   as-is | tampered | slow
//   POST /control?hold=1           hold feed requests until POST /control?release=1
//   POST /control?html=1           answer feed requests with an HTML page
// Each request is appended to the request log as one JSON line.

import { appendFileSync, readFileSync, realpathSync, statSync } from "node:fs";
import { createServer } from "node:http";
import path from "node:path";
import { pathToFileURL } from "node:url";

const archiveModes = new Set(["as-is", "tampered", "slow"]);
const feedPath =
  /^\/[a-z][a-z0-9-]*\/(?:macos|windows)-(?:aarch64|x86_64)\/native-update\.json$/u;

/** The served file `name` inside `directory`, or null for anything else. */
export function servedFile(directory, name) {
  if (!name || name !== path.basename(name) || name.startsWith("."))
    return null;
  const file = path.join(directory, name);
  try {
    if (!statSync(file).isFile()) return null;
    return path.dirname(realpathSync(file)) === realpathSync(directory)
      ? file
      : null;
  } catch {
    return null;
  }
}

/** The archive's bytes as the current mode serves them. */
export function archiveBytes(bytes, mode) {
  if (mode !== "tampered") return bytes;
  const changed = Buffer.from(bytes);
  changed[changed.length >> 1] ^= 0xff;
  return changed;
}

export function startUpdateFeedServer({
  directory,
  port,
  requestLog = null,
  slowChunkBytes = 64 * 1024,
  slowChunkDelayMs = 250,
}) {
  const state = { feed: "", archive: "as-is", hold: false, html: false };
  const held = [];
  const record = (entry) => {
    if (requestLog)
      appendFileSync(
        requestLog,
        `${JSON.stringify({ at: new Date().toISOString(), ...entry })}\n`,
      );
  };
  const releaseHeld = () => {
    for (const respond of held.splice(0)) respond();
  };

  function answerFeed(response) {
    if (state.html) {
      response.writeHead(200, { "content-type": "text/html" });
      response.end("<!doctype html><html><body>Not found</body></html>");
      return;
    }
    const file = servedFile(directory, state.feed);
    if (!file) {
      response.writeHead(404);
      response.end();
      return;
    }
    response.writeHead(200, { "content-type": "application/json" });
    response.end(readFileSync(file));
  }

  function answerArchive(response, name) {
    const file = servedFile(directory, name);
    if (!file || !name.endsWith(".zip")) {
      response.writeHead(404);
      response.end();
      return;
    }
    const bytes = archiveBytes(readFileSync(file), state.archive);
    response.writeHead(200, {
      "content-type": "application/zip",
      "content-length": bytes.length,
    });
    if (state.archive !== "slow") {
      response.end(bytes);
      return;
    }
    let offset = 0;
    const next = () => {
      if (response.destroyed) return;
      const chunk = bytes.subarray(offset, offset + slowChunkBytes);
      offset += chunk.length;
      if (offset >= bytes.length) response.end(chunk);
      else response.write(chunk, () => setTimeout(next, slowChunkDelayMs));
    };
    next();
  }

  const server = createServer((request, response) => {
    const url = new URL(request.url, "http://127.0.0.1");
    if (request.method === "POST" && url.pathname === "/control") {
      const feed = url.searchParams.get("feed");
      const archive = url.searchParams.get("archive");
      if (feed !== null) state.feed = feed;
      if (archive !== null) {
        if (!archiveModes.has(archive)) {
          response.writeHead(400);
          response.end();
          return;
        }
        state.archive = archive;
      }
      if (url.searchParams.has("hold"))
        state.hold = url.searchParams.get("hold") === "1";
      if (url.searchParams.has("html"))
        state.html = url.searchParams.get("html") === "1";
      if (url.searchParams.get("release") === "1" || !state.hold) releaseHeld();
      record({ control: Object.fromEntries(url.searchParams) });
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify({ ...state, held: held.length }));
      return;
    }
    if (request.method !== "GET") {
      response.writeHead(405);
      response.end();
      return;
    }
    if (feedPath.test(url.pathname)) {
      record({ feed: url.pathname, held: state.hold });
      if (state.hold) held.push(() => answerFeed(response));
      else answerFeed(response);
      return;
    }
    if (url.pathname.startsWith("/archive/")) {
      const name = decodeURIComponent(url.pathname.slice("/archive/".length));
      record({ archive: name, mode: state.archive });
      answerArchive(response, name);
      return;
    }
    response.writeHead(404);
    response.end();
  });
  return new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(port, "127.0.0.1", () => {
      server.off("error", reject);
      resolve({
        server,
        port: server.address().port,
        state,
        close: () =>
          new Promise((done) => {
            releaseHeld();
            server.closeAllConnections();
            server.close(() => done());
          }),
      });
    });
  });
}

const invokedPath = process.argv[1]
  ? pathToFileURL(path.resolve(process.argv[1])).href
  : null;
if (invokedPath === import.meta.url) {
  const [directory, port, requestLog] = process.argv.slice(2);
  if (!directory || !/^\d+$/u.test(port ?? "")) {
    console.error(
      "usage: node scripts/test-support/update-feed-server.mjs <directory> <port> [<request log>]",
    );
    process.exit(2);
  }
  const running = await startUpdateFeedServer({
    directory: path.resolve(directory),
    port: Number(port),
    requestLog: requestLog ? path.resolve(requestLog) : null,
  });
  console.log(`update feed server on 127.0.0.1:${running.port}`);
  for (const signal of ["SIGINT", "SIGTERM"])
    process.on(signal, () => running.close().then(() => process.exit(0)));
}
