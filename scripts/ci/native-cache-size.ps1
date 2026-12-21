# Measures the Native compilation cache that ci.yml restores and saves: the
# directories CACHE_PATHS lists, one per line, as the cache step's path does.
# With -ClearAboveMiB it deletes them when they hold more than that. Writes
# mib= and cleared= to GITHUB_OUTPUT and the size in MiB to the pipeline.
# A directory that is not there counts as empty.
param([long]$ClearAboveMiB = 0)
$ErrorActionPreference = 'Stop'

$paths = @(
  $env:CACHE_PATHS -split '\r?\n' |
    ForEach-Object { $_.Trim() } |
    Where-Object { $_ -and (Test-Path -LiteralPath $_) }
)
$bytes = 0
if ($paths.Count -gt 0) {
  $sum = (Get-ChildItem -LiteralPath $paths -Recurse -File -Force | Measure-Object -Property Length -Sum).Sum
  if ($sum) { $bytes = $sum }
}
$mib = [long][math]::Round($bytes / 1MB)
$cleared = $ClearAboveMiB -gt 0 -and $mib -gt $ClearAboveMiB
if ($cleared) {
  Remove-Item -LiteralPath $paths -Recurse -Force
  Write-Host "Over the $ClearAboveMiB MiB limit: cleared."
}

"mib=$mib" >> $env:GITHUB_OUTPUT
"cleared=$(if ($cleared) { 'true' } else { 'false' })" >> $env:GITHUB_OUTPUT
$mib
