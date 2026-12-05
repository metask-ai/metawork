import { createHash } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { isAbsolute, join, resolve } from "node:path";
import { pathToFileURL } from "node:url";

const targets = [
  "macos-aarch64",
  "macos-x86_64",
  "windows-aarch64",
  "windows-x86_64",
];
const { version } = JSON.parse(
  readFileSync(new URL("../../package.json", import.meta.url), "utf8"),
);
const digest = /^[0-9a-f]{64}$/u;

export async function verifyPublishedComponents(bytes, get = fetch) {
  const records = JSON.parse(bytes);
  if (!Array.isArray(records) || records.length !== targets.length)
    throw new Error("Expected four Office Python component records.");
  for (const target of targets) {
    const record = records.find((item) => item.target === target);
    if (
      record?.version !== version ||
      !Number.isSafeInteger(record.bytes) ||
      record.bytes < 1 ||
      record.bytes > 128 * 1024 * 1024 ||
      !digest.test(record.sha256) ||
      !digest.test(record.indexSha256) ||
      record.url !==
        `https://downloads.metask-ai.com/metawork/v${version}/office-python-${version}-${target}.tar.gz` ||
      (target.startsWith("macos-") && record.notarized !== true)
    )
      throw new Error(
        `Missing qualified Office Python component for ${target} at ${version}.`,
      );
  }
  for (const record of records) {
    const response = await get(record.url, {
      redirect: "error",
      headers: { "Accept-Encoding": "identity", "Cache-Control": "no-cache" },
      signal: AbortSignal.timeout(10 * 60 * 1000),
    });
    if (
      response.status !== 200 ||
      !response.body ||
      (response.headers.get("content-encoding") ?? "identity") !== "identity"
    ) {
      await response.body?.cancel();
      throw new Error(
        `${record.target}: invalid archive response (HTTP ${response.status})`,
      );
    }
    const hash = createHash("sha256");
    let received = 0;
    for await (const chunk of response.body) {
      received += chunk.length;
      if (received > record.bytes)
        throw new Error(
          `${record.target}: archive exceeds ${record.bytes} bytes`,
        );
      hash.update(chunk);
    }
    const actual = hash.digest("hex");
    if (received !== record.bytes || actual !== record.sha256)
      throw new Error(
        `${record.target}: expected ${record.bytes} bytes, SHA-256 ${record.sha256}; received ${received} bytes, SHA-256 ${actual}`,
      );
  }
}

// The child build consumes a private snapshot of exactly the verified bytes.
export async function withReleaseComponents(build) {
  const path = process.env.METAWORK_OFFICE_COMPONENT_MANIFEST;
  if (!path || !isAbsolute(path))
    throw new Error(
      "Set METAWORK_OFFICE_COMPONENT_MANIFEST to the absolute path of the qualified component manifest.",
    );
  const bytes = readFileSync(path);
  await verifyPublishedComponents(bytes);
  const directory = mkdtempSync(join(tmpdir(), "office-release-"));
  try {
    const snapshot = join(directory, "manifest.json");
    writeFileSync(snapshot, bytes, { flag: "wx", mode: 0o400 });
    return await build({
      ...process.env,
      METAWORK_OFFICE_COMPONENT_MANIFEST: snapshot,
    });
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
}

if (
  process.argv[1] &&
  pathToFileURL(resolve(process.argv[1])).href === import.meta.url
)
  await verifyPublishedComponents(readFileSync(0));
