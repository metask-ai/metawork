import { copyFileSync, mkdirSync, readFileSync, readdirSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const source = fileURLToPath(
  new URL("../src/product/skill/builtin/office/", import.meta.url),
);
const files = [
  "SKILL.md",
  "references/docx.md",
  "references/pptx.md",
  "references/xlsx.md",
];

export function stageOfficeSkill(builtResources, packagedResources) {
  const output = path.join(packagedResources, "skills", "office");
  mkdirSync(path.join(output, "references"), { recursive: true });
  for (const name of files)
    copyFileSync(
      path.join(builtResources, "skills", "office", name),
      path.join(output, name),
    );
  verifyOfficeSkill(packagedResources);
}

export function verifyOfficeSkill(resourceRoot) {
  const root = path.join(resourceRoot, "skills", "office");
  const entries = readdirSync(root, { recursive: true })
    .map((n) => n.split(path.sep).join("/"))
    .sort();
  if (entries.join("\n") !== [...files, "references"].sort().join("\n"))
    throw new Error("Unexpected Office Skill resources");
  for (const name of files)
    if (
      !readFileSync(path.join(source, name)).equals(
        readFileSync(path.join(root, name)),
      )
    )
      throw new Error(`Packaged Office Skill differs: ${name}`);
}
