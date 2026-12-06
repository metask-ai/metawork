import { createHash, createPublicKey, verify } from "node:crypto";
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
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import { readNativePackageManifest } from "./package-metadata.mjs";
import { readPublicKey } from "./sign-update-installer.mjs";

const root = fileURLToPath(new URL("../", import.meta.url));
const { positionals, values } = parseArgs({
  allowPositionals: true,
  options: {
    channel: { type: "string", default: "stable" },
    verify: { type: "string" },
    "private-key": { type: "string" },
    "public-key": { type: "string" },
  },
});
const [archive, url, target] = positionals;
if (
  positionals.length !== 3 ||
  !["macos-aarch64", "macos-x86_64"].includes(target) ||
  !["stable", "beta"].includes(values.channel) ||
  Boolean(values.verify) === Boolean(values["private-key"])
) {
  throw new Error(
    "usage: node scripts/sign-macos-update.mjs <archive.zip> <HTTPS URL> <macos-aarch64|macos-x86_64> --channel <stable|beta> (--private-key <seed> | --verify <feed.json>) [--public-key <trusted-public-key-file>]",
  );
}
const { identity, metadata } = readNativePackageManifest(root);
const publicKey = readPublicKey(values["public-key"]);
if (values.verify) {
  await verifyReadback();
} else {
  sign();
}

// The release operator supplies the expected slot and the ZIP fetched back
// from the download host. Never select inputs from the unverified envelope.
async function verifyReadback() {
  const envelope = JSON.parse(readFileSync(values.verify, "utf8"));
  const payload = decodeBase64(envelope.payload);
  const signature = decodeBase64(envelope.signature);
  const key = createPublicKey({
    key: { kty: "OKP", crv: "Ed25519", x: publicKey.toString("base64url") },
    format: "jwk",
  });
  if (!verify(null, payload, key, signature)) {
    throw new Error("Invalid update signature");
  }
  const release = JSON.parse(payload.toString("utf8"));
  if (
    release.bundle_id !== identity.bundleId ||
    release.version !== metadata.version ||
    release.target !== target ||
    release.channel !== values.channel ||
    release.archive_url !== url ||
    new URL(url).protocol !== "https:" ||
    release.allow_downgrade === true
  ) {
    throw new Error("Signed release does not match the expected publication");
  }
  const hash = createHash("sha256");
  let size = 0;
  for await (const chunk of createReadStream(archive)) {
    size += chunk.length;
    if (size > release.archive_bytes) throw new Error("Archive size mismatch");
    hash.update(chunk);
  }
  if (size !== release.archive_bytes || hash.digest("hex") !== release.sha256) {
    throw new Error("Archive does not match the signed size and SHA-256");
  }
}

function decodeBase64(text) {
  const bytes = Buffer.from(text, "base64");
  if (bytes.toString("base64") !== text) throw new Error("Invalid feed base64");
  return bytes;
}

function sign() {
  const work = mkdtempSync(path.join(tmpdir(), "metawork-update-sign-"));
  try {
    const manifest = path.join(work, "app.json");
    const output = path.join(work, "native-update.json");
    writeFileSync(
      manifest,
      JSON.stringify({
        id: identity.bundleId,
        name: identity.executableName,
        version: metadata.version,
        updates: {
          feed_url:
            "https://metawork.metask-ai.com/updates/{channel}/{target}/native-update.json",
          public_key: publicKey.toString("base64"),
          mode: "app",
        },
      }),
    );
    const result = spawnSync(
      process.execPath,
      [
        path.join(
          root,
          "node_modules",
          "@native-sdk",
          "cli",
          "bin",
          "native.js",
        ),
        "update",
        "sign",
        "--manifest",
        manifest,
        "--archive",
        path.resolve(archive),
        "--url",
        url,
        "--target",
        target,
        "--channel",
        values.channel,
        "--private-key",
        path.resolve(values["private-key"]),
        "--output",
        output,
      ],
      { cwd: root, encoding: "utf8" },
    );
    if (result.error) throw result.error;
    if (result.status !== 0) {
      throw new Error(result.stderr || "Native SDK update signing failed");
    }
    process.stdout.write(readFileSync(output));
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
}
