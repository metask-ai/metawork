import { createHash } from "node:crypto";
import { execFile } from "node:child_process";
import { lstat, readFile, readdir, realpath, stat } from "node:fs/promises";
import path from "node:path";
import { isDeepStrictEqual, promisify } from "node:util";

const execFileAsync = promisify(execFile);
const maxManifestBytes = 1024 * 1024;
const maxPayloadBytes = 128 * 1024 * 1024;
const maxPayloadFiles = 256;
const supportedAbiVersion = 1;
const supportedAbiRevision = 29;
// What a platform package carries outside its bundle: npm's package.json and
// LICENSE, and the Node binding MetaWork does not use.
const npmPackageEntries = [
  "LICENSE",
  "package.json",
  "node/",
  "node/metacodes.node",
];

const targetPolicies = [
  {
    supportedHosts: [{ platform: "win32", architectures: ["x64", "arm64"] }],
    id: "aarch64-windows-msvc",
    npmPackage: "@zogien/agent-sdk-win32-arm64",
    architecture: "aarch64",
    os: "windows",
    abi: "msvc",
    rustTarget: "aarch64-pc-windows-msvc",
    zigTarget: /^aarch64-windows\.[a-z0-9_]+\.\.\.[a-z0-9_]+-msvc$/,
    library: "lib/metask_agentcore.lib",
    sharedLibrary: "lib/metask_agentcore.dll",
    installName: null,
    optimize: "ReleaseSafe",
    systemLibraries: ["advapi32", "crypt32"],
    abiRevision: supportedAbiRevision,
    abiTableSize: 80,
    lock: path.join(
      "build_support",
      "agentcore-bundle.windows-aarch64.lock.json",
    ),
  },
  {
    supportedHosts: [{ platform: "win32", architectures: ["x64"] }],
    id: "x86_64-windows-msvc",
    npmPackage: "@zogien/agent-sdk-win32-x64",
    architecture: "x86_64",
    os: "windows",
    abi: "msvc",
    rustTarget: "x86_64-pc-windows-msvc",
    zigTarget: /^x86_64-windows\.[a-z0-9_]+\.\.\.[a-z0-9_]+-msvc$/,
    library: "lib/metask_agentcore.lib",
    sharedLibrary: "lib/metask_agentcore.dll",
    installName: null,
    optimize: "ReleaseSafe",
    systemLibraries: ["advapi32", "crypt32"],
    abiRevision: supportedAbiRevision,
    abiTableSize: 80,
    lock: path.join(
      "build_support",
      "agentcore-bundle.windows-x86_64.lock.json",
    ),
  },
  {
    supportedHosts: [{ platform: "darwin", architectures: ["arm64"] }],
    id: "aarch64-macos",
    npmPackage: "@zogien/agent-sdk-darwin-arm64",
    architecture: "aarch64",
    os: "macos",
    abi: "none",
    rustTarget: "aarch64-apple-darwin",
    zigTarget: /^aarch64-macos\.([0-9]+\.[0-9]+)\.\.\.[0-9]+\.[0-9]+-none$/,
    library: "lib/libmetask_agentcore.a",
    sharedLibrary: "lib/libmetask_agentcore.dylib",
    installName: "@rpath/libmetask_agentcore.dylib",
    optimize: "ReleaseSafe",
    systemLibraries: [],
    abiRevision: supportedAbiRevision,
    abiTableSize: 80,
    lock: path.join(
      "build_support",
      "agentcore-bundle.macos-aarch64.lock.json",
    ),
  },
  {
    supportedHosts: [{ platform: "darwin", architectures: ["arm64", "x64"] }],
    id: "x86_64-macos",
    npmPackage: "@zogien/agent-sdk-darwin-x64",
    architecture: "x86_64",
    os: "macos",
    abi: "none",
    rustTarget: "x86_64-apple-darwin",
    zigTarget: /^x86_64-macos\.([0-9]+\.[0-9]+)\.\.\.[0-9]+\.[0-9]+-none$/,
    library: "lib/libmetask_agentcore.a",
    sharedLibrary: "lib/libmetask_agentcore.dylib",
    installName: "@rpath/libmetask_agentcore.dylib",
    optimize: "ReleaseSafe",
    systemLibraries: [],
    abiRevision: supportedAbiRevision,
    abiTableSize: 80,
    lock: path.join("build_support", "agentcore-bundle.macos-x86_64.lock.json"),
  },
];

function requireValue(condition, message) {
  if (!condition) throw new Error(message);
}

function requireString(value, field) {
  requireValue(
    typeof value === "string" && value.length > 0,
    `${field} must be a non-empty string`,
  );
  return value;
}

function requireExactKeys(value, keys, field) {
  requireValue(
    value !== null && typeof value === "object" && !Array.isArray(value),
    `${field} must be an object`,
  );
  requireValue(
    isDeepStrictEqual(Object.keys(value).sort(), [...keys].sort()),
    `${field} fields do not match the AgentCore manifest contract`,
  );
}

function requireStringArray(value, field) {
  requireValue(Array.isArray(value), `${field} must be an array`);
  for (const [index, item] of value.entries())
    requireString(item, `${field}[${index}]`);
}

function requireSafePayloadPath(value, field) {
  const relativePath = requireString(value, field);
  requireValue(
    Buffer.byteLength(relativePath) <= 1024,
    `${field} exceeds 1024 bytes`,
  );
  requireValue(
    !relativePath.includes("\0") && !relativePath.includes("\\"),
    `${field} contains an unsafe separator`,
  );
  requireValue(
    /^[A-Za-z0-9._/-]+$/.test(relativePath),
    `${field} contains unsupported path characters`,
  );
  requireValue(
    !path.posix.isAbsolute(relativePath) &&
      path.posix.normalize(relativePath) === relativePath &&
      !relativePath.endsWith("/") &&
      relativePath
        .split("/")
        .every(
          (segment) => segment !== "" && segment !== "." && segment !== "..",
        ),
    `${field} must be a normalized relative file path`,
  );
  requireValue(
    relativePath !== "manifest.json",
    "manifest.json cannot list itself as a payload",
  );
  return relativePath;
}

function expectedBundleEntries(payloadPaths) {
  const entries = new Set(["manifest.json", ...payloadPaths]);
  for (const relativePath of payloadPaths) {
    const segments = relativePath.split("/");
    for (let index = 1; index < segments.length; index += 1)
      entries.add(`${segments.slice(0, index).join("/")}/`);
  }
  return [...entries].sort();
}

function requireSupportedHost(policy, platform, architecture) {
  const supported = policy.supportedHosts.some(
    (host) =>
      host.platform === platform && host.architectures.includes(architecture),
  );
  if (!supported)
    throw new Error(
      `unsupported AgentCore host target: ${architecture}-${platform} cannot consume ${policy.id}`,
    );
}

export function policyForTargetId(targetId) {
  const policy = targetPolicies.find((candidate) => candidate.id === targetId);
  if (!policy)
    throw new Error(`unsupported AgentCore bundle target: ${targetId}`);
  return policy;
}

export function defaultAgentCoreTargetId(
  platform = process.platform,
  architecture = process.arch,
) {
  const matches = targetPolicies.filter((policy) =>
    policy.supportedHosts.some(
      (host) =>
        host.platform === platform &&
        host.architectures.includes(architecture) &&
        policy.architecture ===
          (architecture === "arm64" ? "aarch64" : "x86_64"),
    ),
  );
  if (matches.length !== 1) {
    throw new Error(
      `unsupported AgentCore host target: ${architecture}-${platform}`,
    );
  }
  return matches[0].id;
}

export function stagedAgentCoreBundleRoot(repositoryRoot, targetId) {
  policyForTargetId(targetId);
  return path.join(repositoryRoot, ".agentcore", "bundles", targetId);
}

export async function loadLockedAgentCoreManifest(repositoryRoot, targetId) {
  const policy = policyForTargetId(targetId);
  const bytes = await readFile(path.join(repositoryRoot, policy.lock), "utf8");
  const manifest = JSON.parse(bytes);
  requireValue(
    manifest.contract?.binary_abi_revision === supportedAbiRevision,
    `AgentCore ${targetId} requires a revision ${supportedAbiRevision} repository lock and clean bundle; the locked revision ${manifest.contract?.binary_abi_revision} is no longer accepted`,
  );
  return { bytes, manifest, policy };
}

export async function readAgentCoreBundleTargetId(bundleRoot) {
  const bytes = await readFile(path.join(bundleRoot, "manifest.json"), "utf8");
  const manifest = JSON.parse(bytes);
  return requireString(manifest?.target?.id, "target.id");
}

async function sha256(filePath) {
  const metadata = await stat(filePath);
  requireValue(
    metadata.size <= maxPayloadBytes,
    `AgentCore artifact exceeds 128 MiB: ${filePath}`,
  );
  const bytes = await readFile(filePath);
  return createHash("sha256").update(bytes).digest("hex");
}

async function listBundleEntries(root, relativeDirectory = "") {
  const entries = await readdir(path.join(root, relativeDirectory), {
    withFileTypes: true,
  });
  const result = [];
  for (const entry of entries) {
    const relativePath = path.posix.join(relativeDirectory, entry.name);
    const metadata = await lstat(path.join(root, relativePath));
    requireValue(
      !metadata.isSymbolicLink(),
      `AgentCore bundle contains a symbolic link: ${relativePath}`,
    );
    if (metadata.isDirectory()) {
      result.push(`${relativePath}/`);
      result.push(...(await listBundleEntries(root, relativePath)));
    } else {
      requireValue(
        metadata.isFile(),
        `AgentCore bundle contains a non-file entry: ${relativePath}`,
      );
      result.push(relativePath);
    }
  }
  return result;
}

export async function validateAgentCoreBundle(bundleRoot, options = {}) {
  requireValue(
    path.isAbsolute(bundleRoot),
    "AGENTCORE_BUNDLE_ROOT must be absolute",
  );
  requireValue(
    !(await lstat(bundleRoot)).isSymbolicLink(),
    "AgentCore bundle root must not be a symbolic link",
  );
  const root = await realpath(bundleRoot);
  const manifestPath = path.join(root, "manifest.json");
  requireValue(
    (await stat(manifestPath)).size <= maxManifestBytes,
    "AgentCore manifest exceeds 1 MiB",
  );

  let manifest;
  let manifestBytes;
  try {
    manifestBytes = await readFile(manifestPath, "utf8");
    manifest = JSON.parse(manifestBytes);
  } catch (error) {
    throw new Error(`invalid AgentCore manifest: ${error.message}`, {
      cause: error,
    });
  }
  requireExactKeys(
    manifest,
    [
      "schema_version",
      "vendor",
      "name",
      "version",
      "source",
      "toolchain",
      "target",
      "build",
      "link",
      "contract",
      "shared_library",
      "runtime_assets",
      "files",
    ],
    "manifest",
  );
  requireExactKeys(manifest.source, ["commit", "dirty"], "source");
  requireExactKeys(manifest.toolchain, ["zig_version"], "toolchain");
  requireExactKeys(
    manifest.target,
    ["id", "architecture", "os", "abi", "zig_target", "rust_target"],
    "target",
  );
  requireExactKeys(manifest.build, ["optimize", "strip"], "build");
  requireExactKeys(
    manifest.link,
    ["requires_c_runtime", "system_libraries", "system_frameworks"],
    "link",
  );
  requireExactKeys(
    manifest.contract,
    [
      "binary_abi_status",
      "binary_abi_version",
      "binary_abi_revision",
      "binary_abi_table_size",
    ],
    "contract",
  );
  if (options.expectedManifest) {
    requireValue(
      isDeepStrictEqual(manifest, options.expectedManifest),
      "AgentCore manifest does not match the repository lock",
    );
  }
  if (options.expectedManifestBytes !== undefined) {
    requireValue(
      manifestBytes === options.expectedManifestBytes,
      "AgentCore manifest bytes do not match the repository lock",
    );
  }

  requireValue(
    manifest.schema_version === 1,
    "unsupported AgentCore manifest schema",
  );
  requireValue(
    manifest.vendor === "metask" && manifest.name === "agentcore",
    "unexpected AgentCore bundle identity",
  );
  const version = requireString(manifest.version, "version");
  const commit = requireString(manifest.source.commit, "source.commit");
  requireValue(
    /^[0-9a-f]{40}$/.test(commit),
    "source.commit must be a full lowercase SHA",
  );
  requireValue(
    typeof manifest.source.dirty === "boolean",
    "source.dirty must be boolean",
  );
  requireValue(
    manifest.source.dirty === false,
    "AgentCore bundle must come from a clean source checkout",
  );
  requireValue(
    version === version.trim() &&
      /^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)-fork\.[1-9]\d*$/.test(version),
    "AgentCore version must be a fork release (major.minor.patch-fork.N)",
  );

  const zigVersion = requireString(
    manifest.toolchain.zig_version,
    "toolchain.zig_version",
  );
  const policy = policyForTargetId(manifest.target.id);
  requireSupportedHost(
    policy,
    options.platform ?? process.platform,
    options.architecture ?? process.arch,
  );
  requireValue(
    manifest.target.id === policy.id,
    "bundle target id does not match its architecture and OS",
  );
  requireValue(
    manifest.target.os === policy.os,
    `bundle OS ${manifest.target.os} does not match ${policy.os}`,
  );
  requireValue(
    manifest.target.architecture === policy.architecture,
    `bundle architecture ${manifest.target.architecture} does not match ${policy.architecture}`,
  );
  requireValue(
    manifest.target.abi === policy.abi,
    "unsupported AgentCore target ABI",
  );
  const zigTarget = requireString(
    manifest.target.zig_target,
    "target.zig_target",
  );
  const zigTargetMatch = zigTarget.match(policy.zigTarget);
  requireValue(zigTargetMatch, "unsupported AgentCore resolved target");
  requireValue(
    manifest.target.rust_target === policy.rustTarget,
    "unsupported AgentCore Rust target",
  );
  requireValue(
    manifest.build.optimize === policy.optimize,
    "unsupported AgentCore optimize mode",
  );
  requireValue(
    manifest.build.strip === true,
    "AgentCore bundle must be stripped",
  );
  requireValue(
    manifest.link.requires_c_runtime === true,
    "AgentCore bundle must require the C runtime",
  );
  requireStringArray(manifest.link.system_libraries, "link.system_libraries");
  requireStringArray(manifest.link.system_frameworks, "link.system_frameworks");
  requireValue(
    isDeepStrictEqual(manifest.link.system_libraries, policy.systemLibraries) &&
      manifest.link.system_frameworks.length === 0,
    "unsupported AgentCore system link inputs",
  );
  requireValue(
    manifest.contract.binary_abi_status === "experimental",
    "unsupported AgentCore binary ABI status",
  );
  requireValue(
    manifest.contract.binary_abi_version === supportedAbiVersion,
    "unsupported AgentCore binary ABI",
  );
  requireValue(
    manifest.contract.binary_abi_revision === policy.abiRevision,
    `unsupported AgentCore binary ABI revision for ${policy.id}`,
  );
  requireValue(
    manifest.contract.binary_abi_table_size === policy.abiTableSize,
    "unsupported AgentCore binary ABI table size",
  );
  requireValue(
    Array.isArray(manifest.files),
    "AgentCore manifest files must be an array",
  );
  requireValue(
    manifest.files.length > 0 && manifest.files.length <= maxPayloadFiles,
    "AgentCore manifest file count is out of bounds",
  );
  const declaredFiles = manifest.files.map((file, index) => {
    requireExactKeys(file, ["path", "sha256"], `files[${index}]`);
    const relativePath = requireSafePayloadPath(
      file.path,
      `files[${index}].path`,
    );
    requireValue(
      /^[0-9a-f]{64}$/.test(file.sha256),
      `invalid checksum for ${relativePath}`,
    );
    return relativePath;
  });
  requireValue(
    new Set(declaredFiles).size === declaredFiles.length,
    "AgentCore manifest contains a duplicate payload path",
  );
  requireValue(
    new Set(declaredFiles.map((relativePath) => relativePath.toLowerCase()))
      .size === declaredFiles.length,
    "AgentCore manifest contains a case-colliding payload path",
  );

  requireExactKeys(
    manifest.shared_library,
    ["path", "entry_point", "install_name", "needed"],
    "shared_library",
  );
  requireValue(
    manifest.shared_library.path === policy.sharedLibrary &&
      manifest.shared_library.entry_point === "metask_agentcore_get_api" &&
      manifest.shared_library.install_name === policy.installName,
    "unsupported AgentCore shared library identity",
  );
  requireStringArray(manifest.shared_library.needed, "shared_library.needed");
  requireValue(
    new Set(manifest.shared_library.needed).size ===
      manifest.shared_library.needed.length,
    "AgentCore shared library contains duplicate loader dependencies",
  );
  for (const library of [policy.library, policy.sharedLibrary])
    requireValue(
      declaredFiles.includes(library),
      `AgentCore library must be checksum-pinned in files: ${library}`,
    );

  requireValue(
    Array.isArray(manifest.runtime_assets) &&
      manifest.runtime_assets.length === 1,
    "AgentCore runtime_assets must declare exactly one ripgrep asset",
  );
  const asset = manifest.runtime_assets[0];
  requireExactKeys(
    asset,
    ["name", "version", "revision", "path", "upstream", "license", "role"],
    "runtime_assets[0]",
  );
  for (const field of ["version", "revision"])
    requireString(asset[field], `runtime_assets[0].${field}`);
  requireValue(
    asset.name === "ripgrep" &&
      asset.path === (policy.os === "windows" ? "bin/rg.exe" : "bin/rg") &&
      asset.upstream === "https://github.com/BurntSushi/ripgrep" &&
      asset.license === "MIT OR Unlicense" &&
      asset.role === "bundled workspace search executable",
    "unsupported AgentCore runtime asset contract",
  );
  const runtimeFiles = [asset.path, "bin/ripgrep-LICENSE-MIT"].map(
    (assetPath) => {
      const file = manifest.files.find((entry) => entry.path === assetPath);
      requireValue(
        file,
        `AgentCore runtime asset must be checksum-pinned in files: ${assetPath}`,
      );
      return file;
    },
  );

  // An npm platform package is the bundle with npm's own two files and the
  // package's Node binding beside it. Only those names are let through, and
  // only for a caller that says the directory is such a package; the staged
  // preflight never says so. None of them is in the manifest, so none is
  // checksum-pinned or staged.
  const actualEntries = (await listBundleEntries(root))
    .filter(
      (entry) => !options.npmPackage || !npmPackageEntries.includes(entry),
    )
    .sort();
  requireValue(
    isDeepStrictEqual(actualEntries, expectedBundleEntries(declaredFiles)),
    "AgentCore bundle filesystem contains missing or unknown entries",
  );
  for (const file of manifest.files) {
    const actual = await sha256(path.join(root, file.path));
    requireValue(
      actual === file.sha256,
      `AgentCore checksum mismatch: ${file.path}`,
    );
  }

  const actualZigVersion =
    options.zigVersion ??
    (
      await execFileAsync("zig", ["version"], { encoding: "utf8" })
    ).stdout.trim();
  requireValue(
    actualZigVersion === zigVersion,
    `bundle Zig ${zigVersion} does not match host Zig ${actualZigVersion}`,
  );

  const symbols = options.symbols;
  if (symbols !== undefined) {
    const discoveryMatches =
      symbols.match(/\b_?metask_agentcore_get_api\b/g) ?? [];
    requireValue(
      discoveryMatches.length === 1,
      "AgentCore bundle must expose exactly one pinned discovery symbol",
    );
    requireValue(
      !/\b_?metacodes_agentcore_get_api\b/.test(symbols),
      "AgentCore bundle exposes the obsolete revision 2 discovery symbol",
    );
  }

  return {
    root,
    manifest,
    payloadFiles: declaredFiles,
    target: zigTarget,
    deploymentTarget: zigTargetMatch[1] ?? null,
    libraryPath: path.join(root, policy.library),
    runtimeFiles,
  };
}
