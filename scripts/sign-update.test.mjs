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
  releaseContext,
  signFeed,
  verifyFeed,
} from "./sign-update.mjs";

const root = fileURLToPath(new URL("../", import.meta.url));
const python = process.platform === "win32" ? "python" : "python3";

// Small archives with the fields `native update sign` reads: a macOS .app
// with its plist and a thin Mach-O header, and a Windows install image with
// its install configuration, launcher and executable.
function writeArchive(file, target, { identity, metadata }) {
  const cpu = { "macos-aarch64": "0x0100000c", "macos-x86_64": "0x01000007" };
  const machine = { "windows-x86_64": "0x8664", "windows-aarch64": "0xaa64" };
  execFileSync(python, [
    "-I",
    "-c",
    `
import json, plistlib, struct, sys, zipfile
archive, target, bundle, name, version, kind = sys.argv[1:]
with zipfile.ZipFile(archive, "w") as z:
    if target.startswith("macos-"):
        z.writestr("MetaWork.app/Contents/Info.plist", plistlib.dumps(dict(
            CFBundleIdentifier=bundle, CFBundleVersion=version,
            CFBundleExecutable=name, CFBundlePackageType="APPL")))
        z.writestr("MetaWork.app/Contents/MacOS/" + name, struct.pack("<II", 0xfeedfacf, int(kind, 16)))
    else:
        z.writestr("native-install.json", json.dumps(dict(
            format=1, bundle_id=bundle, name=name, display_name="MetaWork",
            version=version, executable=name + ".exe")))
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
  const result = spawnSync(
    process.execPath,
    [
      path.join(root, "scripts/sign-update.mjs"),
      "sign",
      path.join(dir, "missing.zip"),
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
  assert.doesNotMatch(source, /--allow-downgrade|--allow-loopback-http/u);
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
