import {
  createHash,
  createPublicKey,
  generateKeyPairSync,
  verify,
} from "node:crypto";
import { spawnSync } from "node:child_process";
import {
  createReadStream,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { readNativePackageManifest } from "./package-metadata.mjs";
import {
  readUpdateConfig,
  releaseArchive,
  requireReleaseUpdateKeys,
  trustedUpdateKeys,
  updateTargets,
} from "./update-config.mjs";

// Signs and checks the Native SDK update feed of one release target. The
// archive URL is never an argument: it is the download host's address for
// this version and target (update-config.mjs), so a feed cannot point at
// another host or another version's archive. Feeds never allow downgrades.

const root = fileURLToPath(new URL("../", import.meta.url));
const nativeCli = path.join(root, "node_modules/@native-sdk/cli/bin/native.js");

const usage = [
  "usage:",
  "  node scripts/sign-update.mjs sign <archive.zip> <target> --private-key <seed file> [--output <feed.json>]",
  "  node scripts/sign-update.mjs verify <archive.zip> <target> <feed.json>",
  "  node scripts/sign-update.mjs check <archive.zip> <target>",
  `targets: ${Object.keys(updateTargets).join(", ")}`,
].join("\n");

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

function manifestFor(release, { identity, metadata, config }, keys) {
  return {
    id: identity.bundleId,
    name: identity.executableName,
    version: metadata.version,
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
 * and sign it with `seed`, which the given keys must trust.
 */
export function signFeed(archive, target, seed, context, keys) {
  const release = expectedRelease(target, context);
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
      ],
      { cwd: root, encoding: "utf8" },
    );
    if (result.error) throw result.error;
    if (result.status !== 0)
      throw new Error(result.stderr || "Native SDK update signing failed");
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
export async function verifyFeed(archive, target, feedBytes, context, keys) {
  const release = expectedRelease(target, context);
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

export function releaseContext(repositoryRoot = root) {
  const { identity, metadata } = readNativePackageManifest(repositoryRoot);
  return { identity, metadata, config: readUpdateConfig(repositoryRoot) };
}

async function main(argv) {
  const [command, archive, target, ...rest] = argv;
  const context = releaseContext();
  if (command === "sign") {
    const options = { "--private-key": null, "--output": null };
    for (let index = 0; index < rest.length; index += 2) {
      if (!(rest[index] in options) || rest[index + 1] === undefined)
        throw new Error(usage);
      options[rest[index]] = rest[index + 1];
    }
    if (!archive || !target || !options["--private-key"])
      throw new Error(usage);
    requireReleaseUpdateKeys(context.config, "A release feed");
    const feed = signFeed(
      archive,
      target,
      options["--private-key"],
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
