param(
    [Parameter(Mandatory)][string]$Target,
    # The installer's app_id: the new installation's folder under LocalAppData.
    [Parameter(Mandatory)][string]$AppId,
    # The identity the Inno-era payloads ran as.
    [Parameter(Mandatory)][string]$InnoAppId
)

$ErrorActionPreference = 'Stop'
# Installers launched from pwsh can inherit its incompatible module search path.
# All migration cmdlets come with the native Windows PowerShell installation.
$env:PSModulePath = "$PSHOME\Modules"
# FILE_ATTRIBUTE_REPARSE_POINT, also readable under constrained language.
$reparsePoint = 0x400
$legacyKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\{D91F0757-EE64-4D3C-9CA0-686FE2C12CF4}_is1'
$recovery = 'HKCU:\Software\Metask\MetaWork\InnoMigration'
$scheme = 'HKCU:\Software\Classes\metawork'
$identity = "HKCU:\Software\Classes\AppUserModelId\$InnoAppId"
$application = Join-Path $env:LOCALAPPDATA $AppId

function Write-MigrationLog($Message) {
    Add-Content -LiteralPath (Join-Path $application 'migration.log') -Value $Message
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
    if ($Value -notmatch '^[A-Za-z]:\\[^:]+$' -or $Value -match '(?:^|\\)\.{1,2}(?:\\|$)|[/*?<>|"\x00-\x1f]') {
        throw 'Invalid Inno installation path'
    }
    $path = $Value.TrimEnd('\')
    if ($path.Length -le 3) { throw 'Invalid volume root' }
    Assert-PlainPath $path
    return $path
}

function Test-LegacyRunning($Root, $Profile) {
    $prefix = $Root.TrimEnd('\') + '\'
    foreach ($process in Get-CimInstance Win32_Process -ErrorAction Stop) {
        if ($process.ExecutablePath -and $process.ExecutablePath.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { return $true }
        if ($process.Name -eq 'msedgewebview2.exe' -and $process.CommandLine -and
            $process.CommandLine.IndexOf($Profile, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
        if ($process.Name -eq 'metawork.exe' -and -not $process.ExecutablePath) {
            throw 'Cannot inspect a running MetaWork process'
        }
    }
    return $false
}

function Copy-ProfileDirectory($Source, $Destination) {
    New-Item -ItemType Directory -Path $Destination | Out-Null
    foreach ($item in Get-ChildItem -LiteralPath $Source -Force) {
        if ($item.Attributes -band $reparsePoint) { throw 'Profile contains a reparse point' }
        $copy = Join-Path $Destination $item.Name
        if ($item.PSIsContainer) {
            Copy-ProfileDirectory $item.FullName $copy
        } else {
            Copy-Item -LiteralPath $item.FullName -Destination $copy -Force
            if ((Get-FileHash -LiteralPath $item.FullName).Hash -ne (Get-FileHash -LiteralPath $copy).Hash) {
                throw 'Profile copy failed verification'
            }
        }
    }
}

function Protect-Profile($Source) {
    $destination = Join-Path $application 'WebView2'
    if ((Test-Path -LiteralPath $destination -PathType Container) -or -not (Test-Path -LiteralPath $Source)) { return }
    Assert-PlainPath $Source
    $temp = Join-Path $application ('migration-' + [guid]::NewGuid())
    try {
        Copy-ProfileDirectory $Source $temp
        Rename-Item -LiteralPath $temp -NewName 'WebView2'
    } finally {
        if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
    }
}

function Get-Shortcuts($HostPath) {
    $desktop = Join-Path ([Environment]::GetFolderPath('DesktopDirectory')) 'MetaWork.lnk'
    $start = Join-Path ([Environment]::GetFolderPath('Programs')) 'MetaWork.lnk'
    $taskbar = Join-Path $env:APPDATA 'Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar'
    $shell = New-Object -ComObject WScript.Shell
    $pins = @()
    if (Test-Path -LiteralPath $taskbar) {
        $pins = @(Get-ChildItem -LiteralPath $taskbar -Filter '*.lnk' -File | Where-Object {
            $shell.CreateShortcut($_.FullName).TargetPath -eq $HostPath
        } | Select-Object -ExpandProperty Name)
    }
    $owned = @($start, $desktop | Where-Object {
        (Test-Path -LiteralPath $_) -and $shell.CreateShortcut($_).TargetPath -eq $HostPath
    })
    return @{ Desktop = ($owned -contains $desktop); Owned = $owned; Pins = $pins }
}

function Remove-EmptyDirectory($Path) {
    Assert-PlainPath $Path
    if ((Test-Path -LiteralPath $Path -PathType Container) -and
        -not (Get-ChildItem -LiteralPath $Path -Force | Select-Object -First 1)) {
        Remove-Item -LiteralPath $Path -Force
    }
}

function Remove-LegacyRenderer($Root) {
    # The released image lists each shipped frontend file and its SHA-256.
    # Preserve additions and modified files, even in a package directory.
    $dist = Join-Path $Root 'resources\frontend\dist'
    $manifest = Join-Path $dist 'asset-manifest.zon'
    Assert-PlainPath $manifest
    if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) { return }
    foreach ($line in Get-Content -LiteralPath $manifest) {
        if ($line -notmatch '\.bundle_path = "([^"]+)".*\.hash = "([a-fA-F0-9]{64})"') { continue }
        $relative = $Matches[1].Replace('/', '\')
        $digest = $Matches[2]
        if ($relative -match '(^|\\)(\.{1,2}|)(\\|$)|[:*?"<>|\x00-\x1f]|[. ](\\|$)') {
            throw 'Invalid path in the legacy frontend inventory'
        }
        $file = Join-Path $dist $relative
        Assert-PlainPath $file
        if ((Test-Path -LiteralPath $file -PathType Leaf) -and (Get-FileHash -LiteralPath $file).Hash -eq $digest) {
            Remove-Item -LiteralPath $file -Force
            $parent = Split-Path -Parent $file
            while ($parent -ne $dist) {
                Remove-EmptyDirectory $parent
                $parent = Split-Path -Parent $parent
            }
        }
    }
    Remove-Item -LiteralPath $manifest -Force
}

function Clear-LegacyRegistration($Root, $Snapshot) {
    $command = Get-ItemProperty -LiteralPath "$scheme\shell\open\command" -ErrorAction SilentlyContinue
    if ($command -and $command.'(default)' -ne ('"' + $Root + '\bin\metawork.exe" "%1"')) {
        throw 'Protocol belongs to another installation'
    }
    $binary = Join-Path $Root 'bin\metawork.exe'
    if ((Test-Path -LiteralPath $binary) -or (Test-Path -LiteralPath (Join-Path $Root 'package-manifest.zon'))) {
        # A broken legacy uninstall has no authoritative list of user files.
        # Require this product's image metadata before touching its remaining binaries.
        $manifest = Join-Path $Root 'package-manifest.zon'
        Assert-PlainPath $manifest
        $metadata = Get-Content -LiteralPath $manifest -Raw
        if ($metadata -notmatch ('\.app_id\s*=\s*"' + [regex]::Escape($InnoAppId) + '"') -or
            $metadata -notmatch '\.executable\s*=\s*"metawork\.exe"') { throw 'Cannot identify legacy payload' }
        Remove-LegacyRenderer $Root
        $readme = Join-Path $Root 'README.txt'
        Assert-PlainPath $readme
        if ((Test-Path -LiteralPath $readme -PathType Leaf) -and
            (Get-Content -LiteralPath $readme -Raw).TrimEnd() -eq 'Windows native-sdk artifact directory. Installer generation is future work.') {
            Remove-Item -LiteralPath $readme -Force
        }
        foreach ($file in @('bin\metawork.exe','bin\WebView2Loader.dll','bin\rg.exe','bin\ripgrep-LICENSE-MIT',
            'assets\icons\app-icon.ico','assets\icons\tray-icon.ico','install\register-file-types.ps1',
            'app-icon.ico','unins000.exe','unins000.dat','unins000.msg','package-manifest.zon')) {
            $path = Join-Path $Root $file
            Assert-PlainPath $path
            if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path -Force }
        }
    }
    foreach ($relative in @('resources\frontend\dist', 'resources\frontend', 'resources', 'assets\icons', 'assets', 'install', 'bin')) {
        Remove-EmptyDirectory (Join-Path $Root $relative)
    }
    Remove-EmptyDirectory $Root
    foreach ($key in @($scheme, $identity)) {
        if (Test-Path -LiteralPath $key) { Remove-Item -LiteralPath $key -Recurse -Force }
    }
    foreach ($link in $Snapshot.Owned) {
        if (Test-Path -LiteralPath $link) { Remove-Item -LiteralPath $link -Force }
    }
    if (Test-Path -LiteralPath $legacyKey) { Remove-Item -LiteralPath $legacyKey -Recurse -Force }
    foreach ($path in @($legacyKey, $scheme, (Join-Path $Root 'bin\metawork.exe')) + @($Snapshot.Owned)) {
        if ($path -and (Test-Path -LiteralPath $path)) { throw "Legacy entry remains: $path" }
    }
}

function Invoke-Migration {
    $legacy = Get-ItemProperty -LiteralPath $legacyKey -ErrorAction SilentlyContinue
    $registered = $legacy.InstallLocation
    if (-not $legacy) {
        $saved = Get-ItemProperty -LiteralPath $recovery
        if ($saved.Phase -ne 'cleaning') { throw 'No pending Inno cleanup' }
        $registered = $saved.LegacyRoot
    }
    if (-not $registered) { $registered = $legacy.'Inno Setup: App Path' }
    $root = Resolve-InstallRoot $registered
    if ($legacy.'Inno Setup: App Path' -and $root -ne (Resolve-InstallRoot $legacy.'Inno Setup: App Path')) {
        throw 'Inno registration paths disagree'
    }
    $exe = Join-Path $root 'bin\metawork.exe'
    $profile = "$exe.WebView2"
    Assert-PlainPath $application
    New-Item -ItemType Directory -Path $application -Force | Out-Null
    if (Test-LegacyRunning $root $profile) { return 2 }
    $uninstaller = Join-Path $root 'unins000.exe'
    Assert-PlainPath $uninstaller
    $hasUninstaller = $legacy -and (Test-Path -LiteralPath $uninstaller -PathType Leaf)
    try {
        $links = Get-Shortcuts $exe
    } catch {
        if (-not $hasUninstaller) {
            throw 'Cannot identify legacy shortcuts without Shell COM or the Inno uninstaller. Restore either and retry.'
        }
        Write-MigrationLog 'Shell COM unavailable; skipping legacy shortcut snapshot and repair.'
        $links = $null
        if (Test-Path -LiteralPath "$recovery\Pins") { Remove-Item -LiteralPath "$recovery\Pins" -Recurse -Force }
        if (Test-Path -LiteralPath $recovery) { Remove-ItemProperty -LiteralPath $recovery -Name Desktop -ErrorAction SilentlyContinue }
    }
    Protect-Profile $profile
    if (Test-LegacyRunning $root $profile) { return 2 }
    if (-not (Test-Path $recovery)) { New-Item -Path $recovery -Force | Out-Null }
    New-ItemProperty $recovery -Name Target -Value $Target -PropertyType String -Force | Out-Null
    if ($links.Desktop) { New-ItemProperty $recovery -Name Desktop -Value 1 -PropertyType DWord -Force | Out-Null }
    foreach ($pin in $links.Pins) {
        if (-not (Test-Path "$recovery\Pins")) { New-Item "$recovery\Pins" | Out-Null }
        New-ItemProperty "$recovery\Pins" -Name $pin -Value 1 -PropertyType DWord -Force | Out-Null
    }
    New-ItemProperty $recovery -Name LegacyRoot -Value $root -PropertyType String -Force | Out-Null
    New-ItemProperty $recovery -Name Phase -Value 'cleaning' -PropertyType String -Force | Out-Null
    if ($hasUninstaller) {
        Assert-PlainPath $uninstaller
        $signature = Get-AuthenticodeSignature -LiteralPath $uninstaller
        if ($signature.Status -eq 'Valid') {
            $p = Start-Process -FilePath $uninstaller -ArgumentList '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART' -Wait -PassThru
            Write-MigrationLog "Inno process tree exited; initial exit code $($p.ExitCode)."
            if ($null -eq $links -and $p.ExitCode -ne 0) {
                throw 'Inno failed to clean up legacy shortcuts while Shell COM was unavailable.'
            }
        } elseif ($null -eq $links) {
            throw 'Shell COM is unavailable and the Inno uninstaller signature is invalid. Restore either and retry.'
        } else {
            Write-MigrationLog 'Invalid legacy uninstaller signature; using registered payload cleanup.'
        }
    }
    Clear-LegacyRegistration $root $links
    Set-ItemProperty $recovery -Name Phase -Value 'shortcuts'
    Set-Content -LiteralPath (Join-Path $PSScriptRoot 'migration.ready') -Value 'ready'
    return 0
}

if ($MyInvocation.InvocationName -ne '.') {
    try {
        Set-Content -LiteralPath (Join-Path $PSScriptRoot 'migration.started') -Value 'started'
        foreach ($id in @($AppId, $InnoAppId)) {
            if ($id -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]{0,127}$' -or $id -match '\.\.') { throw 'Invalid identity' }
        }
        exit (Invoke-Migration)
    }
    catch {
        if (Test-Path -LiteralPath $application) { Write-MigrationLog $_.Exception.Message }
        exit 1
    }
}
