import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import {
  nextPatchVersion,
  withVersion,
} from "./ci/prepare-update-acceptance.mjs";

const read = (file) =>
  readFileSync(new URL(`../${file}`, import.meta.url), "utf8");

test("the second acceptance build is this version plus one patch, and only the version line changes", () => {
  assert.equal(nextPatchVersion("0.3.8"), "0.3.9");
  assert.equal(nextPatchVersion("1.2.19"), "1.2.20");
  for (const version of ["0.3", "0.3.8-beta", "v0.3.8"])
    assert.throws(() => nextPatchVersion(version), /not a release version/u);
  const manifest = read("app.zon");
  const changed = withVersion(manifest, "9.9.9");
  const before = manifest.split(/\r?\n/u);
  const after = changed.split(/\r?\n/u);
  assert.equal(after.length, before.length);
  const differing = after.flatMap((line, index) =>
    line === before[index] ? [] : [line],
  );
  assert.deepEqual(differing, ['    .version = "9.9.9",']);
  assert.throws(
    () => withVersion(`${manifest}\n    .version = "1.0.0",\n`, "9.9.9"),
    /exactly one top-level \.version line/u,
  );
});

test("the acceptance job, its builds and its scenarios use one loopback feed port", () => {
  const workflow = read(".github/workflows/ci.yml");
  const script = read("scripts/ci/windows-update-acceptance.ps1");
  const port =
    /prepare-update-acceptance\.mjs "\$RUNNER_TEMP\/update-acceptance" (\d+)/u.exec(
      workflow,
    )?.[1];
  assert.ok(port);
  assert.match(
    script,
    new RegExp(
      `^\\$env:NATIVE_SDK_UPDATES_FEED_URL = 'http://127\\.0\\.0\\.1:${port}/\\{channel\\}/\\{target\\}/native-update\\.json'$`,
      "mu",
    ),
  );
  assert.match(
    script,
    new RegExp(`Check \\(\\$plan\\.port -eq ${port}\\)`, "u"),
  );
  // Every scenario the plan names, failures before the good release.
  const order = [
    "No feed server: the check fails on the network",
    "error = 'feed_invalid'",
    "Error = 'signature_invalid'",
    "Error = 'archive_digest'",
    "T1: the release becomes available while the main window is hidden",
    "A second launch while the app runs switches nothing",
    "T3: how long everything under app\\ takes to exit",
    "The next launch switches to",
  ].map((text) => script.indexOf(text.replace("error = ", "Error = ")));
  assert.ok(
    order.every((index) => index > 0),
    String(order),
  );
  assert.deepEqual(
    [...order].sort((a, b) => a - b),
    order,
  );
});
