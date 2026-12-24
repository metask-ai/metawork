// TEMPORARY, NOT FOR MERGE. MetaWork needs AgentCore ABI revision 38, which no
// published @zogien/agent-sdk has yet. After `npm ci`, CI puts a development
// bundle of metask-ai/metacodes in the place of the npm platform package.
// Removed together with its steps in ci.yml once that package is published.
//
// Each bundle is one artifact of one commit, pinned by its SHA-256. The npm
// package goes first, so whatever fails here leaves none to fall back to.
//
//   GH_TOKEN=<may read Actions of metask-ai/metacodes> node scripts/ci/install-dev-agentcore.mjs

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  cp,
  mkdir,
  mkdtemp,
  readFile,
  readdir,
  rm,
  writeFile,
} from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import {
  agentCoreLocation,
  resolveAgentCorePackage,
} from "../agentcore-package.mjs";

const repository = "metask-ai/metacodes";
const commit = "dbc9ab0fb69dd39383789c1f284535fcb0fec8a7";
const revision = 38;
const artifacts = {
  // Windows is what this commit is checked on. It has no macOS bundle, so the
  // macOS jobs stop at this step.
  "x86_64-windows-msvc": {
    id: 17763806418,
    sha256: "48aaa183266dbd1052e42be5cb3f3c4cf53945867dfc58ee8c7d2553a4392c49",
  },
  // For the record: no Linux job of MetaWork uses AgentCore, and
  // agentCoreLocation refuses the platform.
  "x86_64-linux-gnu": {
    id: 17763107829,
    sha256: "c6607d40dd1de58d1691a54ea311ef8954ef082b01764992ae38d8775193012c",
  },
};

const repositoryRoot = fileURLToPath(new URL("../../", import.meta.url));
const { root, id: target } = agentCoreLocation(repositoryRoot);
await rm(root, { recursive: true, force: true });

const artifact = artifacts[target];
assert.ok(artifact, `no AgentCore development bundle is pinned for ${target}`);
const token = process.env.GH_TOKEN;
assert.ok(token, "GH_TOKEN is not set");

/** The artifact's bytes. Its storage gets no token, and no error names a URL. */
async function download() {
  const what = `AgentCore ${commit} for ${target} (artifact ${artifact.id} of ${repository})`;
  const asked = await fetch(
    `https://api.github.com/repos/${repository}/actions/artifacts/${artifact.id}/zip`,
    {
      headers: {
        accept: "application/vnd.github+json",
        authorization: `Bearer ${token}`,
        "x-github-api-version": "2022-11-28",
      },
      redirect: "manual",
    },
  );
  const location = asked.headers.get("location");
  if (asked.status !== 302 || !location) {
    const { message } = await asked.json().catch(() => ({}));
    throw new Error(`GitHub refused ${what}: ${asked.status} ${message ?? ""}`);
  }
  const stored = await fetch(location);
  if (!stored.ok) throw new Error(`cannot download ${what}: ${stored.status}`);
  return Buffer.from(await stored.arrayBuffer());
}

/** bsdtar, which both systems have and which reads zip and tar.gz alike. */
function extract(archive, directory) {
  const tar =
    process.platform === "win32"
      ? path.join(process.env.SystemRoot, "System32", "tar.exe")
      : "/usr/bin/tar";
  execFileSync(tar, ["-xf", archive, "-C", directory], { stdio: "inherit" });
}

const work = await mkdtemp(path.join(os.tmpdir(), "metawork-dev-agentcore-"));
try {
  const zip = await download();
  assert.equal(
    createHash("sha256").update(zip).digest("hex"),
    artifact.sha256,
    `the SHA-256 of artifact ${artifact.id} is not the pinned one`,
  );
  const outer = path.join(work, "artifact");
  const inner = path.join(work, "bundle");
  await mkdir(outer);
  await mkdir(inner);
  await writeFile(path.join(work, "artifact.zip"), zip);
  extract(path.join(work, "artifact.zip"), outer);
  const archives = (await readdir(outer)).filter((name) =>
    /\.(?:zip|tar\.gz)$/u.test(name),
  );
  assert.equal(archives.length, 1, `archives: ${archives.join(", ")}`);
  extract(path.join(outer, archives[0]), inner);
  const directories = await readdir(inner);
  assert.equal(directories.length, 1, `bundles: ${directories.join(", ")}`);
  const bundle = path.join(inner, directories[0]);

  const manifest = JSON.parse(
    await readFile(path.join(bundle, "manifest.json"), "utf8"),
  );
  assert.deepEqual(
    {
      target: manifest.target.id,
      revision: manifest.contract.binary_abi_revision,
      source: manifest.source,
    },
    { target, revision, source: { commit, dirty: false } },
  );
  await cp(bundle, root, { recursive: true });

  // The build takes the version package.json names, and no other. Changed here
  // and not in the commit: `npm ci` refuses one that the lock file lacks.
  const project = path.join(repositoryRoot, "package.json");
  const text = await readFile(project, "utf8");
  const named = /("@zogien\/agent-sdk": ")[^"]+(")/u;
  assert.match(text, named);
  await writeFile(project, text.replace(named, `$1${manifest.version}$2`));
  const installed = await resolveAgentCorePackage(repositoryRoot);
  console.log(
    `AgentCore ${installed.manifest.version} revision ${revision} for ${target}, from ${repository}@${commit}`,
  );
} finally {
  await rm(work, { recursive: true, force: true });
}
