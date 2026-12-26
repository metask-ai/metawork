# Use only on a hosted Windows runner. Installs the acceptance build of this
# version (prepare-update-acceptance.mjs), points it at a loopback feed
# server, and checks what the Native SDK updater and MetaWork do with what
# the feed offers: no network, an HTML page, a feed signed with a key the
# build does not trust, a tampered archive, and a good release. With the
# good release it measures T1 (the download starts while the main window is
# hidden), checks that a second launch does not switch versions under the
# running app, measures T3 (how long everything under app\ takes to exit
# after the app is asked to end its session) and checks the launcher's
# switch on the next launch (docs/validation.md).
param([Parameter(Mandatory)][string]$Work)
$ErrorActionPreference = 'Stop'
if ($env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or $env:RUNNER_OS -ne 'Windows') { throw 'Requires a hosted Windows runner' }
function Check($Condition, $Message) { if (-not $Condition) { throw $Message } }

# Every MetaWork this script starts, and what its launcher starts, inherits
# this: the updater checks the loopback feed server below, never production.
$env:NATIVE_SDK_UPDATES_FEED_URL = 'http://127.0.0.1:18765/{channel}/{target}/native-update.json'
$feedUrl = $env:NATIVE_SDK_UPDATES_FEED_URL
$env:METASK_HOME = Join-Path $Work 'metask-home'
$plan = Get-Content -LiteralPath (Join-Path $Work 'acceptance.json') -Raw | ConvertFrom-Json
Check ($plan.port -eq 18765) 'The acceptance builds were prepared for another feed port'
$port = $plan.port
$root = Join-Path $env:LOCALAPPDATA 'Programs\MetaWork'
$data = Join-Path $env:LOCALAPPDATA 'MetaWork\Data'
$logs = Join-Path $env:LOCALAPPDATA 'MetaWork\Logs'
$requests = Join-Path $Work 'feed-requests.jsonl'
# Account, feedback and downloads stay out of reach while the builds run.
$hostsFile = Join-Path $env:WINDIR 'System32\drivers\etc\hosts'
$blockedHosts = @('www.metask-ai.com', 'support.metask-ai.com', 'downloads.metask-ai.com')
Check (-not (Test-Path -LiteralPath $root)) "Expected clean runner: $root"

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
public static class UpdateAcceptanceWindows {
    delegate bool EnumProc(IntPtr window, IntPtr parameter);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc callback, IntPtr parameter);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassNameW(IntPtr window, StringBuilder name, int size);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr window);
    [DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr window, uint message, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] public static extern IntPtr SendMessageTimeoutW(IntPtr window, uint message, IntPtr wParam, IntPtr lParam, uint flags, uint timeout, out IntPtr result);
    // The Native SDK's top-level windows, hidden ones included, of these processes.
    public static IntPtr[] HostWindows(uint[] processIds) {
        var found = new List<IntPtr>();
        var wanted = new HashSet<uint>(processIds);
        EnumWindows((window, parameter) => {
            uint owner;
            GetWindowThreadProcessId(window, out owner);
            var name = new StringBuilder(64);
            GetClassNameW(window, name, name.Capacity);
            if (wanted.Contains(owner) && name.ToString() == "NativeSdkWindowsHost") found.Add(window);
            return true;
        }, IntPtr.Zero);
        return found.ToArray();
    }
}
'@

function Run-Setup($Exe, $Arguments) {
    $process = Start-Process -FilePath $Exe -ArgumentList $Arguments -PassThru -Wait
    Check ($process.ExitCode -eq 0) "$Exe $Arguments returned $($process.ExitCode)"
}
function Wait-For($Condition, $Seconds, $Message) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while (-not $(try { & $Condition } catch { $false })) {
        Check ((Get-Date) -lt $deadline) $Message
        Start-Sleep -Milliseconds 250
    }
}
# Every process running from the current version's folder.
function App-Processes {
    @(Get-CimInstance Win32_Process | Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith("$root\app\", [StringComparison]::OrdinalIgnoreCase) })
}
function Host-Windows {
    $ids = [uint32[]]@(App-Processes | ForEach-Object { [uint32]$_.ProcessId })
    if ($ids.Count -eq 0) { return @() }
    @([UpdateAcceptanceWindows]::HostWindows($ids))
}
function Installed-Version($Folder = 'app') {
    (Get-Content -LiteralPath (Join-Path $root "$Folder\native-install.json") -Raw | ConvertFrom-Json).version
}
function Read-Log($Event) {
    @(Get-ChildItem -LiteralPath $logs -Filter 'ui*.log' -File -ErrorAction SilentlyContinue | ForEach-Object {
        Get-Content -LiteralPath $_.FullName | Where-Object { $_ -match ('"event":"' + [regex]::Escape($Event) + '"') } | ForEach-Object { ($_ | ConvertFrom-Json).fields }
    })
}
function Wait-UpdateState($Condition, $Seconds, $Message) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while (@(Read-Log 'update.state' | Where-Object $Condition).Count -eq 0) {
        if ((Get-Date) -ge $deadline) {
            Write-Host "update.state records: $(Read-Log 'update.state' | ConvertTo-Json -Compress)"
            throw $Message
        }
        Start-Sleep -Milliseconds 250
    }
}
function Feed-Control($Query) {
    Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:$port/control?$Query" | Out-Null
}
function Start-App {
    $launch = Start-Process -FilePath "$root\metawork.exe" -PassThru
    Wait-For { @(Host-Windows).Count -gt 0 } 90 'MetaWork did not open its window'
    $launch
}
# Ends the app's session the way the installer's close hook does (packaging/
# windows/close-running.nsh) and answers how long everything under app\ took
# to exit. An app that does not exit in a minute fails the run.
function Stop-App {
    $windows = @(Host-Windows)
    Check ($windows.Count -gt 0) 'No MetaWork window to end the session of'
    $timer = [Diagnostics.Stopwatch]::StartNew()
    foreach ($window in $windows) {
        $reply = [IntPtr]::Zero
        # WM_QUERYENDSESSION, then WM_ENDSESSION; ENDSESSION_CLOSEAPP, SMTO_ABORTIFHUNG.
        [void][UpdateAcceptanceWindows]::SendMessageTimeoutW($window, 0x0011, [IntPtr]::Zero, [IntPtr]1, 2, 1000, [ref]$reply)
        [void][UpdateAcceptanceWindows]::SendMessageTimeoutW($window, 0x0016, [IntPtr]1, [IntPtr]1, 2, 1000, [ref]$reply)
    }
    try {
        Wait-For { @(App-Processes).Count -eq 0 } 60 'MetaWork did not exit within a minute of ending its session'
    } catch {
        Write-Host "Still running from app\: $(@(App-Processes | ForEach-Object { $_.ExecutablePath }) -join ', ')"
        throw
    }
    $timer.ElapsedMilliseconds
}
function Block-Services {
    $script:hostsBytes = [IO.File]::ReadAllBytes($hostsFile)
    $text = [Text.Encoding]::ASCII.GetString($script:hostsBytes).TrimEnd()
    $entries = ($blockedHosts | ForEach-Object { "0.0.0.0 $_" }) -join "`r`n"
    [IO.File]::WriteAllText($hostsFile, "$text`r`n$entries`r`n", [Text.Encoding]::ASCII)
    ipconfig.exe /flushdns | Out-Null
}
function Restore-Services {
    if ($null -eq $script:hostsBytes) { return }
    [IO.File]::WriteAllBytes($hostsFile, $script:hostsBytes)
    $script:hostsBytes = $null
    ipconfig.exe /flushdns | Out-Null
}
function Reset-Logs {
    Remove-Item -LiteralPath $logs -Recurse -Force -ErrorAction SilentlyContinue
}

$server = $null
try {
    Block-Services
    # Automatic error reports stay off, so no run here reaches the support host.
    New-Item -ItemType Directory "$data\settings" -Force | Out-Null
    [IO.File]::WriteAllText("$data\settings\settings.json", '{"schema":1,"automatic_error_reports":false}')
    $server = Start-Process -FilePath node -ArgumentList @('scripts/test-support/update-feed-server.mjs', "`"$(Join-Path $Work 'served')`"", $port, "`"$requests`"") -PassThru -NoNewWindow
    Wait-For { (Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:$port/control?hold=0") -ne $null } 30 'The feed server did not start'

    Write-Host "Install $($plan.oldVersion)"
    Run-Setup $plan.installer '/S'
    Check ((Installed-Version) -eq $plan.oldVersion) 'The acceptance build installed another version'

    Write-Host 'No feed server: the check fails on the network'
    $env:NATIVE_SDK_UPDATES_FEED_URL = 'http://127.0.0.1:9/{channel}/{target}/native-update.json'
    try {
        Reset-Logs
        Start-App | Out-Null
        Wait-UpdateState { $_.state -eq 'error' -and $_.error -eq 'network' } 60 'No network failure was recorded'
        [void](Stop-App)
    } finally {
        $env:NATIVE_SDK_UPDATES_FEED_URL = $feedUrl
    }

    foreach ($case in @(
        @{ Name = 'An HTML page where the feed belongs'; Control = 'html=1'; Error = 'feed_invalid' },
        @{ Name = 'A feed signed with a key the build does not trust'; Control = 'html=0&feed=untrusted.json'; Error = 'signature_invalid' },
        @{ Name = 'A tampered archive'; Control = 'feed=trusted.json&archive=tampered'; Error = 'archive_digest' }
    )) {
        Write-Host $case.Name
        Feed-Control $case.Control
        Reset-Logs
        Start-App | Out-Null
        Wait-UpdateState ([scriptblock]::Create("`$_.state -eq 'error' -and `$_.error -eq '$($case.Error)'")) 90 "No $($case.Error) failure was recorded"
        Check (-not (Test-Path -LiteralPath "$root\app.next\.native-staged")) "$($case.Name) left a staged version"
        [void](Stop-App)
    }
    Feed-Control 'archive=as-is'

    Write-Host 'T1: the release becomes available while the main window is hidden'
    Feed-Control 'hold=1'
    Reset-Logs
    $before = if (Test-Path -LiteralPath $requests) { @(Get-Content -LiteralPath $requests).Count } else { 0 }
    Start-App | Out-Null
    Wait-For { @(Get-Content -LiteralPath $requests | Select-Object -Skip $before | Where-Object { $_ -match '"feed"' }).Count -gt 0 } 60 'The start-up check did not reach the feed'
    foreach ($window in @(Host-Windows)) { [void][UpdateAcceptanceWindows]::PostMessageW($window, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero) }
    Wait-For { @(Host-Windows | Where-Object { [UpdateAcceptanceWindows]::IsWindowVisible($_) }).Count -eq 0 } 15 'The main window did not hide'
    # The feed answers only now, inside the SDK's 60 s receive timeout.
    Feed-Control 'release=1&hold=0'
    Wait-UpdateState { $_.state -eq 'ready' -and $_.version -eq $plan.newVersion } 120 'T1: the hidden page did not download the release'
    Check (Test-Path -LiteralPath "$root\app.next\.native-staged") 'T1: no complete staged version'
    Check (@(Host-Windows | Where-Object { [UpdateAcceptanceWindows]::IsWindowVisible($_) }).Count -eq 0) 'T1: the window showed itself'
    Write-Host 'T1 passed: the page downloaded the release while its window was hidden'

    Write-Host 'A second launch while the app runs switches nothing'
    $second = Start-Process -FilePath "$root\metawork.exe" -PassThru
    Wait-For { $second.HasExited } 60 'The second launch did not hand over to the running app'
    Check ((Installed-Version) -eq $plan.oldVersion) 'The second launch switched versions under the running app'
    Check (Test-Path -LiteralPath "$root\app.next\.native-staged") 'The second launch dropped the staged version'

    Write-Host 'T3: how long everything under app\ takes to exit'
    $running = @(App-Processes | ForEach-Object { "$($_.ProcessId) $($_.ExecutablePath)" })
    Write-Host "Running from app\: $($running -join '; ')"
    $exitMs = Stop-App
    Write-Host "T3: everything under app\ exited $exitMs ms after the session ended"
    Check ($exitMs -lt 10000) "T3: exiting took $exitMs ms, longer than the launcher's 10 s wait"

    Write-Host "The next launch switches to $($plan.newVersion)"
    Reset-Logs
    Start-App | Out-Null
    Check ((Installed-Version) -eq $plan.newVersion) 'The launcher did not switch to the staged version'
    Check ((Installed-Version 'app.prev') -eq $plan.oldVersion) 'app.prev is not the previous version'
    Check (-not (Test-Path -LiteralPath "$root\app.next")) 'The staged version was left behind'
    Wait-For { @(Read-Log 'update.installed' | Where-Object { $_.from_version -eq $plan.oldVersion -and $_.to_version -eq $plan.newVersion }).Count -eq 1 } 60 'The new version did not record the switch'
    Wait-UpdateState { $_.installed -eq $plan.newVersion } 60 'The new version did not report itself installed'
    [void](Stop-App)

    Run-Setup "$root\uninstall.exe" '/S'
} finally {
    foreach ($process in @(App-Processes)) { Stop-Process -Id $process.ProcessId -Force -ErrorAction SilentlyContinue }
    if ($server -and -not $server.HasExited) { Stop-Process -Id $server.Id -Force -ErrorAction SilentlyContinue }
    Restore-Services
    if (Test-Path -LiteralPath $requests) { Write-Host "Feed requests:"; Get-Content -LiteralPath $requests | Write-Host }
}
