import { readFileSync } from "node:fs";
import { isAbsolute } from "node:path";

// Signed packaging happens after the four versioned component archives have
// been qualified. Zig embeds these exact records into the desktop binary.
export function requireReleaseComponents() {
  const path = process.env.METAWORK_OFFICE_COMPONENT_MANIFEST;
  if (!path || !isAbsolute(path))
    throw new Error(
      "Set METAWORK_OFFICE_COMPONENT_MANIFEST to the absolute path of the qualified component manifest.",
    );
  const version = JSON.parse(
    readFileSync(new URL("../../package.json", import.meta.url), "utf8"),
  ).version;
  const records = JSON.parse(readFileSync(path, "utf8"));
  const targets = [
    "macos-aarch64",
    "macos-x86_64",
    "windows-aarch64",
    "windows-x86_64",
  ];
  if (!Array.isArray(records) || records.length !== targets.length)
    throw new Error("Expected four Office Python component records.");
  for (const target of targets) {
    const record = records.find((item) => item.target === target);
    if (
      record?.version !== version ||
      !/^[0-9a-f]{64}$/.test(record.sha256) ||
      !/^[0-9a-f]{64}$/.test(record.indexSha256) ||
      record.url !==
        `https://downloads.metask-ai.com/metawork/v${version}/office-python-${version}-${target}.tar.gz` ||
      (target.startsWith("macos-") && record.notarized !== true)
    )
      throw new Error(
        `Missing qualified Office Python component for ${target} at ${version}.`,
      );
  }
}
