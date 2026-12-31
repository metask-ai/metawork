import assert from "node:assert/strict";
import test from "node:test";
import {
  parseBuildArguments,
  buildNative,
  nativeBuildArguments,
} from "./build.mjs";

test("ordinary debug and release builds are not the distribution", () => {
  for (const mode of ["debug", "release"]) {
    assert.equal(parseBuildArguments([mode]).distribution, false);
    assert.equal(
      parseBuildArguments([mode, "aarch64-macos"]).distribution,
      false,
    );
  }
  const distribution = parseBuildArguments([
    "release",
    "aarch64-macos",
    "--distribution",
  ]);
  assert.equal(distribution.distribution, true);
  assert.equal(distribution.targetId, "aarch64-macos");
});

test("malformed or duplicate distribution switches fail rather than enabling implicit behavior", () => {
  for (const args of [
    [],
    ["debug", "--distribution"],
    ["release", "--distribution", "--distribution"],
    ["release", "--automatic-update-check"],
    ["release", "--unknown"],
    ["release", "aarch64-macos", "x86_64-macos"],
  ]) {
    assert.throws(() => parseBuildArguments(args), /usage:/);
  }
});

test("automation cannot accidentally launch the distribution", async () => {
  await assert.rejects(
    buildNative(undefined, {
      target: "aarch64-macos.13.0",
      optimize: "Debug",
      automation: true,
      distribution: true,
    }),
    /never the distribution/,
  );
});

test("only the installed distribution builds the release identity", () => {
  const artifact = (options) =>
    nativeBuildArguments({
      target: "aarch64-macos.13.0",
      optimize: "ReleaseSafe",
      ...options,
    }).filter(
      (value) =>
        value.startsWith("-Dartifact=") ||
        value.startsWith("-Dautomatic-update-check") ||
        value.startsWith("-Ddistribution"),
    );
  // The release artifact is the update-checking build: no second switch.
  assert.deepEqual(artifact({ distribution: true }), ["-Dartifact=release"]);
  assert.deepEqual(artifact({}), ["-Dartifact=development"]);
  assert.deepEqual(artifact({ automation: true }), ["-Dartifact=automation"]);
});

test("an update test key reaches the build that build.zig checks it against", () => {
  const key = Buffer.alloc(32, 9).toString("base64");
  assert.equal(
    parseBuildArguments([
      "release",
      "aarch64-macos",
      "--distribution",
      `--update-test-key=${key}`,
    ]).updateTestKey,
    key,
  );
  assert.equal(parseBuildArguments(["release"]).updateTestKey, null);
  assert.throws(
    () =>
      parseBuildArguments([
        "release",
        "--distribution",
        `--update-test-key=${key}`,
        `--update-test-key=${key}`,
      ]),
    /usage:/u,
  );
  const args = nativeBuildArguments({
    target: "aarch64-macos.13.0",
    optimize: "ReleaseSafe",
    distribution: true,
    updateTestKey: key,
  });
  assert.ok(args.includes("-Dartifact=release"));
  assert.ok(args.includes(`-Dupdate-test-key=${key}`));
});
