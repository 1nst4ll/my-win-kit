#Requires -Version 5.1
<#
.SYNOPSIS
    Finds (and with -Apply kills) orphaned leftovers of Claude Code sessions and old dev servers.
.DESCRIPTION
    Walks the parent chain of every candidate process (Win32_Process). A chain is BROKEN when a parent PID is not
    running, or was reused by a process created AFTER the child. A broken chain with no protected ancestor means
    nobody supervises the process any more:
      * claude leftover : chain carries a Claude marker (Git bash -c snapshot, __CLAUDE_MARK_PATH, nohup.exe ...),
                          older than minAgeMinutesClaudeLeftover
      * dev server/MCP  : command line matches devServerRegex, older than -DevServerMinAgeHours
      * Git shell       : bash/sh/nohup/sleep from Git, older than minAgeHoursGitShell
      * empty conhost   : conhost.exe with no children, parent gone
    Never touched: claude.exe, anything under a live Claude, Terminal, Task Scheduler (svchost), explorer, IDEs,
    browser/Bitwarden/Drive hosts, processes with a visible window, other users' processes, this script's own tree.
    Rules live in reaper.config.json (same folder). Default is a dry run; -Apply kills the tree (taskkill /T /F)
    and appends to %LOCALAPPDATA%\my-win-kit\reaper.log (rotated at logMaxKB).
.PARAMETER Apply
    Kill what is listed.
.PARAMETER DevServerMinAgeHours
    Override minAgeHoursDevServer from the config.
.PARAMETER DelaySeconds
    Wait first (used by the SessionEnd trigger so the ending claude.exe is gone before the scan).
.PARAMETER Quiet
    No table on the console (log file only).
.NOTES
    ASCII only, Windows PowerShell 5.1 compatible. Exit code 0 always (it is a janitor, never a failure source).
#>
[CmdletBinding()]
param(
    [switch]$Apply,
    [double]$DevServerMinAgeHours = -1,
    [int]$DelaySeconds = 0,
    [switch]$Quiet,
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'reaper.config.json'),
    [string]$LogPath = (Join-Path $env:LOCALAPPDATA 'my-win-kit\reaper.log')
)

$ErrorActionPreference = 'Stop'
if ($DelaySeconds -gt 0) { Start-Sleep -Seconds $DelaySeconds }

$cfg = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
function Lower($a) { @($a | ForEach-Object { "$_".ToLowerInvariant() }) }
$candidate = Lower $cfg.candidateNames
$keepAnc = Lower $cfg.keepIfAncestorName
$denyName = Lower $cfg.denyNames
$claudeNm = Lower $cfg.claudeNames
$minDev = if ($DevServerMinAgeHours -ge 0) { $DevServerMinAgeHours } else { [double]$cfg.minAgeHoursDevServer }

function Test-Rx([string]$text, $patterns) {
    if (-not $text) { return $false }
    foreach ($p in $patterns) { if ($text -match "(?i)$p") { return $true } }
    return $false
}

# --- snapshot ---------------------------------------------------------------------------------------------
$now = Get-Date
$all = @{}
$kids = @{}
foreach ($p in (Get-CimInstance Win32_Process)) {
    $all[[int]$p.ProcessId] = $p
    $pp = [int]$p.ParentProcessId
    if (-not $kids.ContainsKey($pp)) { $kids[$pp] = New-Object System.Collections.ArrayList }
    [void]$kids[$pp].Add([int]$p.ProcessId)
}
$myName = [Environment]::UserName
$mySession = (Get-Process -Id $PID).SessionId

function Get-Parent($p) {
    # returns the live parent object, or $null when the parent is gone / PID reused
    $par = $all[[int]$p.ParentProcessId]
    if (-not $par) { return $null }
    if ($par.CreationDate -and $p.CreationDate -and $par.CreationDate -gt $p.CreationDate) { return $null }
    return $par
}

# own ancestry is never touched
$self = @{}
$cur = $all[[int]$PID]
while ($cur -and -not $self.ContainsKey([int]$cur.ProcessId)) { $self[[int]$cur.ProcessId] = $true; $cur = Get-Parent $cur }

function Get-Descendants([int]$id) {
    $out = New-Object System.Collections.ArrayList
    $queue = New-Object System.Collections.Queue
    $queue.Enqueue($id)
    while ($queue.Count -gt 0) {
        $x = $queue.Dequeue()
        if ($kids.ContainsKey($x)) { foreach ($k in $kids[$x]) { if ($all[$k] -and $all[$k].ParentProcessId -eq $x) { [void]$out.Add($k); $queue.Enqueue($k) } } }
    }
    return $out
}

$hasWindow = @{}
foreach ($gp in (Get-Process -ErrorAction SilentlyContinue)) { if ($gp.MainWindowHandle -ne 0) { $hasWindow[[int]$gp.Id] = $true } }

# --- classify ---------------------------------------------------------------------------------------------
$found = New-Object System.Collections.ArrayList
foreach ($p in $all.Values) {
    $id = [int]$p.ProcessId
    $nm = "$($p.Name)".ToLowerInvariant()
    if ($candidate -notcontains $nm) { continue }
    if ($self.ContainsKey($id)) { continue }
    if ($p.SessionId -ne $mySession) { continue }
    if ($hasWindow.ContainsKey($id)) { continue }
    $cl = "$($p.CommandLine)"
    if (Test-Rx $cl $cfg.denyCommandLineRegex) { continue }
    if (-not $p.CreationDate) { continue }
    $age = $now - $p.CreationDate

    # walk up
    $chain = New-Object System.Collections.ArrayList
    $broken = $false; $protected = $false; $guard = 0
    $cur = $p
    while ($true) {
        [void]$chain.Add($cur)
        $cn = "$($cur.Name)".ToLowerInvariant()
        if ($cur -ne $p -and (($keepAnc -contains $cn) -or ($claudeNm -contains $cn))) { $protected = $true; break }
        $par = Get-Parent $cur
        if (-not $par) {
            # dead parent, or the top of the tree (System / no parent entry)
            $broken = ($cur.ParentProcessId -ne 0) -and ($cur.ParentProcessId -ne 4)
            break
        }
        $cur = $par
        if (++$guard -gt 40) { $protected = $true; break }
    }
    if ($protected -or -not $broken) { continue }

    $marker = $false
    foreach ($c in $chain) { if ((Test-Rx "$($c.CommandLine)" $cfg.claudeMarkerRegex) -or "$($c.Name)" -ieq 'nohup.exe') { $marker = $true; break } }

    $reason = $null
    if ($nm -eq 'conhost.exe') {
        if ((-not $kids.ContainsKey($id) -or $kids[$id].Count -eq 0) -and $age.TotalMinutes -ge [double]$cfg.minAgeMinutesClaudeLeftover -and $cl -match '0x') { $reason = 'conhost with no clients, parent gone' }
    }
    elseif (Test-Rx $cl $cfg.devServerRegex) {
        if ($age.TotalHours -ge $minDev) { $reason = ('dev server/MCP, parent gone, older than {0} h' -f $minDev) }
        elseif ($marker -and $age.TotalMinutes -ge [double]$cfg.minAgeMinutesClaudeLeftover -and $minDev -le 0) { $reason = 'dev server, Claude session gone' }
    }
    if (-not $reason -and $marker -and $age.TotalMinutes -ge [double]$cfg.minAgeMinutesClaudeLeftover) {
        if (@('bash.exe', 'sh.exe', 'nohup.exe', 'sleep.exe') -contains $nm -and $age.TotalHours -lt [double]$cfg.minAgeHoursGitShell) { }
        else { $reason = 'Claude session gone (chain broken, Claude/nohup marker)' }
    }
    if (-not $reason -and @('bash.exe', 'sh.exe', 'nohup.exe', 'sleep.exe') -contains $nm -and $age.TotalHours -ge [double]$cfg.minAgeHoursGitShell) {
        $reason = 'Git shell, parent gone'
    }
    if (-not $reason) { continue }

    # never kill a tree that contains something protected
    $bad = $null
    foreach ($d in (Get-Descendants $id)) {
        $dn = "$($all[$d].Name)".ToLowerInvariant()
        if (($denyName -contains $dn) -or $self.ContainsKey($d) -or $hasWindow.ContainsKey($d) -or (Test-Rx "$($all[$d].CommandLine)" $cfg.denyCommandLineRegex)) { $bad = $dn; break }
    }
    if ($bad) { continue }

    $owner = $null
    try { $o = Invoke-CimMethod -InputObject $p -MethodName GetOwner -ErrorAction Stop; $owner = $o.User } catch {}
    if ($owner -and $owner -ne $myName) { continue }

    [void]$found.Add([pscustomobject]@{
        PID = $id; Name = $p.Name; AgeH = [math]::Round($age.TotalHours, 1)
        Reason = $reason; CommandLine = $cl
    })
}

$found = @($found | Sort-Object PID)

# --- output / apply ----------------------------------------------------------------------------------------
$script:ReaperLog = $LogPath
function Write-ReaperLog([string]$line) {
    try {
        $dir = Split-Path -Parent $script:ReaperLog
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        if ((Test-Path -LiteralPath $script:ReaperLog) -and ((Get-Item -LiteralPath $script:ReaperLog).Length -gt ([int]$cfg.logMaxKB * 1KB))) {
            Move-Item -LiteralPath $script:ReaperLog -Destination "$script:ReaperLog.1" -Force
        }
        Add-Content -LiteralPath $script:ReaperLog -Value $line -Encoding UTF8
    } catch {}
}

if (-not $Quiet) {
    if ($found.Count -eq 0) { Write-Host 'reaper: no orphans found.' }
    else {
        $found | Select-Object PID, Name, AgeH, Reason, @{ n = 'CommandLine'; e = { if ($_.CommandLine.Length -gt 90) { $_.CommandLine.Substring(0, 90) + '...' } else { $_.CommandLine } } } |
            Format-Table -AutoSize -Wrap | Out-String -Width 260 | Write-Host
        if (-not $Apply) { Write-Host ('reaper: dry run, {0} orphan(s). Add -Apply to kill them.' -f $found.Count) }
    }
}

if ($Apply) {
    $stamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    Write-ReaperLog ("{0} run: {1} orphan(s)" -f $stamp, $found.Count)
    foreach ($f in $found) {
        # the process may have gone with an earlier tree kill
        if (-not (Get-Process -Id $f.PID -ErrorAction SilentlyContinue)) { continue }
        $out = & taskkill.exe /PID $f.PID /T /F 2>&1 | Out-String
        $cl = $f.CommandLine; if ($cl.Length -gt 200) { $cl = $cl.Substring(0, 200) }
        Write-ReaperLog ("  killed {0} {1} age={2}h reason='{3}' cmd={4} taskkill={5}" -f $f.PID, $f.Name, $f.AgeH, $f.Reason, $cl, ($out.Trim() -replace '\s+', ' '))
        if (-not $Quiet) { Write-Host ("killed {0} {1}" -f $f.PID, $f.Name) }
    }
}
exit 0
