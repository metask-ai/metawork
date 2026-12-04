import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";
import { classify, classifyPullRequest } from "./classify-ci-inputs.mjs";

test("only an all-allowlisted PR waives a job", () => {
  const neither = { native: false, windows: false, macos: false };
  const native = { ...neither, native: true };
  const packages = { ...neither, windows: true, macos: true };
  const all = { ...packages, native: true };
  for (const [files, jobs] of [
    [[], all],
    [["frontend/src/view.ts", "frontend/src/theme.css", "README.md"], neither],
    [
      [
        "docs/a.md",
        "docs/deep/b.md",
        "scripts/test-support/mock.js",
        "scripts/ci.test.mjs",
      ],
      neither,
    ],
    [
      [
        "frontend/src/bridge/__fixtures__/wire.json",
        "frontend/src/bridge/generated-wire.ts",
      ],
      native,
    ],
    [["tests/new-case.txt", "src/top.zig", "src/host/a.zig"], native],
    [["frontend/src/new.svg", "frontend/vite.config.ts"], packages],
    [["frontend/package-lock.json"], packages],
    [["src/resources/policy.md"], all],
    [["new.file"], all],
    [["scripts/subdir/ci.test.mjs"], all],
    [
      [
        "packaging/windows/app.rc",
        "scripts/package-windows.mjs",
        "frontend/src/a.tsx",
      ],
      { ...native, windows: true },
    ],
    [["scripts/package-macos.mjs", "src/a.zig"], { ...native, macos: true }],
    [["packaging/windows/app.rc", "scripts/package-macos.mjs"], all],
  ])
    assert.deepEqual(classify(files), jobs, files.join(", "));
});

test("diff uses the merge base, earlier commits and both sides of renames", (t) => {
  const cwd = mkdtempSync(path.join(tmpdir(), "ci-inputs-"));
  t.after(() => rmSync(cwd, { recursive: true, force: true }));
  const git = (...args) =>
    execFileSync(
      "git",
      ["-c", "user.name=CI", "-c", "user.email=ci@example.invalid", ...args],
      { cwd, encoding: "utf8" },
    ).trim();
  git("init", "-q");
  mkdirSync(path.join(cwd, "src"));
  mkdirSync(path.join(cwd, "frontend/src"), { recursive: true });
  writeFileSync(path.join(cwd, "src/app.zig"), "original");
  writeFileSync(path.join(cwd, "frontend/src/style.css"), "");
  git("add", ".");
  git("commit", "-qm", "base");
  const base = git("rev-parse", "HEAD");
  writeFileSync(path.join(cwd, "src/app.zig"), "host change");
  git("commit", "-qam", "change host");
  writeFileSync(path.join(cwd, "frontend/src/style.css"), "body {}");
  git("commit", "-qam", "style only");
  assert.deepEqual(classifyPullRequest(base, cwd), {
    native: true,
    windows: false,
    macos: false,
  });
  assert.equal(classifyPullRequest("HEAD^", cwd).native, false);
  git("mv", "src/app.zig", "README.md");
  git("commit", "-qm", "rename into an allowlisted path");
  assert.equal(classifyPullRequest("HEAD^", cwd).native, true);
});
