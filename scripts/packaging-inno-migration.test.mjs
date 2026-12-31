// The Inno migration (packaging/windows/migration.ps1, registered as Inno
// 安装迁移 in docs/transition-compatibility.md): its check for a running
// legacy installation, against the processes this machine really runs. The
// script's prologue and functions are loaded without its entry point; the
// processes it meets are stand-ins this test starts, hidden: copies of
// cmd.exe under the names it looks for, waiting on their standard input.
// Nothing here runs an installer, writes the registry or touches an
// installation. Remove with the Inno migration.
import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import {
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  realpathSync,
  rmSync,
} from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

const script = fileURLToPath(
  new URL("../packaging/windows/migration.ps1", import.meta.url),
);
const windowsOnly = { skip: process.platform !== "win32" };
const quoted = (value) => `'${value.replaceAll("'", "''")}'`;

function runPowerShell(source) {
  // As the installer starts it: without an inherited module path.
  const env = Object.fromEntries(
    Object.entries(process.env).filter(
      ([name]) => name.toLowerCase() !== "psmodulepath",
    ),
  );
  return execFileSync(
    path.join(
      process.env.SystemRoot,
      "System32",
      "WindowsPowerShell",
      "v1.0",
      "powershell.exe",
    ),
    [
      "-NoProfile",
      "-NonInteractive",
      "-EncodedCommand",
      Buffer.from(source, "utf16le").toString("base64"),
    ],
    // A backstop against a child that never exits.
    { encoding: "utf8", env, timeout: 60_000, windowsHide: true },
  );
}

// The prologue (every top-level statement but the entry point) and the
// functions, with the parameters the installer passes.
function load() {
  return `
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    $Target = 'C:\\MetaWork migration test\\Programs\\MetaWork'
    $AppId = 'com.example.migration-test'
    $InnoAppId = 'com.example.inno-era'
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile(${quoted(script)}, [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw ($errors | Out-String) }
    $statements = $ast.EndBlock.Statements
    $prologue = @($statements | Where-Object {
      $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] -and
      $_.Extent.Text -notmatch '^if \\(\\$MyInvocation\\.InvocationName'
    } | ForEach-Object { $_.Extent.Text }) -join "\`n"
    . ([scriptblock]::Create($prologue))
    foreach ($definition in @($statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] })) {
      . ([scriptblock]::Create($definition.Extent.Text))
    }
    # Waits until the process list shows a stand-in by its marker, so a
    # check below never passes for want of the process it is about.
    function Wait-StandIn([string]$Marker) {
      $deadline = (Get-Date).AddSeconds(20)
      while (-not @(Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($Marker) }).Count) {
        if ((Get-Date) -gt $deadline) { throw "The stand-in $Marker never showed" }
        Start-Sleep -Milliseconds 100
      }
    }
  `;
}

// A scratch folder (long names: the running check compares process paths,
// which Windows reports in full, with the registered root) and a way to start
// stand-ins in it. The stand-ins stop, and are waited for, before the folder
// goes: their images are in it.
function scratchWithStandIns(t) {
  const scratch = realpathSync.native(
    mkdtempSync(path.join(process.env.RUNNER_TEMP || tmpdir(), "mw-inno-")),
  );
  const children = [];
  t.after(async () => {
    await Promise.all(
      children.map(
        (child) =>
          new Promise((resolve) => {
            if (child.exitCode !== null || child.signalCode !== null)
              return resolve();
            child.once("exit", resolve);
            child.kill();
          }),
      ),
    );
    rmSync(scratch, { recursive: true, force: true });
  });
  // A long-running process at <folder>\<name>: cmd.exe under that name,
  // with its message resources beside it, waiting on standard input, so its
  // image path and command line are what the test chooses.
  const start = (folder, name, argument) => {
    mkdirSync(folder, { recursive: true });
    const system = path.join(process.env.SystemRoot, "System32");
    const image = path.join(folder, name);
    copyFileSync(path.join(system, "cmd.exe"), image);
    for (const culture of readdirSync(system, { withFileTypes: true })) {
      const resources = path.join(system, culture.name, "cmd.exe.mui");
      if (!culture.isDirectory() || !existsSync(resources)) continue;
      mkdirSync(path.join(folder, culture.name), { recursive: true });
      copyFileSync(resources, path.join(folder, culture.name, `${name}.mui`));
    }
    children.push(
      spawn(image, [`/d /q /k rem ${argument}`], {
        stdio: ["pipe", "ignore", "ignore"],
        windowsHide: true,
        windowsVerbatimArguments: true,
      }),
    );
  };
  return { scratch, start };
}

test(
  "the Inno migration tells the old installation's WebView2 from any other",
  windowsOnly,
  (t) => {
    const { scratch, start } = scratchWithStandIns(t);
    const root = path.join(scratch, "MetaWork");
    const profile = path.join(root, "bin", "metawork.exe.WebView2");
    mkdirSync(path.dirname(profile), { recursive: true });
    const running = (marker) =>
      runPowerShell(`${load()}
      Wait-StandIn ${quoted(marker)}
      Write-Output "running=$(Test-LegacyRunning ${quoted(root)} ${quoted(profile)})"
    `).match(/running=(True|False)/u)?.[1];

    // Another app's WebView2 is no reason to stop, and no reason to fail:
    // Windows PowerShell threw here as soon as any WebView2 process ran.
    const other = `--user-data-dir="${path.join(scratch, "Other app", "EBWebView")}"`;
    start(path.join(scratch, "Other app"), "msedgewebview2.exe", other);
    assert.equal(running(other), "False");

    // The old installation's own WebView2 holds its profile, however the
    // command line spells the path.
    const own = `--user-data-dir="${profile.toUpperCase()}"`;
    start(path.join(scratch, "Runtime"), "msedgewebview2.exe", own);
    assert.equal(running(own), "True");
  },
);

test(
  "the Inno migration finds a process started from the old installation",
  windowsOnly,
  (t) => {
    const { scratch, start } = scratchWithStandIns(t);
    const root = path.join(scratch, "MetaWork");
    const marker = "metawork-inno-migration-host";
    start(path.join(root, "bin"), "metawork.exe", marker);
    const output = runPowerShell(`${load()}
      Wait-StandIn ${quoted(marker)}
      if (-not (Test-LegacyRunning ${quoted(root.toLowerCase())} 'C:\\MetaWork migration test\\none')) { throw 'Missed the old Host' }
      if (Test-LegacyRunning ${quoted(path.join(scratch, "Meta"))} 'C:\\MetaWork migration test\\none') { throw 'Took a sibling folder for the old installation' }
      Write-Output 'inno-running-passed'
    `);
    assert.match(output, /inno-running-passed/u);
  },
);
