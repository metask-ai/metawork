// Transition T2 (packaging/windows/identity-retire.nsh): the checks the
// retirement worker makes before it removes anything. Only the pure and
// file-system functions are loaded, against a temporary folder; nothing here
// reads or writes the registry, runs an installer or starts a process.
// Remove with T2.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

const worker = fileURLToPath(
  new URL("../packaging/windows/identity-retire.ps1", import.meta.url),
);
const functions = [
  "Test-Identity",
  "Assert-PlainPath",
  "Resolve-InstallRoot",
  "Test-PlainName",
  "Test-ClassesKey",
  "Read-ImageConfig",
  "Read-InstallConfig",
  "Copy-PlainTree",
  "Copy-PlainFile",
  "Remove-PlainTree",
  "Publish-Copy",
];

function runPowerShell(script) {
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
      Buffer.from(script, "utf16le").toString("base64"),
    ],
    // A backstop against a child that never exits, not a bound on how fast
    // Windows PowerShell starts.
    { encoding: "utf8", timeout: 60_000, windowsHide: true },
  );
}

// Loads the named functions from the worker without running its entry point.
function load(scratch) {
  const quoted = (value) => `'${value.replaceAll("'", "''")}'`;
  return `
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile(${quoted(worker)}, [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw ($errors | Out-String) }
    foreach ($name in @(${functions.map(quoted).join(", ")})) {
      $definition = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true)
      if (-not $definition) { throw "Missing $name" }
      Invoke-Expression $definition.Extent.Text
    }
    $reparsePoint = 0x400
    $LegacyId = 'com.metask.metawork.dev'
    $script:logged = @()
    function Write-RetireLog($Message) { $script:logged += $Message }
    $scratch = ${quoted(scratch)}
    function MustThrow([scriptblock]$Block, [string]$Label) {
      $threw = $false
      try { & $Block | Out-Null } catch { $threw = $true }
      if (-not $threw) { throw "Accepted: $Label" }
    }
    function Write-Config([string]$Folder, [string]$Json) {
      New-Item -ItemType Directory -Path $Folder -Force | Out-Null
      [IO.File]::WriteAllText((Join-Path $Folder 'native-install.json'), $Json)
    }
  `;
}

const windowsOnly = { skip: process.platform !== "win32" };

test(
  "the retirement worker accepts only plain identities, roots, names and Classes keys",
  windowsOnly,
  (t) => {
    const scratch = mkdtempSync(path.join(tmpdir(), "metawork-retire-"));
    t.after(() => rmSync(scratch, { recursive: true, force: true }));
    const output = runPowerShell(`${load(scratch)}
    foreach ($id in @('com.metask.metawork', 'com.metask.metawork.dev')) {
      if (-not (Test-Identity $id)) { throw "Rejected $id" }
    }
    foreach ($id in @('', 'a..b', 'a\\b', '.hidden', 'a b', ('a' * 129))) {
      if (Test-Identity $id) { throw "Accepted identity [$id]" }
    }
    $root = Join-Path $scratch 'Programs\\MetaWork'
    if ((Resolve-InstallRoot "$root\\") -ne $root) { throw 'Root not trimmed' }
    foreach ($bad in @('C:\\', 'C:', '\\\\server\\share\\MetaWork', 'relative\\MetaWork', 'C:\\a\\..\\b', 'C:\\a\\.\\b', 'C:\\a/b', 'C:\\a*', $null, 7)) {
      MustThrow { Resolve-InstallRoot $bad } "root [$bad]"
    }
    foreach ($name in @('metawork', 'MetaWork.lnk', 'MetaWork')) {
      if (-not (Test-PlainName $name)) { throw "Rejected name $name" }
    }
    foreach ($name in @('', '.', '..', 'a\\b', 'a/b', 'C:x', 'a*', $null, 3)) {
      if (Test-PlainName $name) { throw "Accepted name [$name]" }
    }
    foreach ($key in @('Software\\Classes\\metawork', 'Software\\Classes\\AppUserModelId\\com.metask.metawork.dev', 'Software\\Classes\\.md')) {
      if (-not (Test-ClassesKey $key)) { throw "Rejected key $key" }
    }
    foreach ($key in @('Software\\Microsoft\\Windows\\CurrentVersion\\Run', 'Software\\Classes', 'Software\\Classes\\', 'Software\\Classes\\..\\Microsoft', 'Software\\Classes\\a\\\\b', 'Software\\Classes\\a\\', 'Software\\Classes\\a/b', 'software\\classes\\x\\..', $null)) {
      if (Test-ClassesKey $key) { throw "Accepted key [$key]" }
    }
    Write-Output 'retire-validation-passed'
  `);
    assert.match(output, /retire-validation-passed/);
  },
);

test(
  "the retirement worker touches a folder only when its image is the retired identity's",
  windowsOnly,
  (t) => {
    const scratch = mkdtempSync(path.join(tmpdir(), "metawork-retire-"));
    t.after(() => rmSync(scratch, { recursive: true, force: true }));
    const output = runPowerShell(`${load(scratch)}
    $legacy = '{"format":1,"bundle_id":"com.metask.metawork.dev","name":"metawork","registry_cleanup":[{"key":"Software\\\\Classes\\\\metawork","name":null,"if_value":null},{"key":"Software\\\\Classes\\\\AppUserModelId\\\\com.metask.metawork.dev","name":null,"if_value":null}]}'
    $root = Join-Path $scratch 'Root'
    New-Item -ItemType Directory -Path $root | Out-Null
    if ($null -ne (Read-InstallConfig $root)) { throw 'A folder without an image has no configuration' }
    New-Item -ItemType Directory -Path (Join-Path $root 'app') | Out-Null
    MustThrow { Read-InstallConfig $root } 'an image without a configuration'
    if ($null -ne (Read-InstallConfig $root -Trusted)) { throw 'A resumed root accepts a half-removed image' }
    Write-Config (Join-Path $root 'app') $legacy
    $config = Read-InstallConfig $root
    if ($config.name -ne 'metawork' -or @($config.registry_cleanup).Count -ne 2) { throw 'Configuration not read' }
    Write-Config (Join-Path $root 'app') $legacy.Replace('com.metask.metawork.dev"', 'com.metask.metawork"')
    MustThrow { Read-InstallConfig $root } 'the release identity image'
    MustThrow { Read-InstallConfig $root -Trusted } 'another identity while resuming'
    Write-Config (Join-Path $root 'app') $legacy.Replace('"format":1', '"format":2')
    MustThrow { Read-InstallConfig $root } 'an unknown configuration format'
    Write-Config (Join-Path $root 'app') $legacy.Replace('"name":"metawork"', '"name":"..\\\\metawork"')
    MustThrow { Read-InstallConfig $root } 'a launcher name with a path'
    Write-Config (Join-Path $root 'app') $legacy.Replace('Software\\\\Classes\\\\metawork', 'Software\\\\Microsoft\\\\Windows')
    MustThrow { Read-InstallConfig $root } 'a cleanup entry outside Software\\Classes'
    Write-Config (Join-Path $root 'app') '{not json'
    MustThrow { Read-InstallConfig $root } 'an unreadable configuration'
    Write-Config (Join-Path $root 'app') $legacy
    Write-Config (Join-Path $root 'app.prev') $legacy.Replace('com.metask.metawork.dev"', 'com.example.other"')
    MustThrow { Read-InstallConfig $root } 'a previous image of another app'
    Write-Config (Join-Path $root 'app.prev') $legacy
    if (-not (Read-InstallConfig $root)) { throw 'A previous image of the same app was refused' }
    Write-Output 'retire-ownership-passed'
  `);
    assert.match(output, /retire-ownership-passed/);
  },
);

test(
  "the retirement worker never follows a junction when it copies or removes",
  windowsOnly,
  (t) => {
    const scratch = mkdtempSync(path.join(tmpdir(), "metawork-retire-"));
    t.after(() =>
      runPowerShell(`
      $ErrorActionPreference = 'Stop'
      $ProgressPreference = 'SilentlyContinue'
      Get-ChildItem -LiteralPath '${scratch.replaceAll("'", "''")}' -Recurse -Force -Attributes ReparsePoint |
        ForEach-Object { [IO.Directory]::Delete($_.FullName) }
      Remove-Item -LiteralPath '${scratch.replaceAll("'", "''")}' -Recurse -Force
    `),
    );
    const output = runPowerShell(`${load(scratch)}
    $outside = Join-Path $scratch 'Outside'
    New-Item -ItemType Directory -Path $outside | Out-Null
    Set-Content -LiteralPath (Join-Path $outside 'keep.txt') -Value 'outside'
    $profile = Join-Path $scratch 'Old\\WebView2'
    New-Item -ItemType Directory -Path (Join-Path $profile 'EBWebView\\Default') | Out-Null
    Set-Content -LiteralPath (Join-Path $profile 'EBWebView\\Default\\Preferences') -Value 'old-ui'
    $target = Join-Path $scratch 'New\\WebView2'
    Publish-Copy $profile $target
    if ((Get-Content -LiteralPath (Join-Path $target 'EBWebView\\Default\\Preferences')) -ne 'old-ui') { throw 'Profile not copied' }
    if ((Get-Content -LiteralPath (Join-Path $profile 'EBWebView\\Default\\Preferences')) -ne 'old-ui') { throw 'Original changed' }
    Set-Content -LiteralPath (Join-Path $profile 'EBWebView\\Default\\Preferences') -Value 'newer-old-ui'
    Publish-Copy $profile $target
    if ((Get-Content -LiteralPath (Join-Path $target 'EBWebView\\Default\\Preferences')) -ne 'old-ui') { throw 'An existing profile was replaced' }
    $state = Join-Path $scratch 'Old\\State\\windows.zon'
    New-Item -ItemType Directory -Path (Split-Path $state) | Out-Null
    Set-Content -LiteralPath $state -Value '.{}'
    Publish-Copy $state (Join-Path $scratch 'New\\State\\windows.zon')
    if ((Get-Content -LiteralPath (Join-Path $scratch 'New\\State\\windows.zon')) -ne '.{}') { throw 'Window state not copied' }

    $linked = Join-Path $scratch 'Linked\\WebView2'
    New-Item -ItemType Directory -Path $linked | Out-Null
    New-Item -ItemType Junction -Path (Join-Path $linked 'escape') -Target $outside | Out-Null
    $linkedTarget = Join-Path $scratch 'LinkedNew\\WebView2'
    Publish-Copy $linked $linkedTarget
    if (Test-Path -LiteralPath $linkedTarget) { throw 'A profile with a junction was published' }
    if (Get-ChildItem -LiteralPath (Split-Path $linkedTarget) -Force) { throw 'A partial copy was left behind' }
    if (-not ($script:logged -match 'Not copied')) { throw 'The skipped copy was not logged' }

    $image = Join-Path $scratch 'Install\\app'
    New-Item -ItemType Directory -Path (Join-Path $image 'bin') | Out-Null
    Set-Content -LiteralPath (Join-Path $image 'bin\\metawork.exe') -Value 'host'
    New-Item -ItemType Junction -Path (Join-Path $image 'bin\\escape') -Target $outside | Out-Null
    MustThrow { Remove-PlainTree $image } 'removing through a junction'
    if ((Get-Content -LiteralPath (Join-Path $outside 'keep.txt')) -ne 'outside') { throw 'Followed a junction' }
    [IO.Directory]::Delete((Join-Path $image 'bin\\escape'))
    Remove-PlainTree $image
    if (Test-Path -LiteralPath $image) { throw 'Image not removed' }
    MustThrow { Assert-PlainPath (Join-Path $linked 'escape\\keep.txt') } 'a path below a junction'
    Write-Output 'retire-files-passed'
  `);
    assert.match(output, /retire-files-passed/);
  },
);
