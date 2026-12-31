import { readFileSync, rmSync, writeFileSync } from "node:fs";
import path from "node:path";

// The `.updates` block of app.zon, which the Native SDK updater reads. One
// copy of it serves the runner (build.zig), the packager and the feed
// signer, so this module and build.zig both locate it by the same lines:
// it opens on `    .updates = .{` and closes on the next `    },`.
export const updatesOpenLine = "    .updates = .{";
export const updatesCloseLine = "    },";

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

// An acceptance build (--update-test-key) trusts one test key instead of
// app.zon's and names what it builds *-updatetest; no release step
// publishes such a file (sign-update.mjs release and verify refuse it).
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

// The manifest an acceptance build packages from, written beside app.zon
// (the SDK resolves a manifest's paths from its folder) and removed after
// the packager ran (ignored by git).
export const updateTestManifestName = ".app-updatetest.zon";

/**
 * Runs `pack` with the manifest the packager reads: app.zon, or for an
 * acceptance build (`key`) app.zon trusting `key` alone, written as
 * `updateTestManifestName` and removed afterwards, whatever `pack` does.
 */
export async function withPackageManifest(repositoryRoot, key, pack) {
  const derived = path.join(repositoryRoot, updateTestManifestName);
  rmSync(derived, { force: true });
  const manifest = path.join(repositoryRoot, "app.zon");
  if (key === null) return pack(manifest);
  writeFileSync(
    derived,
    withUpdateTestKey(readFileSync(manifest, "utf8"), key),
  );
  try {
    return await pack(derived);
  } finally {
    rmSync(derived, { force: true });
  }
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
