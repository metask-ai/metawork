import { createHash, randomUUID } from "node:crypto";
import {
  copyFileSync,
  existsSync,
  mkdirSync,
  readFileSync,
  readdirSync,
  rmSync,
  statSync,
  renameSync,
  writeFileSync,
} from "node:fs";
import path from "node:path";
import process from "node:process";
import { pathToFileURL } from "node:url";

import { buildFrontend, nativeCli, repositoryRoot } from "./build.mjs";
import { readNativePackageManifest } from "./package-metadata.mjs";
import { runChild } from "./run-child-process.mjs";
import { verifyNativeAutomationIsolation } from "./verify-native-automation-isolation.mjs";
import { resolveAgentCorePackage } from "./agentcore-package.mjs";
import { verifyMainPackageStage } from "./main-package-contents.mjs";
import {
  stageAgentCoreRuntimeAssets,
  verifyAgentCoreRuntimeAssets,
} from "./agentcore-runtime-assets.mjs";

const packageManifest = readNativePackageManifest(repositoryRoot);
const windowsTrayIconSourcePath = path.join(
  repositoryRoot,
  "assets",
  "icons",
  "tray-icon.ico",
);
const windowsTrayIconRelativePath = path.join(
  "assets",
  "icons",
  "tray-icon.ico",
);
const windowsWindowIconSourcePath = path.join(
  repositoryRoot,
  "assets",
  "icons",
  "app-icon.ico",
);
const windowsWindowIconRelativePath = path.join(
  "assets",
  "icons",
  "app-icon.ico",
);

const windowsArchitecturePolicies = Object.freeze({
  x64: Object.freeze({
    targetId: "x86_64-windows-msvc",
    peMachine: 0x8664,
    sdkArchitecture: "x86_64",
  }),
  arm64: Object.freeze({
    targetId: "aarch64-windows-msvc",
    peMachine: 0xaa64,
    sdkArchitecture: "aarch64",
  }),
});

export function windowsDistributionForArchitecture(
  architecture,
  root = repositoryRoot,
  manifest = packageManifest,
) {
  const policy = windowsArchitecturePolicies[architecture];
  if (!policy) {
    throw new Error(
      `unsupported Windows package architecture ${architecture}; expected x64 or arm64`,
    );
  }
  const installerArtifactName = `${manifest.identity.executableName}-${manifest.metadata.version}-windows-${architecture}.exe`;
  return Object.freeze({
    architecture,
    installerArtifactName,
    installerArtifactPath: path.join(
      root,
      "zig-out",
      "package",
      installerArtifactName,
    ),
    sdkInstallerName: `${manifest.identity.executableName}-${manifest.metadata.version}-windows-${policy.sdkArchitecture}-setup.exe`,
    peMachine: policy.peMachine,
    releaseBuildPath: path.join(
      root,
      "zig-out",
      "package",
      `windows-release-build-${architecture}`,
    ),
    runtimeStagePath: path.join(
      root,
      "zig-out",
      "package",
      `windows-runtime-${architecture}`,
    ),
    targetId: policy.targetId,
  });
}
export const defaultWindowsTimestampUrl = "http://time.certum.pl";

export function parseWindowsPackageArguments(arguments_) {
  let architecture = "x64";
  let architectureSeen = false;
  let signing = "none";
  let signingSeen = false;
  for (let index = 0; index < arguments_.length; index += 1) {
    const argument = arguments_[index];
    if (argument === "x64" || argument === "arm64") {
      if (architectureSeen) {
        throw new Error(
          "Windows package architecture may only be specified once",
        );
      }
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
      throw new Error(`unknown package:windows argument ${argument}`);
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

function uniquePaths(paths) {
  const seen = new Set();
  return paths.filter((candidate) => {
    if (!candidate) return false;
    const key = path.resolve(candidate).toLowerCase();
    if (seen.has(key)) return false;
    seen.add(key);
    return true;
  });
}

export function windowsSignToolCandidates(
  environment = process.env,
  readDirectory = readdirSync,
) {
  const explicit = environment.METAWORK_WINDOWS_SIGNTOOL;
  if (explicit && !path.isAbsolute(explicit)) {
    throw new Error("METAWORK_WINDOWS_SIGNTOOL must be an absolute path");
  }
  const installed = [];
  const programFilesX86 = environment["ProgramFiles(x86)"];
  if (programFilesX86) {
    const kitsBin = path.join(programFilesX86, "Windows Kits", "10", "bin");
    let entries = [];
    try {
      entries = readDirectory(kitsBin, { withFileTypes: true });
    } catch (error) {
      if (error?.code !== "ENOENT") throw error;
    }
    const versions = entries
      .filter(
        (entry) =>
          entry.isDirectory() && /^\d+(?:\.\d+){2,3}$/u.test(entry.name),
      )
      .map((entry) => entry.name)
      .sort((left, right) =>
        right.localeCompare(left, "en", { numeric: true }),
      );
    for (const version of versions) {
      installed.push(path.join(kitsBin, version, "x64", "signtool.exe"));
    }
  }
  return uniquePaths([explicit, ...installed]);
}

export function resolveWindowsSignTool(
  environment = process.env,
  isFile = (candidate) => {
    try {
      return existsSync(candidate) && statSync(candidate).isFile();
    } catch {
      return false;
    }
  },
  candidates = windowsSignToolCandidates(environment),
) {
  const signTool = candidates.find(isFile);
  if (!signTool) {
    throw new Error(
      "Windows SDK x64 signtool.exe is required for signed packaging. Install the Windows SDK or set METAWORK_WINDOWS_SIGNTOOL to its absolute path.",
    );
  }
  return signTool;
}

export function windowsSigningConfiguration(
  options,
  environment = process.env,
  signTool = options.signing === "required"
    ? resolveWindowsSignTool(environment)
    : null,
) {
  if (options.signing === "none") return null;
  const certificateSha1 = (
    environment.METAWORK_WINDOWS_SIGNING_CERTIFICATE_SHA1 ?? ""
  )
    .replaceAll(" ", "")
    .toUpperCase();
  if (!/^[0-9A-F]{40}$/u.test(certificateSha1)) {
    throw new Error(
      "METAWORK_WINDOWS_SIGNING_CERTIFICATE_SHA1 must be the exact 40-digit certificate thumbprint",
    );
  }
  const timestampUrl =
    environment.METAWORK_WINDOWS_TIMESTAMP_URL ?? defaultWindowsTimestampUrl;
  let parsedTimestamp;
  try {
    parsedTimestamp = new URL(timestampUrl);
  } catch {
    throw new Error("METAWORK_WINDOWS_TIMESTAMP_URL must be an absolute URL");
  }
  if (!["http:", "https:"].includes(parsedTimestamp.protocol)) {
    throw new Error("METAWORK_WINDOWS_TIMESTAMP_URL must use HTTP or HTTPS");
  }
  return Object.freeze({
    certificateSha1,
    signTool,
    timestampUrl: parsedTimestamp.href,
  });
}

export function windowsSignArguments(configuration, filePath) {
  return [
    "sign",
    "/sha1",
    configuration.certificateSha1,
    "/fd",
    "SHA256",
    "/tr",
    configuration.timestampUrl,
    "/td",
    "SHA256",
    "/d",
    packageManifest.metadata.displayName,
    "/v",
    filePath,
  ];
}

export function windowsVerifyArguments(filePath) {
  return ["verify", "/pa", "/all", "/v", filePath];
}

export function readPortableExecutableSubsystem(executablePath) {
  return readPortableExecutableIdentity(executablePath).subsystem;
}

export function readPortableExecutableMachine(executablePath) {
  return readPortableExecutableIdentity(executablePath).machine;
}

function readPortableExecutableIdentity(executablePath) {
  const bytes = readFileSync(executablePath);
  if (bytes.length < 0x40 || bytes.toString("ascii", 0, 2) !== "MZ") {
    throw new Error(`${executablePath} is not a PE executable`);
  }
  const peOffset = bytes.readUInt32LE(0x3c);
  const optionalHeaderOffset = peOffset + 24;
  if (
    optionalHeaderOffset + 70 > bytes.length ||
    bytes.toString("ascii", peOffset, peOffset + 4) !== "PE\0\0"
  ) {
    throw new Error(`${executablePath} has an invalid PE header`);
  }
  const magic = bytes.readUInt16LE(optionalHeaderOffset);
  if (magic !== 0x10b && magic !== 0x20b) {
    throw new Error(`${executablePath} has an unsupported PE optional header`);
  }
  return Object.freeze({
    machine: bytes.readUInt16LE(peOffset + 4),
    subsystem: bytes.readUInt16LE(optionalHeaderOffset + 68),
  });
}

function requireRegularFile(filePath) {
  if (!existsSync(filePath) || !statSync(filePath).isFile()) {
    throw new Error(`Windows runtime package is missing ${filePath}`);
  }
}

function stageWindowsIcon(stagePath, sourcePath, relativePath) {
  requireRegularFile(sourcePath);
  const targetPath = path.join(stagePath, relativePath);
  mkdirSync(path.dirname(targetPath), { recursive: true });
  copyFileSync(sourcePath, targetPath);
  return targetPath;
}

function verifyWindowsIcon(stagePath, sourcePath, relativePath, label) {
  requireRegularFile(sourcePath);
  const targetPath = path.join(stagePath, relativePath);
  requireRegularFile(targetPath);
  const source = readFileSync(sourcePath);
  const packaged = readFileSync(targetPath);
  if (
    packaged.length < 6 ||
    !packaged.subarray(0, 4).equals(Buffer.from([0, 0, 1, 0])) ||
    packaged.readUInt16LE(4) === 0 ||
    !packaged.equals(source)
  ) {
    throw new Error(`packaged Windows ${label} is not the exact canonical ICO`);
  }
}

export function stageWindowsTrayIcon(
  stagePath,
  sourcePath = windowsTrayIconSourcePath,
) {
  return stageWindowsIcon(stagePath, sourcePath, windowsTrayIconRelativePath);
}

// The window icon the Host hands the WebView2 runtime for the taskbar button,
// Alt+Tab, the window thumbnail and the caption. The installer's own
// `app-icon.ico` at the package root belongs to the shortcuts and the
// uninstaller, so the Host's packaged icon path needs this copy.
export function stageWindowsWindowIcon(
  stagePath,
  sourcePath = windowsWindowIconSourcePath,
) {
  return stageWindowsIcon(stagePath, sourcePath, windowsWindowIconRelativePath);
}

export function verifyWindowsRuntimeStage(
  stagePath,
  distribution,
  manifest = packageManifest,
) {
  const executablePath = path.join(
    stagePath,
    "bin",
    `${manifest.identity.executableName}.exe`,
  );
  for (const relativePath of [
    path.join("bin", "WebView2Loader.dll"),
    "app-icon.ico",
    "package-manifest.zon",
    path.join("resources", "frontend", "dist", "index.html"),
    path.join("resources", "frontend", "dist", "asset-manifest.zon"),
  ]) {
    requireRegularFile(path.join(stagePath, relativePath));
  }
  verifyWindowsIcon(
    stagePath,
    windowsTrayIconSourcePath,
    windowsTrayIconRelativePath,
    "tray icon",
  );
  verifyWindowsIcon(
    stagePath,
    windowsWindowIconSourcePath,
    windowsWindowIconRelativePath,
    "window icon",
  );
  requireRegularFile(executablePath);
  const loaderPath = path.join(stagePath, "bin", "WebView2Loader.dll");
  if (readPortableExecutableSubsystem(executablePath) !== 2) {
    throw new Error(
      "Windows runtime package does not contain a GUI-subsystem executable",
    );
  }
  for (const [label, filePath] of [
    ["MetaWork executable", executablePath],
    ["WebView2 loader", loaderPath],
  ]) {
    const actualMachine = readPortableExecutableMachine(filePath);
    if (actualMachine !== distribution.peMachine) {
      throw new Error(
        `${label} PE machine is 0x${actualMachine.toString(16)}, expected ${distribution.architecture} 0x${distribution.peMachine.toString(16)}`,
      );
    }
  }
  const nativeManifest = readFileSync(
    path.join(stagePath, "package-manifest.zon"),
    "utf8",
  );
  for (const expected of [
    `.target = "windows"`,
    `.version = "${manifest.metadata.version}"`,
    `.app_id = "${manifest.identity.bundleId}"`,
    `.executable = "${manifest.identity.executableName}.exe"`,
    `.optimize = "ReleaseSafe"`,
    `.subsystem = "gui"`,
  ]) {
    if (!nativeManifest.includes(expected)) {
      throw new Error(`Windows package manifest is missing ${expected}`);
    }
  }
}

export function verifyWindowsInstaller(installerPath) {
  requireRegularFile(installerPath);
  const bytes = readFileSync(installerPath);
  if (
    bytes.length < 100_000 ||
    bytes.toString("ascii", 0, 2) !== "MZ" ||
    readPortableExecutableSubsystem(installerPath) !== 2
  ) {
    throw new Error("Windows installer is not a valid standalone EXE artifact");
  }
  return createHash("sha256").update(bytes).digest("hex");
}

export async function signWindowsFile(configuration, filePath, label) {
  await runChild(
    configuration.signTool,
    windowsSignArguments(configuration, filePath),
    { cwd: repositoryRoot, label, timeoutMs: null },
  );
  await verifyWindowsSignature(
    configuration,
    filePath,
    `${label} verification`,
  );
}

async function verifyWindowsSignature(configuration, filePath, label) {
  await runChild(configuration.signTool, windowsVerifyArguments(filePath), {
    cwd: repositoryRoot,
    label,
    timeoutMs: null,
  });
}

export function signedWindowsManifest(source) {
  const section = /^( *)\.installer = \.\{$/gmu;
  if (
    [...source.matchAll(section)].length !== 1 ||
    /\.sign_command\s*=/u.test(source)
  ) {
    throw new Error("Expected one unsigned installer section in app.zon");
  }
  return source.replace(
    section,
    '$&\n$1    .sign_command = "node scripts/sign-windows-file.mjs %1",',
  );
}

async function packageWindows() {
  if (process.platform !== "win32") {
    throw new Error("package:windows must run on Windows");
  }
  const options = parseWindowsPackageArguments(process.argv.slice(2));
  const distribution = windowsDistributionForArchitecture(options.architecture);
  const signing = windowsSigningConfiguration(options);

  const bundle = await resolveAgentCorePackage(repositoryRoot, {
    targetId: distribution.targetId,
  });
  await buildFrontend(repositoryRoot, { target: bundle.target });
  rmSync(distribution.releaseBuildPath, { recursive: true, force: true });
  await runChild(
    "zig",
    [
      "build",
      `-Dtarget=${bundle.target}`,
      "-Doptimize=ReleaseSafe",
      "-Dautomatic-update-check=true",
      "-Ddistribution=true",
      "--prefix",
      distribution.releaseBuildPath,
    ],
    {
      cwd: repositoryRoot,
      label: "Isolated Windows ReleaseSafe build",
      timeoutMs: null,
    },
  );
  const releaseExecutablePath = path.join(
    distribution.releaseBuildPath,
    "bin",
    `${packageManifest.identity.executableName}.exe`,
  );
  await verifyNativeAutomationIsolation(releaseExecutablePath);

  rmSync(distribution.runtimeStagePath, { recursive: true, force: true });
  rmSync(distribution.installerArtifactPath, { force: true });
  stageWindowsTrayIcon(distribution.runtimeStagePath);
  stageWindowsWindowIcon(distribution.runtimeStagePath);
  const bin = path.join(distribution.runtimeStagePath, "bin");
  await stageAgentCoreRuntimeAssets(bundle, bin);

  const manifestPath = path.join(repositoryRoot, "app.zon");
  const signedPath = path.join(repositoryRoot, `.windows-${randomUUID()}.zon`);
  if (signing) {
    writeFileSync(
      signedPath,
      signedWindowsManifest(readFileSync(manifestPath, "utf8")),
      { flag: "wx" },
    );
  }
  try {
    await runChild(
      process.execPath,
      [
        nativeCli,
        "package",
        "--target",
        "windows",
        "--installer",
        "--manifest",
        signing ? signedPath : manifestPath,
        "--output",
        distribution.runtimeStagePath,
        "--binary",
        releaseExecutablePath,
        "--optimize",
        "ReleaseSafe",
        "--assets",
        path.join(repositoryRoot, "frontend", "dist"),
        ...(process.env.METAWORK_MAKENSIS
          ? ["--makensis", process.env.METAWORK_MAKENSIS]
          : []),
      ],
      {
        cwd: repositoryRoot,
        label: "Native SDK Windows installer",
        timeoutMs: null,
      },
    );
  } finally {
    if (signing) rmSync(signedPath, { force: true });
  }
  verifyWindowsRuntimeStage(distribution.runtimeStagePath, distribution);
  await verifyAgentCoreRuntimeAssets(bundle, bin);
  verifyMainPackageStage(distribution.runtimeStagePath);
  if (signing) {
    await verifyWindowsSignature(
      signing,
      path.join(bin, "WebView2Loader.dll"),
      "Microsoft WebView2Loader signature verification",
    );
  }
  const sdkInstaller = path.join(
    path.dirname(distribution.installerArtifactPath),
    distribution.sdkInstallerName,
  );
  renameSync(sdkInstaller, distribution.installerArtifactPath);
  if (signing) {
    await verifyWindowsSignature(
      signing,
      distribution.installerArtifactPath,
      "Windows installer signature verification",
    );
  }
  const digest = verifyWindowsInstaller(distribution.installerArtifactPath);
  const bytes = statSync(distribution.installerArtifactPath).size;
  console.log(
    `built ${signing ? "signed" : "unsigned"} Windows ${distribution.architecture} installer with NSIS: ${distribution.installerArtifactPath} (sha256=${digest}, ${bytes} bytes)`,
  );
}

const invokedPath = process.argv[1]
  ? pathToFileURL(path.resolve(process.argv[1])).href
  : null;
if (invokedPath === import.meta.url) {
  try {
    await packageWindows();
  } catch (error) {
    console.error(`error: ${error instanceof Error ? error.message : error}`);
    process.exitCode = 1;
  }
}
