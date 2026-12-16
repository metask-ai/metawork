import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

// The `.updates` block of app.zon, which the Native SDK updater reads. One
// copy of it serves the runner (build.zig), the packager and the feed
// signer, so this module and build.zig both locate it by the same lines:
// it opens on `    .updates = .{` and closes on the next `    },`.
export const updatesOpenLine = "    .updates = .{";
export const updatesCloseLine = "    },";

// Until the release keys exist, app.zon names two public keys nobody holds
// a private key for: each is the SHA-256 of a fixed label. A build that still
// carries them verifies no feed at all, so it fails closed instead of
// trusting a key someone could sign with. Signed packages, release feeds and
// tagged release builds refuse them (requireReleaseUpdateKeys).
export const placeholderUpdateKeyLabels = Object.freeze([
  "MetaWork update public key placeholder: primary",
  "MetaWork update public key placeholder: backup",
]);
export const placeholderUpdatePublicKeys = Object.freeze(
  placeholderUpdateKeyLabels.map((label) =>
    createHash("sha256").update(label).digest("base64"),
  ),
);

export const releaseFeedUrl =
  "https://downloads.metask-ai.com/metawork/updates/{channel}/{target}/native-update.json";
export const releaseArchiveHost = "https://downloads.metask-ai.com/";

// Every release target, with the names the download host uses for it.
export const updateTargets = Object.freeze({
  "macos-aarch64": Object.freeze({ os: "macos", architecture: "arm64" }),
  "macos-x86_64": Object.freeze({ os: "macos", architecture: "x64" }),
  "windows-x86_64": Object.freeze({ os: "windows", architecture: "x64" }),
  "windows-aarch64": Object.freeze({ os: "windows", architecture: "arm64" }),
});

/** The lines of app.zon's `.updates` block, or null when it has none. */
export function updatesBlock(manifest) {
  const lines = manifest.split(/\r?\n/u);
  const start = lines.indexOf(updatesOpenLine);
  if (start === -1) return null;
  if (lines.indexOf(updatesOpenLine, start + 1) !== -1)
    throw new Error("app.zon declares .updates more than once");
  const end = lines.indexOf(updatesCloseLine, start + 1);
  if (end === -1) throw new Error("app.zon .updates has no closing line");
  return lines.slice(start, end + 1);
}

function stringField(block, name) {
  const matches = block
    .map((line) =>
      line.match(new RegExp(`^        \\.${name} = "([^"]*)",$`, "u")),
    )
    .filter(Boolean);
  if (matches.length !== 1)
    throw new Error(`app.zon .updates needs exactly one .${name}`);
  return matches[0][1];
}

function listField(block, name) {
  const matches = block
    .map((line) =>
      line.match(new RegExp(`^        \\.${name} = \\.\\{(.*)\\},$`, "u")),
    )
    .filter(Boolean);
  if (matches.length !== 1)
    throw new Error(`app.zon .updates needs exactly one .${name}`);
  return [...matches[0][1].matchAll(/"([^"]*)"/gu)].map((match) => match[1]);
}

/** The updater configuration app.zon declares, read field by field. */
export function parseUpdateConfig(manifest) {
  const block = updatesBlock(manifest);
  if (!block) throw new Error("app.zon declares no .updates");
  const fields = block
    .slice(1, -1)
    .filter((line) => !/^\s*(?:\/\/.*)?$/u.test(line));
  for (const line of fields)
    if (!/^        \.[a-z_]+ = /u.test(line))
      throw new Error(`app.zon .updates has an unexpected line: ${line}`);
  const checkOnStart = block.find((line) =>
    /^        \.check_on_start = /u.test(line),
  );
  const config = Object.freeze({
    feedUrl: stringField(block, "feed_url"),
    publicKey: stringField(block, "public_key"),
    publicKeys: Object.freeze(listField(block, "public_keys")),
    channels: Object.freeze(listField(block, "channels")),
    checkOnStart: checkOnStart === "        .check_on_start = true,",
    mode: stringField(block, "mode"),
  });
  if (fields.length !== 6)
    throw new Error("app.zon .updates must declare exactly six fields");
  return config;
}

export function readUpdateConfig(repositoryRoot) {
  return parseUpdateConfig(
    readFileSync(path.join(repositoryRoot, "app.zon"), "utf8"),
  );
}

/** Every key the installed app trusts, primary first. */
export function trustedUpdateKeys(config) {
  return [config.publicKey, ...config.publicKeys];
}

export function hasPlaceholderUpdateKeys(config) {
  return trustedUpdateKeys(config).some((key) =>
    placeholderUpdatePublicKeys.includes(key),
  );
}

/**
 * Refuses the placeholder keys where a release would trust them: a signed
 * package, a release feed, or a tagged release build.
 */
export function requireReleaseUpdateKeys(config, purpose) {
  if (hasPlaceholderUpdateKeys(config))
    throw new Error(
      `${purpose} needs the release update keys, but app.zon still names the placeholders (see "发布更新密钥" in docs/release.md)`,
    );
}

// An acceptance build (--update-test-key) trusts one test key instead of
// app.zon's and names what it builds *-updatetest; no release step
// publishes such a file (sign-update.mjs sign refuses it).
export const updateTestSuffix = "-updatetest";

/** Whether `fileName` is an acceptance build's artifact. */
export function isUpdateTestArtifact(fileName) {
  return path.basename(fileName).includes(updateTestSuffix);
}

/** `fileName` with the acceptance suffix before its extension. */
export function updateTestArtifactName(fileName) {
  const extension = path.extname(fileName);
  return `${fileName.slice(0, fileName.length - extension.length)}${updateTestSuffix}${extension}`;
}

/**
 * Checks an acceptance build's key: a base64 Ed25519 public key that app.zon
 * does not already trust, so a test build never shares a release key.
 */
export function requireUpdateTestKey(key, config) {
  const bytes = Buffer.from(key ?? "", "base64");
  if (
    typeof key !== "string" ||
    key.length !== 44 ||
    bytes.length !== 32 ||
    bytes.toString("base64") !== key
  )
    throw new Error("--update-test-key must be a base64 Ed25519 public key");
  if (trustedUpdateKeys(config).includes(key))
    throw new Error("--update-test-key must not be a key app.zon trusts");
  return key;
}

/**
 * app.zon with `key` as the only key `.updates` trusts: the same two lines
 * build.zig replaces for the runner (withUpdateTestKey), for the packager.
 */
export function withUpdateTestKey(manifest, key) {
  let result = manifest;
  for (const [pattern, line] of [
    [
      /^        \.public_key = "[^"]*",(\r?)$/mu,
      `        .public_key = "${key}",`,
    ],
    [
      /^        \.public_keys = \.\{.*\},(\r?)$/mu,
      "        .public_keys = .{},",
    ],
  ]) {
    const global = new RegExp(pattern.source, "gmu");
    if ((result.match(global) ?? []).length !== 1)
      throw new Error("app.zon .updates needs exactly one line per key field");
    result = result.replace(pattern, (_, cr) => `${line}${cr}`);
  }
  return result;
}

/** The release ZIP's name and download URL for a target and version. */
export function releaseArchive(target, version, executableName) {
  const names = updateTargets[target];
  if (!names) throw new Error(`unsupported update target ${target}`);
  const fileName = `${executableName}-${version}-${names.os}-${names.architecture}.zip`;
  return Object.freeze({
    fileName,
    url: `${releaseArchiveHost}metawork/v${version}/${fileName}`,
  });
}

// `node scripts/update-config.mjs --require-release-keys` fails while
// app.zon still names the placeholders; release.yml runs it on every tag.
const invokedPath = process.argv[1]
  ? pathToFileURL(path.resolve(process.argv[1])).href
  : null;
if (invokedPath === import.meta.url) {
  try {
    if (process.argv.slice(2).join(" ") !== "--require-release-keys")
      throw new Error(
        "usage: node scripts/update-config.mjs --require-release-keys",
      );
    requireReleaseUpdateKeys(
      readUpdateConfig(fileURLToPath(new URL("../", import.meta.url))),
      "A tagged release",
    );
    console.log("app.zon names the release update keys");
  } catch (error) {
    console.error(`error: ${error instanceof Error ? error.message : error}`);
    process.exitCode = 1;
  }
}
