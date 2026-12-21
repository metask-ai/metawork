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
  selectsNativeTests,
  selectsUpdateAcceptance,
  selectsWindowsMigration,
} from "./classify-ci-inputs.mjs";

test("documentation alone selects no heavy job", () => {
  assert.deepEqual(
    classifyChangedPaths([
      "docs/validation.md",
      "docs/plans/office-authoring-recut.md",
      "README.md",
      "CONTRIBUTING.md",
    ]),
    { native: [], packaging: [] },
  );
});

test("a Zig change selects the Native tests and not the package", () => {
  for (const paths of [
    ["src/agent/session.zig"],
    ["build.zig"],
    ["tests/agent/lifecycle_test.zig"],
  ])
    assert.deepEqual(classifyChangedPaths(paths), {
      native: paths,
      packaging: [],
    });
});

test("documentation beside code selects the Native tests for the code", () => {
  assert.deepEqual(
    classifyChangedPaths([
      "docs/product-architecture.md",
      "src/product/control/runtime.zig",
      "README.md",
    ]).native,
    ["src/product/control/runtime.zig"],
  );
});

test("every path except unread documentation selects the Native tests", () => {
  for (const input of [
    "frontend/src/app.css",
    "scripts/run-tests.mjs",
    "scripts/classify-ci-inputs.test.mjs",
    "tests/fixtures/mcp_server.mjs",
    "src/product/permission/review/policy.md",
    "src/product/skill/builtin/office/SKILL.md",
    "frontend/src/components/ui/README.md",
    "packaging/windows/migration.nsh",
    ".gitattributes",
    "LICENSE",
    // Read by tests or guards, or by Native tests as a workspace's
    // instructions.
    "AGENTS.md",
    "CLAUDE.md",
    "CHANGELOG.md",
    "docs/architecture.md",
    // Only Markdown under docs/ is documentation.
    "docs/diagram.svg",
    "docs/notes.MD",
    "documentation/guide.md",
  ])
    assert.ok(selectsNativeTests(input), input);
  for (const input of [
    "docs/release.md",
    "docs/plans/memory-v1.md",
    "README.md",
    "CONTRIBUTING.md",
  ])
    assert.equal(selectsNativeTests(input), false, input);
});

test("pull requests run the Native tests from the plan, with no label trigger", () => {
  const workflow = readFileSync(
    new URL("../.github/workflows/ci.yml", import.meta.url),
    "utf8",
  );
  assert.match(workflow, /native: \$\{\{ steps\.select\.outputs\.native \}\}/u);
  assert.match(workflow, /needs\.pr-check-plan\.outputs\.native == 'true'/u);
  assert.match(
    workflow,
    /types: \[opened, synchronize, reopened, ready_for_review\]/u,
  );
  assert.doesNotMatch(workflow, /labeled|github\.event\.label/u);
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

test("distribution changes select the package beside the Native tests", () => {
  const packaging = [
    "packaging/windows/migration.nsh",
    "assets/icons/MetaWork.icon/icon.json",
    "scripts/macos-icon-preflight.mjs",
    "scripts/main-package-contents.mjs",
    "scripts/office-skill-assets.mjs",
    "scripts/update-config.mjs",
    "scripts/sign-update.mjs",
    "src/product/skill/builtin/office/SKILL.md",
    "scripts/package-windows.mjs",
    "scripts/sign-windows-file.mjs",
    "scripts/ci/windows-migration.ps1",
    "scripts/ci/install-nsis.ps1",
  ];
  const paths = ["scripts/run-tests.mjs", ...packaging];
  assert.deepEqual(classifyChangedPaths(paths), { native: paths, packaging });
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
    "native=true\npackaging=true\nmigration=true\nupdates=true\n",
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
