import { lstatSync, readFileSync, readdirSync } from "node:fs";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

// The built-in Skills an installer carries (app.zon `.resources`), and the
// application reads from `<resources>/skills` (src/app/office_skill_root.zig).
const sourceRoot = fileURLToPath(
  new URL("../src/product/skill/builtin/", import.meta.url),
);
export const officeSkillFiles = ["office/SKILL.md"];

function entries(root) {
  const found = [];
  const visit = (relative) => {
    for (const name of readdirSync(path.join(root, relative)).sort()) {
      const child = relative ? `${relative}/${name}` : name;
      const stat = lstatSync(path.join(root, child));
      if (stat.isDirectory()) {
        found.push(`${child}/`);
        visit(child);
      } else if (stat.isFile()) found.push(child);
      else throw new Error(`Packaged Skill entry is not a file: ${child}`);
    }
  };
  visit("");
  return found;
}

/**
 * Checks that `resourceRoot/skills` holds exactly the built-in Skill files
 * and that each has the source's bytes.
 */
export function verifyOfficeSkill(resourceRoot) {
  const root = path.join(resourceRoot, "skills");
  const expected = ["office/", ...officeSkillFiles].sort();
  const actual = entries(root);
  if (actual.join("\n") !== expected.join("\n"))
    throw new Error(
      `Unexpected built-in Skill resources: ${actual.join(", ") || "none"}`,
    );
  for (const name of officeSkillFiles)
    if (
      !readFileSync(path.join(sourceRoot, name)).equals(
        readFileSync(path.join(root, name)),
      )
    )
      throw new Error(`Packaged built-in Skill differs from source: ${name}`);
}

if (
  process.argv[1] &&
  pathToFileURL(path.resolve(process.argv[1])).href === import.meta.url
) {
  if (!process.argv[2])
    throw new Error("usage: office-skill-assets.mjs <resources directory>");
  verifyOfficeSkill(process.argv[2]);
  console.log("Verified the installed office Skill against its source.");
}
