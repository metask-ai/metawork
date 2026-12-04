import { execFileSync } from "node:child_process";
import { appendFileSync } from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const bridgeFixtures = "frontend/src/bridge/__fixtures__/";
const topLevelDocs = new Set([
  "README.md",
  "CHANGELOG.md",
  "CONTRIBUTING.md",
  "AGENTS.md",
  "CLAUDE.md",
]);

function docsOrNodeTests(file) {
  return (
    topLevelDocs.has(file) ||
    (file.startsWith("docs/") && file.endsWith(".md")) ||
    /^scripts\/[^/]*\.test\.mjs$/u.test(file) ||
    file.startsWith("scripts/test-support/")
  );
}

export function skipsNative(file) {
  return (
    docsOrNodeTests(file) ||
    (file.startsWith("frontend/") &&
      !file.startsWith(bridgeFixtures) &&
      file !== "frontend/src/bridge/generated-wire.ts")
  );
}

export function skipsPackaging(file) {
  return (
    docsOrNodeTests(file) ||
    file.startsWith("tests/") ||
    (file.startsWith("src/") && file.endsWith(".zig")) ||
    (file.startsWith("frontend/src/") && /\.(?:tsx?|css)$/u.test(file)) ||
    file.startsWith(bridgeFixtures)
  );
}

export function classify(files) {
  // An absent diff is insufficient evidence to skip a platform.
  if (files.length === 0) return { native: true, windows: true, macos: true };
  const packaging = files.filter((file) => !skipsPackaging(file));
  return {
    native: !files.every(skipsNative),
    windows: packaging.some((file) => file !== "scripts/package-macos.mjs"),
    macos: packaging.some(
      (file) =>
        file !== "scripts/package-windows.mjs" &&
        !file.startsWith("packaging/windows/"),
    ),
  };
}

export function classifyPullRequest(base, cwd) {
  // NUL-delimit names, and count both paths of a rename (including deletions).
  const diff = execFileSync(
    "git",
    ["diff", "--no-renames", "--name-only", "-z", `${base}...HEAD`, "--"],
    { cwd },
  );
  return classify(diff.toString("utf8").split("\0").filter(Boolean));
}

if (
  process.argv[1] &&
  pathToFileURL(path.resolve(process.argv[1])).href === import.meta.url
) {
  const result = classifyPullRequest(process.env.BASE_SHA, process.cwd());
  appendFileSync(
    process.env.GITHUB_OUTPUT,
    Object.entries(result)
      .map(([job, run]) => `${job}=${run}\n`)
      .join(""),
  );
}
