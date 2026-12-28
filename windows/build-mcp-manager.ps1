$ErrorActionPreference = 'Stop'

$Root = $PSScriptRoot
$Source = Join-Path $Root 'mcp_manager.cs'
$Exe = Join-Path $Root 'MCPControl.exe'
$Icon = Join-Path $Root 'mcp_control.ico'
$FrameworkDir = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319'
if (-not (Test-Path (Join-Path $FrameworkDir 'csc.exe'))) {
    $FrameworkDir = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319'
}
$Compiler = Join-Path $FrameworkDir 'csc.exe'
if (-not (Test-Path $Compiler)) { throw "C# compiler not found: $Compiler" }

$References = @(
    (Join-Path $FrameworkDir 'System.Windows.Forms.dll'),
    (Join-Path $FrameworkDir 'System.Drawing.dll'),
    (Join-Path $FrameworkDir 'System.Management.dll'),
    (Join-Path $FrameworkDir 'System.Web.Extensions.dll')
)
foreach ($Reference in $References) {
    if (-not (Test-Path $Reference)) { throw "Missing .NET Framework assembly: $Reference" }
}

$CompilerArgs = @('/nologo', '/target:winexe', '/optimize+', "/out:$Exe", "/win32icon:$Icon")
foreach ($Reference in $References) { $CompilerArgs += "/reference:$Reference" }
$CompilerArgs += $Source
& $Compiler @CompilerArgs
if ($LASTEXITCODE -ne 0) { throw "MCP control panel compilation failed: $LASTEXITCODE" }

$Desktop = [Environment]::GetFolderPath('Desktop')
$ShortcutPath = Join-Path $Desktop 'MCP Status Console.lnk'
$Shell = New-Object -ComObject WScript.Shell
$Shortcut = $Shell.CreateShortcut($ShortcutPath)
$Shortcut.TargetPath = $Exe
$Shortcut.WorkingDirectory = $Root
$Shortcut.IconLocation = "$Icon,0"
$Shortcut.Description = 'Windows MCP stack status and controls'
$Shortcut.Save()

Write-Host "MCP_CONTROL_EXE=$Exe"
Write-Host "DESKTOP_SHORTCUT=$ShortcutPath"
