import { execFileSync } from "node:child_process";
import { appendFileSync } from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

// The Native tests run for every change except documentation that nothing
// reads: no build step, test or guard. Every other path, in any language or
// directory, runs them, so no new input has to be registered before it is
// tested. When something starts reading a path below, the path leaves this
// list. Documentation read today, and so not listed:
// - AGENTS.md, and CLAUDE.md, which links to it: a workspace's project
//   instructions, and Native tests use the checkout as a workspace;
// - CHANGELOG.md: architecture-boundaries.test.mjs and release.yml;
// - docs/architecture.md: completion-credential-holders.test.mjs.
const nativeIrrelevantFiles = new Set(["README.md", "CONTRIBUTING.md"]);
const nativeReadDocuments = new Set(["docs/architecture.md"]);

export function selectsNativeTests(file) {
  if (nativeIrrelevantFiles.has(file)) return false;
  return !(
    file.startsWith("docs/") &&
    file.endsWith(".md") &&
    !nativeReadDocuments.has(file)
  );
}

// Of the Native graph only test-shared-session loads the Renderer, which its
// fixtures start from source. The Renderer and the Node tests therefore select
// that step instead of the whole graph, except for what other Native tests also
// read: the contract fixtures build.zig embeds and one script helper.
// classify-ci-inputs.test.mjs fails when another Native input starts reading
// either tree.
const contractFixturePrefix = "frontend/src/contracts/__fixtures__/";
const nativeScriptHelper = "scripts/test-support/windows-powershell.mjs";

export function selectsFullNativeGraph(file) {
  if (!selectsNativeTests(file)) return false;
  if (file.startsWith(contractFixturePrefix) || file === nativeScriptHelper)
    return true;
  return !(
    file.startsWith("frontend/") ||
    file.startsWith("scripts/test-support/") ||
    file === "scripts/renderer-testing-library.mjs" ||
    /^scripts\/[^/]+\.test\.mjs$/u.test(file)
  );
}

const sharedInputs = new Set([
  "package.json",
  "package-lock.json",
  "app.zon",
  "build.zig.zon",
  "build_support/agentcore_bundle.zig",
  "scripts/agentcore-package.mjs",
  "scripts/classify-ci-inputs.mjs",
  ".github/workflows/ci.yml",
  ".github/workflows/release.yml",
]);

const packagingInputs = new Set([
  "scripts/package-macos.mjs",
  "scripts/package-windows.mjs",
  "scripts/build.mjs",
  "scripts/package-metadata.mjs",
  "scripts/main-package-contents.mjs",
  "scripts/office-skill-assets.mjs",
  "scripts/macos-executable-integrity.mjs",
  "scripts/verify-native-automation-isolation.mjs",
  "scripts/verify-frontend-build.mjs",
  "scripts/generate-renderer-wire.mjs",
  "scripts/agentcore-runtime-assets.mjs",
  // The packagers read app.zon's update keys through it, and the packaging
  // job signs each Windows update archive with the signer.
  "scripts/update-config.mjs",
  "scripts/sign-update.mjs",
  "scripts/ci/check-update-archive.mjs",
  "frontend/vite.config.ts",
  "frontend/index.html",
  "frontend/package.json",
]);

// Installers carry this directory (app.zon) and check it file by file.
const builtinSkillPrefix = "src/product/skill/builtin/";

const windowsInputs = new Set([
  "scripts/ci/windows-migration.ps1",
  "scripts/ci/windows-migration-hooks.nsi",
  "scripts/ci/windows-identity-retire.ps1",
  "scripts/packager-owned-files.mjs",
  "scripts/ci/install-nsis.ps1",
  "scripts/sign-windows-file.mjs",
]);

export function selectsWindowsMigration(file) {
  return (
    sharedInputs.has(file) ||
    windowsInputs.has(file) ||
    file.startsWith("packaging/windows/") ||
    file.startsWith("assets/icons/") ||
    file.startsWith(builtinSkillPrefix) ||
    (packagingInputs.has(file) && !file.includes("macos"))
  );
}

// The Windows update acceptance builds two acceptance packages and updates
// one installation to the other on a loopback feed: it follows the update
// path end to end, the installer and the SDK (package.json, app.zon).
const updateInputs = new Set([
  "scripts/ci/prepare-update-acceptance.mjs",
  "scripts/ci/windows-update-acceptance.ps1",
  "scripts/ci/install-nsis.ps1",
  "scripts/test-support/update-feed-server.mjs",
  "scripts/update-config.mjs",
  "scripts/sign-update.mjs",
  "scripts/package-windows.mjs",
  "scripts/build.mjs",
  "src/app/update_log.zig",
  "src/bridge/policy.zig",
  "frontend/src/services/requests/updates.ts",
  "frontend/src/contracts/update-status.ts",
  "frontend/src/features/account/update-model.ts",
  "frontend/src/features/account/hooks.ts",
]);

export function selectsUpdateAcceptance(file) {
  return (
    sharedInputs.has(file) ||
    updateInputs.has(file) ||
    file.startsWith("packaging/windows/")
  );
}

export function classifyChangedPaths(paths) {
  const native = [];
  const packaging = [];
  for (const file of paths) {
    if (selectsNativeTests(file)) native.push(file);
    if (
      sharedInputs.has(file) ||
      windowsInputs.has(file) ||
      packagingInputs.has(file) ||
      file.startsWith("packaging/") ||
      file.startsWith("assets/icons/") ||
      file.startsWith(builtinSkillPrefix)
    ) {
      packaging.push(file);
    }
  }
  return { native, packaging };
}

export function readMergePaths(cwd, candidate) {
  if (!/^[0-9a-f]{40}$/u.test(candidate ?? "")) {
    throw new Error("GITHUB_SHA must identify a PR merge candidate");
  }

  try {
    const options = {
      cwd,
      encoding: "utf8",
      stdio: ["ignore", "pipe", "pipe"],
    };
    const [head, base] = execFileSync(
      "git",
      ["rev-parse", "HEAD", "HEAD^1", "HEAD^2"],
      options,
    )
      .trim()
      .split(/\r?\n/u);
    if (head !== candidate) {
      throw new Error("Checkout HEAD does not match GITHUB_SHA");
    }

    // Comparing with the first parent excludes changes already on the target.
    // Reporting renames as deletes and adds lets either path select a check.
    const diff = execFileSync(
      "git",
      ["diff", "--name-only", "--no-renames", "-z", base, candidate, "--"],
      { ...options, maxBuffer: 8 * 1024 * 1024 },
    );
    return diff.split("\0").filter(Boolean);
  } catch (cause) {
    throw new Error("Cannot read the complete PR merge candidate diff", {
      cause,
    });
  }
}

if (
  process.argv[1] &&
  pathToFileURL(path.resolve(process.argv[1])).href === import.meta.url
) {
  const candidate = process.env.GITHUB_SHA;
  const paths = readMergePaths(process.cwd(), candidate);
  const checks = classifyChangedPaths(paths);
  appendFileSync(
    process.env.GITHUB_STEP_SUMMARY,
    "### Automatic PR checks\n\n" +
      "The paths below select each job. An empty list skips that job.\n\n" +
      "~~~json\n" +
      JSON.stringify(
        { candidate, changedFiles: paths.length, ...checks },
        null,
        2,
      ) +
      "\n~~~\n",
  );
  appendFileSync(
    process.env.GITHUB_OUTPUT,
    "native=" +
      (checks.native.length > 0) +
      "\n" +
      "packaging=" +
      (checks.packaging.length > 0) +
      "\nmigration=" +
      paths.some(selectsWindowsMigration) +
      "\nnative-graph=" +
      (checks.native.some(selectsFullNativeGraph) ? "full" : "renderer") +
      "\nupdates=" +
      paths.some(selectsUpdateAcceptance) +
      "\n",
  );
}
