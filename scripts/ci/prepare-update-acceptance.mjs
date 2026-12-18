// Builds what the Windows update acceptance (windows-update-acceptance.ps1)
// installs and serves: an acceptance build of this version (N), one of
// N+0.0.1, and feeds for N+0.0.1 signed with the key both builds trust and
// with a key they do not. Both builds are *-updatetest and trust only a key
// made for this run, which nothing keeps.
//
//   node scripts/ci/prepare-update-acceptance.mjs <work directory> <feed port>
//
// Writes <work>/acceptance.json for the acceptance script, the N installer
// beside it, and <work>/served/ for the loopback feed server. app.zon's
// version is raised for the second build and restored afterwards.

import { spawnSync } from "node:child_process";
import {
  copyFileSync,
  mkdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import path from "node:path";
import process from "node:process";
import { fileURLToPath, pathToFileURL } from "node:url";
import { nativeCli } from "../build.mjs";

const root = fileURLToPath(new URL("../../", import.meta.url));

/** The version after `version`: its patch number plus one. */
export function nextPatchVersion(version) {
  const match = /^(\d+)\.(\d+)\.(\d+)$/u.exec(version);
  if (!match) throw new Error(`not a release version: ${version}`);
  return `${match[1]}.${match[2]}.${Number(match[3]) + 1}`;
}

/** app.zon with its top-level `.version` changed to `version`. */
export function withVersion(manifest, version) {
  const line = /^ {4}\.version = "[^"]+",(\r?)$/mu;
  if ((manifest.match(new RegExp(line.source, "gmu")) ?? []).length !== 1)
    throw new Error("app.zon needs exactly one top-level .version line");
  return manifest.replace(line, (_, cr) => `    .version = "${version}",${cr}`);
}

function run(command, args, { capture = false } = {}) {
  const result = spawnSync(command, args, {
    cwd: root,
    encoding: "utf8",
    stdio: capture ? ["ignore", "pipe", "inherit"] : "inherit",
  });
  if (result.error) throw result.error;
  if (result.status !== 0)
    throw new Error(
      `${path.basename(args[0] ?? command)} exited ${result.status}`,
    );
  return capture ? result.stdout.trim() : "";
}

const signer = path.join(root, "scripts", "sign-update.mjs");
const packager = path.join(root, "scripts", "package-windows.mjs");
const packageDir = path.join(root, "zig-out", "package");

function packageWith(key, version) {
  run(process.execPath, [packager, "x64", "--update-test-key", key]);
  const stem = `metawork-${version}-windows-x64-updatetest`;
  return {
    installer: path.join(packageDir, `${stem}.exe`),
    archive: path.join(packageDir, `${stem}.zip`),
  };
}

async function main([work, port]) {
  if (!work || !/^\d+$/u.test(port ?? ""))
    throw new Error(
      "usage: node scripts/ci/prepare-update-acceptance.mjs <work directory> <feed port>",
    );
  const served = path.join(work, "served");
  rmSync(work, { recursive: true, force: true });
  mkdirSync(served, { recursive: true });
  const trustedSeed = path.join(work, "trusted.key");
  const otherSeed = path.join(work, "untrusted.key");
  // The SDK writes each seed and prints its public key.
  const keygen = (seed) =>
    run(
      process.execPath,
      [nativeCli, "update", "keygen", "--private-key", seed],
      { capture: true },
    );
  const trustedKey = keygen(trustedSeed);
  keygen(otherSeed);

  const manifestPath = path.join(root, "app.zon");
  const manifest = readFileSync(manifestPath);
  const oldVersion = /^ {4}\.version = "([^"]+)",\r?$/mu.exec(
    manifest.toString("utf8"),
  )[1];
  const newVersion = nextPatchVersion(oldVersion);

  const old = packageWith(trustedKey, oldVersion);
  const installer = path.join(work, path.basename(old.installer));
  copyFileSync(old.installer, installer);

  let next;
  try {
    writeFileSync(
      manifestPath,
      withVersion(manifest.toString("utf8"), newVersion),
    );
    next = packageWith(trustedKey, newVersion);
  } finally {
    writeFileSync(manifestPath, manifest);
  }
  const archiveName = path.basename(next.archive);
  copyFileSync(next.archive, path.join(served, archiveName));

  const url = `http://127.0.0.1:${port}/archive/${archiveName}`;
  for (const [seed, feed] of [
    [trustedSeed, "trusted.json"],
    [otherSeed, "untrusted.json"],
  ])
    run(process.execPath, [
      signer,
      "test-feed",
      path.join(served, archiveName),
      "windows-x86_64",
      "--private-key",
      seed,
      "--url",
      url,
      "--version",
      newVersion,
      "--output",
      path.join(served, feed),
    ]);
  rmSync(trustedSeed);
  rmSync(otherSeed);

  writeFileSync(
    path.join(work, "acceptance.json"),
    JSON.stringify(
      {
        port: Number(port),
        oldVersion,
        newVersion,
        installer,
        archive: archiveName,
      },
      null,
      2,
    ),
  );
  console.log(
    `prepared ${oldVersion} -> ${newVersion} for the update acceptance in ${work}`,
  );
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
