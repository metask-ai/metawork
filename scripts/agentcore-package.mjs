import { readFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

export const agentCorePackage = "@metask-labs/agentcore";
const targets = new Map([
  ["aarch64-macos", "darwin-arm64"],
  ["x86_64-macos", "darwin-x64"],
  ["aarch64-windows-msvc", "win32-arm64"],
  ["x86_64-windows-msvc", "win32-x64"],
]);

export function agentCoreLocation(repositoryRoot, targetId) {
  const host = `${process.platform}-${process.arch}`;
  const platform = targetId === undefined ? host : targets.get(targetId);
  const id = targetId ?? [...targets].find(([, value]) => value === host)?.[0];
  if (!id || !platform)
    throw new Error(`unsupported AgentCore target: ${targetId ?? host}`);
  const cross = platform !== host;
  const prefix = cross
    ? path.join(repositoryRoot, "node_modules", ".metawork-targets", platform)
    : repositoryRoot;
  const root = path.join(
    prefix,
    "node_modules",
    `${agentCorePackage}-${platform}`,
    "bundle",
  );
  const repair = cross ? `npm run deps:target -- ${id}` : "npm ci";
  return { id, platform, prefix, root, cross, repair };
}

export async function resolveAgentCorePackage(
  repositoryRoot,
  { targetId } = {},
) {
  const { id, root, repair } = agentCoreLocation(repositoryRoot, targetId);
  const project = JSON.parse(
    await readFile(path.join(repositoryRoot, "package.json"), "utf8"),
  );
  const expected = project.devDependencies[agentCorePackage];
  let manifest;
  try {
    manifest = JSON.parse(
      await readFile(path.join(root, "manifest.json"), "utf8"),
    );
  } catch (cause) {
    throw new Error(
      `Cannot read AgentCore ${id} at ${root} (expected ${expected}). Repair with ${repair}`,
      { cause },
    );
  }
  if (manifest?.version !== expected || manifest?.target?.id !== id) {
    throw new Error(
      `AgentCore expected ${id}@${expected}, found ${manifest?.target?.id ?? "unknown target"}@${manifest?.version ?? "unknown version"}. Repair with ${repair}`,
    );
  }
  return { root, manifest, target: manifest.target.zig_target };
}

if (
  process.argv[1] &&
  pathToFileURL(path.resolve(process.argv[1])).href === import.meta.url
) {
  const repositoryRoot = fileURLToPath(new URL("../", import.meta.url));
  const bundle = await resolveAgentCorePackage(repositoryRoot, {
    targetId: process.argv[2],
  });
  console.log(bundle.root);
}
