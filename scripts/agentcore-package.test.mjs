import assert from "node:assert/strict";
import {
  mkdir,
  mkdtemp,
  readFile,
  readdir,
  rm,
  writeFile,
} from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import {
  agentCoreLocation,
  resolveAgentCorePackage,
} from "./agentcore-package.mjs";
import {
  stageAgentCoreRuntimeAssets,
  verifyAgentCoreRuntimeAssets,
} from "./agentcore-runtime-assets.mjs";

const crossTarget =
  process.platform === "win32" ? "x86_64-macos" : "aarch64-windows-msvc";

async function fixture(t, targetId) {
  const repository = await mkdtemp(path.join(os.tmpdir(), "metawork-sdk-"));
  t.after(() => rm(repository, { recursive: true, force: true }));
  const { id, root, prefix, repair } = agentCoreLocation(repository, targetId);
  await mkdir(root, { recursive: true });
  await writeFile(
    path.join(repository, "package.json"),
    JSON.stringify({
      devDependencies: { "@zogien/agent-sdk": "1.0.0-fork.1" },
    }),
  );
  const manifest = { version: "1.0.0-fork.1", target: { id, zig_target: id } };
  await writeFile(path.join(root, "manifest.json"), JSON.stringify(manifest));
  return { repository, root, id, prefix, manifest, repair };
}

for (const targetId of [undefined, crossTarget]) {
  test(`reports the installed and required versions and npm repair command (${targetId ?? "host"})`, async (t) => {
    const { repository, root, manifest, repair } = await fixture(t, targetId);
    manifest.version = "0.9.0-fork.2";
    await writeFile(path.join(root, "manifest.json"), JSON.stringify(manifest));
    await assert.rejects(
      resolveAgentCorePackage(repository, { targetId }),
      (error) => {
        for (const text of [
          "0.9.0-fork.2",
          "1.0.0-fork.1",
          manifest.target.id,
          repair,
        ])
          assert.ok(error.message.includes(text), error.message);
        return true;
      },
    );
  });
}

test("a root npm ci clearing the cross prefix requires deps:target again", async (t) => {
  const { root, prefix, repository } = await fixture(t, crossTarget);
  const options = { targetId: crossTarget };
  assert.equal((await resolveAgentCorePackage(repository, options)).root, root);
  await rm(prefix, { recursive: true });
  await assert.rejects(resolveAgentCorePackage(repository, options), {
    message: new RegExp(`Repair with npm run deps:target -- ${crossTarget}`),
  });
});

test("unsupported targets fail before selecting an installation directory", () => {
  assert.throws(
    () => agentCoreLocation(".", "x86_64-windows-gnu"),
    /unsupported AgentCore target/,
  );
});

test("deploys the installed rg and license and detects a modified or missing copy", async (t) => {
  const { repository, root, manifest } = await fixture(
    t,
    "aarch64-windows-msvc",
  );
  manifest.target.os = "windows";
  await mkdir(path.join(root, "bin"));
  await writeFile(path.join(root, "bin/rg.exe"), "rg");
  await writeFile(path.join(root, "bin/ripgrep-LICENSE-MIT"), "license");
  const bin = path.join(repository, "out");
  const options = { licenseDirectory: path.join(repository, "licenses") };
  const bundle = { root, manifest };
  await stageAgentCoreRuntimeAssets(bundle, bin, options);
  assert.deepEqual(await readdir(bin), ["rg.exe"]);
  assert.equal(
    await readFile(
      path.join(options.licenseDirectory, "ripgrep-LICENSE-MIT"),
      "utf8",
    ),
    "license",
  );
  await writeFile(path.join(bin, "rg.exe"), "changed");
  await assert.rejects(
    verifyAgentCoreRuntimeAssets(bundle, bin, options),
    /differs from installed package/,
  );
  await rm(path.join(bin, "rg.exe"));
  await assert.rejects(verifyAgentCoreRuntimeAssets(bundle, bin, options), {
    code: "ENOENT",
  });
});
