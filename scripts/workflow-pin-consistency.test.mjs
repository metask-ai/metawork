import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";

test("release and CI use the same pinned Windows compiler and migration checks", () => {
  for (const workflow of ["ci", "release"]) {
    const text = readFileSync(
      new URL(`../.github/workflows/${workflow}.yml`, import.meta.url),
      "utf8",
    );
    for (const script of ["install-nsis.ps1", "windows-migration.ps1"]) {
      assert.ok(text.includes(`run: ./scripts/ci/${script}`));
    }
  }
});
