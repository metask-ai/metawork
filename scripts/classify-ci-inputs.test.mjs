import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import {
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath, pathToFileURL } from "node:url";
import {
  classifyChangedPaths,
  readMergePaths,
  selectsUpdateAcceptance,
  selectsWindowsMigration,
} from "./classify-ci-inputs.mjs";

test("ordinary Renderer and Zig changes select no pre-merge heavy jobs", () => {
  assert.deepEqual(
    classifyChangedPaths([
      "frontend/src/app.css",
      "build.zig",
      "src/agent/session.zig",
    ]),
    { native: [], packaging: [] },
  );
});

test("dependency, product identity, and CI inputs select both heavy jobs", () => {
  const paths = [
    "package-lock.json",
    "app.zon",
    "build.zig.zon",
    "scripts/agentcore-package.mjs",
    ".github/workflows/ci.yml",
  ];
  assert.deepEqual(classifyChangedPaths(paths), {
    native: paths,
    packaging: paths,
  });
});

test("Native test and distribution changes select their respective jobs", () => {
  const native = ["scripts/run-tests.mjs"];
  const packaging = [
    "packaging/windows/migration.nsh",
    "assets/icons/MetaWork.icon/icon.json",
    "scripts/macos-icon-preflight.mjs",
    "scripts/main-package-contents.mjs",
    "scripts/office-skill-assets.mjs",
    "scripts/update-config.mjs",
    "scripts/sign-update.mjs",
    "src/product/skill/builtin/office/SKILL.md",
    // The Windows installer's scripts are not inputs of the Native graph.
    "scripts/package-windows.mjs",
    "scripts/sign-windows-file.mjs",
    "scripts/ci/windows-migration.ps1",
    "scripts/ci/install-nsis.ps1",
  ];
  assert.deepEqual(classifyChangedPaths([...native, ...packaging]), {
    native,
    packaging,
  });
});

test("Windows migration follows installer inputs", () => {
  for (const input of [
    "packaging/windows/migration.nsh",
    "packaging/windows/identity-retire.nsh",
    "scripts/ci/windows-migration.ps1",
    "scripts/ci/windows-identity-retire.ps1",
    "scripts/packager-owned-files.mjs",
    "scripts/package-windows.mjs",
    "app.zon",
    "src/product/skill/builtin/office/SKILL.md",
  ]) {
    assert.ok(selectsWindowsMigration(input), input);
  }
  for (const input of [
    "scripts/package-macos.mjs",
    "frontend/src/app.css",
    "src/agent/session.zig",
    "src/app/instance.zig",
  ]) {
    assert.equal(selectsWindowsMigration(input), false, input);
  }
});

test("the CI entry compares the PR merge candidate with its target parent", (t) => {
  const scratch = mkdtempSync(path.join(tmpdir(), "metawork-ci-plan-"));
  t.after(() => rmSync(scratch, { recursive: true, force: true }));
  const repo = path.join(scratch, "repo");
  mkdirSync(repo);
  const git = (...args) =>
    execFileSync(
      "git",
      [
        "-c",
        "user.name=CI fixture",
        "-c",
        "user.email=ci@example.test",
        "-c",
        "commit.gpgsign=false",
        ...args,
      ],
      { cwd: repo, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] },
    ).trim();

  git("init", "--initial-branch=main");
  const installer = "packaging/windows/installer rules.iss";
  const moved = "installer documentation.md";
  mkdirSync(path.join(repo, "packaging", "windows"), { recursive: true });
  writeFileSync(path.join(repo, installer), "fixture\n");
  git("add", "--", installer);
  git("commit", "-m", "Add installer fixture");

  git("switch", "-c", "review");
  git("mv", "--", installer, moved);
  git("commit", "-m", "Move installer file");
  const topic = git("rev-parse", "HEAD");

  git("switch", "main");
  writeFileSync(path.join(repo, "package-lock.json"), "{}\n");
  git("add", "--", "package-lock.json");
  git("commit", "-m", "Change dependencies on the target branch");
  git("merge", "--no-ff", "-m", "Merge review candidate", "review");
  const candidate = git("rev-parse", "HEAD");

  assert.deepEqual(readMergePaths(repo, candidate).sort(), [moved, installer]);
  assert.throws(
    () => readMergePaths(repo, topic),
    /complete PR merge candidate diff/u,
  );

  const script = fileURLToPath(
    new URL("./classify-ci-inputs.mjs", import.meta.url),
  );
  const output = path.join(scratch, "output");
  const summary = path.join(scratch, "summary");
  execFileSync(process.execPath, [script], {
    cwd: repo,
    env: {
      ...process.env,
      GITHUB_SHA: candidate,
      GITHUB_OUTPUT: output,
      GITHUB_STEP_SUMMARY: summary,
    },
  });
  assert.equal(
    readFileSync(output, "utf8"),
    "native=false\npackaging=true\nmigration=true\nupdates=true\n",
  );
  assert.ok(readFileSync(summary, "utf8").includes(installer));

  const repoUrl = pathToFileURL(repo).href;
  const ciCheckout = path.join(scratch, "ci-checkout");
  git("clone", "--depth=2", repoUrl, ciCheckout);
  assert.deepEqual(readMergePaths(ciCheckout, candidate).sort(), [
    moved,
    installer,
  ]);

  const shallow = path.join(scratch, "shallow");
  git("clone", "--depth=1", repoUrl, shallow);
  assert.throws(
    () => readMergePaths(shallow, candidate),
    /complete PR merge candidate diff/u,
  );
});

test("the Windows update acceptance follows the update path, the installer and the SDK", () => {
  for (const input of [
    "scripts/ci/windows-update-acceptance.ps1",
    "scripts/ci/prepare-update-acceptance.mjs",
    "scripts/test-support/update-feed-server.mjs",
    "scripts/sign-update.mjs",
    "scripts/package-windows.mjs",
    "src/app/update_log.zig",
    "frontend/src/features/account/update-model.ts",
    "packaging/windows/migration.nsh",
    "package-lock.json",
    "app.zon",
    ".github/workflows/ci.yml",
  ])
    assert.ok(selectsUpdateAcceptance(input), input);
  for (const input of [
    "build.zig",
    "src/app.zig",
    "scripts/package-macos.mjs",
    "frontend/src/app.css",
    "docs/release.md",
  ])
    assert.ok(!selectsUpdateAcceptance(input), input);
  const workflow = readFileSync(
    new URL("../.github/workflows/ci.yml", import.meta.url),
    "utf8",
  );
  assert.match(
    workflow,
    /updates: \$\{\{ steps\.select\.outputs\.updates \}\}/u,
  );
  assert.match(workflow, /needs\.pr-check-plan\.outputs\.updates == 'true'/u);
});
