import assert from "node:assert/strict";
import test from "node:test";
import { readFile } from "node:fs/promises";
import {
  decodeMediaThumbnail,
  decodeFileDescription,
  decodeFilePreview,
  decodeWorkspaceDirectory,
} from "../frontend/src/contracts/decode-contracts.ts";
import { FilePreviewLoader } from "../frontend/src/services/file-preview.ts";
import { commands } from "../frontend/src/contracts/commands.ts";

const png = Buffer.from(
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a8k8AAAAASUVORK5CYII=",
  "base64",
);
const empty = { content: "", truncated: false, redacted: false };

test("a generated MP4 is played at the Host's address and given back on a security change", async () => {
  const fixture = JSON.parse(
    await readFile(
      new URL("../src/bridge/file_preview_video.fixture", import.meta.url),
      "utf8",
    ),
  );
  assert.equal(decodeFilePreview(fixture).video.sizeBytes, 1546);
  assert.throws(() => decodeFilePreview({ ...fixture, image: {} }));
  assert.throws(() => decodeFilePreview({ ...fixture, state: "restricted" }));
  assert.throws(() =>
    decodeFilePreview({
      ...fixture,
      video: { ...fixture.video, sizeBytes: "67108865" },
    }),
  );
  const calls = [];
  const target = referenceTarget("7", "file-3-1-1-1");
  const loader = new FilePreviewLoader(
    async (command, payload) => {
      calls.push({ command, payload });
      if (command === commands.previewFile) return fixture;
      assert.equal(command, commands.releasePreview);
      return { ...payload, released: true };
    },
    () => "1",
  );
  const result = await loader.load(target);
  assert.equal(result.state, "ready");
  assert.equal(result.video.src, fixture.video.address);
  // The Host keeps it for the player.
  assert.deepEqual(calls, [
    {
      command: commands.previewFile,
      payload: { generation: "1", previewId: "1", target },
    },
  ]);
  const second = await loader.load(referenceTarget("8", "file-3-2-1-1"));
  assert.equal(second.state, "ready");
  assert.equal(result.video.valid(), true);
  loader.observeSecurityEpoch("2");
  assert.equal(result.video.valid(), false);
  assert.equal(result.video.src, "");
  assert.equal(second.video.valid(), false);
  assert.deepEqual(
    calls.slice(2).map(({ command, payload }) => [command, payload.previewId]),
    [
      [commands.releasePreview, "1"],
      [commands.releasePreview, "2"],
    ],
  );
});

test("audio is played in its own type, within the room videos share", async () => {
  const fixture = JSON.parse(
    await readFile(
      new URL("../src/bridge/file_preview_audio.fixture", import.meta.url),
      "utf8",
    ),
  );
  assert.equal(decodeFilePreview(fixture).audio.mediaType, "audio/mpeg");
  for (const bad of [
    { ...fixture, video: { ...fixture.audio, mediaType: "video/mp4" } },
    { ...fixture, state: "restricted" },
    { ...fixture, content: "text" },
    { ...fixture, reason: "image_limit" },
    { ...fixture, audio: { ...fixture.audio, mediaType: "audio/ogg" } },
    { ...fixture, audio: { ...fixture.audio, sizeBytes: "67108865" } },
    { ...fixture, audio: { ...fixture.audio, sizeBytes: "11" } },
    { ...fixture, audio: { ...fixture.audio, url: "https://example.test" } },
  ])
    assert.throws(() => decodeFilePreview(bad));
  for (const mediaType of [
    "audio/mpeg",
    "audio/wav",
    "audio/mp4",
    "audio/flac",
  ]) {
    const descriptor = { ...fixture, audio: { ...fixture.audio, mediaType } };
    const calls = [];
    const loader = new FilePreviewLoader(
      async (command, payload) => {
        calls.push(command);
        if (command === commands.previewFile) return descriptor;
        assert.equal(command, commands.releasePreview);
        return { ...payload, released: true };
      },
      () => "1",
    );
    const results = [];
    for (let index = 0; index < 4; index++)
      results.push(await loader.load(referenceTarget("7", `file-${index}`)));
    assert.deepEqual(calls, Array(4).fill(commands.previewFile));
    assert.equal(results[0].audio.src, fixture.audio.address);
    assert.equal(results[0].video, undefined);
    // A fifth finds no room until one is let go.
    assert.equal(
      (await loader.load(referenceTarget("7", "file-5"))).reason,
      "capacity",
    );
    results[0].release();
    const fifth = await loader.load(referenceTarget("7", "file-5"));
    assert.equal(fifth.audio.valid(), true);
    loader.reset();
    assert.equal(fifth.audio.valid(), false);
  }
});

test("an Office document is taken whole, kept as its bytes and given back at once", async () => {
  const fixture = JSON.parse(
    await readFile(
      new URL("../src/bridge/file_preview_document.fixture", import.meta.url),
      "utf8",
    ),
  );
  assert.equal(decodeFilePreview(fixture).document.sizeBytes, 51712);
  for (const bad of [
    { ...fixture, image: {} },
    { ...fixture, state: "restricted" },
    { ...fixture, content: "text" },
    { ...fixture, reason: "document_limit" },
    ...[
      { mediaType: "application/pdf" },
      { sizeBytes: "67108865" },
      { sizeBytes: "3" },
      { format: "docx" },
      { address: "https://example.com/a.docx" },
    ].map((values) => ({
      ...fixture,
      document: { ...fixture.document, ...values },
    })),
  ])
    assert.throws(() => decodeFilePreview(bad), JSON.stringify(bad));
  const large = { ...empty, state: "unsupported", reason: "document_limit" };
  assert.equal(decodeFilePreview(large).reason, "document_limit");
  assert.throws(() => decodeFilePreview({ ...large, state: "error" }));

  for (const [kind, format] of [
    ["wordprocessingml.document", "docx"],
    ["spreadsheetml.sheet", "xlsx"],
    ["presentationml.presentation", "pptx"],
  ]) {
    const { calls, loader } = addressLoader({
      ...fixture,
      document: {
        ...fixture.document,
        mediaType: `application/vnd.openxmlformats-officedocument.${kind}`,
        sizeBytes: String(png.length),
      },
    });
    const result = await loader.load(referenceTarget("7", "a"));
    assert.equal(result.state, "ready");
    assert.equal(result.document.format, format);
    assert.equal(result.document.version, fixture.document.version);
    assert.deepEqual(
      Buffer.from(await result.document.bytes.arrayBuffer()),
      png,
    );
    assert.deepEqual(calls, [
      [commands.previewFile, "1"],
      ["load", fixture.document.address],
      [commands.releasePreview, "1"],
    ]);
    let told = 0;
    result.document.subscribe(() => told++);
    result.release();
    result.release();
    assert.deepEqual(
      [result.document.valid(), result.document.bytes, told],
      [false, null, 1],
    );
  }
  // Cut short on the way, it is not shown.
  const { loader } = addressLoader(fixture);
  assert.deepEqual(await loader.load(referenceTarget("7", "a")), {
    ...empty,
    state: "error",
  });
});

test("the Office documents of a window share one room, and leave it with their authority", async () => {
  const fixture = JSON.parse(
    await readFile(
      new URL("../src/bridge/file_preview_document.fixture", import.meta.url),
      "utf8",
    ),
  );
  const largest = 64 * 1024 * 1024;
  let epoch = "1";
  let size = largest;
  const { loader } = addressLoader(
    () => ({
      ...fixture,
      document: {
        ...fixture.document,
        sizeBytes: String(size),
        securityEpoch: epoch,
      },
    }),
    async () => ({ size }),
  );
  const open = () => loader.load(referenceTarget("7", "a"));
  const held = [];
  for (let index = 0; index < 4; index++) held.push(await open());
  assert.deepEqual(
    held.map(({ document }) => document.valid()),
    [true, true, true, true],
  );
  // Four of the largest are the most there is room for.
  size = 4;
  assert.equal((await open()).reason, "capacity");
  held.shift().release();
  size = largest;
  const next = await open();
  assert.equal(next.state, "ready");
  loader.observeSecurityEpoch("2");
  assert.deepEqual(
    [...held, next].map(({ document }) => document.bytes),
    [null, null, null, null],
  );
  epoch = "2";
  const after = await open();
  assert.equal(after.document.valid(), true);
  loader.reset();
  assert.equal(after.document.valid(), false);
});

function referenceTarget(runId, fileReferenceId) {
  return { kind: "reference", taskId: "3", runId, fileReferenceId };
}

function deferred() {
  let resolve;
  const promise = new Promise((r) => {
    resolve = r;
  });
  return { promise, resolve };
}
class Host {
  bytes = png;
  epoch = "1";
  width = 1;
  height = 1;
  original = null;
  active = new Map();
  cancelled = new Set();
  calls = [];
  loads = [];
  busy = 0;
  onLoad;
  loader = new FilePreviewLoader(
    (command, payload) => this.invoke(command, payload),
    () => "1",
    undefined,
    (address) => this.serve(address),
  );
  /** What a load of `address` gets while the Host holds it. */
  async serve(address) {
    this.loads.push(address);
    await this.onLoad?.(address);
    for (const held of this.active.values())
      if (held.address === address) return new Blob([held.bytes]);
    throw Error("The preview address is not answered");
  }
  async invoke(command, payload) {
    this.calls.push({ command, payload });
    if (command === commands.previewFile || command === commands.mediaPreview) {
      if (this.cancelled.has(payload.previewId))
        return { ...empty, state: "error" };
      if (payload.target.fileReferenceId === "text")
        return { ...empty, state: "ready", content: "text is available" };
      if (this.busy > 0) {
        this.busy--;
        return { ...empty, state: "busy" };
      }
      const address = `zero://app/preview/${payload.previewId.padStart(48, "0")}`;
      this.active.set(payload.previewId, { bytes: this.bytes, address });
      return {
        ...empty,
        state: "ready",
        image: {
          address,
          version: "00000000000000a1",
          mediaType: "image/png",
          sizeBytes: String(this.bytes.length),
          width: this.width,
          height: this.height,
          original: this.original,
          securityEpoch: this.epoch,
        },
      };
    }
    assert.equal(command, commands.releasePreview);
    this.cancelled.add(payload.previewId);
    this.active.delete(payload.previewId);
    return {
      generation: payload.generation,
      previewId: payload.previewId,
      released: true,
    };
  }
  load(reference = "image", options) {
    return this.loader.load(
      {
        kind: "reference",
        taskId: "17",
        runId: "23",
        fileReferenceId: reference,
      },
      options,
    );
  }
}

test("workspace directories use the native fixture and reject unsafe or non-ready entries", async () => {
  const fixture = JSON.parse(
    await readFile(
      new URL("../src/bridge/workspace_directory.fixture", import.meta.url),
      "utf8",
    ),
  );
  assert.deepEqual(decodeWorkspaceDirectory(fixture), fixture);
  for (const name of [
    "../outside",
    "/root",
    "C:\\file",
    "a/b",
    "file:stream",
    "..",
    ".",
    "a\u0000b",
  ])
    assert.throws(() =>
      decodeWorkspaceDirectory({
        ...fixture,
        entries: [{ name, kind: "file" }],
      }),
    );
  assert.throws(() =>
    decodeWorkspaceDirectory({ ...fixture, state: "restricted" }),
  );
  assert.throws(() =>
    decodeWorkspaceDirectory({
      ...fixture,
      entries: [fixture.entries[0], fixture.entries[0]],
    }),
  );
});

test("workspace preview and directory reads share request IDs and preserve their exact authority", async () => {
  const calls = [];
  const loader = new FilePreviewLoader(
    async (command, payload) => {
      calls.push({ command, payload });
      if (command === commands.listDirectory)
        return {
          state: "ready",
          entries: [],
          truncated: false,
          redacted: false,
        };
      if (command === commands.releasePreview)
        return {
          generation: payload.generation,
          previewId: payload.previewId,
          released: true,
        };
      return { ...empty, state: "ready", content: "workspace file" };
    },
    () => "7",
  );
  await loader.listDirectory("17", "2", "3", "docs");
  const target = {
    kind: "workspace",
    taskId: "17",
    workspaceId: "2",
    workspaceEpoch: "3",
    path: "docs/unreferenced.md",
  };
  const preview = await loader.load(target);
  assert.equal(preview.content, "workspace file");
  assert.deepEqual(
    calls.map((call) => call.command),
    [commands.listDirectory, commands.previewFile, commands.releasePreview],
  );
  assert.deepEqual(calls[0].payload, {
    generation: "7",
    previewId: "1",
    taskId: "17",
    workspaceId: "2",
    workspaceEpoch: "3",
    path: "docs",
  });
  assert.deepEqual(calls[1].payload, {
    generation: "7",
    previewId: "2",
    target,
  });
});

test("Host busy requeues the request with a fresh identity rather than publishing file error", async () => {
  const host = new Host();
  host.busy = 1;
  const result = await host.load();
  assert.equal(result.state, "ready");
  assert.deepEqual(
    host.calls
      .filter((x) => x.command === commands.previewFile)
      .map((x) => x.payload.previewId),
    ["1", "2"],
  );
  assert.equal(host.active.size, 0);
  result.release();
});

test("cancel before descriptor completion releases that request and never loads anything", async () => {
  const host = new Host();
  const waiting = deferred(),
    entered = deferred();
  const original = host.invoke.bind(host);
  host.invoke = async (command, payload) => {
    if (command === commands.previewFile) {
      entered.resolve();
      await waiting.promise;
    }
    return original(command, payload);
  };
  const controller = new AbortController();
  const pending = host.load("image", { signal: controller.signal });
  await entered.promise;
  controller.abort();
  waiting.resolve();
  await assert.rejects(pending, { name: "AbortError" });
  assert.deepEqual(host.loads, []);
  assert.equal(host.active.size, 0);
});

test("security epoch revokes delivered content and notifies subscribers exactly once", async () => {
  const host = new Host();
  const result = await host.load();
  let notifications = 0;
  const off = result.image.subscribe(() => notifications++);
  host.loader.observeSecurityEpoch("2");
  assert.equal(result.image.valid(), false);
  assert.equal(result.image.src, "");
  assert.equal(notifications, 1);
  result.release();
  off();
  assert.equal(notifications, 1);
});

test("security change retries once after observing the new epoch and reopens the original reference", async () => {
  const host = new Host();
  host.loader.observeSecurityEpoch("1");
  let changed = false;
  host.onLoad = () => {
    if (changed) return;
    changed = true;
    host.epoch = "2";
    host.loader.observeSecurityEpoch("2");
  };
  const result = await host.load();
  assert.equal(result.image.securityEpoch, "2");
  assert.equal(
    host.calls.filter((x) => x.command === commands.previewFile).length,
    2,
  );
  assert.equal(host.active.size, 0);
  result.release();
});

test("a second security change does not create an automatic retry loop", async () => {
  const host = new Host();
  host.loader.observeSecurityEpoch("1");
  host.onLoad = () => {
    host.epoch = String(BigInt(host.epoch) + 1n);
    host.loader.observeSecurityEpoch(host.epoch);
  };
  await assert.rejects(host.load());
  assert.equal(
    host.calls.filter((x) => x.command === commands.previewFile).length,
    2,
  );
  assert.equal(host.active.size, 0);
});

test("window pixel quota admits two 4096-square resources, retains them and frees capacity explicitly", async () => {
  const host = new Host();
  host.width = 4096;
  host.height = 4096;
  const first = await host.load(),
    second = await host.load();
  const third = await host.load();
  assert.equal(third.reason, "capacity");
  assert.ok(first.image.valid() && second.image.valid());
  assert.equal(host.active.size, 0);
  first.release();
  const replacement = await host.load();
  assert.equal(replacement.state, "ready");
  second.release();
  replacement.release();
});

test("an image stays what was checked after its release and only until its security epoch ends", async () => {
  const host = new Host();
  const first = await host.load();
  const second = await host.load();
  first.release();
  assert.equal(first.image.valid(), false);
  assert.equal(first.image.current(), true);
  host.loader.observeSecurityEpoch(String(BigInt(host.epoch) + 1n));
  assert.equal(first.image.current(), false);
  assert.equal(second.image.current(), false);
  const later = new Host();
  const third = await later.load();
  later.loader.reset();
  assert.equal(third.image.current(), false);
});

test("reset invalidates held resources and decode admission is serial and cancellable", async () => {
  const host = new Host();
  const first = await host.load(),
    second = await host.load();
  const a = new AbortController(),
    b = new AbortController();
  const release = await first.image.beginDecode(a.signal);
  const next = second.image.beginDecode(b.signal);
  b.abort();
  await assert.rejects(next, { name: "AbortError" });
  release();
  host.loader.reset();
  assert.equal(first.image.src, "");
  assert.equal(second.image.src, "");
  const reopened = await host.load();
  reopened.release();
});

test("a text preview can finish while image receipt is blocked", async () => {
  const host = new Host();
  const read = deferred(),
    entered = deferred();
  host.onLoad = async () => {
    entered.resolve();
    await read.promise;
  };
  const first = host.load(),
    second = host.load();
  await entered.promise;
  const text = await host.load("text", { priority: "interactive" });
  assert.equal(text.content, "text is available");
  read.resolve();
  const images = await Promise.all([first, second]);
  for (const image of images) image.release();
  assert.equal(host.active.size, 0);
});

const token = "a".repeat(48);
const draft = { kind: "draftAttachment", token };
const sent = {
  kind: "messageAttachment",
  taskId: "3",
  message: { kind: "submission", operationId: "7" },
  index: 0,
};
const thumbnailResponse = (overrides = {}) => ({
  state: "ready",
  thumbnail: {
    mediaType: "image/png",
    sizeBytes: String(png.length),
    width: 1,
    height: 1,
    sourceWidth: null,
    sourceHeight: null,
    securityEpoch: "1",
    dataBase64: png.toString("base64"),
    ...overrides,
  },
});

test("a derived thumbnail arrives in one response with no grant to release", async () => {
  const calls = [];
  const loader = new FilePreviewLoader(
    async (command, payload) => {
      calls.push({ command, payload });
      assert.equal(command, commands.mediaThumbnail);
      return thumbnailResponse();
    },
    () => "4",
  );
  const result = await loader.loadThumbnail(draft);
  assert.equal(result.state, "ready");
  assert.equal(result.image.width, 1);
  assert.equal(
    result.image.src,
    `data:image/png;base64,${png.toString("base64")}`,
  );
  // One request, one response: no chunk read and no release.
  assert.deepEqual(calls, [
    {
      command: commands.mediaThumbnail,
      payload: { generation: "4", previewId: "1", target: draft },
    },
  ]);
  assert.equal(result.source, null);
  result.release();
  assert.equal(result.image.valid(), false);
});

test("thumbnail descriptors stay inside the published derived-item limits", async () => {
  const { sourceWidth, sourceHeight, ...thumbnail } =
    thumbnailResponse().thumbnail;
  assert.deepEqual(decodeMediaThumbnail(thumbnailResponse()), {
    state: "ready",
    thumbnail: { ...thumbnail, sizeBytes: png.length, source: null },
  });
  assert.equal(sourceWidth ?? sourceHeight, null);
  // A Workspace image's thumbnail, as the Host writes it.
  const fixture = JSON.parse(
    await readFile(
      new URL("../src/bridge/media_thumbnail.fixture", import.meta.url),
      "utf8",
    ),
  );
  assert.deepEqual(decodeMediaThumbnail(fixture).thumbnail, {
    mediaType: "image/jpeg",
    sizeBytes: 3,
    width: 1024,
    height: 576,
    source: { width: 3840, height: 2160 },
    securityEpoch: "1",
    dataBase64: "AAAA",
  });
  for (const state of [
    "busy",
    "missing",
    "restricted",
    "unsupported",
    "changing",
    "error",
  ])
    assert.deepEqual(decodeMediaThumbnail({ state }), { state });
  for (const reason of ["image_limit", "animated_image"])
    assert.deepEqual(decodeMediaThumbnail({ state: "unsupported", reason }), {
      state: "unsupported",
      reason,
    });
  for (const invalid of [
    { state: "ready" },
    { state: "stale_security" },
    { state: "missing", reason: "image_limit" },
    { state: "unsupported", reason: "too_big" },
    { state: "missing", thumbnail: thumbnailResponse().thumbnail },
  ])
    assert.throws(() => decodeMediaThumbnail(invalid));
  // The account picture arrives as Metask encodes it.
  assert.equal(
    decodeMediaThumbnail(thumbnailResponse({ mediaType: "image/webp" }))
      .thumbnail.mediaType,
    "image/webp",
  );
  for (const overrides of [
    { mediaType: "image/gif" },
    { mediaType: "image/svg+xml" },
    { sizeBytes: String(384 * 1024 + 1) },
    { width: 1025 },
    { height: 1100 },
    { width: 1.5 },
    { sourceWidth: 3840 },
    { sourceWidth: 16385, sourceHeight: 2 },
    { sourceWidth: 0, sourceHeight: 2 },
    { securityEpoch: "0" },
    { dataBase64: "not base64!" },
    { sizeBytes: "3" },
  ])
    assert.throws(
      () => decodeMediaThumbnail(thumbnailResponse(overrides)),
      new RegExp("thumbnail|sizeBytes|mediaType|securityEpoch|source"),
    );
});

test("a Workspace image's thumbnail waits out a busy Host and is withdrawn with its caller", async () => {
  const output = {
    kind: "output",
    taskId: "3",
    runId: "4",
    outputId: "0a".repeat(16),
  };
  const calls = [];
  let busy = 1;
  let held;
  const loader = new FilePreviewLoader(
    async (command, payload) => {
      calls.push({ command, payload });
      if (command === commands.releasePreview)
        return { ...payload, released: true };
      if (busy-- > 0) return { state: "busy" };
      if (payload.target.outputId === "held")
        return new Promise((resolve) => {
          held = resolve;
        });
      return thumbnailResponse({ sourceWidth: 6016, sourceHeight: 6016 });
    },
    () => "4",
  );
  const result = await loader.loadThumbnail(output);
  assert.equal(result.state, "ready");
  assert.deepEqual(result.source, { width: 6016, height: 6016 });
  // The busy answer is asked again under a new preview id, and nothing is
  // released for an answered request.
  assert.deepEqual(
    calls.map(({ command, payload }) => [command, payload.previewId]),
    [
      [commands.mediaThumbnail, "1"],
      [commands.mediaThumbnail, "2"],
    ],
  );
  assert.deepEqual(calls[1].payload.target, output);
  result.release();
  // A derivation still under way is withdrawn when its caller leaves.
  const controller = new AbortController();
  const pending = loader.loadThumbnail(
    { ...output, outputId: "held" },
    { signal: controller.signal },
  );
  await new Promise((resolve) => setTimeout(resolve, 0));
  controller.abort();
  assert.deepEqual(calls.at(-1), {
    command: commands.releasePreview,
    payload: { generation: "4", previewId: "3" },
  });
  // Its late answer is dropped, not shown.
  held(thumbnailResponse());
  await assert.rejects(pending, { name: "AbortError" });
  // Past the derivation limits the Host says why.
  const limited = new FilePreviewLoader(
    async () => ({ state: "unsupported", reason: "image_limit" }),
    () => "4",
  );
  assert.deepEqual(await limited.loadThumbnail(output), {
    state: "unsupported",
    reason: "image_limit",
  });
});

test("a thumbnail from a stale security epoch is taken again after the new one", async () => {
  let epoch = "1";
  let served = 0;
  const loader = new FilePreviewLoader(
    async () => {
      served++;
      return thumbnailResponse({ securityEpoch: epoch });
    },
    () => "4",
  );
  const first = await loader.loadThumbnail(draft);
  assert.equal(first.state, "ready");
  epoch = "2";
  const pending = loader.loadThumbnail(draft);
  // The loader still believes epoch 1, so this answer is refused; it waits for
  // a newer canonical epoch and asks exactly once more.
  await new Promise((resolve) => setTimeout(resolve, 0));
  loader.observeSecurityEpoch("2");
  const second = await pending;
  assert.equal(second.state, "ready");
  assert.equal(second.image.securityEpoch, "2");
  // The stale resource is dropped by the pool, not reported as a failure.
  assert.equal(first.image.valid(), false);
  assert.equal(served, 3);
  second.release();
});

test("thumbnails queue rather than failing a whole chip grid", async () => {
  let inflight = 0;
  let peak = 0;
  const gate = [];
  const loader = new FilePreviewLoader(
    () => {
      inflight++;
      peak = Math.max(peak, inflight);
      return new Promise((resolve) => {
        gate.push(() => {
          inflight--;
          resolve(thumbnailResponse());
        });
      });
    },
    () => "4",
  );
  const pending = Array.from({ length: 12 }, (_, index) =>
    loader.loadThumbnail({
      kind: "draftAttachment",
      token: "b".repeat(47) + String(index % 10),
    }),
  );
  await new Promise((resolve) => setTimeout(resolve, 0));
  assert.equal(peak, 3);
  while (gate.length) {
    gate.shift()();
    await new Promise((resolve) => setTimeout(resolve, 0));
  }
  const results = await Promise.all(pending);
  for (const result of results) {
    assert.equal(result.state, "ready");
    result.release();
  }
  assert.equal(peak, 3);
});

test("the attachment viewer tier uses the media command and the shared address", async () => {
  const host = new Host();
  const result = await host.loader.loadAttachment(draft);
  assert.equal(result.state, "ready");
  assert.deepEqual(
    host.calls.map((call) => call.command),
    [commands.mediaPreview, commands.releasePreview],
  );
  assert.equal(host.loads.length, 1);
  assert.deepEqual(host.calls[0].payload, {
    generation: "1",
    previewId: "1",
    target: draft,
  });
  result.release();
  assert.equal(host.active.size, 0);
});

test("a sent image uses the same two tiers under its own target", async () => {
  const calls = [];
  const loader = new FilePreviewLoader(
    async (command, payload) => {
      calls.push({ command, payload });
      return thumbnailResponse();
    },
    () => "4",
  );
  const first = await loader.loadThumbnail(sent);
  assert.equal(first.state, "ready");
  // Two sent images in the same message are different resources, and neither
  // collides with a draft chip.
  const second = await loader.loadThumbnail({ ...sent, index: 1 });
  assert.equal(second.state, "ready");
  assert.notEqual(first.image.id, second.image.id);
  // Neither does a Run whose id happens to spell another message's operation.
  const run = { ...sent, message: { kind: "run", runId: "7" } };
  const third = await loader.loadThumbnail(run);
  assert.notEqual(third.image.id, first.image.id);
  assert.deepEqual(
    calls.map((call) => call.payload.target),
    [sent, { ...sent, index: 1 }, run],
  );
  const host = new Host();
  const viewer = await host.loader.loadAttachment(sent);
  assert.equal(viewer.state, "ready");
  assert.deepEqual(host.calls[0].payload, {
    generation: "1",
    previewId: "1",
    target: sent,
  });
  viewer.release();
  assert.equal(host.active.size, 0);
  first.release();
  second.release();
  third.release();
});

test("file descriptions decode the Host fixture exactly and carry no content", async () => {
  const fixture = JSON.parse(
    await readFile(
      new URL("../src/bridge/file_description.fixture", import.meta.url),
      "utf8",
    ),
  );
  for (const value of Object.values(fixture))
    assert.deepEqual(decodeFileDescription(value), value);
  const { image, video, audio, text, missing } = fixture;
  for (const bad of [
    { ...missing, file: video.file },
    { ...video, file: null },
    { ...video, state: "unsupported" },
    { ...video, content: "" },
    { ...video, file: { ...video.file, sizeBytes: 1546 } },
    { ...video, file: { ...video.file, previewable: true } },
    { ...audio, file: { ...audio.file, previewable: true } },
    { ...text, file: { ...text.file, previewable: "true" } },
    { ...text, file: { kind: "file", sizeBytes: "1" } },
    { ...text, file: { ...text.file, path: "C:/secret" } },
    { ...text, file: { ...text.file, open: "default_app" } },
    { ...image, file: { ...image.file, width: 0 } },
    { ...image, file: { ...image.file, height: 16385 } },
    { ...image, file: { ...image.file, sizeBytes: "01" } },
    { ...image, file: { ...image.file, kind: "audio" } },
  ])
    assert.throws(() => decodeFileDescription(bad));
});

test("a description waits out a busy Host and is cancelled with its caller", async () => {
  const calls = [];
  let busy = 1;
  let pending;
  const loader = new FilePreviewLoader(
    async (command, payload) => {
      calls.push({ command, payload });
      if (command === commands.releasePreview)
        return { ...payload, released: true };
      if (busy-- > 0) return { state: "busy", file: null };
      if (payload.target.outputId === "held")
        return new Promise((resolve) => {
          pending = resolve;
        });
      return {
        state: "ready",
        file: { kind: "file", sizeBytes: "3", previewable: false },
      };
    },
    () => "1",
  );
  const target = { kind: "output", taskId: "3", runId: "7", outputId: "done" };
  assert.deepEqual(await loader.describe(target), {
    state: "ready",
    file: { kind: "file", sizeBytes: "3", previewable: false },
  });
  assert.deepEqual(
    calls.map((call) => [call.command, call.payload]),
    [
      [commands.describeFile, { generation: "1", previewId: "1", target }],
      [commands.describeFile, { generation: "1", previewId: "2", target }],
    ],
  );
  const controller = new AbortController();
  const held = loader.describe(
    { ...target, outputId: "held" },
    { signal: controller.signal },
  );
  while (!pending) await new Promise((resolve) => setImmediate(resolve));
  controller.abort();
  assert.deepEqual(calls.at(-1).payload, { generation: "1", previewId: "3" });
  pending({ state: "ready", file: { kind: "video", sizeBytes: "20" } });
  await assert.rejects(held, { name: "AbortError" });
});

test("descriptions wait out a full window queue instead of failing", async () => {
  const held = [];
  let described = 0;
  const loader = new FilePreviewLoader(
    (command, payload) =>
      command === commands.describeFile
        ? new Promise((resolve) => {
            described++;
            held.push(() =>
              resolve({
                state: "ready",
                file: { kind: "video", sizeBytes: "20" },
              }),
            );
          })
        : Promise.resolve({ ...payload, released: true }),
    () => "1",
  );
  const target = { kind: "output", taskId: "3", runId: "7", outputId: "a" };
  // Two in flight and eight waiting is a full queue; the rest keep asking.
  const asked = Array.from({ length: 14 }, () => loader.describe(target));
  let settled = 0;
  for (const request of asked) void request.then(() => settled++);
  while (settled < asked.length) {
    for (const finish of held.splice(0)) finish();
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
  assert.equal(described, 14);
});

test("a fit of an original past the WebView limits says the original's size", async () => {
  const fixture = JSON.parse(
    await readFile(
      new URL("../src/bridge/file_preview_fitted.fixture", import.meta.url),
      "utf8",
    ),
  );
  const decoded = decodeFilePreview(fixture);
  assert.deepEqual(decoded.image.original, { width: 6016, height: 6016 });
  assert.equal(decoded.image.width, 2880);
  for (const change of [
    // A fit is re-encoded, within its own limits and never past the original.
    { mediaType: "image/webp" },
    { width: 4097, height: 100 },
    { width: 2881, height: 2881 },
    { original: { width: 2000, height: 2000 } },
    { original: { width: 6016 } },
    { original: { width: 16385, height: 6016 } },
    { sizeBytes: "10485761" },
  ])
    assert.throws(
      () =>
        decodeFilePreview({
          ...fixture,
          image: { ...fixture.image, ...change },
        }),
      /Invalid Host contract/,
    );
  const host = new Host();
  host.width = 2880;
  host.height = 2880;
  host.original = { width: 6016, height: 6016 };
  const result = await host.loader.load(referenceTarget("7", "wallpaper"));
  assert.equal(result.state, "ready");
  assert.deepEqual(result.image.original, { width: 6016, height: 6016 });
  result.release();
  host.original = null;
  const original = await host.loader.load(referenceTarget("7", "small"));
  assert.equal(original.image.original, null);
  original.release();
});

const address = (index) =>
  `zero://app/preview/${String(index).padStart(48, "0")}`;
const version = "00000000000000a1";
const handedOver = (kind, values = {}) => ({
  ...empty,
  state: "ready",
  [kind]: {
    address: address(1),
    version,
    sizeBytes: String(png.length),
    securityEpoch: "1",
    ...(kind === "image"
      ? { mediaType: "image/png", width: 1, height: 1, original: null }
      : { mediaType: kind === "video" ? "video/mp4" : "audio/mpeg" }),
    ...values,
  },
});
/** A Host that hands every preview over at an address of its own. */
function addressLoader(
  answer,
  load = async () => new Blob([png], { type: "image/png" }),
) {
  const calls = [];
  const loader = new FilePreviewLoader(
    async (command, payload) => {
      calls.push([command, payload.previewId]);
      if (command === commands.releasePreview)
        return { ...payload, released: true };
      assert.ok(
        [commands.previewFile, commands.mediaPreview].includes(command),
        `${command} reads what an address stands for`,
      );
      return typeof answer === "function" ? answer(payload) : answer;
    },
    () => "1",
    undefined,
    async (...request) => {
      calls.push(["load", request[0]]);
      return load(...request);
    },
  );
  loader.observeSecurityEpoch("1");
  return { calls, loader };
}

test("a preview address is the Host's own and says whose content it is", () => {
  assert.equal(
    decodeFilePreview(handedOver("image")).image.address,
    address(1),
  );
  assert.equal(
    decodeFilePreview(
      handedOver("video", {
        address: `https://native-sdk-app.localhost/preview/${"a".repeat(48)}`,
      }),
    ).video.version,
    version,
  );
  for (const values of [
    { address: `https://example.com/preview/${"0".repeat(48)}` },
    { address: `zero://app/preview/${"0".repeat(47)}` },
    { address: `zero://app/preview/../${"0".repeat(48)}` },
    { address: `${address(1)}?x` },
    { version: "1" },
    { token: "0".repeat(48) },
  ])
    for (const kind of ["image", "video", "audio"])
      assert.throws(() => decodeFilePreview(handedOver(kind, values)));
  const full = { ...empty, state: "error", reason: "capacity" };
  assert.equal(decodeFilePreview(full).reason, "capacity");
  assert.throws(() => decodeFilePreview({ ...full, state: "unsupported" }));
});

test("an image is loaded from its address, kept as its bytes and given back at once", async () => {
  const { calls, loader } = addressLoader(handedOver("image"));
  const result = await loader.load(referenceTarget("7", "a"));
  assert.deepEqual(calls, [
    [commands.previewFile, "1"],
    ["load", address(1)],
    [commands.releasePreview, "1"],
  ]);
  assert.equal(result.image.version, version);
  assert.equal(result.image.bytes.size, png.length);
  const { src } = result.image;
  const shown = await fetch(src);
  assert.deepEqual(Buffer.from(await shown.arrayBuffer()), png);
  result.release();
  assert.equal(result.image.bytes, null);
  await assert.rejects(fetch(src), "a released picture keeps its URL");
  assert.equal(calls.length, 3);
  // An attachment's original takes the same way under its own command.
  await loader.loadAttachment({ kind: "draftAttachment", token: "a" });
  assert.equal(calls[3][0], commands.mediaPreview);
});

test("an image that is refused, cut short or cancelled is given back and shows nothing", async () => {
  for (const load of [
    async () => {
      throw Error("404");
    },
    async () => new Blob([png.subarray(1)]),
  ]) {
    const { calls, loader } = addressLoader(handedOver("image"), load);
    const result = await loader.load(referenceTarget("7", "a"));
    assert.deepEqual(result, { ...empty, state: "error" });
    assert.deepEqual(calls.at(-1), [commands.releasePreview, "1"]);
  }
  const controller = new AbortController();
  const { calls, loader } = addressLoader(
    handedOver("image"),
    (_address, signal) =>
      new Promise((_resolve, reject) => {
        signal.addEventListener("abort", () => reject(signal.reason));
        controller.abort();
      }),
  );
  await assert.rejects(
    loader.load(referenceTarget("7", "a"), { signal: controller.signal }),
    { name: "AbortError" },
  );
  assert.deepEqual(calls.at(-1), [commands.releasePreview, "1"]);
  assert.equal(
    calls.filter(([command]) => command === commands.releasePreview).length,
    1,
  );
});

test("a video plays from its address, which the Host keeps until it is let go", async () => {
  let lost = 0;
  const released = [];
  const loader = new FilePreviewLoader(
    async (command, payload) => {
      if (command !== commands.releasePreview)
        return handedOver(payload.target.runId === "8" ? "audio" : "video", {
          address: address(payload.previewId),
        });
      if (lost-- > 0) throw Error("the Bridge lost it");
      released.push(payload.previewId);
      return { ...payload, released: true };
    },
    () => "1",
    undefined,
    async () => assert.fail("nothing is read ahead of the player"),
  );
  loader.observeSecurityEpoch("1");
  const played = [];
  for (const run of ["7", "8", "7", "7"])
    played.push(await loader.load(referenceTarget(run, "a")));
  assert.deepEqual(
    played.map(({ video, audio }) => (video ?? audio).src),
    [1, 2, 3, 4].map(address),
  );
  assert.equal(played[0].video.version, version);
  assert.deepEqual(released, []);
  // A fifth finds no room, and is not kept by the Host either.
  const fifth = await loader.load(referenceTarget("7", "a"));
  assert.equal(fifth.reason, "capacity");
  assert.deepEqual(released, ["5"]);
  // A release the Bridge lost is asked for again.
  lost = 1;
  let told = 0;
  played[0].video.subscribe(() => told++);
  played[0].release();
  played[0].release();
  await new Promise((resolve) => setImmediate(resolve));
  assert.deepEqual(released, ["5", "1"]);
  assert.equal(told, 1);
  assert.equal(played[0].video.src, "");
  // A new security epoch, and a new connection, let go of every one.
  loader.observeSecurityEpoch("2");
  await new Promise((resolve) => setImmediate(resolve));
  assert.deepEqual(released, ["5", "1", "2", "3", "4"]);
  assert.equal(played[1].audio.valid(), false);
});

test("a Host with no room left for another file to play says so", async () => {
  const { loader } = addressLoader({
    ...empty,
    state: "error",
    reason: "capacity",
  });
  assert.deepEqual(await loader.load(referenceTarget("7", "a")), {
    ...empty,
    state: "error",
    reason: "capacity",
  });
});
