#Requires -Version 5.1
<#
  MCP stack launcher for this Windows box.

  Chain:  Gemini App (HTTPS 443 via Tailscale Funnel)
            -> mcp-auth-proxy  127.0.0.1:8443  (OAuth 2.1, no internal TLS)
            -> mcp-proxy       127.0.0.1:8080  (stdio -> StreamableHTTP)
            -> cua-driver mcp                              (servers/desktop)
            -> npx @wonderwhy-er/desktop-commander         (servers/commander)

  Usage:
    powershell -NoProfile -ExecutionPolicy Bypass -File C:\mcp\start-all.ps1
    powershell -NoProfile -ExecutionPolicy Bypass -File C:\mcp\start-all.ps1 -Restart

  Default mode is single-instance: if both ports are already served it exits
  doing nothing. If only one half is alive it cleans up and starts again.
  -Restart always stops both processes first.
#>
[CmdletBinding()]
param(
    [switch]$Restart,
    # rotate a log to .1 (one generation kept) when it exceeds this size in MB
    [double]$MaxLogMB = 5
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------- constants
$Root          = $PSScriptRoot
$LogDir        = Join-Path $Root 'logs'
$AuthData      = Join-Path $Root 'auth-data'
$ServerConfig  = Join-Path $Root 'servers.json'
$McpProxyPythonDir = Join-Path $env:APPDATA 'uv\tools\mcp-proxy\Scripts'
$McpProxyPython = Join-Path $McpProxyPythonDir 'python.exe'
$PasswordFile  = Join-Path $Root 'auth-password.txt'
$AuthProxyExe  = Join-Path $Root 'mcp-auth-proxy.exe'
$CuaDriverExe  = Join-Path $env:LOCALAPPDATA 'Programs\Cua\cua-driver\bin\cua-driver.exe'
$ProxyHost     = '127.0.0.1'
$ProxyPort     = 8080
$AuthHost      = '127.0.0.1'
$AuthPort      = 8443
$TailscaleExe  = 'C:\Program Files\Tailscale\tailscale.exe'
$StateLog      = Join-Path $LogDir 'start-all.log'

if (-not (Test-Path $McpProxyPython)) {
    throw "mcp-proxy Python environment not found at $McpProxyPython. Run: uv tool install mcp-proxy"
}
$CuaDriverDir = Split-Path -Parent $CuaDriverExe
$env:PATH = "$McpProxyPythonDir;$CuaDriverDir;$env:PATH"
Set-Location -LiteralPath $Root

New-Item -ItemType Directory -Force -Path $LogDir, $AuthData | Out-Null

# Launch a detached process whose stdout/stderr go straight to files.
# We deliberately go through cmd.exe redirection: Start-Process -RedirectStandardOutput
# keeps an in-process pipe reader, which (a) makes the launcher hang and (b) drops logs
# once the launcher exits. With cmd redirection the child owns the file handles.
function Start-Detached {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][string[]]$Arguments,
        [Parameter(Mandatory)][string]$OutLog,
        [Parameter(Mandatory)][string]$ErrLog
    )
    $withSpaces = @()
    if ($FilePath -match '\s') { $withSpaces += $FilePath }
    $withSpaces += @($Arguments | Where-Object { $_ -match '\s' })
    if ($withSpaces.Count -gt 0) {
        throw "Refusing to launch: quoted args with whitespace break cmd redirection -> $($withSpaces -join '; ')"
    }
    $metaChars = '[&|<>^%"]'
    if ($FilePath -match $metaChars -or (@($Arguments | Where-Object { $_ -match $metaChars }).Count -gt 0)) {
        throw 'Refusing to launch: argument contains cmd.exe metacharacters (& | < > ^ % ")'
    }
    $line = '{0} {1} > {2} 2> {3}' -f $FilePath, ($Arguments -join ' '), $OutLog, $ErrLog
    Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', $line -WindowStyle Hidden | Out-Null
}

function Write-State([string]$Text) {
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Text
    Write-Host $line
    Add-Content -Path $StateLog -Value $line -Encoding UTF8
}

# ------------------------------------------------------------ tailscale host
function Get-TailscaleDomain {
    if (-not (Test-Path $TailscaleExe)) { return $null }
    try {
        $raw = & $TailscaleExe status --json 2>$null | Out-String
        if (-not $raw) { return $null }
        $obj = $raw | ConvertFrom-Json
        if ($obj.Self.DNSName) { return ($obj.Self.DNSName).TrimEnd('.') }
    } catch { }
    return $null
}

$ExternalHost = $null
for ($attempt = 1; $attempt -le 60; $attempt++) {
    $ExternalHost = Get-TailscaleDomain
    if ($ExternalHost) { break }
    if ($attempt -eq 1) { Write-State 'Waiting for Tailscale DNSName (MagicDNS)...' }
    Start-Sleep -Seconds 5
}
if (-not $ExternalHost) {
    Write-State 'FATAL: cannot resolve Tailscale DNSName. Enable MagicDNS + HTTPS Certificates.'
    throw 'Tailscale DNSName is empty. Enable MagicDNS and HTTPS Certificates in the Tailscale admin console.'
}
$ExternalUrl = "https://$ExternalHost"

# Cua Driver MCP connects to the per-user daemon so GUI work stays attached to
# the interactive desktop. Start it here as well as from the optional Cua task,
# which keeps the stack's own logon task self-contained.
if (-not (Test-Path $CuaDriverExe)) {
    throw "cua-driver not found at $CuaDriverExe. Install it from https://cua.ai/driver/install.ps1 first."
}
$cuaDaemon = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -eq 'cua-driver.exe' -and $_.CommandLine -match '(?i)\sserve(?:\s|$)' } |
    Select-Object -First 1
if ($cuaDaemon) {
    Write-State "Cua Driver daemon already running (PID $($cuaDaemon.ProcessId))"
}
else {
    Start-Detached -FilePath $CuaDriverExe -Arguments @('serve', '--grant', 'existing-profile', '--no-overlay') `
        -OutLog (Join-Path $LogDir 'cua-driver.out.log') `
        -ErrLog (Join-Path $LogDir 'cua-driver.err.log')
    for ($attempt = 1; $attempt -le 20; $attempt++) {
        $cuaDaemon = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -eq 'cua-driver.exe' -and $_.CommandLine -match '(?i)\sserve(?:\s|$)' } |
            Select-Object -First 1
        if ($cuaDaemon) { break }
        Start-Sleep -Milliseconds 250
    }
    if (-not $cuaDaemon) {
        Show-LogTail (Join-Path $LogDir 'cua-driver.err.log')
        throw 'Cua Driver daemon did not start.'
    }
    Write-State "Started Cua Driver daemon (PID $($cuaDaemon.ProcessId))"
}

# ----------------------------------------------------------------- password
if (Test-Path $PasswordFile) {
    $AuthPassword = (Get-Content -Path $PasswordFile -Raw).Trim()
    Write-State 'Using existing password from auth-password.txt'
}
else {
    $alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789!@#*+=?_-~'
    $bytes = New-Object 'byte[]' 40
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $rng.GetBytes($bytes)
    $rng.Dispose()
    $sb = New-Object System.Text.StringBuilder
    foreach ($b in $bytes) { [void]$sb.Append($alphabet[$b % $alphabet.Length]) }
    $AuthPassword = $sb.ToString()
    Set-Content -Path $PasswordFile -Value $AuthPassword -Encoding ASCII -NoNewline
    Write-State 'Generated new password -> auth-password.txt'
}

# ------------------------------------------------------- process / port util
function Get-ListenerPid([int]$Port) {
    $conn = Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue |
        Where-Object { $_.LocalAddress -in @('127.0.0.1', '::1') } |
        Select-Object -First 1
    if ($conn) { return [int]$conn.OwningProcess }
    return $null
}

function Stop-Stack {
    $all = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)

    $children = @{}
    $parentOf = @{}
    foreach ($p in $all) {
        $parent = [int]$p.ParentProcessId
        $parentOf[[int]$p.ProcessId] = $parent
        if (-not $children.ContainsKey($parent)) { $children[$parent] = New-Object System.Collections.ArrayList }
        [void]$children[$parent].Add([int]$p.ProcessId)
    }

    # Never kill ourselves or anything above us: a caller whose command line merely
    # mentions "mcp-proxy" (e.g. a wrapper, a log viewer, this very script path) used
    # to get killed here when matching on CommandLine alone.
    $protected = New-Object System.Collections.Generic.HashSet[int]
    $cursor = $PID
    while ($cursor -and $cursor -ne 0 -and $protected.Add($cursor)) {
        if (-not $parentOf.ContainsKey($cursor)) { break }
        $cursor = $parentOf[$cursor]
    }

    $roots = New-Object System.Collections.Generic.HashSet[int]
    foreach ($port in @($ProxyPort, $AuthPort)) {
        $ownerPid = Get-ListenerPid $port
        if ($ownerPid) { [void]$roots.Add($ownerPid) }
    }
    # Strays that failed to bind a port: match on executable NAME, not command line.
    foreach ($p in $all) {
        if ($p.Name -in @('mcp-proxy.exe', 'mcp-auth-proxy.exe')) {
            [void]$roots.Add([int]$p.ProcessId)
        }
        elseif ($p.Name -eq 'python.exe' -and $p.CommandLine -and $p.CommandLine -match 'mcp_proxy|mcp-proxy') {
            [void]$roots.Add([int]$p.ProcessId)
        }
    }
    foreach ($p in $protected) { [void]$roots.Remove($p) }

    $kill = New-Object System.Collections.Generic.HashSet[int]
    $queue = New-Object System.Collections.Queue
    foreach ($r in $roots) {
        if ($kill.Add($r)) { $queue.Enqueue($r) }
    }
    while ($queue.Count -gt 0) {
        $current = [int]$queue.Dequeue()
        if ($children.ContainsKey($current)) {
            foreach ($child in $children[$current]) {
                if (-not $protected.Contains($child) -and $kill.Add($child)) { $queue.Enqueue($child) }
            }
        }
    }
    foreach ($p in $protected) { [void]$kill.Remove($p) }

    foreach ($target in $kill) {
        try { Stop-Process -Id $target -Force -ErrorAction Stop } catch { }
    }

    for ($i = 0; $i -lt 40; $i++) {
        if (-not (Get-ListenerPid $ProxyPort) -and -not (Get-ListenerPid $AuthPort)) { break }
        Start-Sleep -Milliseconds 250
    }
    $stillBusy = @($ProxyPort, $AuthPort | Where-Object { Get-ListenerPid $_ })
    if ($stillBusy.Count -gt 0) {
        throw "Port(s) $($stillBusy -join ', ') still occupied after Stop-Stack (likely owned by an elevated process). Stop them with an elevated shell first."
    }
    return $kill.Count
}

function Wait-Port([int]$Port, [int]$Seconds) {
    for ($i = 0; $i -lt ($Seconds * 4); $i++) {
        if (Get-ListenerPid $Port) { return $true }
        Start-Sleep -Milliseconds 250
    }
    return $false
}

function Assert-PortOwner([int]$Port, [string]$Pattern) {
    $ownerPid = Get-ListenerPid $Port
    if (-not $ownerPid) {
        throw "Port $Port has no listener after startup"
    }
    $proc = Get-CimInstance Win32_Process -Filter "ProcessId = $ownerPid" -ErrorAction SilentlyContinue
    $cmdLine = if ($proc) { "$($proc.Name) $($proc.CommandLine)" } else { '' }
    if ($cmdLine -notmatch $Pattern) {
        throw "Port $Port is owned by unexpected process (PID $ownerPid): $cmdLine"
    }
}

function Show-LogTail([string]$Path, [int]$Lines = 25) {
    if (Test-Path $Path) {
        Write-Host "--- tail $Path ---"
        Get-Content -Path $Path -Tail $Lines | ForEach-Object { Write-Host "    $_" }
    }
}

# ------------------------------------------------------------- singleton gate
$proxyAlive = [bool](Get-ListenerPid $ProxyPort)
$authAlive = [bool](Get-ListenerPid $AuthPort)

if ($Restart) {
    $n = Stop-Stack
    Write-State "Restart requested: stopped $n process(es)"
}
elseif ($proxyAlive -and $authAlive) {
    Write-State "Already running (mcp-proxy:$ProxyPort, mcp-auth-proxy:$AuthPort). Nothing to do."
    Write-Output "MCP_URL_DESKTOP=$ExternalUrl/servers/desktop/mcp"
    Write-Output "MCP_URL_COMMANDER=$ExternalUrl/servers/commander/mcp"
    exit 0
}
elseif ($proxyAlive -or $authAlive) {
    $n = Stop-Stack
    Write-State "Half-dead stack detected: cleaned $n process(es), restarting"
}

# ---------------------------------------------------------------- start proxy
$mcpProxyExe = (Get-Command mcp-proxy -ErrorAction SilentlyContinue).Source
if (-not $mcpProxyExe) {
    $candidate = Join-Path $env:USERPROFILE '.local\bin\mcp-proxy.exe'
    if (Test-Path $candidate) { $mcpProxyExe = $candidate }
}
if (-not $mcpProxyExe) { throw 'mcp-proxy not found. Run: uv tool install mcp-proxy' }
if (-not (Test-Path $ServerConfig)) { throw "missing $ServerConfig" }
if (-not (Test-Path $AuthProxyExe)) { throw "missing $AuthProxyExe" }

foreach ($f in @('mcp-proxy.out.log', 'mcp-proxy.err.log', 'mcp-auth-proxy.out.log', 'mcp-auth-proxy.err.log')) {
    $p = Join-Path $LogDir $f
    if (-not (Test-Path $p)) { continue }
    $size = (Get-Item $p).Length
    if ($size -gt ($MaxLogMB * 1MB)) {
        # over threshold: keep one generation as .1, then let the process recreate it
        $rotated = "$p.1"
        Remove-Item -Path $rotated -Force -ErrorAction SilentlyContinue
        try {
            Move-Item -LiteralPath $p -Destination $rotated -Force -ErrorAction Stop
            Write-State ("Rotated {0} ({1:N1} MB) -> {0}.1" -f $f, ($size / 1MB))
        }
        catch {
            Remove-Item -Path $p -Force -ErrorAction SilentlyContinue
            Write-State ("Could not rotate {0} (in use), truncated instead" -f $f)
        }
    }
    else {
        Remove-Item -Path $p -Force -ErrorAction SilentlyContinue
    }
}

$proxyArgs = @(
    '--host', $ProxyHost,
    '--port', "$ProxyPort",
    '--stateless',
    '--allowed-host', "127.0.0.1:$ProxyPort",
    '--allowed-host', "localhost:$ProxyPort",
    '--allowed-host', $ExternalHost,
    '--named-server-config', $ServerConfig
)
Start-Detached -FilePath $mcpProxyExe -Arguments $proxyArgs `
    -OutLog  (Join-Path $LogDir 'mcp-proxy.out.log') `
    -ErrLog  (Join-Path $LogDir 'mcp-proxy.err.log')
Write-State "Started mcp-proxy on ${ProxyHost}:$ProxyPort"

if (-not (Wait-Port $ProxyPort 180)) {
    Show-LogTail (Join-Path $LogDir 'mcp-proxy.err.log')
    throw "mcp-proxy did not bind $ProxyHost`:$ProxyPort"
}
Assert-PortOwner -Port $ProxyPort -Pattern 'mcp-proxy|mcp_proxy'

# --------------------------------------------------------- start auth proxy
$authArgs = @(
    '--listen', "${AuthHost}:$AuthPort",
    '--no-auto-tls',
    '--http-streaming-only',
    '--external-url', $ExternalUrl,
    '--data-path', $AuthData,
    '--password', $AuthPassword,
    "http://${ProxyHost}:$ProxyPort"
)
Start-Detached -FilePath $AuthProxyExe -Arguments $authArgs `
    -OutLog  (Join-Path $LogDir 'mcp-auth-proxy.out.log') `
    -ErrLog  (Join-Path $LogDir 'mcp-auth-proxy.err.log')
Write-State "Started mcp-auth-proxy on ${AuthHost}:$AuthPort (external $ExternalUrl)"

if (-not (Wait-Port $AuthPort 60)) {
    Show-LogTail (Join-Path $LogDir 'mcp-auth-proxy.err.log')
    throw "mcp-auth-proxy did not bind ${AuthHost}:$AuthPort"
}
Assert-PortOwner -Port $AuthPort -Pattern 'mcp-auth-proxy'

Write-State "Stack is up."
Write-Output "EXTERNAL_URL=$ExternalUrl"
Write-Output "MCP_URL_DESKTOP=$ExternalUrl/servers/desktop/mcp"
Write-Output "MCP_URL_COMMANDER=$ExternalUrl/servers/commander/mcp"
exit 0
