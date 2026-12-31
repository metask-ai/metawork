import assert from "node:assert/strict";
import {
  existsSync,
  readFileSync,
  rmSync,
  mkdirSync,
  writeFileSync,
} from "node:fs";
import { mkdtemp } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { readNativePackageManifest } from "./package-metadata.mjs";
import { updateTestManifestName } from "./update-config.mjs";

import {
  buildDeveloperIdRequirement,
  compareAppTrees,
  findDistributionIdentity,
  nativePackageArgs,
  verifyDmgRoot,
  prepareArchives,
  stageMacosInputs,
  localPackageMetadata,
  localProductIdentity,
  macosDistributionForAgentCoreTarget,
  macosPackageTargetIds,
  parseDeveloperIdCertificateReport,
  parseMacosPackageArguments,
  parseNativePackageMetadata,
  requireSingleMacosExecutableArchitecture,
  verifyMacosMinimumSystemVersion,
  verifyTransportSecurity,
} from "./package-macos.mjs";

const fingerprint = "0123456789ABCDEF0123456789ABCDEF01234567";
const secondFingerprint = "FEDCBA9876543210FEDCBA9876543210FEDCBA98";
const teamId = "Z4T2BLNJ8X";
const distributionIdentityName = `Developer ID Application: Developer Name (${teamId})`;

test("distribution DMG metadata comes from the Native product manifest", () => {
  const manifest = readNativePackageManifest(
    fileURLToPath(new URL("../", import.meta.url)),
  );
  const artifactStem = `${manifest.identity.executableName}-${manifest.metadata.version}`;
  assert.deepEqual(localPackageMetadata, manifest.metadata);
  assert.deepEqual(localProductIdentity, manifest.identity);
  assert.deepEqual(macosDistributionForAgentCoreTarget("aarch64-macos"), {
    artifact: "arm64",
    sdkDiskImageName: `${artifactStem}-macos-aarch64-ReleaseSafe.dmg`,
    sdkUpdateArchiveName: `${artifactStem}-macos-aarch64-ReleaseSafe-update.zip`,
    diskImageName: `${artifactStem}-macos-arm64.dmg`,
    diskImagePath: fileURLToPath(
      new URL(
        `../zig-out/package/${artifactStem}-macos-arm64.dmg`,
        import.meta.url,
      ),
    ),
    executable: "arm64",
    updateArchivePath: fileURLToPath(
      new URL(
        `../zig-out/package/${artifactStem}-macos-arm64.zip`,
        import.meta.url,
      ),
    ),
    targetId: "aarch64-macos",
    updateTestKey: null,
  });
  assert.equal(
    macosDistributionForAgentCoreTarget("x86_64-macos").diskImageName,
    `${artifactStem}-macos-x64.dmg`,
  );
  assert.equal(
    macosDistributionForAgentCoreTarget("x86_64-macos").sdkDiskImageName,
    `${artifactStem}-macos-x86_64-ReleaseSafe.dmg`,
  );
  assert.equal(
    macosDistributionForAgentCoreTarget("x86_64-macos").sdkUpdateArchiveName,
    `${artifactStem}-macos-x86_64-ReleaseSafe-update.zip`,
  );
  assert.throws(
    () => macosDistributionForAgentCoreTarget("x86_64-windows-msvc"),
    /unsupported macOS package target/u,
  );
  assert.deepEqual(
    parseNativePackageMetadata(
      `.{\n.display_name = "ExampleApp",\n.version = "1.2.3-beta.1",\n}`,
    ),
    { displayName: "ExampleApp", version: "1.2.3-beta.1" },
  );
  assert.throws(
    () =>
      parseNativePackageMetadata(
        `.{\n.display_name = "bad name",\n.version = "latest",\n}`,
      ),
    /invalid native package metadata/u,
  );
});

test("macOS package selection is explicit and defaults to both architectures", () => {
  assert.deepEqual(macosPackageTargetIds(), ["aarch64-macos", "x86_64-macos"]);
  assert.deepEqual(macosPackageTargetIds("all"), [
    "aarch64-macos",
    "x86_64-macos",
  ]);
  assert.deepEqual(macosPackageTargetIds("arm64"), ["aarch64-macos"]);
  assert.deepEqual(macosPackageTargetIds("x64"), ["x86_64-macos"]);
  assert.throws(
    () => macosPackageTargetIds("universal"),
    /expected arm64, x64, or all/u,
  );
});

test("macOS packaging signs unless asked not to", () => {
  assert.deepEqual(parseMacosPackageArguments([]), {
    architecture: "all",
    signing: "required",
    updateTestKey: null,
  });
  for (const architecture of ["arm64", "x64", "all"]) {
    assert.deepEqual(parseMacosPackageArguments([architecture]), {
      architecture,
      signing: "required",
      updateTestKey: null,
    });
  }
  // Unsigned has to be asked for: this entry only ever produces a release
  // artifact, so an operator running the documented command cannot be handed
  // an unsigned .app by a default.
  for (const args of [["--signing", "none"], ["--signing=none"]]) {
    assert.deepEqual(parseMacosPackageArguments(args), {
      architecture: "all",
      signing: "none",
      updateTestKey: null,
    });
  }
  assert.deepEqual(parseMacosPackageArguments(["arm64", "--signing=none"]), {
    architecture: "arm64",
    signing: "none",
    updateTestKey: null,
  });
  for (const [args, message] of [
    [["--signing"], /--signing must be none or required/u],
    [["--signing", "adhoc"], /--signing must be none or required/u],
    [["--signing=self"], /--signing must be none or required/u],
    [
      ["--signing=none", "--signing=required"],
      /--signing may only be specified once/u,
    ],
    [["arm64", "x64"], /architecture may only be specified once/u],
    [["--preview"], /unknown package:macos argument --preview/u],
  ]) {
    assert.throws(() => parseMacosPackageArguments(args), message);
  }
  // The selection itself stays owned by macosPackageTargetIds, so an invalid
  // architecture still fails with the values it accepts.
  assert.equal(
    parseMacosPackageArguments(["universal"]).architecture,
    "universal",
  );
});

test("the SDK owns distribution signing and credentials-free ad hoc packaging", () => {
  const args = [
    "package",
    "--manifest",
    "app.zon",
    "--target",
    "macos",
    "--optimize",
    "ReleaseSafe",
    "--assets",
    "frontend/dist",
  ];
  assert.deepEqual(nativePackageArgs(null), [...args, "--signing", "adhoc"]);
  assert.deepEqual(nativePackageArgs({ fingerprint }), [
    ...args,
    "--signing",
    "identity",
    "--identity",
    fingerprint,
    "--notarize",
    "--notary-profile",
    "metawork-notary",
    "--archive",
    "--update-archive",
  ]);
});

test("DMG root permits only the required items", async () => {
  const mount = await mkdtemp(path.join(tmpdir(), "metawork-dmg-root-"));
  try {
    for (const entry of [
      ".DS_Store",
      ".background",
      "Applications",
      "MetaWork.app",
    ])
      mkdirSync(path.join(mount, entry));
    const check = () => verifyDmgRoot(mount, "MetaWork.app");
    check();
    mkdirSync(path.join(mount, ".fseventsd"));
    assert.throws(check, /unexpected DMG root/u);
  } finally {
    rmSync(mount, { recursive: true, force: true });
  }
});

test("the package lets web content load http, and nothing else", () => {
  verifyTransportSecurity('{"NSAllowsArbitraryLoadsInWebContent":true}\n');
  for (const extracted of [
    "{}",
    '{"NSAllowsArbitraryLoadsInWebContent":false}',
    '{"NSAllowsArbitraryLoads":true}',
    '{"NSAllowsArbitraryLoadsInWebContent":true,"NSAllowsArbitraryLoads":true}',
  ])
    assert.throws(
      () => verifyTransportSecurity(extracted),
      /NSAppTransportSecurity is/u,
    );
  // The manifest names the file that says so, for the packager to merge.
  const root = fileURLToPath(new URL("../", import.meta.url));
  assert.match(
    readFileSync(path.join(root, "app.zon"), "utf8"),
    /\.info_plist = \.\{ \.macos = "packaging\/macos\/Info\.plist" \},/u,
  );
  const [, body] = readFileSync(
    path.join(root, "packaging/macos/Info.plist"),
    "utf8",
  ).match(/<dict>([\s\S]*)<\/dict>/u);
  assert.deepEqual(body.match(/<(?:key|true|false|string)[^\n]*/gu), [
    "<key>NSAppTransportSecurity</key>",
    "<key>NSAllowsArbitraryLoadsInWebContent</key>",
    "<true/>",
  ]);
});

test(
  "the Mach-O and Info.plist must both require macOS 13.0",
  { skip: process.platform !== "darwin" },
  async () => {
    const appPath = await mkdtemp(path.join(tmpdir(), "metawork-minimum-os-"));
    try {
      mkdirSync(path.join(appPath, "Contents", "MacOS"), { recursive: true });
      const executable = Buffer.alloc(56);
      executable.writeUInt32LE(0xfeedfacf, 0);
      executable.writeUInt32LE(1, 16);
      executable.writeUInt32LE(24, 20);
      executable.writeUInt32LE(0x32, 32);
      executable.writeUInt32LE(24, 36);
      executable.writeUInt32LE(1, 40);
      executable.writeUInt32LE(13 << 16, 44);
      writeFileSync(
        path.join(
          appPath,
          "Contents",
          "MacOS",
          localProductIdentity.executableName,
        ),
        executable,
      );
      const plistPath = path.join(appPath, "Contents", "Info.plist");
      writeFileSync(
        plistPath,
        '<?xml version="1.0"?><plist version="1.0"><dict><key>LSMinimumSystemVersion</key><string>11.0</string><key>CFBundleName</key><string>MetaWork</string></dict></plist>',
      );
      assert.throws(
        () => verifyMacosMinimumSystemVersion(appPath),
        /LSMinimumSystemVersion is 11.0/u,
      );
      writeFileSync(
        plistPath,
        readFileSync(plistPath, "utf8").replace("11.0", "13.0"),
      );
      assert.equal(verifyMacosMinimumSystemVersion(appPath), "13.0");
      executable.writeUInt32LE(14 << 16, 44);
      writeFileSync(
        path.join(
          appPath,
          "Contents/MacOS",
          localProductIdentity.executableName,
        ),
        executable,
      );
      assert.throws(
        () => verifyMacosMinimumSystemVersion(appPath),
        /Mach-O minos is 14.0, expected 13.0/u,
      );
    } finally {
      rmSync(appPath, { recursive: true, force: true });
    }
  },
);

test("macOS package architecture gate rejects mislabeled and universal executables", () => {
  assert.equal(
    requireSingleMacosExecutableArchitecture(
      "Non-fat file: metawork is architecture: x86_64\n",
      "x86_64",
    ),
    "x86_64",
  );
  assert.equal(
    requireSingleMacosExecutableArchitecture(
      "Non-fat file: metawork is architecture: arm64\n",
      "arm64",
    ),
    "arm64",
  );
  assert.throws(
    () =>
      requireSingleMacosExecutableArchitecture(
        "Non-fat file: metawork is architecture: arm64\n",
        "x86_64",
      ),
    /expected only x86_64/u,
  );
  assert.throws(
    () =>
      requireSingleMacosExecutableArchitecture(
        "Architectures in the fat file: metawork are: x86_64 arm64\n",
        "x86_64",
      ),
    /expected only x86_64/u,
  );
});

test("stage each target from its installed bundle", async (t) => {
  const root = await mkdtemp(path.join(tmpdir(), "macos-stage-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const stage = path.join(root, "stage");
  for (const arch of ["arm64", "x64"]) {
    const bundle = {
      root: path.join(root, arch),
      manifest: { target: { os: "macos" } },
    };
    mkdirSync(path.join(bundle.root, "bin"), { recursive: true });
    for (const name of ["rg", "ripgrep-LICENSE-MIT"])
      writeFileSync(path.join(bundle.root, "bin", name), arch + name);
    await stageMacosInputs(bundle, stage);
    assert.equal(readFileSync(path.join(stage, "rg"), "utf8"), arch + "rg");
    assert.equal(
      readFileSync(path.join(stage, "ripgrep-LICENSE-MIT"), "utf8"),
      arch + "ripgrep-LICENSE-MIT",
    );
    // The SDK writes the update keys from app.zon's .updates; nothing
    // stages a copy of its own any more.
    assert.equal(existsSync(path.join(stage, "native-update.keys")), false);
    rmSync(path.join(bundle.root, "bin/rg"));
    await assert.rejects(stageMacosInputs(bundle, stage), /ENOENT/);
  }
});
test("ZIP and DMG comparison rejects different bytes under identical names", async (t) => {
  const root = await mkdtemp(path.join(tmpdir(), "macos-archive-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const a = path.join(root, "archive"),
    b = path.join(root, "image");
  for (const dir of [a, b]) {
    mkdirSync(dir);
    writeFileSync(path.join(dir, "signed-executable"), "bytes");
  }
  compareAppTrees(a, b);
  writeFileSync(path.join(b, "signed-executable"), "bytEs");
  assert.throws(() => compareAppTrees(a, b), /bundle file differs/);
});

test("rename the SDK's DMG and update ZIP per architecture", async (t) => {
  const root = await mkdtemp(path.join(tmpdir(), "macos-dmg-zip-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  for (const target of macosPackageTargetIds("all")) {
    const {
      diskImageName,
      updateArchivePath,
      sdkDiskImageName,
      sdkUpdateArchiveName,
    } = macosDistributionForAgentCoreTarget(target);
    const sdkDmg = path.join(root, sdkDiskImageName),
      sdkZip = path.join(root, sdkUpdateArchiveName),
      dmg = path.join(root, diskImageName),
      zip = path.join(root, path.basename(updateArchivePath));
    writeFileSync(sdkDmg, `${target} dmg`);
    writeFileSync(sdkZip, `${target} zip`);
    prepareArchives(sdkDmg, dmg, sdkZip, zip);
    assert.equal(readFileSync(dmg, "utf8"), `${target} dmg`);
    assert.equal(readFileSync(zip, "utf8"), `${target} zip`);
    assert.throws(() => readFileSync(sdkDmg), /ENOENT/);
    assert.throws(() => readFileSync(sdkZip), /ENOENT/);
  }
});

const developerId = `1) ${fingerprint} "${distributionIdentityName}"`;
const otherIdentity = `2) ${secondFingerprint} "Apple Distribution: Developer Name (${teamId})"`;
const secondDeveloperId = `2) ${secondFingerprint} "Developer ID Application: Second Developer (${teamId})"`;

function signingPreflight(status, identities) {
  const keychain = "/fixture/login.keychain-db";
  return findDistributionIdentity(keychain, (command, args) => {
    if (command === "/usr/bin/xcrun") {
      assert.deepEqual(args, [
        "swift",
        "packaging/macos/keychain-status.swift",
        keychain,
      ]);
      return { stdout: status + "\n" };
    }
    assert.equal(status, "unlocked", "checked identities in a locked keychain");
    assert.equal(command, "/usr/bin/security");
    assert.deepEqual(args, [
      "find-identity",
      "-v",
      "-p",
      "codesigning",
      keychain,
    ]);
    return { stdout: identities };
  });
}

test("signing preflight rejects a locked keychain before looking for identities", () => {
  assert.throws(
    () => signingPreflight("locked"),
    /signing keychain is locked/u,
  );
});

test("signing preflight rejects a keychain without a Developer ID Application identity", () => {
  assert.throws(
    () => signingPreflight("unlocked", otherIdentity),
    /Developer ID Application.*found 0/u,
  );
});

test("signing preflight rejects multiple Developer ID Application identities", () => {
  assert.throws(
    () => signingPreflight("unlocked", developerId + "\n" + secondDeveloperId),
    /Developer ID Application.*found 2/u,
  );
});

test("signing preflight selects the unique Developer ID Application identity", () => {
  assert.deepEqual(
    signingPreflight("unlocked", developerId + "\n" + otherIdentity),
    {
      fingerprint,
      name: distributionIdentityName,
    },
  );
});

test("Developer ID certificate metadata binds the selected fingerprint and Team ID", () => {
  assert.deepEqual(
    parseDeveloperIdCertificateReport(
      `sha1 Fingerprint=01:23:45:67:89:AB:CD:EF:01:23:45:67:89:AB:CD:EF:01:23:45:67\nsubject=CN=${distributionIdentityName},OU=${teamId},O=Developer Name,C=US\n`,
    ),
    { fingerprint, teamId },
  );
  assert.throws(
    () => parseDeveloperIdCertificateReport("subject=CN=missing metadata"),
    /did not contain/u,
  );
});

test("Developer ID verification policy binds identifier, Apple anchor, Team, and certificate", () => {
  assert.equal(
    buildDeveloperIdRequirement(
      localProductIdentity.bundleId,
      teamId,
      distributionIdentityName,
    ),
    `identifier "${localProductIdentity.bundleId}" and anchor apple generic and certificate leaf[subject.OU] = ${teamId} and certificate leaf[subject.CN] = "${distributionIdentityName}"`,
  );
  assert.throws(
    () =>
      buildDeveloperIdRequirement(
        localProductIdentity.bundleId,
        teamId,
        `Apple Distribution: Developer Name (${teamId})`,
      ),
    /invalid identity metadata/u,
  );
});

test("an acceptance macOS package names its files *-updatetest and packages from the derived manifest", () => {
  const key = Buffer.alloc(32, 9).toString("base64");
  assert.deepEqual(
    parseMacosPackageArguments(["arm64", "--update-test-key", key]),
    { architecture: "arm64", signing: "required", updateTestKey: key },
  );
  const release = macosDistributionForAgentCoreTarget("aarch64-macos");
  const acceptance = macosDistributionForAgentCoreTarget("aarch64-macos", {
    updateTestKey: key,
  });
  assert.equal(
    acceptance.diskImageName,
    release.diskImageName.replace(/\.dmg$/u, "-updatetest.dmg"),
  );
  assert.match(acceptance.updateArchivePath, /-macos-arm64-updatetest\.zip$/u);
  assert.equal(acceptance.updateTestKey, key);
  assert.equal(acceptance.sdkDiskImageName, release.sdkDiskImageName);
  const manifest = (args) => args[args.indexOf("--manifest") + 1];
  assert.equal(manifest(nativePackageArgs(null)), "app.zon");
  assert.equal(
    manifest(nativePackageArgs(null, updateTestManifestName)),
    ".app-updatetest.zon",
  );
});
