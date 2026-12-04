import { execFile } from "node:child_process";
import { mkdir, readFile, writeFile, rename, rm } from "node:fs/promises";
import { promisify } from "node:util";
import { fileURLToPath, pathToFileURL } from "node:url";
import path from "node:path";
import { format } from "prettier";

const root = fileURLToPath(new URL("../", import.meta.url));
const destination = path.join(root, "frontend/src/bridge/generated-wire.ts");

// The generator runs on the host, but configuring the Zig graph also selects
// the application's AgentCore package. Forward the same target as the app.
export function rendererWireBuildArguments(globalCache, target) {
  const args = [
    "build",
    "generate-renderer-wire",
    "--global-cache-dir",
    globalCache,
  ];
  if (target !== undefined) args.push(`-Dtarget=${target}`);
  return args;
}

export async function generateRendererWire({
  check = false,
  signal,
  target,
} = {}) {
  const globalCache = path.resolve(
    root,
    process.env.ZIG_GLOBAL_CACHE_DIR || ".zig-cache/global",
  );
  // Zig 0.16.0 needs this directory before fetching ZIP dependencies.
  await mkdir(path.join(globalCache, "tmp"), { recursive: true });
  const { stdout } = await promisify(execFile)(
    "zig",
    [...rendererWireBuildArguments(globalCache, target), "--", "--modules"],
    { cwd: root, encoding: "utf8", maxBuffer: 8 * 1024 * 1024, signal },
  );
  const { wire, locations } = JSON.parse(stdout);
  await updateModule(
    path.join(root, "frontend/generated-renderer-locations.ts"),
    locations,
    check,
  );
  await updateModule(destination, wire, check);
}

async function updateModule(file, source, check) {
  const expected = await format(source, { parser: "typescript" });
  const actual = await readFile(file, "utf8").catch((error) => {
    if (error.code === "ENOENT") return null;
    throw error;
  });
  if (actual === expected) return;
  if (check)
    throw new Error(
      "Generated Renderer wire is stale; regenerate with npm run build:debug or npm run dev.",
    );
  const temporary = `${file}.${process.pid}.tmp`;
  try {
    await writeFile(temporary, expected);
    await rename(temporary, file);
  } finally {
    await rm(temporary, { force: true });
  }
}

if (
  process.argv[1] &&
  pathToFileURL(path.resolve(process.argv[1])).href === import.meta.url
) {
  if (process.argv.slice(2).some((argument) => argument !== "--check"))
    throw new Error("usage: generate-renderer-wire.mjs [--check]");
  await generateRendererWire({ check: process.argv.includes("--check") });
}
