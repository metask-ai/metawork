import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  renameSync,
  rmdirSync,
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  readlinkSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { homedir, tmpdir } from "node:os";
import { fileURLToPath, pathToFileURL } from "node:url";
import path from "node:path";
import {
  parseNativePackageMetadata,
  parseNativeProductIdentity,
  readNativePackageManifest,
} from "./package-metadata.mjs";
import {
  readUpdateConfig,
  requireReleaseUpdateKeys,
  requireUpdateTestKey,
  trustedUpdateKeys,
  updateTestArtifactName,
  withUpdateTestKey,
} from "./update-config.mjs";
import { preflightMacosIcon } from "./macos-icon-preflight.mjs";
import { resolveAgentCorePackage } from "./agentcore-package.mjs";
import {
  macosExecutableMinimumSystemVersion,
  macosExecutableSections,
  verifyMacosExecutableSections,
} from "./macos-executable-integrity.mjs";
import { stageAgentCoreRuntimeAssets } from "./agentcore-runtime-assets.mjs";
import { verifyOfficeSkill } from "./office-skill-assets.mjs";

const repositoryRoot = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  "..",
);

export { parseNativePackageMetadata, parseNativeProductIdentity };

const packageManifest = readNativePackageManifest(repositoryRoot);
export const localProductIdentity = packageManifest.identity;
export const localPackageMetadata = packageManifest.metadata;

const packagedAppPath = path.join(
  repositoryRoot,
  "zig-out",
  "package",
  `${localProductIdentity.executableName}.app`,
);
const trayIconSourcePath = path.join(
  repositoryRoot,
  "assets",
  "icons",
  "tray-icon.png",
);
const appIconPngSourcePath = path.join(
  repositoryRoot,
  "assets",
  "icons",
  "app-icon.png",
);
const macosIconComposerSourcePath = path.join(
  repositoryRoot,
  "assets",
  "icons",
  "MetaWork.icon",
);
const inputsPath = path.join(repositoryRoot, "zig-out/macos-package-inputs");
const layoutPython = path.join(repositoryRoot, ".native/dmg-layout/bin/python");
const layoutVerifier = path.join(
  repositoryRoot,
  "packaging/macos/verify_layout.py",
);
const notarizationProfile = "metawork-notary";
const nativeDispatcher = path.join(
  repositoryRoot,
  "node_modules",
  "@native-sdk",
  "cli",
  "bin",
  "native.js",
);

function distributionSigningKeychainPath() {
  const keychainPath = path.join(
    homedir(),
    "Library",
    "Keychains",
    "login.keychain-db",
  );
  if (!existsSync(keychainPath)) {
    throw new Error(`login keychain does not exist: ${keychainPath}`);
  }
  return keychainPath;
}

function combinedOutput(result) {
  return `${result.stdout ?? ""}${result.stderr ?? ""}`;
}

// The manifest an acceptance build packages from, written beside app.zon
// for the packager and removed after it (ignored by git).
export const updateTestManifestName = ".app-updatetest.zon";

export function macosDistributionForAgentCoreTarget(
  targetId,
  { updateTestKey = null } = {},
) {
  const architecture =
    targetId === "aarch64-macos"
      ? { artifact: "arm64", executable: "arm64" }
      : targetId === "x86_64-macos"
        ? { artifact: "x64", executable: "x86_64" }
        : null;
  if (!architecture) {
    throw new Error(`unsupported macOS package target: ${targetId}`);
  }
  const stem = `${localProductIdentity.executableName}-${localPackageMetadata.version}-macos`;
  // An acceptance build (--update-test-key) names both files *-updatetest.
  const releaseName = `${stem}-${architecture.artifact}.dmg`;
  const diskImageName =
    updateTestKey === null ? releaseName : updateTestArtifactName(releaseName);
  const updateArchiveName = diskImageName.replace(/\.dmg$/u, ".zip");
  return Object.freeze({
    ...architecture,
    sdkDiskImageName: `${stem}-${targetId.split("-")[0]}-ReleaseSafe.dmg`,
    diskImageName,
    diskImagePath: path.join(
      repositoryRoot,
      "zig-out",
      "package",
      diskImageName,
    ),
    updateArchivePath: path.join(
      repositoryRoot,
      "zig-out",
      "package",
      updateArchiveName,
    ),
    targetId,
    updateTestKey,
  });
}

export function macosPackageTargetIds(selection = "all") {
  if (selection === "all") return ["aarch64-macos", "x86_64-macos"];
  if (selection === "arm64") return ["aarch64-macos"];
  if (selection === "x64") return ["x86_64-macos"];
  throw new Error(
    `unsupported macOS package architecture: ${selection}; expected arm64, x64, or all`,
  );
}

export function requireSingleMacosExecutableArchitecture(output, expected) {
  const nonFat = output.match(/\bis architecture:\s*([A-Za-z0-9_]+)\s*$/mu);
  const fat = output.match(/\bare:\s*([A-Za-z0-9_ ]+)\s*$/mu);
  const architectures = nonFat
    ? [nonFat[1]]
    : fat
      ? fat[1].trim().split(/\s+/u)
      : [];
  if (architectures.length !== 1 || architectures[0] !== expected) {
    throw new Error(
      `packaged macOS executable architectures are ${architectures.join(", ") || "unknown"}, expected only ${expected}`,
    );
  }
  return architectures[0];
}

function run(command, args, options = {}) {
  const result = spawnSync(command, args, {
    cwd: repositoryRoot,
    encoding: "utf8",
    input: options.input,
    stdio: options.capture ? "pipe" : "inherit",
  });
  if (result.error) throw result.error;
  if (result.status !== 0) {
    const detail = options.capture ? `\n${combinedOutput(result).trim()}` : "";
    throw new Error(
      `${path.basename(command)} ${args.join(" ")} failed with exit code ${result.status}${detail}`,
    );
  }
  return result;
}

export function parseCodeSigningIdentities(output) {
  const identities = [];
  for (const line of output.split(/\r?\n/u)) {
    const match = line.match(/^\s*\d+\)\s+([0-9a-f]{40})\s+"([^"]+)"\s*$/iu);
    if (match) {
      identities.push({ fingerprint: match[1].toUpperCase(), name: match[2] });
    }
  }
  return identities;
}

export function isDeveloperIdApplicationIdentityName(name) {
  return /^Developer ID Application: .+ \([A-Z0-9]{10}\)$/u.test(name);
}

export function selectDistributionCodeSigningIdentity(
  output,
  configuredFingerprint = null,
) {
  const candidates = parseCodeSigningIdentities(output).filter(({ name }) =>
    isDeveloperIdApplicationIdentityName(name),
  );
  const matching = configuredFingerprint
    ? candidates.filter(
        ({ fingerprint }) =>
          fingerprint === configuredFingerprint.toUpperCase(),
      )
    : candidates;
  if (matching.length !== 1) {
    const qualifier = configuredFingerprint
      ? ` matching configured fingerprint ${configuredFingerprint.toUpperCase()}`
      : "";
    throw new Error(
      `Expected exactly one valid Developer ID Application Code Signing identity${qualifier}, found ${matching.length}. See docs/macos-distribution.md.`,
    );
  }
  return matching[0];
}

export function parseDeveloperIdCertificateReport(output) {
  const fingerprint = output
    .match(/^sha1 Fingerprint=([0-9A-F:]+)$/imu)?.[1]
    ?.replaceAll(":", "")
    .toUpperCase();
  const subject = output.match(/^subject=(.+)$/imu)?.[1];
  const teamId = subject?.match(/(?:^|,)OU=([A-Z0-9]{10})(?:,|$)/u)?.[1];
  if (!fingerprint || !/^[0-9A-F]{40}$/u.test(fingerprint) || !teamId) {
    throw new Error(
      "Developer ID certificate report did not contain one SHA-1 fingerprint and Team ID",
    );
  }
  return { fingerprint, teamId };
}

export function parseCodeDirectoryIdentifier(output) {
  const match = output.match(/^Identifier=(.+)$/mu);
  if (!match) throw new Error("codesign output did not contain Identifier");
  return match[1].trim();
}

export function parseTeamIdentifier(output) {
  const match = output.match(/^TeamIdentifier=(.+)$/mu);
  if (!match) throw new Error("codesign output did not contain TeamIdentifier");
  const teamId = match[1].trim();
  if (!/^[A-Z0-9]{10}$/u.test(teamId)) {
    throw new Error(
      `code signature has no Apple-issued Team Identifier: ${teamId}`,
    );
  }
  return teamId;
}

export function parseSigningAuthorities(output) {
  return [...output.matchAll(/^Authority=(.+)$/gmu)].map((match) =>
    match[1].trim(),
  );
}

export function buildDeveloperIdRequirement(identifier, teamId, identityName) {
  if (
    !/^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$/u.test(identifier) ||
    !/^[A-Z0-9]{10}$/u.test(teamId) ||
    !isDeveloperIdApplicationIdentityName(identityName) ||
    /["\\]/u.test(identityName)
  ) {
    throw new Error(
      "cannot build a Developer ID requirement from invalid identity metadata",
    );
  }
  return `identifier "${identifier}" and anchor apple generic and certificate leaf[subject.OU] = ${teamId} and certificate leaf[subject.CN] = "${identityName}"`;
}

function requireMacos() {
  if (process.platform !== "darwin") {
    throw new Error("local MetaWork code signing is only available on macOS");
  }
}

export function findDistributionIdentity(keychainPath, runCommand = run) {
  const status = runCommand(
    "/usr/bin/xcrun",
    ["swift", "packaging/macos/keychain-status.swift", keychainPath],
    { capture: true },
  ).stdout.trim();
  if (status === "locked") {
    throw new Error(
      "The signing keychain is locked. Unlock it before packaging.",
    );
  }
  if (status !== "unlocked") {
    throw new Error(
      "Could not determine whether the signing keychain is unlocked.",
    );
  }
  const identities = runCommand(
    "/usr/bin/security",
    ["find-identity", "-v", "-p", "codesigning", keychainPath],
    { capture: true },
  );
  return selectDistributionCodeSigningIdentity(combinedOutput(identities));
}

export function resolveDistributionIdentity() {
  requireMacos();
  const keychainPath = distributionSigningKeychainPath();
  const identity = findDistributionIdentity(keychainPath);
  const certificate = run(
    "/usr/bin/security",
    ["find-certificate", "-c", identity.name, "-p", keychainPath],
    { capture: true },
  );
  const report = run(
    "/usr/bin/openssl",
    [
      "x509",
      "-noout",
      "-fingerprint",
      "-sha1",
      "-subject",
      "-nameopt",
      "RFC2253",
    ],
    { capture: true, input: certificate.stdout },
  );
  const metadata = parseDeveloperIdCertificateReport(combinedOutput(report));
  if (metadata.fingerprint !== identity.fingerprint) {
    throw new Error(
      `Developer ID certificate fingerprint is ${metadata.fingerprint}, expected ${identity.fingerprint}`,
    );
  }
  return { ...identity, teamId: metadata.teamId };
}

function requireTarget(targetPath) {
  if (!existsSync(targetPath)) {
    throw new Error(`signing target does not exist: ${targetPath}`);
  }
}

function signatureReport(targetPath) {
  const result = run(
    "/usr/bin/codesign",
    ["--display", "--verbose=4", "--requirements", "-", targetPath],
    { capture: true },
  );
  return combinedOutput(result);
}

export function verifyDeveloperIdSignature(
  targetPath,
  identity,
  expectedIdentifier = localProductIdentity.bundleId,
  options = {},
) {
  requireMacos();
  requireTarget(targetPath);
  const verifyArgs = ["--verify", "--strict", "--verbose=2"];
  if (options.deep) verifyArgs.push("--deep");
  run("/usr/bin/codesign", [...verifyArgs, targetPath], { capture: true });

  const report = signatureReport(targetPath);
  const identifier = parseCodeDirectoryIdentifier(report);
  if (identifier !== expectedIdentifier) {
    throw new Error(
      `CodeDirectory identifier is ${identifier}, expected ${expectedIdentifier}`,
    );
  }
  const teamId = parseTeamIdentifier(report);
  if (teamId !== identity.teamId) {
    throw new Error(`TeamIdentifier is ${teamId}, expected ${identity.teamId}`);
  }
  const authorities = parseSigningAuthorities(report);
  if (authorities[0] !== identity.name) {
    throw new Error(
      `code signature leaf authority is ${authorities[0] ?? "missing"}, expected ${identity.name}`,
    );
  }
  if (!/^Timestamp=.+$/mu.test(report)) {
    throw new Error("Developer ID code signature has no trusted timestamp");
  }
  if (!/^CodeDirectory .*flags=.*\(runtime\)/mu.test(report)) {
    throw new Error("Developer ID code signature has no hardened runtime flag");
  }

  const policy = buildDeveloperIdRequirement(
    expectedIdentifier,
    identity.teamId,
    identity.name,
  );
  run("/usr/bin/codesign", [...verifyArgs, `-R=${policy}`, targetPath], {
    capture: true,
  });
  return { authorities, identifier, policy, report, teamId };
}

function runNative(args) {
  requireTarget(nativeDispatcher);
  run(process.execPath, [nativeDispatcher, ...args]);
}

function runNode(script, args = []) {
  run(process.execPath, [path.join(repositoryRoot, script), ...args]);
}

function regularFiles(root, directory = root) {
  const files = [];
  for (const entry of readdirSync(directory, { withFileTypes: true })) {
    const absolutePath = path.join(directory, entry.name);
    if (entry.isDirectory()) {
      files.push(...regularFiles(root, absolutePath));
    } else if (entry.isFile()) {
      files.push(path.relative(root, absolutePath));
    } else {
      throw new Error(`unexpected Renderer entry: ${absolutePath}`);
    }
  }
  return files.sort();
}

function fileDigest(filePath) {
  return createHash("sha256").update(readFileSync(filePath)).digest("hex");
}

function verifyArchitecture(executable, expectedArchitecture) {
  if (statSync(executable).size === 0) {
    throw new Error(`packaged executable is empty: ${executable}`);
  }
  const report = run("/usr/bin/lipo", ["-info", executable], {
    capture: true,
  });
  return requireSingleMacosExecutableArchitecture(
    combinedOutput(report),
    expectedArchitecture,
  );
}

export function verifyMacosMinimumSystemVersion(appPath) {
  const minos = macosExecutableMinimumSystemVersion(
    readFileSync(
      path.join(
        appPath,
        "Contents",
        "MacOS",
        localProductIdentity.executableName,
      ),
    ),
  );
  if (minos !== "13.0")
    throw new Error(`Mach-O minos is ${minos}, expected 13.0`);
  const plist = path.join(appPath, "Contents", "Info.plist");
  const minimum = run(
    "/usr/bin/plutil",
    ["-extract", "LSMinimumSystemVersion", "raw", "-o", "-", plist],
    { capture: true },
  ).stdout.trim();
  if (minimum !== minos)
    throw new Error(
      `Info.plist LSMinimumSystemVersion is ${minimum}, expected ${minos}`,
    );
  return minos;
}

function verifyRenderer(appPath) {
  const sourceAssets = path.join(repositoryRoot, "frontend", "dist");
  const packagedAssets = path.join(
    appPath,
    "Contents",
    "Resources",
    "frontend",
    "dist",
  );
  const sourceFiles = regularFiles(sourceAssets);
  const packagedFiles = regularFiles(packagedAssets).filter(
    (file) => file !== "asset-manifest.zon",
  );
  if (JSON.stringify(sourceFiles) !== JSON.stringify(packagedFiles)) {
    throw new Error("packaged Renderer file set differs from frontend/dist");
  }
  for (const relativePath of sourceFiles) {
    if (
      fileDigest(path.join(sourceAssets, relativePath)) !==
      fileDigest(path.join(packagedAssets, relativePath))
    ) {
      throw new Error(`packaged Renderer asset differs: ${relativePath}`);
    }
  }
}

function verifyTrayIcon(appPath) {
  const packagedTrayIconPath = path.join(
    appPath,
    "Contents/Resources/assets/icons/tray-icon.png",
  );
  const trayBytes = readFileSync(packagedTrayIconPath);
  if (
    trayBytes.length < 24 ||
    trayBytes.subarray(0, 8).toString("hex") !== "89504e470d0a1a0a" ||
    trayBytes.subarray(12, 16).toString("ascii") !== "IHDR" ||
    trayBytes.readUInt32BE(16) !== 64 ||
    trayBytes.readUInt32BE(20) !== 64 ||
    fileDigest(trayIconSourcePath) !== fileDigest(packagedTrayIconPath)
  ) {
    throw new Error("packaged macOS tray icon is not the exact 64x64 PNG");
  }
}

function verifyPlist(appPath) {
  const plist = path.join(appPath, "Contents", "Info.plist");
  for (const [key, expected] of [
    ["CFBundleIconFile", "AppIcon.icns"],
    ["CFBundleIconName", "AppIcon"],
    ["CFBundleIdentifier", localProductIdentity.bundleId],
    ["CFBundleExecutable", localProductIdentity.executableName],
    ["CFBundleDisplayName", localPackageMetadata.displayName],
    ["CFBundleShortVersionString", localPackageMetadata.version],
  ]) {
    const actual = run(
      "/usr/bin/plutil",
      ["-extract", key, "raw", "-o", "-", plist],
      { capture: true },
    ).stdout.trim();
    if (actual !== expected) {
      throw new Error(`Info.plist ${key} is ${actual}, expected ${expected}`);
    }
  }
}

function verifyDeveloperIdDiskImageSignature(targetPath, identity) {
  run(
    "/usr/bin/codesign",
    ["--verify", "--strict", "--verbose=2", targetPath],
    {
      capture: true,
    },
  );
  const report = signatureReport(targetPath);
  const teamId = parseTeamIdentifier(report);
  if (teamId !== identity.teamId) {
    throw new Error(
      `DMG TeamIdentifier is ${teamId}, expected ${identity.teamId}`,
    );
  }
  const authorities = parseSigningAuthorities(report);
  if (authorities[0] !== identity.name) {
    throw new Error(
      `DMG code signature leaf authority is ${authorities[0] ?? "missing"}, expected ${identity.name}`,
    );
  }
  if (!/^Timestamp=.+$/mu.test(report)) {
    throw new Error("Developer ID DMG code signature has no trusted timestamp");
  }
  return { authorities, report, teamId };
}

export function nativePackageArgs(identity, manifest = "app.zon") {
  const args = [
    "package",
    // The SDK resolves the manifest's paths from its folder, so an
    // acceptance build's derived manifest sits beside app.zon.
    "--manifest",
    manifest,
    "--target",
    "macos",
    "--optimize",
    "ReleaseSafe",
    "--assets",
    "frontend/dist",
  ];
  return identity
    ? [
        ...args,
        "--signing",
        "identity",
        "--identity",
        identity.fingerprint,
        "--notarize",
        "--notary-profile",
        notarizationProfile,
        "--archive",
      ]
    : [...args, "--signing", "adhoc"];
}

export async function stageMacosInputs(bundle, destination) {
  rmSync(destination, { recursive: true, force: true });
  await stageAgentCoreRuntimeAssets(bundle, destination);
}

function verifyBundleSignature(target, identity, identifier, deep = false) {
  if (identity) {
    verifyDeveloperIdSignature(target, identity, identifier, { deep });
  } else {
    run("/usr/bin/codesign", [
      "--verify",
      "--strict",
      ...(deep ? ["--deep"] : []),
      target,
    ]);
    const report = signatureReport(target);
    if (
      !/^Signature=adhoc$/mu.test(report) ||
      parseCodeDirectoryIdentifier(report) !== identifier
    )
      throw new Error(
        `expected ad hoc signature with identifier ${identifier}`,
      );
  }
}

function verifyIconFiles(app) {
  const resources = path.join(app, "Contents/Resources");
  const catalog = path.join(resources, "Assets.car");
  const info = JSON.parse(
    run("/usr/bin/xcrun", ["assetutil", "--info", catalog], { capture: true })
      .stdout,
  );
  if (!info.some((item) => item.Name === "AppIcon"))
    throw new Error("Assets.car has no AppIcon rendition");
  const icns = readFileSync(path.join(resources, "AppIcon.icns"));
  if (
    icns.length <= 8 ||
    icns.toString("ascii", 0, 4) !== "icns" ||
    icns.readUInt32BE(4) !== icns.length
  )
    throw new Error("invalid AppIcon.icns");
}

function verifyApp(check, app, identity, distribution, sections) {
  const executable = path.join(
    app,
    "Contents/MacOS",
    localProductIdentity.executableName,
  );
  const rg = path.join(app, "Contents/MacOS/rg");
  check("main architecture and sections", () => {
    verifyArchitecture(executable, distribution.executable);
    verifyMacosExecutableSections(sections, readFileSync(executable));
  });
  check("main signature", () =>
    verifyBundleSignature(app, identity, localProductIdentity.bundleId, true),
  );
  check("rg architecture and signature", () => {
    verifyArchitecture(rg, distribution.executable);
    verifyBundleSignature(rg, identity, `${localProductIdentity.bundleId}.rg`);
  });
  check("minimum system version", () => verifyMacosMinimumSystemVersion(app));
  check("Info.plist identity and icon names", () => verifyPlist(app));
  check("compiled icons", () => verifyIconFiles(app));
  check("Renderer file set and digests", () => verifyRenderer(app));
  check("tray icon", () => verifyTrayIcon(app));
  check("built-in office Skill", () =>
    verifyOfficeSkill(path.join(app, "Contents/Resources")),
  );
  // app.zon declares `.updates`, so the SDK writes the keys the update
  // helper trusts and builds the helper itself, signed inside the app.
  check("update keys", () => {
    const keys = readFileSync(
      path.join(app, "Contents/Resources/native-update.keys"),
      "utf8",
    );
    const expected = (
      distribution.updateTestKey === null
        ? trustedUpdateKeys(readUpdateConfig(repositoryRoot))
        : [distribution.updateTestKey]
    ).join(",");
    if (keys !== expected)
      throw new Error(
        "packaged native-update.keys differs from the keys this package trusts",
      );
  });
  check("update helper architecture and signature", () => {
    const helper = path.join(app, "Contents/Helpers/native-update");
    verifyArchitecture(helper, distribution.executable);
    verifyBundleSignature(
      helper,
      identity,
      `${localProductIdentity.bundleId}.native-update`,
    );
  });
  for (const target of ["licenses/ripgrep-LICENSE-MIT"]) {
    check(target, () => {
      if (
        !readFileSync(path.join(app, "Contents/Resources", target)).equals(
          readFileSync(path.join(inputsPath, path.basename(target))),
        )
      )
        throw new Error(`packaged ${target} differs from staged input`);
    });
  }
}

function assessApp(app) {
  run("/usr/bin/xcrun", ["stapler", "validate", app]);
  run("/usr/sbin/spctl", ["--assess", "--type", "execute", "--verbose=4", app]);
}

function resourceFork(file) {
  try {
    return readFileSync(file + "/..namedfork/rsrc");
  } catch (error) {
    if (error.code !== "ENOENT" && error.code !== "ENOTDIR") throw error;
    return Buffer.alloc(0);
  }
}

export function compareAppTrees(left, right) {
  const a = lstatSync(left),
    b = lstatSync(right);
  if (a.mode !== b.mode) throw new Error(`type or mode differs: ${right}`);
  if (a.isDirectory()) {
    const names = readdirSync(left).sort();
    if (JSON.stringify(names) !== JSON.stringify(readdirSync(right).sort()))
      throw new Error(`directory entries differ: ${right}`);
    for (const name of names)
      compareAppTrees(path.join(left, name), path.join(right, name));
  } else if (a.isSymbolicLink()) {
    if (readlinkSync(left) !== readlinkSync(right))
      throw new Error(`link differs: ${right}`);
  } else if (
    !a.isFile() ||
    a.size !== b.size ||
    !readFileSync(left).equals(readFileSync(right)) ||
    !resourceFork(left).equals(resourceFork(right))
  ) {
    throw new Error(`bundle file differs: ${right}`);
  }
}

export function verifyDmgRoot(mount, appName) {
  const entries = readdirSync(mount).sort();
  const expected = [".DS_Store", ".background", appName, "Applications"];
  if (JSON.stringify(entries) !== JSON.stringify(expected.sort()))
    throw new Error(`unexpected DMG root: ${entries.join(", ")}`);
}

function verifyArchives(
  check,
  dmg,
  zip,
  work,
  identity,
  distribution,
  sections,
) {
  check("DMG checksum", () =>
    run("/usr/bin/hdiutil", ["verify", dmg], { capture: true }),
  );
  check("DMG signature", () =>
    verifyDeveloperIdDiskImageSignature(dmg, identity),
  );
  check("DMG staple", () =>
    run("/usr/bin/xcrun", ["stapler", "validate", dmg]),
  );
  check("DMG Gatekeeper", () =>
    run("/usr/sbin/spctl", [
      "--assess",
      "--type",
      "open",
      "--context",
      "context:primary-signature",
      "--verbose=4",
      dmg,
    ]),
  );
  const unpack = path.join(work, "unpacked");
  run("/usr/bin/ditto", ["-x", "-k", zip, unpack]);
  const zipApp = path.join(unpack, path.basename(packagedAppPath));
  check("ZIP app staple and Gatekeeper", () => assessApp(zipApp));
  const mount = mkdtempSync(path.join(tmpdir(), "metawork-dmg-"));
  try {
    run(
      "/usr/bin/hdiutil",
      [
        "attach",
        "-readonly",
        "-nobrowse",
        "-noautoopen",
        "-mountpoint",
        mount,
        dmg,
      ],
      { capture: true },
    );
    try {
      const name = localPackageMetadata.displayName + ".app";
      const app = path.join(mount, name);
      check("DMG root", () => verifyDmgRoot(mount, name));
      check("DMG Applications link", () => {
        if (readlinkSync(path.join(mount, "Applications")) !== "/Applications")
          throw new Error("wrong Applications link");
      });
      check("DMG persisted Finder layout", () =>
        run(layoutPython, [layoutVerifier, mount, name], { capture: true }),
      );
      verifyApp(
        (label, fn) => check("DMG app " + label, fn),
        app,
        identity,
        distribution,
        sections,
      );
      check("DMG app staple and Gatekeeper", () => assessApp(app));
      check("ZIP/DMG app byte equality", () => compareAppTrees(app, zipApp));
    } finally {
      run("/usr/bin/hdiutil", ["detach", mount], { capture: true });
    }
  } finally {
    // Never recursively remove a mount after a failed detach.
    rmdirSync(mount);
  }
}

export function parseMacosPackageArguments(arguments_) {
  let architecture = "all";
  let architectureSeen = false;
  let signing = "required";
  let signingSeen = false;
  let updateTestKey = null;
  for (let index = 0; index < arguments_.length; index += 1) {
    const argument = arguments_[index];
    if (
      argument === "--update-test-key" ||
      argument.startsWith("--update-test-key=")
    ) {
      if (updateTestKey !== null)
        throw new Error("--update-test-key may only be specified once");
      updateTestKey =
        argument === "--update-test-key"
          ? (arguments_[++index] ?? "")
          : argument.slice("--update-test-key=".length);
      continue;
    }
    if (!argument.startsWith("--")) {
      if (architectureSeen) {
        throw new Error(
          "macOS package architecture may only be specified once",
        );
      }
      // Validated by macosPackageTargetIds, which owns the selection and
      // names the accepted values in its own failure.
      architecture = argument;
      architectureSeen = true;
      continue;
    }
    let value;
    if (argument === "--signing") {
      value = arguments_[index + 1];
      index += 1;
    } else if (argument.startsWith("--signing=")) {
      value = argument.slice("--signing=".length);
    } else {
      throw new Error(`unknown package:macos argument ${argument}`);
    }
    if (signingSeen) throw new Error("--signing may only be specified once");
    signingSeen = true;
    if (value !== "none" && value !== "required") {
      throw new Error("--signing must be none or required");
    }
    signing = value;
  }
  return Object.freeze({ architecture, signing, updateTestKey });
}

export function prepareArchives(sdkDmg, dmg, app, zip) {
  renameSync(sdkDmg, dmg);
  run("/usr/bin/ditto", [
    "-c",
    "-k",
    "--sequesterRsrc",
    "--keepParent",
    app,
    zip,
  ]);
}

async function packageArchitecture(distribution, bundle, identity) {
  await stageMacosInputs(bundle, inputsPath);
  verifyArchitecture(path.join(inputsPath, "rg"), distribution.executable);
  runNode("scripts/build.mjs", [
    "release",
    distribution.targetId,
    "--automatic-update-check",
    ...(distribution.updateTestKey === null
      ? []
      : [`--update-test-key=${distribution.updateTestKey}`]),
  ]);
  const main = path.join(
    repositoryRoot,
    "zig-out/bin",
    localProductIdentity.executableName,
  );
  verifyArchitecture(main, distribution.executable);
  const sections = macosExecutableSections(readFileSync(main));
  const packageDir = path.dirname(packagedAppPath);
  mkdirSync(packageDir, { recursive: true });
  const sdkDmg = path.join(packageDir, distribution.sdkDiskImageName);
  rmSync(packagedAppPath, { recursive: true, force: true });
  rmSync(sdkDmg, { force: true });
  const testManifest = path.join(repositoryRoot, updateTestManifestName);
  rmSync(testManifest, { force: true });
  if (distribution.updateTestKey !== null)
    writeFileSync(
      testManifest,
      withUpdateTestKey(
        readFileSync(path.join(repositoryRoot, "app.zon"), "utf8"),
        distribution.updateTestKey,
      ),
    );
  try {
    runNative(
      nativePackageArgs(
        identity,
        distribution.updateTestKey === null
          ? "app.zon"
          : updateTestManifestName,
      ),
    );
  } finally {
    rmSync(testManifest, { force: true });
  }

  const failures = [];
  function check(label, verify) {
    try {
      verify();
      console.log(`PASS ${label}`);
    } catch (error) {
      failures.push(`${label}: ${error.message}`);
      console.error(`FAIL ${failures.at(-1)}`);
    }
  }
  const work = mkdtempSync(path.join(packageDir, ".checking-"));
  try {
    const dmg = path.join(work, distribution.diskImageName);
    const zip = path.join(work, path.basename(distribution.updateArchivePath));
    if (identity) {
      prepareArchives(sdkDmg, dmg, packagedAppPath, zip);
    }
    verifyApp(check, packagedAppPath, identity, distribution, sections);
    if (identity)
      verifyArchives(check, dmg, zip, work, identity, distribution, sections);
    if (failures.length) throw new Error(failures.join("\n"));
    if (!identity) {
      console.log(
        `built unsigned ${distribution.artifact} macOS verification app ${packagedAppPath} (ad hoc)`,
      );
      return;
    }
    // Invalidate the old pair before promotion. An interruption can leave a
    // missing archive, never a new disk image next to a previous build's ZIP.
    rmSync(distribution.updateArchivePath, { force: true });
    renameSync(dmg, distribution.diskImagePath);
    try {
      renameSync(zip, distribution.updateArchivePath);
    } catch (error) {
      rmSync(distribution.diskImagePath);
      throw error;
    }
    for (const file of [
      distribution.diskImagePath,
      distribution.updateArchivePath,
    ]) {
      console.log(`built notarized ${file} (sha256=${fileDigest(file)})`);
    }
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
}

async function packageMacos(selection, signing, updateTestKey = null) {
  requireMacos();
  const updateConfig = readUpdateConfig(repositoryRoot);
  if (updateTestKey !== null) requireUpdateTestKey(updateTestKey, updateConfig);
  const distributions = macosPackageTargetIds(selection).map((targetId) =>
    macosDistributionForAgentCoreTarget(targetId, { updateTestKey }),
  );
  const bundles = new Map();
  for (const distribution of distributions) {
    bundles.set(
      distribution.targetId,
      await resolveAgentCorePackage(repositoryRoot, {
        targetId: distribution.targetId,
      }),
    );
  }
  preflightMacosIcon(macosIconComposerSourcePath, appIconPngSourcePath);
  // An acceptance build may be signed: it trusts its test key, not app.zon's
  // placeholders, and its *-updatetest files are never published.
  if (signing === "required" && updateTestKey === null)
    requireReleaseUpdateKeys(updateConfig, "A signed macOS package");
  const identity =
    signing === "required" ? resolveDistributionIdentity() : null;
  if (identity) run(layoutPython, [layoutVerifier, "--check-dependencies"]);
  const lock = inputsPath + ".lock";
  mkdirSync(path.dirname(lock), { recursive: true });
  mkdirSync(lock);
  try {
    for (const distribution of distributions) {
      await packageArchitecture(
        distribution,
        bundles.get(distribution.targetId),
        identity,
      );
    }
  } finally {
    try {
      rmSync(inputsPath, { recursive: true, force: true });
    } finally {
      rmdirSync(lock);
    }
  }
}

async function main() {
  const { architecture, signing, updateTestKey } = parseMacosPackageArguments(
    process.argv.slice(2),
  );
  await packageMacos(architecture, signing, updateTestKey);
}

const invokedPath = process.argv[1]
  ? pathToFileURL(path.resolve(process.argv[1])).href
  : null;
if (invokedPath === import.meta.url) {
  try {
    await main();
  } catch (error) {
    console.error(`error: ${error instanceof Error ? error.message : error}`);
    process.exitCode = 1;
  }
}
