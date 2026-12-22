#Requires -Version 5.1
<#
.SYNOPSIS
    Stops a runaway script before it uses up the memory of the PC.
.DESCRIPTION
    Resident loop. Every pollSeconds it reads the free RAM and the free commit (one cheap API call). Only when one of
    them is below its limit it looks at the processes, takes the largest one (private memory) whose name is in
    killNames, that uses at least minProcessGB, and belongs to this session, and kills that ONE process. It repeats on
    the next poll while memory is still low, so several runaway workers go one after the other.
    Never touched: names not on the list (claude, browsers, Office, Windows), command lines matching
    protectCommandLineRegex, itself. Rules live in memory-guard.config.json (same folder).
    Log: %LOCALAPPDATA%\my-win-kit\memory-guard.log (rotated at logMaxKB).
.PARAMETER DryRun
    Log and print what would be killed, kill nothing.
.PARAMETER Quiet
    No console output (log file only).
.PARAMETER MaxPolls
    Stop after this many polls (tests). 0 = run forever.
.NOTES
    ASCII only, Windows PowerShell 5.1 compatible.
#>
[CmdletBinding()]
param(
    [switch]$DryRun,
    [switch]$Quiet,
    [int]$MaxPolls = 0,
    [string]$ConfigPath,
    [string]$LogPath = (Join-Path $env:LOCALAPPDATA 'my-win-kit\memory-guard.log')
)

$ErrorActionPreference = 'Stop'
# not a parameter default: Windows PowerShell 5.1 leaves $PSScriptRoot empty there when started with -File
if (-not $ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot 'memory-guard.config.json' }
$cfg = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json

# one resident guard per session (test runs with -DryRun or -MaxPolls are exempt)
if (-not $DryRun -and $MaxPolls -eq 0) {
    $first = $false
    $lock = New-Object System.Threading.Mutex($true, 'Local\my-win-kit-memory-guard', [ref]$first)
    if (-not $first) { $lock.Dispose(); exit 0 }
}

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class KitMemory {
    [StructLayout(LayoutKind.Sequential)]
    public struct Status {
        public uint Length; public uint Load;
        public ulong TotalPhys; public ulong AvailPhys; public ulong TotalCommit; public ulong AvailCommit;
        public ulong TotalVirtual; public ulong AvailVirtual; public ulong AvailExtended;
    }
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GlobalMemoryStatusEx(ref Status s);
    public static Status Read() {
        Status s = new Status(); s.Length = (uint)Marshal.SizeOf(typeof(Status));
        if (!GlobalMemoryStatusEx(ref s)) throw new System.ComponentModel.Win32Exception();
        return s;
    }
}
'@

$script:GuardLog = $LogPath
$script:GuardQuiet = $Quiet
function Write-GuardLog([string]$text) {
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $text
    if (-not $script:GuardQuiet) { Write-Host $line }
    try {
        $dir = Split-Path -Parent $script:GuardLog
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        if ((Test-Path -LiteralPath $script:GuardLog) -and ((Get-Item -LiteralPath $script:GuardLog).Length -gt ([int]$cfg.logMaxKB * 1KB))) {
            Move-Item -LiteralPath $script:GuardLog -Destination "$script:GuardLog.1" -Force
        }
        Add-Content -LiteralPath $script:GuardLog -Value $line -Encoding UTF8
    } catch { Write-Verbose "log: $_" }
}

function Get-CommandLine([int]$id) {
    try { return "$((Get-CimInstance Win32_Process -Filter "ProcessId=$id" -OperationTimeoutSec 3 -ErrorAction Stop).CommandLine)" }
    catch { return '' }
}

function Test-Protected([string]$commandLine) {
    foreach ($rx in $cfg.protectCommandLineRegex) { if ($commandLine -match "(?i)$rx") { return $true } }
    return $false
}

$me = Get-Process -Id $PID
$me.PriorityClass = 'High'      # must still get its turn when the PC is thrashing
$quietUntil = [datetime]::MinValue
Write-GuardLog ('guard started (PID {0}{1}): acts below {2} GB free RAM or {3} GB free commit, on processes over {4} GB' -f $PID,
    $(if ($DryRun) { ', dry run' } else { '' }), $cfg.minFreeRamGB, $cfg.minFreeCommitGB, $cfg.minProcessGB)

$polls = 0
while ($true) {
    try {
        $m = [KitMemory]::Read()
        $ram = $m.AvailPhys / 1GB; $commit = $m.AvailCommit / 1GB
        if ($ram -lt $cfg.minFreeRamGB -or $commit -lt $cfg.minFreeCommitGB) {
            $big = @(Get-Process -Name $cfg.killNames -ErrorAction SilentlyContinue |
                Where-Object { $_.Id -ne $PID -and $_.SessionId -eq $me.SessionId -and $_.PrivateMemorySize64 -ge ($cfg.minProcessGB * 1GB) } |
                Sort-Object PrivateMemorySize64 -Descending)
            $done = $false
            foreach ($p in $big) {
                $cl = Get-CommandLine $p.Id
                if (Test-Protected $cl) { continue }
                $what = '{0} {1}, {2:N1} GB (free RAM {3:N1} GB, free commit {4:N1} GB) cmd={5}' -f $p.ProcessName, $p.Id,
                    ($p.PrivateMemorySize64 / 1GB), $ram, $commit, $cl.Substring(0, [math]::Min(300, $cl.Length))
                if ($DryRun) { Write-GuardLog "would kill $what" }
                else { $p.Kill(); Write-GuardLog "killed $what" }
                $done = $true
                break
            }
            if (-not $done -and (Get-Date) -gt $quietUntil) {
                $top = (Get-Process | Sort-Object PrivateMemorySize64 -Descending | Select-Object -First 4 |
                    ForEach-Object { '{0} {1:N1} GB' -f $_.ProcessName, ($_.PrivateMemorySize64 / 1GB) }) -join ', '
                Write-GuardLog ('memory low (free RAM {0:N1} GB, free commit {1:N1} GB), nothing on the kill list; largest: {2}' -f $ram, $commit, $top)
                $quietUntil = (Get-Date).AddMinutes(5)
            }
        }
    } catch { if ((Get-Date) -gt $quietUntil) { Write-GuardLog "error: $_"; $quietUntil = (Get-Date).AddMinutes(5) } }
    $polls++
    if ($MaxPolls -gt 0 -and $polls -ge $MaxPolls) { break }
    Start-Sleep -Seconds $cfg.pollSeconds
}
