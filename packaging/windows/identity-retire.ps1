# Transition T2 (docs/transition-compatibility.md): the worker
# identity-retire.nsh runs to retire the installation an installer of the
# retired identity left, before the release-identity installer installs. The
# NSIS module holds the removal condition and what goes with it; this file
# goes with it. Windows PowerShell reads this file in the system code page:
# keep it ASCII.
#
# Exit codes: 0 retired (or nothing to retire), 2 the old installation is
# running, 1 anything else. A run that stops partway leaves a recovery record
# the next run resumes.
#
# Files are removed, and processes looked for, only in a folder shown to hold
# the retired identity's image: its app\native-install.json says so, and no
# image beside it names another app. A registration whose folder cannot be
# shown to be ours loses only the registration: its uninstall entry, its
# notification registration and its shortcuts that start something there.
# Shared entries (the URL scheme, the Start menu shortcut) are removed only
# while they still point into that folder.
param(
    [Parameter(Mandatory)][string]$AppId,
    [Parameter(Mandatory)][string]$LegacyId,
    # The organization the code signing certificate names (MW_PUBLISHER).
    [Parameter(Mandatory)][string]$Publisher
)

$ErrorActionPreference = 'Stop'
# A process started from PowerShell 7 hands down 7's module path, where 7's
# Microsoft.PowerShell.Utility shadows this one's and loses the commands
# Windows PowerShell defines in script, Get-FileHash among them. The
# installer starts this script without it; this is the second line of
# defence. The functions below also avoid module-defined commands where .NET
# does the same: hashes and the process list.
$env:PSModulePath = "$PSHOME\Modules"
Add-Type -AssemblyName System.Management
# FILE_ATTRIBUTE_REPARSE_POINT, also readable under constrained language.
$reparsePoint = 0x400
$uninstallRoot = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall'
$recovery = 'HKCU:\Software\Metask\MetaWork\IdentityMigration'
# The Inno migration's record. The old uninstaller's POSTUNINSTALL deletes it.
$innoRecovery = 'HKCU:\Software\Metask\MetaWork\InnoMigration'
$tempPrefix = '.identity-retire-'
# What the Native SDK keeps beside the install image (windows_nsis.zig).
$imageFolders = @('app.next', 'app.prev', 'app')
$transientFiles = @('.native-switch', '.native-update-result', '.native-update-feed.json',
    '.native-update.zip', '.native-setup.zip', '.native-write-probe')
# What Chromium, and so WebView2, keeps in its user data folder (EBWebView)
# and in each profile folder there only to save work, and rebuilds when it is
# missing: the HTTP cache, compiled scripts, GPU shaders and pipelines, the
# component updater's downloads and crash reports. None holds what a page
# stored or the user set, and together they are nearly all of a used profile
# (701 of 726 MB and 11,444 of 11,717 files in one 0.3.x profile), so the
# profile copy leaves them out. A folder not known to be such a cache is
# copied: Service Worker, whose CacheStorage is what pages kept with the Cache
# API; blob_storage; the data components install (Subresource Filter and the
# like); and anything Chromium adds later.
$webViewCaches = @(
    'Cache',                                                # HTTP cache
    'Code Cache',                                           # V8's compiled scripts
    'GPUCache',                                             # compiled GPU programs, per profile
    'DawnCache', 'DawnGraphiteCache', 'DawnWebGPUCache',    # Dawn pipelines, per profile
    'GrShaderCache', 'ShaderCache', 'GraphiteDawnCache', 'GPUPersistentCache', # shaders, browser-wide
    'component_crx_cache', 'extensions_crx_cache',          # the component updater's downloads
    'Crashpad'                                              # crash reports
)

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

# The registered folder, in the one spelling the prefix checks on processes
# and shortcuts compare: absolute, no short (8.3) names, no doubled
# separators, no name ending in a dot or space (Windows drops them), and
# unchanged by Windows' own normalization.
function Resolve-InstallRoot($Value) {
    if ($Value -isnot [string] -or $Value -notmatch '^[A-Za-z]:\\[^:]+$' -or
        $Value -match '(?:^|\\)\.{1,2}(?:\\|$)|\\\\|~[0-9]|[. ](?:\\|$)|[/*?<>|"\x00-\x1f]') {
        throw 'Invalid registered installation path'
    }
    $path = $Value.TrimEnd('\')
    if ($path.Length -le 3) { throw 'Invalid volume root' }
    if ([IO.Path]::GetFullPath($path) -cne $path) { throw 'The registered installation path is not in its full form' }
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

# Whether an image folder in <Root> names another app, as the Native SDK
# judges whose folder it is.
function Test-ForeignImage($Root) {
    foreach ($folder in $imageFolders) {
        $other = Read-ImageConfig (Join-Path $Root $folder)
        if ($other -and $other.bundle_id -cne $LegacyId) { return $true }
    }
    return $false
}

# The retired identity's install configuration of the image in <Root>\app, or
# $null when the folder cannot be shown to hold that image: no image, an
# unreadable or invalid configuration, another identity, or a staged or
# previous image of another app. Only a configuration returned here makes the
# folder ours to look for processes in and remove files from.
function Read-InstallConfig($Root) {
    $config = Read-ImageConfig (Join-Path $Root 'app')
    if (-not $config -or $config.format -ne 1 -or $config.bundle_id -cne $LegacyId) { return $null }
    if (-not (Test-PlainName $config.name) -or $config.name -match '\.exe$') { return $null }
    foreach ($entry in @($config.registry_cleanup)) {
        if ($null -eq $entry) { continue }
        if (-not (Test-ClassesKey $entry.key)) { return $null }
        if ($null -ne $entry.name -and $entry.name -isnot [string]) { return $null }
    }
    if (Test-ForeignImage $Root) { return $null }
    return $config
}

# Win32_Process through .NET rather than the CimCmdlets module.
function Get-ProcessList([string]$Condition) {
    $query = 'SELECT ProcessId, Name, ExecutablePath, CommandLine, SessionId FROM Win32_Process'
    if ($Condition) { $query += " WHERE $Condition" }
    $searcher = New-Object System.Management.ManagementObjectSearcher $query
    try {
        return @($searcher.Get())
    } finally {
        $searcher.Dispose()
    }
}

# SHA-256 through .NET rather than Get-FileHash, which Windows PowerShell
# defines in script (see PSModulePath above).
function Get-FileSha256($Path) {
    $stream = [IO.File]::OpenRead($Path)
    try {
        $sha256 = [Security.Cryptography.SHA256]::Create()
        try {
            return [BitConverter]::ToString($sha256.ComputeHash($stream)).Replace('-', '')
        } finally {
            $sha256.Dispose()
        }
    } finally {
        $stream.Dispose()
    }
}

function Test-RunningUnder($Root) {
    $prefix = $Root + '\'
    $session = [Diagnostics.Process]::GetCurrentProcess().SessionId
    foreach ($process in Get-ProcessList) {
        if ($process.ExecutablePath -and $process.ExecutablePath.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { return $true }
        # Another user's processes are not readable, and cannot run from this user's folder.
        if ($process.Name -eq 'metawork.exe' -and -not $process.ExecutablePath -and $process.SessionId -eq $session) {
            throw 'Cannot inspect a running MetaWork process'
        }
    }
    return $false
}

# Whether a command line names a path, ignoring case. The comparison is
# passed as the enum: Windows PowerShell binds IndexOf(string, 'Ordinal...')
# to IndexOf(string, int) and throws.
function Test-CommandLineNames($CommandLine, $Path) {
    return $CommandLine -is [string] -and $CommandLine.IndexOf($Path, [StringComparison]::OrdinalIgnoreCase) -ge 0
}

function Test-ProfileInUse($Profile) {
    foreach ($process in Get-ProcessList "Name = 'msedgewebview2.exe'") {
        if (Test-CommandLineNames $process.CommandLine $Profile) { return $true }
    }
    return $false
}

# Whether a registered open command still starts something in <Root>; the
# Native SDK writes it as "<launcher>" "%1".
function Test-CommandUnderRoot($Command, $Root) {
    return $Command -is [string] -and $Command.StartsWith('"' + $Root + '\', [StringComparison]::OrdinalIgnoreCase)
}

# Whether the shortcut at $Link starts something in <Root>: $true, $false, or
# $null when Shell COM cannot tell. Only the target is judged. A shortcut is
# removed, never followed, and a desktop that OneDrive keeps marks its files
# as reparse points.
function Test-OwnedShortcut($Link, $Root) {
    if ($Link -isnot [string] -or $Link -notmatch '^[A-Za-z]:\\' -or -not $Link.EndsWith('.lnk', [StringComparison]::OrdinalIgnoreCase) -or
        -not (Test-Path -LiteralPath $Link -PathType Leaf)) {
        return $false
    }
    try {
        $target = (New-Object -ComObject WScript.Shell).CreateShortcut($Link).TargetPath
    } catch {
        return $null
    }
    return [bool]($target -and $target.StartsWith($Root + '\', [StringComparison]::OrdinalIgnoreCase))
}

function Remove-OwnedShortcut($Link, $Root) {
    $owned = Test-OwnedShortcut $Link $Root
    if ($owned) {
        Remove-Item -LiteralPath $Link -Force
    } elseif ($null -eq $owned) {
        Write-RetireLog "Shell COM unavailable; $Link is left."
    } elseif ($Link -is [string] -and (Test-Path -LiteralPath $Link)) {
        Write-RetireLog "$Link starts something outside $Root; it is left."
    }
}

# Whether a folder, by its path below the WebView2 folder, is one of
# $webViewCaches: in the user data folder, or in a profile folder there. A
# deeper folder of the same name is part of what Chromium stores and copied.
function Test-WebViewCache([string]$Relative) {
    return $Relative -match '^EBWebView\\(?:[^\\]+\\)?([^\\]+)$' -and $webViewCaches -contains $Matches[1]
}

# $Skip, when given, is asked about each folder by its path below the folder
# first copied; a folder it names is left out, and its path returned.
function Copy-PlainTree($Source, $Destination, [scriptblock]$Skip, [string]$Relative) {
    New-Item -ItemType Directory -Path $Destination | Out-Null
    foreach ($item in Get-ChildItem -LiteralPath $Source -Force) {
        if ($item.Attributes -band $reparsePoint) { throw "Refusing redirected path: $($item.FullName)" }
        $path = if ($Relative) { "$Relative\$($item.Name)" } else { $item.Name }
        $copy = Join-Path $Destination $item.Name
        if ($item.PSIsContainer) {
            if ($Skip -and (& $Skip $path)) {
                $path
                continue
            }
            Copy-PlainTree $item.FullName $copy $Skip $path
        } else {
            Copy-PlainFile $item.FullName $copy
        }
    }
}

function Copy-PlainFile($Source, $Destination) {
    Copy-Item -LiteralPath $Source -Destination $Destination -Force
    if ((Get-FileSha256 $Source) -ne (Get-FileSha256 $Destination)) {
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

function Remove-RegistryTree($Path) {
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Recurse -Force }
}

# Copies $Source to $Destination only when the destination does not exist:
# into a temporary sibling, verified, then renamed. A folder is copied
# without the folders $Skip names (see Copy-PlainTree). Best effort: the old
# copy stays where it is, and a copy that cannot be made is logged and
# skipped.
function Publish-Copy($Source, $Destination, [scriptblock]$Skip) {
    if ((Test-Path -LiteralPath $Destination) -or -not (Test-Path -LiteralPath $Source)) { return }
    $parent = Split-Path -Parent $Destination
    $temp = Join-Path $parent ($tempPrefix + [guid]::NewGuid())
    try {
        Assert-PlainPath $Source
        Assert-PlainPath $parent
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
        $skipped = @()
        if (Test-Path -LiteralPath $Source -PathType Container) {
            $skipped = @(Copy-PlainTree $Source $temp $Skip)
        } else {
            Copy-PlainFile $Source $temp
        }
        Rename-Item -LiteralPath $temp -NewName (Split-Path -Leaf $Destination)
        Write-RetireLog "Copied $Source to $Destination."
        if ($skipped.Count) { Write-RetireLog "Left out of the copy: $($skipped -join ', ')." }
    } catch {
        Write-RetireLog "Not copied ${Source}: $($_.Exception.Message)"
    } finally {
        if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
    }
}

# The temporary copies a run that stopped left beside where Publish-Copy
# would have put them.
function Clear-RetireLeftovers {
    foreach ($dir in @($application, (Join-Path $application 'State'))) {
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
        foreach ($item in @(Get-ChildItem -LiteralPath $dir -Force -Filter "$tempPrefix*")) {
            try {
                if ($item.Attributes -band $reparsePoint) { throw 'it is a reparse point' }
                if ($item.PSIsContainer) { Remove-PlainTree $item.FullName } else { Remove-Item -LiteralPath $item.FullName -Force }
            } catch {
                Write-RetireLog "Left $($item.FullName): $($_.Exception.Message)"
            }
        }
    }
}

# The WebView2 profile, without its caches, and window state the Native SDK
# keeps by bundle id. The app under the new id would otherwise start without
# them. Run once the old installation is gone: the old uninstaller never
# touches this folder, and a run that fails leaves no copy that a later one
# would keep as is.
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
            Publish-Copy $profile (Join-Path $application 'WebView2') { param($Path) Test-WebViewCache $Path }
        }
    }
    Publish-Copy (Join-Path $legacyData 'State\windows.zon') (Join-Path $application 'State\windows.zon')
}

# The desktop shortcut the old installation recorded, when it still starts
# something in <Root>, and, for a folder shown to be ours, the taskbar pins
# that do. The old uninstaller deletes the first; the pins stay behind and
# keep the old AppUserModelID.
function Get-ShortcutSnapshot($Root, $Entry, [switch]$WithPins) {
    $desktop = $null
    $link = $Entry.NativeSdkDesktopShortcut
    if ((Test-OwnedShortcut $link $Root) -and (Test-PlainName (Split-Path -Leaf $link))) {
        $desktop = Split-Path -Leaf $link
    }
    $pins = @()
    $taskbar = Join-Path $env:APPDATA 'Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar'
    if ($WithPins -and (Test-Path -LiteralPath $taskbar)) {
        try {
            $shell = New-Object -ComObject WScript.Shell
            $prefix = $Root + '\'
            $pins = @(Get-ChildItem -LiteralPath $taskbar -Filter '*.lnk' -File | Where-Object {
                $target = $shell.CreateShortcut($_.FullName).TargetPath
                $target -and $target.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
            } | Select-Object -ExpandProperty Name)
        } catch {
            Write-RetireLog "Shell COM unavailable; taskbar pins are not carried over: $($_.Exception.Message)"
        }
    }
    return @{ Desktop = $desktop; Pins = $pins }
}

# The shortcuts POSTINSTALL restores. An earlier record that still waits for
# its shortcuts keeps them: this one only adds.
function Save-Shortcuts($Snapshot) {
    if (-not (Test-Path -LiteralPath $recovery)) { New-Item -Path $recovery -Force | Out-Null }
    if ($Snapshot.Desktop) {
        New-ItemProperty -LiteralPath $recovery -Name DesktopLink -Value $Snapshot.Desktop -PropertyType String -Force | Out-Null
    }
    foreach ($pin in $Snapshot.Pins) {
        if (-not (Test-Path -LiteralPath "$recovery\Pins")) { New-Item -Path "$recovery\Pins" | Out-Null }
        New-ItemProperty -LiteralPath "$recovery\Pins" -Name $pin -Value 1 -PropertyType DWord -Force | Out-Null
    }
}

# Written before anything is removed from a folder shown to be ours: the
# folder a stopped run resumes in, and only such a folder.
function Save-Recovery($Root, $Launcher, $Snapshot) {
    Save-Shortcuts $Snapshot
    New-ItemProperty -LiteralPath $recovery -Name LegacyRoot -Value $Root -PropertyType String -Force | Out-Null
    New-ItemProperty -LiteralPath $recovery -Name Launcher -Value $Launcher -PropertyType String -Force | Out-Null
    New-ItemProperty -LiteralPath $recovery -Name Phase -Value 'cleaning' -PropertyType String -Force | Out-Null
}

# Whether the certificate names $Publisher as its one organization, exactly.
function Test-SignerOrganization($Certificate) {
    if ($Certificate -isnot [System.Security.Cryptography.X509Certificates.X509Certificate2]) { return $false }
    $flags = [System.Security.Cryptography.X509Certificates.X500DistinguishedNameFlags]'UseNewLines, DoNotUseQuotes'
    $organizations = @($Certificate.SubjectName.Decode($flags) -split "`r?`n" | Where-Object { $_.StartsWith('O=') })
    return $organizations.Count -eq 1 -and $organizations[0] -ceq "O=$Publisher"
}

function Test-TrustedUninstaller($Path) {
    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    Write-RetireLog "Legacy uninstaller signature: $($signature.Status), $($signature.SignerCertificate.Subject)"
    return $signature.Status -eq 'Valid' -and (Test-SignerOrganization $signature.SignerCertificate)
}

# Whether to run the old installation's own uninstaller rather than remove
# what it would. It removes the Start menu shortcut and URL scheme without
# asking whose they are now, and deletes the Inno migration's record.
function Test-UseLegacyUninstaller($Root) {
    $uninstaller = Join-Path $Root 'uninstall.exe'
    Assert-PlainPath $uninstaller
    if (-not (Test-Path -LiteralPath $uninstaller -PathType Leaf)) {
        Write-RetireLog 'No legacy uninstaller; removing the installation directly.'
        return $false
    }
    if (Test-Path -LiteralPath "$uninstallRoot\$AppId") {
        Write-RetireLog 'This identity is already installed and shares entries with the old one; removing the installation directly.'
        return $false
    }
    if (Test-Path -LiteralPath $innoRecovery) {
        Write-RetireLog 'An Inno migration is in progress; removing the installation directly.'
        return $false
    }
    if (-not (Test-TrustedUninstaller $uninstaller)) {
        Write-RetireLog 'The legacy uninstaller is not trusted; removing the installation directly.'
        return $false
    }
    return $true
}

# `_?=` runs it in place, so waiting covers the whole removal; it leaves
# uninstall.exe, which Remove-LegacyFiles then deletes.
function Invoke-LegacyUninstaller($Root) {
    $process = Start-Process -FilePath (Join-Path $Root 'uninstall.exe') -ArgumentList "/S _?=$Root" -Wait -PassThru
    Write-RetireLog "Legacy uninstaller exited $($process.ExitCode)."
    if ($process.ExitCode -ne 0) { throw "The legacy uninstaller failed with exit code $($process.ExitCode)" }
}

# One value or key of the image's registry cleanup, as the Native SDK's
# uninstaller removes it, but only while it still belongs to <Root>: a whole
# key unless its open command now starts something elsewhere, or a value only
# while it still holds what the app wrote, and then its key once nothing is
# left in it.
function Remove-Registration($Entry, $Root) {
    $name = $Entry.name
    if ($null -eq $name) {
        $path = "HKCU:\$($Entry.key)"
        if (-not (Test-Path -LiteralPath $path)) { return }
        $command = Get-Item -LiteralPath "$path\shell\open\command" -ErrorAction SilentlyContinue
        if ($command -and -not (Test-CommandUnderRoot $command.GetValue('') $Root)) {
            Write-RetireLog "$($Entry.key) starts something outside $Root; it is left."
            return
        }
        Remove-Item -LiteralPath $path -Recurse -Force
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

# The old installation's registration under HKCU: its shortcuts that still
# start something in <Root>, its Start menu folder once empty, its uninstall
# entry and its notification registration. $Config, given only for a folder
# shown to be ours, adds the registry values its image names. Touches no file
# in <Root>.
function Remove-LegacyRegistration($Root, $Entry, $Config) {
    if ($Entry) {
        foreach ($name in @('NativeSdkShortcut', 'NativeSdkDesktopShortcut')) { Remove-OwnedShortcut $Entry.$name $Root }
        $folder = $Entry.NativeSdkStartMenuFolder
        if ((Test-PlainName $folder) -and -not $folder.StartsWith('>')) {
            try {
                Remove-EmptyDirectory (Join-Path ([Environment]::GetFolderPath('Programs')) $folder)
            } catch {
                Write-RetireLog "Left the Start menu folder ${folder}: $($_.Exception.Message)"
            }
        }
    }
    if ($Config) {
        foreach ($cleanup in @($Config.registry_cleanup)) { if ($null -ne $cleanup) { Remove-Registration $cleanup $Root } }
    }
    Remove-RegistryTree "$uninstallRoot\$LegacyId"
    Remove-RegistryTree "HKCU:\Software\Classes\AppUserModelId\$LegacyId"
}

# The image and the files the Native SDK keeps beside it, in a folder shown
# to be ours, and the folder once nothing else is left in it.
function Remove-LegacyFiles($Root, $Launcher) {
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) { return }
    foreach ($folder in $imageFolders) {
        $image = Join-Path $Root $folder
        Assert-PlainPath $image
        if (Test-Path -LiteralPath $image) { Remove-PlainTree $image }
    }
    $files = $transientFiles + @('uninstall.exe')
    if (Test-PlainName $Launcher) { $files += @("$Launcher.exe", "$Launcher.exe.old") }
    foreach ($file in $files) {
        $path = Join-Path $Root $file
        Assert-PlainPath $path
        if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path -Force }
    }
    Remove-EmptyDirectory $Root
}

# Nothing of ours is left: the uninstall entry, the image, the launcher, and
# the image's whole-key registrations that still start something in <Root>.
function Assert-Retired($Root, $Launcher, $Config) {
    $remaining = @("$uninstallRoot\$LegacyId", (Join-Path $Root 'app'))
    if (Test-PlainName $Launcher) { $remaining += Join-Path $Root "$Launcher.exe" }
    foreach ($path in $remaining) {
        if (Test-Path -LiteralPath $path) { throw "Legacy entry remains: $path" }
    }
    foreach ($cleanup in @($Config.registry_cleanup)) {
        if ($null -eq $cleanup -or $null -ne $cleanup.name) { continue }
        $path = "HKCU:\$($cleanup.key)"
        if (-not (Test-Path -LiteralPath $path)) { continue }
        $command = Get-Item -LiteralPath "$path\shell\open\command" -ErrorAction SilentlyContinue
        if (-not $command -or (Test-CommandUnderRoot $command.GetValue('') $Root)) { throw "Legacy entry remains: $path" }
    }
}

function Complete-Retirement {
    Protect-UserInterfaceState
    if (-not (Test-Path -LiteralPath $recovery)) { New-Item -Path $recovery -Force | Out-Null }
    New-ItemProperty -LiteralPath $recovery -Name Phase -Value 'shortcuts' -PropertyType String -Force | Out-Null
    Write-RetireLog 'Retired.'
}

function Invoke-Retirement {
    Clear-RetireLeftovers
    $entry = Get-ItemProperty -LiteralPath "$uninstallRoot\$LegacyId" -ErrorAction SilentlyContinue
    $saved = Get-ItemProperty -LiteralPath $recovery -ErrorAction SilentlyContinue
    if ($entry) {
        $root = Resolve-InstallRoot $entry.InstallLocation
        Write-RetireLog "Retiring the $LegacyId installation registered in $root."
        $config = Read-InstallConfig $root
        if (-not $config) {
            Write-RetireLog "$root does not hold the $LegacyId image; removing its registration only."
            Save-Shortcuts (Get-ShortcutSnapshot $root $entry)
            Remove-LegacyRegistration $root $entry $null
            if (Test-Path -LiteralPath "$uninstallRoot\$LegacyId") { throw 'Legacy entry remains: its uninstall entry' }
            Complete-Retirement
            return 0
        }
        if (Test-RunningUnder $root) {
            Write-RetireLog 'The installation is running.'
            return 2
        }
        Save-Recovery $root $config.name (Get-ShortcutSnapshot $root $entry -WithPins)
        if (Test-UseLegacyUninstaller $root) { Invoke-LegacyUninstaller $root }
        Remove-LegacyRegistration $root (Get-ItemProperty -LiteralPath "$uninstallRoot\$LegacyId" -ErrorAction SilentlyContinue) $config
    } elseif ($saved -and $saved.Phase -eq 'cleaning') {
        # A folder this script showed to be ours before it started removing.
        # The image may be half gone; another app's image is still refused.
        $root = Resolve-InstallRoot $saved.LegacyRoot
        Write-RetireLog "Resuming the retirement in $root."
        if (Test-ForeignImage $root) { throw 'The folder holds another app' }
        if (Test-RunningUnder $root) {
            Write-RetireLog 'The installation is running.'
            return 2
        }
        $config = Read-InstallConfig $root
        Remove-LegacyRegistration $root $null $config
    } else {
        Write-RetireLog 'No installation to retire.'
        return 0
    }
    $launcher = if ($config) { $config.name } else { $saved.Launcher }
    Remove-LegacyFiles $root $launcher
    Assert-Retired $root $launcher $config
    Complete-Retirement
    return 0
}

if ($MyInvocation.InvocationName -ne '.') {
    try {
        Set-Content -LiteralPath (Join-Path $PSScriptRoot 'identity-retire.started') -Value 'started'
        if (-not (Test-Identity $AppId) -or -not (Test-Identity $LegacyId) -or $AppId -eq $LegacyId -or
            $Publisher.Length -eq 0 -or $Publisher -match '[\x00-\x1f]') {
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
