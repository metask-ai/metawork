import assert from "node:assert/strict";
import test from "node:test";
import {
  parseBuildArguments,
  buildNative,
  nativeBuildArguments,
} from "./build.mjs";

test("ordinary debug and release builds do not imply an update channel", () => {
  for (const mode of ["debug", "release"]) {
    assert.equal(parseBuildArguments([mode]).automaticUpdateCheck, false);
    assert.equal(
      parseBuildArguments([mode, "aarch64-macos"]).automaticUpdateCheck,
      false,
    );
  }
  const distribution = parseBuildArguments([
    "release",
    "aarch64-macos",
    "--automatic-update-check",
  ]);
  assert.equal(distribution.automaticUpdateCheck, true);
  assert.equal(distribution.targetId, "aarch64-macos");
});

test("malformed or duplicate distribution switches fail rather than enabling implicit behavior", () => {
  for (const args of [
    [],
    ["debug", "--automatic-update-check"],
    ["release", "--automatic-update-check", "--automatic-update-check"],
    ["release", "--unknown"],
    ["release", "aarch64-macos", "x86_64-macos"],
  ]) {
    assert.throws(() => parseBuildArguments(args), /usage:/);
  }
});

test("automation cannot accidentally launch an official update-enabled build", async () => {
  await assert.rejects(
    buildNative(undefined, {
      target: "aarch64-macos.13.0",
      optimize: "Debug",
      automation: true,
      automaticUpdateCheck: true,
    }),
    /automation artifacts must not enable official update checks/,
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
  assert.deepEqual(artifact({ automaticUpdateCheck: true }), [
    "-Dartifact=release",
    "-Dautomatic-update-check=true",
  ]);
  assert.deepEqual(artifact({}), ["-Dartifact=development"]);
  assert.deepEqual(artifact({ automation: true }), ["-Dartifact=automation"]);
});

test("an update test key reaches only a build with official update checks", () => {
  const key = Buffer.alloc(32, 9).toString("base64");
  assert.equal(
    parseBuildArguments([
      "release",
      "aarch64-macos",
      "--automatic-update-check",
      `--update-test-key=${key}`,
    ]).updateTestKey,
    key,
  );
  assert.equal(parseBuildArguments(["release"]).updateTestKey, null);
  for (const args of [
    ["release", `--update-test-key=${key}`],
    ["debug", `--update-test-key=${key}`],
    [
      "release",
      "--automatic-update-check",
      `--update-test-key=${key}`,
      `--update-test-key=${key}`,
    ],
  ])
    assert.throws(() => parseBuildArguments(args), /usage:/u);
  const args = nativeBuildArguments({
    target: "aarch64-macos.13.0",
    optimize: "ReleaseSafe",
    automaticUpdateCheck: true,
    updateTestKey: key,
  });
  assert.ok(args.includes(`-Dupdate-test-key=${key}`));
  assert.throws(
    () =>
      nativeBuildArguments({
        target: "aarch64-macos.13.0",
        optimize: "ReleaseSafe",
        updateTestKey: key,
      }),
    /needs official update checks/u,
  );
});
