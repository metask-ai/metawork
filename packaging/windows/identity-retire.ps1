# Transition T2 (docs/transition-compatibility.md): the worker
# identity-retire.nsh runs to retire the installation an installer of the
# retired identity left, before the release-identity installer installs. The
# NSIS module holds the removal condition and what goes with it; this file
# goes with it. Windows PowerShell reads this file in the system code page:
# keep it ASCII.
#
# Exit codes: 0 retired (or nothing to retire), 2 the old installation is
# running, 1 anything else. Nothing is removed before every check passes, and
# a run that stops partway leaves a recovery record the next run resumes.
param(
    [Parameter(Mandatory)][string]$AppId,
    [Parameter(Mandatory)][string]$LegacyId
)

$ErrorActionPreference = 'Stop'
# Installers launched from pwsh can inherit its incompatible module search path.
$env:PSModulePath = "$PSHOME\Modules"
# FILE_ATTRIBUTE_REPARSE_POINT, also readable under constrained language.
$reparsePoint = 0x400
$uninstallRoot = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall'
$recovery = 'HKCU:\Software\Metask\MetaWork\IdentityMigration'
# What the Native SDK keeps beside the install image (windows_nsis.zig).
$imageFolders = @('app.next', 'app.prev', 'app')
$transientFiles = @('.native-switch', '.native-update-result', '.native-update-feed.json',
    '.native-update.zip', '.native-setup.zip', '.native-write-probe')

function Test-Identity([string]$Value) {
    return $Value -match '^[A-Za-z0-9][A-Za-z0-9.-]{0,127}$' -and $Value -notmatch '\.\.'
}

function Write-RetireLog($Message) {
    Add-Content -LiteralPath (Join-Path $application 'identity-retire.log') -Value ('{0:o} {1}' -f (Get-Date), $Message)
}

function Assert-PlainPath([string]$Path) {
    # Check existing ancestors too: a normal filename below a junction still escapes the root.
    while ($Path) {
        $entry = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
        if ($entry -and ($entry.Attributes -band $reparsePoint)) {
            throw "Refusing redirected path: $Path"
        }
        $Path = Split-Path -Parent $Path
    }
}

function Resolve-InstallRoot($Value) {
    if ($Value -isnot [string] -or $Value -notmatch '^[A-Za-z]:\\[^:]+$' -or
        $Value -match '(?:^|\\)\.{1,2}(?:\\|$)|[/*?<>|"\x00-\x1f]') {
        throw 'Invalid registered installation path'
    }
    $path = $Value.TrimEnd('\')
    if ($path.Length -le 3) { throw 'Invalid volume root' }
    Assert-PlainPath $path
    return $path
}

# A plain file or folder name, as the Native SDK accepts in an install
# configuration: never a path.
function Test-PlainName($Value) {
    return $Value -is [string] -and $Value.Length -gt 0 -and $Value.Length -le 255 -and
        $Value -notmatch '[\\/:*?"<>|\x00-\x1f]' -and $Value -ne '.' -and $Value -ne '..'
}

# The registry keys an install configuration may name: below
# Software\Classes, as the Native SDK validates them.
function Test-ClassesKey($Value) {
    return $Value -is [string] -and $Value -match '^Software\\Classes\\[^\\]' -and
        $Value -notmatch '(?:^|\\)\.{1,2}(?:\\|$)|\\\\|\\$|[/\x00-\x1f]'
}

# The install configuration in an image folder, or $null when there is none
# that can be read.
function Read-ImageConfig($Image) {
    $file = Join-Path $Image 'native-install.json'
    Assert-PlainPath $file
    if (-not (Test-Path -LiteralPath $file -PathType Leaf) -or (Get-Item -LiteralPath $file).Length -gt 65536) { return $null }
    try { return Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return $null }
}

# The install configuration of the image in <Root>\app, judged as the Native
# SDK judges whose folder it is: $null when there is no image, the
# configuration when it is the retired identity's, and an error for anything
# else, so nothing that belongs to another app is touched. -Trusted is for a
# root this script recorded itself while resuming: an image the old
# uninstaller was removing may have lost its configuration already.
function Read-InstallConfig($Root, [switch]$Trusted) {
    foreach ($staged in @('app.next', 'app.prev')) {
        $other = Read-ImageConfig (Join-Path $Root $staged)
        if ($other -and $other.bundle_id -cne $LegacyId) { throw 'The folder holds another app' }
    }
    $image = Join-Path $Root 'app'
    Assert-PlainPath $image
    if (-not (Test-Path -LiteralPath $image)) { return $null }
    $config = Read-ImageConfig $image
    if (-not $config) {
        if ($Trusted) { return $null }
        throw 'Cannot identify the installed image'
    }
    if ($config.format -ne 1 -or $config.bundle_id -cne $LegacyId) { throw 'The folder holds another app' }
    if (-not (Test-PlainName $config.name) -or $config.name -match '\.exe$') { throw 'Invalid launcher name' }
    foreach ($entry in @($config.registry_cleanup)) {
        if ($null -eq $entry) { continue }
        if (-not (Test-ClassesKey $entry.key)) { throw 'Invalid registry cleanup entry' }
        if ($null -ne $entry.name -and $entry.name -isnot [string]) { throw 'Invalid registry cleanup entry' }
    }
    return $config
}

function Test-RunningUnder($Root) {
    $prefix = $Root + '\'
    $session = (Get-Process -Id $PID).SessionId
    foreach ($process in Get-CimInstance Win32_Process -ErrorAction Stop) {
        if ($process.ExecutablePath -and $process.ExecutablePath.StartsWith($prefix, 'OrdinalIgnoreCase')) { return $true }
        # Another user's processes are not readable, and cannot run from this user's folder.
        if ($process.Name -eq 'metawork.exe' -and -not $process.ExecutablePath -and $process.SessionId -eq $session) {
            throw 'Cannot inspect a running MetaWork process'
        }
    }
    return $false
}

function Test-ProfileInUse($Profile) {
    foreach ($process in Get-CimInstance Win32_Process -Filter "Name = 'msedgewebview2.exe'" -ErrorAction Stop) {
        if ($process.CommandLine -and $process.CommandLine.IndexOf($Profile, 'OrdinalIgnoreCase') -ge 0) { return $true }
    }
    return $false
}

function Copy-PlainTree($Source, $Destination) {
    New-Item -ItemType Directory -Path $Destination | Out-Null
    foreach ($item in Get-ChildItem -LiteralPath $Source -Force) {
        if ($item.Attributes -band $reparsePoint) { throw "Refusing redirected path: $($item.FullName)" }
        $copy = Join-Path $Destination $item.Name
        if ($item.PSIsContainer) {
            Copy-PlainTree $item.FullName $copy
        } else {
            Copy-PlainFile $item.FullName $copy
        }
    }
}

function Copy-PlainFile($Source, $Destination) {
    Copy-Item -LiteralPath $Source -Destination $Destination -Force
    if ((Get-FileHash -LiteralPath $Source).Hash -ne (Get-FileHash -LiteralPath $Destination).Hash) {
        throw "Copy failed verification: $Source"
    }
}

function Remove-PlainTree($Path) {
    foreach ($item in Get-ChildItem -LiteralPath $Path -Force) {
        if ($item.Attributes -band $reparsePoint) { throw "Refusing redirected path: $($item.FullName)" }
        if ($item.PSIsContainer) {
            Remove-PlainTree $item.FullName
        } else {
            Remove-Item -LiteralPath $item.FullName -Force
        }
    }
    Remove-Item -LiteralPath $Path -Force
}

function Remove-EmptyDirectory($Path) {
    Assert-PlainPath $Path
    if ((Test-Path -LiteralPath $Path -PathType Container) -and
        -not (Get-ChildItem -LiteralPath $Path -Force | Select-Object -First 1)) {
        Remove-Item -LiteralPath $Path -Force
    }
}

# Copies $Source to $Destination only when the destination does not exist:
# into a temporary sibling, verified, then renamed. Best effort: the old copy
# stays where it is, and a copy that cannot be made is logged and skipped.
function Publish-Copy($Source, $Destination) {
    if ((Test-Path -LiteralPath $Destination) -or -not (Test-Path -LiteralPath $Source)) { return }
    $parent = Split-Path -Parent $Destination
    $temp = Join-Path $parent ('.identity-retire-' + [guid]::NewGuid())
    try {
        Assert-PlainPath $Source
        Assert-PlainPath $parent
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
        if (Test-Path -LiteralPath $Source -PathType Container) {
            Copy-PlainTree $Source $temp
        } else {
            Copy-PlainFile $Source $temp
        }
        Rename-Item -LiteralPath $temp -NewName (Split-Path -Leaf $Destination)
        Write-RetireLog "Copied $Source to $Destination."
    } catch {
        Write-RetireLog "Not copied ${Source}: $($_.Exception.Message)"
    } finally {
        if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
    }
}

# The WebView2 profile and window state the Native SDK keeps by bundle id.
# The app under the new id would otherwise start without them.
function Protect-UserInterfaceState {
    $legacyData = Join-Path $env:LOCALAPPDATA $LegacyId
    $profile = Join-Path $legacyData 'WebView2'
    if ((Test-Path -LiteralPath $profile -PathType Container) -and
        -not (Test-Path -LiteralPath (Join-Path $application 'WebView2'))) {
        # The browser process can outlive the app that closed it by a moment.
        $deadline = (Get-Date).AddSeconds(10)
        while ((Test-ProfileInUse $profile) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 250 }
        if (Test-ProfileInUse $profile) {
            Write-RetireLog 'The old WebView2 profile is still in use; it is not copied.'
        } else {
            Publish-Copy $profile (Join-Path $application 'WebView2')
        }
    }
    Publish-Copy (Join-Path $legacyData 'State\windows.zon') (Join-Path $application 'State\windows.zon')
}

# The desktop shortcut the old installation recorded, and the taskbar pins
# that start anything in its folder. The old uninstaller deletes the first;
# the pins stay behind and keep the old AppUserModelID.
function Get-ShortcutSnapshot($Root, $Entry) {
    $desktop = $null
    $link = $Entry.NativeSdkDesktopShortcut
    if ($link -is [string] -and (Test-PlainName (Split-Path -Leaf $link)) -and
        $link.EndsWith('.lnk', 'OrdinalIgnoreCase') -and (Test-Path -LiteralPath $link -PathType Leaf)) {
        $desktop = Split-Path -Leaf $link
    }
    $pins = @()
    $taskbar = Join-Path $env:APPDATA 'Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar'
    if (Test-Path -LiteralPath $taskbar) {
        try {
            $shell = New-Object -ComObject WScript.Shell
            $prefix = $Root + '\'
            $pins = @(Get-ChildItem -LiteralPath $taskbar -Filter '*.lnk' -File | Where-Object {
                $target = $shell.CreateShortcut($_.FullName).TargetPath
                $target -and $target.StartsWith($prefix, 'OrdinalIgnoreCase')
            } | Select-Object -ExpandProperty Name)
        } catch {
            Write-RetireLog "Shell COM unavailable; taskbar pins are not carried over: $($_.Exception.Message)"
        }
    }
    return @{ Desktop = $desktop; Pins = $pins }
}

# Written before anything is removed. An earlier record that still waits for
# its shortcuts keeps them: this one only adds.
function Save-Recovery($Root, $Launcher, $Snapshot) {
    if (-not (Test-Path -LiteralPath $recovery)) { New-Item -Path $recovery -Force | Out-Null }
    New-ItemProperty -LiteralPath $recovery -Name LegacyRoot -Value $Root -PropertyType String -Force | Out-Null
    if ($Launcher) { New-ItemProperty -LiteralPath $recovery -Name Launcher -Value $Launcher -PropertyType String -Force | Out-Null }
    if ($Snapshot.Desktop) {
        New-ItemProperty -LiteralPath $recovery -Name DesktopLink -Value $Snapshot.Desktop -PropertyType String -Force | Out-Null
    }
    foreach ($pin in $Snapshot.Pins) {
        if (-not (Test-Path -LiteralPath "$recovery\Pins")) { New-Item -Path "$recovery\Pins" | Out-Null }
        New-ItemProperty -LiteralPath "$recovery\Pins" -Name $pin -Value 1 -PropertyType DWord -Force | Out-Null
    }
    New-ItemProperty -LiteralPath $recovery -Name Phase -Value 'cleaning' -PropertyType String -Force | Out-Null
}

# The old installation's own uninstaller, when Windows trusts its signature.
# `_?=` runs it in place, so ExecWait-style waiting covers the whole removal;
# it leaves uninstall.exe, which Remove-LegacyInstallation then deletes.
function Invoke-LegacyUninstaller($Root) {
    $uninstaller = Join-Path $Root 'uninstall.exe'
    Assert-PlainPath $uninstaller
    if (-not (Test-Path -LiteralPath $uninstaller -PathType Leaf)) {
        Write-RetireLog 'No legacy uninstaller; removing the registered installation directly.'
        return
    }
    $signature = Get-AuthenticodeSignature -LiteralPath $uninstaller
    if ($signature.Status -ne 'Valid') {
        Write-RetireLog "Legacy uninstaller signature is $($signature.Status); removing the registered installation directly."
        return
    }
    $process = Start-Process -FilePath $uninstaller -ArgumentList "/S _?=$Root" -Wait -PassThru
    Write-RetireLog "Legacy uninstaller exited $($process.ExitCode)."
    if ($process.ExitCode -ne 0) { throw "The legacy uninstaller failed with exit code $($process.ExitCode)" }
}

# One value or key of the image's registry cleanup, as the Native SDK's
# uninstaller removes it: a whole key, or a value only while it still holds
# what the app wrote, and then its key once nothing is left in it.
function Remove-Registration($Entry) {
    $name = $Entry.name
    if ($null -eq $name) {
        if (Test-Path -LiteralPath "HKCU:\$($Entry.key)") { Remove-Item -LiteralPath "HKCU:\$($Entry.key)" -Recurse -Force }
        return
    }
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($Entry.key, $true)
    if (-not $key) { return }
    try {
        $value = $key.GetValue($name, $null, 'DoNotExpandEnvironmentNames')
        if ($null -eq $value -or ($null -ne $Entry.if_value -and $value -cne $Entry.if_value)) { return }
        $key.DeleteValue($name, $false)
        $empty = $key.SubKeyCount -eq 0 -and $key.ValueCount -eq 0
    } finally {
        $key.Close()
    }
    if ($empty) { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKey($Entry.key, $false) }
}

# What the old installation's own uninstaller removes, for an installation
# whose uninstaller cannot run, and for what remains after it ran: its
# shortcuts and Start menu folder, the registry values its image names, its
# uninstall entry, the image and the files beside it, and the folder when
# nothing else is left in it.
function Remove-LegacyInstallation($Root, $Launcher, $Config) {
    $legacyKey = "$uninstallRoot\$LegacyId"
    $entry = Get-ItemProperty -LiteralPath $legacyKey -ErrorAction SilentlyContinue
    if ($entry) {
        foreach ($name in @('NativeSdkShortcut', 'NativeSdkDesktopShortcut')) {
            $link = $entry.$name
            if ($link -is [string] -and $link.EndsWith('.lnk', 'OrdinalIgnoreCase') -and $link -match '^[A-Za-z]:\\') {
                Assert-PlainPath $link
                if (Test-Path -LiteralPath $link -PathType Leaf) { Remove-Item -LiteralPath $link -Force }
            }
        }
        $folder = $entry.NativeSdkStartMenuFolder
        if ((Test-PlainName $folder) -and -not $folder.StartsWith('>')) {
            Remove-EmptyDirectory (Join-Path ([Environment]::GetFolderPath('Programs')) $folder)
        }
        if ($Config) {
            foreach ($cleanup in @($Config.registry_cleanup)) { if ($null -ne $cleanup) { Remove-Registration $cleanup } }
        } else {
            # No image is left to name its registrations: the folder is gone.
            # The new installation rewrites the URL scheme it shares.
            Write-RetireLog "No image in $Root; removing its registration only."
        }
        Remove-Item -LiteralPath $legacyKey -Recurse -Force
    }
    $toast = "HKCU:\Software\Classes\AppUserModelId\$LegacyId"
    if (Test-Path -LiteralPath $toast) { Remove-Item -LiteralPath $toast -Recurse -Force }
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) { return }
    foreach ($folder in $imageFolders) {
        $image = Join-Path $Root $folder
        Assert-PlainPath $image
        if (Test-Path -LiteralPath $image) { Remove-PlainTree $image }
    }
    $files = $transientFiles + @('uninstall.exe')
    if ($Launcher) { $files += @("$Launcher.exe", "$Launcher.exe.old") }
    foreach ($file in $files) {
        $path = Join-Path $Root $file
        Assert-PlainPath $path
        if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path -Force }
    }
    Remove-EmptyDirectory $Root
}

function Assert-Retired($Root, $Launcher, $Config) {
    $remaining = @("$uninstallRoot\$LegacyId", (Join-Path $Root 'app'))
    if ($Launcher) { $remaining += Join-Path $Root "$Launcher.exe" }
    foreach ($cleanup in @($Config.registry_cleanup)) {
        if ($null -ne $cleanup -and $null -eq $cleanup.name) { $remaining += "HKCU:\$($cleanup.key)" }
    }
    foreach ($path in $remaining) {
        if (Test-Path -LiteralPath $path) { throw "Legacy entry remains: $path" }
    }
}

function Invoke-Retirement {
    $entry = Get-ItemProperty -LiteralPath "$uninstallRoot\$LegacyId" -ErrorAction SilentlyContinue
    $saved = Get-ItemProperty -LiteralPath $recovery -ErrorAction SilentlyContinue
    if ($entry) {
        $root = Resolve-InstallRoot $entry.InstallLocation
    } elseif ($saved -and $saved.Phase -eq 'cleaning') {
        $root = Resolve-InstallRoot $saved.LegacyRoot
    } else {
        Write-RetireLog 'No installation to retire.'
        return 0
    }
    Write-RetireLog "Retiring the $LegacyId installation in $root."
    $config = Read-InstallConfig $root -Trusted:(-not $entry)
    if (Test-RunningUnder $root) {
        Write-RetireLog 'The installation is running.'
        return 2
    }
    $launcher = if ($config) { $config.name } elseif ($saved -and (Test-PlainName $saved.Launcher)) { $saved.Launcher } else { $null }
    if ($entry) {
        $snapshot = Get-ShortcutSnapshot $root $entry
        Protect-UserInterfaceState
        if (Test-RunningUnder $root) {
            Write-RetireLog 'The installation started again.'
            return 2
        }
        Save-Recovery $root $launcher $snapshot
        if ($config) { Invoke-LegacyUninstaller $root }
    }
    Remove-LegacyInstallation $root $launcher $config
    Assert-Retired $root $launcher $config
    Set-ItemProperty -LiteralPath $recovery -Name Phase -Value 'shortcuts'
    Write-RetireLog 'Retired.'
    return 0
}

if ($MyInvocation.InvocationName -ne '.') {
    try {
        Set-Content -LiteralPath (Join-Path $PSScriptRoot 'identity-retire.started') -Value 'started'
        if (-not (Test-Identity $AppId) -or -not (Test-Identity $LegacyId) -or $AppId -eq $LegacyId) {
            throw 'Invalid identities'
        }
        $application = Join-Path $env:LOCALAPPDATA $AppId
        Assert-PlainPath $application
        New-Item -ItemType Directory -Path $application -Force | Out-Null
        $code = [int](Invoke-Retirement | Select-Object -Last 1)
        if ($code -eq 0) { Set-Content -LiteralPath (Join-Path $PSScriptRoot 'identity-retire.ready') -Value 'ready' }
        exit $code
    }
    catch {
        if ($application -and (Test-Path -LiteralPath $application)) { Write-RetireLog $_.Exception.Message }
        exit 1
    }
}
