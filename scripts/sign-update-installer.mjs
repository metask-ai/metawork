import { execFileSync } from "node:child_process";
import { createPrivateKey, createPublicKey, sign, verify } from "node:crypto";
import { readFileSync } from "node:fs";
import path from "node:path";
import process from "node:process";
import { fileURLToPath, pathToFileURL } from "node:url";

const repositoryRoot = fileURLToPath(new URL("../", import.meta.url));
export const publicKeyPath = path.join(
  repositoryRoot,
  "src",
  "product",
  "update_public_key.txt",
);
const pkcs8Prefix = Buffer.from("302e020100300506032b657004220420", "hex");
const spkiPrefix = Buffer.from("302a300506032b6570032100", "hex");

export function readPublicKey(file = publicKeyPath) {
  const key = Buffer.from(readFileSync(file, "utf8").trim(), "base64");
  if (key.length !== 32)
    throw new Error(
      `${file} does not hold a 32-byte Ed25519 public key; in-app installation is not provisioned`,
    );
  return key;
}

/** The private seed the Sparkle `generate_keys` tool keeps in the login keychain. */
export function readKeychainSeed() {
  const text = execFileSync(
    "/usr/bin/security",
    [
      "find-generic-password",
      "-s",
      "https://sparkle-project.org",
      "-a",
      "ed25519",
      "-w",
    ],
    { encoding: "utf8", stdio: ["ignore", "pipe", "inherit"] },
  );
  return Buffer.from(text.trim(), "base64");
}

export function installerEntry({ installer, url, seed, publicKey }) {
  if (seed.length !== 32)
    throw new Error("the update signing key must be a 32-byte Ed25519 seed");
  const privateKey = createPrivateKey({
    key: Buffer.concat([pkcs8Prefix, seed]),
    format: "der",
    type: "pkcs8",
  });
  const derived = createPublicKey(privateKey)
    .export({ format: "der", type: "spki" })
    .subarray(spkiPrefix.length);
  if (!derived.equals(publicKey))
    throw new Error(
      "the update signing key does not match src/product/update_public_key.txt",
    );
  const signature = sign(null, installer, privateKey);
  const check = createPublicKey({
    key: Buffer.concat([spkiPrefix, publicKey]),
    format: "der",
    type: "spki",
  });
  if (!verify(null, installer, check, signature))
    throw new Error("the installer signature does not verify");
  return {
    url,
    size: installer.length,
    signature: signature.toString("base64"),
  };
}

if (
  process.argv[1] &&
  pathToFileURL(path.resolve(process.argv[1])).href === import.meta.url
) {
  const [installerPath, url, ...rest] = process.argv.slice(2);
  if (!installerPath || !url || rest.length > 0)
    throw new Error(
      "usage: node scripts/sign-update-installer.mjs <installer.exe> <download URL>",
    );
  const seed = process.env.METAWORK_UPDATE_SIGNING_SEED_FILE
    ? Buffer.from(
        readFileSync(
          process.env.METAWORK_UPDATE_SIGNING_SEED_FILE,
          "utf8",
        ).trim(),
        "base64",
      )
    : readKeychainSeed();
  const entry = installerEntry({
    installer: readFileSync(installerPath),
    url,
    seed,
    publicKey: readPublicKey(),
  });
  console.log(JSON.stringify(entry, null, 2));
}
