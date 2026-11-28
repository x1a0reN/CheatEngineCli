$CliArguments = @($args | ForEach-Object { [string]$_ })

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)
try {
    # 驱动桥接版入口：ce-cli-k.exe 启动时自加载 ce-driver-bridge.dll。
    $exe = Join-Path $PSScriptRoot 'ce-cli-k.exe'
    if (-not (Test-Path -LiteralPath $exe)) {
        throw 'ce-cli-k.exe is missing next to this launcher. Run ..\publish.ps1 first.'
    }
    $bridge = Join-Path $PSScriptRoot 'ce-driver-bridge.dll'
    if (-not (Test-Path -LiteralPath $bridge)) {
        throw 'ce-driver-bridge.dll is missing; run ..\publish.ps1 to build and publish the bridge.'
    }

    $info = [System.Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $exe
    $info.Arguments = (@($CliArguments | ForEach-Object {
        $value = [regex]::Replace($_, '(\\*)"', '$1$1\"')
        '"' + [regex]::Replace($value, '(\\+)$', '$1$1') + '"'
    }) -join ' ')
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.RedirectStandardInput = $MyInvocation.ExpectingInput
    $info.StandardOutputEncoding = $OutputEncoding
    $info.StandardErrorEncoding = $OutputEncoding
    $process = [System.Diagnostics.Process]::Start($info)
    try {
        $errors = $process.StandardError.ReadToEndAsync()
        if ($info.RedirectStandardInput) {
            foreach ($line in $input) {
                $bytes = $OutputEncoding.GetBytes([string]$line + "`n")
                $process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
            }
            $process.StandardInput.Close()
        }
        while ($null -ne ($line = $process.StandardOutput.ReadLine())) { Write-Output $line }
        $process.WaitForExit()
        if ($errors.Result) { [Console]::Error.Write($errors.Result) }
        $exitCode = $process.ExitCode
    } finally {
        if (!$process.HasExited) { $process.Kill(); $process.WaitForExit() }
        $process.Dispose()
    }
    exit $exitCode
} catch {
    [ordered]@{ ok = $false; stage = 'Arguments'; error = $_.Exception.Message } |
        ConvertTo-Json -Compress -Depth 8
    exit 1
}
