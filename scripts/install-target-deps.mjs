import { copyFile, mkdir } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import {
  agentCoreLocation,
  resolveAgentCorePackage,
} from "./agentcore-package.mjs";
import { runChild } from "./run-child-process.mjs";

const repositoryRoot = fileURLToPath(new URL("../", import.meta.url));
const [targetId] = process.argv.slice(2);
if (process.argv.length !== 3)
  throw new Error("usage: npm run deps:target -- <target-id>");
const { cross, prefix, platform } = agentCoreLocation(repositoryRoot, targetId);
if (cross) {
  await mkdir(path.join(prefix, "frontend"), { recursive: true });
  for (const file of [
    "package.json",
    "package-lock.json",
    "frontend/package.json",
  ]) {
    await copyFile(path.join(repositoryRoot, file), path.join(prefix, file));
  }
  const [os, cpu] = platform.split("-");
  await runChild(
    process.execPath,
    [
      process.env.npm_execpath,
      "ci",
      "--prefix",
      prefix,
      `--os=${os}`,
      `--cpu=${cpu}`,
      "--workspaces=false",
      "--include=dev",
      "--include=optional",
      "--ignore-scripts",
    ],
    {
      cwd: repositoryRoot,
      label: `Install dependencies for ${targetId}`,
      timeoutMs: null,
    },
  );
}
const { root, manifest } = await resolveAgentCorePackage(repositoryRoot, {
  targetId,
});
console.log(`AgentCore ${targetId}@${manifest.version}: ${root}`);
