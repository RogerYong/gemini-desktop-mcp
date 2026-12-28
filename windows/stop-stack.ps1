# Stopper for the MCP stack (ordinary user permissions; use elevated shell if processes were started elevated).
# Kills loopback listeners on 8080/8443 plus any mcp-proxy / mcp-auth-proxy process tree.
$ErrorActionPreference = 'Continue'
$LogDir = Join-Path $PSScriptRoot 'logs'
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
$log = Join-Path $LogDir 'stop-stack.log'
Set-Content -Path $log -Value ("=== {0} stop-stack start ===" -f (Get-Date -Format 'o')) -Encoding UTF8

$all = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
$children = @{}
foreach ($p in $all) {
    $parent = [int]$p.ParentProcessId
    if (-not $children.ContainsKey($parent)) { $children[$parent] = New-Object System.Collections.ArrayList }
    [void]$children[$parent].Add([int]$p.ProcessId)
}

$roots = New-Object System.Collections.Generic.HashSet[int]
foreach ($port in @(8080, 8443)) {
    $conn = Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue |
        Where-Object { $_.LocalAddress -in @('127.0.0.1', '::1') } |
        Select-Object -First 1
    if ($conn) { [void]$roots.Add([int]$conn.OwningProcess) }
}
foreach ($p in $all) {
    if ($p.CommandLine -and $p.CommandLine -match 'mcp-auth-proxy|mcp-proxy|mcp_proxy') {
        [void]$roots.Add([int]$p.ProcessId)
    }
}
# also the interactive shell that is stuck waiting on the stack
foreach ($p in $all) {
    if ($p.CommandLine -and $p.CommandLine -match 'start-all\.ps1' -and $p.ProcessId -ne $PID) {
        [void]$roots.Add([int]$p.ProcessId)
    }
}

$kill = New-Object System.Collections.Generic.HashSet[int]
$queue = New-Object System.Collections.Queue
foreach ($r in $roots) { if ($kill.Add($r)) { $queue.Enqueue($r) } }
while ($queue.Count -gt 0) {
    $current = [int]$queue.Dequeue()
    if ($children.ContainsKey($current)) {
        foreach ($child in $children[$current]) { if ($kill.Add($child)) { $queue.Enqueue($child) } }
    }
}

foreach ($target in $kill) {
    $name = ($all | Where-Object { $_.ProcessId -eq $target } | Select-Object -First 1).Name
    try {
        Stop-Process -Id $target -Force -ErrorAction Stop
        Add-Content -Path $log -Value ("killed  {0}  {1}" -f $target, $name) -Encoding UTF8
    } catch {
        Add-Content -Path $log -Value ("FAILED  {0}  {1}  :: {2}" -f $target, $name, $_.Exception.Message) -Encoding UTF8
    }
}

for ($i = 0; $i -lt 40; $i++) {
    $busy = Get-NetTCPConnection -State Listen -LocalPort 8080, 8443 -ErrorAction SilentlyContinue |
        Where-Object { $_.LocalAddress -in @('127.0.0.1', '::1') }
    if (-not $busy) { break }
    Start-Sleep -Milliseconds 250
}
$remaining = Get-NetTCPConnection -State Listen -LocalPort 8080, 8443 -ErrorAction SilentlyContinue |
    Where-Object { $_.LocalAddress -in @('127.0.0.1', '::1') }
Add-Content -Path $log -Value ("=== done. ports still busy: {0} ===" -f (($remaining | ForEach-Object { $_.LocalPort }) -join ',')) -Encoding UTF8
