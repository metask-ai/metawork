# Use only on the clean, disposable VM. These scenarios install and uninstall real packages.
#
# Transition T2 (packaging/windows/identity-retire.nsh): upgrading an NSIS
# installation of the retired identity, com.metask.metawork.dev, with a
# release-identity installer. Remove with T2.
#
# The packaging step built one installer from app.zon; this script builds the
# other identity's from the same staged image, by naming it in app.zon for
# the Native SDK and the hooks alike, and restores app.zon at once. Both are
# unsigned, so the old installation's own uninstaller is refused and the
# hooks remove it themselves; one scenario injects a trusted signature into a
# fixture copy to cover the path that runs the old uninstaller. Production
# accepts no failure-injection switches.
#
# The released 0.3.7 and 0.3.8 packages, downloaded and pinned like
# windows-migration.ps1 pins 0.3.4, then cover what users have: a signed
# installation whose signed uninstaller the hooks run in place. The last
# scenario runs a used 0.3.8, retires it and launches the release build once,
# the first run of its startup migration against a real data root and the
# real Credential Manager, with Account's and the feedback service's hosts
# pointed nowhere and automatic reports off, so nothing reaches production.
# Interactive installs (the welcome page's
# retirement and GUIINIT's folder) need a desktop and stay on the hardware
# checklist.
$ErrorActionPreference = 'Stop'
if ($env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or $env:RUNNER_OS -ne 'Windows') { throw 'Requires a hosted Windows runner' }
if (-not $env:METAWORK_MAKENSIS) { throw 'Requires the pinned NSIS compiler (scripts/ci/install-nsis.ps1)' }
# Every MetaWork this script starts, and what its launcher starts, inherits
# this: the SDK updater checks a loopback port nothing listens on, never the
# production feed (docs/release.md, the production feed isolation section).
$env:NATIVE_SDK_UPDATES_FEED_URL = 'http://127.0.0.1:9/{channel}/{target}/native-update.json'
function Check($Condition, $Message) { if (-not $Condition) { throw $Message } }

$legacyId = 'com.metask.metawork.dev'
$releaseId = 'com.metask.metawork'
# The code signing certificate's organization (packaging/windows/migration.nsh).
$publisher = 'Hangzhou Yuan Renwu Technology Co., Ltd.'
$manifest = (Resolve-Path 'app.zon').Path
$manifestBytes = [IO.File]::ReadAllBytes($manifest)
$manifestText = [Text.Encoding]::UTF8.GetString($manifestBytes)
$packageId = [regex]::Match($manifestText, '\.id = "([^"]+)"').Groups[1].Value
Check ($packageId -in @($legacyId, $releaseId)) "Unexpected app.zon id: $packageId"

$uninstall = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall'
$legacyKey = "$uninstall\$legacyId"
$releaseKey = "$uninstall\$releaseId"
$innoKey = "$uninstall\{D91F0757-EE64-4D3C-9CA0-686FE2C12CF4}_is1"
$recoveryKey = 'HKCU:\Software\Metask\MetaWork\IdentityMigration'
$innoRecoveryKey = 'HKCU:\Software\Metask\MetaWork\InnoMigration'
$scheme = 'HKCU:\Software\Classes\metawork'
$legacyToast = "HKCU:\Software\Classes\AppUserModelId\$legacyId"
$releaseToast = "HKCU:\Software\Classes\AppUserModelId\$releaseId"
$legacyData = Join-Path $env:LOCALAPPDATA $legacyId
$releaseData = Join-Path $env:LOCALAPPDATA $releaseId
$defaultRoot = Join-Path $env:LOCALAPPDATA 'Programs\MetaWork'
$work = Join-Path $env:RUNNER_TEMP 'identity-retire'
$otherRoot = Join-Path $work 'Old MetaWork'
$newRoot = Join-Path $work 'New MetaWork'
$programs = [Environment]::GetFolderPath('Programs')
$start = Join-Path $programs 'MetaWork\MetaWork.lnk'
$desktop = Join-Path ([Environment]::GetFolderPath('DesktopDirectory')) 'MetaWork.lnk'
$taskbar = Join-Path $env:APPDATA 'Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar'
$pin = Join-Path $taskbar 'Identity retire test.lnk'
$otherPin = Join-Path $taskbar 'Identity retire unrelated.lnk'
$data = Join-Path $env:LOCALAPPDATA 'MetaWork\Data'
$logs = Join-Path $env:LOCALAPPDATA 'MetaWork\Logs'
# The released packages of the retired identity, as users have them. 0.3.8
# writes the Publisher into its uninstall entry; 0.3.7 does not.
$released = @(
    @{ Version = '0.3.7'; Url = 'https://downloads.metask-ai.com/metawork/v0.3.7/metawork-0.3.7-windows-x64.exe'; Bytes = 11423320; Hash = '57e33bd19b2ee1b18f6033b9e8e0a162de02aa3139e33c90943cfa76cbeeb567'; Publisher = $false },
    @{ Version = '0.3.8'; Url = 'https://downloads.metask-ai.com/metawork/v0.3.8/metawork-0.3.8-windows-x64.exe'; Bytes = 11715392; Hash = '322189fcc07a7d76b95942ce43b79b4ea9ba8c4d25d20f784b09d18d354a16a7'; Publisher = $true }
)
# Account's credentials, under the retired and the release services.
$legacyAccountService = "$legacyId.account"
$releaseAccountService = "$releaseId.account"
$accountNames = @('metask-refresh-token', 'metask-refresh-in-flight')
# What the release build would reach on its own during its first launch:
# Account's token refresh, with the stand-in token below, and the automatic
# report of the previous run, which this script ends by force. Both stay on
# this VM. The update check (metawork.metask-ai.com, a read-only GET after
# 30 s) and downloads.metask-ai.com stay reachable.
$hostsFile = Join-Path $env:WINDIR 'System32\drivers\etc\hosts'
$blockedHosts = @('www.metask-ai.com', 'support.metask-ai.com', 'downloads.metask-ai.com')
$hostsBytes = $null
$links = New-Object -ComObject WScript.Shell
$shell = New-Object -ComObject Shell.Application

foreach ($path in @($legacyKey, $releaseKey, $innoKey, $recoveryKey, $innoRecoveryKey, $scheme, $start, $desktop, $pin, $otherPin, $work)) {
    Check (-not (Test-Path -LiteralPath $path)) "Expected clean runner: $path"
}
New-Item -ItemType Directory $work, $taskbar -Force | Out-Null
# The packaging and migration steps before this one may have left the Native
# SDK's per-id folders; keep them aside and put them back at the end.
$preserved = Join-Path $work 'preserved'
New-Item -ItemType Directory $preserved | Out-Null
foreach ($dir in @($legacyData, $releaseData)) {
    if (Test-Path -LiteralPath $dir) { Move-Item -LiteralPath $dir -Destination (Join-Path $preserved (Split-Path $dir -Leaf)) }
}
$createdData = -not (Test-Path -LiteralPath $data)
New-Item -ItemType Directory $data -Force | Out-Null
Set-Content "$data\identity-retire-marker" 'original-user-data'
function Read-DataInventory {
    (Get-ChildItem -LiteralPath $data -Recurse -Force -File | Sort-Object FullName | ForEach-Object {
        $_.FullName.Substring($data.Length) + ' ' + (Get-FileHash -LiteralPath $_.FullName).Hash
    }) -join "`n"
}
$dataInventory = Read-DataInventory
function Check-Data { Check ((Read-DataInventory) -ceq $dataInventory) 'User data changed' }

function Run-Setup($Exe, $Arguments, $Expected = 0) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $process = Start-Process -FilePath $Exe -ArgumentList $Arguments -PassThru -Wait
    Write-Host "$Exe $Arguments exited $($process.ExitCode) in $($timer.ElapsedMilliseconds) ms"
    if ($process.ExitCode -ne $Expected) {
        foreach ($dir in @($releaseData, $legacyData)) {
            Get-Content "$dir\installer.log" -Encoding Unicode -Tail 8 -ErrorAction SilentlyContinue | Write-Host
            Get-Content "$dir\identity-retire.log" -Tail 16 -ErrorAction SilentlyContinue | Write-Host
        }
    }
    Check ($process.ExitCode -eq $Expected) "$Exe $Arguments returned $($process.ExitCode); expected $Expected"
}

# The built-in Skills an image or an installation carries are the source's.
# The report goes to the host: Build-Installer returns only the installer.
function Check-Skills($Resources) {
    $report = & node scripts/office-skill-assets.mjs $Resources | Out-String
    $verified = $LASTEXITCODE
    Write-Host $report
    Check ($verified -eq 0) "Built-in Skills under $Resources differ from their source"
}

# The other identity's installer, from the image the packaging step staged.
# That image is the packager's output: it already holds the files the packager
# copies from app.zon (resources, external_bin), which it copies only where
# nothing is. The copy goes to the packager without them, listed from app.zon
# as the packager reads it, and the packager puts each one back.
function Build-Installer($Id) {
    $stage = Join-Path $work "stage-$Id"
    Copy-Item -LiteralPath (Resolve-Path 'zig-out/package/windows-runtime-x64').Path -Destination $stage -Recurse
    $owned = @(& node scripts/packager-owned-files.mjs windows-x86_64)
    Check ($LASTEXITCODE -eq 0) 'Could not list the files the packager copies from app.zon'
    foreach ($file in $owned) {
        $copied = Join-Path $stage $file
        Check (Test-Path -LiteralPath $copied -PathType Leaf) "The staged image lacks $file"
        Remove-Item -LiteralPath $copied
    }
    $variant = $manifestText.Replace(".id = `"$packageId`"", ".id = `"$Id`"")
    Check ($variant -ne $manifestText) 'Could not name the other identity in app.zon'
    try {
        [IO.File]::WriteAllText($manifest, $variant)
        # The CLI reports on stderr; its exit code decides.
        $ErrorActionPreference = 'Continue'
        $output = & node node_modules/@native-sdk/cli/bin/native.js package --target windows --installer `
            --manifest $manifest --no-sign --output $stage `
            --binary (Resolve-Path 'zig-out/package/windows-release-build-x64/bin/metawork.exe').Path `
            --optimize ReleaseSafe --assets frontend/dist --makensis $env:METAWORK_MAKENSIS 2>&1 | Out-String
        $built = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = 'Stop'
        [IO.File]::WriteAllBytes($manifest, $manifestBytes)
    }
    Write-Host $output
    Check ($built -eq 0) "Could not build the $Id installer"
    foreach ($file in $owned) {
        Check (Test-Path -LiteralPath (Join-Path $stage $file) -PathType Leaf) "The packager did not put back $file"
    }
    Check-Skills (Join-Path $stage 'resources')
    $setup = @(Get-ChildItem -LiteralPath $work -Filter '*-setup.exe')
    Check ($setup.Count -eq 1) "Expected one $Id installer"
    $path = Join-Path $work "$Id.exe"
    Move-Item -LiteralPath $setup[0].FullName -Destination $path
    Check ((Get-Content (Join-Path $stage 'native-install.json') -Raw | ConvertFrom-Json).bundle_id -eq $Id) "Wrong $Id image"
    return $path
}

# A fixture installer that runs only PREINSTALL, with one change to the worker.
function Build-Fixture($Name, $Find, $Replace) {
    $fixture = Join-Path $work "fixture-$Name"
    New-Item -ItemType Directory $fixture | Out-Null
    Copy-Item packaging/windows/*.nsh, packaging/windows/*.ps1 $fixture
    $worker = Get-Content packaging/windows/identity-retire.ps1 -Raw
    Check (([regex]::Matches($worker, [regex]::Escape($Find))).Count -eq 1) "Missing injection point: $Find"
    $worker.Replace($Find, $Replace) | Set-Content (Join-Path $fixture 'identity-retire.ps1') -Encoding ascii
    @(
        'Unicode true', "Name `"Identity retirement $Name`"", 'OutFile "retire.exe"', 'RequestExecutionLevel user',
        '!include LogicLib.nsh', '!include MUI2.nsh', '!include migration.nsh', 'Var NativeCommandLineDir',
        'Function .onInit', '  StrCpy $NativeCommandLineDir $INSTDIR', '  SetRegView 64', 'FunctionEnd',
        '!insertmacro MUI_PAGE_INSTFILES', '!insertmacro MUI_LANGUAGE "English"', '!insertmacro MUI_LANGUAGE "SimpChinese"',
        'Section', '  !insertmacro NATIVE_HOOK_PREINSTALL', 'SectionEnd'
    ) | Set-Content (Join-Path $fixture 'test.nsi') -Encoding utf8
    # To the host, not the pipeline: this function returns only the path.
    & $env:METAWORK_MAKENSIS /V2 "/DMW_APP_ID=$releaseId" (Join-Path $fixture 'test.nsi') | Out-Host
    Check ($LASTEXITCODE -eq 0) "Fixture $Name did not compile"
    return Join-Path $fixture 'retire.exe'
}

function Write-Link($Path, $Target) {
    $shortcut = $links.CreateShortcut($Path)
    $shortcut.TargetPath = $Target
    $shortcut.Save()
}

function Check-Link($Path, $Root, $Id) {
    Check (Test-Path -LiteralPath $Path) "Missing shortcut: $Path"
    Check ($links.CreateShortcut($Path).TargetPath -eq "$Root\metawork.exe") "Wrong shortcut target: $Path"
    $item = $shell.Namespace((Split-Path $Path)).ParseName((Split-Path $Path -Leaf))
    Check ($item.ExtendedProperty('System.AppUserModel.ID') -eq $Id) "Wrong shortcut AUMID: $Path"
}

# An installation of the retired identity as 0.3.x users have it: a desktop
# shortcut from the finish page, a pinned taskbar shortcut, a notification
# registration, and the WebView2 profile, with an HTTP cache, and window
# state under its id.
function Install-Old($Root, $Installer = $old, [switch]$NoPublisher) {
    Run-Setup $Installer $(if ($Root -eq $defaultRoot) { '/S' } else { "/S /D=$Root" })
    $entry = Get-ItemProperty -LiteralPath $legacyKey
    Check ($entry.InstallLocation -eq $Root) 'Wrong legacy InstallLocation'
    if (-not $NoPublisher) { Check ($entry.Publisher -ceq $publisher) 'Legacy uninstall entry has the wrong Publisher' }
    Run-Setup "$Root\metawork.exe" "--installer-helper shortcut `"$Root`" `"$desktop`""
    Set-ItemProperty -LiteralPath $legacyKey -Name NativeSdkDesktopShortcut -Value $desktop
    New-Item $legacyToast -Force | Out-Null
    Write-Link $pin "$Root\metawork.exe"
    Write-Link $otherPin "$env:WINDIR\System32\notepad.exe"
    $script:otherPinHash = (Get-FileHash -LiteralPath $otherPin).Hash
    New-Item -ItemType Directory "$legacyData\WebView2\EBWebView\Default\Cache\Cache_Data", "$legacyData\State" -Force | Out-Null
    Set-Content "$legacyData\WebView2\EBWebView\Default\Preferences" 'old-ui-marker'
    Set-Content "$legacyData\WebView2\EBWebView\Default\Cache\Cache_Data\data_0" 'old-cache-marker'
    Set-Content "$legacyData\State\windows.zon" '.{ .identity_retire_marker = true }'
    Check-Link $desktop $Root $legacyId
    Check-Link $start $Root $legacyId
}

function Check-Old($Root) {
    Check ((Get-ItemProperty -LiteralPath $legacyKey).InstallLocation -eq $Root) 'Lost the old registration'
    Check ((Get-Content "$Root\app\native-install.json" -Raw | ConvertFrom-Json).bundle_id -eq $legacyId) 'Old image changed'
    Check (Test-Path -LiteralPath "$Root\uninstall.exe") 'Old uninstaller removed'
    Check-Link $start $Root $legacyId
    Check-Link $desktop $Root $legacyId
    Check ((Get-Item "$scheme\shell\open\command").GetValue('') -eq ('"' + $Root + '\metawork.exe" "%1"')) 'Lost the old activation'
    Check (Test-Path -LiteralPath $legacyToast) 'Lost the old notification registration'
    Check (-not (Test-Path -LiteralPath $releaseKey)) 'Installed despite the old installation'
    Check (-not (Test-Path -LiteralPath $recoveryKey)) 'Recovery record written before the checks passed'
    Check-Data
}

function Read-FolderInventory($Folder) {
    (Get-ChildItem -LiteralPath $Folder -Recurse -Force | Sort-Object FullName | ForEach-Object {
        $_.FullName.Substring($Folder.Length) + ' ' + $(if ($_.PSIsContainer) { 'dir' } else { (Get-FileHash -LiteralPath $_.FullName).Hash })
    }) -join "`n"
}

# -RegistrationOnly: the registered folder was not shown to hold our image,
# so only the registration went: the folder is as -OldInventory recorded it
# (or still gone), and the taskbar pins into it are left alone.
function Check-Retired($Root, $OldRoot, [switch]$NoProfile, [switch]$RegistrationOnly, $OldInventory) {
    foreach ($path in @($legacyKey, $legacyToast, $recoveryKey)) {
        Check (-not (Test-Path -LiteralPath $path)) "Retired installation left $path"
    }
    if ($RegistrationOnly) {
        if ($null -eq $OldInventory) {
            Check (-not (Test-Path -LiteralPath $OldRoot)) "A deleted folder came back: $OldRoot"
        } else {
            Check ((Read-FolderInventory $OldRoot) -ceq $OldInventory) "Touched a folder that is not ours: $OldRoot"
        }
    } else {
        foreach ($path in @("$OldRoot\app", "$OldRoot\metawork.exe", "$OldRoot\uninstall.exe")) {
            Check (-not (Test-Path -LiteralPath $path)) "Retired installation left $path"
        }
        if ($OldRoot -ne $Root) { Check (-not (Test-Path -LiteralPath $OldRoot)) "Old folder remains: $OldRoot" }
    }
    $entry = Get-ItemProperty -LiteralPath $releaseKey
    Check ($entry.InstallLocation -eq $Root) 'Wrong InstallLocation'
    Check ($entry.Publisher -ceq $publisher) 'Wrong Publisher'
    $apps = @(Get-ChildItem -LiteralPath $uninstall | Get-ItemProperty -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -eq 'MetaWork' })
    Check ($apps.Count -eq 1) "Expected one MetaWork in Apps, found $($apps.Count)"
    Check-Link $start $Root $releaseId
    Check-Link $desktop $Root $releaseId
    Check ($entry.NativeSdkDesktopShortcut -eq $desktop) 'Desktop shortcut not recorded for the uninstaller'
    if ($RegistrationOnly) {
        Check ($links.CreateShortcut($pin).TargetPath -eq "$OldRoot\metawork.exe") 'Rewrote a pin into a folder that is not ours'
    } else {
        Check-Link $pin $Root $releaseId
    }
    Check ((Get-FileHash -LiteralPath $otherPin).Hash -eq $otherPinHash) 'Unrelated pinned shortcut changed'
    Check ((Get-Item "$scheme\shell\open\command").GetValue('') -eq ('"' + $Root + '\metawork.exe" "%1"')) 'Wrong activation command'
    Check ((Get-Content "$legacyData\WebView2\EBWebView\Default\Preferences") -eq 'old-ui-marker') 'Old profile changed'
    Check ((Get-Content "$legacyData\WebView2\EBWebView\Default\Cache\Cache_Data\data_0") -eq 'old-cache-marker') 'Old profile cache changed'
    if (-not $NoProfile) {
        Check ((Get-Content "$releaseData\WebView2\EBWebView\Default\Preferences") -eq 'old-ui-marker') 'Profile not copied'
        Check (-not (Test-Path -LiteralPath "$releaseData\WebView2\EBWebView\Default\Cache")) 'The profile cache was copied'
        Check ((Get-Content "$releaseData\State\windows.zon") -eq '.{ .identity_retire_marker = true }') 'Window state not copied'
    }
    Check-Data
}

function Uninstall-New($Root) {
    New-Item $releaseToast -Force | Out-Null
    Run-Setup "$Root\uninstall.exe" '/S'
    foreach ($item in @($releaseKey, $scheme, $releaseToast, $start, $desktop, "$Root\app", "$Root\metawork.exe")) {
        Check (-not (Test-Path -LiteralPath $item)) "Uninstall left $item"
    }
    Check-Data
    # Each scenario starts from an old installation's own state.
    foreach ($link in @($pin, $otherPin)) { if (Test-Path -LiteralPath $link) { Remove-Item -LiteralPath $link -Force } }
    foreach ($dir in @($legacyData, $releaseData)) { if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force } }
}

# A long-running process at $Path: cmd.exe under that name, with its message
# resources beside it, so its image path and command line are what we choose.
function Start-StandIn($Path, $Arguments) {
    New-Item -ItemType Directory (Split-Path $Path) -Force | Out-Null
    Copy-Item "$env:WINDIR\System32\cmd.exe" $Path -Force
    foreach ($mui in @(Get-ChildItem "$env:WINDIR\System32\*\cmd.exe.mui" -ErrorAction SilentlyContinue)) {
        $culture = Join-Path (Split-Path $Path) $mui.Directory.Name
        New-Item -ItemType Directory $culture -Force | Out-Null
        Copy-Item $mui.FullName (Join-Path $culture ((Split-Path $Path -Leaf) + '.mui')) -Force
    }
    $process = Start-Process $Path -ArgumentList "/d /c ping -n 120 127.0.0.1 >nul & rem $Arguments" -WindowStyle Hidden -PassThru
    Start-Sleep -Seconds 1
    Check (-not $process.HasExited) "The stand-in $Path did not start"
    $script:fakes += $process
    return $process
}

function Select-RetireLog($Pattern) {
    Check (Select-String -LiteralPath "$releaseData\identity-retire.log" -SimpleMatch $Pattern) "Missing log line: $Pattern"
}

# A released package, downloaded on this disposable VM and pinned.
function Get-Released($Package) {
    $path = Join-Path $work "metawork-$($Package.Version)-released.exe"
    curl.exe --fail --silent --show-error --location --retry 3 --output $path $Package.Url
    Check ($LASTEXITCODE -eq 0 -and (Get-Item -LiteralPath $path).Length -eq $Package.Bytes -and
        (Get-FileHash -LiteralPath $path).Hash -eq $Package.Hash) "Released $($Package.Version) installer failed verification"
    return $path
}

# Ends whatever runs from $Root and the WebView2 processes holding one of
# $Profiles, and waits until they are gone.
function Stop-Installed($Root, [string[]]$Profiles, $Seconds = 30) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ($true) {
        $holders = @(Get-CimInstance Win32_Process | Where-Object {
            $process = $_
            ($process.ExecutablePath -and $process.ExecutablePath.StartsWith("$Root\", [StringComparison]::OrdinalIgnoreCase)) -or
            ($process.Name -eq 'msedgewebview2.exe' -and $process.CommandLine -and
                @($Profiles | Where-Object { $process.CommandLine.IndexOf($_, [StringComparison]::OrdinalIgnoreCase) -ge 0 }).Count)
        })
        if (-not $holders.Count) { return }
        Check ((Get-Date) -lt $deadline) "Still running after $Seconds s: $(($holders | ForEach-Object { "$($_.Name) $($_.ProcessId)" }) -join ', ')"
        foreach ($holder in $holders) { Stop-Process -Id $holder.ProcessId -Force -ErrorAction SilentlyContinue }
        Start-Sleep -Milliseconds 250
    }
}

# A file another process replaces can be briefly unreadable: that counts as
# not yet.
function Wait-For($Condition, $Seconds, $Message) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while (-not $(try { & $Condition } catch { $false })) {
        Check ((Get-Date) -lt $deadline) $Message
        Start-Sleep -Milliseconds 500
    }
}

# Generic credentials as the Native SDK keeps them (its credentialTarget in
# platform/windows/webview2_host.cpp): `native-sdk:<service length>:<service><account>`,
# the secret's UTF-8 bytes as the blob, persisted for the user on this machine.
Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
public static class IdentityRetireCredentials {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct Credential {
        public uint Flags; public uint Type; public string TargetName; public string Comment;
        public long LastWritten; public uint CredentialBlobSize; public IntPtr CredentialBlob;
        public uint Persist; public uint AttributeCount; public IntPtr Attributes;
        public string TargetAlias; public string UserName;
    }
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CredWriteW(ref Credential credential, uint flags);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CredReadW(string target, uint type, uint flags, out IntPtr credential);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CredDeleteW(string target, uint type, uint flags);
    [DllImport("advapi32.dll")]
    static extern void CredFree(IntPtr buffer);
    const uint Generic = 1, LocalMachine = 2, NotFound = 1168;
    static string Target(string service, string account) {
        return "native-sdk:" + service.Length + ":" + service + account;
    }
    public static void Write(string service, string account, string secret) {
        byte[] bytes = Encoding.UTF8.GetBytes(secret);
        IntPtr blob = Marshal.AllocHGlobal(bytes.Length);
        try {
            Marshal.Copy(bytes, 0, blob, bytes.Length);
            Credential credential = new Credential { Type = Generic, TargetName = Target(service, account), CredentialBlobSize = (uint)bytes.Length, CredentialBlob = blob, Persist = LocalMachine, UserName = account };
            if (!CredWriteW(ref credential, 0)) throw new Win32Exception(Marshal.GetLastWin32Error());
        } finally {
            Marshal.FreeHGlobal(blob);
        }
    }
    public static bool Exists(string service, string account) {
        IntPtr credential;
        if (CredReadW(Target(service, account), Generic, 0, out credential)) {
            CredFree(credential);
            return true;
        }
        int error = Marshal.GetLastWin32Error();
        if (error == NotFound) return false;
        throw new Win32Exception(error);
    }
    public static void Delete(string service, string account) {
        if (CredDeleteW(Target(service, account), Generic, 0)) return;
        int error = Marshal.GetLastWin32Error();
        if (error != NotFound) throw new Win32Exception(error);
    }
}
'@

# The addresses Windows resolves $Name to. A hosts entry of 0.0.0.0 is no
# address to it: it answers WSANO_DATA, which counts as none.
function Resolve-System($Name) {
    try {
        return @([Net.Dns]::GetHostAddresses($Name) | ForEach-Object { $_.ToString() })
    } catch {
        $socket = $_.Exception
        while ($socket -and $socket -isnot [Net.Sockets.SocketException]) { $socket = $socket.InnerException }
        Check ($null -ne $socket -and $socket.SocketErrorCode -in @('NoData', 'HostNotFound')) "Could not resolve ${Name}: $($_.Exception.Message)"
        return @()
    }
}

# Points the blocked services at 0.0.0.0 in the hosts file and checks that
# neither name reaches a real address any more. The release build's own
# resolver reads the hosts file before asking DNS and gets 0.0.0.0, to
# which Windows refuses to connect; the system resolver answers with no
# address at all. Restore-Services puts the file back.
function Block-Services {
    $script:hostsBytes = [IO.File]::ReadAllBytes($hostsFile)
    $text = [Text.Encoding]::ASCII.GetString($script:hostsBytes).TrimEnd()
    $entries = ($blockedHosts | ForEach-Object { "0.0.0.0 $_" }) -join "`r`n"
    [IO.File]::WriteAllText($hostsFile, "$text`r`n$entries`r`n", [Text.Encoding]::ASCII)
    ipconfig.exe /flushdns | Out-Null
    $written = [IO.File]::ReadAllLines($hostsFile)
    foreach ($name in $blockedHosts) {
        Check ($written -contains "0.0.0.0 $name") "The hosts file does not point $name at 0.0.0.0"
        $addresses = @(Resolve-System $name)
        Check (@($addresses | Where-Object { $_ -ne '0.0.0.0' }).Count -eq 0) "$name still resolves to $($addresses -join ', ')"
    }
}

function Restore-Services {
    if ($null -eq $script:hostsBytes) { return }
    [IO.File]::WriteAllBytes($hostsFile, $script:hostsBytes)
    $script:hostsBytes = $null
    ipconfig.exe /flushdns | Out-Null
}

# The app.identity_migration records of the logs' sessions so far.
function Read-MigrationLog {
    @(Get-ChildItem -LiteralPath $logs -Filter 'ui*.log' -File -ErrorAction SilentlyContinue | ForEach-Object {
        Get-Content -LiteralPath $_.FullName | Where-Object { $_ -match '"event":"app\.identity_migration"' } | ForEach-Object { ($_ | ConvertFrom-Json).fields }
    })
}

function Read-UpdateLog {
    @(Get-ChildItem -LiteralPath $logs -Filter 'ui*.log' -File -ErrorAction SilentlyContinue | ForEach-Object {
        Get-Content -LiteralPath $_.FullName | Where-Object { $_ -match '"event":"update\.state"' } | ForEach-Object { ($_ | ConvertFrom-Json).fields }
    })
}

$fakes = @()
try {
    if ($packageId -eq $legacyId) {
        $old = (Resolve-Path 'zig-out/package/metawork-*-windows-x64.exe').Path
        $new = Build-Installer $releaseId
    } else {
        $new = (Resolve-Path 'zig-out/package/metawork-*-windows-x64.exe').Path
        $old = Build-Installer $legacyId
    }
    Check ([IO.File]::ReadAllText($manifest) -ceq $manifestText) 'app.zon was not restored'

    Write-Host 'G1: a silent upgrade into the old folder stops at the Native SDK folder check'
    Install-Old $defaultRoot
    Check-Skills "$defaultRoot\app\resources"
    Run-Setup $new '/S' 1
    Check-Old $defaultRoot

    Write-Host 'A running old installation stops a silent upgrade elsewhere with 2'
    $probe = Start-StandIn "$defaultRoot\app\identity-retire-probe\metawork.exe" ''
    Run-Setup $new "/S /D=$newRoot" 2
    Check-Old $defaultRoot
    $probe.Kill(); $probe.WaitForExit()
    Remove-Item -LiteralPath "$defaultRoot\app\identity-retire-probe" -Recurse -Force

    Write-Host 'Unsigned old installation in the default folder: removed by the hooks, entries restored'
    Run-Setup $new "/S /D=$newRoot"
    Check-Retired $newRoot $defaultRoot
    Check-Skills "$newRoot\app\resources"
    Select-RetireLog 'The legacy uninstaller is not trusted'
    Write-Host 'Running the same installer again changes nothing'
    Run-Setup $new "/S /D=$newRoot"
    Check-Retired $newRoot $defaultRoot
    Uninstall-New $newRoot

    Write-Host 'Trusted old uninstaller: run in place, then the shortcuts follow the new installation'
    Install-Old $otherRoot
    $trusted = Build-Fixture 'trusted' '    return $signature.Status -eq ''Valid'' -and (Test-SignerOrganization $signature.SignerCertificate)' '    return $true'
    Run-Setup $trusted "/S /D=$newRoot"
    Select-RetireLog 'Legacy uninstaller exited 0.'
    foreach ($path in @($legacyKey, $otherRoot, $start, $desktop)) { Check (-not (Test-Path -LiteralPath $path)) "Old uninstaller left $path" }
    $saved = Get-ItemProperty -LiteralPath $recoveryKey
    Check ($saved.Phase -eq 'shortcuts' -and $saved.DesktopLink -eq 'MetaWork.lnk' -and $saved.LegacyRoot -eq $otherRoot) 'Wrong recovery record'
    Check ((Get-ItemProperty -LiteralPath "$recoveryKey\Pins").'Identity retire test.lnk' -eq 1) 'Pin not recorded'
    Run-Setup $new "/S /D=$newRoot"
    Check-Retired $newRoot $otherRoot
    Uninstall-New $newRoot

    Write-Host 'A registered folder without our image, now holding another app, is left as it is'
    Install-Old $otherRoot
    Remove-Item -LiteralPath $otherRoot -Recurse -Force
    New-Item -ItemType Directory "$otherRoot\app.next" | Out-Null
    Copy-Item "$env:WINDIR\System32\whoami.exe" "$otherRoot\uninstall.exe"
    foreach ($file in @('metawork.exe', '.native-switch', 'app.next\keep.txt')) { Set-Content "$otherRoot\$file" 'another app' }
    $inventory = Read-FolderInventory $otherRoot
    # The fixture stops after PREINSTALL, so the record can be read.
    Run-Setup $trusted "/S /D=$newRoot"
    Select-RetireLog 'removing its registration only'
    Check ((Read-FolderInventory $otherRoot) -ceq $inventory) 'Touched a folder that is not ours'
    Check (-not (Test-Path -LiteralPath $legacyKey)) 'Kept the registration'
    $saved = Get-ItemProperty -LiteralPath $recoveryKey
    Check ($saved.Phase -eq 'shortcuts' -and $saved.DesktopLink -eq 'MetaWork.lnk' -and -not $saved.LegacyRoot -and
        -not (Test-Path -LiteralPath "$recoveryKey\Pins")) 'Recorded a folder that is not ours'
    Run-Setup $new "/S /D=$newRoot"
    Check-Retired $newRoot $otherRoot -RegistrationOnly -OldInventory $inventory
    Uninstall-New $newRoot
    Remove-Item -LiteralPath $otherRoot -Recurse -Force

    Write-Host 'With the release identity installed elsewhere, its shared entries stay with it'
    Install-Old $otherRoot
    # Install the release identity beside the old one, hiding the old
    # registration from its installer, as a user who cancelled could have.
    Rename-Item -LiteralPath $legacyKey -NewName "$legacyId.hidden"
    Run-Setup $new "/S /D=$newRoot"
    Rename-Item -LiteralPath "$uninstall\$legacyId.hidden" -NewName $legacyId
    Check-Link $start $newRoot $releaseId
    Run-Setup $trusted "/S /D=$newRoot"
    Select-RetireLog 'already installed'
    Check (-not (Test-Path -LiteralPath $legacyKey)) 'Kept the old registration'
    Check (-not (Test-Path -LiteralPath $otherRoot)) 'Kept the old folder'
    Check-Link $start $newRoot $releaseId
    Check ((Get-Item "$scheme\shell\open\command").GetValue('') -eq ('"' + $newRoot + '\metawork.exe" "%1"')) 'Removed the URL scheme of the release identity'
    Run-Setup $new "/S /D=$newRoot"
    Check-Retired $newRoot $otherRoot
    Uninstall-New $newRoot

    Write-Host 'A retirement interrupted after the old registration was removed resumes'
    Install-Old $otherRoot
    $interrupted = Build-Fixture 'interrupted' '    Remove-RegistryTree "$uninstallRoot\$LegacyId"' "    Remove-RegistryTree `"`$uninstallRoot\`$LegacyId`"; throw 'Injected interruption'"
    Run-Setup $interrupted "/S /D=$newRoot" 1
    Check (-not (Test-Path -LiteralPath $legacyKey)) 'Interruption came too early'
    Check (Test-Path -LiteralPath "$otherRoot\app\native-install.json") 'Interruption came too late'
    Check ((Get-ItemProperty -LiteralPath $recoveryKey).Phase -eq 'cleaning') 'Missing the resumable phase'
    Check (-not (Test-Path -LiteralPath $releaseKey)) 'Installed after a failed retirement'
    Run-Setup $new "/S /D=$newRoot"
    Check-Retired $newRoot $otherRoot
    Uninstall-New $newRoot

    Write-Host 'A profile still held by WebView2 is waited for briefly, then left'
    Install-Old $otherRoot
    $webview = Start-StandIn (Join-Path $work 'webview\msedgewebview2.exe') "--user-data-dir=`"$legacyData\WebView2`""
    Check (@(Get-CimInstance Win32_Process -Filter "ProcessId = $($webview.Id)").CommandLine -like "*$legacyData\WebView2*") 'The stand-in WebView2 command line lacks the profile'
    Run-Setup $new "/S /D=$newRoot"
    Select-RetireLog 'still in use'
    Check (-not (Test-Path -LiteralPath "$releaseData\WebView2")) 'A profile in use was copied'
    Check-Retired $newRoot $otherRoot -NoProfile
    Stop-Process -Id $webview.Id -Force
    Uninstall-New $newRoot

    Write-Host 'A registration whose folder the user deleted'
    Install-Old $otherRoot
    Remove-Item -LiteralPath $otherRoot -Recurse -Force
    Run-Setup $new "/S /D=$newRoot"
    Check-Retired $newRoot $otherRoot -RegistrationOnly
    Uninstall-New $newRoot

    Write-Host 'A registered folder whose image names another app loses only its registration'
    Install-Old $otherRoot
    $config = "$otherRoot\app\native-install.json"
    [IO.File]::WriteAllText($config, [IO.File]::ReadAllText($config).Replace("`"$legacyId`"", '"com.example.other"'))
    $inventory = Read-FolderInventory $otherRoot
    Run-Setup $new "/S /D=$newRoot"
    Check-Retired $newRoot $otherRoot -RegistrationOnly -OldInventory $inventory
    Uninstall-New $newRoot
    Remove-Item -LiteralPath $otherRoot -Recurse -Force

    foreach ($package in $released) {
        $package.Path = Get-Released $package
        Write-Host "Released $($package.Version): a silent upgrade into its folder stops at the Native SDK folder check"
        Install-Old $defaultRoot -Installer $package.Path -NoPublisher:(-not $package.Publisher)
        Check ((Get-ItemProperty -LiteralPath $legacyKey).DisplayVersion -eq $package.Version) "The released installer did not register $($package.Version)"
        Run-Setup $new '/S' 1
        Check-Old $defaultRoot

        Write-Host "Released $($package.Version): its own signed uninstaller retires it, then the entries follow the new installation"
        Run-Setup $new "/S /D=$newRoot"
        Select-RetireLog 'Legacy uninstaller exited 0.'
        Check-Retired $newRoot $defaultRoot
        Uninstall-New $newRoot
    }

    Write-Host 'Released 0.3.8, used and running, then the release build''s first launch'
    Block-Services
    $package = $released[-1]
    Run-Setup $package.Path '/S'
    Start-Process -FilePath "$defaultRoot\metawork.exe" | Out-Null
    Wait-For { Test-Path -LiteralPath "$data\.metawork-instance.lock" } 60 '0.3.8 did not start'
    Start-Sleep -Seconds 5
    Run-Setup $new "/S /D=$newRoot" 2
    Check ((Get-ItemProperty -LiteralPath $legacyKey).InstallLocation -eq $defaultRoot) 'Retired a running installation'
    Check (-not (Test-Path -LiteralPath $releaseKey)) 'Installed beside a running installation'
    Stop-Installed $defaultRoot @("$legacyData\WebView2")
    # The old release wrote its data; the retirement must leave it as it is.
    $dataInventory = Read-DataInventory
    foreach ($account in $accountNames) { [IdentityRetireCredentials]::Write($legacyAccountService, $account, "identity-retire-$account") }
    Run-Setup $new "/S /D=$newRoot"
    Select-RetireLog 'Legacy uninstaller exited 0.'
    Check-Data
    # A user who turned automatic reports off: the Host refuses the crash
    # report of the run ended above before any request, whatever the network.
    New-Item -ItemType Directory "$data\settings" -Force | Out-Null
    [IO.File]::WriteAllText("$data\settings\settings.json", '{"schema":1,"automatic_error_reports":false}')
    Start-Process -FilePath "$newRoot\metawork.exe" | Out-Null
    $record = Join-Path $data '.metawork-identity.json'
    Wait-For { (Test-Path -LiteralPath $record) -and (Get-Content -LiteralPath $record -Raw | ConvertFrom-Json).completed } 90 'The release build did not complete its identity migration'
    $progress = Get-Content -LiteralPath $record -Raw | ConvertFrom-Json
    Write-Host "Identity migration record: $($progress | ConvertTo-Json -Compress)"
    Check ($null -eq $progress.old_root -and $progress.paths -eq 'not_needed' -and $progress.settings -eq 'not_needed') 'The Windows data root moved'
    Check ($progress.account -eq 'done' -and $progress.models -eq 'done' -and $progress.mcp -eq 'done') 'Not every owner finished'
    foreach ($account in $accountNames) {
        Check (-not [IdentityRetireCredentials]::Exists($legacyAccountService, $account)) "The old $account was left under $legacyAccountService"
    }
    $steps = Read-MigrationLog
    Check (@($steps | Where-Object { $_.step -eq 'account' -and $_.outcome -eq 'done' -and $_.moved -eq 2 }).Count -eq 1) "The log does not show Account's two credentials moved: $($steps | ConvertTo-Json -Compress)"
    Check (Test-Path -LiteralPath "$data\.metawork-instance.lock") 'The release build did not use the Windows data root'
    # Its start-up update check went to the loopback feed set at the top and
    # failed there; a state only a real feed can produce means it did not.
    $deadline = (Get-Date).AddSeconds(30)
    while (@(Read-UpdateLog | Where-Object { $_.state -eq 'error' -and $_.error -eq 'network' }).Count -eq 0 -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 500 }
    $updateStates = Read-UpdateLog
    Write-Host "Update states: $($updateStates | ConvertTo-Json -Compress)"
    Check (@($updateStates | Where-Object { $_.state -eq 'error' -and $_.error -eq 'network' }).Count -gt 0) "The release build's update check did not fail on the loopback feed"
    Check (@($updateStates | Where-Object { $_.state -in @('up_to_date', 'available', 'downloading', 'ready') -or $_.error -in @('http_status', 'feed_invalid', 'signature_invalid', 'wrong_app', 'wrong_target') }).Count -eq 0) "The release build's update check reached a feed: $($updateStates | ConvertTo-Json -Compress)"
    Check (@(Get-CimInstance Win32_Process | Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith("$newRoot\", [StringComparison]::OrdinalIgnoreCase) }).Count -gt 0) 'The release build exited after its first launch'
    Stop-Installed $newRoot @("$releaseData\WebView2", "$legacyData\WebView2")
    Restore-Services
    $dataInventory = Read-DataInventory
    Uninstall-New $newRoot
} finally {
    # Nothing launched here outlives the blocked services.
    foreach ($root in @($newRoot, $defaultRoot)) {
        try { Stop-Installed $root @("$releaseData\WebView2", "$legacyData\WebView2") } catch { Write-Host $_ }
    }
    Restore-Services
    foreach ($service in @($legacyAccountService, $releaseAccountService)) {
        foreach ($account in $accountNames) { try { [IdentityRetireCredentials]::Delete($service, $account) } catch { Write-Host "Could not delete ${service} ${account}: $_" } }
    }
    foreach ($fake in $fakes) { if (-not $fake.HasExited) { Stop-Process -Id $fake.Id -Force -ErrorAction SilentlyContinue } }
    [IO.File]::WriteAllBytes($manifest, $manifestBytes)
    foreach ($key in @($releaseKey, $legacyKey)) {
        $location = (Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue).InstallLocation
        if ($location -and (Test-Path -LiteralPath "$location\uninstall.exe") -and (Test-Path -LiteralPath "$location\app\native-install.json")) {
            Start-Process -FilePath "$location\uninstall.exe" -ArgumentList '/S' -Wait
        }
        if (Test-Path -LiteralPath $key) { Remove-Item -LiteralPath $key -Recurse -Force }
    }
    foreach ($path in @($recoveryKey, "$uninstall\$legacyId.hidden", $legacyToast, $releaseToast, $pin, $otherPin, $desktop, $legacyData, $releaseData, $otherRoot, $newRoot)) {
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue }
    }
    Remove-Item -LiteralPath "$data\identity-retire-marker" -Force -ErrorAction SilentlyContinue
    if ($createdData) { Remove-Item -LiteralPath $data -Recurse -Force -ErrorAction SilentlyContinue }
    foreach ($dir in @($legacyData, $releaseData)) {
        $kept = Join-Path $preserved (Split-Path $dir -Leaf)
        if (Test-Path -LiteralPath $kept) { Move-Item -LiteralPath $kept -Destination $dir }
    }
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
