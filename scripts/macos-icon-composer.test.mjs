import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

import {
  parseActoolVersionReport,
  requireSupportedActoolVersion,
  validateMacosIconComposerSource,
} from "./native-sdk-compat/macos-icon-composer.mjs";

const repositoryRoot = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  "..",
);

test("macOS Icon Composer source is the flat canonical app icon", () => {
  const manifest = readFileSync(path.join(repositoryRoot, "app.zon"), "utf8");
  assert.match(manifest, /\.icons = \.\{[^}]*"assets\/icons\/MetaWork\.icon"/u);
  const sourcePath = path.join(
    repositoryRoot,
    "assets",
    "icons",
    "MetaWork.icon",
  );
  const canonicalPngPath = path.join(
    repositoryRoot,
    "assets",
    "icons",
    "app-icon.png",
  );
  const validated = validateMacosIconComposerSource(
    sourcePath,
    canonicalPngPath,
  );
  assert.equal(validated.sourcePath, sourcePath);
  assert.deepEqual(
    readFileSync(validated.iconAssetPath),
    readFileSync(canonicalPngPath),
  );
  const manifest = JSON.parse(readFileSync(validated.iconJsonPath, "utf8"));
  assert.deepEqual(manifest.fill, {
    solid: "extended-gray:1.00000,1.00000",
  });
  assert.equal(manifest.groups[0].layers[0].glass, false);
  assert.equal(manifest.groups[0].shadow.kind, "none");
  assert.equal(manifest.groups[0].specular, false);
  assert.equal(manifest.groups[0].translucency.enabled, false);
});

test("macOS Icon Composer pins the reviewed actool build, not Xcode's version", () => {
  const report = (bundleVersion, shortVersion) =>
    `<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>com.apple.actool.version</key><dict>
<key>bundle-version</key><string>${bundleVersion}</string>
<key>short-bundle-version</key><string>${shortVersion}</string>
</dict></dict></plist>`;
  assert.deepEqual(parseActoolVersionReport(report("24765", "26.6")), {
    bundleVersion: "24765",
    shortVersion: "26.6",
  });
  // The two builds that have been reviewed: Xcode 26.6 on the hosted arm64
  // runner image, and Xcode 27.0 on the release machine.
  for (const [bundleVersion, shortVersion] of [
    ["24765", "26.6"],
    ["25098", "27.0"],
  ]) {
    assert.deepEqual(
      requireSupportedActoolVersion(
        parseActoolVersionReport(report(bundleVersion, shortVersion)),
      ),
      { bundleVersion, shortVersion },
    );
  }
  // The same reviewed build under a marketing version nobody wrote down:
  // Xcode 27.1 carries actool 25098 as well. Requiring both fields to match
  // refused this, which is the whole reason the gate reads the build alone.
  assert.deepEqual(
    requireSupportedActoolVersion(
      parseActoolVersionReport(report("25098", "27.1")),
    ),
    { bundleVersion: "25098", shortVersion: "27.1" },
  );
  // An unreviewed build stays refused however familiar its Xcode version is.
  assert.throws(
    () =>
      requireSupportedActoolVersion({
        bundleVersion: "99999",
        shortVersion: "26.6",
      }),
    /unsupported actool build 99999, reported as 26\.6/u,
  );
  assert.throws(
    () => parseActoolVersionReport("not a plist"),
    /missing typed version fields/u,
  );
});
