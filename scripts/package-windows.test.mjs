import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import {
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { readNativePackageManifest } from "./package-metadata.mjs";
import { updateTestManifestName } from "./update-config.mjs";

import {
  buildWindowsInstaller,
  defaultWindowsTimestampUrl,
  parseWindowsPackageArguments,
  readPortableExecutableMachine,
  readPortableExecutableSubsystem,
  resolveWindowsSignTool,
  stageWindowsTrayIcon,
  stageWindowsWindowIcon,
  verifyWindowsInstaller,
  verifyWindowsRuntimeStage,
  verifyWindowsUpdateKeys,
  windowsDistributionForArchitecture,
  windowsSignArguments,
  windowsSigningConfiguration,
  windowsSignToolCandidates,
  windowsVerifyArguments,
} from "./package-windows.mjs";

function guiExecutableBytes(size = 512, machine = 0x8664) {
  const bytes = Buffer.alloc(size);
  bytes.write("MZ", 0, "ascii");
  bytes.writeUInt32LE(0x80, 0x3c);
  bytes.write("PE\0\0", 0x80, "ascii");
  bytes.writeUInt16LE(machine, 0x80 + 4);
  const optionalHeaderOffset = 0x80 + 24;
  bytes.writeUInt16LE(0x20b, optionalHeaderOffset);
  bytes.writeUInt16LE(2, optionalHeaderOffset + 68);
  return bytes;
}

test("Windows distributions derive exact target and artifact identities", () => {
  const manifest = readNativePackageManifest(
    fileURLToPath(new URL("../", import.meta.url)),
  );
  const artifactStem = `${manifest.identity.executableName}-${manifest.metadata.version}`;
  const x64 = windowsDistributionForArchitecture("x64");
  const arm64 = windowsDistributionForArchitecture("arm64");
  assert.equal(x64.targetId, "x86_64-windows-msvc");
  assert.equal(x64.peMachine, 0x8664);
  assert.equal(
    x64.sdkInstallerName,
    `${artifactStem}-windows-x86_64-setup.exe`,
  );
  assert.equal(x64.installerArtifactName, `${artifactStem}-windows-x64.exe`);
  // The SDK's update archive is renamed to the download host's name for it.
  assert.equal(
    x64.sdkUpdateArchiveName,
    `${artifactStem}-windows-x86_64-update.zip`,
  );
  assert.equal(x64.updateArchiveName, `${artifactStem}-windows-x64.zip`);
  assert.equal(
    arm64.sdkUpdateArchiveName,
    `${artifactStem}-windows-aarch64-update.zip`,
  );
  assert.equal(arm64.updateArchiveName, `${artifactStem}-windows-arm64.zip`);
  assert.equal(arm64.targetId, "aarch64-windows-msvc");
  assert.equal(arm64.peMachine, 0xaa64);
  assert.equal(
    arm64.sdkInstallerName,
    `${artifactStem}-windows-aarch64-setup.exe`,
  );
  assert.equal(
    arm64.installerArtifactName,
    `${artifactStem}-windows-arm64.exe`,
  );
  assert.throws(
    () => windowsDistributionForArchitecture("x86"),
    /expected x64 or arm64/u,
  );
});

test("Native package declares the shared PNG and prebuilt Windows icon", () => {
  const manifest = readFileSync(new URL("../app.zon", import.meta.url), "utf8");
  const iconDeclaration = manifest.match(
    /\.icons = \.\{(?<icons>[\s\S]*?)\n\s*\},/u,
  );
  assert.ok(iconDeclaration?.groups);
  assert.match(iconDeclaration.groups.icons, /"assets\/icons\/app-icon\.png"/u);
  assert.match(iconDeclaration.groups.icons, /"assets\/icons\/app-icon\.ico"/u);
  assert.doesNotMatch(iconDeclaration.groups.icons, /app-icon\.svg/u);
  assert.doesNotMatch(iconDeclaration.groups.icons, /app-icon\.icns/u);

  const ico = readFileSync(
    new URL("../assets/icons/app-icon.ico", import.meta.url),
  );
  assert.deepEqual(ico.subarray(0, 4), Buffer.from([0, 0, 1, 0]));
});

test("Windows executable resources come from the Native SDK", () => {
  // The SDK embeds the first .ico that app.zon lists, with version
  // information built from app.zon. A resource script of ours would define
  // ICON 1 again and fail the link with duplicate resources.
  const build = readFileSync(new URL("../build.zig", import.meta.url), "utf8");
  assert.doesNotMatch(build, /addWin32ResourceFile|\.rc"/u);
  assert.ok(
    !existsSync(new URL("../packaging/windows/metawork.rc", import.meta.url)),
  );
  const manifest = readFileSync(new URL("../app.zon", import.meta.url), "utf8");
  const icons = manifest.match(/\.icons = \.\{(?<icons>[\s\S]*?)\n\s*\},/u)
    ?.groups?.icons;
  assert.ok(icons);
  assert.equal(
    [...icons.matchAll(/"([^"]+\.ico)"/gu)][0]?.[1],
    "assets/icons/app-icon.ico",
  );
});

test("the Native SDK writes the publisher, the one the retirement checks signatures against", () => {
  // app.zon's .publisher becomes the uninstall entry's Publisher and the
  // executables' CompanyName; MW_PUBLISHER stays for the identity retirement,
  // which checks an old uninstaller's signature against it. Both name the
  // code signing certificate's organization.
  const manifest = readFileSync(new URL("../app.zon", import.meta.url), "utf8");
  const publisher = manifest.match(/^\s*\.publisher = "([^"]+)",$/mu)?.[1];
  assert.equal(publisher, "Hangzhou Yuan Renwu Technology Co., Ltd.");
  const migration = readFileSync(
    new URL("../packaging/windows/migration.nsh", import.meta.url),
    "utf8",
  );
  assert.equal(
    migration.match(/^!define MW_PUBLISHER "([^"]+)"$/mu)?.[1],
    publisher,
  );
  assert.doesNotMatch(migration, /WriteRegStr[^\n]*"Publisher"/u);
});

test("installer hooks start Windows PowerShell without an inherited module path", () => {
  // An installer started from PowerShell 7 inherits 7's PSModulePath, whose
  // Utility module shadows Windows PowerShell's and loses Get-FileHash.
  const hooks = ["migration.nsh", "identity-retire.nsh"].map((name) => [
    name,
    readFileSync(
      new URL(`../packaging/windows/${name}`, import.meta.url),
      "utf8",
    ),
  ]);
  let launches = 0;
  for (const [name, source] of hooks)
    for (const line of source.split(/\r?\n/u)) {
      if (!/WindowsPowerShell\\v1\.0\\powershell\.exe/u.test(line)) continue;
      launches += 1;
      assert.match(
        line.trim(),
        /^!insertmacro MW_EXEC_WINDOWS_POWERSHELL '/u,
        `${name} starts Windows PowerShell without MW_EXEC_WINDOWS_POWERSHELL`,
      );
    }
  assert.equal(launches, 2, "the Inno migration and the identity retirement");
  const macro = hooks[0][1].match(
    /^!macro MW_EXEC_WINDOWS_POWERSHELL COMMAND\r?\n([\s\S]*?)^!macroend$/mu,
  )?.[1];
  assert.ok(macro, "migration.nsh defines MW_EXEC_WINDOWS_POWERSHELL");
  const steps = [
    /GetEnvironmentVariableW\(w "PSModulePath", p R8, i 32768\) i\.R9/u,
    /SetEnvironmentVariableW\(w "PSModulePath", p 0\)/u,
    /nsExec::Exec '\$\{COMMAND\}'/u,
    /\$\{If\} \$R9 != 0\s+System::Call 'kernel32::SetEnvironmentVariableW\(w "PSModulePath", p R8\)'/u,
    /System::Free \$R8/u,
  ].map((step) => macro.search(step));
  assert.ok(
    steps.every(
      (at, index) => at >= 0 && (index === 0 || at > steps[index - 1]),
    ),
    `the macro saves, clears, runs, restores and frees in that order: ${steps}`,
  );
  // The scripts reset the module path themselves before any command too.
  for (const script of ["migration.ps1", "identity-retire.ps1"]) {
    const source = readFileSync(
      new URL(`../packaging/windows/${script}`, import.meta.url),
      "utf8",
    );
    const reset = source.indexOf('$env:PSModulePath = "$PSHOME\\Modules"');
    assert.ok(reset > 0, `${script} resets PSModulePath`);
    assert.ok(
      reset < source.search(/^function /mu),
      `${script} resets PSModulePath before it defines anything`,
    );
  }
});

test("installer scripts pass a string comparison as the enum, never by name", () => {
  // Windows PowerShell 5.1, which runs these scripts, binds
  // IndexOf(string, 'OrdinalIgnoreCase') to IndexOf(string, int) and throws.
  // The Inno migration's running check did so whenever any WebView2 process
  // ran. The enum binds the intended overload in every method.
  const byName =
    /(['"])(?:Ordinal|OrdinalIgnoreCase|CurrentCulture|CurrentCultureIgnoreCase|InvariantCulture|InvariantCultureIgnoreCase)\1/u;
  const named = (source) =>
    source.split(/\r?\n/u).filter((line) => byName.test(line));
  for (const sample of [
    "$process.CommandLine.IndexOf($Profile, 'OrdinalIgnoreCase') -ge 0",
    '$path.StartsWith($prefix, "OrdinalIgnoreCase")',
    "$link.EndsWith('.lnk', 'InvariantCultureIgnoreCase')",
  ])
    assert.notDeepEqual(named(sample), [], sample);
  assert.deepEqual(
    named(
      "$process.CommandLine.IndexOf($Profile, [StringComparison]::OrdinalIgnoreCase) -ge 0",
    ),
    [],
  );
  const folder = new URL("../packaging/windows/", import.meta.url);
  const scripts = readdirSync(folder).filter((name) => name.endsWith(".ps1"));
  assert.deepEqual(scripts.sort(), ["identity-retire.ps1", "migration.ps1"]);
  for (const script of scripts)
    assert.deepEqual(
      named(readFileSync(new URL(script, folder), "utf8")),
      [],
      `${script} names a StringComparison as a string`,
    );
});

test("Windows packaging stages the canonical tray icon at its runtime path", () => {
  const root = mkdtempSync(path.join(tmpdir(), "metawork-windows-tray-icon-"));
  try {
    const source = new URL("../assets/icons/tray-icon.ico", import.meta.url);
    const target = path.join(root, "assets", "icons", "tray-icon.ico");
    assert.equal(stageWindowsTrayIcon(root), target);
    assert.deepEqual(readFileSync(target), readFileSync(source));
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("Windows packaging stages the canonical window icon at its runtime path", () => {
  const root = mkdtempSync(
    path.join(tmpdir(), "metawork-windows-window-icon-"),
  );
  try {
    const source = new URL("../assets/icons/app-icon.ico", import.meta.url);
    const target = path.join(root, "assets", "icons", "app-icon.ico");
    assert.equal(stageWindowsWindowIcon(root), target);
    assert.deepEqual(readFileSync(target), readFileSync(source));
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("Windows installer uses app.zon directly and skips signing only in unsigned mode", (t) => {
  const root = mkdtempSync(path.join(tmpdir(), "metawork-windows-installer-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const manifest = path.join(root, "app.zon");
  copyFileSync(new URL("../app.zon", import.meta.url), manifest);
  assert.ok(
    readFileSync(manifest, "utf8").includes(
      '.sign_command = "node scripts/sign-windows-file.mjs %1"',
    ),
  );
  // Deny writes throughout SDK invocation setup so even a manifest that would
  // be deleted before the SDK runs fails the test at its destination path.
  execFileSync(
    process.execPath,
    [
      "--permission",
      "--allow-fs-read=*",
      fileURLToPath(
        new URL("./test-support/windows-installer.mjs", import.meta.url),
      ),
    ],
    { cwd: root },
  );
});

test("signed packaging is explicit and fail closed", () => {
  assert.deepEqual(parseWindowsPackageArguments([]), {
    architecture: "x64",
    signing: "none",
    updateTestKey: null,
  });
  assert.deepEqual(parseWindowsPackageArguments(["arm64"]), {
    architecture: "arm64",
    signing: "none",
    updateTestKey: null,
  });
  assert.deepEqual(parseWindowsPackageArguments(["--signing", "required"]), {
    architecture: "x64",
    signing: "required",
    updateTestKey: null,
  });
  assert.deepEqual(
    parseWindowsPackageArguments(["arm64", "--signing=required"]),
    { architecture: "arm64", signing: "required", updateTestKey: null },
  );
  assert.throws(
    () => parseWindowsPackageArguments(["--signing", "auto"]),
    /none or required/u,
  );
  assert.throws(
    () => parseWindowsPackageArguments(["--certificate", "subject"]),
    /unknown/u,
  );
  assert.throws(
    () =>
      parseWindowsPackageArguments(["--signing=none", "--signing=required"]),
    /only be specified once/u,
  );
  assert.throws(
    () => parseWindowsPackageArguments(["x64", "arm64"]),
    /architecture may only be specified once/u,
  );
});

test("Windows SDK SignTool discovery prefers an explicit path then the newest x64 kit", () => {
  const explicit = path.resolve("C:/Tools/Windows SDK/signtool.exe");
  const environment = {
    "ProgramFiles(x86)": path.resolve("C:/Program Files (x86)"),
    METAWORK_WINDOWS_SIGNTOOL: explicit,
  };
  const candidates = windowsSignToolCandidates(environment, () => [
    { name: "10.0.22621.0", isDirectory: () => true },
    { name: "10.0.26100.0", isDirectory: () => true },
    { name: "not-a-version", isDirectory: () => true },
  ]);
  assert.equal(candidates[0], explicit);
  assert.match(candidates[1], /10\.0\.26100\.0[\\/]x64[\\/]signtool\.exe$/u);
  assert.equal(
    resolveWindowsSignTool(
      environment,
      (candidate) => candidate === candidates[1],
      candidates,
    ),
    candidates[1],
  );
  assert.throws(
    () =>
      windowsSignToolCandidates({ METAWORK_WINDOWS_SIGNTOOL: "relative.exe" }),
    /absolute path/u,
  );
});

test("modern SignTool arguments pin identity, SHA-256, RFC 3161, and verification policy", () => {
  const signTool = path.resolve("C:/Windows Kits/10/x64/signtool.exe");
  const certificateSha1 = "0123456789abcdef0123456789abcdef01234567";
  const configuration = windowsSigningConfiguration(
    { signing: "required" },
    {
      METAWORK_WINDOWS_SIGNING_CERTIFICATE_SHA1: certificateSha1,
    },
    signTool,
  );
  assert.deepEqual(configuration, {
    certificateSha1: certificateSha1.toUpperCase(),
    signTool,
    timestampUrl: `${defaultWindowsTimestampUrl}/`,
  });
  assert.deepEqual(windowsSignArguments(configuration, "MetaWork.exe"), [
    "sign",
    "/sha1",
    certificateSha1.toUpperCase(),
    "/fd",
    "SHA256",
    "/tr",
    `${defaultWindowsTimestampUrl}/`,
    "/td",
    "SHA256",
    "/d",
    "MetaWork",
    "/v",
    "MetaWork.exe",
  ]);
  assert.deepEqual(windowsVerifyArguments("MetaWork.exe"), [
    "verify",
    "/pa",
    "/all",
    "/v",
    "MetaWork.exe",
  ]);
  assert.throws(
    () =>
      windowsSigningConfiguration(
        { signing: "required" },
        { METAWORK_WINDOWS_SIGNING_CERTIFICATE_SHA1: "not-a-thumbprint" },
        signTool,
      ),
    /40-digit/u,
  );
  assert.equal(windowsSigningConfiguration({ signing: "none" }, {}), null);
});

test("Windows runtime gate requires the Native release package and GUI executable", () => {
  const root = mkdtempSync(path.join(tmpdir(), "metawork-windows-package-"));
  try {
    for (const directory of [
      path.join(root, "bin"),
      path.join(root, "resources", "frontend", "dist"),
    ]) {
      mkdirSync(directory, { recursive: true });
    }
    writeFileSync(path.join(root, "bin", "metawork.exe"), guiExecutableBytes());
    writeFileSync(
      path.join(root, "bin", "WebView2Loader.dll"),
      guiExecutableBytes(512, 0x8664),
    );
    writeFileSync(path.join(root, "app-icon.ico"), "icon");
    stageWindowsTrayIcon(root);
    stageWindowsWindowIcon(root);
    const officeSkill = path.join(
      root,
      "resources",
      "skills",
      "office",
      "SKILL.md",
    );
    mkdirSync(path.dirname(officeSkill), { recursive: true });
    copyFileSync(
      new URL("../src/product/skill/builtin/office/SKILL.md", import.meta.url),
      officeSkill,
    );
    writeFileSync(
      path.join(root, "resources", "frontend", "dist", "index.html"),
      "<main></main>",
    );
    writeFileSync(
      path.join(root, "resources", "frontend", "dist", "asset-manifest.zon"),
      ".{}",
    );
    writeFileSync(
      path.join(root, "package-manifest.zon"),
      `.{
  .target = "windows",
  .version = "0.1.1",
  .app_id = "com.metask.metawork.dev",
  .executable = "metawork.exe",
  .optimize = "ReleaseSafe",
  .subsystem = "gui",
}`,
    );
    const distribution = windowsDistributionForArchitecture("x64");
    const manifest = {
      identity: {
        bundleId: "com.metask.metawork.dev",
        executableName: "metawork",
      },
      metadata: { displayName: "MetaWork", version: "0.1.1" },
    };
    verifyWindowsRuntimeStage(root, distribution, manifest);
    assert.equal(
      readPortableExecutableSubsystem(path.join(root, "bin", "metawork.exe")),
      2,
    );
    assert.equal(
      readPortableExecutableMachine(path.join(root, "bin", "metawork.exe")),
      0x8664,
    );
    const trayIconPath = path.join(root, "assets", "icons", "tray-icon.ico");
    writeFileSync(trayIconPath, "not the canonical tray icon");
    assert.throws(
      () => verifyWindowsRuntimeStage(root, distribution, manifest),
      /tray icon is not the exact canonical ICO/u,
    );
    stageWindowsTrayIcon(root);
    const windowIconPath = path.join(root, "assets", "icons", "app-icon.ico");
    writeFileSync(windowIconPath, "not the canonical window icon");
    assert.throws(
      () => verifyWindowsRuntimeStage(root, distribution, manifest),
      /window icon is not the exact canonical ICO/u,
    );
    rmSync(windowIconPath);
    assert.throws(
      () => verifyWindowsRuntimeStage(root, distribution, manifest),
      /missing .*assets.*app-icon\.ico/u,
    );
    stageWindowsWindowIcon(root);
    const shippedSkill = readFileSync(officeSkill);
    writeFileSync(officeSkill, "changed");
    assert.throws(
      () => verifyWindowsRuntimeStage(root, distribution, manifest),
      /built-in Skill differs from source: office\/SKILL\.md/u,
    );
    writeFileSync(officeSkill, shippedSkill);
    writeFileSync(path.join(path.dirname(officeSkill), "extra.md"), "extra");
    assert.throws(
      () => verifyWindowsRuntimeStage(root, distribution, manifest),
      /Unexpected built-in Skill resources/u,
    );
    rmSync(path.join(path.dirname(officeSkill), "extra.md"));
    verifyWindowsRuntimeStage(root, distribution, manifest);
    writeFileSync(
      path.join(root, "bin", "WebView2Loader.dll"),
      guiExecutableBytes(512, 0xaa64),
    );
    assert.throws(
      () => verifyWindowsRuntimeStage(root, distribution, manifest),
      /WebView2 loader PE machine/u,
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("standalone installer gate requires a nontrivial PE artifact", () => {
  const root = mkdtempSync(path.join(tmpdir(), "metawork-windows-installer-"));
  try {
    const installerPath = path.join(root, "metawork-installer.exe");
    writeFileSync(installerPath, guiExecutableBytes(100_001));
    assert.match(verifyWindowsInstaller(installerPath), /^[0-9a-f]{64}$/u);
    writeFileSync(installerPath, "not an installer");
    assert.throws(
      () => verifyWindowsInstaller(installerPath),
      /standalone EXE/u,
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("an acceptance package names its files *-updatetest, packages from the derived manifest and checks its keys", async (t) => {
  const key = Buffer.alloc(32, 9).toString("base64");
  assert.equal(
    parseWindowsPackageArguments(["--update-test-key", key]).updateTestKey,
    key,
  );
  // Signing stays allowed: the names keep the files out of any release.
  assert.deepEqual(
    parseWindowsPackageArguments([
      "arm64",
      `--update-test-key=${key}`,
      "--signing=required",
    ]),
    { architecture: "arm64", signing: "required", updateTestKey: key },
  );
  assert.throws(
    () =>
      parseWindowsPackageArguments([
        "--update-test-key",
        key,
        "--update-test-key",
        key,
      ]),
    /only be specified once/u,
  );

  const root = fileURLToPath(new URL("../", import.meta.url));
  const manifest = readNativePackageManifest(root);
  const release = windowsDistributionForArchitecture("x64", root, manifest);
  const acceptance = windowsDistributionForArchitecture("x64", root, manifest, {
    updateTest: true,
  });
  const stem = `${manifest.identity.executableName}-${manifest.metadata.version}-windows-x64`;
  assert.equal(release.installerArtifactName, `${stem}.exe`);
  assert.equal(release.updateArchiveName, `${stem}.zip`);
  assert.equal(acceptance.installerArtifactName, `${stem}-updatetest.exe`);
  assert.equal(acceptance.updateArchiveName, `${stem}-updatetest.zip`);
  assert.equal(
    path.basename(acceptance.updateArchivePath),
    `${stem}-updatetest.zip`,
  );
  // The SDK's own output names do not change.
  assert.equal(acceptance.sdkInstallerName, release.sdkInstallerName);

  const calls = [];
  const capture = (command, args) => calls.push(args);
  await buildWindowsInstaller(
    root,
    {
      signing: "none",
      runtimeStagePath: "stage",
      releaseExecutablePath: "exe",
    },
    capture,
  );
  await buildWindowsInstaller(
    root,
    {
      signing: "none",
      runtimeStagePath: "stage",
      releaseExecutablePath: "exe",
      manifestPath: path.join(root, updateTestManifestName),
    },
    capture,
  );
  const manifestArgument = (args) => args[args.indexOf("--manifest") + 1];
  assert.equal(manifestArgument(calls[0]), path.join(root, "app.zon"));
  // Beside app.zon, so the SDK resolves its paths the same way.
  assert.equal(
    path.dirname(manifestArgument(calls[1])),
    path.dirname(path.join(root, "app.zon")),
  );

  const stage = mkdtempSync(path.join(tmpdir(), "metawork-update-keys-"));
  t.after(() => rmSync(stage, { recursive: true, force: true }));
  writeFileSync(
    path.join(stage, "native-install.json"),
    JSON.stringify({ update_public_keys: `${key},other` }),
  );
  verifyWindowsUpdateKeys(stage, [key, "other"]);
  for (const keys of [[key], ["other", key], []])
    assert.throws(
      () => verifyWindowsUpdateKeys(stage, keys),
      /does not trust exactly this package's update keys/u,
    );
});
