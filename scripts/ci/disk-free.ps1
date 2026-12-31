# Prints the free space in MiB on the volume that holds the workspace: its
# drive on Windows, and elsewhere what df reports a write can use there (on
# macOS's APFS, the free space of the container the volume shares).
$ErrorActionPreference = 'Stop'
$workspace = if ($env:GITHUB_WORKSPACE) { $env:GITHUB_WORKSPACE } else { (Get-Location).Path }
if ([System.Environment]::OSVersion.Platform -eq 'Win32NT') {
  $bytes = ([System.IO.DriveInfo]::new([System.IO.Path]::GetPathRoot($workspace))).AvailableFreeSpace
} else {
  $fields = (df -Pk $workspace | Select-Object -Last 1) -split '\s+'
  $bytes = [long]$fields[3] * 1024
}
[long][math]::Round($bytes / 1MB)
