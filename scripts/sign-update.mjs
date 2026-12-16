import {
  createHash,
  createPrivateKey,
  createPublicKey,
  generateKeyPairSync,
  verify,
} from "node:crypto";
import { spawnSync } from "node:child_process";
import {
  createReadStream,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  renameSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { homedir, tmpdir } from "node:os";
import { inflateRawSync } from "node:zlib";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { readNativePackageManifest } from "./package-metadata.mjs";
import {
  isUpdateTestArtifact,
  readUpdateConfig,
  releaseArchive,
  releaseArchiveHost,
  requireReleaseUpdateKeys,
  trustedUpdateKeys,
  updateTargets,
  updateTestSuffix,
} from "./update-config.mjs";

// Signs and checks the Native SDK update feed of one release target. The
// archive URL is never an argument: it is the download host's address for
// this version and target (update-config.mjs), so a feed cannot point at
// another host or another version's archive. Feeds never allow downgrades.
//
// Acceptance builds (*-updatetest, scripts/package-*.mjs --update-test-key)
// get their feeds from `test-feed` alone: a loopback archive URL, signed
// with a test key. `sign`, the release step, refuses their archives.
//
// The release key stays on the release machine: `sign` and `release` take
// its path from --private-key, else METAWORK_UPDATE_SIGNING_KEY, else its
// place in the Native SDK's user folder (defaultSigningKeyPath). Nothing
// here reads, prints or logs the key, and a signing error never names its
// path.

const root = fileURLToPath(new URL("../", import.meta.url));
const nativeCli = path.join(root, "node_modules/@native-sdk/cli/bin/native.js");

/** Where the release machine keeps the path of the primary key's seed. */
export const signingKeyVariable = "METAWORK_UPDATE_SIGNING_KEY";

/** The home folder as the Native SDK's tools find it: HOME, then USERPROFILE. */
export function sdkHome(environment = process.env) {
  return environment.HOME || environment.USERPROFILE || homedir();
}

/**
 * The primary key's place when nothing else names it: the Native SDK's
 * user folder, where the SDK keeps its own signing keys (~/.native/android/
 * debug.keystore), one folder per app id. Never ~/.metawork, whose
 * AGENTS.md the app's Agent reads, and never inside a checkout.
 */
export function defaultSigningKeyPath(home, bundleId) {
  return path.join(home, ".native", "update-keys", bundleId, "update-A.key");
}

/** Whether `candidate` is `folder` itself or inside it. */
function isInside(candidate, folder) {
  const relative = path.relative(path.resolve(folder), path.resolve(candidate));
  return (
    relative === "" ||
    (!relative.startsWith("..") && !path.isAbsolute(relative))
  );
}

const usage = [
  "usage:",
  `  node scripts/sign-update.mjs release <version> [--output <folder>] [--private-key <seed file>]`,
  "  node scripts/sign-update.mjs sign <archive.zip> <target> [--private-key <seed file>] [--output <feed.json>]",
  "  node scripts/sign-update.mjs verify <archive.zip> <target> <feed.json>",
  "  node scripts/sign-update.mjs check <archive.zip> <target>",
  "  node scripts/sign-update.mjs test-key <seed file>",
  `  node scripts/sign-update.mjs test-feed <archive${updateTestSuffix}.zip> <target> --private-key <seed file> --url <http://127.0.0.1:port/...> [--version <version>] [--output <feed.json>]`,
  `targets: ${Object.keys(updateTargets).join(", ")}`,
  `Without --private-key, release and sign take the key's path from ${signingKeyVariable}, else ~/.native/update-keys/<app id>/update-A.key.`,
].join("\n");

/**
 * The release key's path: --private-key, else METAWORK_UPDATE_SIGNING_KEY,
 * else the default place in the home folder when a file is there. A key
 * inside the repository is refused wherever it is named. The key itself is
 * read only by the SDK signer.
 */
export function releaseKeyPath(
  option,
  environment = process.env,
  {
    home = sdkHome(environment),
    bundleId = readNativePackageManifest(root).identity.bundleId,
    exists = existsSync,
    repository = root,
  } = {},
) {
  const fallback = defaultSigningKeyPath(home, bundleId);
  const keyPath =
    option ??
    environment[signingKeyVariable] ??
    (exists(fallback) ? fallback : null);
  if (!keyPath)
    throw new Error(
      `A release feed needs the release key at ${fallback}; or pass --private-key <seed file>, or set ${signingKeyVariable} to its path`,
    );
  if (isInside(keyPath, repository))
    throw new Error(
      "The release key must not be inside the repository; keep it on the release machine outside any checkout",
    );
  return keyPath;
}

/** The publication a feed for this target must describe exactly. */
export function expectedRelease(target, { identity, metadata, config }) {
  if (!updateTargets[target]) throw new Error(usage);
  if (config.channels.length !== 1)
    throw new Error("app.zon .updates must declare exactly one channel");
  return Object.freeze({
    bundleId: identity.bundleId,
    version: metadata.version,
    target,
    channel: config.channels[0],
    url: releaseArchive(target, metadata.version, identity.executableName).url,
  });
}

function manifestFor(release, { identity, config }, keys) {
  return {
    id: identity.bundleId,
    name: identity.executableName,
    version: release.version,
    updates: {
      feed_url: config.feedUrl,
      public_key: keys[0],
      ...(keys.length > 1 ? { public_keys: keys.slice(1) } : {}),
      channels: config.channels,
      mode: config.mode,
    },
  };
}

/**
 * Has `native update sign` check the archive against this app and target
 * and sign it with `seed`, which the given keys must trust. `release` is the
 * download host's publication unless an acceptance feed names its own.
 */
export function signFeed(
  archive,
  target,
  seed,
  context,
  keys,
  release = expectedRelease(target, context),
) {
  const loopback = !release.url.startsWith("https://");
  const work = mkdtempSync(path.join(tmpdir(), "metawork-update-sign-"));
  try {
    const manifest = path.join(work, "app.json");
    const output = path.join(work, "native-update.json");
    writeFileSync(
      manifest,
      JSON.stringify(manifestFor(release, context, keys)),
    );
    const result = spawnSync(
      process.execPath,
      [
        nativeCli,
        "update",
        "sign",
        "--manifest",
        manifest,
        "--archive",
        path.resolve(archive),
        "--url",
        release.url,
        "--target",
        target,
        "--channel",
        release.channel,
        "--private-key",
        path.resolve(seed),
        "--output",
        output,
        ...(loopback ? ["--allow-loopback-http"] : []),
      ],
      { cwd: root, encoding: "utf8" },
    );
    if (result.error) throw result.error;
    if (result.status !== 0) {
      // The signer may name the key's file; an error never repeats it.
      let message = result.stderr || "Native SDK update signing failed";
      for (const name of new Set([seed, path.resolve(seed)]))
        message = message.split(name).join("<release key>");
      throw new Error(message);
    }
    return readFileSync(output);
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
}

function decodeBase64(text) {
  const bytes = Buffer.from(text, "base64");
  if (typeof text !== "string" || bytes.toString("base64") !== text)
    throw new Error("Invalid feed base64");
  return bytes;
}

/**
 * Checks a published feed against the expected publication and the bytes
 * of the archive fetched back. Inputs never come from the unverified feed.
 */
export async function verifyFeed(
  archive,
  target,
  feedBytes,
  context,
  keys,
  release = expectedRelease(target, context),
) {
  const envelope = JSON.parse(feedBytes.toString("utf8"));
  const payload = decodeBase64(envelope.payload);
  const signature = decodeBase64(envelope.signature);
  const signed = keys.some((key) =>
    verify(
      null,
      payload,
      createPublicKey({
        key: {
          kty: "OKP",
          crv: "Ed25519",
          x: Buffer.from(key, "base64").toString("base64url"),
        },
        format: "jwk",
      }),
      signature,
    ),
  );
  if (!signed) throw new Error("Invalid update signature");
  const signedRelease = JSON.parse(payload.toString("utf8"));
  if (
    signedRelease.bundle_id !== release.bundleId ||
    signedRelease.version !== release.version ||
    signedRelease.target !== release.target ||
    signedRelease.channel !== release.channel ||
    signedRelease.archive_url !== release.url ||
    signedRelease.allow_downgrade === true
  )
    throw new Error("Signed release does not match the expected publication");
  const hash = createHash("sha256");
  let size = 0;
  for await (const chunk of createReadStream(archive)) {
    size += chunk.length;
    if (size > signedRelease.archive_bytes)
      throw new Error("Archive does not match the signed size and SHA-256");
    hash.update(chunk);
  }
  if (
    size !== signedRelease.archive_bytes ||
    hash.digest("hex") !== signedRelease.sha256
  )
    throw new Error("Archive does not match the signed size and SHA-256");
}

/** A key pair that lives for one check: its seed file and public key. */
export function ephemeralKey(directory) {
  const { privateKey, publicKey } = generateKeyPairSync("ed25519");
  const seed = path.join(directory, "ephemeral.key");
  writeFileSync(
    seed,
    privateKey.export({ format: "der", type: "pkcs8" }).subarray(-32),
    { mode: 0o600 },
  );
  const publicKeyBase64 = Buffer.from(
    publicKey.export({ format: "jwk" }).x,
    "base64url",
  ).toString("base64");
  return { seed, publicKey: publicKeyBase64 };
}

/**
 * Signs the archive with a key made for this check alone and verifies the
 * result, so a packaging change that breaks the SDK's archive rules fails
 * in CI instead of at release time. No release key is involved.
 */
export async function checkArchive(archive, target, context) {
  const work = mkdtempSync(path.join(tmpdir(), "metawork-update-check-"));
  try {
    const key = ephemeralKey(work);
    const feed = signFeed(archive, target, key.seed, context, [key.publicKey]);
    await verifyFeed(archive, target, feed, context, [key.publicKey]);
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
}

/** One member of a zip, stored or deflated, without zip64; null if absent. */
export function zipMember(buffer, matches) {
  const end = buffer.lastIndexOf(Buffer.from([0x50, 0x4b, 0x05, 0x06]));
  if (end < 0 || end + 22 > buffer.length) throw new Error("not a zip archive");
  const count = buffer.readUInt16LE(end + 10);
  let offset = buffer.readUInt32LE(end + 16);
  const found = [];
  for (let index = 0; index < count; index++) {
    if (buffer.readUInt32LE(offset) !== 0x02014b50)
      throw new Error("corrupt zip central directory");
    const method = buffer.readUInt16LE(offset + 10);
    const compressed = buffer.readUInt32LE(offset + 20);
    const nameLength = buffer.readUInt16LE(offset + 28);
    const extraLength = buffer.readUInt16LE(offset + 30);
    const commentLength = buffer.readUInt16LE(offset + 32);
    const local = buffer.readUInt32LE(offset + 42);
    const name = buffer.toString("utf8", offset + 46, offset + 46 + nameLength);
    offset += 46 + nameLength + extraLength + commentLength;
    if (!matches(name)) continue;
    if (buffer.readUInt32LE(local) !== 0x04034b50)
      throw new Error(`corrupt zip entry ${name}`);
    const start =
      local +
      30 +
      buffer.readUInt16LE(local + 26) +
      buffer.readUInt16LE(local + 28);
    const data = buffer.subarray(start, start + compressed);
    if (method === 0) found.push(data);
    else if (method === 8) found.push(inflateRawSync(data));
    else throw new Error(`unsupported zip compression ${method} in ${name}`);
  }
  if (found.length > 1) throw new Error("the archive repeats its key file");
  return found[0] ?? null;
}

/**
 * The keys the archive's installed app would trust: native-install.json's
 * `update_public_keys` on Windows, the app's native-update.keys on macOS.
 */
export function archiveUpdateKeys(archive, target) {
  const bytes = readFileSync(archive);
  if (target.startsWith("windows-")) {
    const config = zipMember(bytes, (name) => name === "native-install.json");
    if (!config) throw new Error("The archive has no native-install.json");
    const keys = JSON.parse(config.toString("utf8")).update_public_keys;
    if (typeof keys !== "string")
      throw new Error("The archive's native-install.json names no update keys");
    return keys.split(",");
  }
  const keys = zipMember(bytes, (name) =>
    /^[^/]+\.app\/Contents\/Resources\/native-update\.keys$/u.test(name),
  );
  if (!keys) throw new Error("The archive's app has no native-update.keys");
  return keys.toString("utf8").trim().split(",");
}

/**
 * A release feed is signed only for an archive whose app trusts exactly the
 * keys app.zon names: a renamed acceptance build still trusts its test key.
 */
export function requireReleaseArchive(archive, target, config) {
  if (isUpdateTestArtifact(archive))
    throw new Error(
      `A release feed never signs an acceptance build's ${updateTestSuffix} archive`,
    );
  if (
    archiveUpdateKeys(archive, target).join(",") !==
    trustedUpdateKeys(config).join(",")
  )
    throw new Error(
      "The archive's app does not trust exactly app.zon's update keys; a release feed never signs it",
    );
}

/** The base64 public key of a raw 32-byte Ed25519 seed. */
export function publicKeyFromSeed(seed) {
  if (seed.length !== 32) throw new Error("An update key seed is 32 bytes");
  const privateKey = createPrivateKey({
    key: Buffer.concat([
      Buffer.from("302e020100300506032b657004220420", "hex"),
      seed,
    ]),
    format: "der",
    type: "pkcs8",
  });
  return Buffer.from(
    createPublicKey(privateKey).export({ format: "jwk" }).x,
    "base64url",
  ).toString("base64");
}

/**
 * The publication an acceptance feed describes: an *-updatetest archive
 * served from a loopback address, never the download host.
 */
export function testRelease(archive, target, { url, version }, context) {
  if (!isUpdateTestArtifact(archive))
    throw new Error(
      `A test feed signs only ${updateTestSuffix} archives (scripts/package-*.mjs --update-test-key)`,
    );
  let parsed;
  try {
    parsed = new URL(url);
  } catch {
    throw new Error("--url must be an absolute URL");
  }
  if (
    parsed.protocol !== "http:" ||
    !["127.0.0.1", "localhost", "[::1]"].includes(parsed.hostname)
  )
    throw new Error("A test feed's archive URL must be loopback http");
  return Object.freeze({
    ...expectedRelease(target, context),
    ...(version ? { version } : {}),
    url,
  });
}

/**
 * Reads back a release archive from the download host. Only its fixed
 * address for a version is ever requested, and no redirect is followed.
 */
export async function downloadArchive(url) {
  if (!url.startsWith(`${releaseArchiveHost}metawork/v`))
    throw new Error(
      "Release archives are read back from the download host only",
    );
  const response = await fetch(url, { redirect: "error" });
  if (response.status !== 200)
    throw new Error(`The download host answered ${response.status} for ${url}`);
  return Buffer.from(await response.arrayBuffer());
}

/**
 * Signs the feeds of every release target of `version`: reads each archive
 * back from its fixed address on the download host, checks it as `verify`
 * does (no *-updatetest, its app trusts exactly app.zon's keys), signs and
 * verifies its feed, and writes all four under `output` at the paths they
 * are uploaded to (updates/<channel>/<target>/native-update.json). One
 * failure fails the whole command and leaves no feed behind; `output` must
 * not exist yet. `fetchArchive` is the download host; only tests replace it.
 */
export async function signRelease({
  version,
  keyPath,
  output,
  context = releaseContext(),
  fetchArchive = downloadArchive,
}) {
  if (version !== context.metadata.version)
    throw new Error(
      `app.zon declares ${context.metadata.version}; sign ${version}'s feeds from its tag`,
    );
  requireReleaseUpdateKeys(context.config, "A release feed");
  const destination = path.resolve(output);
  if (existsSync(destination))
    throw new Error(`${destination} exists; release feeds go to a new folder`);
  mkdirSync(path.dirname(destination), { recursive: true });
  const staging = mkdtempSync(
    path.join(path.dirname(destination), ".update-feeds-"),
  );
  const work = mkdtempSync(path.join(tmpdir(), "metawork-update-release-"));
  const keys = trustedUpdateKeys(context.config);
  const feeds = [];
  try {
    for (const target of Object.keys(updateTargets)) {
      const release = expectedRelease(target, context);
      const archive = path.join(work, path.posix.basename(release.url));
      writeFileSync(archive, await fetchArchive(release.url));
      try {
        requireReleaseArchive(archive, target, context.config);
      } catch (error) {
        // The download host answers a missing file with a page, not a 404.
        throw new Error(`${release.url}: ${error.message}`);
      }
      const feed = signFeed(archive, target, keyPath, context, keys);
      await verifyFeed(archive, target, feed, context, keys, release);
      const file = path.join(
        "updates",
        release.channel,
        target,
        "native-update.json",
      );
      mkdirSync(path.dirname(path.join(staging, file)), { recursive: true });
      writeFileSync(path.join(staging, file), feed);
      feeds.push(file);
    }
    renameSync(staging, destination);
  } catch (error) {
    rmSync(staging, { recursive: true, force: true });
    throw error;
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
  return feeds;
}

export function releaseContext(repositoryRoot = root) {
  const { identity, metadata } = readNativePackageManifest(repositoryRoot);
  return { identity, metadata, config: readUpdateConfig(repositoryRoot) };
}

function parseOptions(args, names) {
  const options = Object.fromEntries(names.map((name) => [name, null]));
  for (let index = 0; index < args.length; index += 2) {
    if (!(args[index] in options) || args[index + 1] === undefined)
      throw new Error(usage);
    options[args[index]] = args[index + 1];
  }
  return options;
}

async function main(argv) {
  const [command, archive, target, ...rest] = argv;
  const context = releaseContext();
  if (command === "release") {
    // `archive` is the version here, and the options start at `target`.
    const options = parseOptions(argv.slice(2), ["--output", "--private-key"]);
    if (!archive || archive.startsWith("--")) throw new Error(usage);
    const output =
      options["--output"] ??
      path.join(root, "zig-out", "update-feeds", `v${archive}`);
    const feeds = await signRelease({
      version: archive,
      keyPath: releaseKeyPath(options["--private-key"]),
      output,
      context,
    });
    console.log(
      `signed ${feeds.length} feeds for ${archive} into ${output}; upload its updates/ folder to ${releaseArchiveHost}metawork/updates/ last`,
    );
    return;
  }
  if (command === "sign") {
    const options = parseOptions(rest, ["--private-key", "--output"]);
    if (!archive || !target) throw new Error(usage);
    requireReleaseArchive(archive, target, context.config);
    requireReleaseUpdateKeys(context.config, "A release feed");
    const feed = signFeed(
      archive,
      target,
      releaseKeyPath(options["--private-key"]),
      context,
      trustedUpdateKeys(context.config),
    );
    await verifyFeed(
      archive,
      target,
      feed,
      context,
      trustedUpdateKeys(context.config),
    );
    if (options["--output"]) writeFileSync(options["--output"], feed);
    else process.stdout.write(feed);
    return;
  }
  if (command === "verify") {
    if (!archive || !target || rest.length !== 1) throw new Error(usage);
    requireReleaseArchive(archive, target, context.config);
    await verifyFeed(
      archive,
      target,
      readFileSync(rest[0]),
      context,
      trustedUpdateKeys(context.config),
    );
    console.log(`verified ${target} feed and archive`);
    return;
  }
  if (command === "check") {
    if (!archive || !target || rest.length !== 0) throw new Error(usage);
    await checkArchive(archive, target, context);
    console.log(`checked ${target} update archive ${archive}`);
    return;
  }
  if (command === "test-key") {
    // `archive` is the seed file to write here.
    if (!archive || target !== undefined) throw new Error(usage);
    const work = mkdtempSync(path.join(tmpdir(), "metawork-update-key-"));
    try {
      const key = ephemeralKey(work);
      writeFileSync(archive, readFileSync(key.seed), { mode: 0o600 });
      console.log(key.publicKey);
    } finally {
      rmSync(work, { recursive: true, force: true });
    }
    return;
  }
  if (command === "test-feed") {
    const options = {
      "--private-key": null,
      "--url": null,
      "--version": null,
      "--output": null,
    };
    for (let index = 0; index < rest.length; index += 2) {
      if (!(rest[index] in options) || rest[index + 1] === undefined)
        throw new Error(usage);
      options[rest[index]] = rest[index + 1];
    }
    if (!archive || !target || !options["--private-key"] || !options["--url"])
      throw new Error(usage);
    const release = testRelease(
      archive,
      target,
      { url: options["--url"], version: options["--version"] },
      context,
    );
    const keys = [publicKeyFromSeed(readFileSync(options["--private-key"]))];
    const feed = signFeed(
      archive,
      target,
      options["--private-key"],
      context,
      keys,
      release,
    );
    await verifyFeed(archive, target, feed, context, keys, release);
    if (options["--output"]) writeFileSync(options["--output"], feed);
    else process.stdout.write(feed);
    return;
  }
  throw new Error(usage);
}

const invokedPath = process.argv[1]
  ? pathToFileURL(path.resolve(process.argv[1])).href
  : null;
if (invokedPath === import.meta.url) {
  try {
    await main(process.argv.slice(2));
  } catch (error) {
    console.error(`error: ${error instanceof Error ? error.message : error}`);
    process.exitCode = 1;
  }
}
