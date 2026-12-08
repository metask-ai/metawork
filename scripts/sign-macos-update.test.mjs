import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { readNativePackageManifest } from "./package-metadata.mjs";

const root = fileURLToPath(new URL("../", import.meta.url));
const cli = path.join(root, "scripts/sign-macos-update.mjs");

test("SDK signs each macOS feed slot and readback rejects substitutions", (t) => {
  const dir = mkdtempSync(path.join(tmpdir(), "metawork-feed-test-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  function keygen(name) {
    const seed = path.join(dir, name);
    const pub = seed + ".pub";
    writeFileSync(
      pub,
      execFileSync(process.execPath, [
        path.join(root, "node_modules/@native-sdk/cli/bin/native.js"),
        "update",
        "keygen",
        "--private-key",
        seed,
      ]),
    );
    return { seed, pub };
  }
  const trusted = keygen("trusted");
  const other = keygen("other");
  const { identity, metadata } = readNativePackageManifest(root);
  const url = "https://cdn.example.test/releases/app.zip";
  const feed = path.join(dir, "native-update.json");
  const archive = path.join(dir, "app.zip");
  const python = process.platform === "win32" ? "python" : "python3";

  function run(target, channel, action, file, publicKey = trusted.pub) {
    return spawnSync(
      process.execPath,
      [
        cli,
        archive,
        url,
        target,
        "--channel",
        channel,
        "--public-key",
        publicKey,
        action,
        file,
      ],
      { encoding: "utf8" },
    );
  }
  function accepts(result) {
    assert.equal(result.status, 0, result.stderr);
    return result.stdout;
  }
  function rejects(result, reason) {
    assert.equal(result.status, 1, result.stderr);
    assert.match(result.stderr, reason);
  }
  for (const [target, cpu] of [
    ["macos-aarch64", "0x0100000c"],
    ["macos-x86_64", "0x01000007"],
  ]) {
    // A small .app with the same plist and thin Mach-O fields the SDK checks.
    execFileSync(python, [
      "-c",
      `
import plistlib, struct, sys, zipfile
archive, bundle, name, version, cpu = sys.argv[1:]
with zipfile.ZipFile(archive, "w") as z:
    z.writestr("MetaWork.app/Contents/Info.plist", plistlib.dumps(dict(
        CFBundleIdentifier=bundle, CFBundleVersion=version,
        CFBundleExecutable=name, CFBundlePackageType="APPL")))
    z.writestr("MetaWork.app/Contents/MacOS/" + name, struct.pack("<II", 0xfeedfacf, int(cpu, 16)))
`,
      archive,
      identity.bundleId,
      identity.executableName,
      metadata.version,
      cpu,
    ]);
    for (const channel of ["stable", "beta"]) {
      writeFileSync(
        feed,
        accepts(run(target, channel, "--private-key", trusted.seed)),
      );
      accepts(run(target, channel, "--verify", feed));
    }
  }
  // The last slot written above is the x64 beta feed.
  const target = "macos-x86_64";
  rejects(
    run(target, "beta", "--private-key", other.seed),
    /private update key does not match/,
  );
  rejects(
    run("macos-aarch64", "beta", "--private-key", trusted.seed),
    /architecture named by --target/,
  );
  rejects(
    run(target, "beta", "--verify", feed, other.pub),
    /Invalid update signature/,
  );
  rejects(run(target, "stable", "--verify", feed), /expected publication/);

  const signed = readFileSync(feed);
  const envelope = JSON.parse(signed);
  const payload = JSON.parse(Buffer.from(envelope.payload, "base64"));
  payload.channel = "stable";
  envelope.payload = Buffer.from(JSON.stringify(payload)).toString("base64");
  writeFileSync(feed, JSON.stringify(envelope));
  rejects(run(target, "stable", "--verify", feed), /Invalid update signature/);
  writeFileSync(feed, signed);
  const modified = readFileSync(archive);
  modified[0] ^= 1;
  writeFileSync(archive, modified);
  rejects(run(target, "beta", "--verify", feed), /signed size and SHA-256/);
});
