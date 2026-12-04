import { spawnSync } from "node:child_process";
import {
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { readNativePackageManifest } from "./package-metadata.mjs";
import { readPublicKey } from "./sign-update-installer.mjs";

const root = fileURLToPath(new URL("../", import.meta.url));
const [archive, url, target, flag, privateKey, ...rest] = process.argv.slice(2);
if (
  !archive ||
  !url ||
  !["macos-aarch64", "macos-x86_64"].includes(target) ||
  flag !== "--private-key" ||
  !privateKey ||
  rest.length > 0
) {
  throw new Error(
    "usage: node scripts/sign-macos-update.mjs <archive.zip> <download URL> <macos-aarch64|macos-x86_64> --private-key <native-update.key>",
  );
}
const address = new URL(url);
if (
  url.length > 4096 ||
  /[\u0000-\u0020\u007f\\]/u.test(url) ||
  !url.startsWith("https://downloads.metask-ai.com/") ||
  address.origin !== "https://downloads.metask-ai.com" ||
  address.username ||
  address.password ||
  url.includes("#")
) {
  throw new Error("the archive URL must use the official HTTPS download host");
}
const archiveStat = statSync(archive);
if (
  !archiveStat.isFile() ||
  archiveStat.size === 0 ||
  archiveStat.size > 2 * 1024 ** 3
) {
  throw new Error(
    "the update ZIP must be a nonempty file no larger than 2 GiB",
  );
}
const { identity, metadata } = readNativePackageManifest(root);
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
        feed_url: "https://metawork.metask-ai.com/manifest.json",
        public_key: readPublicKey().toString("base64"),
        mode: "app",
      },
    }),
  );
  const result = spawnSync(
    process.execPath,
    [
      path.join(root, "node_modules", "@native-sdk", "cli", "bin", "native.js"),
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
      "--private-key",
      path.resolve(privateKey),
      "--output",
      output,
    ],
    { cwd: root, encoding: "utf8" },
  );
  if (result.error) throw result.error;
  if (result.status !== 0) {
    throw new Error(result.stderr || "Native SDK update signing failed");
  }
  process.stdout.write(readFileSync(output, "utf8"));
} finally {
  rmSync(work, { recursive: true, force: true });
}
