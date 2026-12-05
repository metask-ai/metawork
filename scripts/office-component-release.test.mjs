import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import {
  existsSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import {
  verifyPublishedComponents,
  withReleaseComponents,
} from "./office-component/release-manifest.mjs";

const records = JSON.parse(
  readFileSync(
    new URL("../build_support/office-python-packages.json", import.meta.url),
  ),
);
const archive = Buffer.from("controlled archive bytes");
const digest = createHash("sha256").update(archive).digest("hex");
const manifest = records.map((record) => ({
  ...record,
  bytes: archive.length,
  sha256: digest,
  notarized: true,
}));
test("release gate reads every canonical URL and verifies the response body", async () => {
  const urls = [];
  await verifyPublishedComponents(
    JSON.stringify(manifest),
    async (url, options) => {
      assert.equal(options.redirect, "error");
      assert.equal(options.headers["Accept-Encoding"], "identity");
      urls.push(url);
      return new Response(archive);
    },
  );
  assert.deepEqual(
    urls,
    manifest.map((record) => record.url),
  );
});
test("a bad fourth response prevents desktop binding", async () => {
  for (const response of [
    new Response(archive.subarray(1)),
    new Response(Buffer.alloc(archive.length)),
    new Response(Buffer.alloc(archive.length + 1)),
    new Response(null, { status: 302 }),
    new Response(archive, { headers: { "Content-Encoding": "gzip" } }),
  ]) {
    let requests = 0;
    await assert.rejects(
      verifyPublishedComponents(JSON.stringify(manifest), async () =>
        ++requests === 4 ? response : new Response(archive),
      ),
      /windows-x86_64/,
    );
    assert.equal(requests, 4);
  }
});
test("rejects an unqualified, duplicate or off-origin record before any GET", async () => {
  for (const patch of [
    { notarized: false },
    { target: "windows-aarch64" },
    { url: "http://example.invalid" },
    { bytes: 0 },
  ]) {
    const invalid = structuredClone(manifest);
    Object.assign(invalid[0], patch);
    let calls = 0;
    await assert.rejects(
      verifyPublishedComponents(JSON.stringify(invalid), async () => {
        calls++;
        return new Response(archive);
      }),
      /Missing qualified/,
    );
    assert.equal(calls, 0);
  }
});

test("desktop build receives exactly the verified bytes after the last successful GET", async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "office-bind-test-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const original = join(directory, "manifest.json");
  const content = JSON.stringify(manifest);
  writeFileSync(original, content);
  t.mock.method(globalThis, "fetch", async (_url) => {
    writeFileSync(original, "source replaced during verification");
    return new Response(archive);
  });
  const previous = process.env.METAWORK_OFFICE_COMPONENT_MANIFEST;
  process.env.METAWORK_OFFICE_COMPONENT_MANIFEST = original;
  t.after(() => {
    if (previous === undefined)
      delete process.env.METAWORK_OFFICE_COMPONENT_MANIFEST;
    else process.env.METAWORK_OFFICE_COMPONENT_MANIFEST = previous;
  });
  let snapshot;
  await withReleaseComponents(async (env) => {
    assert.equal(globalThis.fetch.mock.callCount(), 4);
    snapshot = env.METAWORK_OFFICE_COMPONENT_MANIFEST;
    assert.notEqual(snapshot, original);
    assert.equal(readFileSync(snapshot, "utf8"), content);
  });
  assert.equal(existsSync(snapshot), false);
  writeFileSync(original, content);
  globalThis.fetch.mock.mockImplementation(async () => new Response("HTML"));
  let built = false;
  await assert.rejects(
    withReleaseComponents(async () => {
      built = true;
    }),
    /received 4 bytes/,
  );
  assert.equal(built, false);
});
