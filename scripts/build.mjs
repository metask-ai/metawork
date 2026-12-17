import path from "node:path";
import process from "node:process";
import { fileURLToPath, pathToFileURL } from "node:url";
import { runChild } from "./run-child-process.mjs";
import { verifyFrontendBuild } from "./verify-frontend-build.mjs";
import { verifyNativeAutomationIsolation } from "./verify-native-automation-isolation.mjs";
import { resolveAgentCorePackage } from "./agentcore-package.mjs";
import { generateRendererWire } from "./generate-renderer-wire.mjs";

export const repositoryRoot = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  "..",
);

// Both dispatchers are invoked through process.execPath because callers outside
// an npm script do not inherit node_modules/.bin on PATH.
const viteCli = path.join(
  repositoryRoot,
  "node_modules",
  "vite",
  "bin",
  "vite.js",
);
export const nativeCli = path.join(
  repositoryRoot,
  "node_modules",
  "@native-sdk",
  "cli",
  "bin",
  "native.js",
);

export async function buildFrontend(
  root = repositoryRoot,
  { outDir, signal, target } = {},
) {
  await generateRendererWire({ signal, target });
  const args = [viteCli, "build"];
  if (outDir) args.push("--outDir", outDir);
  await runChild(process.execPath, args, {
    cwd: path.join(root, "frontend"),
    label: "Renderer build",
    timeoutMs: null,
    signal,
  });
  await verifyFrontendBuild(root, { outDir });
}

/**
 * The Native SDK build arguments. The installed distribution is the release
 * artifact, the only build with official update checks (build.zig); every
 * other build is development or automation.
 */
export function nativeBuildArguments({
  optimize,
  target,
  automation = false,
  distribution = false,
  updateTestKey = null,
  installPrefix,
  frontendDir,
} = {}) {
  if (!target) throw new Error("Native build requires a verified target");
  if (automation && distribution)
    throw new Error("an automation artifact is never the distribution");
  const artifact = automation
    ? "automation"
    : distribution
      ? "release"
      : "development";
  const args = [
    nativeCli,
    "build",
    ".",
    "--yes",
    `-Dtarget=${target}`,
    `-Doptimize=${optimize}`,
    `-Dartifact=${artifact}`,
  ];
  if (automation) args.push("-Dautomation=true");
  if (updateTestKey !== null) args.push(`-Dupdate-test-key=${updateTestKey}`);
  if (installPrefix) args.push(`-Dinstall-prefix=${installPrefix}`);
  if (frontendDir) args.push(`-Dfrontend-dist=${frontendDir}`);
  return args;
}

export async function buildNative(
  root = repositoryRoot,
  {
    optimize,
    target,
    automation = false,
    distribution = false,
    updateTestKey = null,
    installPrefix,
    frontendDir,
    signal,
  } = {},
) {
  const args = nativeBuildArguments({
    optimize,
    target,
    automation,
    distribution,
    updateTestKey,
    installPrefix,
    frontendDir,
  });
  await runChild(process.execPath, args, {
    cwd: root,
    label: `Native ${optimize}${automation ? " automation" : ""} build`,
    timeoutMs: null,
    signal,
  });
}

// The automation-enabled Debug artifact every real desktop harness runs against.
export async function buildAutomationDebugArtifact(
  root = repositoryRoot,
  { targetId } = {},
) {
  const bundle = await resolveAgentCorePackage(
    root,
    targetId ? { targetId } : undefined,
  );
  await buildFrontend(root, { target: bundle.target });
  await buildNative(root, {
    optimize: "Debug",
    target: bundle.target,
    automation: true,
  });
}

const isMain =
  process.argv[1] !== undefined &&
  pathToFileURL(path.resolve(process.argv[1])).href === import.meta.url;
/**
 * `release --distribution` builds the installed distribution (the release
 * artifact); a plain `release` is an optimized development build. A test key
 * is only for the distribution, which build.zig enforces.
 */
export function parseBuildArguments(args) {
  const [mode, ...rest] = args;
  const distribution = rest.includes("--distribution");
  const keyPrefix = "--update-test-key=";
  const keys = rest.filter((value) => value.startsWith(keyPrefix));
  const targets = rest.filter(
    (value) => value !== "--distribution" && !value.startsWith(keyPrefix),
  );
  if (
    (mode !== "debug" && mode !== "release") ||
    targets.length > 1 ||
    targets.some((value) => value.startsWith("--")) ||
    rest.filter((value) => value === "--distribution").length > 1 ||
    (distribution && mode !== "release") ||
    keys.length > 1
  )
    throw new Error(
      "usage: node scripts/build.mjs debug|release [agentcore-target-id] [--distribution [--update-test-key=<base64 key>]]",
    );
  return {
    mode,
    targetId: targets[0],
    distribution,
    updateTestKey: keys.length ? keys[0].slice(keyPrefix.length) : null,
  };
}

if (isMain) {
  const { mode, targetId, distribution, updateTestKey } = parseBuildArguments(
    process.argv.slice(2),
  );

  const bundle = await resolveAgentCorePackage(
    repositoryRoot,
    targetId ? { targetId } : undefined,
  );
  await buildFrontend(repositoryRoot, { target: bundle.target });
  if (mode === "debug") {
    await buildNative(repositoryRoot, {
      optimize: "Debug",
      target: bundle.target,
    });
  } else {
    await buildNative(repositoryRoot, {
      optimize: "ReleaseSafe",
      target: bundle.target,
      distribution,
      updateTestKey,
    });
    await verifyNativeAutomationIsolation();
  }
}
