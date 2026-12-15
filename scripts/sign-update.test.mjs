import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { createPrivateKey, sign } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import {
  checkArchive,
  ephemeralKey,
  expectedRelease,
  publicKeyFromSeed,
  releaseContext,
  requireReleaseArchive,
  signFeed,
  testRelease,
  verifyFeed,
} from "./sign-update.mjs";

const root = fileURLToPath(new URL("../", import.meta.url));
const python = process.platform === "win32" ? "python" : "python3";

// Small archives with the fields `native update sign` reads: a macOS .app
// with its plist and a thin Mach-O header, and a Windows install image with
// its install configuration, launcher and executable.
function writeArchive(
  file,
  target,
  { identity, metadata, config },
  keys = [config.publicKey, ...config.publicKeys],
) {
  const cpu = { "macos-aarch64": "0x0100000c", "macos-x86_64": "0x01000007" };
  const machine = { "windows-x86_64": "0x8664", "windows-aarch64": "0xaa64" };
  execFileSync(python, [
    "-I",
    "-c",
    `
import json, plistlib, struct, sys, zipfile
archive, target, bundle, name, version, kind, keys = sys.argv[1:]
with zipfile.ZipFile(archive, "w") as z:
    if target.startswith("macos-"):
        z.writestr("MetaWork.app/Contents/Info.plist", plistlib.dumps(dict(
            CFBundleIdentifier=bundle, CFBundleVersion=version,
            CFBundleExecutable=name, CFBundlePackageType="APPL")))
        z.writestr("MetaWork.app/Contents/MacOS/" + name, struct.pack("<II", 0xfeedfacf, int(kind, 16)))
        z.writestr("MetaWork.app/Contents/Resources/native-update.keys", keys)
    else:
        z.writestr("native-install.json", json.dumps(dict(
            format=1, bundle_id=bundle, name=name, display_name="MetaWork",
            version=version, executable=name + ".exe",
            update_public_keys=keys)))
        z.writestr("native-launcher.exe", b"MZ")
        header = bytearray(0x200)
        header[0:2] = b"MZ"
        header[0x3c:0x40] = struct.pack("<I", 0x80)
        header[0x80:0x84] = b"PE\\0\\0"
        header[0x84:0x86] = struct.pack("<H", int(kind, 16))
        z.writestr("bin/" + name + ".exe", bytes(header))
`,
    file,
    target,
    identity.bundleId,
    identity.executableName,
    metadata.version,
    cpu[target] ?? machine[target],
    keys.join(","),
  ]);
}

function signedEnvelope(privateKeySeed, release) {
  const der = Buffer.concat([
    Buffer.from("302e020100300506032b657004220420", "hex"),
    readFileSync(privateKeySeed),
  ]);
  const key = createPrivateKey({ key: der, format: "der", type: "pkcs8" });
  const payload = Buffer.from(JSON.stringify(release));
  return Buffer.from(
    JSON.stringify({
      payload: payload.toString("base64"),
      signature: sign(null, payload, key).toString("base64"),
    }),
  );
}

test("every release target's archive passes the SDK signer and the readback", async (t) => {
  const dir = mkdtempSync(path.join(tmpdir(), "metawork-update-check-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const context = releaseContext(root);
  for (const target of [
    "macos-aarch64",
    "macos-x86_64",
    "windows-x86_64",
    "windows-aarch64",
  ]) {
    const archive = path.join(dir, `${target}.zip`);
    writeArchive(archive, target, context);
    await checkArchive(archive, target, context);
  }
});

test("a release feed binds this app, version, target, channel and archive", async (t) => {
  const dir = mkdtempSync(path.join(tmpdir(), "metawork-update-feed-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const real = releaseContext(root);
  const primary = ephemeralKey(mkdtempSync(path.join(dir, "primary-")));
  const backup = ephemeralKey(mkdtempSync(path.join(dir, "backup-")));
  const other = ephemeralKey(mkdtempSync(path.join(dir, "other-")));
  const keys = [primary.publicKey, backup.publicKey];
  const context = {
    ...real,
    config: { ...real.config, publicKey: keys[0], publicKeys: [keys[1]] },
  };
  const target = "windows-x86_64";
  const archive = path.join(dir, "app.zip");
  writeArchive(archive, target, context);

  // The primary key signs; installs trusting either key verify. The backup
  // signs a feed every install trusts as well, which a key change relies on.
  for (const seed of [primary.seed, backup.seed]) {
    const feed = signFeed(archive, target, seed, context, keys);
    await verifyFeed(archive, target, feed, context, keys);
    await verifyFeed(archive, target, feed, context, [
      seed === primary.seed ? keys[0] : keys[1],
    ]);
  }
  const feed = signFeed(archive, target, primary.seed, context, keys);
  const release = JSON.parse(
    Buffer.from(JSON.parse(feed).payload, "base64").toString("utf8"),
  );
  const expected = expectedRelease(target, context);
  assert.equal(release.archive_url, expected.url);
  assert.equal(release.channel, "stable");
  assert.notEqual(release.allow_downgrade, true);

  // A key the app does not trust signs nothing, and verifies nothing.
  assert.throws(
    () => signFeed(archive, target, other.seed, context, keys),
    /private update key does not match|UpdateKeyMismatch/u,
  );
  await assert.rejects(
    verifyFeed(archive, target, feed, context, [other.publicKey]),
    /Invalid update signature/u,
  );
  // The SDK refuses an archive built for another architecture.
  assert.throws(
    () => signFeed(archive, "windows-aarch64", primary.seed, context, keys),
    /architecture|UpdateArchitectureMismatch/u,
  );
  // A changed payload no longer matches its signature.
  const envelope = JSON.parse(feed);
  envelope.payload = Buffer.from(
    JSON.stringify({ ...release, channel: "beta" }),
  ).toString("base64");
  await assert.rejects(
    verifyFeed(
      archive,
      target,
      Buffer.from(JSON.stringify(envelope)),
      context,
      keys,
    ),
    /Invalid update signature/u,
  );
  // Correctly signed releases that are not this publication.
  for (const change of [
    { allow_downgrade: true },
    { archive_url: "https://downloads.metask-ai.com/metawork/other.zip" },
    { version: "0.0.1" },
    { target: "windows-aarch64" },
  ])
    await assert.rejects(
      verifyFeed(
        archive,
        target,
        signedEnvelope(primary.seed, { ...release, ...change }),
        context,
        keys,
      ),
      /expected publication/u,
    );
  // The archive fetched back must be the bytes the feed signed.
  const modified = readFileSync(archive);
  modified[modified.length - 1] ^= 1;
  writeFileSync(archive, modified);
  await assert.rejects(
    verifyFeed(archive, target, feed, context, keys),
    /signed size and SHA-256/u,
  );
});

test("release feeds refuse the placeholder keys app.zon names until the release keys exist", (t) => {
  const context = releaseContext(root);
  const placeholders = [
    context.config.publicKey,
    ...context.config.publicKeys,
  ].some((key) =>
    [
      "XziiGGCmH5nZmJNwb/+3MOhruPUvkmB1PgM1UO7uczk=",
      "Ygwp+wQM9WDEWWCLAkIYfnx7hj/oITUZAh8oR0egYcw=",
    ].includes(key),
  );
  if (!placeholders) return t.skip("app.zon names the release keys");
  const dir = mkdtempSync(path.join(tmpdir(), "metawork-update-refuse-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const key = ephemeralKey(dir);
  // A release-named archive whose app trusts what app.zon names: the
  // placeholders themselves are what stops it.
  const archive = path.join(
    dir,
    `metawork-${context.metadata.version}-windows-x64.zip`,
  );
  writeArchive(archive, "windows-x86_64", context);
  const result = spawnSync(
    process.execPath,
    [
      path.join(root, "scripts/sign-update.mjs"),
      "sign",
      archive,
      "windows-x86_64",
      "--private-key",
      key.seed,
    ],
    { encoding: "utf8" },
  );
  assert.equal(result.status, 1);
  assert.match(result.stderr, /A release feed needs the release update keys/u);
});

test("the signer takes no URL, no channel and no downgrade from its caller", () => {
  const source = readFileSync(
    new URL("./sign-update.mjs", import.meta.url),
    "utf8",
  );
  assert.doesNotMatch(source, /--allow-downgrade/u);
  // Loopback http only for an acceptance feed: the one archive URL that is
  // not the download host's comes from testRelease, which takes only an
  // *-updatetest archive and a loopback address (tested below).
  assert.equal(source.match(/--allow-loopback-http/gu).length, 1);
  assert.match(
    source,
    /const loopback = !release\.url\.startsWith\("https:\/\/"\);/u,
  );
  for (const flag of ["--url", "--channel"])
    assert.match(source, new RegExp(`"${flag}",\\n\\s+release\\.`, "u"));
  const usage = spawnSync(
    process.execPath,
    [
      path.join(root, "scripts/sign-update.mjs"),
      "sign",
      "a.zip",
      "windows-x86_64",
      "--url",
      "https://x",
    ],
    { encoding: "utf8" },
  );
  assert.equal(usage.status, 1);
  assert.match(usage.stderr, /usage:/u);
});

const signer = path.join(root, "scripts/sign-update.mjs");
const runSigner = (args) =>
  spawnSync(process.execPath, [signer, ...args], {
    cwd: root,
    encoding: "utf8",
  });

test("the release step refuses an acceptance build's *-updatetest archive", (t) => {
  const dir = mkdtempSync(path.join(tmpdir(), "metawork-update-test-refuse-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const context = releaseContext(root);
  const archive = path.join(
    dir,
    `metawork-${context.metadata.version}-windows-x64-updatetest.zip`,
  );
  writeArchive(archive, "windows-x86_64", context);
  const key = ephemeralKey(dir);
  const result = runSigner([
    "sign",
    archive,
    "windows-x86_64",
    "--private-key",
    key.seed,
  ]);
  assert.notEqual(result.status, 0);
  assert.match(
    result.stderr,
    /never signs an acceptance build's -updatetest archive/u,
  );
});

test("an acceptance feed signs only *-updatetest archives, at a loopback address, with its test key", async (t) => {
  const dir = mkdtempSync(path.join(tmpdir(), "metawork-update-test-feed-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const context = releaseContext(root);
  const target = "windows-x86_64";
  const next = "9.9.9";
  const nextContext = {
    ...context,
    metadata: { ...context.metadata, version: next },
  };
  const archive = path.join(dir, `metawork-${next}-windows-x64-updatetest.zip`);
  writeArchive(archive, target, nextContext);
  const url = `http://127.0.0.1:8123/metawork-${next}-windows-x64-updatetest.zip`;

  // test-key writes a seed and prints its public key.
  const seed = path.join(dir, "test.key");
  const generated = runSigner(["test-key", seed]);
  assert.equal(generated.status, 0, generated.stderr);
  const publicKey = generated.stdout.trim();
  assert.equal(publicKeyFromSeed(readFileSync(seed)), publicKey);

  const output = path.join(dir, "native-update.json");
  const signed = runSigner([
    "test-feed",
    archive,
    target,
    "--private-key",
    seed,
    "--url",
    url,
    "--version",
    next,
    "--output",
    output,
  ]);
  assert.equal(signed.status, 0, signed.stderr);
  const release = testRelease(archive, target, { url, version: next }, context);
  await verifyFeed(
    archive,
    target,
    readFileSync(output),
    context,
    [publicKey],
    release,
  );
  // A build trusting app.zon's keys, not the test key, rejects it.
  await assert.rejects(
    verifyFeed(
      archive,
      target,
      readFileSync(output),
      context,
      [context.config.publicKey],
      release,
    ),
    /Invalid update signature/u,
  );

  // Not an acceptance archive, or not a loopback address: nothing is signed.
  assert.throws(
    () =>
      testRelease(
        path.join(dir, "metawork-9.9.9-windows-x64.zip"),
        target,
        {
          url,
        },
        context,
      ),
    /signs only -updatetest archives/u,
  );
  for (const elsewhere of [
    "https://downloads.metask-ai.com/metawork/v9.9.9/x.zip",
    "http://downloads.metask-ai.com/x.zip",
    "http://10.0.0.1/x.zip",
  ])
    assert.throws(
      () => testRelease(archive, target, { url: elsewhere }, context),
      /loopback http/u,
    );
});

test("a release feed is signed only for an archive whose app trusts exactly app.zon's keys", (t) => {
  const dir = mkdtempSync(path.join(tmpdir(), "metawork-update-archive-keys-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const real = releaseContext(root);
  const primary = ephemeralKey(mkdtempSync(path.join(dir, "primary-")));
  const backup = ephemeralKey(mkdtempSync(path.join(dir, "backup-")));
  const test_ = ephemeralKey(mkdtempSync(path.join(dir, "test-")));
  const context = {
    ...real,
    config: {
      ...real.config,
      publicKey: primary.publicKey,
      publicKeys: [backup.publicKey],
    },
  };
  for (const target of ["windows-x86_64", "macos-aarch64"]) {
    const os = target.startsWith("windows") ? "windows-x64" : "macos-arm64";
    const releaseName = path.join(
      dir,
      `metawork-${real.metadata.version}-${os}.zip`,
    );
    writeArchive(releaseName, target, context);
    requireReleaseArchive(releaseName, target, context.config);
    // An acceptance build renamed to the release name still trusts its test
    // key: the check reads the archive, not its name.
    for (const keys of [
      [test_.publicKey],
      [backup.publicKey, primary.publicKey],
      [primary.publicKey],
      [primary.publicKey, backup.publicKey, test_.publicKey],
    ]) {
      writeArchive(releaseName, target, context, keys);
      assert.throws(
        () => requireReleaseArchive(releaseName, target, context.config),
        /does not trust exactly app\.zon's update keys/u,
        `${target} ${keys.length}`,
      );
    }
  }
});

test("the release step refuses a renamed acceptance build", (t) => {
  const dir = mkdtempSync(path.join(tmpdir(), "metawork-update-renamed-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const context = releaseContext(root);
  const archive = path.join(
    dir,
    `metawork-${context.metadata.version}-windows-x64.zip`,
  );
  const testKey = ephemeralKey(dir);
  writeArchive(archive, "windows-x86_64", context, [testKey.publicKey]);
  for (const command of [
    ["sign", archive, "windows-x86_64", "--private-key", testKey.seed],
    ["verify", archive, "windows-x86_64", path.join(dir, "feed.json")],
  ]) {
    const result = runSigner(command);
    assert.notEqual(result.status, 0);
    assert.match(
      result.stderr,
      /does not trust exactly app\.zon's update keys/u,
    );
  }
});
