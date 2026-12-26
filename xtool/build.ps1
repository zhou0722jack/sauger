param([switch]$Head, [switch]$Verify, [string]$Distro = 'Ubuntu-xtool')
$ErrorActionPreference = 'Stop'
if ($Head -and $Verify) { throw 'Choose either -Head or -Verify' }
Push-Location -LiteralPath $PSScriptRoot
try {
    $command = 'exec python3 -B build.py'
    if ($Head) { $command += ' --head' }
    if ($Verify) { $command = 'exec python3 -B verify.py' }
    & wsl.exe -d $Distro --exec bash -lc $command
    if ($LASTEXITCODE -ne 0) { throw "Local xtool command failed ($LASTEXITCODE)" }
} finally {
    Pop-Location
}
