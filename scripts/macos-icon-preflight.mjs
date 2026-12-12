// MetaWork's own check before macOS packaging. Native SDK compiles the Icon
// Composer source; this keeps that source the flat canonical app icon and
// the compiler an actool build whose output has been reviewed.
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, lstatSync, readFileSync, readdirSync } from "node:fs";
import path from "node:path";

export const macosAppIconName = "MetaWork";
// actool's own build number, which is what identifies the binary that turns
// MetaWork.icon into an Assets.car. `short-bundle-version` is Xcode's
// marketing version and moves independently of it: build 25098 ships in both
// Xcode 27.0, on the release machine, and Xcode 27.1, on the hosted arm64
// runner image, both measured on 2026-11-16. Matching on the pair therefore
// refused a compiler that had already been reviewed, for no reason beyond
// Xcode's own version moving. The short version is still parsed and still
// reported, because it is the number a human needs in order to find the Xcode
// an unreviewed build came from.
export const supportedActoolVersions = Object.freeze([
  // Xcode 26.6, which is the hosted macos-26 image's default.
  "24765",
  // Xcode 27.0 and 27.1.
  "25098",
]);

const iconAssetName = "app-icon.png";

function combinedOutput(result) {
  return `${result.stdout ?? ""}${result.stderr ?? ""}`;
}

function run(command, args) {
  const result = spawnSync(command, args, {
    encoding: "utf8",
    stdio: "pipe",
  });
  if (result.error) throw result.error;
  if (result.status !== 0) {
    throw new Error(
      `${path.basename(command)} ${args.join(" ")} failed with exit code ${result.status}\n${combinedOutput(result).trim()}`,
    );
  }
  return result;
}

function fileDigest(filePath) {
  return createHash("sha256").update(readFileSync(filePath)).digest("hex");
}

function requireRegularFile(filePath, label) {
  if (!existsSync(filePath) || !lstatSync(filePath).isFile()) {
    throw new Error(`${label} is not a regular file: ${filePath}`);
  }
  return filePath;
}

function requireExactKeys(value, expectedKeys, label) {
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    throw new Error(`${label} must be an object`);
  }
  const actual = Object.keys(value).sort();
  const expected = [...expectedKeys].sort();
  if (JSON.stringify(actual) !== JSON.stringify(expected)) {
    throw new Error(
      `${label} keys are ${actual.join(", ")}, expected ${expected.join(", ")}`,
    );
  }
}

function sourceEntries(root, directory = root) {
  const entries = [];
  for (const entry of readdirSync(directory, { withFileTypes: true })) {
    const absolutePath = path.join(directory, entry.name);
    const relativePath = path
      .relative(root, absolutePath)
      .split(path.sep)
      .join("/");
    if (entry.isDirectory()) {
      entries.push(`${relativePath}/`);
      entries.push(...sourceEntries(root, absolutePath));
    } else if (entry.isFile()) {
      entries.push(relativePath);
    } else {
      throw new Error(
        `macOS Icon Composer source contains a non-regular entry: ${relativePath}`,
      );
    }
  }
  return entries.sort();
}

export function parseActoolVersionReport(output) {
  const shortVersion = output.match(
    /<key>short-bundle-version<\/key>\s*<string>([^<]+)<\/string>/u,
  )?.[1];
  const bundleVersion = output.match(
    /<key>bundle-version<\/key>\s*<string>([^<]+)<\/string>/u,
  )?.[1];
  if (!shortVersion || !bundleVersion) {
    throw new Error("actool version report is missing typed version fields");
  }
  return Object.freeze({ bundleVersion, shortVersion });
}

export function requireSupportedActoolVersion(version) {
  if (!supportedActoolVersions.includes(version.bundleVersion)) {
    throw new Error(
      `unsupported actool build ${version.bundleVersion}, reported as ${version.shortVersion}; review Icon Composer output before extending the allowlist`,
    );
  }
  return version;
}

export function validateMacosIconComposerSource(sourcePath, canonicalPngPath) {
  if (!existsSync(sourcePath) || !lstatSync(sourcePath).isDirectory()) {
    throw new Error(`macOS Icon Composer source is missing: ${sourcePath}`);
  }
  const entries = sourceEntries(sourcePath);
  const expectedEntries = ["Assets/", `Assets/${iconAssetName}`, "icon.json"];
  if (JSON.stringify(entries) !== JSON.stringify(expectedEntries)) {
    throw new Error(
      `macOS Icon Composer source entries are ${entries.join(", ")}, expected ${expectedEntries.join(", ")}`,
    );
  }

  const iconJsonPath = requireRegularFile(
    path.join(sourcePath, "icon.json"),
    "Icon Composer manifest",
  );
  const iconAssetPath = requireRegularFile(
    path.join(sourcePath, "Assets", iconAssetName),
    "Icon Composer artwork",
  );
  requireRegularFile(canonicalPngPath, "canonical app icon PNG");
  if (fileDigest(iconAssetPath) !== fileDigest(canonicalPngPath)) {
    throw new Error(
      "Icon Composer artwork must be byte-identical to assets/icons/app-icon.png",
    );
  }

  let manifest;
  try {
    manifest = JSON.parse(readFileSync(iconJsonPath, "utf8"));
  } catch {
    throw new Error("Icon Composer manifest is not valid JSON");
  }
  requireExactKeys(
    manifest,
    ["fill", "groups", "supported-platforms"],
    "Icon Composer manifest",
  );
  requireExactKeys(manifest.fill, ["solid"], "Icon Composer fill");
  if (manifest.fill.solid !== "extended-gray:1.00000,1.00000") {
    throw new Error("Icon Composer background must be a solid white fill");
  }
  requireExactKeys(
    manifest["supported-platforms"],
    ["squares"],
    "Icon Composer supported platforms",
  );
  if (
    JSON.stringify(manifest["supported-platforms"].squares) !==
    JSON.stringify(["macOS"])
  ) {
    throw new Error("Icon Composer source must target only macOS squares");
  }
  if (!Array.isArray(manifest.groups) || manifest.groups.length !== 1) {
    throw new Error("Icon Composer source must contain exactly one flat group");
  }

  const group = manifest.groups[0];
  requireExactKeys(
    group,
    [
      "blur-material",
      "hidden",
      "layers",
      "lighting",
      "shadow",
      "specular",
      "translucency",
    ],
    "Icon Composer group",
  );
  if (
    group["blur-material"] !== null ||
    group.hidden !== false ||
    group.lighting !== "individual" ||
    group.specular !== false
  ) {
    throw new Error(
      "Icon Composer group material effects must remain disabled",
    );
  }
  requireExactKeys(group.shadow, ["kind", "opacity"], "Icon Composer shadow");
  if (group.shadow.kind !== "none" || group.shadow.opacity !== 0) {
    throw new Error("Icon Composer group shadow must remain disabled");
  }
  requireExactKeys(
    group.translucency,
    ["enabled", "value"],
    "Icon Composer translucency",
  );
  if (group.translucency.enabled !== false || group.translucency.value !== 0) {
    throw new Error("Icon Composer translucency must remain disabled");
  }
  if (!Array.isArray(group.layers) || group.layers.length !== 1) {
    throw new Error(
      "Icon Composer group must contain exactly one artwork layer",
    );
  }
  const layer = group.layers[0];
  requireExactKeys(
    layer,
    ["glass", "hidden", "image-name", "name"],
    "Icon Composer layer",
  );
  if (
    layer.glass !== false ||
    layer.hidden !== false ||
    layer["image-name"] !== iconAssetName ||
    layer.name !== macosAppIconName
  ) {
    throw new Error(
      "Icon Composer layer must use the canonical artwork with glass effects disabled",
    );
  }
  return Object.freeze({ iconAssetPath, iconJsonPath, sourcePath });
}

export function preflightMacosIcon(sourcePath, canonicalPngPath) {
  validateMacosIconComposerSource(sourcePath, canonicalPngPath);
  return requireSupportedActoolVersion(
    parseActoolVersionReport(
      run("/usr/bin/xcrun", ["actool", "--version"]).stdout,
    ),
  );
}
