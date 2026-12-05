import { lstatSync, readdirSync } from "node:fs";
import path from "node:path";

// The application ships the Office Skill and three Markdown references.
// Interpreters, document libraries and the retired Skill archive stay out.
export function verifyMainPackageStage(directory) {
  const forbidden =
    /^(?:node_modules|node(?:\.exe)?|python(?:[0-9.]*|w)?(?:\.exe)?|python[0-9]+\.dll|libpython.*|soffice(?:\.exe|\.bin)?|libreoffice.*|office-skills\.tar\.gz|office_resources|docx|xlsx|pptx)$|\.(?:whl|pyd)$/iu;
  let files = 0;
  function visit(current) {
    for (const name of readdirSync(current)) {
      const entry = path.join(current, name);
      if (forbidden.test(name))
        throw new Error(
          `Office dependency is not allowed in the main package: ${path.relative(directory, entry)}`,
        );
      const info = lstatSync(entry);
      if (info.isDirectory()) visit(entry);
      else if (info.isFile()) files += 1;
      else throw new Error(`Unsupported main package entry: ${entry}`);
    }
  }
  visit(directory);
  if (files === 0) throw new Error("Main package stage is empty");
  return { files };
}
