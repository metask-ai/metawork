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
import {
  builtinSkillEntries,
  verifyBuiltinSkillResource,
  verifyOfficeSkill,
} from "./office-skill-assets.mjs";

const read = (name) =>
  readFileSync(new URL(`../${name}`, import.meta.url), "utf8");
const packaged = '.{ .path = "src/product/skill/builtin", .target = "skills" }';

function write(root, relative, data) {
  mkdirSync(path.dirname(path.join(root, relative)), { recursive: true });
  writeFileSync(path.join(root, relative), data);
}

test("the installed built-in Skills must match whatever the source directory holds", (t) => {
  const root = mkdtempSync(path.join(tmpdir(), "metawork-builtin-skills-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const source = path.join(root, "source");
  const resources = path.join(root, "resources");
  write(source, "office/SKILL.md", "skill");
  write(source, "office/notes.md", "added later");
  write(resources, "skills/office/SKILL.md", "skill");
  const options = { sourceRoot: source, appZon: packaged };
  assert.throws(
    () => verifyOfficeSkill(resources, options),
    /Unexpected built-in Skill resources/u,
  );
  write(resources, "skills/office/notes.md", "added later");
  verifyOfficeSkill(resources, options);
  write(resources, "skills/office/notes.md", "changed");
  assert.throws(
    () => verifyOfficeSkill(resources, options),
    /differs from source: office\/notes\.md/u,
  );
  assert.deepEqual(builtinSkillEntries(source), [
    "office/",
    "office/SKILL.md",
    "office/notes.md",
  ]);
});

test("app.zon packages the whole built-in Skill directory on every platform", () => {
  verifyBuiltinSkillResource(read("app.zon"));
  for (const text of [
    '.{ .path = "src/product/skill/builtin/office/SKILL.md", .target = "skills/office/SKILL.md" }',
    '.{ .path = "src/product/skill/builtin", .target = "skills", .platforms = .{"macos"} }',
    "",
  ])
    assert.throws(
      () => verifyBuiltinSkillResource(text),
      /app\.zon must package/u,
    );
  // A build installs the same directory at the same place.
  assert.match(
    read("build.zig"),
    /\.source_dir = b\.path\("src\/product\/skill\/builtin"\),[\s\S]{0,120}?"Resources\/skills" else "resources\/skills"/u,
  );
});
