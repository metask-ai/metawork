import assert from "node:assert/strict";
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
import { fileURLToPath } from "node:url";

import {
  manifestEntries,
  packagerOwnedFiles,
  parseTarget,
  selectsTarget,
} from "./packager-owned-files.mjs";

// Transition T2: remove with scripts/packager-owned-files.mjs.

const root = fileURLToPath(new URL("..", import.meta.url));
const appZon = readFileSync(path.join(root, "app.zon"), "utf8");
const x64 = { platform: "windows", arch: "x86_64" };

/** app.zon with `lines` added at the top of its `key` list. */
function withEntries(manifest, key, lines) {
  const head = `    .${key} = .{\n`;
  assert.ok(manifest.includes(head), `app.zon has a .${key} list`);
  return manifest.replace(
    head,
    head + lines.map((line) => `        ${line},\n`).join(""),
  );
}

function fixtureRoot(files) {
  const dir = mkdtempSync(path.join(tmpdir(), "packager-owned-"));
  for (const file of files) {
    mkdirSync(path.dirname(path.join(dir, file)), { recursive: true });
    writeFileSync(path.join(dir, file), file);
  }
  return dir;
}

test("app.zon's Windows package files are the built-in Skills, file by file", () => {
  const files = packagerOwnedFiles(appZon, x64);
  assert.ok(files.includes("resources/skills/office/SKILL.md"));
  for (const file of files)
    assert.match(file, /^resources\/skills\//u, `${file} is a built-in Skill`);
  // The macOS-only entries stay out.
  for (const entry of [
    ...manifestEntries(appZon, "external_bin"),
    ...manifestEntries(appZon, "resources"),
  ].filter((entry) => !selectsTarget(entry.platforms, x64)))
    assert.deepEqual(entry.platforms, ["macos"]);
  assert.deepEqual(
    packagerOwnedFiles(appZon, { platform: "windows", arch: "aarch64" }),
    files,
  );
});

test("a Windows entry added to app.zon joins the list the retirement scenario removes", () => {
  const dir = fixtureRoot([
    "src/product/skill/builtin/office/SKILL.md",
    "src/product/skill/builtin/office/references/a.md",
    "assets/notice.txt",
    "assets/arm-only.txt",
  ]);
  try {
    let manifest = withEntries(appZon, "resources", [
      '.{ .path = "assets/notice.txt", .target = "licenses/notice.txt", .platforms = .{ "windows" } }',
      '.{ .path = "assets/arm-only.txt", .target = "arm.txt", .platforms = .{"windows-aarch64"} }',
    ]);
    manifest = withEntries(manifest, "external_bin", [
      '.{ .path = "zig-out/windows-package-inputs/helper.exe", .name = "metawork-helper.exe", .platforms = .{"windows-x86_64"} }',
      '.{ .path = "zig-out/windows-package-inputs/tool.exe" }',
    ]);
    assert.deepEqual(packagerOwnedFiles(manifest, x64, { root: dir }), [
      "bin/metawork-helper.exe",
      "bin/tool.exe",
      "resources/licenses/notice.txt",
      "resources/skills/office/SKILL.md",
      "resources/skills/office/references/a.md",
    ]);
    assert.deepEqual(
      packagerOwnedFiles(
        manifest,
        { platform: "windows", arch: "aarch64" },
        { root: dir },
      ),
      [
        "bin/tool.exe",
        "resources/licenses/notice.txt",
        "resources/arm.txt",
        "resources/skills/office/SKILL.md",
        "resources/skills/office/references/a.md",
      ],
    );
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("platform selectors are read as the packager reads them", () => {
  assert.equal(selectsTarget(undefined, x64), true);
  assert.equal(selectsTarget(["windows"], x64), true);
  assert.equal(selectsTarget(["macos", "windows-x86_64"], x64), true);
  assert.equal(selectsTarget(["windows-aarch64"], x64), false);
  assert.equal(selectsTarget(["macos"], x64), false);
  assert.equal(selectsTarget([], x64), false);
  // Selectors the packager cannot parse are skipped, not widened.
  assert.equal(selectsTarget(["windows-arm64"], x64), false);
  assert.equal(selectsTarget(["windows-x86_64-gnu"], x64), false);
  assert.equal(selectsTarget(["macos-x86_64"], x64), false);
});

test("an app.zon entry it cannot read stops the listing", () => {
  for (const line of [
    '.{ .path = "assets/a.txt", .target = "a.txt", .mode = "0755" }',
    '.{ .path = "assets/a.txt", .target = "a.txt", .platforms = "windows" }',
    '.{ .path = "assets/a.txt" }',
    '.{ .path = "assets\\\\a.txt", .target = "a.txt" }',
    '.{ .path = "assets/a.txt", .target = "a.txt", .target = "b.txt" }',
  ])
    assert.throws(
      () => packagerOwnedFiles(withEntries(appZon, "resources", [line]), x64),
      /app\.zon \.resources/u,
      line,
    );
  assert.throws(() => parseTarget("macos"), /usage/u);
  assert.throws(
    () => packagerOwnedFiles(appZon, { platform: "macos" }),
    /Windows/u,
  );
});

test("the retirement scenario lists the packager's files from app.zon and names none itself", () => {
  const scenario = readFileSync(
    path.join(root, "scripts/ci/windows-identity-retire.ps1"),
    "utf8",
  );
  assert.match(
    scenario,
    /& node scripts\/packager-owned-files\.mjs windows-x86_64\b/u,
  );
  const build = scenario.slice(
    scenario.indexOf("function Build-Installer"),
    scenario.indexOf("\n}\n", scenario.indexOf("function Build-Installer")),
  );
  assert.doesNotMatch(
    build,
    /SKILL\.md|resources[\\/]skills|skills[\\/]office/iu,
  );
  // Build-Installer returns the installer's path: the Skill check it runs
  // writes its report to the host, not to the function's output.
  assert.match(
    scenario,
    /function Check-Skills\(\$Resources\) \{\n {4}\$report = & node scripts\/office-skill-assets\.mjs \$Resources \| Out-String\n[\s\S]*?Write-Host \$report\n/u,
  );
});
