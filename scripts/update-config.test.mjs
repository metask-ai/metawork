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
  requireReleaseUpdateKeys,
  trustedUpdateKeys,
  updatesBlock,
  updatesCloseLine,
  updatesOpenLine,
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
  // Either both release keys or both placeholders: a half-replaced pair
  // would leave an install trusting a key nobody can sign with as backup.
  const placeholders = keys.filter((key) =>
    placeholderUpdatePublicKeys.includes(key),
  );
  assert.ok(placeholders.length === 0 || placeholders.length === 2);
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
  assert.match(build, /const enable_sdk_updates = (?:true|false);/u);
  // Only the released build that opts into official checks keeps it.
  assert.match(
    build,
    /if \(!\(enable_sdk_updates and distribution and automatic_update_checks\)\) \{\s*const manifest = b\.addWriteFiles\(\)\.add\("app\.zon", withoutUpdates\(b, @embedFile\("app\.zon"\)\)\);\s*runner\.addImport\("app_manifest_zon"/u,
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
