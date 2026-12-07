$ErrorActionPreference = 'Stop'
$clock = [Diagnostics.Stopwatch]::StartNew()
function Mark($message) { Write-Host ("{0,7} ms  {1}" -f $clock.ElapsedMilliseconds, $message) }
$volumes = @(Get-Volume | Where-Object { $_.DriveLetter -and $_.DriveType -eq 'Fixed' })
$volumes | Format-Table DriveLetter, FileSystem, UniqueId
$homeVolume = $volumes | Where-Object DriveLetter -eq $env:LOCALAPPDATA.Substring(0,1)
$other = $volumes | Where-Object { $_.UniqueId -ne $homeVolume.UniqueId -and $_.FileSystem -eq 'NTFS' } | Select-Object -First 1
if (-not $other) {
    $vhd = Join-Path $env:RUNNER_TEMP volume.vhdx
    $script = Join-Path $env:RUNNER_TEMP volume.txt
    @("create vdisk file=`"$vhd`" maximum=512 type=expandable", "select vdisk file=`"$vhd`"", 'attach vdisk', 'create partition primary', 'format fs=ntfs quick', 'assign letter=V') | Set-Content $script
    diskpart /s $script
    $other = Get-Volume -DriveLetter V
}
$env:PROBE_ROOT = "$($other.DriveLetter):\migration probe"
$source = New-Item -ItemType Directory "$($env:PROBE_ROOT)-rename"
try {
    [IO.Directory]::Move($source.FullName, (Join-Path $env:LOCALAPPDATA rename-probe))
    throw 'Unexpected successful cross-volume rename'
} catch [IO.IOException] { Mark "Directory.Move refused: $($_.Exception.Message)" }

$pkg = Join-Path $env:RUNNER_TEMP old.exe
curl.exe --fail --location --silent --show-error --retry 2 -o $pkg https://downloads.metask-ai.com/metawork/v0.3.4/metawork-0.3.4-windows-x64.exe
if ($LASTEXITCODE -or (Get-Item $pkg).Length -ne 12363840 -or (Get-FileHash $pkg).Hash -ne '3309f31613a53947abd970a955b1e5c257a534e831940cca8badb9ccd41a761d') { throw 'Unexpected installer' }
Mark "Verified v0.3.4 download; Authenticode=$((Get-AuthenticodeSignature $pkg).Status)"
$setup = Start-Process $pkg -ArgumentList "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /TASKS=desktopicon /DIR=`"$env:PROBE_ROOT`"" -Wait -PassThru
if ($setup.ExitCode) { throw "Install exit $($setup.ExitCode)" }
$app = Join-Path $env:PROBE_ROOT bin\metawork.exe
$key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\{D91F0757-EE64-4D3C-9CA0-686FE2C12CF4}_is1'
$desktop = Join-Path ([Environment]::GetFolderPath('DesktopDirectory')) MetaWork.lnk
$start = Join-Path ([Environment]::GetFolderPath('Programs')) MetaWork.lnk
Mark "Installed at $((Get-ItemProperty -LiteralPath $key).InstallLocation) desktop=$(Test-Path $desktop) start=$(Test-Path $start)"
$old = Start-Process $app -PassThru
Start-Sleep -Seconds 5
$live = Get-Process -Id $old.Id -ErrorAction SilentlyContinue
Mark "Old host after 5s pid=$($old.Id) image=$($live.Path) window=$($live.MainWindowHandle)"
$wasLive = $live -and $live.Path -eq $app
if ($wasLive) {
    # Only end the fixture we started, on this disposable hosted machine.
    $old.Kill($true)
    $old.WaitForExit()
}

$nsis = Join-Path ${env:ProgramFiles(x86)} NSIS\makensis.exe
if (-not (Test-Path $nsis)) { choco install nsis -y --no-progress }
& $nsis /VERSION
# Repackage the same released runtime to measure the SDK baseline, without
# building or running a migration installer.
$stage = Join-Path $env:RUNNER_TEMP size-probe/image
$bin = New-Item -ItemType Directory "$stage/bin" -Force
Copy-Item "$env:PROBE_ROOT/bin/rg.exe","$env:PROBE_ROOT/bin/ripgrep-LICENSE-MIT" $bin.FullName
Copy-Item "$env:PROBE_ROOT/assets" "$stage/assets" -Recurse
node node_modules/@native-sdk/cli/bin/native.js package --target windows --installer --binary $app --assets "$env:PROBE_ROOT/resources/frontend/dist" --output $stage --optimize ReleaseSafe --makensis $nsis
if ($LASTEXITCODE) { throw 'SDK size comparison failed' }
$sample = Get-Item "$env:RUNNER_TEMP/size-probe/*-setup.exe"
Mark "Same-runtime SDK installer: $($sample.Length) bytes; staged rg equality=$((Get-FileHash "$stage/bin/rg.exe").Hash -eq (Get-FileHash "$env:PROBE_ROOT/bin/rg.exe").Hash)"
& $nsis scripts\probes\windows-inno.nsi
if ($LASTEXITCODE) { throw 'makensis failed' }
$probe = Start-Process "$PSScriptRoot\wait-probe.exe" -PassThru
$seen = @{}
do {
    foreach ($process in @(Get-Process -Name 'unins*','_unins*','_iu*','is-*' -ErrorAction SilentlyContinue)) {
        if ($process.Path) { $seen[$process.Id] = $process.Path }
    }
} until ($probe.WaitForExit(10))
Mark ((Get-Content "$env:RUNNER_TEMP\wait-result.txt") -join '')
$seen.GetEnumerator() | Format-Table
Get-Content "$env:RUNNER_TEMP\inno-uninstall.log" -TotalCount 18
Mark "After wrapper: uninstallKey=$(Test-Path -LiteralPath $key) scheme=$(Test-Path HKCU:\Software\Classes\metawork) desktop=$(Test-Path $desktop) start=$(Test-Path $start) exe=$(Test-Path $app)"
if (-not $wasLive) { throw 'Published host did not stay running at its installed image path' }

$result = Get-Content "$env:RUNNER_TEMP/wait-result.txt" -Raw
if ($result -notmatch 'exit=0 display=\[\] scheme=\[\] binary=absent' -or
    (Test-Path -LiteralPath $key) -or (Test-Path HKCU:\Software\Classes\metawork) -or
    (Test-Path $desktop) -or (Test-Path $start) -or (Test-Path $app)) {
    throw 'Legacy state still exists after ExecWait'
}
