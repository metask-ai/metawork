// TEMPORARY, NOT FOR MERGE. MetaWork needs AgentCore ABI revision 39, which no
// published @zogien/agent-sdk has yet. After `npm ci`, CI puts a development
// bundle of metask-ai/metacodes in the place of the npm platform package.
// Removed together with its steps in ci.yml once that package is published.
//
// Each bundle is one artifact of one run, pinned by its SHA-256. The npm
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
const run = 51738147948;
const commit = "ba789a121a56841e0d1e3e95f165fc0feee73a04";
const revision = 39;
const artifacts = {
  "aarch64-macos": {
    id: 17830244359,
    sha256: "756744e17b0f88fdb599f32276f2b63b6c2a8eba74ef88e56cbc60bb9a1f2cd5",
  },
  "x86_64-windows-msvc": {
    id: 17829699354,
    sha256: "d417191c3d9676b0a46b65e17c6bf167e692ea71727b5cafa048523cf81bf29e",
  },
};

const repositoryRoot = fileURLToPath(new URL("../../", import.meta.url));
const { root, id: target } = agentCoreLocation(repositoryRoot);
await rm(root, { recursive: true, force: true });

const artifact = artifacts[target];
assert.ok(artifact, `no AgentCore development bundle is pinned for ${target}`);
const token = process.env.GH_TOKEN;
assert.ok(token, "GH_TOKEN is not set");

const what = `AgentCore ${commit} for ${target} (artifact ${artifact.id} of ${repository})`;

/** One answer of the GitHub API about the artifact. */
function ask(suffix) {
  return fetch(
    `https://api.github.com/repos/${repository}/actions/artifacts/${artifact.id}${suffix}`,
    {
      headers: {
        accept: "application/vnd.github+json",
        authorization: `Bearer ${token}`,
        "x-github-api-version": "2022-11-28",
      },
      redirect: "manual",
    },
  );
}

async function refused(response) {
  const { message } = await response.json().catch(() => ({}));
  return new Error(
    `GitHub refused ${what}: ${response.status} ${message ?? ""}`,
  );
}

/** The artifact's bytes. Its storage gets no token, and no error names a URL. */
async function download() {
  const listed = await ask("");
  if (!listed.ok) throw await refused(listed);
  const about = await listed.json();
  assert.deepEqual(
    {
      run: about.workflow_run?.id,
      commit: about.workflow_run?.head_sha,
      name: about.name,
      digest: about.digest,
      expired: about.expired,
    },
    {
      run,
      commit,
      name: `metask-agentcore-dev-${commit}-${target}`,
      digest: `sha256:${artifact.sha256}`,
      expired: false,
    },
  );
  const asked = await ask("/zip");
  const location = asked.headers.get("location");
  if (asked.status !== 302 || !location) throw await refused(asked);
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
