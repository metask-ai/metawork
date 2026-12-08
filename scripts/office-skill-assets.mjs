import { readFileSync, readdirSync } from "node:fs";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const source = fileURLToPath(
  new URL("../src/product/skill/builtin/office/", import.meta.url),
);
const files = [
  "SKILL.md",
  "references/docx.md",
  "references/pptx.md",
  "references/xlsx.md",
];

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

if (
  process.argv[1] &&
  pathToFileURL(path.resolve(process.argv[1])).href === import.meta.url
) {
  verifyOfficeSkill(process.argv[2]);
  console.log(
    "Verified installed Office Skill and DOCX, PPTX, XLSX references against source",
  );
}
