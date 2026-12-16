#requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('r3','kernel')][string]$Variant,
    [Parameter(Mandatory)][string]$ToolchainRoot,
    [Parameter(Mandatory)][string]$RuntimeRoot,
    [string]$BuildRoot = (Join-Path ([Environment]::GetFolderPath('UserProfile')) 'AppData\LocalLow\LiqiuBuild\CeCliResources'),
    [string]$BaselineExe,
    [string]$BridgeDll,
    [string]$PublishRoot
)
$ErrorActionPreference = 'Stop'
$sourceRoot = Split-Path -Parent $PSScriptRoot
$variantRoot = Join-Path $sourceRoot $Variant
$sourceEngine = Join-Path $variantRoot 'engine'
$work = Join-Path ([IO.Path]::GetFullPath($BuildRoot)) $Variant
if ($work.StartsWith($sourceRoot.TrimEnd('\')+'\', [StringComparison]::OrdinalIgnoreCase)) {
    throw '[prepare] BuildRoot must be outside the source repository'
}
$workEngine = Join-Path $work 'engine'
$engine = Join-Path $workEngine 'Cheat Engine'
$lazarus = Join-Path ([IO.Path]::GetFullPath($ToolchainRoot)) 'Lazarus'
$lazbuild = Join-Path $lazarus 'lazbuild.exe'
$fpcres = Join-Path $lazarus 'fpc\3.2.2\bin\x86_64-win64\fpcres.exe'
$config = Join-Path $work 'lazarus-config'
$runtime = [IO.Path]::GetFullPath($RuntimeRoot)
if (-not $BaselineExe) { $BaselineExe = Join-Path $runtime 'ce-cli.baseline.exe' }
$baselineHash = (Get-FileHash -LiteralPath $BaselineExe).Hash
$exeName = if ($Variant -eq 'kernel') { 'ce-cli-k.exe' } else { 'ce-cli.exe' }
$publishName = if ($Variant -eq 'kernel') { 'ce-cli-k.exe' } else { 'ce-cli.exe' }
if (-not $PublishRoot) {
    $PublishRoot = if ($Variant -eq 'kernel') { Join-Path (Split-Path -Parent $runtime) 'ce-cli-k' } else { $runtime }
}
$publish = [IO.Path]::GetFullPath($PublishRoot)
$output = Join-Path $publish $publishName
if ([IO.Path]::GetFullPath($BaselineExe) -eq [IO.Path]::GetFullPath($output)) {
    throw '[prepare] BaselineExe must be separate from the published executable; preserve it as ce-cli.baseline.exe'
}
$layoutRoot = [IO.Path]::GetFullPath($BuildRoot)
$privateBin = Join-Path $layoutRoot 'resource-toolchain'
$privateCompiler = Join-Path $privateBin 'ppcx64.exe'
$resourceCompiler = Join-Path $privateBin 'ResourceCompiler.exe'
foreach ($required in @($lazbuild, $fpcres, (Join-Path $runtime 'lua53-64.dll'),
    (Join-Path $runtime 'cli\commands.lua'), (Join-Path $sourceEngine 'Cheat Engine\cecli-app.res'))) {
    if (-not (Test-Path -LiteralPath $required -PathType Leaf)) { throw "[prepare] Missing input: $required" }
}
if ($Variant -eq 'kernel' -and (-not $BridgeDll -or -not (Test-Path -LiteralPath $BridgeDll -PathType Leaf))) {
    throw '[prepare] kernel requires -BridgeDll pointing to the existing paired ce-driver-bridge.dll'
}
& python -X utf8 -B (Join-Path $PSScriptRoot 'prepare_resource_toolchain.py') --toolchain $ToolchainRoot --work $layoutRoot
if ($LASTEXITCODE -ne 0) { throw '[prepare] Private resource-layout compiler failed' }
[IO.Directory]::CreateDirectory($config) | Out-Null
# 在独立构建目录生成中间文件，保留正本和所有已有目录；不使用 /MIR 或删除。
& robocopy $sourceEngine $workEngine /E /XD bin lib obj build backup .git /XF '*.o' '*.ppu' '*.compiled' '*.dbg' /NFL /NDL /NJH /NJS /NP | Out-Null
if ($LASTEXITCODE -ge 8) { throw "[prepare] Source copy failed: robocopy=$LASTEXITCODE" }
$copiedSources = @(foreach ($file in Get-ChildItem -LiteralPath $sourceEngine -Recurse -File) {
    $relative = [IO.Path]::GetRelativePath($sourceEngine, $file.FullName)
    if ($relative -match '(^|[\\/])(bin|lib|obj|build|backup|\.git)([\\/]|$)' -or $file.Extension -in '.o','.ppu','.compiled','.dbg') { continue }
    $sourceHash = (Get-FileHash -LiteralPath $file.FullName).Hash
    if ((Get-FileHash -LiteralPath (Join-Path $workEngine $relative)).Hash -ne $sourceHash) {
        throw "[prepare] Source copy hash mismatch: $relative"
    }
    [ordered]@{ path = $relative.Replace('\','/'); sha256 = $sourceHash }
})
[IO.File]::WriteAllText((Join-Path $work 'source-inputs.json'), ($copiedSources | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
[IO.Directory]::CreateDirectory((Join-Path $engine 'bin')) | Out-Null
[IO.Directory]::CreateDirectory((Join-Path $engine 'lib\x86_64-win64')) | Out-Null
# 使用调用方指定的工具链，源码位置不再依赖机器 ceCliRoot 或旧嵌套仓库。
$escapedLazarus = [Security.SecurityElement]::Escape($lazarus)
$escapedConfig = [Security.SecurityElement]::Escape($config)
$configXml = @"
<?xml version="1.0"?>
<CONFIG><EnvironmentOptions><Version Value="110" Lazarus="4.8"/>
<LazarusDirectory Value="$escapedLazarus"/>
<CompilerFilename Value="`$(Lazarusdir)\fpc\3.2.2\bin\x86_64-win64\fpc.exe"/>
<FPCSourceDirectory Value="`$(LazarusDir)\fpc\`$(FPCVer)\source"/>
<MakeFilename Value="`$(Lazarusdir)\fpc\3.2.2\bin\x86_64-win64\make.exe"/>
<TestBuildDirectory Value="$escapedConfig\"/>
</EnvironmentOptions></CONFIG>
"@
[IO.File]::WriteAllText((Join-Path $config 'environmentoptions.xml'), $configXml, [Text.UTF8Encoding]::new($false))
$buildLog = Join-Path $work 'compile.log'
# 显式使用 FPC 自带 RC 解析器，避免 windres 对含空格路径的参数转发问题。
Push-Location -LiteralPath $engine
try {
    if (Test-Path -LiteralPath (Join-Path $engine 'cecli-app.rc') -PathType Leaf) {
        & $fpcres -of res 'cecli-app.rc' -o 'cecli-app.res'
        if ($LASTEXITCODE -ne 0) { throw "[resource-compile] fpcres cecli-app exit=$LASTEXITCODE" }
    }
    & $fpcres -of res 'cecli-resource.rc' -o 'cecli-resource.res'
    if ($LASTEXITCODE -ne 0) { throw "[resource-compile] fpcres exit=$LASTEXITCODE" }
} finally {
    Pop-Location
}
$compiledAppRes = Join-Path $engine 'cecli-app.res'
Write-Host "[compile] $Variant -> $exeName"
$previousTemp, $previousTmp, $previousPath, $previousPrefix = $env:TEMP, $env:TMP, $env:PATH, $env:CECLI_RSRC_ZERO_PREFIX
try {
    $env:TEMP = $config
    $env:TMP = $config
    $env:PATH = $privateBin + [IO.Path]::PathSeparator + (Join-Path $lazarus 'fpc\3.2.2\bin\x86_64-win64') + [IO.Path]::PathSeparator + $previousPath
    $env:CECLI_RSRC_ZERO_PREFIX = '4096'
    $extraOptions = '-dlaztrunk -dCECLI -FRResourceCompiler'
    & $lazbuild "--lazarusdir=$lazarus" "--pcp=$config" "--compiler=$privateCompiler" '--max-process-count=1' '--build-all' `
        '--build-mode=Release 64-Bit' "--opt=$extraOptions" '--no-write-project' `
        (Join-Path $engine 'cheatengine.lpi') *> $buildLog
    $buildExit = $LASTEXITCODE
} finally {
    $env:TEMP = $previousTemp
    $env:TMP = $previousTmp
    $env:PATH = $previousPath
    $env:CECLI_RSRC_ZERO_PREFIX = $previousPrefix
}
if ($buildExit -ne 0) {
    Get-Content -LiteralPath $buildLog -Tail 55 -Encoding utf8
    throw "[compile] lazbuild exit=$buildExit; log=$buildLog"
}
$builtExe = Join-Path $engine "bin\$exeName"
if (-not (Test-Path -LiteralPath $builtExe)) { throw "[compile] Missing output: $builtExe" }
foreach ($inputFile in $copiedSources) {
    if ((Get-FileHash -LiteralPath (Join-Path $sourceEngine $inputFile.path)).Hash -ne $inputFile.sha256) {
        throw "[verify] Source changed while building; rebuild required: $($inputFile.path)"
    }
}
# 发布前只读检查，不对编译产物做任何二进制重写。
& python -X utf8 -B (Join-Path $PSScriptRoot 'verify_resources.py') inspect --file $builtExe --require-marker --require-zero-prefix
if ($LASTEXITCODE -ne 0) { throw '[verify] Resource validation failed' }
& python -X utf8 (Join-Path $PSScriptRoot 'verify_resources.py') compare --before $BaselineExe --after $builtExe `
    --app-res $compiledAppRes --log (Join-Path $work 'resources.json')
if ($LASTEXITCODE -ne 0) { throw '[verify] Original resources were not preserved' }
if (Test-Path -LiteralPath $output -PathType Leaf) {
    # 发布前与本机上一版按节区比较，日志记录真实差异，不保留另一份历史 EXE。
    & python -X utf8 -B (Join-Path $PSScriptRoot 'verify_resources.py') compare --before $output --after $builtExe `
        --app-res $compiledAppRes --log (Join-Path $work 'previous-output.json')
    if ($LASTEXITCODE -ne 0) { throw '[verify] Previous output resource comparison failed' }
}
[IO.Directory]::CreateDirectory($publish) | Out-Null
if ($publish.TrimEnd('\') -ne $runtime.TrimEnd('\')) {
    # 运行库由明确参数提供；不复制旧 EXE、实验产物、日志或用户会话数据。
    $runtimeFiles = @(Get-ChildItem -LiteralPath $runtime -File | Where-Object { $_.Extension -in '.dll','.lua','.dat','.txt','.fx' })
    foreach ($folder in @('autorun','cli','clibs32','clibs64','include','languages','lua_extra','plugins','scripts','win32','win64')) {
        $folderPath = Join-Path $runtime $folder
        if (Test-Path -LiteralPath $folderPath -PathType Container) {
            $runtimeFiles += @(Get-ChildItem -LiteralPath $folderPath -Recurse -File | Where-Object { $_.Extension -notin '.log','.dbg' })
        }
    }
    foreach ($file in $runtimeFiles) {
        $destination = Join-Path $publish ([IO.Path]::GetRelativePath($runtime, $file.FullName))
        [IO.Directory]::CreateDirectory((Split-Path -Parent $destination)) | Out-Null
        Copy-Item -LiteralPath $file.FullName -Destination $destination -Force
    }
}
if ([IO.Path]::GetFullPath($BaselineExe) -eq [IO.Path]::GetFullPath($output)) {
    throw '[publish] Output must not overwrite the read-only baseline'
}
Copy-Item -LiteralPath $builtExe -Destination $output -Force
if ($Variant -eq 'r3') {
    foreach ($launcher in @('ce.ps1','ce.cmd')) {
        Copy-Item -LiteralPath (Join-Path $variantRoot $launcher) -Destination $publish -Force
    }
}
if ($Variant -eq 'kernel') {
    $publishedBridge = Join-Path $publish 'ce-driver-bridge.dll'
    if ([IO.Path]::GetFullPath($BridgeDll) -ne [IO.Path]::GetFullPath($publishedBridge)) {
        Copy-Item -LiteralPath $BridgeDll -Destination $publishedBridge -Force
    }
    Copy-Item -LiteralPath (Join-Path $variantRoot 'ce-k.ps1') -Destination $publish -Force
}
$publishDocs = Join-Path $publish 'docs'
[IO.Directory]::CreateDirectory($publishDocs) | Out-Null
Copy-Item -Path (Join-Path $variantRoot 'docs\*') -Destination $publishDocs -Recurse -Force
Copy-Item -LiteralPath (Join-Path $variantRoot 'docs\CLI.md'), (Join-Path $variantRoot 'README.md') -Destination $publish -Force
$validationLog = Join-Path $publish "$publishName.validation.json"
& python -X utf8 (Join-Path $PSScriptRoot 'verify_resources.py') compare --before $BaselineExe --after $output --app-res $compiledAppRes --commands --log $validationLog
if ($LASTEXITCODE -ne 0) { throw "[verify] Runtime validation failed: $validationLog" }
if ((Get-FileHash -LiteralPath $BaselineExe).Hash -ne $baselineHash) { throw '[verify] Baseline changed during build' }
$manifest = [ordered]@{
    format = 'ce-cli-source-resource-build-v1'; variant = $Variant
    builtAt = [DateTimeOffset]::UtcNow.ToString('o')
    executable = $publishName; sha256 = (Get-FileHash -LiteralPath $output).Hash
    upstream = 'ec45d5f47f92a239ba0bf51ec5d04a7509c3fd37'
    resource = 'RT_RCDATA/0x7F01/0x0000'; resourceBytes = 256
    resourceZeroPrefixBytes = 4096
    resourceLayout = 'source-COFF packing and private FPC resource-directory RVA'
    resourceToolchain = Get-Content -LiteralPath (Join-Path $privateBin 'toolchain.json') -Raw -Encoding utf8 | ConvertFrom-Json
    runtimeRoot = $runtime; toolchainRoot = [IO.Path]::GetFullPath($ToolchainRoot)
    baselineSha256 = $baselineHash; validationLog = [IO.Path]::GetFileName($validationLog)
    bridgeSha256 = if ($Variant -eq 'kernel') { (Get-FileHash -LiteralPath (Join-Path $publish 'ce-driver-bridge.dll')).Hash } else { $null }
    sourceFiles = @(foreach ($file in @('cheatengine.lpr','cheatengine.lpi','cecli-app.rc','cecli-app.manifest','cecli-app.ico','cecli-app.res','cecli-resource.rc')) {
        @{path=$file; sha256=(Get-FileHash -LiteralPath (Join-Path $engine $file)).Hash}
    })
}
[IO.File]::WriteAllText((Join-Path $publish "$publishName.build.json"), ($manifest | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
Write-Host "[publish] $output"
Write-Host "[publish] SHA256=$($manifest.sha256)"
