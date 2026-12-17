import assert from "node:assert/strict";
import {
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import {
  packagedUpdateArchive,
  windowsUpdateTarget,
} from "./ci/check-update-archive.mjs";
import {
  parseUpdateConfig,
  releaseArchive,
  releaseFeedUrl,
  isUpdateTestArtifact,
  requireUpdateTestKey,
  trustedUpdateKeys,
  updateTestArtifactName,
  updateTestManifestName,
  updatesBlock,
  updatesCloseLine,
  updatesOpenLine,
  withPackageManifest,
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
  for (const key of keys)
    assert.equal(Buffer.from(key, "base64").toString("base64"), key);
  for (const key of keys) assert.equal(Buffer.from(key, "base64").length, 32);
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

test("every Windows package's update archive is checked, by one script", () => {
  for (const workflow of [
    ".github/workflows/release.yml",
    ".github/workflows/ci.yml",
  ])
    assert.match(
      read(workflow),
      /run: node scripts\/ci\/check-update-archive\.mjs "\$ARCHITECTURE"/u,
      workflow,
    );
  // The packaging architectures map to update targets through updateTargets.
  assert.equal(windowsUpdateTarget("x64"), "windows-x86_64");
  assert.equal(windowsUpdateTarget("arm64"), "windows-aarch64");
  assert.throws(() => windowsUpdateTarget("x86_64"), /usage:/u);
  // The archive is the one the release publishes under its own name.
  const root = mkdtempSync(path.join(tmpdir(), "metawork-update-archive-"));
  try {
    const context = {
      identity: { executableName: "metawork" },
      metadata: { version: "1.2.3" },
    };
    assert.throws(
      () => packagedUpdateArchive("x64", context, root),
      /Expected the Windows x64 update archive/u,
    );
    const archive = path.join(
      root,
      "zig-out",
      "package",
      "metawork-1.2.3-windows-x64.zip",
    );
    mkdirSync(path.dirname(archive), { recursive: true });
    writeFileSync(archive, "");
    assert.deepEqual(packagedUpdateArchive("x64", context, root), {
      archive,
      target: "windows-x86_64",
    });
    // An acceptance build's archive is not the one the release publishes.
    rmSync(archive);
    writeFileSync(archive.replace(/\.zip$/u, "-updatetest.zip"), "");
    assert.throws(() => packagedUpdateArchive("x64", context, root));
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("an acceptance build packages from a derived manifest that is always removed", async () => {
  const root = mkdtempSync(path.join(tmpdir(), "metawork-package-manifest-"));
  try {
    copyFileSync(
      fileURLToPath(new URL("../app.zon", import.meta.url)),
      path.join(root, "app.zon"),
    );
    const derived = path.join(root, updateTestManifestName);
    assert.equal(
      await withPackageManifest(root, null, (manifest) => manifest),
      path.join(root, "app.zon"),
    );
    const key = Buffer.alloc(32, 9).toString("base64");
    const seen = await withPackageManifest(root, key, (manifest) => {
      assert.equal(manifest, derived);
      return parseUpdateConfig(readFileSync(manifest, "utf8")).publicKey;
    });
    assert.equal(seen, key);
    assert.equal(existsSync(derived), false);
    await assert.rejects(
      withPackageManifest(root, key, async () => {
        throw new Error("packaging failed");
      }),
      /packaging failed/u,
    );
    assert.equal(existsSync(derived), false);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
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
