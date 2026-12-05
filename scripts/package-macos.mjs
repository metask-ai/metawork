import { stageOfficeSkill, verifyOfficeSkill } from "./office-skill-assets.mjs";
import { withReleaseComponents } from "./office-component/release-manifest.mjs";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  copyFileSync,
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  readlinkSync,
  rmSync,
  statSync,
  symlinkSync,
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
  compileMacosAppIcon,
  removeCompiledMacosAppIcon,
  stageMacosAppIcon,
  verifyStagedMacosAppIcon,
} from "./native-sdk-compat/macos-icon-composer.mjs";
import { resolveAgentCorePackage } from "./agentcore-package.mjs";
import {
  macosExecutableMinimumSystemVersion,
  macosExecutableSections,
  verifyMacosExecutableSections,
} from "./macos-executable-integrity.mjs";
import {
  stageAgentCoreRuntimeAssets,
  verifyAgentCoreRuntimeAssets,
} from "./agentcore-runtime-assets.mjs";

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
const packagedTrayIconPath = path.join(
  packagedAppPath,
  "Contents",
  "Resources",
  "assets",
  "icons",
  "tray-icon.png",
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

export function macosDistributionForAgentCoreTarget(targetId) {
  const architecture =
    targetId === "aarch64-macos"
      ? { artifact: "arm64", executable: "arm64" }
      : targetId === "x86_64-macos"
        ? { artifact: "x64", executable: "x86_64" }
        : null;
  if (!architecture) {
    throw new Error(`unsupported macOS package target: ${targetId}`);
  }
  const diskImageName = `${localProductIdentity.executableName}-${localPackageMetadata.version}-macos-${architecture.artifact}.dmg`;
  const updateArchiveName = diskImageName.replace(/\.dmg$/u, ".zip");
  return Object.freeze({
    ...architecture,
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
    env: options.env,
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

export function parseNotarySubmission(output) {
  let value;
  try {
    value = JSON.parse(output);
  } catch {
    throw new Error("notarytool submission output is not valid JSON");
  }
  if (
    !value ||
    typeof value !== "object" ||
    Array.isArray(value) ||
    typeof value.id !== "string" ||
    !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/iu.test(
      value.id,
    ) ||
    typeof value.status !== "string" ||
    !["Accepted", "Invalid", "In Progress", "Rejected"].includes(value.status)
  ) {
    throw new Error("notarytool submission output has an invalid shape");
  }
  return Object.freeze({ id: value.id, status: value.status });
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

export function resolveDistributionIdentity() {
  requireMacos();
  const identities = run(
    "/usr/bin/security",
    [
      "find-identity",
      "-v",
      "-p",
      "codesigning",
      distributionSigningKeychainPath(),
    ],
    { capture: true },
  );
  const identity = selectDistributionCodeSigningIdentity(
    combinedOutput(identities),
  );
  const certificate = run(
    "/usr/bin/security",
    [
      "find-certificate",
      "-c",
      identity.name,
      "-p",
      distributionSigningKeychainPath(),
    ],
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

// Every signature here carries --timestamp, which is a hard dependency on
// Apple's RFC 3161 service, and the 0.2.13 release lost two signing runs to
// it. The system log says the failure was the TCP connection itself: DNS had
// already returned an IPv4 address, but the connection retransmitted SYN to
// port 80 seven times and timed out after about 15 seconds
// (NSURLErrorDomain -1001, response_status=-1, request_bytes=0,
// response_bytes=0). Not one HTTP request left the machine, so this was packet
// loss on the path and not server-side throttling, and Apple's own guidance on
// the symptom treats it as a transient service or network fault. With no retry
// at all, one blip threw away a signing and notarization sequence that takes
// over twenty minutes.
const timestampAttempts = 5;

// An allowlist, so an unrecognized failure still fails on the first attempt.
// A certificate, keychain, entitlement or policy failure is a real problem and
// retrying it only reaches the same failure more slowly - the point is to
// absorb a lost timestamp request, never to grind at a refusal.
export function isTimestampServiceFailure(output) {
  return /A timestamp was expected but was not found|The timestamp service is not available|errSecCSTimestamp|(?:^|[^0-9])-67882(?![0-9])/iu.test(
    output,
  );
}

// The whole retry decision in one place: how many seconds to wait before
// attempt + 1, or null to fail now. Bounded on purpose - a timestamp service
// that is still refusing after four waits is an outage to be reported, not
// something to sit in front of while the release machine is held.
export function timestampRetryPlan(attempt, output) {
  if (attempt >= timestampAttempts || !isTimestampServiceFailure(output))
    return null;
  return { attempts: timestampAttempts, delaySeconds: 10 * 2 ** (attempt - 1) };
}

function waitSeconds(seconds) {
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, seconds * 1000);
}

// Output is captured rather than inherited because the failure has to be read
// to be classified, so it is echoed on success to keep codesign's own report
// in the packaging log.
function runTimestampedCodesign(args, label) {
  for (let attempt = 1; ; attempt += 1) {
    try {
      const result = run("/usr/bin/codesign", args, { capture: true });
      const output = combinedOutput(result).trim();
      if (output) console.log(output);
      return result;
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      const plan = timestampRetryPlan(attempt, message);
      if (plan === null) throw error;
      console.warn(
        `${label}: Apple timestamp service failed on attempt ${attempt} of ${plan.attempts}, retrying in ${plan.delaySeconds}s`,
      );
      console.warn(message);
      waitSeconds(plan.delaySeconds);
    }
  }
}

export function signWithDeveloperId(targetPath, identity, options = {}) {
  requireMacos();
  requireTarget(targetPath);
  const identifier = options.identifier ?? localProductIdentity.bundleId;
  const args = [
    "--force",
    "--sign",
    identity.fingerprint,
    "--identifier",
    identifier,
    "--options",
    "runtime",
    "--timestamp",
  ];
  if (options.preserveEntitlements) {
    args.push("--preserve-metadata=entitlements");
  }
  args.push(targetPath);
  runTimestampedCodesign(args, `${path.basename(targetPath)} signing`);
}

function runNative(args) {
  requireTarget(nativeDispatcher);
  run(process.execPath, [nativeDispatcher, ...args]);
}

function runNode(script, args = [], options) {
  run(process.execPath, [path.join(repositoryRoot, script), ...args], options);
}

export function stageMacosTrayIcon(
  sourcePath = trayIconSourcePath,
  targetPath = packagedTrayIconPath,
) {
  if (!existsSync(sourcePath)) {
    throw new Error(`macOS tray icon is missing: ${sourcePath}`);
  }
  mkdirSync(path.dirname(targetPath), { recursive: true });
  copyFileSync(sourcePath, targetPath);
  if (!existsSync(targetPath)) {
    throw new Error(`macOS tray icon was not staged: ${targetPath}`);
  }
  return targetPath;
}

function regularFiles(root, directory = root) {
  const files = [];
  for (const entry of readdirSync(directory, { withFileTypes: true })) {
    const absolutePath = path.join(directory, entry.name);
    if (entry.isDirectory()) {
      files.push(...regularFiles(root, absolutePath));
    } else if (entry.isFile()) {
      files.push(path.relative(root, absolutePath));
    }
  }
  return files.sort();
}

function fileDigest(filePath) {
  return createHash("sha256").update(readFileSync(filePath)).digest("hex");
}

function verifyPackagedMacosExecutableArchitecture(expectedArchitecture) {
  const executable = path.join(
    packagedAppPath,
    "Contents",
    "MacOS",
    localProductIdentity.executableName,
  );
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

function packagedMinimumSystemVersion(appPath) {
  return macosExecutableMinimumSystemVersion(
    readFileSync(
      path.join(
        appPath,
        "Contents",
        "MacOS",
        localProductIdentity.executableName,
      ),
    ),
  );
}

export function stageMacosMinimumSystemVersion(appPath) {
  const version = packagedMinimumSystemVersion(appPath);
  run("/usr/bin/plutil", [
    "-replace",
    "LSMinimumSystemVersion",
    "-string",
    version,
    path.join(appPath, "Contents", "Info.plist"),
  ]);
  return verifyMacosMinimumSystemVersion(appPath);
}

export function verifyMacosMinimumSystemVersion(appPath) {
  const expected = packagedMinimumSystemVersion(appPath);
  const actual = run(
    "/usr/bin/plutil",
    [
      "-extract",
      "LSMinimumSystemVersion",
      "raw",
      "-o",
      "-",
      path.join(appPath, "Contents", "Info.plist"),
    ],
    { capture: true },
  ).stdout.trim();
  if (actual !== expected)
    throw new Error(
      `Info.plist LSMinimumSystemVersion is ${actual}, expected ${expected}`,
    );
  return expected;
}

// Everything a packaged .app can be held to without a signing identity: the
// Renderer it carries, its icons, its declared identity and minimum system.
// An unsigned run stops after this, because it is the last thing that can be
// proven rather than faked.
function verifyPackagedMacosAppContents(appIconArtifact) {
  verifyOfficeSkill(path.join(packagedAppPath, "Contents", "Resources"));
  const sourceAssets = path.join(repositoryRoot, "frontend", "dist");
  const packagedAssets = path.join(
    packagedAppPath,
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
  const plist = path.join(packagedAppPath, "Contents", "Info.plist");
  for (const [key, expected] of [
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
  verifyMacosMinimumSystemVersion(packagedAppPath);
  verifyStagedMacosAppIcon(appIconArtifact, packagedAppPath);
}

function verifyPackagedMacosApp(identity, appIconArtifact) {
  verifyPackagedMacosAppContents(appIconArtifact);
  return verifyDeveloperIdSignature(
    packagedAppPath,
    identity,
    localProductIdentity.bundleId,
    { deep: true },
  );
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

function appleScriptString(value) {
  if (value.includes("\0")) throw new Error("AppleScript string contains NUL");
  return value.replaceAll("\\", "\\\\").replaceAll('"', '\\"');
}

export function buildDmgFinderLayoutScript(mountPoint) {
  const target = appleScriptString(mountPoint);
  const appName = appleScriptString(`${localPackageMetadata.displayName}.app`);
  return `
tell application "Finder"
  set targetFolder to folder (POSIX file "${target}" as alias)
  open targetFolder
  delay 1
  set targetWindow to front window
  set current view of targetWindow to icon view
  set toolbar visible of targetWindow to false
  set statusbar visible of targetWindow to false
  set pathbar visible of targetWindow to false
  set bounds of targetWindow to {100, 100, 700, 440}
  set viewOptions to icon view options of targetWindow
  set arrangement of viewOptions to not arranged
  set icon size of viewOptions to 112
  set text size of viewOptions to 13
  set position of item "${appName}" of targetFolder to {165, 135}
  set position of item "Applications" of targetFolder to {435, 135}
  close targetWindow
  open targetFolder
  set targetWindow to front window
  delay 1
  set statusbar visible of targetWindow to false
  set bounds of targetWindow to {100, 100, 690, 430}
  delay 1
  set bounds of targetWindow to {100, 100, 700, 440}
  update targetFolder without registering applications
  delay 1
  close targetWindow
  delay 2
end tell
`;
}

function createDistributionDiskImage(identity, targetPath) {
  const workRoot = mkdtempSync(path.join(tmpdir(), "metawork-dmg-build-"));
  const stagingRoot = path.join(workRoot, "source");
  const mountPoint = path.join(workRoot, "mount");
  const writableDiskImagePath = path.join(workRoot, "layout.dmg");
  mkdirSync(stagingRoot);
  mkdirSync(mountPoint);
  let attached = false;
  try {
    const stagedAppPath = path.join(
      stagingRoot,
      `${localPackageMetadata.displayName}.app`,
    );
    run("/usr/bin/ditto", [packagedAppPath, stagedAppPath]);
    symlinkSync("/Applications", path.join(stagingRoot, "Applications"));
    run("/usr/bin/hdiutil", [
      "create",
      "-volname",
      localPackageMetadata.displayName,
      "-srcfolder",
      stagingRoot,
      "-format",
      "UDRW",
      "-fs",
      "HFS+",
      "-ov",
      writableDiskImagePath,
    ]);
    run(
      "/usr/bin/hdiutil",
      [
        "attach",
        "-readwrite",
        "-noverify",
        "-noautoopen",
        "-mountpoint",
        mountPoint,
        writableDiskImagePath,
      ],
      { capture: true },
    );
    attached = true;
    run("/usr/bin/osascript", ["-e", buildDmgFinderLayoutScript(mountPoint)]);
    run("/bin/sync", []);
    if (!existsSync(path.join(mountPoint, ".DS_Store"))) {
      throw new Error("Finder did not persist the DMG layout to .DS_Store");
    }
    for (const runtimeMetadata of [
      ".fseventsd",
      ".Spotlight-V100",
      ".Trashes",
    ]) {
      rmSync(path.join(mountPoint, runtimeMetadata), {
        recursive: true,
        force: true,
      });
    }
    run("/bin/sync", []);
    run("/usr/bin/hdiutil", ["detach", mountPoint], { capture: true });
    attached = false;
    run("/usr/bin/hdiutil", [
      "convert",
      writableDiskImagePath,
      "-format",
      "UDZO",
      "-ov",
      "-o",
      targetPath,
    ]);
  } finally {
    if (attached) {
      run("/usr/bin/hdiutil", ["detach", mountPoint], { capture: true });
    }
    rmSync(workRoot, { recursive: true, force: true });
  }
  runTimestampedCodesign(
    ["--force", "--sign", identity.fingerprint, "--timestamp", targetPath],
    `${path.basename(targetPath)} signing`,
  );
  verifyDeveloperIdDiskImageSignature(targetPath, identity);
  run("/usr/bin/hdiutil", ["verify", targetPath], {
    capture: true,
  });
}

function verifyDistributionDiskImage(identity, targetPath, executableSections) {
  const mountPoint = mkdtempSync(path.join(tmpdir(), "metawork-dmg-mount-"));
  let attached = false;
  try {
    run(
      "/usr/bin/hdiutil",
      [
        "attach",
        "-readonly",
        "-nobrowse",
        "-mountpoint",
        mountPoint,
        targetPath,
      ],
      { capture: true },
    );
    attached = true;
    const expectedAppName = `${localPackageMetadata.displayName}.app`;
    const entries = readdirSync(mountPoint);
    if (
      entries.sort().join("\n") !==
      [".DS_Store", "Applications", expectedAppName].sort().join("\n")
    ) {
      throw new Error(`DMG has unexpected root entries: ${entries.join(", ")}`);
    }
    const applicationsLink = path.join(mountPoint, "Applications");
    if (
      !lstatSync(applicationsLink).isSymbolicLink() ||
      readlinkSync(applicationsLink) !== "/Applications"
    ) {
      throw new Error(
        "DMG Applications entry is not an exact /Applications symlink",
      );
    }
    verifyDeveloperIdSignature(
      path.join(mountPoint, expectedAppName),
      identity,
      undefined,
      { deep: true },
    );
    verifyMacosExecutableSections(
      executableSections,
      readFileSync(
        path.join(
          mountPoint,
          expectedAppName,
          "Contents",
          "MacOS",
          localProductIdentity.executableName,
        ),
      ),
    );
    verifyMacosMinimumSystemVersion(path.join(mountPoint, expectedAppName));
  } finally {
    if (attached) {
      run("/usr/bin/hdiutil", ["detach", mountPoint], { capture: true });
    }
    rmSync(mountPoint, { recursive: true, force: true });
  }
}

function notarizeDiskImage(
  identity,
  distributionDiskImagePath,
  executableSections,
) {
  const result = run(
    "/usr/bin/xcrun",
    [
      "notarytool",
      "submit",
      distributionDiskImagePath,
      "--keychain-profile",
      notarizationProfile,
      "--wait",
      "--timeout",
      "2h",
      "--output-format",
      "json",
      "--no-progress",
    ],
    { capture: true },
  );
  const submission = parseNotarySubmission(result.stdout);
  if (submission.status !== "Accepted") {
    throw new Error(
      `Apple notarization ${submission.id} finished with status ${submission.status}; inspect it with xcrun notarytool log ${submission.id} --keychain-profile ${notarizationProfile}`,
    );
  }

  run("/usr/bin/xcrun", ["stapler", "staple", "-v", distributionDiskImagePath]);
  run("/usr/bin/xcrun", [
    "stapler",
    "validate",
    "-v",
    distributionDiskImagePath,
  ]);
  run("/usr/sbin/spctl", [
    "--assess",
    "--type",
    "open",
    "--context",
    "context:primary-signature",
    "--verbose=4",
    distributionDiskImagePath,
  ]);
  run("/usr/bin/hdiutil", ["verify", distributionDiskImagePath], {
    capture: true,
  });
  verifyDeveloperIdDiskImageSignature(distributionDiskImagePath, identity);
  verifyDistributionDiskImage(
    identity,
    distributionDiskImagePath,
    executableSections,
  );

  const digest = createHash("sha256")
    .update(readFileSync(distributionDiskImagePath))
    .digest("hex");
  return { artifactPath: distributionDiskImagePath, digest, submission };
}

async function buildPackagedMacosApp(
  identity,
  distribution,
  appIconArtifact,
  agentCoreBundle,
  env,
) {
  runNode(
    "scripts/build.mjs",
    ["release", distribution.targetId, "--automatic-update-check"],
    { env },
  );
  const binary = path.join(
    repositoryRoot,
    "zig-out",
    "bin",
    localProductIdentity.executableName,
  );
  const executableSections = macosExecutableSections(readFileSync(binary));
  rmSync(packagedAppPath, { recursive: true, force: true });
  runNative([
    "package",
    "--target",
    "macos",
    "--binary",
    binary,
    "--optimize",
    "ReleaseSafe",
    "--assets",
    "frontend/dist",
    "--signing",
    "none",
  ]);
  stageOfficeSkill(
    path.join(repositoryRoot, "zig-out", "Resources"),
    path.join(packagedAppPath, "Contents", "Resources"),
  );
  stageMacosAppIcon(appIconArtifact, packagedAppPath);
  stageMacosMinimumSystemVersion(packagedAppPath);
  stageMacosTrayIcon();
  const executableDirectory = path.join(packagedAppPath, "Contents", "MacOS");
  const runtimeAssetOptions = {
    licenseDirectory: path.join(
      packagedAppPath,
      "Contents",
      "Resources",
      "licenses",
    ),
  };
  await stageAgentCoreRuntimeAssets(
    agentCoreBundle,
    executableDirectory,
    runtimeAssetOptions,
  );
  await verifyAgentCoreRuntimeAssets(
    agentCoreBundle,
    executableDirectory,
    runtimeAssetOptions,
  );
  verifyPackagedMacosExecutableArchitecture(distribution.executable);
  // Where an unsigned package stops, which is the same boundary
  // scripts/package-windows.mjs draws: the whole distribution packaging path
  // runs, and only the steps that need the certificate are left out. A machine
  // without a Developer ID still proves that the .app a signed run would sign
  // can be built and is structurally the right one, which is what makes this
  // path checkable anywhere instead of only on the release machine.
  if (identity === null) {
    verifyMacosExecutableSections(
      executableSections,
      readFileSync(
        path.join(executableDirectory, localProductIdentity.executableName),
      ),
    );
    verifyPackagedMacosAppContents(appIconArtifact);
    return { executableSections };
  }
  const ripgrepPath = path.join(executableDirectory, "rg");
  signWithDeveloperId(ripgrepPath, identity, {
    identifier: `${localProductIdentity.bundleId}.agentcore.rg`,
  });
  verifyDeveloperIdSignature(
    ripgrepPath,
    identity,
    `${localProductIdentity.bundleId}.agentcore.rg`,
  );
  signWithDeveloperId(packagedAppPath, identity, {
    preserveEntitlements: true,
  });
  verifyMacosExecutableSections(
    executableSections,
    readFileSync(
      path.join(executableDirectory, localProductIdentity.executableName),
    ),
  );
  return {
    ...verifyPackagedMacosApp(identity, appIconArtifact),
    executableSections,
  };
}

// The same shape scripts/package-windows.mjs takes, with the opposite default:
// Windows packaging is also the ordinary local way to build an installer, while
// this entry only ever produces a release artifact, so leaving the certificate
// out has to be asked for rather than fallen into. A release operator running
// the documented command cannot end up with an unsigned .app.
export function parseMacosPackageArguments(arguments_) {
  let architecture = "all";
  let architectureSeen = false;
  let signing = "required";
  let signingSeen = false;
  for (let index = 0; index < arguments_.length; index += 1) {
    const argument = arguments_[index];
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
  return Object.freeze({ architecture, signing });
}

async function packageMacos(selection, signing) {
  requireMacos();
  if (signing === "required")
    return withReleaseComponents((env) =>
      packageMacosTargets(selection, signing, env),
    );
  return packageMacosTargets(selection, signing);
}

async function packageMacosTargets(selection, signing, env) {
  const distributions = macosPackageTargetIds(selection).map(
    macosDistributionForAgentCoreTarget,
  );
  const agentCoreBundles = new Map();
  for (const distribution of distributions) {
    agentCoreBundles.set(
      distribution.targetId,
      await resolveAgentCorePackage(repositoryRoot, {
        targetId: distribution.targetId,
      }),
    );
  }
  const appIconArtifact = compileMacosAppIcon(
    macosIconComposerSourcePath,
    appIconPngSourcePath,
  );
  try {
    // Read only when it is going to be used. Resolving it first meant a
    // machine without the certificate could not reach any build step at all,
    // which is why no part of this path ran anywhere but the release machine.
    const identity =
      signing === "required" ? resolveDistributionIdentity() : null;
    for (const distribution of distributions) {
      const signature = await buildPackagedMacosApp(
        identity,
        distribution,
        appIconArtifact,
        agentCoreBundles.get(distribution.targetId),
        env,
      );
      if (identity === null) {
        console.log(
          `built unsigned ${distribution.artifact} macOS app ${packagedAppPath}: no disk image, signature or notarization, a verification artifact and never a release artifact`,
        );
        continue;
      }
      createDistributionDiskImage(identity, distribution.diskImagePath);
      const notarized = notarizeDiskImage(
        identity,
        distribution.diskImagePath,
        signature.executableSections,
      );
      run("/usr/bin/xcrun", ["stapler", "staple", "-v", packagedAppPath]);
      run("/usr/bin/xcrun", ["stapler", "validate", "-v", packagedAppPath]);
      rmSync(distribution.updateArchivePath, { force: true });
      run("/usr/bin/ditto", [
        "-c",
        "-k",
        "--sequesterRsrc",
        "--keepParent",
        packagedAppPath,
        distribution.updateArchivePath,
      ]);
      console.log(
        `built notarized update archive ${distribution.updateArchivePath}`,
      );
      console.log(
        `built Developer ID signed and notarized ${distribution.artifact} package ${packagedAppPath} (${signature.policy})`,
      );
      console.log(
        `Apple notarization ${notarized.submission.id} accepted; final DMG ${notarized.artifactPath} (sha256=${notarized.digest})`,
      );
    }
  } finally {
    removeCompiledMacosAppIcon(appIconArtifact);
  }
}

async function main() {
  const { architecture, signing } = parseMacosPackageArguments(
    process.argv.slice(2),
  );
  await packageMacos(architecture, signing);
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
