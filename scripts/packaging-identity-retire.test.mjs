// Transition T2 (packaging/windows/identity-retire.nsh): the checks the
// retirement worker makes before it removes anything. Only the pure and
// file-system functions are loaded, against a temporary folder; the registry
// helpers are replaced by recorders, so nothing here reads or writes the
// registry, runs an installer or starts a process. Remove with T2.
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
  "Test-ForeignImage",
  "Read-InstallConfig",
  "Test-CommandUnderRoot",
  "Test-OwnedShortcut",
  "Remove-OwnedShortcut",
  "Copy-PlainTree",
  "Copy-PlainFile",
  "Remove-PlainTree",
  "Remove-EmptyDirectory",
  "Publish-Copy",
  "Clear-RetireLeftovers",
  "Test-SignerOrganization",
  "Remove-LegacyRegistration",
];
// Hosted runners give %TEMP% an 8.3 short name, which the worker refuses as
// a root on purpose; their own temporary folder is spelled in full.
const scratchBase = process.env.RUNNER_TEMP || tmpdir();
const publisher = "Hangzhou Yuan Renwu Technology Co., Ltd.";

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

const quoted = (value) => `'${value.replaceAll("'", "''")}'`;

// Loads the named functions from the worker without running its entry point.
function load(scratch) {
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
    $Publisher = ${quoted(publisher)}
    $uninstallRoot = 'HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall'
    $tempPrefix = '.identity-retire-'
    $imageFolders = @('app.next', 'app.prev', 'app')
    $script:logged = @()
    function Write-RetireLog($Message) { $script:logged += $Message }
    # Never the registry: recorders and tripwires.
    $script:registry = @()
    function Remove-RegistryTree($Path) { $script:registry += $Path }
    function Remove-Registration { throw 'Remove-Registration called' }
    function Test-RunningUnder { throw 'Test-RunningUnder called' }
    $scratch = ${quoted(scratch)}
    $links = New-Object -ComObject WScript.Shell
    function Write-Link($Path, $Target) {
      New-Item -ItemType Directory -Path (Split-Path $Path) -Force | Out-Null
      $link = $links.CreateShortcut($Path); $link.TargetPath = $Target; $link.Save()
    }
    function MustThrow([scriptblock]$Block, [string]$Label) {
      $threw = $false
      try { & $Block | Out-Null } catch { $threw = $true }
      if (-not $threw) { throw "Accepted: $Label" }
    }
    function Write-Config([string]$Folder, [string]$Json) {
      New-Item -ItemType Directory -Path $Folder -Force | Out-Null
      [IO.File]::WriteAllText((Join-Path $Folder 'native-install.json'), $Json)
    }
    function Read-Inventory($Folder) {
      (Get-ChildItem -LiteralPath $Folder -Recurse -Force | Sort-Object FullName | ForEach-Object {
        $_.FullName.Substring($Folder.Length) + ' ' + $(if ($_.PSIsContainer) { 'dir' } else { (Get-FileHash -LiteralPath $_.FullName).Hash })
      }) -join "\`n"
    }
  `;
}

// A scratch folder whose junctions are removed before the rest, so the
// cleanup never follows one.
function scratchFolder(t) {
  const scratch = mkdtempSync(path.join(scratchBase, "metawork-retire-"));
  t.after(() =>
    runPowerShell(`
      $ErrorActionPreference = 'Stop'
      $ProgressPreference = 'SilentlyContinue'
      Get-ChildItem -LiteralPath ${quoted(scratch)} -Recurse -Force -Attributes ReparsePoint |
        ForEach-Object { [IO.Directory]::Delete($_.FullName) }
      Remove-Item -LiteralPath ${quoted(scratch)} -Recurse -Force
    `),
  );
  return scratch;
}

const windowsOnly = { skip: process.platform !== "win32" };

test(
  "the retirement worker accepts only plain identities, roots, names, Classes keys and commands",
  windowsOnly,
  (t) => {
    const scratch = mkdtempSync(path.join(scratchBase, "metawork-retire-"));
    t.after(() => rmSync(scratch, { recursive: true, force: true }));
    const output = runPowerShell(`${load(scratch)}
    foreach ($id in @('com.metask.metawork', 'com.metask.metawork.dev')) {
      if (-not (Test-Identity $id)) { throw "Rejected $id" }
    }
    foreach ($id in @('', 'a..b', 'a\\b', '.hidden', 'a b', ('a' * 129))) {
      if (Test-Identity $id) { throw "Accepted identity [$id]" }
    }
    $root = 'C:\\MetaWork retire test\\Programs\\MetaWork'
    if ((Resolve-InstallRoot "$root\\") -cne $root) { throw 'Root not trimmed' }
    if ((Resolve-InstallRoot 'D:\\Apps\\MetaWork~beta') -cne 'D:\\Apps\\MetaWork~beta') { throw 'A tilde that is no short name was refused' }
    foreach ($bad in @('C:\\', 'C:', '\\\\server\\share\\MetaWork', 'relative\\MetaWork', 'C:\\a\\..\\b', 'C:\\a\\.\\b', 'C:\\a/b', 'C:\\a*',
        'C:\\PROGRA~1\\MetaWork', 'C:\\Users\\RUNNER~1\\MetaWork', 'C:\\a\\\\b', 'C:\\a.\\b', 'C:\\a \\b', 'C:\\a\\b.', $null, 7)) {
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
    $root = 'C:\\Old MetaWork'
    if (-not (Test-CommandUnderRoot '"C:\\Old MetaWork\\metawork.exe" "%1"' $root)) { throw 'Own command refused' }
    if (-not (Test-CommandUnderRoot '"c:\\old metawork\\metawork.exe" "%1"' $root)) { throw 'Command case mattered' }
    foreach ($command in @('"C:\\Old MetaWork2\\metawork.exe" "%1"', '"D:\\MetaWork\\metawork.exe" "%1"', 'C:\\Old MetaWork\\metawork.exe "%1"', '', $null)) {
      if (Test-CommandUnderRoot $command $root) { throw "Accepted command [$command]" }
    }
    Write-Output 'retire-validation-passed'
  `);
    assert.match(output, /retire-validation-passed/);
  },
);

test(
  "the retirement worker owns a folder only when its image is the retired identity's",
  windowsOnly,
  (t) => {
    const scratch = scratchFolder(t);
    const output = runPowerShell(`${load(scratch)}
    $legacy = '{"format":1,"bundle_id":"com.metask.metawork.dev","name":"metawork","registry_cleanup":[{"key":"Software\\\\Classes\\\\metawork","name":null,"if_value":null},{"key":"Software\\\\Classes\\\\AppUserModelId\\\\com.metask.metawork.dev","name":null,"if_value":null}]}'
    $root = Join-Path $scratch 'Root'
    New-Item -ItemType Directory -Path $root | Out-Null
    if ($null -ne (Read-InstallConfig $root)) { throw 'A folder without an image was owned' }
    New-Item -ItemType Directory -Path (Join-Path $root 'app') | Out-Null
    if ($null -ne (Read-InstallConfig $root)) { throw 'An image without a configuration was owned' }
    Write-Config (Join-Path $root 'app') $legacy
    $config = Read-InstallConfig $root
    if ($config.name -ne 'metawork' -or @($config.registry_cleanup).Count -ne 2) { throw 'Configuration not read' }
    foreach ($case in @(
        @('com.metask.metawork.dev"', 'com.metask.metawork"', 'the release identity image'),
        @('"format":1', '"format":2', 'an unknown configuration format'),
        @('"name":"metawork"', '"name":"..\\\\metawork"', 'a launcher name with a path'),
        @('"name":"metawork"', '"name":"metawork.exe"', 'a launcher name with its extension'),
        @('Software\\\\Classes\\\\metawork', 'Software\\\\Microsoft\\\\Windows', 'a cleanup entry outside Software\\Classes'))) {
      Write-Config (Join-Path $root 'app') $legacy.Replace($case[0], $case[1])
      if ($null -ne (Read-InstallConfig $root)) { throw "Owned $($case[2])" }
    }
    Write-Config (Join-Path $root 'app') '{not json'
    if ($null -ne (Read-InstallConfig $root)) { throw 'Owned an unreadable configuration' }
    Write-Config (Join-Path $root 'app') $legacy
    Write-Config (Join-Path $root 'app.prev') $legacy.Replace('com.metask.metawork.dev"', 'com.example.other"')
    if ($null -ne (Read-InstallConfig $root)) { throw 'Owned a folder with a previous image of another app' }
    if (-not (Test-ForeignImage $root)) { throw 'Missed a previous image of another app' }
    Write-Config (Join-Path $root 'app.prev') $legacy
    if (-not (Read-InstallConfig $root)) { throw 'A previous image of the same app was refused' }
    if (Test-ForeignImage $root) { throw 'Called our own previous image foreign' }
    Write-Output 'retire-ownership-passed'
  `);
    assert.match(output, /retire-ownership-passed/);
  },
);

test(
  "a registration whose folder is not ours loses only its registration",
  windowsOnly,
  (t) => {
    const scratch = scratchFolder(t);
    const output = runPowerShell(`${load(scratch)}
    # 0.3.x was registered in Root, then removed by hand; another NSIS app
    # lives there now, with its own uninstaller.
    $root = Join-Path $scratch 'Root'
    New-Item -ItemType Directory -Path (Join-Path $root 'app.next') | Out-Null
    Set-Content -LiteralPath (Join-Path $root 'uninstall.exe') -Value 'another uninstaller'
    Set-Content -LiteralPath (Join-Path $root 'metawork.exe') -Value 'not ours either'
    Set-Content -LiteralPath (Join-Path $root '.native-switch') -Value 'theirs'
    Set-Content -LiteralPath (Join-Path $root 'app.next\\keep.txt') -Value 'theirs'
    $before = Read-Inventory $root
    if ($null -ne (Read-InstallConfig $root)) { throw 'The folder was owned' }
    $start = Join-Path $scratch 'Programs\\MetaWork\\MetaWork.lnk'
    $desktop = Join-Path $scratch 'Desktop\\MetaWork.lnk'
    Write-Link $start "$root\\metawork.exe"
    Write-Link $desktop 'C:\\Release MetaWork\\metawork.exe'
    $entry = [pscustomobject]@{ InstallLocation = $root; NativeSdkShortcut = $start; NativeSdkDesktopShortcut = $desktop; NativeSdkStartMenuFolder = $null }
    Remove-LegacyRegistration $root $entry $null
    if ((Read-Inventory $root) -cne $before) { throw 'Touched the folder' }
    if (Test-Path -LiteralPath $start) { throw 'Kept the shortcut into the registered folder' }
    if (-not (Test-Path -LiteralPath $desktop)) { throw 'Removed a shortcut that starts something elsewhere' }
    if (($script:registry -join ';') -cne "$uninstallRoot\\$LegacyId;HKCU:\\Software\\Classes\\AppUserModelId\\$LegacyId") {
      throw "Removed other registry keys: $($script:registry -join ';')"
    }
    Write-Output 'retire-registration-passed'
  `);
    assert.match(output, /retire-registration-passed/);
  },
);

test(
  "the retirement worker judges a shortcut by its target, even on a redirected desktop",
  windowsOnly,
  (t) => {
    const scratch = scratchFolder(t);
    const output = runPowerShell(`${load(scratch)}
    # OneDrive's known folder move leaves desktop files behind reparse points;
    # a junction stands in for it.
    $real = Join-Path $scratch 'RealDesktop'
    New-Item -ItemType Directory -Path $real | Out-Null
    $desktop = Join-Path $scratch 'Desktop'
    New-Item -ItemType Junction -Path $desktop -Target $real | Out-Null
    $root = 'C:\\Old MetaWork'
    $ours = Join-Path $desktop 'MetaWork.lnk'
    $sibling = Join-Path $desktop 'Sibling.lnk'
    $other = Join-Path $desktop 'Other.lnk'
    Write-Link $ours "$root\\metawork.exe"
    Write-Link $sibling 'C:\\Old MetaWork2\\metawork.exe'
    Write-Link $other 'C:\\Windows\\System32\\notepad.exe'
    if ((Test-OwnedShortcut $ours $root) -ne $true) { throw 'Own shortcut not recognized behind a reparse point' }
    if ((Test-OwnedShortcut $sibling $root) -ne $false) { throw 'A sibling folder counted as the root' }
    if ((Test-OwnedShortcut $other $root) -ne $false) { throw 'Another shortcut counted as ours' }
    foreach ($link in @($null, 'relative.lnk', (Join-Path $desktop 'Missing.lnk'), (Join-Path $real 'note.txt'))) {
      if ((Test-OwnedShortcut $link $root) -ne $false) { throw "Accepted link [$link]" }
    }
    Remove-OwnedShortcut $ours $root
    Remove-OwnedShortcut $other $root
    if (Test-Path -LiteralPath (Join-Path $real 'MetaWork.lnk')) { throw 'Own shortcut not removed' }
    if (-not (Test-Path -LiteralPath (Join-Path $real 'Other.lnk'))) { throw 'Removed another shortcut' }
    if (-not (Test-Path -LiteralPath $desktop)) { throw 'Removed the redirected folder' }
    Write-Output 'retire-shortcuts-passed'
  `);
    assert.match(output, /retire-shortcuts-passed/);
  },
);

test(
  "the old uninstaller is trusted only when its certificate names the publisher",
  windowsOnly,
  (t) => {
    const scratch = mkdtempSync(path.join(scratchBase, "metawork-retire-"));
    t.after(() => rmSync(scratch, { recursive: true, force: true }));
    // In-memory certificates only: nothing is added to a store.
    const output = runPowerShell(`${load(scratch)}
    function New-Certificate([string]$Subject) {
      $rsa = [System.Security.Cryptography.RSA]::Create(2048)
      $request = New-Object System.Security.Cryptography.X509Certificates.CertificateRequest($Subject, $rsa,
        [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
      return $request.CreateSelfSigned([DateTimeOffset]::Now.AddDays(-1), [DateTimeOffset]::Now.AddDays(1))
    }
    $name = '"Hangzhou Yuan Renwu Technology Co., Ltd."'
    if (-not (Test-SignerOrganization (New-Certificate "CN=$name, O=$name, L=Hangzhou, C=CN"))) { throw 'Refused the publisher' }
    foreach ($subject in @("CN=$name", "CN=$name, O=Hangzhou Yuan Renwu Technology Co.", 'O="Hangzhou Yuan Renwu Technology Co., Ltd. Shenzhen"',
        'O="hangzhou yuan renwu technology co., ltd."', "O=$name, O=Other Ltd")) {
      if (Test-SignerOrganization (New-Certificate $subject)) { throw "Trusted [$subject]" }
    }
    $certificate = New-Certificate "O=$name"
    if (Test-SignerOrganization $null) { throw 'Trusted no certificate' }
    $bare = New-Object System.Security.Cryptography.X509Certificates.X509Certificate (,$certificate.RawData)
    if (Test-SignerOrganization $bare) { throw 'Trusted a bare X509Certificate' }
    Write-Output 'retire-signer-passed'
  `);
    assert.match(output, /retire-signer-passed/);
  },
);

test(
  "the retirement worker never follows a junction and clears what a stopped copy left",
  windowsOnly,
  (t) => {
    const scratch = scratchFolder(t);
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

    $application = Join-Path $scratch 'App'
    New-Item -ItemType Directory -Path (Join-Path $application '.identity-retire-0001\\EBWebView'), (Join-Path $application 'State') | Out-Null
    Set-Content -LiteralPath (Join-Path $application '.identity-retire-0001\\EBWebView\\Preferences') -Value 'partial'
    Set-Content -LiteralPath (Join-Path $application 'State\\.identity-retire-0002') -Value 'partial'
    Set-Content -LiteralPath (Join-Path $application 'State\\windows.zon') -Value 'keep'
    Set-Content -LiteralPath (Join-Path $application 'identity-retire.log') -Value 'keep'
    New-Item -ItemType Junction -Path (Join-Path $application '.identity-retire-0003') -Target $outside | Out-Null
    Clear-RetireLeftovers
    foreach ($left in @('.identity-retire-0001', 'State\\.identity-retire-0002')) {
      if (Test-Path -LiteralPath (Join-Path $application $left)) { throw "Left $left" }
    }
    foreach ($kept in @('State\\windows.zon', 'identity-retire.log', '.identity-retire-0003')) {
      if (-not (Test-Path -LiteralPath (Join-Path $application $kept))) { throw "Removed $kept" }
    }
    if ((Get-Content -LiteralPath (Join-Path $outside 'keep.txt')) -ne 'outside') { throw 'Followed a junction while clearing' }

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
