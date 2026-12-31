$ErrorActionPreference = 'Stop'
# Both release and PR builds use the same compiler. Digest from the NSIS 3.13 winget manifest.
$sha256 = 'db9a1038bbc0e53fef24f423fd609979bd578e942f1be1198db186d1c42652a3'
$setup = Join-Path $env:RUNNER_TEMP 'nsis-3.13.exe'
$url = 'https://downloads.sourceforge.net/project/nsis/NSIS%203/3.13/nsis-3.13-setup.exe'
curl.exe --fail --silent --show-error --location --retry 5 --retry-all-errors --output $setup $url
if ($LASTEXITCODE -or (Get-FileHash -LiteralPath $setup).Hash -ne $sha256) { throw 'NSIS compiler download failed verification' }
$process = Start-Process $setup -ArgumentList '/S' -Wait -PassThru
if ($process.ExitCode) { throw "NSIS setup exited with $($process.ExitCode)" }
$compiler = Join-Path ${env:ProgramFiles(x86)} 'NSIS\makensis.exe'
if ((& $compiler /VERSION) -ne 'v3.13') { throw 'Expected NSIS 3.13' }
"METAWORK_MAKENSIS=$compiler" >> $env:GITHUB_ENV
