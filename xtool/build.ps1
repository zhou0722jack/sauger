param([switch]$Head, [switch]$Verify, [switch]$Nyxian, [switch]$LiveProcess, [switch]$Lite, [string]$Distro = 'Ubuntu-xtool',
      [string]$SDKPath, [ValidatePattern('^[0-9]{1,2}\.[0-9]{1,2}(\.[0-9]{1,2})?$')][string]$SDKVersion,
      [switch]$CheckSDK)
$ErrorActionPreference = 'Stop'
if ($Head -and $Verify) { throw 'Choose either -Head or -Verify' }
if ($Lite -and $Nyxian) { throw 'Choose either -Lite or -Nyxian, not both' }
if ($Verify -and ($CheckSDK -or $SDKPath)) { throw 'Use -Verify -SDKVersion 26.5 without -SDKPath or -CheckSDK' }
if (-not $Verify -and ($CheckSDK -or $PSBoundParameters.ContainsKey('SDKPath') -or $SDKVersion) -and
    (-not $SDKPath -or -not $SDKVersion)) { throw 'Supply both -SDKPath and -SDKVersion. No SDK fallback.' }
Push-Location -LiteralPath $PSScriptRoot
try {
    $command = 'exec python3 -B build.py'
    if ($Head) { $command += ' --head' }
    if ($Verify) { $command = 'exec python3 -B verify.py' }
    if ($Lite) { $command += ' --lite' }
    if ($Nyxian) { $command += ' --nyxian' }
    if ($LiveProcess) { $command += ' --live-process' }
    if ($CheckSDK) { $command += ' --check-sdk' }
    if ($SDKVersion) { $command += " --sdk-version $SDKVersion" }
    if ($SDKPath) {
        if ($SDKPath -match '^[a-zA-Z]:[\\/]') {
            $SDKPath = & wsl.exe -d $Distro --exec wslpath -u $SDKPath
            if ($LASTEXITCODE -ne 0) { throw 'Cannot convert Windows SDK path' }
        }
        if (-not $SDKPath.StartsWith('/') -or $SDKPath -match "['\x00-\x1f]" -or $SDKPath.Contains('"')) {
            throw 'Use an absolute SDK path without quotes or control characters'
        }
        $command += " --sdk-path '$SDKPath'"
    }
    & wsl.exe -d $Distro --exec bash -lc $command
    if ($LASTEXITCODE -ne 0) { throw "Local xtool command failed ($LASTEXITCODE)" }
} finally {
    Pop-Location
}
