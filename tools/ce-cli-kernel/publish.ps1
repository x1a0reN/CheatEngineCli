# ce-cli-kernel 发布脚本：构建桥接 DLL + CE CLI 驱动桥接版，并发布到 release\ce-cli-k
# 用法：
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\publish.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\publish.ps1 -SkipBuild
param(
    [switch]$SkipBuild,
    [switch]$SkipBridge
)
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSCommandPath
$ceRoot = Join-Path (Split-Path -Parent $root) 'CheatEngineCli'
$engineRepo = Join-Path $ceRoot 'engine'
$engineDir = Join-Path $engineRepo 'Cheat Engine'
$lazbuild = Join-Path $ceRoot 'toolchain\Lazarus\lazbuild.exe'
$lazarusDir = Join-Path $ceRoot 'toolchain\Lazarus'
$pcp = Join-Path $ceRoot 'toolchain\lazarus-config'
$bridgeRoot = Join-Path (Split-Path -Parent $root) 'ce-driver-bridge'
$bridgeDll = Join-Path $bridgeRoot 'bin\ce-driver-bridge.dll'
$builtExe = Join-Path $engineDir 'bin\ce-cli-k.exe'
$releaseDir = Join-Path $root 'release\ce-cli-k'

function Get-Sha256([string]$Path) {
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

Write-Host '[1/5] 检查分支'
$branch = (& git -C $engineRepo branch --show-current).Trim()
if ($branch -ne 'ce-cli-kernel') {
    Write-Warning "engine 当前分支是 '$branch'，不是 'ce-cli-kernel'；r3 原版分支必须保持不动。"
    Write-Warning "切换命令：git -C '$engineRepo' checkout ce-cli-kernel"
    if (-not $SkipBuild) { throw '构建前请先切换到 ce-cli-kernel 分支（或加 -SkipBuild 只发布）' }
}

if (-not $SkipBridge) {
    Write-Host '[2/5] 构建 ce-driver-bridge.dll'
    & cmd /c "`"$(Join-Path $bridgeRoot 'build.bat')`"" | ForEach-Object { Write-Host "  $_" }
    if (-not (Test-Path -LiteralPath $bridgeDll)) { throw '桥接 DLL 构建失败' }
} else {
    Write-Host '[2/5] 跳过桥接 DLL 构建'
    if (-not (Test-Path -LiteralPath $bridgeDll)) { throw "缺少 $bridgeDll" }
}

if (-not $SkipBuild) {
    Write-Host '[3/5] 构建 CE CLI（ce-cli-kernel 分支，Release 64-Bit，-dCECLI）'
    if (-not (Test-Path -LiteralPath $lazbuild)) { throw "缺少 $lazbuild" }
    & $lazbuild "--lazarusdir=$lazarusDir" "--pcp=$pcp" '--max-process-count=1' '--build-all' `
        '--build-mode=Release 64-Bit' '--opt=-dlaztrunk -dCECLI' '--no-write-project' `
        (Join-Path $engineDir 'cheatengine.lpi')
    if ($LASTEXITCODE -ne 0) { throw "lazbuild 失败：$LASTEXITCODE" }
} else {
    Write-Host '[3/5] 跳过 CE CLI 构建'
}
if (-not (Test-Path -LiteralPath $builtExe)) { throw "缺少构建产物 $builtExe" }

# 防呆：确认产物确实带桥接单元（避免误把 r3 的 ce-cli.exe 当成 ce-cli-k 发布）。
$exeBytes = [System.IO.File]::ReadAllBytes($builtExe)
$exeText = [System.Text.Encoding]::ASCII.GetString($exeBytes)
if (-not $exeText.Contains('ce-driver-bridge.dll')) {
    throw "构建产物不含桥接单元：$builtExe（请确认在 ce-cli-kernel 分支用 --build-mode='Release 64-Bit' 构建）"
}

Write-Host '[4/5] 发布到 release\ce-cli-k'
New-Item -ItemType Directory -Force -Path $releaseDir | Out-Null
# CE CLI 运行时依赖同目录 DLL（lua53-64、libipt-64、vehdebug-x86_64 等），必须整体带上。
$engineBin = Split-Path -Parent $builtExe
$skipNames = @('ce.ps1', 'ce.cmd', 'ce-driver-bridge.log', 'ce-kernel-bridge-unit.log', 'unit.log')
foreach ($item in Get-ChildItem -LiteralPath $engineBin -Recurse -File -Force) {
    if ($item.Name -like '*.dbg') { continue }
    if ($skipNames -contains $item.Name) { continue }
    $relative = $item.FullName.Substring($engineBin.Length + 1)
    $destination = Join-Path $releaseDir $relative
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $destination) | Out-Null
    Copy-Item -LiteralPath $item.FullName -Destination $destination -Force
}
$targetExe = Join-Path $releaseDir 'ce-cli-k.exe'
$stagedR3 = Join-Path $releaseDir 'ce-cli.exe'
if (Test-Path -LiteralPath $stagedR3) { Remove-Item -LiteralPath $stagedR3 -Force }
if (-not (Test-Path -LiteralPath $targetExe)) { Copy-Item -LiteralPath $builtExe -Destination $targetExe -Force }
Copy-Item -LiteralPath $bridgeDll -Destination (Join-Path $releaseDir 'ce-driver-bridge.dll') -Force
Copy-Item -LiteralPath (Join-Path $root 'ce-k.ps1') -Destination $releaseDir -Force

$commit = (& git -C $engineRepo rev-parse HEAD).Trim()
$manifest = [ordered]@{
    format    = 'ce-cli-kernel-manifest-v1'
    variant   = 'ce-cli-k (driver bridge)'
    branch    = 'ce-cli-kernel'
    commit    = $commit
    upstream  = 'ec45d5f47f92a239ba0bf51ec5d04a7509c3fd37'
    builtAt   = [DateTimeOffset]::UtcNow.ToString('o')
    files     = @(
        [ordered]@{ path = 'ce-cli-k.exe'; sha256 = (Get-Sha256 $targetExe); size = (Get-Item $targetExe).Length }
        [ordered]@{ path = 'ce-driver-bridge.dll'; sha256 = (Get-Sha256 (Join-Path $releaseDir 'ce-driver-bridge.dll')); size = (Get-Item (Join-Path $releaseDir 'ce-driver-bridge.dll')).Length }
    )
}
[System.IO.File]::WriteAllText((Join-Path $releaseDir 'release-manifest.json'),
    ($manifest | ConvertTo-Json -Depth 8), [System.Text.UTF8Encoding]::new($false))

Write-Host '[5/5] 完成'
Write-Host ("  exe      : {0} ({1:N1} MB)" -f $targetExe, ((Get-Item $targetExe).Length / 1MB))
Write-Host ("  bridge   : {0}" -f (Join-Path $releaseDir 'ce-driver-bridge.dll'))
Write-Host ("  manifest : {0}" -f (Join-Path $releaseDir 'release-manifest.json'))
Write-Host ("  sha256   : {0}" -f (Get-Sha256 $targetExe))
