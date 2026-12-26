$ErrorActionPreference = "Stop"

$scriptDir = $PSScriptRoot
$srcPath = Join-Path $scriptDir "gemini_auto_allow.cs"
$binPath = Join-Path $scriptDir "gemini_auto_allow.exe"

if (-not (Test-Path -LiteralPath $srcPath)) {
    throw "Source file not found: $srcPath"
}

$needBuild = $true
if (Test-Path -LiteralPath $binPath) {
    $srcTime = (Get-Item -LiteralPath $srcPath).LastWriteTimeUtc
    $binTime = (Get-Item -LiteralPath $binPath).LastWriteTimeUtc
    if ($binTime -ge $srcTime) {
        $needBuild = $false
    }
}

if ($needBuild) {
    $frameworkDir = Join-Path $env:WINDIR "Microsoft.NET\Framework64\v4.0.30319"
    if (-not (Test-Path -LiteralPath (Join-Path $frameworkDir "csc.exe"))) {
        $frameworkDir = Join-Path $env:WINDIR "Microsoft.NET\Framework\v4.0.30319"
    }
    $cscPath = Join-Path $frameworkDir "csc.exe"
    if (-not (Test-Path -LiteralPath $cscPath)) {
        throw "Built-in csc.exe (.NET Framework 4.x) not found."
    }

    $wpfDir = Join-Path $frameworkDir "WPF"
    $refs = @(
        (Join-Path $wpfDir "UIAutomationClient.dll"),
        (Join-Path $wpfDir "UIAutomationTypes.dll"),
        (Join-Path $wpfDir "WindowsBase.dll")
    )
    foreach ($ref in $refs) {
        if (-not (Test-Path -LiteralPath $ref)) {
            throw "Missing UI Automation assembly: $ref"
        }
    }

    Write-Host "[gemini_auto_allow] Compiling native executable with csc.exe..."
    $cscArgs = @(
        "/nologo",
        "/target:exe",
        "/optimize+",
        "/out:$binPath",
        "/reference:$($refs[0])",
        "/reference:$($refs[1])",
        "/reference:$($refs[2])",
        $srcPath
    )
    & $cscPath @cscArgs
    if ($LASTEXITCODE -ne 0) {
        throw "Compilation failed with exit code: $LASTEXITCODE"
    }
}

& $binPath @args
exit $LASTEXITCODE
