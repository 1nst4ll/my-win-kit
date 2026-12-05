#Requires -Version 5.1
<#
.SYNOPSIS
    Registers the Task Scheduler task "my-win-kit - orphan reaper" (runs tools\reap-orphans.ps1 -Apply).
.DESCRIPTION
    Triggers: daily 04:30 and at logon; the Claude Code SessionEnd hook starts it on demand (schtasks /run).
    Hidden through conhost.exe --headless: with Windows Terminal as the default terminal,
    "pwsh -WindowStyle Hidden" still opens an empty Terminal window. The 30 s delay lets an ending claude.exe
    disappear before the scan. Re-running updates the task in place. Remove: Unregister-ScheduledTask.
#>
$ErrorActionPreference = 'Stop'
$name = 'my-win-kit - orphan reaper'
$script = Join-Path $PSScriptRoot 'reap-orphans.ps1'
$pwsh = (Get-Command pwsh.exe -ErrorAction SilentlyContinue).Source
if (-not $pwsh) { $pwsh = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe' }
$conhost = Join-Path $env:SystemRoot 'System32\conhost.exe'
$user = "$env:USERDOMAIN\$env:USERNAME"
$a = New-ScheduledTaskAction -Execute $conhost -WorkingDirectory (Split-Path -Parent $PSScriptRoot) `
    -Argument "--headless `"$pwsh`" -NoProfile -ExecutionPolicy Bypass -File `"$script`" -Apply -Quiet -DelaySeconds 30"
$t = @((New-ScheduledTaskTrigger -Daily -At 04:30), (New-ScheduledTaskTrigger -AtLogOn -User $user))
$s = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
$p = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
Register-ScheduledTask -TaskName $name -Description 'Kills orphaned Claude Code leftovers and old dev servers (my-win-kit tools\reap-orphans.ps1)' `
    -Action $a -Trigger $t -Settings $s -Principal $p -Force | Out-Null
Get-ScheduledTask $name | Select-Object TaskName, State
