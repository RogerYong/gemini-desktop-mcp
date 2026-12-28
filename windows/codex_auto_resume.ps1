param(
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$PassArgs
)
$ErrorActionPreference = 'Stop'
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$src = Join-Path $dir 'codex_auto_resume.cs'
$exe = Join-Path $dir 'codex_auto_resume.exe'
if (-not (Test-Path $exe) -or ((Get-Item $src).LastWriteTime -gt (Get-Item $exe).LastWriteTime)) {
    $csc = 'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    $wpf = 'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\WPF'
    & $csc /nologo /codepage:65001 /target:exe /out:$exe `
        /r:"$wpf\UIAutomationClient.dll" `
        /r:"$wpf\UIAutomationTypes.dll" `
        /r:"$wpf\WindowsBase.dll" `
        $src
    if ($LASTEXITCODE -ne 0) { throw "编译 codex_auto_resume.cs 失败" }
}
& $exe @PassArgs
