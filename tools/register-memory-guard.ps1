#Requires -Version 5.1
<#
.SYNOPSIS
    Registers and starts the Task Scheduler task "my-win-kit - memory guard" (runs tools\memory-guard.ps1).
.DESCRIPTION
    Triggers: at logon, and every 5 minutes as a restart if the guard has stopped (IgnoreNew: never two at once).
    Runs under Windows PowerShell, hidden through conhost.exe --headless, without a time limit.
    Re-running updates the task in place; a running guard is stopped first so it picks up new rules.
    Remove: Stop-ScheduledTask + Unregister-ScheduledTask.
#>
$ErrorActionPreference = 'Stop'
$name = 'my-win-kit - memory guard'
$script = Join-Path $PSScriptRoot 'memory-guard.ps1'
$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$conhost = Join-Path $env:SystemRoot 'System32\conhost.exe'
$user = "$env:USERDOMAIN\$env:USERNAME"
$a = New-ScheduledTaskAction -Execute $conhost -WorkingDirectory (Split-Path -Parent $PSScriptRoot) `
    -Argument "--headless `"$ps`" -NoProfile -ExecutionPolicy Bypass -File `"$script`" -Quiet"
$t = @((New-ScheduledTaskTrigger -AtLogOn -User $user),
    (New-ScheduledTaskTrigger -Once -At (Get-Date).Date -RepetitionInterval (New-TimeSpan -Minutes 5)))
$s = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -Priority 4
$p = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
if (Get-ScheduledTask $name -ErrorAction SilentlyContinue) { Stop-ScheduledTask $name }
# stopping the task ends conhost only, the guard itself lives on
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
    Where-Object { $_.CommandLine -like "*-File*$script*-Quiet*" } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Register-ScheduledTask -TaskName $name -Description 'Stops a runaway script before it uses up all memory (my-win-kit tools\memory-guard.ps1)' `
    -Action $a -Trigger $t -Settings $s -Principal $p -Force | Out-Null
Start-ScheduledTask $name
Get-ScheduledTask $name | Select-Object TaskName, State
