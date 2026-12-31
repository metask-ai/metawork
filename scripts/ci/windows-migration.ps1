# Use only on the clean, disposable VM. These scenarios install and uninstall real packages.
$ErrorActionPreference = 'Stop'
if ($env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or $env:RUNNER_OS -ne 'Windows') { throw 'Requires a hosted Windows runner' }
function Check($Condition, $Message) { if (-not $Condition) { throw $Message } }
# Every MetaWork this script starts, and what its launcher starts, inherits
# this: the SDK updater checks a loopback port nothing listens on, never the
# production feed (docs/release.md, the production feed isolation section).
$env:NATIVE_SDK_UPDATES_FEED_URL = 'http://127.0.0.1:9/{channel}/{target}/native-update.json'
function Run-Setup($Exe, $Arguments, $Expected = 0) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $process = Start-Process -FilePath $Exe -ArgumentList $Arguments -PassThru -Wait
    Write-Host "$Exe $Arguments exited $($process.ExitCode) in $($timer.ElapsedMilliseconds) ms"
    if ($process.ExitCode -ne $Expected) {
        Get-Content "$env:LOCALAPPDATA\$id\installer.log" -Encoding Unicode -Tail 6 -ErrorAction SilentlyContinue | Write-Host
        Get-Content "$env:LOCALAPPDATA\$id\migration.log" -Tail 12 -ErrorAction SilentlyContinue | Write-Host
    }
    Check ($process.ExitCode -eq $Expected) "$Exe $Arguments returned $($process.ExitCode); expected $Expected"
}

# The installer's app_id and version, as the Native SDK and the hooks read
# them from app.zon.
$appManifest = Get-Content app.zon -Raw
$id = [regex]::Match($appManifest, '\.id = "([^"]+)"').Groups[1].Value
Check ($id -match '^com\.metask\.metawork') "Cannot read the app_id from app.zon: $id"
$version = [regex]::Match($appManifest, '\.version = "([^"]+)"').Groups[1].Value
Check ($version -match '^\d+\.\d+\.\d+') "Cannot read the version from app.zon: $version"
# The code signing certificate's organization (packaging/windows/migration.nsh).
$publisher = 'Hangzhou Yuan Renwu Technology Co., Ltd.'
$uninstall = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall'
$inno = "$uninstall\{D91F0757-EE64-4D3C-9CA0-686FE2C12CF4}_is1"
$sdk = "$uninstall\$id"
$scheme = 'HKCU:\Software\Classes\metawork'
$aumid = "HKCU:\Software\Classes\AppUserModelId\$id"
$recoveryKey = 'HKCU:\Software\Metask\MetaWork\InnoMigration'
$defaultRoot = Join-Path $env:LOCALAPPDATA 'Programs\MetaWork'
$newProfile = Join-Path $env:LOCALAPPDATA "$id\WebView2"
$programs = [Environment]::GetFolderPath('Programs')
$flat = Join-Path $programs 'MetaWork.lnk'
$start = Join-Path $programs 'MetaWork\MetaWork.lnk'
$desktop = Join-Path ([Environment]::GetFolderPath('DesktopDirectory')) 'MetaWork.lnk'
$taskbar = Join-Path $env:APPDATA 'Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar'
$pin = Join-Path $taskbar 'Legacy test.lnk'
$links = New-Object -ComObject WScript.Shell
$shell = New-Object -ComObject Shell.Application
$data = Join-Path $env:LOCALAPPDATA 'MetaWork\Data'
$old = Join-Path $env:RUNNER_TEMP 'metawork-0.3.4-legacy.exe'
# A released package of this identity, as users have it: the first one, V.
$releasedVersion = '0.3.9'
$released = Join-Path $env:RUNNER_TEMP "metawork-$releasedVersion-released.exe"
# A folder the user chose, not the default one: the upgrade has to find it
# from the installation, and leave nothing in the default folder.
$releasedRoot = Join-Path $env:RUNNER_TEMP 'Released MetaWork'
$windowState = Join-Path $env:LOCALAPPDATA "$id\State"
$stage = (Get-Item 'zig-out/package/windows-runtime-x64').FullName
$new = @(Get-Item 'zig-out/package/metawork-*-windows-x64.exe')
Check ($new.Count -eq 1) 'Expected one built Windows x64 installer'
$new = $new[0].FullName
foreach ($path in @($inno, $sdk, $recoveryKey, $defaultRoot, $newProfile, $windowState, $releasedRoot, $data)) {
    Check (-not (Test-Path -LiteralPath $path)) "Expected clean runner: $path"
}
New-Item -ItemType Directory $data -Force | Out-Null
Set-Content "$data\history-marker" 'original-user-data'
$dataHash = (Get-FileHash "$data\history-marker").Hash
New-Item -ItemType Directory $taskbar -Force | Out-Null

function Install-Legacy($Root, $Tasks = 'desktopicon') {
    Run-Setup $old "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /TASKS=`"$Tasks`" /DIR=`"$Root`""
    $script:legacyHostHash = (Get-FileHash "$Root\bin\metawork.exe").Hash
    Check ((Get-ItemProperty -LiteralPath $inno).InstallLocation.TrimEnd('\') -eq $Root) 'Wrong legacy root'
}
function New-Pin($Root) {
    $shortcut = $links.CreateShortcut($pin)
    $shortcut.TargetPath = "$Root\bin\metawork.exe"
    $shortcut.Save()
}
function Check-Link($Path, $Root) {
    Check (Test-Path -LiteralPath $Path) "Missing shortcut: $Path"
    Check ($links.CreateShortcut($Path).TargetPath -eq "$Root\metawork.exe") "Wrong shortcut target: $Path"
    $item = $shell.Namespace((Split-Path $Path)).ParseName((Split-Path $Path -Leaf))
    Check ($item.ExtendedProperty('System.AppUserModel.ID') -eq $id) "Missing shortcut AUMID: $Path"
}
function Read-DataInventory {
    (Get-ChildItem -LiteralPath $data -Recurse -Force -File | Sort-Object FullName | ForEach-Object {
        $_.FullName.Substring($data.Length) + ' ' + (Get-FileHash -LiteralPath $_.FullName).Hash
    }) -join "`n"
}
$dataInventory = Read-DataInventory
function Check-Data {
    if ($null -ne $dataInventory) {
        Check ((Read-DataInventory) -ceq $dataInventory) 'User data inventory changed'
    }
    Check ((Get-FileHash "$data\history-marker").Hash -eq $dataHash) 'User data changed'
}
# The install image in $Folder, file by file. The Native SDK installs the
# staged image into <root>\app whole, after removing the image there, all but
# the portable artifact's registration scripts (install\).
function Read-ImageInventory($Folder) {
    @(Get-ChildItem -LiteralPath $Folder -Recurse -Force -File | ForEach-Object { $_.FullName.Substring($Folder.Length + 1) } |
        Where-Object { -not $_.StartsWith('install\', [StringComparison]::OrdinalIgnoreCase) } | Sort-Object | ForEach-Object {
            $_ + ' ' + (Get-FileHash -LiteralPath (Join-Path $Folder $_)).Hash
        })
}
function Check-Image($Root) {
    $expected = Read-ImageInventory $stage
    $actual = Read-ImageInventory "$Root\app"
    $differences = @($expected | Where-Object { $_ -cnotin $actual } | ForEach-Object { "missing $_" }) +
        @($actual | Where-Object { $_ -cnotin $expected } | ForEach-Object { "not this build's $_" })
    Check ($differences.Count -eq 0) "The image in $Root\app is not this build's: $(($differences | Select-Object -First 10) -join '; ')"
}
function Check-Installed($Root, $WithDesktop, $WithPin = $false) {
    $entry = Get-ItemProperty -LiteralPath $sdk
    Check ($entry.InstallLocation -eq $Root) 'Wrong SDK InstallLocation'
    Check (-not (Test-Path -LiteralPath $inno)) 'Legacy uninstall entry remains'
    Check (-not (Test-Path -LiteralPath $recoveryKey)) 'Migration recovery persisted after success'
    Check (-not (Test-Path -LiteralPath $flat)) 'Old Start menu entry remains'
    Check-Link $start $Root
    Check ((Test-Path -LiteralPath $desktop) -eq $WithDesktop) 'Wrong desktop shortcut choice'
    if ($WithDesktop) {
        Check-Link $desktop $Root
        Check ($entry.NativeSdkDesktopShortcut -eq $desktop) 'Desktop cleanup path missing'
    }
    if ($WithPin) { Check-Link $pin $Root }
    Check ((Get-Item "$scheme\shell\open\command").GetValue('') -eq ('"' + $Root + '\metawork.exe" "%1"')) 'Wrong activation command'
    foreach ($file in @('bin\rg.exe','bin\ripgrep-LICENSE-MIT','assets\icons\app-icon.ico','assets\icons\tray-icon.ico')) {
        Check ((Get-FileHash "$stage\$file").Hash -eq (Get-FileHash "$Root\app\$file").Hash) "Installed bytes differ: $file"
    }
    node "$PSScriptRoot\..\office-skill-assets.mjs" "$Root\app\resources"
    Check ($LASTEXITCODE -eq 0) 'Installed office Skill differs from source'
    Check-Data
}
function Uninstall-New($Root) {
    # Simulate notification registration and a stale migration recovery record.
    New-Item $aumid -Force | Out-Null
    New-Item $recoveryKey -Force | Out-Null
    Run-Setup "$Root\uninstall.exe" '/S'
    foreach ($item in @($sdk,$scheme,$aumid,$start,$desktop,$recoveryKey,"$Root\app\native-install.json","$Root\metawork.exe")) {
        Check (-not (Test-Path -LiteralPath $item)) "NSIS uninstall left $item"
    }
    Check-Data
}
function Check-Old($Root) {
    Check (Test-Path -LiteralPath $inno) 'Lost old registration on rejection'
    Check ((Get-FileHash "$Root\bin\metawork.exe").Hash -eq $legacyHostHash) 'Legacy Host changed on rejection'
    Check (-not (Test-Path -LiteralPath $sdk)) 'Unexpected SDK registration on rejection'
    Check ($links.CreateShortcut($flat).TargetPath -eq "$Root\bin\metawork.exe") 'Lost legacy shortcut'
    Check ((Get-Item "$scheme\shell\open\command").GetValue('') -eq ('"' + $Root + '\bin\metawork.exe" "%1"')) 'Lost legacy activation'
    Check-Data
}
# Waits until nothing runs from $Root and no WebView2 process has one of
# $Profiles open: a killed Host's browser process exits a moment after it,
# with its files still mapped. Names what it waits for; fails after the
# limit rather than deleting under a running process.
function Wait-ProfilesReleased($Root, [string[]]$Profiles, $Seconds = 30) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    $reported = @{}
    while ($true) {
        $holders = @(Get-CimInstance Win32_Process | Where-Object {
            $process = $_
            ($process.ExecutablePath -and $process.ExecutablePath.StartsWith("$Root\", 'OrdinalIgnoreCase')) -or
            ($process.Name -eq 'msedgewebview2.exe' -and $process.CommandLine -and
                @($Profiles | Where-Object { $process.CommandLine.IndexOf($_, [StringComparison]::OrdinalIgnoreCase) -ge 0 }).Count)
        })
        if (-not $holders.Count) { return }
        foreach ($holder in $holders) {
            if (-not $reported[$holder.ProcessId]) {
                $reported[$holder.ProcessId] = $true
                Write-Host "Waiting for $($holder.Name) $($holder.ProcessId) (parent $($holder.ParentProcessId)) to release the profile"
            }
        }
        Check ((Get-Date) -lt $deadline) "Still running after $Seconds s: $(($holders | ForEach-Object { "$($_.Name) $($_.ProcessId)" }) -join ', ')"
        Start-Sleep -Milliseconds 250
    }
}
# A long-running process at $Path: cmd.exe under that name, with its message
# resources beside it, so its image path and command line are what we choose.
# Stop it with Stop-StandIn, which takes its ping along.
function Start-StandIn($Path, $Arguments) {
    New-Item -ItemType Directory (Split-Path $Path) -Force | Out-Null
    Copy-Item "$env:WINDIR\System32\cmd.exe" $Path -Force
    foreach ($mui in @(Get-ChildItem "$env:WINDIR\System32\*\cmd.exe.mui" -ErrorAction SilentlyContinue)) {
        $culture = Join-Path (Split-Path $Path) $mui.Directory.Name
        New-Item -ItemType Directory $culture -Force | Out-Null
        Copy-Item $mui.FullName (Join-Path $culture ((Split-Path $Path -Leaf) + '.mui')) -Force
    }
    $process = Start-Process $Path -ArgumentList "/d /c ping -n 900 127.0.0.1 >nul & rem $Arguments" -WindowStyle Hidden -PassThru
    Start-Sleep -Seconds 1
    Check (-not $process.HasExited) "The stand-in $Path did not start"
    return $process
}
function Stop-StandIn($Process) {
    if (-not $Process.HasExited) { taskkill.exe /T /F /PID $Process.Id | Out-Null }
    $Process.WaitForExit()
}
curl.exe --fail --silent --show-error --location --retry 5 --retry-all-errors --output $old https://downloads.metask-ai.com/metawork/v0.3.4/metawork-0.3.4-windows-x64.exe
Check ($LASTEXITCODE -eq 0 -and (Get-Item $old).Length -eq 12363840 -and
    (Get-FileHash $old).Hash -eq '3309f31613a53947abd970a955b1e5c257a534e831940cca8badb9ccd41a761d') 'Legacy installer failed verification'
curl.exe --fail --silent --show-error --location --retry 5 --retry-all-errors --output $released "https://downloads.metask-ai.com/metawork/v$releasedVersion/metawork-$releasedVersion-windows-x64.exe"
Check ($LASTEXITCODE -eq 0 -and (Get-Item $released).Length -eq 11351816 -and
    (Get-FileHash $released).Hash -eq '78f6c70f22520fb7e7b3ceb119fd7f871ce9cfe48236e68c9f14ceb2ffb22509') "Released $releasedVersion installer failed verification"

Write-Host 'Fresh install and NSIS overwrite'
Run-Setup $new '/S'
Run-Setup $new '/S'
Check-Installed $defaultRoot $false
Write-Host 'Repair a registered SDK installation after interrupted image removal'
$manifest = "$defaultRoot\app\native-install.json"
Remove-Item -LiteralPath $manifest
Run-Setup $new "/S /D=$defaultRoot"
Check (Test-Path -LiteralPath $manifest -PathType Leaf) 'Repair did not restore the SDK manifest'
Check-Installed $defaultRoot $false
Uninstall-New $defaultRoot

Write-Host "Upgrade the released $releasedVersion installation in place, in the folder its user chose"
# The release's own signed package, as users have it. A silent install starts
# nothing (only the finish page runs the app), so no release build runs here;
# whatever the installers start inherits the loopback feed set at the top.
foreach ($image in @("$defaultRoot\app", "$defaultRoot\metawork.exe")) {
    Check (-not (Test-Path -LiteralPath $image)) "Expected nothing installed in the default folder: $image"
}
Run-Setup $released "/S /D=$releasedRoot"
$releasedId = (Get-Content "$releasedRoot\app\native-install.json" -Raw | ConvertFrom-Json).bundle_id
Check ($releasedId -ceq $id) "$releasedVersion installed as $releasedId and this package is ${id}: an installation of another identity is retired, not upgraded in place"
$entry = Get-ItemProperty -LiteralPath $sdk
Check ($entry.DisplayVersion -eq $releasedVersion -and $entry.InstallLocation -eq $releasedRoot) "The released installer did not register $releasedVersion in $releasedRoot"
Check-Link $start $releasedRoot
Check ((Get-Item "$scheme\shell\open\command").GetValue('') -eq ('"' + $releasedRoot + '\metawork.exe" "%1"')) 'The released installer did not register metawork://'
# Nothing of it runs.
Wait-ProfilesReleased $releasedRoot @($newProfile)
# The interface state a used installation keeps under its id.
New-Item -ItemType Directory "$newProfile\EBWebView\Default", $windowState -Force | Out-Null
Set-Content "$newProfile\EBWebView\Default\Preferences" 'released-ui-marker'
Set-Content "$windowState\windows.zon" '.{ .released_marker = true }'
# The release's Host carries the release signature and this build's none,
# here and on the tag, so the upgrade has it to replace.
Check ((Get-FileHash "$stage\bin\metawork.exe").Hash -ne (Get-FileHash "$releasedRoot\app\bin\metawork.exe").Hash) "$releasedVersion already holds this build's Host"
# Without /D, the installer takes the folder the installation registered.
Run-Setup $new '/S'
Check-Installed $releasedRoot $false
Check-Image $releasedRoot
$entry = Get-ItemProperty -LiteralPath $sdk
Check ($entry.DisplayVersion -eq $version) "The upgrade registered $($entry.DisplayVersion), not $version"
Check ($entry.Publisher -ceq $publisher) 'The upgrade did not name the Publisher'
# One MetaWork: one uninstall entry, this id's (the retired 0.3.x identity's
# is a longer one), and no other image, in the default folder or beside this.
$entries = @(Get-ChildItem -LiteralPath $uninstall | Where-Object {
    $_.PSChildName.StartsWith($id, [StringComparison]::OrdinalIgnoreCase) -or $_.GetValue('DisplayName') -eq 'MetaWork'
} | ForEach-Object { $_.PSChildName })
Check ($entries.Count -eq 1 -and $entries[0] -ceq $id) "Expected one MetaWork in Apps, $id; found $($entries -join ', ')"
foreach ($image in @("$defaultRoot\app", "$defaultRoot\metawork.exe", "$releasedRoot\app.next", "$releasedRoot\app.prev")) {
    Check (-not (Test-Path -LiteralPath $image)) "A second MetaWork image: $image"
}
Check ((Get-Content "$newProfile\EBWebView\Default\Preferences") -eq 'released-ui-marker') 'The upgrade changed the WebView2 profile'
Check ((Get-Content "$windowState\windows.zon") -eq '.{ .released_marker = true }') 'The upgrade changed the window state'
Uninstall-New $releasedRoot
foreach ($dir in @($newProfile, $windowState, $releasedRoot)) {
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
}

Write-Host 'Default-directory migration while another app runs WebView2'
Install-Legacy $defaultRoot
# Another app's WebView2, which the migration's running check meets and must
# pass over: Windows PowerShell threw there before, so any WebView2 process
# of the user stopped the migration.
$otherWebView = Start-StandIn (Join-Path $env:RUNNER_TEMP 'Other app\msedgewebview2.exe') "--user-data-dir=`"$env:RUNNER_TEMP\Other app\EBWebView`""
try {
    Run-Setup $new '/S'
    Check (-not $otherWebView.HasExited) 'Setup stopped an unrelated WebView2 process'
} finally {
    Stop-StandIn $otherWebView
}
Check-Installed $defaultRoot $true
Uninstall-New $defaultRoot

$local = Get-Volume -DriveLetter $env:LOCALAPPDATA.Substring(0,1)
$other = Get-Volume | Where-Object { $_.DriveLetter -and $_.DriveType -eq 'Fixed' -and $_.FileSystem -eq 'NTFS' -and $_.UniqueId -ne $local.UniqueId } | Select-Object -First 1
if (-not $other) {
    $vhd = Join-Path $env:RUNNER_TEMP 'migration.vhdx'
    $commands = Join-Path $env:RUNNER_TEMP 'vhd.txt'
    @("create vdisk file=`"$vhd`" maximum=1024 type=expandable","select vdisk file=`"$vhd`"",'attach vdisk','create partition primary','format fs=ntfs quick','assign letter=V') | Set-Content $commands
    diskpart /s $commands
    $other = Get-Volume -DriveLetter V
}
Check ($other.UniqueId -ne $local.UniqueId) 'Expected two different NTFS volumes'
$root = "$($other.DriveLetter):\Legacy MetaWork"
Check (-not (Test-Path -LiteralPath $root)) 'Second-volume fixture already exists'
Write-Host 'Second volume, required /D, running Host, retry, profile copy, pinned and desktop links'
Install-Legacy $root
New-Pin $root
$otherPin = Join-Path $taskbar 'Unrelated test.lnk'
$unrelated = $links.CreateShortcut($otherPin)
$unrelated.TargetPath = "$env:WINDIR\System32\notepad.exe"
$unrelated.Save()
$unrelatedHash = (Get-FileHash -LiteralPath $otherPin).Hash
Run-Setup $new '/S' 1
Check-Old $root
# The running application can write its own SQLite database. Inspect the marker while
# it is alive and capture the whole data tree again before migration.
$dataInventory = $null
$hostProcess = Start-Process "$root\bin\metawork.exe" -PassThru
try {
    Start-Sleep -Seconds 4
    Check ((Get-Process -Id $hostProcess.Id).Path -eq "$root\bin\metawork.exe") 'Legacy Host did not start'
    Run-Setup $new "/S /D=$root" 2
    Check (-not $hostProcess.HasExited) 'Installer stopped the running Host'
    Check-Old $root
} finally {
    if (-not $hostProcess.HasExited) { $hostProcess.Kill($true); $hostProcess.WaitForExit() }
}
$profile = "$root\bin\metawork.exe.WebView2"
Wait-ProfilesReleased $root @($newProfile, $profile)
$dataInventory = Read-DataInventory
# A first launch may already have created the new profile on this disposable VM.
if (Test-Path $newProfile) { Remove-Item -LiteralPath $newProfile -Recurse -Force }
New-Item -ItemType Directory "$profile\Default" -Force | Out-Null
Set-Content "$profile\Default\preferences" 'old-ui-marker'
$lock = [IO.File]::Open("$profile\Default\preferences",'Open','ReadWrite','None')
try { Run-Setup $new "/S /D=$root" 1 } finally { $lock.Dispose() }
Check (-not (Test-Path $newProfile)) 'Partial profile became visible'
Check-Old $root
Run-Setup $new "/S /D=$root"
Check-Installed $root $true $true
Uninstall-New $root
foreach ($dir in @($profile,$newProfile)) { Check ((Get-Content "$dir\Default\preferences") -eq 'old-ui-marker') 'UI data lost' }
Check ((Get-FileHash -LiteralPath $otherPin).Hash -eq $unrelatedHash) 'Unrelated pinned shortcut changed'
Remove-Item -LiteralPath $pin, $otherPin

Write-Host 'Missing uninstaller, explicit new target, existing profile wins'
Install-Legacy $root
Set-Content "$newProfile\Default\preferences" 'new-ui-marker'
Set-Content "$root\user-file.txt" 'user-owned'
Set-Content "$root\resources\frontend\dist\user-note.txt" 'user-owned'
Remove-Item -LiteralPath "$root\unins000.exe"
$lock = [IO.File]::Open("$root\bin\metawork.exe",'Open','Read','Read')
try { Run-Setup $new "/S /D=$defaultRoot" 1 } finally { $lock.Dispose() }
Check-Old $root
Run-Setup $new "/S /D=$defaultRoot"
Check-Installed $defaultRoot $true
Check ((Get-Content "$newProfile\Default\preferences") -eq 'new-ui-marker') 'Existing profile overwritten'
Check ((Get-Content "$root\user-file.txt") -eq 'user-owned') 'User file removed'
Check (Test-Path -LiteralPath "$root\resources\frontend\dist\user-note.txt") 'Unlisted frontend file removed'
Check (-not (Test-Path -LiteralPath "$root\resources\frontend\dist\index.html")) 'Legacy frontend remains'
Uninstall-New $defaultRoot

Write-Host 'Missing old directory and remaining registration'
Install-Legacy $root
Remove-Item -LiteralPath $root -Recurse -Force
Run-Setup $new "/S /D=$root"
Check-Installed $root $true
Uninstall-New $root

Write-Host 'Compiler contract, unavailable PowerShell and degraded COM'
$fixture = New-Item -ItemType Directory "$env:RUNNER_TEMP\migration-preflight"
Copy-Item scripts/ci/windows-migration-hooks.nsi "$fixture\test.nsi"
Copy-Item packaging/windows/*.nsh, packaging/windows/*.ps1 $fixture.FullName
$hooks = Get-Content packaging/windows/migration.nsh -Raw
# Change only the fixture copy. Production accepts no failure-injection switches.
$hooks.Replace('powershell.exe"', 'missing-for-test.exe"') | Set-Content "$fixture\migration.nsh" -Encoding utf8
foreach ($guard in @('EARLY','LATE')) {
    & $env:METAWORK_MAKENSIS /V1 "/D$guard" "/DMW_APP_ID=$id" "$fixture\test.nsi"
    Check ($LASTEXITCODE -ne 0) "Hook silently accepted $guard include"
}
& $env:METAWORK_MAKENSIS /V2 "/DMW_APP_ID=$id" "$fixture\test.nsi"
Check ($LASTEXITCODE -eq 0) 'Preflight fixture did not compile'
Run-Setup "$fixture\preflight.exe" "/S /D=$root"
Run-Setup $new "/S /D=$root"
Run-Setup "$fixture\preflight.exe" "/S /D=$root"
Uninstall-New $root
Install-Legacy $root
Run-Setup "$fixture\preflight.exe" "/S /D=$root" 1
Check-Old $root

$hooks | Set-Content "$fixture\migration.nsh" -Encoding utf8
$script = Get-Content packaging/windows/migration.ps1 -Raw
foreach ($operation in @('Get-CimInstance Win32_Process -ErrorAction Stop','Start-Process -FilePath $uninstaller -ArgumentList ''/VERYSILENT /SUPPRESSMSGBOXES /NORESTART'' -Wait -PassThru','New-Object -ComObject WScript.Shell')) {
    Check ($script.Contains($operation)) "Missing injection point $operation"
    $script.Replace($operation, '& { throw "Injected failure" }') | Set-Content "$fixture\migration.ps1" -Encoding utf8
    & $env:METAWORK_MAKENSIS /V2 "/DMW_APP_ID=$id" "$fixture\test.nsi"
    Check ($LASTEXITCODE -eq 0) 'Could not compile degraded migration fixture'
    if ($operation.StartsWith('New-Object')) {
        Run-Setup "$fixture\preflight.exe" "/S /D=$root"
        Check (-not (Test-Path -LiteralPath $inno)) 'COM failure stopped legacy cleanup'
        Check (Select-String -LiteralPath "$env:LOCALAPPDATA\$id\migration.log" -SimpleMatch 'Shell COM unavailable') 'Missing COM degradation log'
        Run-Setup $new "/S /D=$root"
        Check-Installed $root $false
        Uninstall-New $root

        Write-Host 'Missing uninstaller and unavailable Shell COM: preserve the old install, then retry with COM'
        Install-Legacy $root
        Remove-Item -LiteralPath "$root\unins000.exe"
        $oldStartHash = (Get-FileHash -LiteralPath $flat).Hash
        $oldDesktopHash = (Get-FileHash -LiteralPath $desktop).Hash
        Run-Setup "$fixture\preflight.exe" "/S /D=$root" 1
        Check-Old $root
        Check ((Get-ItemProperty -LiteralPath $inno).InstallLocation.TrimEnd('\') -eq $root) 'Legacy install location changed'
        Check ((Get-FileHash -LiteralPath $flat).Hash -eq $oldStartHash) 'Legacy Start menu shortcut changed'
        Check ((Get-FileHash -LiteralPath $desktop).Hash -eq $oldDesktopHash) 'Legacy desktop shortcut changed'
        Check (-not (Test-Path -LiteralPath $recoveryKey)) 'Cleanup began despite unavailable shortcut ownership'
        Check (Select-String -LiteralPath "$env:LOCALAPPDATA\$id\migration.log" -SimpleMatch 'Cannot identify legacy shortcuts') 'Missing double-failure diagnostic'
        Run-Setup $new "/S /D=$root"
        Check-Installed $root $true
        Uninstall-New $root
    } else {
        Run-Setup "$fixture\preflight.exe" "/S /D=$root" 1
        Check-Old $root
    }
}
Write-Host 'Recover after Inno removed its registration but cleanup was interrupted'
Install-Legacy $root '!desktopicon'
New-Pin $root
$call = '    Clear-LegacyRegistration $root $links'
Check ($script.Contains($call)) 'Missing cleanup injection point'
$script.Replace($call, '    throw "Injected interruption after Inno"') | Set-Content "$fixture\migration.ps1" -Encoding utf8
& $env:METAWORK_MAKENSIS /V2 "/DMW_APP_ID=$id" "$fixture\test.nsi"
Check ($LASTEXITCODE -eq 0) 'Could not compile recovery fixture'
Run-Setup "$fixture\preflight.exe" "/S /D=$root" 1
Check (-not (Test-Path -LiteralPath $inno)) 'Expected Inno to have finished'
Check ((Get-ItemProperty $recoveryKey).Phase -eq 'cleaning') 'Missing recoverable cleanup phase'
Run-Setup $new "/S /D=$root"
Check-Installed $root $false $true
Uninstall-New $root

if ($vhd) { Dismount-DiskImage -ImagePath $vhd }
