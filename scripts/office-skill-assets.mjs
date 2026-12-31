import { lstatSync, readFileSync, readdirSync } from "node:fs";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

// The built-in Skills an installer carries and the application reads from
// `<resources>/skills` (src/app/office_skill_root.zig). The expected set is
// whatever src/product/skill/builtin holds: build.zig installs that whole
// directory for a build, and app.zon must package the same directory.
const repositoryRoot = fileURLToPath(new URL("..", import.meta.url));
const builtinSource = "src/product/skill/builtin";

/** Every directory (with a trailing slash) and file under `root`, sorted. */
export function builtinSkillEntries(root) {
  const found = [];
  const visit = (relative) => {
    for (const name of readdirSync(path.join(root, relative)).sort()) {
      const child = relative ? `${relative}/${name}` : name;
      const stat = lstatSync(path.join(root, child));
      if (stat.isDirectory()) {
        found.push(`${child}/`);
        visit(child);
      } else if (stat.isFile()) found.push(child);
      else throw new Error(`Built-in Skill entry is not a file: ${child}`);
    }
  };
  visit("");
  return found.sort();
}

/** app.zon packages the whole built-in directory as `skills`, on every platform. */
export function verifyBuiltinSkillResource(appZon) {
  if (
    !/\.\{\s*\.path\s*=\s*"src\/product\/skill\/builtin"\s*,\s*\.target\s*=\s*"skills"\s*\}/u.test(
      appZon,
    )
  )
    throw new Error(
      `app.zon must package ${builtinSource} as skills on every platform`,
    );
}

/**
 * Checks that `resourceRoot/skills` holds exactly what the source directory
 * holds, each file with the source's bytes.
 */
export function verifyOfficeSkill(
  resourceRoot,
  {
    sourceRoot = path.join(repositoryRoot, builtinSource),
    appZon = readFileSync(path.join(repositoryRoot, "app.zon"), "utf8"),
  } = {},
) {
  verifyBuiltinSkillResource(appZon);
  const expected = builtinSkillEntries(sourceRoot);
  if (!expected.some((entry) => !entry.endsWith("/")))
    throw new Error(`No built-in Skill files under ${sourceRoot}`);
  const root = path.join(resourceRoot, "skills");
  const actual = builtinSkillEntries(root);
  if (actual.join("\n") !== expected.join("\n"))
    throw new Error(
      `Unexpected built-in Skill resources: ${actual.join(", ") || "none"}; expected ${expected.join(", ")}`,
    );
  for (const name of expected.filter((entry) => !entry.endsWith("/")))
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
  console.log("Verified the installed built-in Skills against their source.");
}
