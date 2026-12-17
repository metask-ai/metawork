// The packaging jobs' check of the Windows update archive they just built
// (ci.yml and release.yml, after `npm run package:windows`): the archive the
// SDK updater installs from must pass the SDK's own signing checks before a
// release depends on it. A key made for this check signs it and is thrown
// away (sign-update.mjs checkArchive); no release key is ever here.
//
//   node scripts/ci/check-update-archive.mjs <x64|arm64>

import { existsSync } from "node:fs";
import path from "node:path";
import process from "node:process";
import { pathToFileURL } from "node:url";
import { repositoryRoot } from "../build.mjs";
import { checkArchive, releaseContext } from "../sign-update.mjs";
import { releaseArchive, updateTargets } from "../update-config.mjs";

const usage = "usage: node scripts/ci/check-update-archive.mjs <x64|arm64>";

/** The update target of a Windows packaging architecture (x64, arm64). */
export function windowsUpdateTarget(architecture) {
  const found = Object.entries(updateTargets).find(
    ([, names]) =>
      names.os === "windows" && names.architecture === architecture,
  );
  if (!found) throw new Error(usage);
  return found[0];
}

/**
 * The update archive `npm run package:windows` left for `architecture`,
 * under the name the release publishes it by.
 */
export function packagedUpdateArchive(architecture, context, root) {
  const target = windowsUpdateTarget(architecture);
  const { fileName } = releaseArchive(
    target,
    context.metadata.version,
    context.identity.executableName,
  );
  const archive = path.join(root, "zig-out", "package", fileName);
  if (!existsSync(archive))
    throw new Error(
      `Expected the Windows ${architecture} update archive ${archive}`,
    );
  return { archive, target };
}

const invokedPath = process.argv[1]
  ? pathToFileURL(path.resolve(process.argv[1])).href
  : null;
if (invokedPath === import.meta.url) {
  try {
    const args = process.argv.slice(2);
    if (args.length !== 1) throw new Error(usage);
    const context = releaseContext(repositoryRoot);
    const { archive, target } = packagedUpdateArchive(
      args[0],
      context,
      repositoryRoot,
    );
    await checkArchive(archive, target, context);
    console.log(`checked ${target} update archive ${archive}`);
  } catch (error) {
    console.error(`error: ${error instanceof Error ? error.message : error}`);
    process.exitCode = 1;
  }
}
