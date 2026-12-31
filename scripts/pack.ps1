param(
    [Parameter(Mandatory = $true)][string]$SourceDir,
    [string]$OutZip
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $SourceDir -PathType Container)) {
    throw "组件目录不存在：$SourceDir"
}

$root = (Resolve-Path -LiteralPath $SourceDir).Path.TrimEnd('\', '/')
if (-not $OutZip) {
    $OutZip = Join-Path (Split-Path $root -Parent) ((Split-Path $root -Leaf) + '.zip')
}

$validManifests = @(
    'sauger.skill.json',
    'sauger.mcp.json',
    'sauger.runtime.json',
    'sauger.toolchain.json',
    'sauger.workspace.json',
    'sauger.agent.json',
    'sauger.bundle.json'
)

# 1. 确认根目录存在唯一合法识别清单
$manifests = @(Get-ChildItem -LiteralPath $root -File -Filter 'sauger.*.json')
if ($manifests.Count -ne 1) {
    throw "根目录必须有且仅有 1 个 sauger.<domain>.json（当前：$($manifests.Count)）"
}
if ($validManifests -notcontains $manifests[0].Name) {
    throw "不支持的组件清单文件名：$($manifests[0].Name)"
}

# 2. 拒绝符号链接 / 重解析点
$allItems = @(Get-ChildItem -LiteralPath $root -Recurse -Force)
foreach ($item in $allItems) {
    if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw "组件目录不允许包含符号链接或挂载点：$($item.FullName)"
    }
}

function Test-IgnoredComponentPath([string]$relPath) {
    $segments = $relPath.Split('/')
    foreach ($seg in $segments) {
        if ($seg -eq '.git' -or $seg -eq '__MACOSX') { return $true }
    }
    $leaf = $segments[$segments.Length - 1]
    if ($leaf -eq '.DS_Store' -or $leaf -eq 'Thumbs.db' -or $leaf.StartsWith('._')) {
        return $true
    }
    return $false
}

# 3. 生成稳定排序（Ordinal）的 checksums.sha256
$checksumPath = Join-Path $root 'checksums.sha256'
if (Test-Path -LiteralPath $checksumPath) {
    Remove-Item -LiteralPath $checksumPath -Force
}

$entries = New-Object System.Collections.Generic.List[object]
foreach ($item in $allItems) {
    if ($item.PSIsContainer) { continue }
    $rel = $item.FullName.Substring($root.Length + 1).Replace('\', '/')
    if ($rel -eq 'checksums.sha256' -or (Test-IgnoredComponentPath $rel)) { continue }
    $entries.Add([PSCustomObject]@{ Rel = $rel; FullName = $item.FullName })
}

$sorted = $entries.ToArray()
[Array]::Sort($sorted, [System.Comparison[object]]{
    param($a, $b)
    return [System.StringComparer]::Ordinal.Compare($a.Rel, $b.Rel)
})

$lines = New-Object System.Collections.Generic.List[string]
foreach ($entry in $sorted) {
    $hash = (Get-FileHash -LiteralPath $entry.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    $lines.Add("$hash  $($entry.Rel)")
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$checksumBody = if ($lines.Count -gt 0) { ($lines -join "`n") + "`n" } else { "" }
[System.IO.File]::WriteAllText($checksumPath, $checksumBody, $utf8NoBom)

# 4. 使用 .NET ZipArchive 显式写入 POSIX 正斜杠路径，排除系统垃圾文件
$outDir = Split-Path -Parent $OutZip
if ($outDir -and -not (Test-Path -LiteralPath $outDir)) {
    New-Item -ItemType Directory -Path $outDir -Force | Out-Null
}
$absOut = if ([System.IO.Path]::IsPathRooted($OutZip)) { $OutZip } else { Join-Path (Get-Location).Path $OutZip }
if (Test-Path -LiteralPath $absOut) {
    Remove-Item -LiteralPath $absOut -Force
}

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$packList = New-Object System.Collections.Generic.List[object]
foreach ($entry in $sorted) { $packList.Add($entry) }
$packList.Add([PSCustomObject]@{ Rel = 'checksums.sha256'; FullName = $checksumPath })
$packArray = $packList.ToArray()
[Array]::Sort($packArray, [System.Comparison[object]]{
    param($a, $b)
    return [System.StringComparer]::Ordinal.Compare($a.Rel, $b.Rel)
})

$fs = [System.IO.File]::Open($absOut, [System.IO.FileMode]::Create)
try {
    $archive = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Create, $false, $utf8NoBom)
    try {
        foreach ($entry in $packArray) {
            $zipEntry = $archive.CreateEntry($entry.Rel, [System.IO.Compression.CompressionLevel]::Optimal)
            $entryStream = $zipEntry.Open()
            try {
                $srcStream = [System.IO.File]::OpenRead($entry.FullName)
                try {
                    $srcStream.CopyTo($entryStream)
                } finally {
                    $srcStream.Dispose()
                }
            } finally {
                $entryStream.Dispose()
            }
        }
    } finally {
        $archive.Dispose()
    }
} finally {
    $fs.Dispose()
}

$zipHash = (Get-FileHash -LiteralPath $absOut -Algorithm SHA256).Hash.ToLowerInvariant()
Write-Output "打包完成: $absOut"
Write-Output "SHA256:   $zipHash"
