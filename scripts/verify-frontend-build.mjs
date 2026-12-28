import { readFile, readdir } from "node:fs/promises";
import { fileURLToPath, pathToFileURL } from "node:url";
import path from "node:path";
import process from "node:process";
import { cspPlaceholder, releaseCsp } from "../frontend/csp.mjs";

const defaultRepositoryRoot = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  "..",
);

/** Fetched with the first Office document, and never with the interface. */
const onDemandChunk = /^office-preview-/u;

/** The scripts the page fetches as it starts: what it names, and what each of
 * those imports outright. An `import()` is not one of them. */
async function startScripts(html, assetsPath) {
  const found = new Set();
  const waiting = [
    ...html.matchAll(/(?:src|href)="[^"]*\/([^"/]+\.m?js)"/gu),
  ].map(([, name]) => name);
  for (let name = waiting.pop(); name; name = waiting.pop()) {
    if (found.has(name)) continue;
    found.add(name);
    const source = await readFile(path.join(assetsPath, name), "utf8");
    for (const [, imported] of source.matchAll(
      /\b(?:from|import)\s*["']\.\/([^"']+\.m?js)["']/gu,
    ))
      waiting.push(imported);
  }
  return found;
}

export async function verifyFrontendBuild(
  repositoryRoot = defaultRepositoryRoot,
  { outDir = path.join(repositoryRoot, "frontend", "dist") } = {},
) {
  const indexPath = path.join(outDir, "index.html");
  const html = await readFile(indexPath, "utf8");

  const requiredCsp = `content="${releaseCsp}"`;
  if (!html.includes(requiredCsp)) {
    throw new Error(
      `production index does not contain the required CSP: ${indexPath}`,
    );
  }

  const forbiddenTokens = [
    cspPlaceholder,
    "127.0.0.1",
    "localhost",
    "ws://",
    "'unsafe-inline'",
  ];
  for (const token of forbiddenTokens) {
    if (html.includes(token)) {
      throw new Error(
        `production index contains forbidden token ${token}: ${indexPath}`,
      );
    }
  }

  const assetsPath = path.join(outDir, "assets");
  const assets = await readdir(assetsPath);
  const { rendererChunkFile } =
    await import("../frontend/src/services/renderer-errors.ts");
  for (const asset of assets.filter((name) => name.endsWith(".js"))) {
    if (!rendererChunkFile("/assets/" + asset))
      throw new Error("Unregistered Renderer chunk: " + asset);
  }
  for (const name of await startScripts(html, assetsPath)) {
    if (onDemandChunk.test(name))
      throw new Error(
        `the interface fetches ${name} at every start; it is for Office documents alone`,
      );
  }
  const renderWorker = assets.find((name) => name.startsWith("render-worker"));
  if (renderWorker)
    throw new Error(
      "unused Office render worker in the build: " + renderWorker,
    );
  const styleText = (
    await Promise.all(
      assets
        .filter((name) => name.endsWith(".css"))
        .map((name) => readFile(path.join(assetsPath, name), "utf8")),
    )
  ).join("\n");
  if (styleText.includes("@media (width<="))
    throw new Error(
      "production CSS contains media-query range syntax unsupported by the macOS 13.0 baseline",
    );
  for (const query of [819, 619, 560]) {
    if (!styleText.includes(`@media (max-width:${query}px)`))
      throw new Error(
        `production CSS is missing the ${query}px responsive query`,
      );
  }
  console.log("verified production Renderer CSP");
}

const isMain =
  process.argv[1] !== undefined &&
  pathToFileURL(path.resolve(process.argv[1])).href === import.meta.url;
if (isMain) await verifyFrontendBuild();
