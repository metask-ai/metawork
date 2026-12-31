import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";
import {
  archiveBytes,
  servedFile,
  startUpdateFeedServer,
} from "./test-support/update-feed-server.mjs";

function fixture(t) {
  const root = mkdtempSync(path.join(tmpdir(), "metawork-feed-server-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const directory = path.join(root, "served");
  const outside = path.join(root, "secret.zip");
  writeFileSync(outside, "outside");
  return { root, directory, outside };
}

const feedUrl = (port, target = "windows-x86_64") =>
  `http://127.0.0.1:${port}/stable/${target}/native-update.json`;

async function control(port, query) {
  const response = await fetch(`http://127.0.0.1:${port}/control?${query}`, {
    method: "POST",
  });
  assert.equal(response.status, 200);
  return response.json();
}

test("the feed server serves one directory's feed and archives as each scenario asks", async (t) => {
  const { root, directory } = fixture(t);
  const { mkdirSync } = await import("node:fs");
  mkdirSync(directory);
  writeFileSync(path.join(directory, "trusted.json"), '{"payload":"a"}');
  const archive = Buffer.alloc(300 * 1024, 7);
  writeFileSync(path.join(directory, "app-updatetest.zip"), archive);
  const log = path.join(root, "requests.jsonl");
  const running = await startUpdateFeedServer({
    directory,
    port: 0,
    requestLog: log,
    slowChunkBytes: 100 * 1024,
    slowChunkDelayMs: 5,
  });
  t.after(() => running.close());
  const { port } = running;

  // No feed chosen yet: nothing to update to.
  assert.equal((await fetch(feedUrl(port))).status, 404);
  await control(port, "feed=trusted.json");
  const served = await fetch(feedUrl(port, "macos-aarch64"));
  assert.equal(await served.text(), '{"payload":"a"}');

  // An HTML page where the feed should be.
  await control(port, "html=1");
  const html = await fetch(feedUrl(port));
  assert.match(html.headers.get("content-type"), /text\/html/u);
  await control(port, "html=0");

  // Held until released.
  await control(port, "hold=1");
  let answered = false;
  const pending = fetch(feedUrl(port)).then((response) => {
    answered = true;
    return response.text();
  });
  await new Promise((resolve) => setTimeout(resolve, 50));
  assert.equal(answered, false);
  assert.equal((await control(port, "release=1")).held, 0);
  assert.equal(await pending, '{"payload":"a"}');
  await control(port, "hold=0");

  // As-is, tampered (same size, other bytes) and slow (all bytes, in time).
  const fetchArchive = async () =>
    Buffer.from(
      await (
        await fetch(`http://127.0.0.1:${port}/archive/app-updatetest.zip`)
      ).arrayBuffer(),
    );
  assert.ok((await fetchArchive()).equals(archive));
  await control(port, "archive=tampered");
  const tampered = await fetchArchive();
  assert.equal(tampered.length, archive.length);
  assert.ok(!tampered.equals(archive));
  await control(port, "archive=slow");
  assert.ok((await fetchArchive()).equals(archive));

  const entries = readFileSync(log, "utf8")
    .trim()
    .split("\n")
    .map((line) => JSON.parse(line));
  assert.ok(entries.some((entry) => entry.feed && entry.held));
  assert.equal(entries.filter((entry) => entry.archive).length, 3);
});

test("the feed server reads nothing outside its directory and refuses unknown controls", async (t) => {
  const { directory, outside } = fixture(t);
  const { mkdirSync } = await import("node:fs");
  mkdirSync(directory);
  writeFileSync(path.join(directory, ".hidden.json"), "{}");
  writeFileSync(path.join(directory, "ok.zip"), "zip");
  assert.equal(servedFile(directory, "ok.zip"), path.join(directory, "ok.zip"));
  for (const name of [
    "",
    "../secret.zip",
    path.relative(directory, outside),
    outside,
    ".hidden.json",
    "missing.zip",
  ])
    assert.equal(servedFile(directory, name), null, name);
  assert.ok(
    archiveBytes(Buffer.from("abc"), "as-is").equals(Buffer.from("abc")),
  );

  const running = await startUpdateFeedServer({ directory, port: 0 });
  t.after(() => running.close());
  const { port } = running;
  for (const name of ["..%2Fsecret.zip", "%2E%2E%2Fsecret.zip", "ok.json"])
    assert.equal(
      (await fetch(`http://127.0.0.1:${port}/archive/${name}`)).status,
      404,
      name,
    );
  await control(port, "feed=../secret.zip");
  assert.equal((await fetch(feedUrl(port))).status, 404);
  assert.equal(
    (
      await fetch(`http://127.0.0.1:${port}/control?archive=evil`, {
        method: "POST",
      })
    ).status,
    400,
  );
  assert.equal(
    (await fetch(`http://127.0.0.1:${port}/stable/linux/native-update.json`))
      .status,
    404,
  );
  assert.equal(running.server.address().address, "127.0.0.1");
});
