import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import test from "node:test";
import {
  hasPlaceholderUpdateKeys,
  parseUpdateConfig,
  placeholderUpdateKeyLabels,
  placeholderUpdatePublicKeys,
  releaseArchive,
  releaseFeedUrl,
  isUpdateTestArtifact,
  requireReleaseUpdateKeys,
  requireUpdateTestKey,
  trustedUpdateKeys,
  updateTestArtifactName,
  updatesBlock,
  updatesCloseLine,
  updatesOpenLine,
  withUpdateTestKey,
} from "./update-config.mjs";

const read = (file) =>
  readFileSync(new URL(`../${file}`, import.meta.url), "utf8");

test("app.zon hands updates to the Native SDK on one stable channel", () => {
  const config = parseUpdateConfig(read("app.zon"));
  assert.equal(config.feedUrl, releaseFeedUrl);
  assert.deepEqual(config.channels, ["stable"]);
  assert.equal(config.mode, "app");
  assert.equal(config.checkOnStart, true);
  // A primary key and one offline backup, never the same key twice.
  const keys = trustedUpdateKeys(config);
  assert.equal(keys.length, 2);
  assert.equal(new Set(keys).size, 2);
  // The release keys replaced both placeholders: a half-replaced pair would
  // leave an install trusting a key nobody can sign with.
  assert.equal(hasPlaceholderUpdateKeys(config), false);
  assert.deepEqual(
    keys.filter((key) => placeholderUpdatePublicKeys.includes(key)),
    [],
  );
  for (const key of keys)
    assert.equal(Buffer.from(key, "base64").toString("base64"), key);
  for (const key of keys) assert.equal(Buffer.from(key, "base64").length, 32);
});

test("the placeholder keys are hashes of fixed labels nobody holds a key for", () => {
  assert.deepEqual(
    placeholderUpdatePublicKeys,
    placeholderUpdateKeyLabels.map((label) =>
      createHash("sha256").update(label).digest("base64"),
    ),
  );
  const placeholders = {
    publicKey: placeholderUpdatePublicKeys[0],
    publicKeys: [placeholderUpdatePublicKeys[1]],
  };
  assert.equal(hasPlaceholderUpdateKeys(placeholders), true);
  assert.throws(
    () => requireReleaseUpdateKeys(placeholders, "A signed package"),
    /A signed package needs the release update keys/u,
  );
  const release = { publicKey: "AAAA", publicKeys: ["BBBB"] };
  assert.equal(hasPlaceholderUpdateKeys(release), false);
  requireReleaseUpdateKeys(release, "A signed package");
  // One placeholder left behind still counts.
  assert.equal(
    hasPlaceholderUpdateKeys({
      publicKey: "AAAA",
      publicKeys: [placeholderUpdatePublicKeys[1]],
    }),
    true,
  );
});

test("build.zig strips .updates by the same lines the scripts read it by", () => {
  const build = read("build.zig");
  assert.ok(build.includes(`"\\n${updatesOpenLine}"`));
  assert.ok(build.includes(`"\\n${updatesCloseLine}"`));
  // Only the released build that opts into official checks keeps it.
  assert.match(
    build,
    /if \(!\(distribution and automatic_update_checks\)\) \{\s*const manifest = b\.addWriteFiles\(\)\.add\("app\.zon", withoutUpdates\(b, @embedFile\("app\.zon"\)\)\);\s*runner\.addImport\("app_manifest_zon"/u,
  );
});

test("the .updates block is one fixed-shape block, refused otherwise", () => {
  const manifest = read("app.zon");
  assert.equal(updatesBlock(manifest)[0], updatesOpenLine);
  assert.equal(updatesBlock(manifest).at(-1), updatesCloseLine);
  assert.equal(updatesBlock('.{\n    .id = "x",\n}\n'), null);
  const block = updatesBlock(manifest).join("\n");
  assert.throws(
    () => parseUpdateConfig(`${manifest}\n${block}\n`),
    /more than once/u,
  );
  assert.throws(
    () =>
      parseUpdateConfig(
        manifest.replace(/\n {4}\},\n {4}\.permissions/u, "\n    .permissions"),
      ),
    /unexpected line|closing line/u,
  );
  assert.throws(
    () =>
      parseUpdateConfig(
        manifest.replace(
          '        .mode = "app",\n',
          '        .mode = "app",\n        .extra = true,\n',
        ),
      ),
    /exactly six fields/u,
  );
  assert.throws(
    () => parseUpdateConfig(manifest.replace(/^ {8}\.feed_url = .*\n/mu, "")),
    /exactly one \.feed_url/u,
  );
});

test("release archives live in the version directory under the target's names", () => {
  assert.deepEqual(releaseArchive("windows-x86_64", "1.2.3", "metawork"), {
    fileName: "metawork-1.2.3-windows-x64.zip",
    url: "https://downloads.metask-ai.com/metawork/v1.2.3/metawork-1.2.3-windows-x64.zip",
  });
  assert.equal(
    releaseArchive("windows-aarch64", "1.2.3", "metawork").fileName,
    "metawork-1.2.3-windows-arm64.zip",
  );
  assert.equal(
    releaseArchive("macos-aarch64", "1.2.3", "metawork").fileName,
    "metawork-1.2.3-macos-arm64.zip",
  );
  assert.equal(
    releaseArchive("macos-x86_64", "1.2.3", "metawork").fileName,
    "metawork-1.2.3-macos-x64.zip",
  );
  assert.throws(
    () => releaseArchive("linux-x86_64", "1.2.3", "metawork"),
    /unsupported update target/u,
  );
});

test("tags refuse the placeholder keys and every Windows package is checked", () => {
  const release = read(".github/workflows/release.yml");
  const draft = release.slice(
    release.indexOf("\n  draft:"),
    release.indexOf("\n  windows:"),
  );
  assert.match(
    draft,
    /run: node scripts\/update-config\.mjs --require-release-keys/u,
  );
  for (const workflow of [release, read(".github/workflows/ci.yml")])
    assert.match(
      workflow,
      /node scripts\/sign-update\.mjs check "\$\{archives\[0\]\}" "\$target"/u,
    );
});

test("an acceptance build trusts one test key, never one app.zon trusts, and names its files *-updatetest", () => {
  const manifest = read("app.zon");
  const config = parseUpdateConfig(manifest);
  const key = Buffer.alloc(32, 9).toString("base64");
  const derivedText = withUpdateTestKey(manifest, key);
  const derived = parseUpdateConfig(derivedText);
  assert.equal(derived.publicKey, key);
  assert.deepEqual(derived.publicKeys, []);
  for (const field of ["feedUrl", "channels", "checkOnStart", "mode"])
    assert.deepEqual(derived[field], config[field], field);
  // Only the two key lines change.
  const before = manifest.split(/\r?\n/u);
  const after = derivedText.split(/\r?\n/u);
  assert.equal(after.length, before.length);
  assert.deepEqual(
    after.flatMap((line, index) => (line === before[index] ? [] : [index])),
    [
      before.findIndex((line) => line.startsWith("        .public_key = ")),
      before.findIndex((line) => line.startsWith("        .public_keys = ")),
    ],
  );

  assert.equal(requireUpdateTestKey(key, config), key);
  for (const trusted of trustedUpdateKeys(config))
    assert.throws(
      () => requireUpdateTestKey(trusted, config),
      /must not be a key app\.zon trusts/u,
    );
  for (const malformed of [
    "",
    "not a key",
    Buffer.alloc(31, 1).toString("base64"),
    Buffer.alloc(33, 1).toString("base64"),
    `${key.slice(0, 42)}?=`,
  ])
    assert.throws(
      () => requireUpdateTestKey(malformed, config),
      /base64 Ed25519 public key/u,
    );

  assert.equal(
    updateTestArtifactName("metawork-1.2.3-windows-x64.exe"),
    "metawork-1.2.3-windows-x64-updatetest.exe",
  );
  assert.equal(
    updateTestArtifactName("metawork-1.2.3-macos-arm64.dmg"),
    "metawork-1.2.3-macos-arm64-updatetest.dmg",
  );
  assert.equal(
    isUpdateTestArtifact("out/metawork-1.2.3-windows-x64-updatetest.zip"),
    true,
  );
  assert.equal(
    isUpdateTestArtifact("out/metawork-1.2.3-windows-x64.zip"),
    false,
  );

  // build.zig replaces the same two lines for the runner, and only for the
  // release build that opts into official checks.
  const build = read("build.zig");
  assert.ok(build.includes('"\\n        .public_key = \\""'));
  assert.ok(build.includes('"\\n        .public_keys = .{},"'));
  assert.match(
    build,
    /\} else if \(update_test_key\) \|key\| \{\s*const manifest = b\.addWriteFiles\(\)\.add\("app\.zon", withUpdateTestKey\(b, @embedFile\("app\.zon"\), key\)\);/u,
  );
  assert.match(
    build,
    /if \(!\(distribution and automatic_update_checks\)\)\s*@panic\("-Dupdate-test-key needs/u,
  );
});

test("no release workflow builds with an update test key", () => {
  assert.doesNotMatch(
    read(".github/workflows/release.yml"),
    /update-test-key/u,
  );
});
