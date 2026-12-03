import { chmod, copyFile, lstat, mkdir, readFile } from "node:fs/promises";
import path from "node:path";

async function readAsset(filePath) {
  const metadata = await lstat(filePath);
  if (
    !metadata.isFile() ||
    metadata.isSymbolicLink() ||
    metadata.size > 128 * 1024 * 1024
  )
    throw new Error(
      `AgentCore runtime asset is not a bounded regular file: ${filePath}`,
    );
  return readFile(filePath);
}

function runtimeAssetPaths(bundle) {
  return [
    bundle.manifest.target.os === "windows" ? "bin/rg.exe" : "bin/rg",
    "bin/ripgrep-LICENSE-MIT",
  ];
}
export async function verifyAgentCoreRuntimeAssets(
  bundle,
  executableDirectory,
  options = {},
) {
  for (const file of runtimeAssetPaths(bundle)) {
    const destinationDirectory =
      file === "bin/ripgrep-LICENSE-MIT"
        ? (options.licenseDirectory ?? executableDirectory)
        : executableDirectory;
    const source = await readAsset(path.join(bundle.root, file));
    const destination = path.join(destinationDirectory, path.basename(file));
    if (!source.equals(await readAsset(destination)))
      throw new Error(
        `AgentCore runtime asset differs from installed package: ${destination}`,
      );
  }
}

export async function stageAgentCoreRuntimeAssets(
  bundle,
  executableDirectory,
  options = {},
) {
  for (const file of runtimeAssetPaths(bundle)) {
    const source = path.join(bundle.root, file);
    const destinationDirectory =
      file === "bin/ripgrep-LICENSE-MIT"
        ? (options.licenseDirectory ?? executableDirectory)
        : executableDirectory;
    await mkdir(destinationDirectory, { recursive: true });
    const destination = path.join(destinationDirectory, path.basename(file));
    await copyFile(source, destination);
    if (file === "bin/rg") await chmod(destination, 0o755);
  }
  await verifyAgentCoreRuntimeAssets(bundle, executableDirectory, options);
}
