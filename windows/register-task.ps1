# Elevated one-shot: (re)register the logon autostart task for the current user.
# Must stay an interactive logon task (never a Session 0 service) so cua-driver
# can reach the user's desktop.
$ErrorActionPreference = 'Continue'
$Root = $PSScriptRoot
$LogDir = Join-Path $Root 'logs'
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
$log = Join-Path $LogDir 'register-task.log'
Set-Content -Path $log -Value ("=== {0} ===" -f (Get-Date -Format 'o')) -Encoding UTF8

$taskName = 'MCP-Stack-AutoStart'
$user = "$env:USERDOMAIN\$env:USERNAME"

try {
    $existing = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    if ($existing) {
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction Stop
        Add-Content -Path $log -Value 'removed previous task' -Encoding UTF8
    }
} catch {
    Add-Content -Path $log -Value ("unregister failed: " + $_.Exception.Message) -Encoding UTF8
}

try {
    $startScript = Join-Path $Root 'start-all.ps1'
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$startScript`""
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
    $trigger.Delay = 'PT30S'
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger `
        -Settings $settings -Principal $principal -Force -ErrorAction Stop `
        -Description 'Start local MCP stack (mcp-proxy + mcp-auth-proxy) at user logon. Interactive session only: cua-driver needs the desktop.' | Out-Null
    Add-Content -Path $log -Value ("registered OK as $user (Interactive/Limited)") -Encoding UTF8
} catch {
    Add-Content -Path $log -Value ("register failed: " + $_.Exception.Message) -Encoding UTF8
}

$t = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
if ($t) {
    Add-Content -Path $log -Value ("state={0} logon={1} runlevel={2} user={3}" -f $t.State, $t.Principal.LogonType, $t.Principal.RunLevel, $t.Principal.UserId) -Encoding UTF8
    Add-Content -Path $log -Value ("batteries allowed={0}" -f (-not $t.Settings.DisallowStartIfOnBatteries)) -Encoding UTF8
}
