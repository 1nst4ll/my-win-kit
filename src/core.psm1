#Requires -Version 5.1
<#
.SYNOPSIS
    my-win-kit install engine - shared by both front-ends.
.DESCRIPTION
    No UI here: functions return objects and accept an optional -OnStatus
    scriptblock for progress text. Both src/tui-spectre.ps1 (PowerShell 7.4+)
    and src/tui-classic.ps1 (Windows PowerShell 5.1) call it.

    Install methods: winget, msstore, script (vendor one-liner, run in a
    CHILD process so a vendor `exit` cannot close the menu), direct (latest
    installer resolved from the vendor's download page + Authenticode check),
    npm, builtin (enable-rdp, dev-folder, wsl-ubuntu, tailnet). NoAdmin packages run
    at the signed-in user's normal rights when the kit is elevated
    (Invoke-KitDeElevated: one-shot scheduled task, RunLevel LUA).

    Self-healing winget IDs: a vanished ID is replaced by its successor, and a
    dead installer download falls back to older versions, then to the Store.
    Heals persist on this PC (cache\local-overrides.json); copy them into
    config/winget-id-overrides.json in the repo to share them with every PC.
.NOTES
    Keep ASCII-only and Windows PowerShell 5.1 compatible.
#>

Set-StrictMode -Version 2.0

$script:KitVersion  = '2.8.9'   # bump with user-visible changes (shown in the menu banner)
$script:KitRoot     = $null
$script:BaseData    = $null
$script:Catalog     = @()
$script:Groups      = @()
$script:Direct      = @{}
$script:Overrides   = @{}
$script:LogPath     = $null
$script:VtUnavailable = $false   # set when console-mode calls fail (not a console): Enable-KitConsoleVt stops trying
$script:StateDir    = if ($env:MYWINKIT_STATE_DIR) { $env:MYWINKIT_STATE_DIR } else { Join-Path $env:LOCALAPPDATA 'my-win-kit' }   # override: tests
$script:WG_NOT_FOUND = -1978335212   # 0x8A150014 APPINSTALLER_CLI_ERROR_NO_APPLICATIONS_FOUND
# winget's "nothing to do" exits for `winget install` on an installed app (source: winget-cli
# doc/windows/package-manager/winget/returnCodes.md). Only these mean 'current'; any other
# non-zero exit is a failure, even when the app is installed (e.g. an upgrade whose installer failed).
$script:WG_UPDATE_NOT_APPLICABLE     = -1978335189   # 0x8A15002B UPDATE_NOT_APPLICABLE: no applicable update found
$script:WG_UPGRADE_VERSION_NOT_NEWER = -1978335153   # 0x8A15004F UPGRADE_VERSION_NOT_NEWER: available version not newer than installed
$script:WG_PACKAGE_ALREADY_INSTALLED = -1978335135   # 0x8A150061 PACKAGE_ALREADY_INSTALLED: installed, upgrade not attempted
$script:WG_INSTALL_DOWNGRADE         = -1978334962   # 0x8A15010E INSTALL_DOWNGRADE: a higher version is already installed
$script:WG_NOTHING_TO_DO = @($script:WG_UPDATE_NOT_APPLICABLE, $script:WG_UPGRADE_VERSION_NOT_NEWER, $script:WG_PACKAGE_ALREADY_INSTALLED, $script:WG_INSTALL_DOWNGRADE)
$script:WG_HASH_MISMATCH = -1978335215   # 0x8A150011 INSTALLER_HASH_MISMATCH
# Outcome buckets for a winget exit (Get-KitWingetOutcome). Codes from winget-cli
# doc/windows/package-manager/winget/returnCodes.md (winget 1.29); 0x80073D06 is the MSIX
# deployment error ERROR_INSTALL_PACKAGE_DOWNGRADE (a higher version is already installed).
#   current   = nothing to do                   restart   = installed, Windows restart needed
#   busy      = the app is in use (close it)    transient = network/source hiccup, one automatic retry
#   reinstall = installer type changed          pinned    = `winget pin`, left alone
#   policy    = blocked by group policy         otherver  = another version is installed
#   hash      = installer hash mismatch (winget's catalogue is behind the vendor)
$script:WgBucketCodes = [ordered]@{
    current   = @('8A15002B', '8A15004F', '8A150061', '8A15010E', '80073D06')
    restart   = @('8A150109', '8A15010B')
    busy      = @('8A150101', '8A150103', '8A150111')
    transient = @('8A150008', '8A15006D', '8A150102', '8A150107', '8A15007F')
    reinstall = @('8A15008E')
    pinned    = @('8A150068')
    policy    = @('8A15001B', '8A15001C')
    otherver  = @('8A15010D')
    hash      = @('8A150011')
}
$script:WgBucket = @{}
foreach ($b in @($script:WgBucketCodes.Keys)) { foreach ($hx in $script:WgBucketCodes[$b]) { $script:WgBucket[[Convert]::ToInt32($hx, 16)] = $b } }
$script:RetryDelaySec = 5          # pause before the one automatic retry of a transient winget error (tests: 0)
$script:SourceUpdated = $false     # `winget source update` ran in this run (once per run, only after a hash mismatch)
$script:UninstallCache = $null     # Add/Remove Programs entries, read once per run (in-use check)
$script:SelfChain = $null          # this process and its parents (never "in use" blockers)
$script:UA          = 'my-win-kit (PowerShell)'
$script:LastUpgradeRaw = $null   # raw `winget upgrade` lines from the last Get-KitUpdates
$script:LastFailLine = ''        # the line that names the problem in the last failed script/updater run
$script:LastOutput = @()         # full output of the last script/updater run (SAC and verify checks)
$script:CliTimeoutSec = 600      # default time limit (s) for CLI updaters, non-interactive scripts and npm

try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}

# ---------------------------------------------------------------- setup

function Get-KitProp($Object, [string]$Name) {
    <# An optional property, $null when the object has none (StrictMode-safe for hand-built package objects). #>
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) { return $Object[$Name] }
    $pp = $Object.PSObject.Properties[$Name]
    if ($pp) { return $pp.Value }
    return $null
}

function ConvertTo-KitPackage($h, [hashtable]$Order, [string]$Origin = 'config') {
    # Indexer access: optional keys are simply $null (StrictMode-safe)
    return [pscustomobject]@{
        Id = [int]$h['Id']; Name = [string]$h['Name']; Group = [string]$h['Group']; GroupOrder = $Order[[string]$h['Group']]
        Default = [bool]$h['On']; On = [bool]$h['On']
        Method = [string]$h['Method']; Ref = [string]$h['Ref']; Desc = [string]$h['Desc']
        AI = [bool]$h['AI']; Interactive = [bool]$h['Interactive']
        Update = $h['Update']; ScriptArgs = $h['ScriptArgs']; Version = $h['Version']; Exe = $h['Exe']; Appx = $h['Appx']
        Uninstall = $h['Uninstall']; Fallback = $h['Fallback']; Requires = $h['Requires']
        Elevated = [bool]$h['Elevated']; Shell = $h['Shell']; Detect = $h['Detect']
        NoAdmin = [bool]$h['NoAdmin']; SelfUpdates = [bool]$h['SelfUpdates']; Unsigned = [bool]$h['Unsigned']
        InstallerType = $h['InstallerType']; Scope = $h['Scope']; HashNote = $h['HashNote']
        Origin = $Origin
    }
}

# ================================================================ configuration (GitHub is the home, read-only)
# config/catalog.json, config/settings.json and config/winget-id-overrides.json live in the
# GitHub repo (public). Every deployed copy reads the latest at start-up and caches it.
# The menu never writes config: changes are made by hand in the repo.
#   read: GitHub raw URL -> cache -> bundled copy (-> built-in defaults for settings/overrides)
# Test/override hooks: MYWINKIT_REPO (owner/name), MYWINKIT_BRANCH, MYWINKIT_CONFIG_URL
# (base URL or file:/// folder for reads).

$script:Repo = if ($env:MYWINKIT_REPO) { $env:MYWINKIT_REPO } else { '1nst4ll/my-win-kit' }
$script:Branch = if ($env:MYWINKIT_BRANCH) { $env:MYWINKIT_BRANCH } else { 'main' }
$script:ConfigFiles = @('catalog.json', 'settings.json', 'winget-id-overrides.json', 'terminal.json', 'tailnet.json')
$script:Config = @{}          # file name -> parsed document (ordered hashtables)
$script:ConfigSource = @{}    # file name -> @{ Kind = github|cache|bundled|default; Detail }
$script:Warnings = [System.Collections.Generic.List[string]]::new()

function Get-KitConfigBaseUrl {
    if ($env:MYWINKIT_CONFIG_URL) { return $env:MYWINKIT_CONFIG_URL.TrimEnd('/') }
    return "https://raw.githubusercontent.com/$($script:Repo)/$($script:Branch)/config"
}
function Get-KitCacheDir { return (Join-Path $script:StateDir 'cache') }

function ConvertTo-KitHashtable($o) {
    <# ConvertFrom-Json output -> ordered hashtables / arrays (5.1 has no -AsHashtable). #>
    if ($null -eq $o) { return $null }
    if ($o -is [System.Management.Automation.PSCustomObject]) {
        $h = [ordered]@{}; foreach ($p in $o.PSObject.Properties) { $h[$p.Name] = ConvertTo-KitHashtable $p.Value }; return $h
    }
    if ($o -is [System.Collections.IList] -and $o -isnot [string]) { return , @($o | ForEach-Object { ConvertTo-KitHashtable $_ }) }
    return $o
}

function ConvertTo-KitJsonValue($v) {
    <# Compact JSON, ASCII-only (non-ASCII as \uXXXX) and identical in 5.1 and pwsh. #>
    if ($null -eq $v) { return 'null' }
    if ($v -is [bool]) { if ($v) { return 'true' } else { return 'false' } }
    if ($v -is [int] -or $v -is [long] -or $v -is [int16] -or $v -is [byte]) { return [string]$v }
    if ($v -is [double] -or $v -is [decimal] -or $v -is [single]) { return $v.ToString([Globalization.CultureInfo]::InvariantCulture) }
    if ($v -is [string] -or $v -is [char]) {
        if ([string]$v -match '^[\x20\x21\x23-\x5B\x5D-\x7E]*$') { return '"' + $v + '"' }   # plain ASCII: nothing to escape
        $sb = [Text.StringBuilder]::new('"')
        foreach ($ch in ([string]$v).ToCharArray()) {
            $n = [int]$ch
            if ($ch -eq '"') { [void]$sb.Append('\"') } elseif ($ch -eq '\') { [void]$sb.Append('\\') }
            elseif ($n -lt 32 -or $n -gt 126) { [void]$sb.Append(('\u{0:x4}' -f $n)) } else { [void]$sb.Append($ch) }
        }
        return $sb.Append('"').ToString()
    }
    if ($v -is [System.Collections.IDictionary]) {
        return '{ ' + ((@($v.PSBase.Keys) | ForEach-Object { (ConvertTo-KitJsonValue ([string]$_)) + ': ' + (ConvertTo-KitJsonValue $v[$_]) }) -join ', ') + ' }'
    }
    if ($v -is [System.Collections.IEnumerable]) { return '[' + ((@($v) | ForEach-Object { ConvertTo-KitJsonValue $_ }) -join ', ') + ']' }
    return ConvertTo-KitJsonValue ([string]$v)
}

function ConvertTo-KitJsonDocument($doc) {
    <# Top-level object, one array item / one map entry per line: small, readable git diffs. #>
    $lines = [System.Collections.Generic.List[string]]::new(); $lines.Add('{')
    $keys = @($doc.PSBase.Keys)   # PSBase: a JSON key named "keys" must not hide the property
    for ($i = 0; $i -lt $keys.Count; $i++) {
        $k = $keys[$i]; $v = $doc[$k]; $comma = if ($i -lt $keys.Count - 1) { ',' } else { '' }
        $isMapOfMaps = $v -is [System.Collections.IDictionary] -and @($v.PSBase.Values | Where-Object { $_ -is [System.Collections.IDictionary] }).Count -gt 0
        if ($v -is [System.Collections.IList] -and $v -isnot [string] -and @($v).Count -gt 0) {
            $lines.Add("  $(ConvertTo-KitJsonValue ([string]$k)): [")
            $arr = @($v); for ($j = 0; $j -lt $arr.Count; $j++) { $lines.Add("    $(ConvertTo-KitJsonValue $arr[$j])$(if ($j -lt $arr.Count - 1) { ',' })") }
            $lines.Add("  ]$comma")
        } elseif ($isMapOfMaps -and $v.PSBase.Count -gt 0) {
            $lines.Add("  $(ConvertTo-KitJsonValue ([string]$k)): {")
            $mk = @($v.PSBase.Keys); for ($j = 0; $j -lt $mk.Count; $j++) { $lines.Add("    $(ConvertTo-KitJsonValue ([string]$mk[$j])): $(ConvertTo-KitJsonValue $v[$mk[$j]])$(if ($j -lt $mk.Count - 1) { ',' })") }
            $lines.Add("  }$comma")
        } else {
            $lines.Add("  $(ConvertTo-KitJsonValue ([string]$k)): $(ConvertTo-KitJsonValue $v)$comma")
        }
    }
    $lines.Add('}')
    return ($lines -join "`n") + "`n"
}

function ConvertFrom-KitJsonText([string]$Text) {
    $o = $Text | ConvertFrom-Json -ErrorAction Stop
    if ($null -eq $o) { throw 'empty document' }
    return ConvertTo-KitHashtable $o
}

function Test-KitConfigDoc([string]$Name, $Doc) {
    <# Minimal shape check so a broken file never reaches the menus. #>
    if ($Doc -isnot [System.Collections.IDictionary]) { throw 'not a JSON object' }
    if ($Name -eq 'catalog.json') {
        if (-not $Doc.Contains('Groups') -or -not $Doc.Contains('Packages')) { throw 'catalog.json needs Groups and Packages' }
        if (@($Doc['Packages']).Count -lt 1) { throw 'catalog.json has no packages' }
    }
    if ($Name -eq 'terminal.json' -and -not $Doc['defaultProfile']) { throw 'terminal.json needs defaultProfile' }
    if ($Name -eq 'terminal.json' -and $Doc.Contains('machines')) {
        foreach ($m in @($Doc['machines'])) {
            if ($m -isnot [System.Collections.IDictionary]) { throw 'terminal.json machines: each entry must be an object' }
            if (-not "$($m['label'])") { throw 'terminal.json machines: each entry needs a label' }
            $mt = $m['match']
            if ($mt -isnot [System.Collections.IDictionary]) { throw "terminal.json machines '$($m['label'])': needs match" }
            $hs = @($mt['uuidSha256']) + @($mt['serialSha256']) | Where-Object { $_ }
            if (-not @($hs).Count) { throw "terminal.json machines '$($m['label'])': match needs uuidSha256 or serialSha256" }
            foreach ($h in @($hs)) { if ("$h" -cnotmatch '^[0-9a-f]{64}$') { throw "terminal.json machines '$($m['label'])': hashes are 64 lowercase hex characters (SHA-256), never raw ids" } }
            foreach ($pr in @($m['profiles'])) { if ($pr -isnot [System.Collections.IDictionary] -or -not $pr['guid']) { throw "terminal.json machines '$($m['label'])': every profile needs a guid" } }
        }
    }
    if ($Name -eq 'tailnet.json') {
        # a wide-open range would expose SSH/RDP: a bad copy on GitHub falls back to the cache / bundled copy
        $al = @($Doc['allowFrom'] | Where-Object { "$_" })
        if (-not $al.Count) { throw 'tailnet.json needs allowFrom' }
        foreach ($a in $al) { if ($script:TailnetWide -contains "$a".Trim().ToLowerInvariant()) { throw "tailnet.json allowFrom must not contain '$a'" } }
        foreach ($k in @($Doc['authorizedKeys'])) { if ("$k" -notmatch '^(ssh-|ecdsa-|sk-)\S+ [A-Za-z0-9+/=]+$') { throw 'tailnet.json authorizedKeys: public keys only, as "<type> <base64>" (no comments)' } }
    }
    return $true
}

function Read-KitConfigFile([string]$Name, [string]$KitRoot, [switch]$Offline) {
    <# Latest config: GitHub -> cache -> bundled. Updates $script:Config / $script:ConfigSource. #>
    $cache = Join-Path (Get-KitCacheDir) $Name
    $doc = $null; $src = $null
    if (-not $Offline -and -not $script:NetworkDown) {
        $base = Get-KitConfigBaseUrl
        try {
            if ($base -like 'file:*') { $text = [IO.File]::ReadAllText(([Uri]"$base/$Name").LocalPath) }
            else { $text = (Invoke-WebRequest -Uri "$base/$Name" -UseBasicParsing -TimeoutSec 4 -UserAgent $script:UA -Headers @{ 'Cache-Control' = 'no-cache' }).Content }
            if ($text -is [byte[]]) { $text = [Text.Encoding]::UTF8.GetString($text) }
            $doc = ConvertFrom-KitJsonText $text; [void](Test-KitConfigDoc $Name $doc)
            $src = @{ Kind = 'github'; Detail = $base }
        } catch {
            $msg = $_.Exception.Message
            $is404 = $msg -match '404|Not Found'
            if (-not $is404 -and $base -notlike 'file:*') { $script:NetworkDown = $true }   # offline: skip the other files' timeouts
            Write-KitRunLog "config: $Name from $base failed: $msg"
            $doc = $null
        }
        if ($doc) {
            try {
                if (-not (Test-Path -LiteralPath (Get-KitCacheDir))) { New-Item -ItemType Directory -Path (Get-KitCacheDir) -Force | Out-Null }
                [IO.File]::WriteAllText($cache, (ConvertTo-KitJsonDocument $doc), [Text.UTF8Encoding]::new($false))
            } catch {}
        }
    }
    if (-not $doc -and (Test-Path -LiteralPath $cache)) {
        try {
            $doc = ConvertFrom-KitJsonText ([IO.File]::ReadAllText($cache)); [void](Test-KitConfigDoc $Name $doc)
            $src = @{ Kind = 'cache'; Detail = (Get-Item -LiteralPath $cache).LastWriteTime.ToString('yyyy-MM-dd HH:mm') }
        } catch {
            $script:Warnings.Add("Cached $Name is damaged ($($_.Exception.Message)) - using the copy that came with the kit.")
            $doc = $null
        }
    }
    if (-not $doc) {
        $b = Join-Path $KitRoot "config\$Name"
        try { $doc = ConvertFrom-KitJsonText ([IO.File]::ReadAllText($b)); [void](Test-KitConfigDoc $Name $doc); $src = @{ Kind = 'bundled'; Detail = $b } }
        catch {
            if ($Name -eq 'catalog.json') { throw "No usable catalog.json (GitHub, cache and $b all failed): $($_.Exception.Message)" }
            $doc = [ordered]@{ schema = 1 }; $src = @{ Kind = 'default'; Detail = 'built-in defaults' }
        }
    }
    $script:Config[$Name] = $doc
    $script:ConfigSource[$Name] = $src
}

function Initialize-Kit {
    <#
    Load the configuration (catalog, settings, learned winget-ID heals) from
    GitHub / cache / the bundled copy and build the package list. -Offline
    skips the network (tests, or a PC known to be offline).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$KitRoot, [switch]$Offline)
    $script:KitRoot = $KitRoot
    $script:Warnings = [System.Collections.Generic.List[string]]::new()
    $script:NetworkDown = $false
    foreach ($n in $script:ConfigFiles) { Read-KitConfigFile -Name $n -KitRoot $KitRoot -Offline:$Offline }
    $script:BaseData = $script:Config['catalog.json']
    $script:Direct = $script:BaseData['Direct']
    Update-KitOverrides
    Update-KitCatalog
    $src = $script:ConfigSource['catalog.json']
    Write-KitRunLog "config: catalog from $($src.Kind) ($($src.Detail)); settings from $($script:ConfigSource['settings.json'].Kind); overrides from $($script:ConfigSource['winget-id-overrides.json'].Kind)"
    return $script:Catalog
}

function Update-KitOverrides {
    <# Learned heals = config/winget-id-overrides.json + the ones this PC learned itself. #>
    $script:Overrides = @{}
    $o = $script:Config['winget-id-overrides.json']
    if ($o -and $o.Contains('overrides') -and $o['overrides']) { foreach ($k in @($o['overrides'].Keys)) { $script:Overrides[[string]$k] = [string]$o['overrides'][$k] } }
    foreach ($kv in (Get-KitLocalOverrides).GetEnumerator()) { $script:Overrides[$kv.Key] = $kv.Value }
}

function Update-KitCatalog {
    <# Build groups + package list from the catalog document (Removed entries stay hidden). #>
    $cat = $script:BaseData
    $groups = @($cat['Groups'] | ForEach-Object { [pscustomobject]@{ Key = [string]$_['Key']; Label = [string]$_['Label']; Letter = [string]$_['Letter'] } })
    $post = @($groups | Where-Object Key -eq 'POST')
    $script:Groups = @(@($groups | Where-Object Key -ne 'POST') + $post)
    $order = @{}
    for ($i = 0; $i -lt $script:Groups.Count; $i++) { $order[$script:Groups[$i].Key] = $i }
    $mk = {
        param($h)
        if (-not $order.ContainsKey([string]$h['Group'])) { $h['Group'] = 'OTHR' }
        $p = ConvertTo-KitPackage $h $order
        if ($p.Method -in 'winget', 'msstore') {
            $hops = 0
            while ($script:Overrides.ContainsKey($p.Ref) -and $hops -lt 5) {
                $nv = $script:Overrides[$p.Ref]
                if ($nv -like 'msstore:*') { $p.Method = 'msstore'; $p.Ref = $nv.Substring(8) } else { $p.Ref = $nv }
                $hops++
            }
        }
        $p
    }
    $script:Catalog = @(foreach ($h in @($cat['Packages'])) { & $mk $h })
}

function Get-KitVersion { return $script:KitVersion }
function Get-KitGroups { return $script:Groups }
function Get-KitCatalog { return $script:Catalog }
function Get-KitWarnings { return @($script:Warnings) }
function Get-KitLogPath { return $script:LogPath }
function Get-KitOverrideCount { return $script:Overrides.Count }
function Get-KitSetting([string]$Name, $Default = $null) {
    $s = $script:Config['settings.json']
    if ($s -and $s.Contains($Name)) { return $s[$Name] }
    return $Default
}

function Get-KitConfigInfo {
    <# Where the config came from + the heals this PC learned (for the banner and Settings). #>
    $src = $script:ConfigSource['catalog.json']
    return [pscustomobject]@{
        Repo = $script:Repo; Branch = $script:Branch; Kind = $src.Kind; Detail = $src.Detail
        LocalFixes = (Get-KitLocalOverrides).Count; LocalFixesFile = (Get-KitLocalOverridesFile); Warnings = @($script:Warnings)
    }
}

function Get-KitLocalOverridesFile { return (Join-Path (Get-KitCacheDir) 'local-overrides.json') }

function Get-KitLocalOverrides {
    <# Heals learned on this PC (old -> new). Never pushed: copy them into config/winget-id-overrides.json by hand. #>
    $f = Get-KitLocalOverridesFile
    $h = @{}
    if (Test-Path -LiteralPath $f) { try { $d = ConvertFrom-KitJsonText ([IO.File]::ReadAllText($f)); foreach ($k in @($d.Keys)) { $h[[string]$k] = [string]$d[$k] } } catch {} }
    return $h
}

function Get-KitRunOrder {
    <# Selected packages in install order: catalogue group order, POST always last. #>
    param([object[]]$Packages)
    return @($Packages | Sort-Object @{ Expression = { if ($_.Group -eq 'POST') { 1 } else { 0 } } }, GroupOrder, Id)
}

function Test-KitAdmin {
    <# This process runs elevated. Testing: MYWINKIT_SIMULATE_ADMIN=1|0. #>
    if ($env:MYWINKIT_SIMULATE_ADMIN -eq '1') { return $true }
    if ($env:MYWINKIT_SIMULATE_ADMIN -eq '0') { return $false }
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-KitWinget { return [bool](Get-Command winget -ErrorAction SilentlyContinue) }

function Get-KitArch {
    if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64' -or $env:PROCESSOR_ARCHITEW6432 -eq 'ARM64') { return 'arm64' }
    return 'x64'
}

function Update-KitPath {
    <# Reload PATH from the registry so tools installed earlier in this run (Git, Node) are found. #>
    $m = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $u = [Environment]::GetEnvironmentVariable('Path', 'User')
    $env:Path = (@($m, $u) | Where-Object { $_ }) -join ';'
}

# ---------------------------------------------------------------- log + state

function Start-KitLog {
    $dir = Join-Path $env:TEMP 'my-win-kit'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    # the PID keeps two runs that start in the same second apart (e.g. a test run next to a real one)
    $script:LogPath = Join-Path $dir ('install-{0:yyyyMMdd-HHmmss}-{1}.log' -f (Get-Date), $PID)
    $script:SourceUpdated = $false; $script:UninstallCache = $null   # once per run
    Write-KitLog "my-win-kit run on $env:COMPUTERNAME, PowerShell $($PSVersionTable.PSVersion)"
    return $script:LogPath
}

function Write-KitLog {
    param([string]$Text)
    if (-not $script:LogPath) { return }
    try { Add-Content -LiteralPath $script:LogPath -Value ('{0:HH:mm:ss} {1}' -f (Get-Date), $Text) -Encoding UTF8 } catch {}
}

function Write-KitRunLog {
    <#
    Debug log of WHICH front-end ran and why: one file per run in
    <state dir>\logs\ (default %LOCALAPPDATA%\my-win-kit\logs). The loader
    creates the file and passes it in MYWINKIT_RUNLOG; a menu started
    directly creates its own.
    #>
    param([string]$Text)
    try {
        if (-not $env:MYWINKIT_RUNLOG) {
            $dir = Join-Path $script:StateDir 'logs'
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            $env:MYWINKIT_RUNLOG = Join-Path $dir ('run-{0:yyyyMMdd-HHmmss}-{1}.log' -f (Get-Date), $PID)
        }
        Add-Content -LiteralPath $env:MYWINKIT_RUNLOG -Value ('{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $PID, $Text) -Encoding UTF8
    } catch {}
}

function Get-KitState {
    <# Per-PC preferences: last selection, settings. Never synced. #>
    $f = Join-Path $script:StateDir 'state.json'
    $s = [pscustomobject]@{ LastSelection = @(); LastFailed = @(); RemoveShortcuts = $true }
    if (Test-Path -LiteralPath $f) {
        try {
            $j = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json
            if ($null -ne $j.LastSelection)   { $s.LastSelection = @($j.LastSelection | ForEach-Object { [int]$_ }) }
            if ($null -ne $j.LastFailed)      { $s.LastFailed = @($j.LastFailed | ForEach-Object { [int]$_ }) }
            if ($null -ne $j.RemoveShortcuts) { $s.RemoveShortcuts = [bool]$j.RemoveShortcuts }
        } catch {}
    }
    return $s
}

function Save-KitState {
    param([Parameter(Mandatory)]$State)
    try {
        if (-not (Test-Path -LiteralPath $script:StateDir)) { New-Item -ItemType Directory -Path $script:StateDir -Force | Out-Null }
        $State | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $script:StateDir 'state.json') -Encoding UTF8
    } catch {}
}

# ---------------------------------------------------------------- detection

function Get-KitUninstallEntries {
    $keys = @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
              'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
              'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*')
    return @(Get-ItemProperty -Path $keys -ErrorAction SilentlyContinue |
        Where-Object { $_.PSObject.Properties['DisplayName'] -and $_.DisplayName } |
        ForEach-Object {
            $v = $null; if ($_.PSObject.Properties['DisplayVersion']) { $v = $_.DisplayVersion }
            $loc = ''; if ($_.PSObject.Properties['InstallLocation']) { $loc = [string]$_.InstallLocation }
            $ico = ''; if ($_.PSObject.Properties['DisplayIcon']) { $ico = [string]$_.DisplayIcon }
            [pscustomobject]@{ Name = $_.DisplayName; Version = $v; InstallLocation = $loc; DisplayIcon = $ico }
        })
}

# ---------------------------------------------------------------- in use? (checked before an upgrade, never kills anything)

function Get-KitSelfChain {
    <# This process and its parents (up to 8): the kit's own window never counts as "in use". #>
    if ($null -ne $script:SelfChain) { return $script:SelfChain }
    $ids = @($PID)
    try {
        $cur = $PID
        for ($i = 0; $i -lt 8; $i++) {
            $p = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $cur" -ErrorAction Stop
            if (-not $p -or -not $p.ParentProcessId -or $ids -contains [int]$p.ParentProcessId) { break }
            $cur = [int]$p.ParentProcessId; $ids += $cur
        }
    } catch {}
    $script:SelfChain = $ids
    return $ids
}

function Test-KitUsableFolder {
    <# A folder specific enough to say "this app's files": never a drive root, Program Files, the profile or Windows. #>
    param([string]$Path)
    if (-not $Path) { return $false }
    try { $f = [IO.Path]::GetFullPath($Path.Trim('"', ' ')).TrimEnd('\') } catch { return $false }
    if ($f.Length -le 3) { return $false }
    $broad = @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramW6432, $env:ProgramData, $env:LOCALAPPDATA, $env:APPDATA, $env:USERPROFILE, $env:PUBLIC,
        $(if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'Programs' }), $(if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps' })) |
        Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') }
    foreach ($b in $broad) { if ($f -eq $b) { return $false } }
    if ($env:windir -and ($f -eq $env:windir.TrimEnd('\') -or $f.StartsWith($env:windir.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase))) { return $false }
    return $true
}

function Get-KitInstallFolder {
    <#
    The app's install folder from Add/Remove Programs: the entry that matches the
    catalogue's Uninstall regex, else the DisplayName equal to (or starting with)
    the app's name; its InstallLocation, else the folder of its DisplayIcon .exe.
    '' when unknown or too broad. -Entries injects the ARP list (tests).
    #>
    param([Parameter(Mandatory)]$Package, [object[]]$Entries)
    if ($null -eq $Entries) {
        if ($null -eq $script:UninstallCache) { $script:UninstallCache = @(Get-KitUninstallEntries) }
        $Entries = $script:UninstallCache
    }
    $name = ([string]$Package.Name).TrimEnd([char]0x2026, '.', ' ')
    $hit = $null
    $urx = Get-KitProp $Package 'Uninstall'
    if ($urx) { $hit = @($Entries | Where-Object { $_.Name -match $urx }) | Select-Object -First 1 }
    if (-not $hit -and $name) {
        $hit = @($Entries | Where-Object { $_.Name -eq $name }) | Select-Object -First 1
        if (-not $hit) { $rx = '^' + [regex]::Escape($name) + '(\s|$)'; $hit = @($Entries | Where-Object { $_.Name -match $rx }) | Select-Object -First 1 }
    }
    if (-not $hit) { return '' }
    if (Test-KitUsableFolder $hit.InstallLocation) { return ([IO.Path]::GetFullPath(([string]$hit.InstallLocation).Trim('"', ' ')).TrimEnd('\')) }
    $ico = ([string]$hit.DisplayIcon -replace ',\s*-?\d+\s*$', '').Trim('"', ' ')
    if ($ico -match '(?i)\.exe$') {
        $dir = Split-Path -Parent $ico
        if (Test-KitUsableFolder $dir) { return ([IO.Path]::GetFullPath($dir).TrimEnd('\')) }
    }
    return ''
}

function Get-KitBlockingProcesses {
    <#
    Running programs whose file is inside -Folder (the kit's own process tree
    excluded). -Processes injects @{ Id; Name; Path } objects (tests).
    Returns distinct program names, e.g. 'bash.exe', 'ssh.exe'.
    #>
    param([string]$Folder, [object[]]$Processes)
    if (-not $Folder) { return @() }
    if ($null -eq $Processes) {
        $Processes = @(Get-Process -ErrorAction SilentlyContinue | ForEach-Object {
            $pp = $null; try { $pp = $_.Path } catch {}
            if ($pp) { [pscustomobject]@{ Id = $_.Id; Name = $_.ProcessName; Path = $pp } }
        })
    }
    $self = @(Get-KitSelfChain)
    $pre = $Folder.TrimEnd('\') + '\'
    $names = @($Processes | Where-Object { $_.Path -and ([string]$_.Path).StartsWith($pre, [StringComparison]::OrdinalIgnoreCase) -and $self -notcontains [int]$_.Id } |
        ForEach-Object { Split-Path -Leaf ([string]$_.Path) } | Sort-Object -Unique)
    return $names
}

function Get-KitInUse {
    <# Programs that would block an upgrade of this package (its install folder is in use), or @(). -Entries / -Processes: tests. #>
    param([Parameter(Mandatory)]$Package, [object[]]$Entries, [object[]]$Processes)
    $folder = Get-KitInstallFolder -Package $Package -Entries $Entries
    if (-not $folder) { return @() }
    return @(Get-KitBlockingProcesses -Folder $folder -Processes $Processes)
}

# ---------------------------------------------------------------- Smart App Control

function Test-KitSmartAppControl {
    <#
    Smart App Control is ON (enforcing): HKLM\SYSTEM\CurrentControlSet\Control\CI\Policy
    VerifiedAndReputablePolicyState = 1 (0 = off, 2 = evaluation mode). It blocks
    unsigned programs that have no reputation. Testing: MYWINKIT_SIMULATE_SAC=on|off.
    #>
    if ($env:MYWINKIT_SIMULATE_SAC -eq 'on') { return $true }
    if ($env:MYWINKIT_SIMULATE_SAC -eq 'off') { return $false }
    try { return ([int](Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\CI\Policy' -Name 'VerifiedAndReputablePolicyState' -ErrorAction Stop).VerifiedAndReputablePolicyState -eq 1) } catch { return $false }
}

function Test-KitAppControlBlock {
    <# The output names a Windows Application Control block ("An Application Control policy has blocked this file"). #>
    param([string[]]$Out = @())
    foreach ($l in @($Out)) { if ("$l" -match '(?i)Application Control') { return $true } }
    return $false
}

function Get-KitVersionText {
    <# First dotted version number in a string, or $null. #>
    param([string]$Text)
    $m = [regex]::Match("$Text", '\d+(\.\d+)+')
    if ($m.Success) { return $m.Value }
    return $null
}

function Get-KitToolVersion {
    <# Run a package's Version command (e.g. "claude --version") via its known exe. #>
    param([Parameter(Mandatory)]$Package)
    if ($Package.Detect) { $d = Get-KitDetect -Name $Package.Detect; if ($null -ne $d) { return $d } }   # no child process (hermes --version fetches git)
    if (-not $Package.Version) { return $null }
    $parts = $Package.Version -split '\s+'
    $exe = $parts[0]
    if ($Package.Exe) {
        $full = [Environment]::ExpandEnvironmentVariables($Package.Exe)
        if (Test-Path -LiteralPath $full -PathType Leaf) { $exe = $full }   # a folder only proves the install
    }
    if (-not (Get-Command $exe -ErrorAction SilentlyContinue)) { Update-KitPath }   # installed earlier in this run
    if (-not (Get-Command $exe -ErrorAction SilentlyContinue)) { return $null }
    try {
        $r = Invoke-KitProcess -FilePath $exe -ArgumentList @($parts | Select-Object -Skip 1) -TimeoutSec 20
        if ($r.TimedOut) { return $null }
        if (-not $r.Started) { return $null }
        return (Get-KitVersionText ((@($r.Out) + @($r.Err)) -join "`n"))
    } catch { return $null }
}

function Get-KitInstalled {
    <#
    .SYNOPSIS
        What's installed on this PC. Returns hashtable Id -> version string
        ('' when installed but version unknown). Missing = not installed.
    .DESCRIPTION
        One `winget export` for every winget/msstore ID, then per-package
        checks: Appx name, uninstall DisplayName regex, known exe path.
    #>
    [CmdletBinding()]
    param([object[]]$Packages = $script:Catalog)

    $wg = @{}
    if (Test-KitWinget) {
        $tmp = Join-Path $env:TEMP ('my-win-kit-export-{0}.json' -f [guid]::NewGuid())
        try {
            $null = Invoke-KitProcess -FilePath 'winget' -ArgumentList @('export', '-o', $tmp, '--include-versions', '--accept-source-agreements', '--disable-interactivity') -TimeoutSec 180
            if (Test-Path -LiteralPath $tmp) {
                $j = Get-Content -LiteralPath $tmp -Raw | ConvertFrom-Json
                foreach ($src in @($j.Sources)) {
                    foreach ($pk in @($src.Packages)) {
                        # winget reports odd forms ("> 280.4.5053", "ad 9.8.0"): keep the dotted number
                        $v = ''; if ($pk.PSObject.Properties['Version'] -and $pk.Version) { $v = [string]$pk.Version }
                        $vt = Get-KitVersionText $v; if ($vt) { $v = $vt }
                        $wg[[string]$pk.PackageIdentifier] = $v
                    }
                }
            }
        } catch {
        } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }

    $npm = $null
    if (@($Packages | Where-Object Method -eq 'npm').Count) { $npm = Get-KitNpmGlobals }

    $uninst = $null
    $res = @{}
    foreach ($p in $Packages) {
        $ver = $null
        if ($p.Detect) { $ver = Get-KitDetect -Name $p.Detect }
        if ($null -eq $ver -and $p.Method -eq 'npm' -and $npm -and $npm.ContainsKey($p.Ref)) { $ver = $npm[$p.Ref] }
        if ($null -eq $ver -and $p.Appx) {
            try {
                $ax = Get-AppxPackage -Name $p.Appx -ErrorAction Stop | Select-Object -First 1
                if ($ax) { $ver = [string]$ax.Version }
            } catch {}
        }
        if ($null -eq $ver -and $p.Uninstall) {
            if ($null -eq $uninst) { $uninst = Get-KitUninstallEntries }
            $hit = $uninst | Where-Object { $_.Name -match $p.Uninstall } | Select-Object -First 1
            if ($hit) { $ver = if ($hit.Version) { [string]$hit.Version } else { '' } }
        }
        if ($null -eq $ver -and $p.Exe) {
            if (Test-Path -LiteralPath ([Environment]::ExpandEnvironmentVariables($p.Exe))) {
                $ver = Get-KitToolVersion -Package $p
                if ($null -eq $ver) { $ver = '' }
            }
        }
        if ($null -eq $ver) {
            $wid = $null
            if ($p.Method -in 'winget', 'msstore') { $wid = $p.Ref } elseif ($p.Fallback) { $wid = $p.Fallback }
            if ($wid -and $wg.ContainsKey($wid)) { $ver = $wg[$wid] }
        }
        if ($null -ne $ver) { $res[$p.Id] = $ver }
    }
    return $res
}

# ---------------------------------------------------------------- winget helpers

function Invoke-KitWinget {
    <# Run winget, return @{ Ec; Out }. -DeElevate: at the signed-in user's normal rights (Invoke-KitDeElevated). #>
    param([string[]]$WingetArgs, [switch]$DeElevate)
    Write-KitLog ("winget " + ($WingetArgs -join ' ') + $(if ($DeElevate) { '  (de-elevated)' } else { '' }))
    $r = Invoke-KitChild -FilePath 'winget' -ArgumentList $WingetArgs -DeElevate:$DeElevate
    $out = @(@($r.Out) + @($r.Err))
    $ec = $r.Ec
    $clean = @($out | Where-Object { $_.Trim() -and $_ -match '[A-Za-z]' -and $_ -notmatch '^\s*[\\|/\-]+\s*$' })
    foreach ($l in ($clean | Select-Object -Last 15)) { Write-KitLog "  | $l" }
    Write-KitLog "  exit $ec"
    return @{ Ec = [int]$ec; Out = $clean }
}

function Get-KitWingetFailReason {
    <#
    One readable line for a failed winget run: the last output line that names the
    problem ("Installer failed with exit code: 1"), else the last line, plus the code.
    #>
    param([int]$ExitCode, [string[]]$Out = @())
    $code = 'winget 0x{0:X8}' -f $ExitCode
    $pick = Get-KitFailLine -Out $Out
    if (-not $pick) { $l = @($Out | Where-Object { $_ -and $_.Trim() }); if ($l.Count) { $pick = $l[-1].Trim() } }
    if ($pick) { return "$pick ($code)" }
    return $code
}

function Get-KitFailLine {
    <# The last output line that names a problem (failed, blocked, denied ...), or ''. Shared by winget, scripts and updaters. #>
    param([string[]]$Out = @())
    $lines = @($Out | Where-Object { $_ -and "$_".Trim() } | ForEach-Object { "$_".Trim() } |
        Where-Object { $_ -notmatch '^(Installer log is available|Downloading\s|https?://)' })
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        if ($lines[$i] -match '(?i)fail|error|cancel|denied|blocked|unable|cannot|could not|not (found|applicable|supported|valid|newer|recognized)|no package|in use|restart|timed?\s*out') {
            $s = $lines[$i]; if ($s.Length -gt 120) { $s = $s.Substring(0, 117) + '...' }
            return $s
        }
    }
    return ''
}

function Get-KitWingetOutcome {
    <#
    Classify a winget exit: @{ Status; Reason }. Status = ok, a bucket from
    $script:WgBucketCodes (current, restart, busy, transient, reinstall, pinned,
    policy, otherver, hash) or failed (any other non-zero exit, installed or not).
    #>
    param([int]$ExitCode, [string[]]$Out = @())
    if ($ExitCode -eq 0) { return @{ Status = 'ok'; Reason = '' } }
    $code = 'winget 0x{0:X8}' -f $ExitCode
    $b = $script:WgBucket[$ExitCode]
    switch ($b) {
        'current'   { return @{ Status = 'current'; Reason = '' } }
        'restart'   { return @{ Status = 'restart'; Reason = "installed - restart Windows to finish ($code)" } }
        'busy'      { return @{ Status = 'busy'; Reason = "the app is in use - close it, then retry ($code)" } }
        'reinstall' { return @{ Status = 'reinstall'; Reason = "installer type changed: uninstall + install needed (not done automatically; $code)" } }
        'pinned'    { return @{ Status = 'pinned'; Reason = "pinned with winget pin - left alone ($code)" } }
        'policy'    { return @{ Status = 'policy'; Reason = "blocked by policy ($code)" } }
        'otherver'  { return @{ Status = 'otherver'; Reason = "another version of this app is already installed ($code)" } }
        'hash'      { return @{ Status = 'hash'; Reason = "installer hash mismatch: winget's catalogue is behind the vendor, try later ($code)" } }
        'transient' { return @{ Status = 'transient'; Reason = (Get-KitWingetFailReason -ExitCode $ExitCode -Out $Out) } }
    }
    return @{ Status = 'failed'; Reason = (Get-KitWingetFailReason -ExitCode $ExitCode -Out $Out) }
}

function Get-KitWingetResult {
    <#
    Result status for a winget outcome that is not ok/current: @{ Status; Detail }.
      restart                     -> restart  (done, restart needed; not a failure)
      busy, reinstall, policy, otherver -> blocked (needs a person, never forced)
      pinned                      -> skipped
      hash                        -> failed, or for a SelfUpdates app: skipped when
                                     installed (it updates itself), blocked when not
      transient (after its retry), failed -> failed
    The catalogue's HashNote replaces the hash-mismatch text (Office).
    #>
    param([Parameter(Mandatory)]$Package, [Parameter(Mandatory)][hashtable]$Outcome, [bool]$IsInstalled)
    $why = [string]$Outcome.Reason
    switch ($Outcome.Status) {
        'restart'   { return @{ Status = 'restart'; Detail = $why } }
        'busy'      {
            $code = 'winget'; $m = [regex]::Match($why, 'winget 0x[0-9A-F]{8}'); if ($m.Success) { $code = $m.Value }
            return @{ Status = 'blocked'; Detail = ($Package.Name + ' is in use - close it, then Retry (' + $code + ')') }
        }
        'reinstall' { return @{ Status = 'blocked'; Detail = $why } }
        'policy'    { return @{ Status = 'blocked'; Detail = $why } }
        'otherver'  { return @{ Status = 'blocked'; Detail = "$why - uninstall it or update it from the app" } }
        'pinned'    { return @{ Status = 'skipped'; Detail = $why } }
        'hash'      {
            $note = Get-KitProp $Package 'HashNote'; if ($note) { $why = "$note (winget 0x8A150011)" }
            if (Get-KitProp $Package 'SelfUpdates') {
                if ($IsInstalled) { return @{ Status = 'skipped'; Detail = "updates itself; $why" } }
                return @{ Status = 'blocked'; Detail = $why }
            }
            return @{ Status = 'failed'; Detail = $why }
        }
    }
    return @{ Status = 'failed'; Detail = $why }
}

function Update-KitWingetSource {
    <# `winget source update`, once per run (only after a hash mismatch). Returns $true when it ran now. #>
    if ($script:SourceUpdated) { return $false }
    $script:SourceUpdated = $true
    Write-KitLog 'winget source update  (after an installer hash mismatch)'
    $r = Invoke-KitProcess -FilePath 'winget' -ArgumentList @('source', 'update', '--disable-interactivity') -TimeoutSec 120
    Write-KitLog "  exit $($r.Ec)"
    return $true
}

function Get-KitInstallerUrl {
    <# Installer URL winget would download for one version (`winget show --version`), or ''. The installer section comes last. #>
    param([string]$WId, [string]$Version, [string]$Method)
    $sa = @('show', '--id', $WId, '--exact', '--disable-interactivity', '--accept-source-agreements')
    if ($Version) { $sa += @('--version', $Version) }
    if ($Method -eq 'msstore') { $sa += @('--source', 'msstore') } else { $sa += @('--source', 'winget') }
    $url = ''
    foreach ($l in (Get-KitWingetRaw $sa)) {
        if ($l -match '(?i)^\s*Installer\s*Url:\s*(https?://\S+)') { return $Matches[1] }
        if ($l -match ':\s*(https?://\S+)\s*$') { $url = $Matches[1] }
    }
    return $url
}

function Test-KitSharedInstallerUrl {
    <#
    Every listed version downloads from the same URL (Chrome, Office: the vendor
    replaces one file in place), so older versions cannot heal a broken download.
    Compares the newest two versions; $false when unknown.
    #>
    param([string]$WId, [string]$Method, [string[]]$Versions)
    $v = @($Versions | Select-Object -First 2)
    if ($v.Count -lt 2) { return $false }
    $a = Get-KitInstallerUrl -WId $WId -Version $v[0] -Method $Method
    $b = Get-KitInstallerUrl -WId $WId -Version $v[1] -Method $Method
    return [bool]($a -and $a -eq $b)
}

function Get-KitWingetRows {
    <# Parse an aligned winget table (Name | Id | Version ...) into Name/Id pairs. #>
    param([string[]]$Raw)
    $sep = -1
    for ($j = 0; $j -lt $Raw.Count; $j++) { if ($Raw[$j] -match '^-{4,}') { $sep = $j; break } }
    if ($sep -lt 1) { return @() }
    $hdr = $Raw[$sep - 1]
    $iId = $hdr.IndexOf('Id'); $iVer = $hdr.IndexOf('Version')
    if ($iId -lt 1 -or $iVer -le $iId) { return @() }
    $rows = @()
    for ($j = $sep + 1; $j -lt $Raw.Count; $j++) {
        $ln = "$($Raw[$j])"
        if ($ln.Length -le $iId -or -not $ln.Trim()) { continue }
        $id = $ln.Substring($iId, [Math]::Min($iVer - $iId, $ln.Length - $iId)).Trim()
        if ($id) { $rows += [pscustomobject]@{ Name = $ln.Substring(0, $iId).Trim(); Id = $id } }
    }
    return $rows
}

function Get-KitWingetRaw {
    param([string[]]$WingetArgs)
    $r = Invoke-KitProcess -FilePath 'winget' -ArgumentList $WingetArgs -TimeoutSec 120   # read-only queries only (list/show/upgrade list/pin list)
    if ($r.Ec -ne 0) { return @() }
    return @($r.Out)
}

function Get-KitPkgVersion {
    <# Installed version of a winget/msstore ID via `winget list`, or $null. #>
    param([string]$WId, [string]$Method)
    if (-not $WId) { return $null }
    $la = @('list', '--id', $WId, '--exact', '--disable-interactivity', '--accept-source-agreements')
    if ($Method -eq 'msstore') { $la += @('--source', 'msstore') }
    $raw = @(Get-KitWingetRaw $la)
    $sep = -1
    for ($j = 0; $j -lt $raw.Count; $j++) { if ($raw[$j] -match '^-{4,}') { $sep = $j; break } }
    if ($sep -lt 1 -or ($sep + 1) -ge $raw.Count) { return $null }
    $hdr = $raw[$sep - 1]; $dl = $raw[$sep + 1]
    $vi = $hdr.IndexOf('Version'); if ($vi -lt 0) { return $null }
    $ai = $hdr.IndexOf('Available'); $si = $hdr.IndexOf('Source')
    if ($si -lt 0) { $si = $hdr.Length }
    $vEnd = if ($ai -gt 0) { $ai } else { $si }
    if ($dl.Length -le $vi) { return '' }
    return $dl.Substring($vi, [Math]::Min($vEnd - $vi, $dl.Length - $vi)).Trim()
}

function Save-KitOverride {
    <#
    A learned heal (old -> new), kept on this PC only (cache\local-overrides.json)
    and applied at every start. The kit never pushes it: Settings shows the file,
    so it can be copied into config/winget-id-overrides.json in the repo.
    #>
    param([string]$Old, [string]$New)
    $script:Overrides[$Old] = $New
    try {
        $loc = Get-KitLocalOverrides; $loc[$Old] = $New
        if (-not (Test-Path -LiteralPath (Get-KitCacheDir))) { New-Item -ItemType Directory -Path (Get-KitCacheDir) -Force | Out-Null }
        $o = [ordered]@{}; foreach ($k in ($loc.Keys | Sort-Object)) { $o[$k] = $loc[$k] }
        [IO.File]::WriteAllText((Get-KitLocalOverridesFile), (ConvertTo-KitJsonDocument $o), [Text.UTF8Encoding]::new($false))
    } catch {}
    Write-KitRunLog "heal: learned $Old -> $New (kept on this PC: $(Get-KitLocalOverridesFile))"
}
function Find-KitReplacementId {
    <#
    Heal 1: a winget ID vanished (publisher rename, edition/version split).
    Scores search hits on: old-ID prefix, same tail segment, display-name
    match; penalises pre-release channels. Returns the best ID or $null.
    #>
    param($Package)
    $oldId   = $Package.Ref
    $oldBase = $oldId -replace '\.\d+$', ''
    $oldTail = ($oldBase -split '\.')[-1]
    $queries = if ($Package.Method -eq 'msstore') { @($Package.Name) } else { @(@($oldTail, $Package.Name) | Select-Object -Unique) }

    $best = $null; $bestScore = 0
    foreach ($q in $queries) {
        $sa = @('search', $q, '--disable-interactivity', '--accept-source-agreements')
        if ($Package.Method -eq 'msstore') { $sa += @('--source', 'msstore') } else { $sa += @('--source', 'winget') }
        foreach ($row in (Get-KitWingetRows -Raw (Get-KitWingetRaw $sa))) {
            $name = $row.Name; $id = $row.Id
            if ($id -eq $oldId) { continue }
            $s = 0
            if     ($id -like "$oldId.*")                                   { $s += 6 }
            elseif ($oldBase -ne $oldId -and $id -like "$oldBase.*")        { $s += 6 }
            if (($id -split '\.')[-1] -eq $oldTail)                         { $s += 4 }
            if     ($name -eq $Package.Name)                                { $s += 3 }
            elseif ($name -like "$($Package.Name)*" -or $Package.Name -like "$name*") { $s += 1 }
            if ($id -match '(?i)pre-?release|beta|nightly|canary|preview|insider') { $s -= 3 }
            if ($s -gt $bestScore) { $bestScore = $s; $best = $id }
            elseif ($s -eq $bestScore -and $best -and $s -gt 0) {
                $a = [regex]::Match($id, '\.(\d+)$').Groups[1].Value
                $b = [regex]::Match($best, '\.(\d+)$').Groups[1].Value
                if ($a -and $b -and [int]$a -gt [int]$b) { $best = $id }
            }
        }
        if ($bestScore -ge 4) { break }
    }
    if ($bestScore -ge 3) { return $best }
    return $null
}

function Test-KitDownloadFail {
    <# Heal 2 trigger: manifest resolved but its installer download is dead. #>
    param([string[]]$Out)
    $rx = '0x80190194|\(404\)|0x8A150011|hash\s+.*mismatch|installer\s+hash'
    foreach ($o in $Out) { if ($o -match $rx) { return $true } }
    return $false
}

function Get-KitPkgVersions {
    <# Catalogue versions for an ID, newest first. #>
    param([string]$WId, [string]$Method)
    $va = @('show', '--id', $WId, '--exact', '--versions', '--disable-interactivity', '--accept-source-agreements')
    if ($Method -eq 'msstore') { $va += @('--source', 'msstore') }
    $raw = @(Get-KitWingetRaw $va)
    $sep = -1
    for ($j = 0; $j -lt $raw.Count; $j++) { if ($raw[$j] -match '^-{4,}') { $sep = $j; break } }
    if ($sep -lt 0 -or ($sep + 1) -ge $raw.Count) { return @() }
    return @($raw[($sep + 1)..($raw.Count - 1)] | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -ne 'Unknown' })
}

function Find-KitStoreFallback {
    <# Heal 2b: the same app in the Microsoft Store (independent CDN). #>
    param($Package)
    $sa = @('search', $Package.Name, '--source', 'msstore', '--disable-interactivity', '--accept-source-agreements')
    foreach ($row in (Get-KitWingetRows -Raw (Get-KitWingetRaw $sa))) {
        if ($row.Name -eq $Package.Name -or $row.Name -like "*$($Package.Name)*" -or $Package.Name -like "*$($row.Name)*") { return $row.Id }
    }
    return $null
}

function Get-KitWingetInstallArgs {
    <#
    `winget install` (or `winget upgrade` with -Upgrade) arguments. The source is
    always named (winget items: the community source only, so msstore lookups and
    duplicate matches never happen). -InstallerType / -Scope (catalogue
    InstallerType / Scope) are for a FRESH install only: an upgrade keeps the
    installer type and scope that is already there.
    Never: --force, --ignore-security-hash, --include-unknown, --all.
    #>
    param([string]$WId, [string]$Method, [string]$Version = '', [string]$InstallerType = '', [string]$Scope = '', [switch]$Upgrade)
    $verb = if ($Upgrade) { 'upgrade' } else { 'install' }
    $a = @($verb, '--id', $WId, '--exact', '--silent', '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')
    if ($Version) { $a += @('--version', $Version) }
    if ($Method -eq 'msstore') { $a += @('--source', 'msstore') } else { $a += @('--source', 'winget') }
    if (-not $Upgrade -and $InstallerType) { $a += @('--installer-type', $InstallerType) }
    if (-not $Upgrade -and $Scope) { $a += @('--scope', $Scope) }
    return $a
}

# ---------------------------------------------------------------- direct downloads

function Resolve-KitDirect {
    <#
    .SYNOPSIS
        Latest official installer for a Direct key: @{ Url; Version; FileName; Signer; Args }.
        Throws when the vendor page no longer matches the pattern.
    #>
    param([Parameter(Mandatory)][string]$Key)
    $d = $script:Direct[$Key]
    if (-not $d) { throw "unknown direct key '$Key'" }
    $arch = Get-KitArch
    $pat = $d.Pattern.Replace('{arch}', $d.Arch[$arch])
    if ($d.Contains('Arch2')) { $pat = $pat.Replace('{arch2}', $d.Arch2[$arch]) }
    $page = (Invoke-WebRequest -Uri $d.Page -UseBasicParsing -UserAgent $script:UA -TimeoutSec 30).Content
    $m = [regex]::Match($page, $pat)
    if (-not $m.Success) { throw "no $arch installer link found on $($d.Page)" }
    $url = $m.Value
    return [pscustomobject]@{
        Url = $url; Version = $m.Groups[1].Value
        FileName = [Uri]::UnescapeDataString(($url -split '/')[-1])
        Signer = $d.Signer; Args = $d.Args
    }
}

function Test-KitVersionCurrent {
    <# $true when Installed >= Latest (numeric compare on dotted parts). #>
    param([string]$Installed, [string]$Latest)
    $a = Get-KitVersionText $Installed; $b = Get-KitVersionText $Latest
    if (-not $a -or -not $b) { return $false }
    $pa = @($a -split '\.' | ForEach-Object { [int64]$_ }); $pb = @($b -split '\.' | ForEach-Object { [int64]$_ })
    for ($i = 0; $i -lt [Math]::Max($pa.Count, $pb.Count); $i++) {
        $x = if ($i -lt $pa.Count) { $pa[$i] } else { 0 }
        $y = if ($i -lt $pb.Count) { $pb[$i] } else { 0 }
        if ($x -gt $y) { return $true }
        if ($x -lt $y) { return $false }
    }
    return $true
}

function Get-KitUpdates {
    <#
    .SYNOPSIS
        Apps with a newer version available: hashtable Id -> latest version.
    .DESCRIPTION
        One `winget upgrade` (about 2 s; redirected output is not truncated) for
        winget/Store apps, plus the vendor page for installed direct apps.
        Script tools (claude, agy) update themselves and are never listed.
    #>
    param([Parameter(Mandatory)][hashtable]$Installed, [object[]]$Packages = $script:Catalog)
    $res = @{}
    $avail = @{}
    $script:LastUpgradeRaw = @()
    if (Test-KitWinget) {
        $raw = @(Get-KitWingetRaw @('upgrade', '--accept-source-agreements', '--disable-interactivity'))
        $script:LastUpgradeRaw = $raw   # Get-KitUpdateAllPlan reuses it (one winget upgrade per scan)
        $sep = -1
        for ($j = 0; $j -lt $raw.Count; $j++) { if ($raw[$j] -match '^-{4,}') { $sep = $j; break } }
        if ($sep -ge 1) {
            $hdr = $raw[$sep - 1]
            $iId = $hdr.IndexOf('Id'); $iVer = $hdr.IndexOf('Version'); $iAv = $hdr.IndexOf('Available'); $iSrc = $hdr.IndexOf('Source')
            if ($iId -gt 0 -and $iAv -gt $iVer) {
                if ($iSrc -lt 0) { $iSrc = 9999 }
                for ($j = $sep + 1; $j -lt $raw.Count; $j++) {
                    $ln = $raw[$j]
                    if ($ln.Length -le $iAv) { continue }
                    $id = $ln.Substring($iId, $iVer - $iId).Trim()
                    $av = $ln.Substring($iAv, [Math]::Min($iSrc, $ln.Length) - $iAv).Trim()
                    if ($id -and $av) { $avail[$id] = $av }
                }
            }
        }
    }
    foreach ($p in $Packages) {
        if (-not $Installed.ContainsKey($p.Id)) { continue }
        if ($p.Method -eq 'direct') {
            try {
                $d = Resolve-KitDirect -Key $p.Ref
                if (-not (Test-KitVersionCurrent -Installed $Installed[$p.Id] -Latest $d.Version)) { $res[$p.Id] = $d.Version }
            } catch {}
            continue
        }
        $wid = if ($p.Method -in 'winget', 'msstore') { $p.Ref } else { $null }
        if ($wid -and $avail.ContainsKey($wid)) { $res[$p.Id] = $avail[$wid] }
    }
    return $res
}

function Get-KitLatestVersion {
    <#
    Newest version the kit's install path would get, or $null when unknown:
    direct = vendor download page, winget/msstore = `winget show`, npm = `npm view`,
    script = $null (the vendor installer/updater always fetches latest).
    #>
    param([Parameter(Mandatory)]$Package)
    try {
        switch ($Package.Method) {
            'direct' { return (Resolve-KitDirect -Key $Package.Ref).Version }
            { $_ -in 'winget', 'msstore' } {
                $sa = @('show', '--id', $Package.Ref, '--exact', '--disable-interactivity', '--accept-source-agreements')
                if ($Package.Method -eq 'msstore') { $sa += @('--source', 'msstore') }
                foreach ($l in (Get-KitWingetRaw $sa)) { if ($l -match '^\s*Version:\s*(\S+)') { return $Matches[1] } }
                return $null
            }
            'npm' {
                $r = Invoke-KitProcess -FilePath 'npm' -ArgumentList @('view', $Package.Ref, 'version') -TimeoutSec 30
                if ($r.Started -and $r.Ec -eq 0) { return (Get-KitVersionText (@($r.Out) -join ' ')) }
                return $null
            }
            default { return $null }
        }
    } catch { return $null }
}

# ---------------------------------------------------------------- child processes

function ConvertTo-KitArgLine {
    <# Join arguments into one Windows command line (CommandLineToArgvW quoting rules). #>
    param([string[]]$Arguments)
    $parts = @()
    foreach ($a in @($Arguments)) {
        if ($null -eq $a) { continue }
        if ($a -ne '' -and $a -notmatch '[\s"]') { $parts += $a; continue }
        $s = [regex]::Replace($a, '(\\*)"', '$1$1\"')
        $s = [regex]::Replace($s, '(\\+)$', '$1$1')
        $parts += '"' + $s + '"'
    }
    return ($parts -join ' ')
}

function Split-KitOutputLines([string]$Text) {
    <# Lines the way PowerShell reads native output (CRLF, LF or a lone CR ends a line). #>
    if (-not $Text) { return @() }
    $l = @($Text -split "`r`n|`n|`r")
    if ($l.Count -and $l[-1] -eq '') { $l = @($l | Select-Object -First ($l.Count - 1)) }
    return $l
}

function Invoke-KitProcess {
    <#
    .SYNOPSIS
        Run a native program away from the menu's console. Returns
        @{ Ec; Out; Err; Started } (Out/Err = lines of stdout/stderr, UTF-8).
    .DESCRIPTION
        Every non-interactive child goes through here, never `& exe`: under
        PowerShell 7 in a conhost window, `& exe` switches the console's
        VT processing off until the program exits, so Spectre's live progress
        and spinners print raw escape codes. This process gets its own hidden
        console (CreateNoWindow) and redirected stdin/stdout/stderr, so the
        menu's console mode is never touched. .cmd/.bat files run via cmd.exe.
        -TimeoutSec (0 = no limit, for installs): scans and version probes pass
        one, so a tool that never exits (e.g. a --version that runs its own
        update fetch) cannot freeze the menu. On timeout the whole process tree
        is killed (taskkill /T /F) and the result has TimedOut = $true.
    #>
    param([Parameter(Mandatory)][string]$FilePath, [string[]]$ArgumentList = @(), [int]$TimeoutSec = 0)
    return (Wait-KitProcess -Handle (Start-KitProcess -FilePath $FilePath -ArgumentList $ArgumentList) -TimeoutSec $TimeoutSec)
}

function Start-KitProcess {
    <#
    First half of Invoke-KitProcess: start the child (own hidden console,
    redirected streams, .cmd/.bat via cmd.exe) and begin reading its output.
    Returns a handle for Wait-KitProcess. Several handles can run at once
    (the package-manager listings of Update everything start together).
    #>
    param([Parameter(Mandatory)][string]$FilePath, [string[]]$ArgumentList = @())
    $file = $FilePath
    if (-not [IO.Path]::IsPathRooted($file)) {
        $cmd = Get-Command $file -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd) { $file = $cmd.Path }
    }
    $argLine = ConvertTo-KitArgLine $ArgumentList
    if ($file -match '\.(cmd|bat)$') {
        $argLine = '/d /s /c "' + (ConvertTo-KitArgLine @($file)) + ' ' + $argLine + '"'
        $file = $env:ComSpec; if (-not $file) { $file = 'cmd.exe' }
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $file
    $psi.Arguments = $argLine
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $enc = New-Object System.Text.UTF8Encoding($false)
    $psi.StandardOutputEncoding = $enc
    $psi.StandardErrorEncoding = $enc
    try { $proc = [Diagnostics.Process]::Start($psi) } catch {
        $msg = $_.Exception.Message; if ($_.Exception.InnerException) { $msg = $_.Exception.InnerException.Message }
        return @{ Started = $false; Err = "$msg"; FilePath = $FilePath; ArgLine = $argLine }
    }
    try { $proc.StandardInput.Close() } catch {}
    # Read both streams at once so a full stderr pipe cannot deadlock stdout.
    return @{
        Started = $true; Proc = $proc; FilePath = $FilePath; ArgLine = $argLine
        So = $proc.StandardOutput.ReadToEndAsync(); Se = $proc.StandardError.ReadToEndAsync()
        Clock = [Diagnostics.Stopwatch]::StartNew()
    }
}

function Wait-KitProcess {
    <#
    Second half of Invoke-KitProcess: wait for a Start-KitProcess handle.
    -TimeoutSec counts from the start (0 = no limit); on timeout the whole
    process tree is killed. Returns @{ Ec; Out; Err; Started [; TimedOut] }.
    #>
    param([Parameter(Mandatory)]$Handle, [int]$TimeoutSec = 0)
    if (-not $Handle.Started) { return @{ Ec = 1; Out = @(); Err = @($Handle.Err); Started = $false } }
    $proc = $Handle.Proc; $so = $Handle.So; $se = $Handle.Se
    try {
        if ($TimeoutSec -gt 0) {
            $left = [int][Math]::Max(0, ($TimeoutSec * 1000) - $Handle.Clock.ElapsedMilliseconds)
            if (-not $proc.WaitForExit($left)) {
                # Kill the whole tree: a grandchild holding the pipes would keep it alive otherwise.
                # taskkill in its own hidden console, not `& exe` (that would switch the menu console's VT off)
                try {
                    $kpi = New-Object System.Diagnostics.ProcessStartInfo
                    $kpi.FileName = Join-Path $env:SystemRoot 'System32\taskkill.exe'
                    $kpi.Arguments = "/T /F /PID $($proc.Id)"
                    $kpi.UseShellExecute = $false; $kpi.CreateNoWindow = $true
                    $kp = [Diagnostics.Process]::Start($kpi); [void]$kp.WaitForExit(10000); $kp.Dispose()
                } catch {}
                try { if (-not $proc.HasExited) { $proc.Kill() } } catch {}
                try { [void]$proc.WaitForExit(5000) } catch {}
                $outText = ''; if ($so.Wait(2000)) { $outText = $so.Result }
                $errText = ''; if ($se.Wait(1000)) { $errText = $se.Result }
                Write-KitLog "timed out after $TimeoutSec s, process tree killed: $($Handle.FilePath) $($Handle.ArgLine)"
                return @{ Ec = 1; Out = @(Split-KitOutputLines $outText); Err = @(@(Split-KitOutputLines $errText) + "timed out after $TimeoutSec s"); Started = $true; TimedOut = $true }
            }
        } else { $proc.WaitForExit() }
        # A grandchild that inherited the pipes can keep them open: don't wait forever.
        $outText = ''; if ($so.Wait(15000)) { $outText = $so.Result }
        $errText = ''; if ($se.Wait(5000)) { $errText = $se.Result }
        return @{ Ec = [int]$proc.ExitCode; Out = @(Split-KitOutputLines $outText); Err = @(Split-KitOutputLines $errText); Started = $true }
    } finally { $proc.Dispose() }
}

function Enable-KitConsoleVt {
    <#
    Best-effort: switch VT processing back on for this process's console
    output, in case a child process left it off. $true when it is on;
    $false (and nothing changed) when output is not a console.
    #>
    if ($script:VtUnavailable) { return $false }
    try {
        if (-not ('MyWinKit.ConsoleMode' -as [type])) {
            Add-Type -Namespace MyWinKit -Name ConsoleMode -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int n);
[DllImport("kernel32.dll")] public static extern bool GetConsoleMode(IntPtr h, out uint m);
[DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr h, uint m);
'@
        }
        $h = [MyWinKit.ConsoleMode]::GetStdHandle(-11)
        $m = [uint32]0
        if (-not [MyWinKit.ConsoleMode]::GetConsoleMode($h, [ref]$m)) { return $false }
        if (($m -band 4) -ne 0) { return $true }
        # 0x1 processed output + 0x4 virtual terminal processing
        return [MyWinKit.ConsoleMode]::SetConsoleMode($h, [uint32]($m -bor 5))
    } catch { $script:VtUnavailable = $true; return $false }
}

function Get-KitRemoteScriptArgs {
    <#
    Arguments for a child PowerShell that runs a vendor one-liner.
    Propagates $global:LASTEXITCODE so scripts that set it and `return` under
    iex do not exit 0. -ScriptArgs invokes via scriptblock so switch parameters
    such as -NonInteractive bind to the vendor script's param block.
    #>
    param([Parameter(Mandatory)][string]$Url, [string[]]$ScriptArgs = @())
    $tls = '[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072'
    $sa = @($ScriptArgs | Where-Object { $null -ne $_ -and "$_".Trim() })
    if ($sa.Count) {
        $argText = ($sa | ForEach-Object {
            $tok = [string]$_
            if ($tok -match '^-[A-Za-z][A-Za-z0-9_]*$') { $tok } else { ConvertTo-KitPsLiteral $tok }
        }) -join ' '
        $body = "$tls; `$global:LASTEXITCODE = 0; & ([scriptblock]::Create((irm '$Url' -ErrorAction Stop))) $argText"
    } else {
        $body = "$tls; `$global:LASTEXITCODE = 0; irm '$Url' -ErrorAction Stop | iex"
    }
    $cmd = "$body; if (`$global:LASTEXITCODE) { exit `$global:LASTEXITCODE }"
    return , @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', $cmd)
}

function Invoke-KitRemoteScript {
    <#
    Run a vendor one-liner (irm URL | iex) in a CHILD Windows PowerShell (or
    pwsh with -Shell pwsh) so a vendor `exit` or `throw` cannot close the menu.
    -Attached = shares the console (interactive menus); otherwise it runs
    through Invoke-KitChild (own hidden console, -TimeoutSec limit) and its
    output is captured to the log. -Elevated without admin rights: its own
    administrator window (UAC); returns 1223 when the prompt is declined.
    #>
    param([string]$Url, [string[]]$ScriptArgs = @(), [switch]$Attached, [string]$Shell = '', [switch]$Elevated, [switch]$DeElevate, [int]$TimeoutSec = $script:CliTimeoutSec)
    $exe = 'powershell.exe'
    if ($Shell -eq 'pwsh') {
        $exe = Get-KitPwshPath
        if (-not $exe) { Write-KitLog "script: $Url needs PowerShell 7 (pwsh), not found"; return 1 }
    }
    $script:LastOutput = @()
    $argList = Get-KitRemoteScriptArgs -Url $Url -ScriptArgs $ScriptArgs
    $cmd = $argList[-1]
    $saNote = if (@($ScriptArgs | Where-Object { $null -ne $_ -and "$_".Trim() }).Count) { ' ' + (@($ScriptArgs | Where-Object { $null -ne $_ -and "$_".Trim() }) -join ' ') } else { '' }
    Write-KitLog "script: irm $Url | iex$saNote  (child $exe$(if ($Elevated) { ', elevated' })$(if ($DeElevate) { ', de-elevated' }))"
    if ($Elevated -and -not (Test-KitAdmin)) {
        # Own administrator window (one UAC prompt); it waits for Enter so its output can be read.
        $elevBody = $cmd -replace ';\s*if \(\$global:LASTEXITCODE\) \{ exit \$global:LASTEXITCODE \}$', ''
        $wrapped = "try { $elevBody; `$c = if (`$global:LASTEXITCODE) { [int]`$global:LASTEXITCODE } else { 0 } } catch { Write-Host `$_ -ForegroundColor Red; `$c = 1 }; Write-Host ''; [void](Read-Host 'Finished - press Enter to close this window'); exit `$c"
        $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($wrapped))
        try { $proc = Start-Process -FilePath $exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $enc" -Verb RunAs -PassThru -ErrorAction Stop }
        catch { Write-KitLog '  administrator prompt declined'; return 1223 }
        $proc.WaitForExit()
        $ec = $proc.ExitCode
    } elseif ($Attached) {
        & $exe @argList
        $ec = $LASTEXITCODE
    } else {
        $r = Invoke-KitChild -FilePath $exe -ArgumentList $argList -DeElevate:$DeElevate -TimeoutSec $TimeoutSec
        $out = @(@($r.Out) + @($r.Err))
        $script:LastOutput = $out
        $ec = $r.Ec
        foreach ($l in ($out | Where-Object { $_.Trim() } | Select-Object -Last 20)) { Write-KitLog "  | $l" }
        if ($ec -ne 0) { $script:LastFailLine = Get-KitFailLine -Out $out }
    }
    if ($null -eq $ec) { $ec = 1 }
    Write-KitLog "  exit $ec"
    return [int]$ec
}

function Invoke-KitCommandLine {
    <# Run a native command line like "claude update" (Invoke-KitChild, bounded by -TimeoutSec), captured to the log. #>
    param([string]$CommandLine, [string]$Exe, [switch]$DeElevate, [int]$TimeoutSec = $script:CliTimeoutSec)
    $parts = $CommandLine -split '\s+'
    $file = $parts[0]
    if ($Exe) { $full = [Environment]::ExpandEnvironmentVariables($Exe); if (Test-Path -LiteralPath $full -PathType Leaf) { $file = $full } }
    if (-not [IO.Path]::IsPathRooted($file) -and -not (Get-Command $file -ErrorAction SilentlyContinue)) { Update-KitPath }
    $script:LastOutput = @()
    Write-KitLog "run: $CommandLine$(if ($DeElevate) { '  (de-elevated)' })"
    $r = Invoke-KitChild -FilePath $file -ArgumentList @($parts | Select-Object -Skip 1) -DeElevate:$DeElevate -TimeoutSec $TimeoutSec
    $out = @(@($r.Out) + @($r.Err))
    $script:LastOutput = $out
    $ec = $r.Ec
    if ($ec -ne 0) { $script:LastFailLine = Get-KitFailLine -Out $out }
    foreach ($l in ($out | Where-Object { $_.Trim() } | Select-Object -Last 15)) { Write-KitLog "  | $l" }
    Write-KitLog "  exit $ec"
    return [int]$ec
}

$script:RdpFirewallGroup = '@FirewallAPI.dll,-28752'   # the "Remote Desktop" rule group, by its resource string (same on every Windows language)
# RDP on with Network Level Authentication (shared by Enable RDP Host and the Tailnet setup)
$script:RdpEnableLines = @"
    Set-ItemProperty -Path 'HKLM:\System\CurrentControlSet\Control\Terminal Server' -Name 'fDenyTSConnections' -Value 0
    Set-ItemProperty -Path 'HKLM:\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' -Name 'UserAuthentication' -Value 1
"@

function Get-KitEnableRdpScript {
    <# The script the RDP helper runs (elevated). The firewall group is named by its resource string, so Polish Windows works too. #>
    return @"
`$ErrorActionPreference = 'Stop'
try {
$($script:RdpEnableLines)
    Enable-NetFirewallRule -Group '$($script:RdpFirewallGroup)'
    # The Tailnet setup (catalogue Id 63) also limits these rules to the tailnet.
    exit 0
} catch { exit 1 }
"@
}

function Invoke-KitEnableRdp {
    <# Allow RDP with NLA + open the firewall group. Elevates through UAC when needed. #>
    $body = Get-KitEnableRdpScript
    $tmp = Join-Path $env:TEMP 'my-win-kit-enable-rdp.ps1'
    Set-Content -LiteralPath $tmp -Value $body -Encoding UTF8
    try {
        if (Test-KitAdmin) {
            $ec = (Invoke-KitProcess -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $tmp)).Ec
        } else {
            try {
                $proc = Start-Process powershell.exe -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$tmp`"" -Verb RunAs -PassThru
                $proc.WaitForExit(); $ec = $proc.ExitCode
            } catch { $ec = 1 }
        }
    } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    $detail = 'RDP enabled (NLA on)'
    $ts = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
    if ($ec -eq 0 -and (Test-Path -LiteralPath $ts)) {
        $ip = @((Invoke-KitProcess -FilePath $ts -ArgumentList @('ip', '-4') -TimeoutSec 10).Out) | Select-Object -First 1
        if ($ip) { $detail += ", Tailscale IP $ip" }
    }
    return @{ Ec = [int]$ec; Detail = $detail }
}

# ---------------------------------------------------------------- tailnet setup (catalogue Id 63, config/tailnet.json)
# Tailscale unattended + signed in, the Tailscale network Private, OpenSSH Server with key
# login, RDP on, and SSH / RDP / ping reachable ONLY from config/tailnet.json allowFrom.
# Every step is idempotent. The admin part runs as one elevated script that writes a
# result per step; the read-only state check (Get-KitTailnetState) also serves detection.

$script:TailnetWide = @('any', '*', '0.0.0.0/0', '::/0', 'internet', 'localsubnet', 'localsubnet4', 'localsubnet6', 'intranet', 'defaultgateway')
$script:TailnetRuleSsh  = 'my-win-kit-Tailnet-SSH-In'
$script:TailnetRulePing = 'my-win-kit-Tailnet-Ping'
$script:TailnetStepName = @{ tailscale = 'Tailscale'; signin = 'sign-in'; prefs = 'Tailscale options'; network = 'network Private'; sshd = 'OpenSSH'
    shell = 'SSH shell'; keys = 'SSH keys'; 'firewall-ssh' = 'SSH firewall'; rdp = 'RDP'; ping = 'ping'; admin = 'admin steps' }
function Get-KitTailnetStepName([string]$Step) { if ($script:TailnetStepName.ContainsKey($Step)) { return $script:TailnetStepName[$Step] }; return $Step }

function ConvertTo-KitCidr {
    <#
    One firewall address in a comparable form: 100.64.0.0/10 and the way Windows
    stores it (100.64.0.0/255.192.0.0) both become 100.64.0.0/10; IPv6 lower-case.
    #>
    param([string]$Address)
    $a = "$Address".Trim().ToLowerInvariant()
    $m = [regex]::Match($a, '^(\d+\.\d+\.\d+\.\d+)/(\d+\.\d+\.\d+\.\d+)$')
    if ($m.Success) {
        $bits = 0
        foreach ($o in ($m.Groups[2].Value -split '\.')) { $n = [int]$o; while ($n -gt 0) { $bits += ($n -band 1); $n = $n -shr 1 } }
        return "$($m.Groups[1].Value)/$bits"
    }
    return $a
}

function Test-KitTailnetAddresses {
    <# A rule's RemoteAddress list is exactly allowFrom (order and notation ignored). #>
    param([string[]]$Actual, [string[]]$Allow)
    $x = @(@($Actual) | Where-Object { "$_" } | ForEach-Object { ConvertTo-KitCidr $_ } | Sort-Object -Unique)
    $y = @(@($Allow) | Where-Object { "$_" } | ForEach-Object { ConvertTo-KitCidr $_ } | Sort-Object -Unique)
    if (-not $y.Count -or $x.Count -ne $y.Count) { return $false }
    for ($i = 0; $i -lt $x.Count; $i++) { if ($x[$i] -ne $y[$i]) { return $false } }
    return $true
}

function Merge-KitAuthorizedKeys {
    <#
    authorized_keys lines + the keys from config that are missing. A key is its
    type + base64 part (options and comments ignored). Existing lines are never
    removed or changed. Returns @{ Lines; Added }.
    #>
    param([string[]]$Existing = @(), [string[]]$Keys = @())
    function Get-KeyId([string]$Line) {
        $t = @("$Line".Trim() -split '\s+')
        if ("$Line".Trim().StartsWith('#')) { return $null }
        for ($i = 0; $i -lt $t.Count - 1; $i++) { if ($t[$i] -match '^(ssh-|ecdsa-|sk-)') { return ($t[$i] + ' ' + $t[$i + 1]) } }
        return $null
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    $have = @{}
    foreach ($l in @($Existing)) {
        if ($null -eq $l) { continue }
        $lines.Add([string]$l)
        $id = Get-KeyId $l; if ($id) { $have[$id] = $true }
    }
    while ($lines.Count -and -not $lines[$lines.Count - 1].Trim()) { $lines.RemoveAt($lines.Count - 1) }
    $added = 0
    foreach ($k in @($Keys)) {
        $id = Get-KeyId $k
        if (-not $id -or $have.ContainsKey($id)) { continue }
        $lines.Add($id); $have[$id] = $true; $added++
    }
    return @{ Lines = @($lines); Added = $added }
}

function Get-KitTailnetConfig {
    <# config/tailnet.json (read at start: GitHub -> cache -> bundled), or $null when there is none. #>
    $d = $null
    if ($script:Config.ContainsKey('tailnet.json')) { $d = $script:Config['tailnet.json'] }
    if ($d -is [System.Collections.IDictionary] -and $d.Contains('allowFrom') -and @($d['allowFrom']).Count) { return $d }
    return $null
}

function Get-KitTailscaleExe {
    if ($env:MYWINKIT_TAILSCALE_EXE) { return $env:MYWINKIT_TAILSCALE_EXE }   # tests: a missing path = not installed
    return (Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe')
}

function Get-KitTailscaleStatus {
    <# tailscale status --json + debug prefs (read-only, 15 s limit each): @{ Backend; Ip; DnsName; Prefs } ($null fields = unknown). #>
    $exe = Get-KitTailscaleExe
    $s = @{ Backend = $null; Ip = $null; DnsName = $null; Prefs = $null }
    if (-not (Test-Path -LiteralPath $exe)) { return $s }
    try {
        $r = Invoke-KitProcess -FilePath $exe -ArgumentList @('status', '--json') -TimeoutSec 15
        $j = (@($r.Out) -join "`n") | ConvertFrom-Json
        $s.Backend = [string](Get-KitProp $j 'BackendState')
        $ips = @(Get-KitProp $j 'TailscaleIPs' | Where-Object { "$_" -match '^\d+\.\d+\.\d+\.\d+$' })
        if ($ips.Count) { $s.Ip = [string]$ips[0] }
        $self = Get-KitProp $j 'Self'
        if ($self) { $dn = [string](Get-KitProp $self 'DNSName'); if ($dn) { $s.DnsName = $dn.TrimEnd('.') } }
    } catch {}
    try {
        $r = Invoke-KitProcess -FilePath $exe -ArgumentList @('debug', 'prefs') -TimeoutSec 15
        $p = (@($r.Out) -join "`n") | ConvertFrom-Json
        $au = Get-KitProp $p 'AutoUpdate'
        $s.Prefs = @{
            unattended = [bool](Get-KitProp $p 'ForceDaemon'); acceptRoutes = [bool](Get-KitProp $p 'RouteAll')
            exitNodeAllowLan = [bool](Get-KitProp $p 'ExitNodeAllowLANAccess'); autoUpdate = [bool](Get-KitProp $au 'Apply')
        }
    } catch {}
    return $s
}

function Get-KitTailnetState {
    <#
    What this PC has now, read-only and without administrator rights. Fields that
    cannot be read here are $null (unknown); Test-KitTailnetState skips them. The
    authorized keys file is readable only as administrator.
    #>
    param($Config)
    $st = @{ TsInstalled = $false; Backend = $null; Ip = $null; DnsName = $null; Prefs = $null; NetCategory = $null
             SshdPresent = $null; SshdAuto = $null; SshdRunning = $null; DefaultShell = $null; KeysMissing = $null
             SshFw = $null; RdpOn = $null; RdpFw = $null; PingFw = $null }
    $st.TsInstalled = Test-Path -LiteralPath (Get-KitTailscaleExe)
    if ($st.TsInstalled) {
        $t = Get-KitTailscaleStatus
        $st.Backend = $t.Backend; $st.Ip = $t.Ip; $st.DnsName = $t.DnsName; $st.Prefs = $t.Prefs
        try {
            $ad = @(Get-NetAdapter -ErrorAction Stop | Where-Object { "$($_.InterfaceDescription)" -like 'Tailscale*' })
            if ($ad.Count) { $np = @(Get-NetConnectionProfile -InterfaceIndex $ad[0].ifIndex -ErrorAction SilentlyContinue); if ($np.Count) { $st.NetCategory = [string]$np[0].NetworkCategory } }
        } catch {}
    }
    $allow = @(); if ($Config) { $allow = @($Config['allowFrom']) }
    try {
        $svc = Get-Service -Name sshd -ErrorAction SilentlyContinue
        $st.SshdPresent = [bool]$svc
        if ($svc) { $st.SshdAuto = ("$($svc.StartType)" -eq 'Automatic'); $st.SshdRunning = ("$($svc.Status)" -eq 'Running') }
    } catch {}
    try { $st.DefaultShell = [string](Get-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name DefaultShell -ErrorAction Stop).DefaultShell } catch { $st.DefaultShell = '' }
    $kf = Join-Path $env:ProgramData 'ssh\administrators_authorized_keys'
    if ($Config) {
        try {
            if (Test-Path -LiteralPath $kf) { $st.KeysMissing = (Merge-KitAuthorizedKeys -Existing ([IO.File]::ReadAllLines($kf)) -Keys @($Config['authorizedKeys'])).Added }
            else { $st.KeysMissing = @($Config['authorizedKeys']).Count }
        } catch { $st.KeysMissing = $null }   # not readable without admin
    }
    try {
        # enabled inbound allow rules for SSH, found by their language-neutral Name
        $ssh = @(Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP', 'sshd', $script:TailnetRuleSsh -ErrorAction SilentlyContinue | Where-Object { "$($_.Enabled)" -eq 'True' -and "$($_.Direction)" -eq 'Inbound' -and "$($_.Action)" -eq 'Allow' })
        if ($ssh.Count) { $st.SshFw = -not @($ssh | Where-Object { -not (Test-KitTailnetAddresses -Actual @(($_ | Get-NetFirewallAddressFilter).RemoteAddress) -Allow $allow) }).Count } else { $st.SshFw = $false }
        $rdp = @(Get-NetFirewallRule -Group $script:RdpFirewallGroup -ErrorAction SilentlyContinue)
        if ($rdp.Count) { $st.RdpFw = -not @($rdp | Where-Object { "$($_.Enabled)" -ne 'True' -or -not (Test-KitTailnetAddresses -Actual @(($_ | Get-NetFirewallAddressFilter).RemoteAddress) -Allow $allow) }).Count } else { $st.RdpFw = $false }
        $png = @(Get-NetFirewallRule -Name "$($script:TailnetRulePing)-v4", "$($script:TailnetRulePing)-v6" -ErrorAction SilentlyContinue | Where-Object { "$($_.Enabled)" -eq 'True' })
        $st.PingFw = ($png.Count -eq 2 -and -not @($png | Where-Object { -not (Test-KitTailnetAddresses -Actual @(($_ | Get-NetFirewallAddressFilter).RemoteAddress) -Allow $allow) }).Count)
    } catch {}
    try { $st.RdpOn = ((Get-ItemProperty -Path 'HKLM:\System\CurrentControlSet\Control\Terminal Server' -Name fDenyTSConnections -ErrorAction Stop).fDenyTSConnections -eq 0) } catch {}
    return $st
}

function Test-KitTailnetState {
    <#
    The setup steps against a state (Get-KitTailnetState, or a stub in tests):
    one row per step, Ok = $true (holds) / $false (needs work) / $null (unknown here).
    #>
    param([Parameter(Mandatory)]$State, [Parameter(Mandatory)]$Config)
    $ts = $Config['tailscale']; if (-not ($ts -is [System.Collections.IDictionary])) { $ts = @{} }
    $rows = [System.Collections.Generic.List[object]]::new()
    function Row([string]$Step, $Ok, [string]$Label) { $rows.Add([pscustomobject]@{ Step = $Step; Ok = $Ok; Label = $Label }) }
    Row 'tailscale' ([bool]$State['TsInstalled']) 'Tailscale installed'
    $bk = $State['Backend']
    Row 'signin' $(if (-not $State['TsInstalled']) { $false } elseif ($null -eq $bk) { $null } else { $bk -eq 'Running' }) 'signed in to the tailnet'
    $pr = $State['Prefs']; $prOk = $null
    if (-not $State['TsInstalled']) { $prOk = $false }
    elseif ($pr) { $prOk = $true; foreach ($k in 'unattended', 'acceptRoutes', 'exitNodeAllowLan', 'autoUpdate') { if ($ts[$k] -and -not $pr[$k]) { $prOk = $false } } }
    Row 'prefs' $prOk 'Tailscale options (unattended, routes, LAN, auto-update)'
    $nc = $State['NetCategory']
    Row 'network' $(if (-not $State['TsInstalled']) { $false } elseif ($null -eq $nc) { $null } else { $nc -in 'Private', 'DomainAuthenticated' }) 'Tailscale network is Private'
    $sp = $State['SshdPresent']
    Row 'sshd' $(if ($null -eq $sp) { $null } else { [bool]($sp -and $State['SshdAuto'] -and $State['SshdRunning']) }) 'OpenSSH Server running, starts with Windows'
    $want = [string]$Config['sshDefaultShell']
    Row 'shell' $(if (-not $want) { $true } elseif ($null -eq $State['DefaultShell']) { $null } else { $State['DefaultShell'] -eq $want }) 'SSH login shell'
    $km = $State['KeysMissing']
    Row 'keys' $(if ($null -eq $km) { $null } else { $km -eq 0 }) 'SSH keys trusted for admin login'
    $sf = $State['SshFw']
    Row 'firewall-ssh' $(if ($null -eq $sf) { $null } else { [bool]$sf }) 'SSH (22) only from the tailnet'
    if ($Config['enableRdp']) {
        $ro = $State['RdpOn']; $rf = $State['RdpFw']
        Row 'rdp' $(if ($null -eq $ro -or $null -eq $rf) { $null } else { [bool]($ro -and $rf) }) 'Remote Desktop on, only from the tailnet'
    }
    if ($Config['allowPing']) {
        $pf = $State['PingFw']
        Row 'ping' $(if ($null -eq $pf) { $null } else { [bool]$pf }) 'ping from the tailnet'
    }
    return @($rows)
}

function ConvertTo-KitPsArray([string[]]$Items) {
    <# @('a','b') for a generated script (single quotes doubled). #>
    return '@(' + ((@($Items) | ForEach-Object { "'" + ("$_" -replace "'", "''") + "'" }) -join ', ') + ')'
}

function Get-KitTailnetAdminScript {
    <#
    The script the Tailnet setup runs as administrator: network profile, OpenSSH
    Server + login shell, authorized keys (add only; ACL Administrators + SYSTEM),
    firewall (every inbound allow rule for TCP 22 and TCP/UDP 3389, the Remote
    Desktop group, ping) limited to allowFrom, RDP on. One result per step goes to
    -ResultFile as JSON. Never sets a rule to Any.
    #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$ResultFile)
    $allow = @($Config['allowFrom'] | ForEach-Object { [string]$_ })
    foreach ($a in $allow) { if ($script:TailnetWide -contains $a.Trim().ToLowerInvariant()) { throw "tailnet.json allowFrom must not contain '$a'" } }
    if (-not $allow.Count) { throw 'tailnet.json allowFrom is empty' }
    $keys = @($Config['authorizedKeys'] | ForEach-Object { [string]$_ })
    $shell = [string]$Config['sshDefaultShell']
    $mergeDef = (Get-Command Merge-KitAuthorizedKeys).Definition
    $cidrDef = (Get-Command ConvertTo-KitCidr).Definition
    $addrDef = (Get-Command Test-KitTailnetAddresses).Definition
    return @"
`$ErrorActionPreference = 'Stop'
`$allow = $(ConvertTo-KitPsArray $allow)
`$keys = $(ConvertTo-KitPsArray $keys)
`$shell = '$($shell -replace "'", "''")'
`$enableRdp = `$$([bool]$Config['enableRdp'])
`$allowPing = `$$([bool]$Config['allowPing'])
`$rdpGroup = '$($script:RdpFirewallGroup)'
`$res = [System.Collections.Generic.List[object]]::new()
function Add-Res([string]`$Step, [string]`$Status, [string]`$Detail) { `$res.Add([pscustomobject]@{ Step = `$Step; Status = `$Status; Detail = `$Detail }) }
function Merge-KitAuthorizedKeys {
$mergeDef
}
function ConvertTo-KitCidr {
$cidrDef
}
function Test-KitTailnetAddresses {
$addrDef
}
function Test-Limited(`$Rule) { return (Test-KitTailnetAddresses -Actual @((`$Rule | Get-NetFirewallAddressFilter).RemoteAddress) -Allow `$allow) }
function Limit-InboundPort([int]`$Port, [string[]]`$Protocols) {
    # every enabled inbound allow rule for this port -> RemoteAddress = allowFrom; returns how many changed
    `$n = 0
    foreach (`$pr in `$Protocols) {
        `$pf = @(Get-NetFirewallPortFilter -Protocol `$pr -ErrorAction SilentlyContinue | Where-Object { @(`$_.LocalPort) -contains "`$Port" })
        foreach (`$r in @(`$pf | Get-NetFirewallRule -ErrorAction SilentlyContinue | Where-Object { "`$(`$_.Direction)" -eq 'Inbound' -and "`$(`$_.Action)" -eq 'Allow' -and "`$(`$_.Enabled)" -eq 'True' })) {
            if (-not (Test-Limited `$r)) { Set-NetFirewallRule -Name `$r.Name -RemoteAddress `$allow; `$n++ }
        }
    }
    return `$n
}

# network: the Tailscale adapter's network is Private (never Public)
try {
    `$ad = @(Get-NetAdapter | Where-Object { "`$(`$_.InterfaceDescription)" -like 'Tailscale*' })
    if (-not `$ad.Count) { Add-Res 'network' 'failed' 'no Tailscale network adapter (is Tailscale running?)' }
    else {
        `$np = @(Get-NetConnectionProfile -InterfaceIndex `$ad[0].ifIndex -ErrorAction SilentlyContinue)
        if (-not `$np.Count) { Add-Res 'network' 'failed' 'the Tailscale network is not connected yet' }
        elseif ("`$(`$np[0].NetworkCategory)" -in 'Private', 'DomainAuthenticated') { Add-Res 'network' 'already' 'Private' }
        else { Set-NetConnectionProfile -InterfaceIndex `$ad[0].ifIndex -NetworkCategory Private; Add-Res 'network' 'done' "was `$(`$np[0].NetworkCategory), now Private" }
    }
} catch { Add-Res 'network' 'failed' `$_.Exception.Message }

# sshd: OpenSSH Server present, starts with Windows, running; login shell
try {
    `$n = @()
    if (-not (Get-Service -Name sshd -ErrorAction SilentlyContinue)) {
        foreach (`$c in @(Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Where-Object { "`$(`$_.State)" -ne 'Installed' })) { Add-WindowsCapability -Online -Name `$c.Name | Out-Null }
        `$n += 'OpenSSH Server installed'
    }
    `$svc = Get-Service -Name sshd
    if ("`$(`$svc.StartType)" -ne 'Automatic') { Set-Service -Name sshd -StartupType Automatic; `$n += 'starts with Windows' }
    if ("`$(`$svc.Status)" -ne 'Running') { Start-Service -Name sshd; `$n += 'started' }
    if (`$n.Count) { Add-Res 'sshd' 'done' (`$n -join ', ') } else { Add-Res 'sshd' 'already' 'running' }
} catch { Add-Res 'sshd' 'failed' `$_.Exception.Message }
try {
    if (-not `$shell) { Add-Res 'shell' 'already' 'not set by config' }
    else {
        `$cur = ''; try { `$cur = [string](Get-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name DefaultShell).DefaultShell } catch {}
        if (`$cur -eq `$shell) { Add-Res 'shell' 'already' `$shell }
        else {
            if (-not (Test-Path 'HKLM:\SOFTWARE\OpenSSH')) { New-Item -Path 'HKLM:\SOFTWARE\OpenSSH' -Force | Out-Null }
            New-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name DefaultShell -Value `$shell -PropertyType String -Force | Out-Null
            Add-Res 'shell' 'done' `$shell
        }
    }
} catch { Add-Res 'shell' 'failed' `$_.Exception.Message }

# keys: add the missing ones (existing lines kept); ACL Administrators + SYSTEM only, no inheritance
try {
    `$dir = Join-Path `$env:ProgramData 'ssh'; `$f = Join-Path `$dir 'administrators_authorized_keys'
    if (-not (Test-Path -LiteralPath `$dir)) { New-Item -ItemType Directory -Path `$dir -Force | Out-Null }
    `$old = @(); if (Test-Path -LiteralPath `$f) { `$old = @([IO.File]::ReadAllLines(`$f)) }
    `$merged = Merge-KitAuthorizedKeys -Existing `$old -Keys `$keys
    `$n = @()
    if (`$merged.Added -gt 0 -or -not (Test-Path -LiteralPath `$f)) {
        [IO.File]::WriteAllText(`$f, ((@(`$merged.Lines) -join "``r``n") + "``r``n"), (New-Object Text.UTF8Encoding `$false))
        `$n += "`$(`$merged.Added) key(s) added"
    }
    `$acl = Get-Acl -LiteralPath `$f
    `$okSid = @('S-1-5-32-544', 'S-1-5-18')
    `$other = @(`$acl.Access | ForEach-Object { try { `$_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } catch { "`$(`$_.IdentityReference)" } } | Where-Object { `$okSid -notcontains `$_ } | Sort-Object -Unique)
    if (-not `$acl.AreAccessRulesProtected -or `$other.Count) {
        & icacls.exe `$f /inheritance:r /grant:r '*S-1-5-32-544:F' '*S-1-5-18:F' | Out-Null
        foreach (`$o in `$other) { & icacls.exe `$f /remove:g "*`$o" | Out-Null }
        `$n += 'access limited to Administrators + SYSTEM'
    }
    if (`$n.Count) { Add-Res 'keys' 'done' (`$n -join ', ') } else { Add-Res 'keys' 'already' "`$(@(`$keys).Count) key(s) present" }
} catch { Add-Res 'keys' 'failed' `$_.Exception.Message }

# firewall-ssh: every inbound allow rule for TCP 22 -> allowFrom; a rule of our own if there is none
try {
    `$c = Limit-InboundPort 22 @('TCP')
    `$any = @(Get-NetFirewallPortFilter -Protocol TCP -ErrorAction SilentlyContinue | Where-Object { @(`$_.LocalPort) -contains '22' } | Get-NetFirewallRule -ErrorAction SilentlyContinue | Where-Object { "`$(`$_.Direction)" -eq 'Inbound' -and "`$(`$_.Action)" -eq 'Allow' -and "`$(`$_.Enabled)" -eq 'True' })
    if (-not `$any.Count) {
        New-NetFirewallRule -Name '$($script:TailnetRuleSsh)' -DisplayName 'my-win-kit: SSH from the tailnet' -Direction Inbound -Protocol TCP -LocalPort 22 -Action Allow -Profile Any -RemoteAddress `$allow | Out-Null
        `$c++
    }
    if (`$c) { Add-Res 'firewall-ssh' 'done' "`$c rule(s) limited to the tailnet" } else { Add-Res 'firewall-ssh' 'already' 'tailnet only' }
} catch { Add-Res 'firewall-ssh' 'failed' `$_.Exception.Message }

# rdp: on with NLA, the Remote Desktop group enabled + limited; any other 3389 rule limited too
try {
    `$n = @()
    if (`$enableRdp) {
        `$was = (Get-ItemProperty -Path 'HKLM:\System\CurrentControlSet\Control\Terminal Server' -Name fDenyTSConnections).fDenyTSConnections
        `$nla = 0; try { `$nla = (Get-ItemProperty -Path 'HKLM:\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' -Name UserAuthentication).UserAuthentication } catch {}
        if (`$was -ne 0 -or `$nla -ne 1) {
$($script:RdpEnableLines)
            `$n += 'Remote Desktop turned on (NLA)'
        }
        `$grp = @(Get-NetFirewallRule -Group `$rdpGroup -ErrorAction SilentlyContinue)
        if (@(`$grp | Where-Object { "`$(`$_.Enabled)" -ne 'True' }).Count) { Enable-NetFirewallRule -Group `$rdpGroup; `$n += 'firewall group on' }
        `$bad = @(`$grp | Where-Object { -not (Test-Limited `$_) })
        if (`$bad.Count) { Set-NetFirewallRule -Group `$rdpGroup -RemoteAddress `$allow; `$n += "`$(`$bad.Count) group rule(s) limited" }
    }
    `$c = Limit-InboundPort 3389 @('TCP', 'UDP')
    if (`$c) { `$n += "`$c other 3389 rule(s) limited" }
    if (`$n.Count) { Add-Res 'rdp' 'done' (`$n -join ', ') } else { Add-Res 'rdp' 'already' 'on, tailnet only' }
} catch { Add-Res 'rdp' 'failed' `$_.Exception.Message }

# ping: echo requests from allowFrom (ICMPv4 type 8, ICMPv6 type 128)
if (`$allowPing) {
    try {
        `$n = 0
        foreach (`$v in @(@('v4', 'ICMPv4', '8'), @('v6', 'ICMPv6', '128'))) {
            `$name = '$($script:TailnetRulePing)-' + `$v[0]
            `$r = Get-NetFirewallRule -Name `$name -ErrorAction SilentlyContinue
            if (-not `$r) { New-NetFirewallRule -Name `$name -DisplayName "my-win-kit: ping from the tailnet (`$(`$v[1]))" -Direction Inbound -Protocol `$v[1] -IcmpType `$v[2] -Action Allow -Profile Any -RemoteAddress `$allow | Out-Null; `$n++ }
            else {
                if ("`$(`$r.Enabled)" -ne 'True' -or -not (Test-Limited `$r)) { Set-NetFirewallRule -Name `$name -Enabled True -RemoteAddress `$allow; `$n++ }
            }
        }
        if (`$n) { Add-Res 'ping' 'done' "`$n rule(s) set" } else { Add-Res 'ping' 'already' 'allowed from the tailnet' }
    } catch { Add-Res 'ping' 'failed' `$_.Exception.Message }
}

try { [IO.File]::WriteAllText('$($ResultFile -replace "'", "''")', (ConvertTo-Json -InputObject @(`$res) -Depth 3), (New-Object Text.UTF8Encoding `$false)) } catch { exit 2 }
exit 0
"@
}

function Invoke-KitElevatedScript {
    <# Run a generated PowerShell script as administrator (UAC when needed). Returns the exit code; 1223 = prompt declined. #>
    param([Parameter(Mandatory)][string]$Body, [string]$Name = 'my-win-kit-elevated')
    $tmp = Join-Path $env:TEMP ('{0}-{1}.ps1' -f $Name, [guid]::NewGuid().ToString('N'))
    [IO.File]::WriteAllText($tmp, $Body, (New-Object Text.UTF8Encoding $true))
    try {
        if (Test-KitAdmin) { return [int](Invoke-KitProcess -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $tmp)).Ec }
        try { $proc = Start-Process powershell.exe -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$tmp`"" -Verb RunAs -WindowStyle Hidden -PassThru -ErrorAction Stop }
        catch { return 1223 }
        $proc.WaitForExit(); return [int]$proc.ExitCode
    } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

function Get-KitTailscaleSetArgs {
    <# tailscale set flags from config/tailnet.json "tailscale" (only the ones switched on). #>
    param($Config)
    $ts = $Config['tailscale']; if (-not ($ts -is [System.Collections.IDictionary])) { $ts = @{} }
    $a = @('set')
    if ($ts['unattended']) { $a += '--unattended' }
    if ($ts['acceptRoutes']) { $a += '--accept-routes' }
    if ($ts['exitNodeAllowLan']) { $a += '--exit-node-allow-lan-access' }
    if ($ts['autoUpdate']) { $a += '--auto-update' }
    return $a
}

function Invoke-KitTailnetSetup {
    <#
    The Tailnet setup (catalogue Id 63, Interactive). Steps in order, each
    reported and never stopping the rest needlessly: Tailscale installed
    (catalogue Id 50), signed in (browser; the console shows the link), its
    options set, then the admin script (network, OpenSSH, keys, firewall, RDP,
    ping). Returns @{ Status = done|current|dryrun|failed; Detail; To; Steps }.
    #>
    param([switch]$DryRun, [scriptblock]$OnStatus)
    $notify = $OnStatus
    function Send-Note([string]$t) { if ($notify) { try { & $notify $t } catch {} } }
    $cfg = Get-KitTailnetConfig
    if (-not $cfg) { return @{ Status = 'failed'; Detail = 'no config/tailnet.json'; To = ''; Steps = @() } }
    $state = Get-KitTailnetState -Config $cfg
    $plan = @(Test-KitTailnetState -State $state -Config $cfg)
    foreach ($row in $plan) { Write-KitLog ("  tailnet check {0,-13} {1}" -f $row.Step, $(if ($row.Ok -eq $true) { 'ok' } elseif ($row.Ok -eq $false) { 'needs work' } else { 'unknown here' })) }
    if ($DryRun) {
        $need = @($plan | Where-Object { $_.Ok -eq $false } | ForEach-Object { Get-KitTailnetStepName $_.Step })
        $unk = @($plan | Where-Object { $null -eq $_.Ok } | ForEach-Object { Get-KitTailnetStepName $_.Step })
        $parts = @()
        if ($need.Count) { $parts += 'would set: ' + ($need -join ', ') }
        if ($unk.Count) { $parts += 'checks as admin: ' + ($unk -join ', ') }
        $d = if ($parts.Count) { $parts -join '; ' } else { 'already set up' }
        return @{ Status = 'dryrun'; Detail = $d; To = ''; Steps = $plan }
    }
    $steps = [System.Collections.Generic.List[object]]::new()
    function Add-Step([string]$Step, [string]$Status, [string]$Detail) { $steps.Add([pscustomobject]@{ Step = $Step; Status = $Status; Detail = $Detail }); Write-KitLog "  tailnet $Step`: $Status - $Detail" }
    $exe = Get-KitTailscaleExe

    # a. Tailscale installed (catalogue Id 50)
    if (-not (Test-Path -LiteralPath $exe)) {
        $tp = @($script:Catalog | Where-Object { $_.Id -eq 50 }) | Select-Object -First 1
        if (-not $tp) { Add-Step 'tailscale' 'failed' 'Tailscale (Id 50) is not in the catalogue' }
        else {
            Send-Note 'installing Tailscale'
            $r = Invoke-KitPackage -Package $tp -Mode install -OnStatus $OnStatus
            Update-KitPath
            if ((Test-KitResultOk $r) -and (Test-Path -LiteralPath $exe)) { Add-Step 'tailscale' 'done' 'installed' }
            else { Add-Step 'tailscale' 'failed' "install: $($r.Status) $($r.Detail)".Trim() }
        }
    } else { Add-Step 'tailscale' 'already' 'installed' }

    # b. signed in + options
    if (Test-Path -LiteralPath $exe) {
        $setArgs = Get-KitTailscaleSetArgs -Config $cfg
        $t = Get-KitTailscaleStatus
        if ($t.Backend -ne 'Running') {
            Send-Note 'Tailscale sign-in: a browser opens (or open the link shown below); sign in to your tailnet, then come back'
            if ($setArgs.Count -gt 1) { $sr = Invoke-KitProcess -FilePath $exe -ArgumentList $setArgs -TimeoutSec 30; Write-KitLog "  tailscale $($setArgs -join ' ') -> exit $($sr.Ec)" }
            # attached to the console: the sign-in link must be visible (Interactive entry)
            Write-KitLog '  tailscale up --timeout=300s  (console attached: browser sign-in)'
            & $exe up --timeout=300s
            $t = Get-KitTailscaleStatus
            if ($t.Backend -ne 'Running') {
                $flags = @($setArgs | Where-Object { $_ -ne 'set' -and $_ -ne '--auto-update' })
                Write-KitLog "  tailscale up $($flags -join ' ') --timeout=300s  (second try with the flags)"
                & $exe up @flags --timeout=300s
                $t = Get-KitTailscaleStatus
            }
            if ($t.Backend -eq 'Running') { Add-Step 'signin' 'done' 'signed in' } else { Add-Step 'signin' 'failed' "not signed in (state: $($t.Backend)); run this again and finish the sign-in in the browser" }
        } else { Add-Step 'signin' 'already' 'signed in' }
        if ($t.Backend -eq 'Running' -and $setArgs.Count -gt 1) {
            $before = $t.Prefs
            $sr = Invoke-KitProcess -FilePath $exe -ArgumentList $setArgs -TimeoutSec 30
            if ($sr.Ec -eq 0) {
                $after = (Get-KitTailscaleStatus).Prefs
                $same = $before -and $after -and (@('unattended', 'acceptRoutes', 'exitNodeAllowLan', 'autoUpdate') | Where-Object { $before[$_] -ne $after[$_] }).Count -eq 0
                Add-Step 'prefs' $(if ($same) { 'already' } else { 'done' }) ($setArgs[1..($setArgs.Count - 1)] -join ' ')
            } else { Add-Step 'prefs' 'failed' ("tailscale set exit $($sr.Ec): " + (@($sr.Err) + @($sr.Out) | Where-Object { "$_".Trim() } | Select-Object -First 1)).TrimEnd(' ', ':') }
        }
    }

    # c-f. administrator part, one UAC prompt
    Send-Note 'network, OpenSSH, keys, firewall, Remote Desktop (Windows asks for admin)'
    $resFile = Join-Path $env:TEMP ('my-win-kit-tailnet-{0}.json' -f [guid]::NewGuid().ToString('N'))
    try {
        $ec = Invoke-KitElevatedScript -Body (Get-KitTailnetAdminScript -Config $cfg -ResultFile $resFile) -Name 'my-win-kit-tailnet'
        Write-KitLog "  tailnet admin script exit $ec"
        if ($ec -eq 1223) { Add-Step 'admin' 'failed' 'administrator prompt declined (network, SSH, firewall and RDP not set)' }
        elseif (Test-Path -LiteralPath $resFile) {
            $arr = [IO.File]::ReadAllText($resFile) | ConvertFrom-Json   # (5.1 emits a JSON array as ONE object: enumerate the variable)
            foreach ($x in @($arr)) { Add-Step ([string]$x.Step) ([string]$x.Status) ([string]$x.Detail) }
        } else { Add-Step 'admin' 'failed' "admin script exit $ec, no results (see log)" }
    } finally { Remove-Item -LiteralPath $resFile -Force -ErrorAction SilentlyContinue }

    # g. how to reach this PC
    $t = Get-KitTailscaleStatus
    $where = @()
    if ($t.Ip) { $where += $t.Ip }
    if ($t.DnsName) { $where += $t.DnsName; $where += "ssh $($env:USERNAME)@$(($t.DnsName -split '\.')[0])" }
    $failed = @($steps | Where-Object Status -eq 'failed')
    $changed = @($steps | Where-Object Status -eq 'done')
    if ($failed.Count) {
        $d = 'not finished: ' + (@($failed | ForEach-Object { "$(Get-KitTailnetStepName $_.Step) ($($_.Detail))" }) -join '; ')
        return @{ Status = 'failed'; Detail = $d; To = ''; Steps = @($steps) }
    }
    $d = if ($changed.Count) { 'set: ' + (@($changed | ForEach-Object { Get-KitTailnetStepName $_.Step }) -join ', ') } else { 'already set up' }
    if ($where.Count) { $d += '; ' + ($where -join ', ') }
    return @{ Status = $(if ($changed.Count) { 'done' } else { 'current' }); Detail = $d; To = ''; Steps = @($steps) }
}

# ---------------------------------------------------------------- built-in checks and actions

function Get-KitNpmGlobals {
    <# Globally installed npm packages: hashtable name -> version, or $null when npm is missing. #>
    if (-not (Get-Command npm -ErrorAction SilentlyContinue)) { return $null }
    try {
        $r = Invoke-KitProcess -FilePath 'npm' -ArgumentList @('ls', '-g', '--depth=0', '--json') -TimeoutSec 60
        if (-not $r.Started) { return $null }
        $j = (@($r.Out) -join "`n") | ConvertFrom-Json
        $h = @{}
        if ($j -and $j.PSObject.Properties['dependencies'] -and $j.dependencies) {
            foreach ($d in $j.dependencies.PSObject.Properties) {
                $v = ''; if ($d.Value -and $d.Value.PSObject.Properties['version']) { $v = [string]$d.Value.version }
                $h[[string]$d.Name] = $v
            }
        }
        return $h
    } catch { return $null }
}

function Get-KitPwshPath {
    <# pwsh.exe (PowerShell 7) on this PC, or $null. Known path first: PATH is stale right after an install. #>
    $known = Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'
    if (Test-Path -LiteralPath $known) { return $known }
    $c = Get-Command pwsh.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { return $c.Path }
    $alias = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\pwsh.exe'   # the MSIX package's alias
    if (Test-Path -LiteralPath $alias) { return $alias }
    return $null
}

function Get-KitPwshMsixAsset {
    <#
    The PowerShell 7 MSIX bundle in a GitHub release (the API answer for
    repos/PowerShell/PowerShell/releases/latest, JSON text): @{ Tag; Name; Url;
    Size }. Since 7.7 the releases ship no MSI; the .msixbundle holds every
    architecture. Throws when the release has none.
    #>
    param([Parameter(Mandatory)][string]$Json)
    $rel = $Json | ConvertFrom-Json
    # stable: PowerShell-7.7.0.msixbundle (preview releases use PowerShellPreview-*, never matched)
    $a = @($rel.assets | Where-Object { $_.name -match '^PowerShell-\d+\.\d+\.\d+(-win)?\.msixbundle$' } | Select-Object -First 1)
    if (-not $a.Count) { throw "no .msixbundle in release $($rel.tag_name)" }
    return @{ Tag = [string]$rel.tag_name; Name = [string]$a[0].name; Url = [string]$a[0].browser_download_url; Size = [long]$a[0].size }
}

function Get-KitPwshProfilePath {
    <# PowerShell 7's current-user, current-host profile (Documents may be redirected, e.g. to OneDrive). #>
    return (Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'PowerShell\Microsoft.PowerShell_profile.ps1')
}

function Test-KitCttProfile {
    <# $true when PowerShell 7's profile is Chris Titus Tech's (its first line names it). #>
    $f = Get-KitPwshProfilePath
    if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { return $false }
    try { return ((@(Get-Content -LiteralPath $f -TotalCount 5 -ErrorAction Stop) -join "`n") -match "Chris Titus Tech's PowerShell profile") } catch { return $false }
}

function Get-KitDriveType {
    <# DriveType of a drive letter ('Fixed', 'CDRom', 'Removable', 'Network', ...) when it is ready, else ''. #>
    param([Parameter(Mandatory)][string]$Letter)
    try {
        $d = New-Object System.IO.DriveInfo ($Letter.TrimEnd(':', '\') + ':')
        if ($d.IsReady) { return [string]$d.DriveType }
    } catch {}
    return ''
}

function Get-KitDevFolderPath {
    <#
    The dev folder. An existing one wins (nothing is created, moved or renamed),
    checked in this order: D:\dev\github, C:\dev\github, D:\dev\git, C:\dev\git
    (D: only when it is a ready local fixed disk: not a CD/DVD, USB stick or
    network drive; C: = the system drive). None there: D:\dev\github when D: is
    a fixed disk, else C:\dev\github (the caller creates it).
    Tests: -DDriveType injects the D: check, -Exists (scriptblock: path -> bool)
    the folder checks.
    #>
    param([AllowEmptyString()][string]$DDriveType, [scriptblock]$Exists)
    if (-not $PSBoundParameters.ContainsKey('DDriveType')) { $DDriveType = Get-KitDriveType 'D' }
    if (-not $Exists) { $Exists = { param($p) Test-Path -LiteralPath $p -PathType Container } }
    $sys = $env:SystemDrive; if (-not $sys) { $sys = 'C:' }
    $hasD = $DDriveType -eq 'Fixed'
    $cands = @()
    foreach ($leaf in 'dev\github', 'dev\git') {
        if ($hasD) { $cands += "D:\$leaf" }
        $cands += "$sys\$leaf"
    }
    foreach ($c in $cands) { if (& $Exists $c) { return $c } }
    if ($hasD) { return 'D:\dev\github' }
    return "$sys\dev\github"
}

function Invoke-KitDevFolder {
    <# Create the dev folder unless one exists (idempotent). @{ Status = done|current|dryrun|failed; Detail; To = path }. #>
    param([switch]$DryRun, [AllowEmptyString()][string]$DDriveType, [scriptblock]$Exists)
    $gp = @{}
    if ($PSBoundParameters.ContainsKey('DDriveType')) { $gp.DDriveType = $DDriveType }
    if ($Exists) { $gp.Exists = $Exists }
    $path = Get-KitDevFolderPath @gp
    $there = if ($Exists) { & $Exists $path } else { Test-Path -LiteralPath $path -PathType Container }
    if ($there) { return @{ Status = 'current'; Detail = "$path already exists"; To = $path } }
    if ($DryRun) { return @{ Status = 'dryrun'; Detail = "would create $path"; To = $path } }
    try {
        New-Item -ItemType Directory -Path $path -Force -ErrorAction Stop | Out-Null
        return @{ Status = 'done'; Detail = "created $path"; To = $path }
    } catch { return @{ Status = 'failed'; Detail = "could not create $($path): $($_.Exception.Message)"; To = '' } }
}

function ConvertFrom-KitWslText {
    <#
    wsl.exe writes UTF-16LE unless WSL_UTF8=1, so its lines read as UTF-8 carry
    NUL characters (and a mangled BOM). Strip them so either form parses.
    #>
    param([string[]]$Lines)
    return @(@($Lines) | ForEach-Object { ("$_" -replace "`0", '' -replace "[$([char]0xFEFF)$([char]0xFFFD)]", '').TrimEnd() })
}

function Select-KitUbuntuDistro {
    <#
    Newest Ubuntu LTS from `wsl --list --online` output: the highest Ubuntu-NN.04
    with an even NN (LTS releases); 'Ubuntu' when none is listed. No header
    needed, so localized output parses too.
    #>
    param([string[]]$Lines)
    $best = $null; $bestMajor = -1
    foreach ($l in (ConvertFrom-KitWslText $Lines)) {
        $tok = ($l.Trim() -split '\s+')[0]
        if ($tok -match '^Ubuntu-(\d+)\.04$') {
            $major = [int]$Matches[1]
            if (($major % 2) -eq 0 -and $major -gt $bestMajor) { $bestMajor = $major; $best = $tok }
        }
    }
    if ($best) { return $best }
    return 'Ubuntu'
}

function Get-KitWslDistros {
    <# WSL distributions registered for this user (registry, no wsl.exe call: safe when WSL is missing). #>
    $k = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss'
    if (-not (Test-Path -LiteralPath $k)) { return @() }
    return @(Get-ChildItem -LiteralPath $k -ErrorAction SilentlyContinue | ForEach-Object { $_.GetValue('DistributionName') } | Where-Object { $_ } | ForEach-Object { [string]$_ })
}

function Test-KitWslInstalled {
    <# The WSL app (Store/MSI package, %ProgramFiles%\WSL) is present. The inbox wsl.exe stub alone does not count. #>
    if (Test-Path -LiteralPath (Join-Path $env:ProgramFiles 'WSL\wsl.exe')) { return $true }
    try { if (Get-AppxPackage -Name 'MicrosoftCorporationII.WindowsSubsystemForLinux' -ErrorAction Stop) { return $true } } catch {}
    return $false
}

function Get-KitWslExe {
    $p = Join-Path $env:ProgramFiles 'WSL\wsl.exe'
    if (Test-Path -LiteralPath $p) { return $p }
    return (Join-Path $env:SystemRoot 'System32\wsl.exe')
}

function Test-KitRebootNeeded {
    <# A Windows restart is needed: exit 3010/1641, or the output says so. #>
    param([int]$ExitCode, [string[]]$Out)
    if ($ExitCode -in 3010, 1641) { return $true }
    foreach ($l in @($Out)) { if ("$l" -match '(?i)reboot|restart (the|your) (system|computer|pc|machine)') { return $true } }
    return $false
}

function Invoke-KitElevatedCapture {
    <#
    Run a console program as administrator with its output captured. Already
    elevated: Invoke-KitProcess. Otherwise one UAC prompt: a hidden cmd.exe runs
    it with output redirected to a temp file (the elevated process does not
    inherit this environment, so -Environment is set inside that cmd).
    Returns @{ Ec; Out; Err; Started }; Ec 1223 = the prompt was declined.
    #>
    param([Parameter(Mandatory)][string]$FilePath, [string[]]$ArgumentList = @(), [hashtable]$Environment = @{})
    if (Test-KitAdmin) {
        $saved = @{}
        foreach ($k in @($Environment.Keys)) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, [string]$Environment[$k]) }
        try { return (Invoke-KitProcess -FilePath $FilePath -ArgumentList $ArgumentList) }
        finally { foreach ($k in @($saved.Keys)) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) } }
    }
    $out = Join-Path $env:TEMP ('my-win-kit-elevated-{0}.txt' -f [guid]::NewGuid().ToString('N'))
    $sets = (@($Environment.Keys) | ForEach-Object { "set $_=$($Environment[$_])&& " }) -join ''
    $line = '/d /s /c "' + $sets + '"' + $FilePath + '" ' + (ConvertTo-KitArgLine $ArgumentList) + ' > "' + $out + '" 2>&1"'
    $cmdExe = $env:ComSpec; if (-not $cmdExe) { $cmdExe = 'cmd.exe' }
    try { $proc = Start-Process -FilePath $cmdExe -ArgumentList $line -Verb RunAs -WindowStyle Hidden -PassThru -ErrorAction Stop }
    catch { return @{ Ec = 1223; Out = @(); Err = @('administrator prompt declined'); Started = $false } }
    $proc.WaitForExit()
    $lines = @()
    if (Test-Path -LiteralPath $out) {
        try { $lines = @(Split-KitOutputLines ([IO.File]::ReadAllText($out))) } catch {}
        Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue
    }
    return @{ Ec = [int]$proc.ExitCode; Out = $lines; Err = @(); Started = $true }
}

function Invoke-KitWslUbuntu {
    <#
    WSL installed and current (`wsl --install --no-distribution`, else
    `wsl --update`; as administrator), then the newest Ubuntu LTS unless it is
    already registered. The distro's first run (Linux user name + password)
    shares the console, so the catalogue entry is Interactive.
    Returns @{ Status = installed|current|dryrun|failed; Detail; To }.
    #>
    param([switch]$DryRun, [scriptblock]$OnStatus)
    $notify = $OnStatus
    function Send-Note([string]$t) { if ($notify) { try { & $notify $t } catch {} } }
    $hasWsl = Test-KitWslInstalled
    $a = if ($hasWsl) { @('--update') } else { @('--install', '--no-distribution') }
    if ($DryRun) {
        return @{ Status = 'dryrun'; Detail = "wsl $($a -join ' ') (admin), then wsl --install -d <newest Ubuntu LTS> unless it is installed"; To = '' }
    }
    $wsl = Get-KitWslExe
    Send-Note $(if ($hasWsl) { 'updating WSL (Windows asks for admin)' } else { 'installing WSL (Windows asks for admin)' })
    Write-KitLog "wsl $($a -join ' ')  (elevated)"
    $r = Invoke-KitElevatedCapture -FilePath $wsl -ArgumentList $a -Environment @{ WSL_UTF8 = '1' }
    $out = @(ConvertFrom-KitWslText (@($r.Out) + @($r.Err)) | Where-Object { $_.Trim() })
    foreach ($l in ($out | Select-Object -Last 15)) { Write-KitLog "  | $l" }
    Write-KitLog "  exit $($r.Ec)"
    if ($r.Ec -eq 1223) { return @{ Status = 'failed'; Detail = 'administrator prompt declined'; To = '' } }
    if (Test-KitRebootNeeded -ExitCode $r.Ec -Out $out) { return @{ Status = 'failed'; Detail = 'WSL installed - restart Windows, then run this again to add Ubuntu'; To = '' } }
    $last = if ($out.Count) { $out[-1].Trim() } else { '' }
    if ($r.Ec -ne 0 -and -not $hasWsl) { return @{ Status = 'failed'; Detail = "wsl --install exit $($r.Ec): $last".TrimEnd(' ', ':'); To = '' } }
    $wslNote = ''
    if ($r.Ec -ne 0) { $wslNote = "wsl --update exit $($r.Ec); " }
    $wsl = Get-KitWslExe

    Send-Note 'finding the newest Ubuntu LTS'
    $saved = $env:WSL_UTF8; $env:WSL_UTF8 = '1'
    try { $lr = Invoke-KitProcess -FilePath $wsl -ArgumentList @('--list', '--online') -TimeoutSec 30 } finally { $env:WSL_UTF8 = $saved }
    $name = Select-KitUbuntuDistro -Lines (@($lr.Out) + @($lr.Err))
    Write-KitLog "  newest Ubuntu LTS: $name (wsl --list --online exit $($lr.Ec))"
    $ver = Get-KitVersionText $name; if (-not $ver) { $ver = '' }
    if (@(Get-KitWslDistros) -contains $name) { return @{ Status = 'current'; Detail = "$($wslNote)WSL up to date, $name already installed"; To = $ver } }

    Send-Note "installing $name - it asks for a new Linux user name and password; type exit to come back here"
    Write-KitLog "wsl --install -d $name  (console attached: first-run user set-up)"
    & $wsl --install -d $name
    $ec = $LASTEXITCODE; if ($null -eq $ec) { $ec = 1 }
    Write-KitLog "  exit $ec"
    if (@(Get-KitWslDistros) -contains $name) { return @{ Status = 'installed'; Detail = "$($wslNote)$name installed"; To = $ver } }
    if ($ec -in 3010, 1641) { return @{ Status = 'failed'; Detail = 'restart Windows, then run this again'; To = '' } }
    return @{ Status = 'failed'; Detail = "$($wslNote)wsl --install -d $name exit $ec (see log)"; To = '' }
}

function Get-KitDetect {
    <#
    Built-in install checks, named by a catalogue entry's Detect key. Returns the
    version text ('' = installed, version unknown) or $null (not installed).
    #>
    param([Parameter(Mandatory)][string]$Name)
    try {
        switch ($Name) {
            'dev-folder'  { if (Test-Path -LiteralPath (Get-KitDevFolderPath) -PathType Container) { return '' }; return $null }
            'ctt-profile' { if (Test-KitCttProfile) { return '' }; return $null }
            'claude'      {
                # Matches Test-KitClaudeCode (%USERPROFILE%\.local\bin\claude.exe or claude.exe on PATH, incl. WinGet)
                $exe = Test-KitClaudeCode
                if (-not $exe) { return $null }
                try {
                    $r = Invoke-KitProcess -FilePath $exe -ArgumentList @('--version') -TimeoutSec 20
                    if ($r.Started -and -not $r['TimedOut']) {
                        $v = Get-KitVersionText ((@($r.Out) + @($r.Err)) -join "`n")
                        if ($v) { return $v }
                    }
                } catch {}
                return ''
            }
            'hermes'      {
                # Read the installed package metadata: `hermes --version` runs a git fetch that can hang for minutes.
                $root = Join-Path $env:LOCALAPPDATA 'hermes\hermes-agent'
                if (-not (Test-Path -LiteralPath $root -PathType Container)) { return $null }
                $sp = Join-Path $root 'venv\Lib\site-packages'
                $di = @(Get-ChildItem -LiteralPath $sp -Directory -Filter 'hermes_agent-*.dist-info' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
                if ($di.Count) { $v = Get-KitVersionText ($di[0].Name -replace '^hermes_agent-', '' -replace '\.dist-info$', ''); if ($v) { return $v } }
                return ''
            }
            'tailnet'     {
                # set up = every step that can be read here holds (no Tailscale = not set up, no child process)
                if (-not (Test-Path -LiteralPath (Get-KitTailscaleExe))) { return $null }
                $cfg = Get-KitTailnetConfig; if (-not $cfg) { return $null }
                $rows = @(Test-KitTailnetState -State (Get-KitTailnetState -Config $cfg) -Config $cfg)
                if (@($rows | Where-Object { $_.Ok -eq $false }).Count) { return $null }
                return ''
            }
            'wsl-ubuntu'  {
                $best = $null; $bestMajor = -2
                foreach ($d in @(Get-KitWslDistros | Where-Object { $_ -match '^Ubuntu(-\d+\.\d+)?$' })) {
                    $m = -1; if ($d -match '^Ubuntu-(\d+)\.') { $m = [int]$Matches[1] }
                    if ($m -gt $bestMajor) { $bestMajor = $m; $best = $d }
                }
                if (-not $best) { return $null }
                $v = Get-KitVersionText $best; if ($v) { return $v }; return ''
            }
            default { return $null }
        }
    } catch { return $null }
}

# ---------------------------------------------------------------- per-PC preferences (local, never GitHub)

function Get-KitLocalPrefsFile { return (Join-Path $script:StateDir 'local-settings.json') }

function Get-KitLocalPrefs {
    <# This PC's own preferences (%LOCALAPPDATA%\my-win-kit\local-settings.json): ordered hashtable. #>
    $f = Get-KitLocalPrefsFile
    if (Test-Path -LiteralPath $f) { try { $d = ConvertFrom-KitJsonText ([IO.File]::ReadAllText($f)); if ($d -is [System.Collections.IDictionary]) { return $d } } catch {} }
    return [ordered]@{}
}

function Set-KitLocalPref {
    <# Save one per-PC preference locally. Never touches config/*.json or GitHub. #>
    param([Parameter(Mandatory)][string]$Name, $Value)
    $d = Get-KitLocalPrefs
    $d[$Name] = $Value
    if (-not (Test-Path -LiteralPath $script:StateDir)) { New-Item -ItemType Directory -Path $script:StateDir -Force | Out-Null }
    [IO.File]::WriteAllText((Get-KitLocalPrefsFile), (ConvertTo-KitJsonDocument $d), [Text.UTF8Encoding]::new($false))
    Write-KitRunLog "prefs: $Name = $(ConvertTo-KitJsonValue $Value) (this PC: $(Get-KitLocalPrefsFile))"
}

function Get-KitLocalSwitch {
    <#
    Effective value of an on/off setting a PC can override: this PC's
    local-settings.json, else settings.json, else -Default. -Legacy = older
    names of the same setting, read after -Name at each level.
    @{ On; Source = 'this PC' | 'shared' | 'default' }. The loader (5.1, no
    module) applies the same order on its own copy of the files.
    #>
    param([Parameter(Mandatory)][string]$Name, [bool]$Default = $true, [string[]]$Legacy = @())
    $names = @($Name) + @($Legacy | Where-Object { $_ })
    $loc = Get-KitLocalPrefs
    foreach ($n in $names) { if ($loc.Contains($n) -and $loc[$n] -is [bool]) { return [pscustomobject]@{ On = [bool]$loc[$n]; Source = 'this PC' } } }
    $s = $script:Config['settings.json']
    foreach ($n in $names) { if ($s -and $s.Contains($n) -and $s[$n] -is [bool]) { return [pscustomobject]@{ On = [bool]$s[$n]; Source = 'shared' } } }
    return [pscustomobject]@{ On = $Default; Source = 'default' }
}

function Get-KitAutoInstallPwsh {
    <# Older name of Get-KitAutoInstallEssentials (autoInstallPwsh became autoInstallEssentials in kit 2.7.0). #>
    return (Get-KitAutoInstallEssentials)
}

function Get-KitElevateAtStart {
    <# "Ask for administrator rights once at start" (elevateAtStart): the loader relaunches the kit elevated. #>
    return (Get-KitLocalSwitch -Name 'elevateAtStart' -Default $true)
}

# ---------------------------------------------------------------- de-elevation (NoAdmin installs from an elevated kit)

$script:WG_PROHIBITS_ELEVATION    = -1978335146   # 0x8A150056 APPINSTALLER_CLI_ERROR_INSTALLER_PROHIBITS_ELEVATION
$script:WG_ADMIN_CONTEXT_PROHIBITED = -1978335107 # 0x8A15007D APPINSTALLER_CLI_ERROR_ADMIN_CONTEXT_ACTION_PROHIBITED (user-scope package)

function Get-KitSessionUser {
    <#
    The user signed in to this Windows session: the owner of explorer.exe in
    this process's session. @{ Sid; Name } or $null (no Explorer shell).
    Testing: MYWINKIT_SIMULATE_SESSION_USER = same | other | a SID.
    #>
    $sim = $env:MYWINKIT_SIMULATE_SESSION_USER
    if ($sim) {
        $me = [Security.Principal.WindowsIdentity]::GetCurrent()
        if ($sim -eq 'same') { return @{ Sid = $me.User.Value; Name = $me.Name } }
        if ($sim -eq 'other') { return @{ Sid = 'S-1-5-21-0-0-0-1001'; Name = 'PC\signed-in-user' } }
        return @{ Sid = $sim; Name = $sim }
    }
    try {
        $sess = [Diagnostics.Process]::GetCurrentProcess().SessionId
        $ex = @(Get-CimInstance -ClassName Win32_Process -Filter "Name = 'explorer.exe' AND SessionId = $sess" -ErrorAction Stop | Select-Object -First 1)
        if (-not $ex.Count) { return $null }
        $o = Invoke-CimMethod -InputObject $ex[0] -MethodName GetOwner -ErrorAction Stop
        $s = Invoke-CimMethod -InputObject $ex[0] -MethodName GetOwnerSid -ErrorAction Stop
        if (-not $s.Sid) { return $null }
        $name = if ($o.Domain) { "$($o.Domain)\$($o.User)" } else { [string]$o.User }
        return @{ Sid = [string]$s.Sid; Name = $name }
    } catch { return $null }
}

function Test-KitDeElevate {
    <#
    Routing decision: run this package's installer at the signed-in user's
    normal rights? Yes when the catalogue marks it NoAdmin, the kit is
    elevated, and it is not Interactive (a de-elevated run cannot share the
    console). -IsAdmin injects the elevation state (tests).
    #>
    param([Parameter(Mandatory)]$Package, $IsAdmin = $null)
    if ($null -eq $IsAdmin) { $IsAdmin = Test-KitAdmin }
    return [bool]($Package.NoAdmin -and $IsAdmin -and -not $Package.Interactive)
}

function ConvertTo-KitPsLiteral([string]$s) { return "'" + $s.Replace("'", "''") + "'" }

function Get-KitDeElevatedCommand {
    <#
    The PowerShell text a de-elevated task runs: the program with its
    arguments, all output to -OutFile, the exit code to -EcFile.
    #>
    param([Parameter(Mandatory)][string]$FilePath, [string[]]$ArgumentList = @(), [Parameter(Mandatory)][string]$OutFile, [Parameter(Mandatory)][string]$EcFile)
    $argText = (@($ArgumentList) | ForEach-Object { ConvertTo-KitPsLiteral ([string]$_) }) -join ' '
    return @"
`$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}
try { `$o = @(& $(ConvertTo-KitPsLiteral $FilePath) $argText 2>&1 | ForEach-Object { "`$_" }); `$c = `$LASTEXITCODE; if (`$null -eq `$c) { `$c = 0 } } catch { `$o = @("`$_"); `$c = 1 }
[IO.File]::WriteAllLines($(ConvertTo-KitPsLiteral $OutFile), [string[]]`$o, (New-Object Text.UTF8Encoding `$false))
[IO.File]::WriteAllText($(ConvertTo-KitPsLiteral $EcFile), [string]`$c)
exit `$c
"@
}

function Invoke-KitDeElevated {
    <#
    .SYNOPSIS
        Run a program at the signed-in user's normal (medium) integrity from an
        elevated kit, wait for it, return @{ Ec; Out; Err; Started } like
        Invoke-KitProcess.
    .DESCRIPTION
        A one-shot scheduled task (Task Scheduler COM API, no module): principal
        = the session user (explorer.exe owner), logon type InteractiveToken,
        RunLevel LUA (limited). Task Scheduler starts it with that user's
        filtered token, the same token Explorer has, so the installer runs at
        medium integrity in the user's own profile. The task runs a hidden
        PowerShell that writes the output and exit code to temp files; the kit
        polls for them, then deletes the task. Not `runas /trustlevel`: that
        gives a restricted token, not a normal one.
        Testing: MYWINKIT_SIMULATE_DEELEVATE=ok|fail returns that result without
        creating a task.
    #>
    param([Parameter(Mandatory)][string]$FilePath, [string[]]$ArgumentList = @(), [int]$TimeoutSec = 3600)
    $sim = $env:MYWINKIT_SIMULATE_DEELEVATE
    if ($sim -in 'ok', 'fail') {
        Write-KitLog "de-elevated (simulated $sim): $FilePath $($ArgumentList -join ' ')"
        $ec = 0; if ($sim -eq 'fail') { $ec = 1 }
        return @{ Ec = $ec; Out = @("simulated de-elevated run ($sim)"); Err = @(); Started = $true }
    }
    $user = Get-KitSessionUser
    if (-not $user) { return @{ Ec = 1; Out = @(); Err = @('no signed-in user found (Explorer is not running), cannot drop administrator rights'); Started = $false } }
    $file = $FilePath
    if (-not [IO.Path]::IsPathRooted($file)) { $c = Get-Command $file -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1; if ($c) { $file = $c.Path } }
    $tag = [guid]::NewGuid().ToString('N')
    $dir = Join-Path $env:TEMP 'my-win-kit'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $outF = Join-Path $dir "deelevated-$tag.out"; $ecF = Join-Path $dir "deelevated-$tag.ec"
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes((Get-KitDeElevatedCommand -FilePath $file -ArgumentList $ArgumentList -OutFile $outF -EcFile $ecF)))
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $psArgs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -EncodedCommand $enc"
    # conhost --headless: no console window at all (also when Windows Terminal is the default terminal)
    $exe = $ps; $args2 = $psArgs
    $conhost = Join-Path $env:SystemRoot 'System32\conhost.exe'
    if (Test-Path -LiteralPath $conhost) { $exe = $conhost; $args2 = "--headless `"$ps`" $psArgs" }
    $name = "my-win-kit-deelevated-$tag"
    Write-KitLog "de-elevated (task $name for $($user.Name), RunLevel LUA): $file $($ArgumentList -join ' ')"
    $folder = $null; $registered = $false
    try {
        $svc = New-Object -ComObject 'Schedule.Service'
        $svc.Connect()
        $folder = $svc.GetFolder('\')
        $td = $svc.NewTask(0)
        $td.RegistrationInfo.Description = 'my-win-kit: one install at normal user rights (deleted after the run)'
        $td.Principal.UserId = $user.Name
        $td.Principal.LogonType = 3        # TASK_LOGON_INTERACTIVE_TOKEN: the user's own logon session
        $td.Principal.RunLevel = 0         # TASK_RUNLEVEL_LUA: limited (filtered) token, medium integrity
        $td.Settings.Enabled = $true
        $td.Settings.AllowDemandStart = $true
        $td.Settings.DisallowStartIfOnBatteries = $false
        $td.Settings.StopIfGoingOnBatteries = $false
        $td.Settings.ExecutionTimeLimit = [Xml.XmlConvert]::ToString([TimeSpan]::FromSeconds([Math]::Max($TimeoutSec + 60, 120)))
        $td.Settings.Hidden = $true
        $act = $td.Actions.Create(0)       # TASK_ACTION_EXEC
        $act.Path = $exe
        $act.Arguments = $args2
        $act.WorkingDirectory = $dir
        $task = $folder.RegisterTaskDefinition($name, $td, 6, $user.Name, $null, 3)   # 6 = create or update; 3 = interactive token
        $registered = $true
        [void]$task.Run($null)
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
            if (Test-Path -LiteralPath $ecF) { break }
            Start-Sleep -Milliseconds 400
            $t = $folder.GetTask($name)
            # 4 = running; 0x41301 = still running, 0x41303 = has not run yet
            if ($sw.Elapsed.TotalSeconds -gt 3 -and $t.State -ne 4 -and $t.LastTaskResult -notin 267009, 267011 -and -not (Test-Path -LiteralPath $ecF)) { Start-Sleep -Milliseconds 500; break }
        }
        $lines = @(); if (Test-Path -LiteralPath $outF) { try { $lines = @(Split-KitOutputLines ([IO.File]::ReadAllText($outF))) } catch {} }
        if (Test-Path -LiteralPath $ecF) {
            $ec = 1; [void][int]::TryParse(([IO.File]::ReadAllText($ecF)).Trim(), [ref]$ec)
            return @{ Ec = $ec; Out = $lines; Err = @(); Started = $true }
        }
        $last = 0; try { $last = [int]$folder.GetTask($name).LastTaskResult } catch {}
        if ($sw.Elapsed.TotalSeconds -ge $TimeoutSec) { try { $folder.GetTask($name).Stop(0) } catch {}; return @{ Ec = 1; Out = $lines; Err = @("timed out after $TimeoutSec s"); Started = $true; TimedOut = $true } }
        return @{ Ec = $(if ($last) { $last } else { 1 }); Out = $lines; Err = @('the de-elevated task ended without a result (task result 0x{0:X8})' -f $last); Started = $true }
    } catch {
        return @{ Ec = 1; Out = @(); Err = @("could not run at normal user rights: $($_.Exception.Message)"); Started = $false }
    } finally {
        if ($registered -and $folder) { try { $folder.DeleteTask($name, 0) } catch {} }
        Remove-Item -LiteralPath $outF, $ecF -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-KitChild {
    <#
    Invoke-KitProcess, or Invoke-KitDeElevated when -DeElevate (NoAdmin package,
    elevated kit). When de-elevation cannot start (e.g. headless / SSH session
    with no Explorer, or same-account Task Scheduler failure), falls back to
    Invoke-KitProcess only if no OTHER session user is signed in.
    #>
    param([Parameter(Mandatory)][string]$FilePath, [string[]]$ArgumentList = @(), [switch]$DeElevate, [int]$TimeoutSec = 0)
    if ($DeElevate) {
        $deArgs = @{ FilePath = $FilePath; ArgumentList = $ArgumentList }
        if ($TimeoutSec -gt 0) { $deArgs['TimeoutSec'] = $TimeoutSec }
        $r = Invoke-KitDeElevated @deArgs
        if ($r.Started) { return $r }
        $su = Get-KitSessionUser
        $meSid = try { [Security.Principal.WindowsIdentity]::GetCurrent().User.Value } catch { '' }
        if (-not $su -or ($meSid -and $su.Sid -eq $meSid)) {
            Write-KitLog "  could not drop administrator rights ($(@($r.Err) -join ' ')) - running in this (same user) context"
            return (Invoke-KitProcess -FilePath $FilePath -ArgumentList $ArgumentList -TimeoutSec $TimeoutSec)
        }
        return $r
    }
    return (Invoke-KitProcess -FilePath $FilePath -ArgumentList $ArgumentList -TimeoutSec $TimeoutSec)
}

# ================================================================ essentials (the loader sets these up at every start)
# Order (install.ps1): PowerShell 7, Windows Terminal (both in the loader), then the steps here:
# Claude Code CLI, CaskaydiaCove Nerd Font, Windows Terminal settings (config/terminal.json),
# Windows Terminal as the default terminal app. Each step checks first and does nothing when it
# is already done. One setting turns all of it off: autoInstallEssentials (legacy: autoInstallPwsh).
# Testing: MYWINKIT_SIMULATE_ESSENTIALS = absent | present | <steps that are present, e.g. claude,font>
# simulates detection and install (nothing on the PC is read or changed); MYWINKIT_SIMULATE_INSTALL=fail
# fails every simulated install, MYWINKIT_SIMULATE_FAIL=<steps> only those.

$script:EssentialSteps = @('claude', 'font', 'terminal-settings', 'default-terminal')
$script:EssentialLabels = @{ 'claude' = 'Claude Code'; 'font' = 'CaskaydiaCove Nerd Font'; 'terminal-settings' = 'Terminal settings'; 'default-terminal' = 'Default terminal app' }
# HKCU\Console\%%Startup values that make Windows Terminal (stable) the default terminal app
# (learn.microsoft.com/windows/terminal/group-policy; Preview and "let Windows decide" use other GUIDs).
$script:WtDelegationConsole  = '{2EACA947-7F5F-4CFA-BA87-8F7FBEEFBE69}'
$script:WtDelegationTerminal = '{E12CFF52-A866-4C77-9A90-F570A7AA2C6B}'
$script:ConsoleStartupKey = 'HKCU:\Console\%%Startup'
$script:ClaudeInstallUrl = 'https://claude.ai/install.ps1'
$script:ClaudeExe = '%USERPROFILE%\.local\bin\claude.exe'
$script:NerdFontApi = 'https://api.github.com/repos/ryanoasis/nerd-fonts/releases/latest'
$script:NerdFontAsset = 'CascadiaCode.zip'
$script:NerdFontProbe = 'CaskaydiaCoveNerdFontMono-Regular.ttf'   # the face Terminal uses: "CaskaydiaCove Nerd Font Mono"
$script:FontsRegPath = 'SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts'

function Get-KitAutoInstallEssentials {
    <# "Install essentials on start" (autoInstallEssentials; the older autoInstallPwsh still counts). #>
    return (Get-KitLocalSwitch -Name 'autoInstallEssentials' -Legacy 'autoInstallPwsh' -Default $true)
}

function Get-KitEssentialSim {
    <# '' = real run; 'present' | 'ok' | 'fail' = simulated (tests). #>
    param([Parameter(Mandatory)][string]$Name)
    $s = [string]$env:MYWINKIT_SIMULATE_ESSENTIALS
    if (-not $s) { return '' }
    $present = @()
    if ($s -eq 'present') { $present = $script:EssentialSteps } elseif ($s -ne 'absent') { $present = @($s -split '[,; ]+' | Where-Object { $_ }) }
    if ($present -contains $Name) { return 'present' }
    $fails = @([string]$env:MYWINKIT_SIMULATE_FAIL -split '[,; ]+' | Where-Object { $_ })
    if ($env:MYWINKIT_SIMULATE_INSTALL -eq 'fail' -or $fails -contains $Name) { return 'fail' }
    return 'ok'
}

# ---------------------------------------------------------------- JSON with comments (Windows Terminal's settings.json)

function Remove-KitJsonComments {
    <# Strip // and /* */ comments and trailing commas outside strings, so ConvertFrom-Json (5.1 too) reads JSONC. #>
    param([AllowEmptyString()][string]$Text)
    $sb = New-Object System.Text.StringBuilder ($Text.Length)
    $n = $Text.Length; $i = 0; $inStr = $false
    while ($i -lt $n) {
        $c = $Text[$i]
        if ($inStr) {
            [void]$sb.Append($c)
            if ($c -eq [char]'\' -and $i + 1 -lt $n) { [void]$sb.Append($Text[$i + 1]); $i += 2; continue }
            if ($c -eq [char]'"') { $inStr = $false }
            $i++; continue
        }
        if ($c -eq [char]'"') { $inStr = $true; [void]$sb.Append($c); $i++; continue }
        if ($c -eq [char]'/' -and $i + 1 -lt $n -and $Text[$i + 1] -eq [char]'/') { while ($i -lt $n -and $Text[$i] -ne [char]"`n") { $i++ }; continue }
        if ($c -eq [char]'/' -and $i + 1 -lt $n -and $Text[$i + 1] -eq [char]'*') { $e = $Text.IndexOf('*/', $i + 2); if ($e -lt 0) { $i = $n } else { $i = $e + 2 }; continue }
        if ($c -eq [char]',') {
            # trailing comma: only whitespace before the next } or ]
            $j = $i + 1; while ($j -lt $n -and [char]::IsWhiteSpace($Text[$j])) { $j++ }
            if ($j -lt $n -and ($Text[$j] -eq [char]'}' -or $Text[$j] -eq [char]']')) { $i++; continue }
        }
        [void]$sb.Append($c); $i++
    }
    return $sb.ToString()
}

function ConvertFrom-KitJsoncText {
    <# JSON with comments -> ordered hashtables / arrays. Throws when it does not parse. #>
    param([AllowEmptyString()][string]$Text)
    if (-not $Text.Trim()) { throw 'empty file' }
    $t = $Text.TrimStart([char]0xFEFF)
    # fast path: Terminal writes plain JSON itself; the character scan (slow in 5.1) only when needed
    if ($t -notmatch '//|/\*|,\s*[}\]]') { try { return (ConvertFrom-KitJsonText $t) } catch {} }
    return (ConvertFrom-KitJsonText (Remove-KitJsonComments $t))
}

function ConvertTo-KitJsonPretty {
    <# Indented JSON (4 spaces, ASCII with \uXXXX escapes), the layout Windows Terminal writes itself. #>
    param($Value, [int]$Level = 0)
    $ind = '    ' * ($Level + 1); $end = '    ' * $Level
    if ($Value -is [System.Collections.IDictionary]) {
        if ($Value.PSBase.Count -eq 0) { return '{}' }
        $parts = @(foreach ($k in @($Value.PSBase.Keys)) { $ind + (ConvertTo-KitJsonValue ([string]$k)) + ': ' + (ConvertTo-KitJsonPretty -Value $Value[$k] -Level ($Level + 1)) })
        return "{`n" + ($parts -join ",`n") + "`n$end}"
    }
    if ($Value -is [System.Collections.IList] -and $Value -isnot [string]) {
        if (@($Value).Count -eq 0) { return '[]' }
        $parts = @(foreach ($x in @($Value)) { $ind + (ConvertTo-KitJsonPretty -Value $x -Level ($Level + 1)) })
        return "[`n" + ($parts -join ",`n") + "`n$end]"
    }
    return (ConvertTo-KitJsonValue $Value)
}

function Copy-KitJsonValue($v) {
    <# Deep copy of parsed JSON (ordered hashtables / arrays), so merging never changes the source. #>
    if ($v -is [System.Collections.IDictionary]) { $h = [ordered]@{}; foreach ($k in @($v.PSBase.Keys)) { $h[$k] = Copy-KitJsonValue $v[$k] }; return $h }
    if ($v -is [System.Collections.IList] -and $v -isnot [string]) { return , @(foreach ($x in @($v)) { Copy-KitJsonValue $x }) }
    return $v
}

function Merge-KitJsonInto {
    <# Set every key of -Source on -Target (objects merge key by key, anything else is replaced). Adds changed paths to -Changes. #>
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Target, [Parameter(Mandatory)][System.Collections.IDictionary]$Source, [string]$Prefix, [System.Collections.Generic.List[string]]$Changes)
    foreach ($k in @($Source.PSBase.Keys)) {
        $sv = $Source[$k]; $path = if ($Prefix) { "$Prefix.$k" } else { [string]$k }
        if ($sv -is [System.Collections.IDictionary] -and $Target.Contains($k) -and $Target[$k] -is [System.Collections.IDictionary]) {
            Merge-KitJsonInto -Target $Target[$k] -Source $sv -Prefix $path -Changes $Changes
            continue
        }
        if (-not $Target.Contains($k) -or (ConvertTo-KitJsonValue $Target[$k]) -ne (ConvertTo-KitJsonValue $sv)) {
            $Target[$k] = Copy-KitJsonValue $sv
            if ($null -ne $Changes) { $Changes.Add($path) }
        }
    }
}

# ---------------------------------------------------------------- Windows Terminal settings

function Get-KitTerminalSettingsPath {
    <#
    Windows Terminal's settings.json for this user: the Store/winget package
    (LocalState), or the unpackaged copy when only that one exists.
    Testing: MYWINKIT_WT_SETTINGS = another file.
    #>
    if ($env:MYWINKIT_WT_SETTINGS) { return $env:MYWINKIT_WT_SETTINGS }
    $pkg = Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.WindowsTerminal_8wekyb3d8bbwe\LocalState\settings.json'
    $unp = Join-Path $env:LOCALAPPDATA 'Microsoft\Windows Terminal\settings.json'
    if (-not (Test-Path -LiteralPath $pkg) -and (Test-Path -LiteralPath $unp)) { return $unp }
    return $pkg
}

function Get-KitTerminalConfig {
    <#
    The desired Terminal settings (config/terminal.json): cache -> bundled copy
    (-Online: GitHub first, like the other config files). $null when none.
    #>
    param([Parameter(Mandatory)][string]$KitRoot, [switch]$Online)
    if ($Online -or -not $script:Config.ContainsKey('terminal.json')) { Read-KitConfigFile -Name 'terminal.json' -KitRoot $KitRoot -Offline:(-not $Online) }
    $d = $script:Config['terminal.json']
    if ($d -is [System.Collections.IDictionary] -and $d.Contains('defaultProfile')) { return $d }
    return $null
}

function Resolve-KitTerminalStartDir {
    <#
    Starting folder for every Terminal profile: -Prefer (a folder, environment
    variables expanded) when that folder exists, else -Fallback (default: the
    kit's dev folder, D:\dev\git or C:\dev\git), created when missing unless
    -DryRun. -Prefer 'dev-folder' (the default) = the dev folder itself.
    @{ Path; Source = prefer|fallback|home; Created }.
    #>
    param([string]$Prefer = 'dev-folder', [string]$Fallback, [switch]$DryRun)
    if (-not $PSBoundParameters.ContainsKey('Fallback') -or $Fallback -eq 'dev-folder') { $Fallback = Get-KitDevFolderPath }
    if ($Prefer -eq 'dev-folder') { $Prefer = '' }
    $p = [Environment]::ExpandEnvironmentVariables($Prefer)
    if ($p -and $p -notmatch '%' -and (Test-Path -LiteralPath $p -PathType Container)) { return @{ Path = $p; Source = 'prefer'; Created = $false } }
    if ($Fallback) {
        if (Test-Path -LiteralPath $Fallback -PathType Container) { return @{ Path = $Fallback; Source = 'fallback'; Created = $false } }
        if ($DryRun) { return @{ Path = $Fallback; Source = 'fallback'; Created = $false } }
        try { New-Item -ItemType Directory -Path $Fallback -Force -ErrorAction Stop | Out-Null; return @{ Path = $Fallback; Source = 'fallback'; Created = $true } } catch {}
    }
    return @{ Path = '%USERPROFILE%'; Source = 'home'; Created = $false }
}

function Get-KitSha256Hex {
    <# Lower-case hex SHA-256 of the trimmed, upper-cased text (5.1-safe). #>
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $b = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes(([string]$Text).Trim().ToUpperInvariant())) } finally { $sha.Dispose() }
    return (($b | ForEach-Object { $_.ToString('x2') }) -join '')
}

function Get-KitMachineIds {
    <#
    Hardware identity of this PC for per-machine settings: SHA-256 hashes (never
    the raw ids) of the SMBIOS UUID and of the product serial
    (Win32_ComputerSystemProduct). Survives a Windows reinstall and a rename.
    A UUID that is all F or all 0 (boards that do not report one) is not usable:
    UuidSha256 stays empty and the serial hash is the key. Never throws.
    -Uuid / -Serial: tests supply the raw values instead of reading the PC.
    #>
    param([string]$Uuid, [string]$Serial, [switch]$FromParams)
    if (-not $FromParams) {
        try { $p = Get-CimInstance -ClassName Win32_ComputerSystemProduct -ErrorAction Stop; $Uuid = [string]$p.UUID; $Serial = [string]$p.IdentifyingNumber } catch { $Uuid = ''; $Serial = '' }
    }
    $u = ([string]$Uuid).Trim().ToUpperInvariant(); $sn = ([string]$Serial).Trim().ToUpperInvariant()
    $uHash = ''; $sHash = ''
    if ($u -and $u -notmatch '^[F0\-]+$') { $uHash = Get-KitSha256Hex $u }
    if ($sn -and $sn -notmatch '^(0+|TO BE FILLED BY O\.E\.M\.|DEFAULT STRING|SYSTEM SERIAL NUMBER|NONE|N/A)$') { $sHash = Get-KitSha256Hex $sn }
    return @{ UuidSha256 = $uHash; SerialSha256 = $sHash }
}

function Resolve-KitTerminalMachine {
    <#
    Apply the per-machine override of config/terminal.json (machines[]) to the
    desired settings. Returns a copy of $Desired: the first matching machine's
    profiles go on top (in order), its removeProfiles guids are taken out of
    the kit profiles and listed in removeProfiles (Merge removes them from the
    PC's list too), its defaultProfile replaces the default. No match = the
    same document unchanged (no machines / removeProfiles keys added).
    Match: the UUID hash when the PC reports a usable UUID, else the serial hash.
    #>
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Desired, [Parameter(Mandatory)][System.Collections.IDictionary]$Ids)
    $hit = $null
    foreach ($m in @($Desired['machines'])) {
        if ($m -isnot [System.Collections.IDictionary] -or $m['match'] -isnot [System.Collections.IDictionary]) { continue }
        $mt = $m['match']
        if ($Ids['UuidSha256']) { if ("$($mt['uuidSha256'])" -and "$($mt['uuidSha256'])" -eq $Ids['UuidSha256']) { $hit = $m; break } }
        elseif ($Ids['SerialSha256'] -and "$($mt['serialSha256'])" -eq $Ids['SerialSha256']) { $hit = $m; break }
    }
    if (-not $hit) { return $Desired }
    $out = Copy-KitJsonValue $Desired
    $rm = @(@($hit['removeProfiles']) | Where-Object { $_ } | ForEach-Object { ([string]$_).ToLowerInvariant() })
    $profiles = New-Object System.Collections.ArrayList
    foreach ($p in @($hit['profiles'])) { if ($p -is [System.Collections.IDictionary]) { [void]$profiles.Add((Copy-KitJsonValue $p)) } }
    $mine = @($profiles | ForEach-Object { ([string]$_['guid']).ToLowerInvariant() })
    foreach ($p in @($out['profiles'])) {
        if ($p -isnot [System.Collections.IDictionary]) { continue }
        $g = ([string]$p['guid']).ToLowerInvariant()
        if ($rm -contains $g -or $mine -contains $g) { continue }
        [void]$profiles.Add($p)
    }
    $out['profiles'] = @($profiles.ToArray())
    $out['removeProfiles'] = @(@($hit['removeProfiles']) | Where-Object { $_ })
    if ($hit['defaultProfile']) { $out['defaultProfile'] = [string]$hit['defaultProfile'] }
    $out['machineLabel'] = [string]$hit['label']
    return $out
}

function Merge-KitTerminalSettings {
    <#
    .SYNOPSIS
        Merge the desired Terminal settings (config/terminal.json) into a
        settings.json. Returns @{ Status = done|current|dryrun|failed; Detail;
        Path; Backup; Changes }.
    .DESCRIPTION
        No file yet (Terminal never started): a new one with the desired
        settings (Terminal adds its generated profiles at its first start).
        Otherwise: sets the globals and profiles.defaults, adds or updates the
        profiles by guid, sets defaultProfile and the key bindings (by id; an
        entry with the same keys is replaced), and keeps everything else
        (other profiles, schemes, actions). Comments are allowed when reading.
        Writes only when something changes, after a backup to
        settings.json.bak-my-win-kit-<date>. A file that does not parse is
        never overwritten.
        -StartingDirectory goes into profiles.defaults and into each kit-managed
        profile (config/terminal.json profiles, by guid), so a profile that
        carries its own folder starts there too. -NoFont leaves the font
        out (the Nerd Font is not installed yet, so Terminal would warn);
        -NoDefaultProfile keeps the current default profile (no PowerShell 7).
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Desired,
        [string]$StartingDirectory = '',
        [switch]$NoFont,
        [switch]$NoDefaultProfile,
        [switch]$DryRun
    )
    $res = @{ Status = 'failed'; Detail = ''; Path = $Path; Backup = ''; Changes = @() }
    $exists = Test-Path -LiteralPath $Path -PathType Leaf
    $doc = $null
    if ($exists) {
        try { $doc = ConvertFrom-KitJsoncText ([IO.File]::ReadAllText($Path)) } catch { $res.Detail = "settings.json does not parse, left alone: $($_.Exception.Message)"; return $res }
        if ($doc -isnot [System.Collections.IDictionary]) { $res.Detail = 'settings.json is not a JSON object, left alone'; return $res }
    } else {
        $doc = [ordered]@{ '$help' = 'https://aka.ms/terminal-documentation'; '$schema' = 'https://aka.ms/terminal-profiles-schema' }
    }
    $before = if ($exists) { ConvertTo-KitJsonPretty $doc } else { '' }
    $changes = New-Object 'System.Collections.Generic.List[string]'

    # globals
    if ($Desired['globals'] -is [System.Collections.IDictionary]) { Merge-KitJsonInto -Target $doc -Source $Desired['globals'] -Changes $changes }
    # profiles: { defaults, list } (an old-style plain list is wrapped)
    $prof = $doc['profiles']
    if ($prof -is [System.Collections.IList]) { $prof = [ordered]@{ defaults = [ordered]@{}; list = @($prof) }; $doc['profiles'] = $prof; $changes.Add('profiles') }
    elseif ($prof -isnot [System.Collections.IDictionary]) { $prof = [ordered]@{ defaults = [ordered]@{}; list = @() }; $doc['profiles'] = $prof; $changes.Add('profiles') }
    if ($prof['defaults'] -isnot [System.Collections.IDictionary]) { $prof['defaults'] = [ordered]@{} }
    if ($prof['list'] -isnot [System.Collections.IList]) { $prof['list'] = @() }
    $defs = [ordered]@{}
    if ($Desired['profileDefaults'] -is [System.Collections.IDictionary]) { $defs = Copy-KitJsonValue $Desired['profileDefaults'] }
    if ($NoFont -and $defs.Contains('font')) { $defs.Remove('font') }
    if ($StartingDirectory) { $defs['startingDirectory'] = $StartingDirectory }
    Merge-KitJsonInto -Target $prof['defaults'] -Source $defs -Prefix 'profiles.defaults' -Changes $changes
    $list = New-Object System.Collections.ArrayList
    foreach ($x in @($prof['list'])) { [void]$list.Add($x) }
    $ins = 0   # new kit profiles go on top, in config order
    foreach ($want0 in @($Desired['profiles'])) {
        if ($want0 -isnot [System.Collections.IDictionary] -or -not $want0['guid']) { continue }
        $want = Copy-KitJsonValue $want0
        # kit-managed profiles start in the same folder, even when the PC's copy carries its own
        if ($StartingDirectory) { $want['startingDirectory'] = $StartingDirectory }
        # startingSubfolder = a folder inside the kit dev folder (per-machine profiles); never written to settings.json
        if ($want.Contains('startingSubfolder')) {
            if ($StartingDirectory -and "$($want['startingSubfolder'])") { $want['startingDirectory'] = (Join-Path $StartingDirectory ([string]$want['startingSubfolder'])) }
            $want.Remove('startingSubfolder')
        }
        $hit = $null
        foreach ($x in $list) { if ($x -is [System.Collections.IDictionary] -and ([string]$x['guid']) -eq ([string]$want['guid'])) { $hit = $x; break } }
        if ($hit) { Merge-KitJsonInto -Target $hit -Source $want -Prefix "profile '$($want['name'])'" -Changes $changes }
        else { [void]$list.Insert([Math]::Min($ins, $list.Count), (Copy-KitJsonValue $want)); $ins++; $changes.Add("profile '$($want['name'])' added") }
    }
    # per-machine removals (Resolve-KitTerminalMachine): profiles that must not be on this PC
    foreach ($rg in @($Desired['removeProfiles'])) {
        if (-not $rg) { continue }
        $gone = @($list | Where-Object { $_ -is [System.Collections.IDictionary] -and ([string]$_['guid']).ToLowerInvariant() -eq ([string]$rg).ToLowerInvariant() })
        foreach ($x in $gone) { $list.Remove($x); $changes.Add("profile '$($x['name'])' removed") }
    }
    $prof['list'] = @($list.ToArray())
    # default profile
    if ($Desired['defaultProfile'] -and -not $NoDefaultProfile -and [string]$doc['defaultProfile'] -ne [string]$Desired['defaultProfile']) { $doc['defaultProfile'] = [string]$Desired['defaultProfile']; $changes.Add('defaultProfile') }
    # key bindings: by id; an entry with the same keys but another id is replaced
    $kbs = New-Object System.Collections.ArrayList
    if ($doc['keybindings'] -is [System.Collections.IList]) { foreach ($x in @($doc['keybindings'])) { [void]$kbs.Add($x) } }
    foreach ($want in @($Desired['keybindings'])) {
        if ($want -isnot [System.Collections.IDictionary]) { continue }
        $wantText = ConvertTo-KitJsonValue $want
        $exact = $false; $drop = @()
        foreach ($x in $kbs) {
            if ($x -isnot [System.Collections.IDictionary]) { continue }
            if ((ConvertTo-KitJsonValue $x) -eq $wantText) { $exact = $true; continue }
            if (([string]$x['id'] -and [string]$x['id'] -eq [string]$want['id']) -or ([string]$x['keys'] -and [string]$x['keys'] -eq [string]$want['keys'])) { $drop += , $x }
        }
        foreach ($x in $drop) { $kbs.Remove($x) }
        if (-not $exact) { [void]$kbs.Add((Copy-KitJsonValue $want)) }
        if ($drop.Count -or -not $exact) { $changes.Add("keybinding $($want['keys'])") }
    }
    if ($kbs.Count -or $doc.Contains('keybindings')) { $doc['keybindings'] = @($kbs.ToArray()) }

    $after = ConvertTo-KitJsonPretty $doc
    $res.Changes = @($changes)
    if ($exists -and $after -eq $before) { $res.Status = 'current'; $res.Detail = 'already as configured'; return $res }
    $what = if ($exists) { ($changes | Select-Object -Unique) -join ', ' } else { 'new settings.json' }
    if ($DryRun) { $res.Status = 'dryrun'; $res.Detail = "would update $($Path): $what"; return $res }
    try {
        $dir = Split-Path -Parent $Path
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        if ($exists) {
            $bak = "$Path.bak-my-win-kit-$(Get-Date -Format 'yyyy-MM-dd')"
            if (Test-Path -LiteralPath $bak) { $bak = "$Path.bak-my-win-kit-$(Get-Date -Format 'yyyy-MM-dd-HHmmss')" }
            Copy-Item -LiteralPath $Path -Destination $bak -Force -ErrorAction Stop
            $res.Backup = $bak
        }
        [IO.File]::WriteAllText($Path, $after + "`n", (New-Object System.Text.UTF8Encoding($false)))
        $res.Status = 'done'; $res.Detail = $(if ($exists) { "updated: $what" } else { 'created settings.json' })
    } catch { $res.Status = 'failed'; $res.Detail = "could not write $($Path): $($_.Exception.Message)" }
    return $res
}

# ---------------------------------------------------------------- Windows Terminal as the default terminal app

function Get-KitRegistryAccess {
    <# Reader/writer for one registry key (PowerShell path); tests pass their own pair instead. #>
    param([Parameter(Mandatory)][string]$Key)
    $regKey = $Key   # captured by the closures below
    return @{
        Read = { param($Name) try { return [string](Get-ItemProperty -LiteralPath $regKey -Name $Name -ErrorAction Stop).$Name } catch { return '' } }.GetNewClosure()
        Write = { param($Name, $Value) if (-not (Test-Path -LiteralPath $regKey)) { New-Item -Path $regKey -Force | Out-Null }; New-ItemProperty -LiteralPath $regKey -Name $Name -Value $Value -PropertyType String -Force | Out-Null }.GetNewClosure()
    }
}

function Set-KitDefaultTerminal {
    <#
    Make Windows Terminal the default terminal app for this user
    (HKCU\Console\%%Startup DelegationConsole + DelegationTerminal). Call it
    only when Terminal is installed. -Registry = @{ Read; Write } scriptblocks
    (tests). @{ Status = done|current|dryrun|failed; Detail }.
    #>
    param([switch]$DryRun, [hashtable]$Registry)
    if (-not $Registry) { $Registry = Get-KitRegistryAccess -Key $script:ConsoleStartupKey }
    $want = [ordered]@{ DelegationConsole = $script:WtDelegationConsole; DelegationTerminal = $script:WtDelegationTerminal }
    $todo = @(foreach ($k in @($want.Keys)) { if ((& $Registry.Read $k) -ne $want[$k]) { $k } })
    if (-not $todo.Count) { return @{ Status = 'current'; Detail = 'Windows Terminal is already the default terminal app' } }
    if ($DryRun) { return @{ Status = 'dryrun'; Detail = "would set $($todo -join ' + ') under HKCU\Console\%%Startup (Windows Terminal)" } }
    try {
        foreach ($k in $todo) { & $Registry.Write $k $want[$k] }
        return @{ Status = 'done'; Detail = 'Windows Terminal is now the default terminal app' }
    } catch { return @{ Status = 'failed'; Detail = "could not set the default terminal: $($_.Exception.Message)" } }
}

# ---------------------------------------------------------------- CaskaydiaCove Nerd Font (Cascadia Code Nerd Font)

function Test-KitNerdFont {
    <#
    The CaskaydiaCove Nerd Font Mono face is installed (machine or this user):
    its file in a fonts folder, or a Fonts registry entry naming it. Returns
    where ('' = not installed). -FontDirs / -RegistryNames inject both (tests).
    #>
    param([string[]]$FontDirs, [string[]]$RegistryNames)
    if (-not $PSBoundParameters.ContainsKey('FontDirs')) { $FontDirs = @((Join-Path $env:windir 'Fonts'), (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\Fonts')) }
    foreach ($d in @($FontDirs)) { if ($d -and (Test-Path -LiteralPath (Join-Path $d $script:NerdFontProbe) -PathType Leaf)) { return (Join-Path $d $script:NerdFontProbe) } }
    if (-not $PSBoundParameters.ContainsKey('RegistryNames')) {
        $RegistryNames = @()
        foreach ($hive in 'HKLM:', 'HKCU:') { try { $RegistryNames += @((Get-Item -LiteralPath "$hive\$($script:FontsRegPath)" -ErrorAction Stop).GetValueNames()) } catch {} }
    }
    foreach ($n in @($RegistryNames)) { if ("$n" -match '^CaskaydiaCove Nerd Font Mono\b') { return "registry: $n" } }
    return ''
}

function Get-KitNerdFontRelease {
    <#
    From the GitHub API answer for ryanoasis/nerd-fonts releases/latest (JSON
    text): @{ Tag; Url; Size; Sha256 (the asset's published digest, '' if
    none); ChecksumUrl (the release's SHA-256.txt, '' if none) }. Throws when
    the release has no CascadiaCode.zip.
    #>
    param([Parameter(Mandatory)][string]$Json)
    $rel = $Json | ConvertFrom-Json
    $asset = @($rel.assets | Where-Object { $_.name -eq $script:NerdFontAsset } | Select-Object -First 1)
    if (-not $asset.Count) { throw "no $($script:NerdFontAsset) in release $($rel.tag_name)" }
    $a = $asset[0]
    $sha = ''
    if ($a.PSObject.Properties['digest'] -and "$($a.digest)" -match '^sha256:([0-9a-fA-F]{64})$') { $sha = $Matches[1].ToLowerInvariant() }
    $sum = @($rel.assets | Where-Object { $_.name -eq 'SHA-256.txt' } | Select-Object -First 1)
    return @{ Tag = [string]$rel.tag_name; Url = [string]$a.browser_download_url; Size = [long]$a.size; Sha256 = $sha; ChecksumUrl = $(if ($sum.Count) { [string]$sum[0].browser_download_url } else { '' }) }
}

function Get-KitSha256FromList {
    <# The hash for -Name in a sha256sum-style list ("<hash>  <file>" per line), or ''. #>
    param([AllowEmptyString()][string]$Text, [Parameter(Mandatory)][string]$Name)
    foreach ($l in (Split-KitOutputLines $Text)) { if ($l -match '^\s*([0-9a-fA-F]{64})\s+\*?(.+?)\s*$' -and $Matches[2] -eq $Name) { return $Matches[1].ToLowerInvariant() } }
    return ''
}

function Get-KitFileSha256 {
    <# SHA-256 of a file through .NET (Get-FileHash can fail to load in 5.1 under an inherited PowerShell 7 module path). #>
    param([Parameter(Mandatory)][string]$Path)
    $sha = [Security.Cryptography.SHA256]::Create(); $fs = [IO.File]::OpenRead($Path)
    try { return (-join ($sha.ComputeHash($fs) | ForEach-Object { $_.ToString('x2') })) } finally { $fs.Dispose(); $sha.Dispose() }
}

function ConvertTo-KitFontRegName {
    <# 'CaskaydiaCoveNerdFontMono-BoldItalic.ttf' -> 'CaskaydiaCove Nerd Font Mono Bold Italic (TrueType)'. #>
    param([Parameter(Mandatory)][string]$FileName)
    $base = [IO.Path]::GetFileNameWithoutExtension($FileName)
    $fam, $style = $base -split '-', 2
    $fam = ($fam -replace 'NerdFont', ' Nerd Font ').Trim() -replace '\s+', ' '
    $style = ([regex]::Replace([string]$style, '(?<=[a-z])(?=[A-Z])', ' ')).Trim()
    if ($style -eq 'Regular') { $style = '' }
    return ("$fam $style".Trim() + ' (TrueType)')
}

function Install-KitNerdFont {
    <#
    .SYNOPSIS
        Install CaskaydiaCove Nerd Font (Cascadia Code patched by Nerd Fonts)
        unless it is already there. @{ Status = done|current|dryrun|failed; Detail }.
    .DESCRIPTION
        Source: CascadiaCode.zip from the latest ryanoasis/nerd-fonts GitHub
        release (resolved through the GitHub API, never a fixed version). The
        download must match the SHA-256 GitHub publishes for the asset
        (`digest`), else the release's SHA-256.txt; without either it is not
        installed. Installs the CaskaydiaCoveNerdFont and ...Mono TTFs: for all
        users when elevated (C:\Windows\Fonts + HKLM Fonts), else for this user
        (%LOCALAPPDATA%\Microsoft\Windows\Fonts + HKCU Fonts).
        Tests: -ReleaseJson / -ZipPath skip the network, -FontDir and
        -Registry (@{ Read; Write }) redirect the install.
    #>
    param([switch]$DryRun, [string]$ReleaseJson, [string]$ZipPath, [string]$FontDir, [hashtable]$Registry, $IsAdmin = $null, [scriptblock]$OnStatus)
    $notify = $OnStatus
    function Send-Note([string]$t) { if ($notify) { try { & $notify $t } catch {} } }
    if ($null -eq $IsAdmin) { $IsAdmin = Test-KitAdmin }
    $scope = if ($IsAdmin) { 'all users' } else { 'this user' }
    $found = if ($FontDir) { Test-KitNerdFont -FontDirs @($FontDir) -RegistryNames @() } else { Test-KitNerdFont }
    if ($found) { return @{ Status = 'current'; Detail = "already installed ($found)" } }
    if ($DryRun) { return @{ Status = 'dryrun'; Detail = "would download $($script:NerdFontAsset) from the latest ryanoasis/nerd-fonts release, check its SHA-256 and install it for $scope" } }
    $work = Join-Path $env:TEMP ('my-win-kit-font-' + [guid]::NewGuid().ToString('N'))
    try {
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        if (-not $ZipPath) {
            Send-Note 'looking up the latest Nerd Fonts release'
            if (-not $ReleaseJson) { $ReleaseJson = [string](Invoke-WebRequest -Uri $script:NerdFontApi -UseBasicParsing -TimeoutSec 20 -UserAgent $script:UA -Headers @{ Accept = 'application/vnd.github+json' }).Content }
            $rel = Get-KitNerdFontRelease -Json $ReleaseJson
            $want = $rel.Sha256
            if (-not $want -and $rel.ChecksumUrl) { $want = Get-KitSha256FromList -Text ([string](Invoke-WebRequest -Uri $rel.ChecksumUrl -UseBasicParsing -TimeoutSec 20 -UserAgent $script:UA).Content) -Name $script:NerdFontAsset }
            if (-not $want) { return @{ Status = 'failed'; Detail = "no SHA-256 published for $($script:NerdFontAsset) in $($rel.Tag) - not installed" } }
            $ZipPath = Join-Path $work $script:NerdFontAsset
            Send-Note "downloading $($script:NerdFontAsset) $($rel.Tag) ($([math]::Round($rel.Size / 1MB)) MB)"
            Write-KitLog "font: $($rel.Url) (sha256 $want)"
            $pp = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
            try { Invoke-WebRequest -Uri $rel.Url -OutFile $ZipPath -UseBasicParsing -TimeoutSec 600 -UserAgent $script:UA } finally { $ProgressPreference = $pp }
            $got = Get-KitFileSha256 -Path $ZipPath
            if ($got -ne $want) { return @{ Status = 'failed'; Detail = "download does not match the published SHA-256 (got $got) - not installed" } }
        }
        Send-Note "installing CaskaydiaCove Nerd Font for $scope"
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $files = @()
        $zip = [IO.Compression.ZipFile]::OpenRead($ZipPath)
        try {
            foreach ($e in $zip.Entries) {
                if ($e.Name -notmatch '^CaskaydiaCoveNerdFont(Mono)?-[A-Za-z]+\.ttf$') { continue }
                $dest = Join-Path $work $e.Name   # leaf name only: no paths from the archive
                [IO.Compression.ZipFileExtensions]::ExtractToFile($e, $dest, $true)
                $files += $dest
            }
        } finally { $zip.Dispose() }
        if (-not $files.Count) { return @{ Status = 'failed'; Detail = "no CaskaydiaCove Nerd Font files in $($script:NerdFontAsset)" } }
        $machine = [bool]$IsAdmin
        $target = $FontDir
        if (-not $target) { $target = if ($machine) { Join-Path $env:windir 'Fonts' } else { Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\Fonts' } }
        if (-not $Registry -and $FontDir) { $Registry = @{ Read = { '' }; Write = { } } }   # a test folder never registers in the real registry
        if (-not $Registry) { $Registry = Get-KitRegistryAccess -Key $(if ($machine) { "HKLM:\$($script:FontsRegPath)" } else { "HKCU:\$($script:FontsRegPath)" }) }
        if (-not (Test-Path -LiteralPath $target)) { New-Item -ItemType Directory -Path $target -Force | Out-Null }
        $n = 0
        foreach ($f in $files) {
            $leaf = Split-Path -Leaf $f
            $dest = Join-Path $target $leaf
            if (-not (Test-Path -LiteralPath $dest)) { Copy-Item -LiteralPath $f -Destination $dest -ErrorAction Stop }
            # machine fonts are registered by file name, per-user fonts by full path
            & $Registry.Write (ConvertTo-KitFontRegName $leaf) $(if ($machine -and -not $FontDir) { $leaf } else { $dest })
            $n++
        }
        if (-not $FontDir) {
            # usable without signing out: load into this session and tell running apps
            try {
                if (-not ('MyWinKit.Fonts' -as [type])) {
                    Add-Type -Namespace MyWinKit -Name Fonts -MemberDefinition @'
[DllImport("gdi32.dll", CharSet = CharSet.Unicode)] public static extern int AddFontResource(string file);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr SendMessageTimeout(IntPtr h, uint msg, UIntPtr w, IntPtr l, uint flags, uint timeout, out UIntPtr result);
'@
                }
                foreach ($f in $files) { [void][MyWinKit.Fonts]::AddFontResource((Join-Path $target (Split-Path -Leaf $f))) }
                $r = [UIntPtr]::Zero
                [void][MyWinKit.Fonts]::SendMessageTimeout([IntPtr]0xffff, 0x001D, [UIntPtr]::Zero, [IntPtr]::Zero, 2, 1000, [ref]$r)
            } catch {}
        }
        $ok = if ($FontDir) { Test-KitNerdFont -FontDirs @($FontDir) -RegistryNames @() } else { Test-KitNerdFont }
        if (-not $ok) { return @{ Status = 'failed'; Detail = "copied $n font files, but $($script:NerdFontProbe) is still not found" } }
        return @{ Status = 'done'; Detail = "installed $n font files for $scope" }
    } catch {
        return @{ Status = 'failed'; Detail = "font install failed: $($_.Exception.Message)" }
    } finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

# ---------------------------------------------------------------- Claude Code CLI

function Test-KitClaudeCode {
    <# claude.exe (Claude Code's native installer: %USERPROFILE%\.local\bin) or claude on PATH. Path or ''. #>
    $p = [Environment]::ExpandEnvironmentVariables($script:ClaudeExe)
    if (Test-Path -LiteralPath $p -PathType Leaf) { return $p }
    $c = Get-Command claude.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { return $c.Path }
    return ''
}

function Install-KitClaudeCode {
    <#
    Claude Code CLI with Anthropic's official installer (irm
    https://claude.ai/install.ps1 | iex in a child PowerShell) unless claude is
    already there. It installs into this user's profile (%USERPROFILE%\.local\bin)
    and needs no administrator rights, so an elevated kit runs it at the
    signed-in user's normal rights (Invoke-KitDeElevated); if that cannot start,
    it runs in the kit's own (elevated, same user) context.
    @{ Status = done|current|dryrun|failed; Detail }.
    #>
    param([switch]$DryRun, [scriptblock]$OnStatus)
    $have = Test-KitClaudeCode
    if ($have) { return @{ Status = 'current'; Detail = "already installed ($have)" } }
    $de = Test-KitAdmin
    if ($DryRun) { return @{ Status = 'dryrun'; Detail = "would run irm $($script:ClaudeInstallUrl) | iex in a child PowerShell$(if ($de) { ' at normal user rights' })" } }
    if ($OnStatus) { try { & $OnStatus 'installing Claude Code (official installer, about a minute)' } catch {} }
    $argList = Get-KitRemoteScriptArgs -Url $script:ClaudeInstallUrl
    Write-KitLog "essentials: Claude Code: irm $($script:ClaudeInstallUrl) | iex$(if ($de) { '  (de-elevated)' })"
    $r = Invoke-KitChild -FilePath 'powershell.exe' -ArgumentList $argList -DeElevate:$de -TimeoutSec $script:CliTimeoutSec
    $out = @(@($r.Out) + @($r.Err))
    foreach ($l in ($out | Where-Object { "$_".Trim() } | Select-Object -Last 15)) { Write-KitLog "  | $l" }
    Write-KitLog "  exit $($r.Ec)"
    Update-KitPath
    $have = Test-KitClaudeCode
    if ($have) {
        $v = ''
        try { $vr = Invoke-KitProcess -FilePath $have -ArgumentList @('--version') -TimeoutSec 20; if ($vr.Started) { $v = Get-KitVersionText ((@($vr.Out) + @($vr.Err)) -join ' ') } } catch {}
        return @{ Status = 'done'; Detail = $(if ($v) { "installed $v" } else { 'installed' }) }
    }
    $why = Get-KitFailLine -Out $out
    if (-not $why) { $why = "installer exit $($r.Ec)" }
    return @{ Status = 'failed'; Detail = $why }
}

# ---------------------------------------------------------------- one essentials step (the loader calls these in order)

function Invoke-KitEssential {
    <#
    .SYNOPSIS
        Run one essentials step: claude | font | terminal-settings | default-terminal.
        Returns @{ Name; Label; Status = done|current|dryrun|failed|skipped; Detail }.
        Never throws.
    .PARAMETER TerminalPresent
        Windows Terminal is installed (terminal-settings and default-terminal skip otherwise).
    .PARAMETER PwshPresent
        PowerShell 7 is installed (else the Claude Code profile is added but not made the default).
    #>
    param([Parameter(Mandatory)][ValidateSet('claude', 'font', 'terminal-settings', 'default-terminal')][string]$Name,
        [string]$KitRoot, [switch]$DryRun, [bool]$TerminalPresent = $true, [bool]$PwshPresent = $true, [scriptblock]$OnStatus)
    $label = $script:EssentialLabels[$Name]
    $out = @{ Name = $Name; Label = $label; Status = 'failed'; Detail = '' }
    $sim = Get-KitEssentialSim -Name $Name
    try {
        if ($Name -in 'terminal-settings', 'default-terminal' -and -not $TerminalPresent) { $out.Status = 'skipped'; $out.Detail = 'Windows Terminal is not installed'; return $out }
        if ($sim) {
            switch ($sim) {
                'present' { $out.Status = 'current'; $out.Detail = 'already there (simulated)' }
                'fail'    { $out.Status = 'failed'; $out.Detail = 'simulated failure' }
                default   { if ($DryRun) { $out.Status = 'dryrun'; $out.Detail = 'would set it up (simulated)' } else { $out.Status = 'done'; $out.Detail = 'simulated' } }
            }
            return $out
        }
        $r = $null
        switch ($Name) {
            'claude' { $r = Install-KitClaudeCode -DryRun:$DryRun -OnStatus $OnStatus }
            'font' { $r = Install-KitNerdFont -DryRun:$DryRun -OnStatus $OnStatus }
            'default-terminal' { $r = Set-KitDefaultTerminal -DryRun:$DryRun }
            'terminal-settings' {
                $cfg = $null; if ($KitRoot) { $cfg = Get-KitTerminalConfig -KitRoot $KitRoot }
                if (-not $cfg) { $r = @{ Status = 'skipped'; Detail = 'no config/terminal.json' }; break }
                $sd = $cfg['startingDirectory']; $prefer = 'dev-folder'
                if ($sd -is [System.Collections.IDictionary] -and $sd['prefer']) { $prefer = [string]$sd['prefer'] }
                $start = Resolve-KitTerminalStartDir -Prefer $prefer -DryRun:$DryRun
                $cfg = Resolve-KitTerminalMachine -Desired $cfg -Ids (Get-KitMachineIds)
                if ($cfg.Contains('machineLabel')) { Write-KitRunLog "essentials: Terminal per-machine layout '$($cfg['machineLabel'])'" }
                $m = Merge-KitTerminalSettings -Path (Get-KitTerminalSettingsPath) -Desired $cfg -StartingDirectory $start.Path -NoFont:(-not (Test-KitNerdFont)) -NoDefaultProfile:(-not $PwshPresent) -DryRun:$DryRun
                $r = @{ Status = $m.Status; Detail = $m.Detail }
                if ($m.Backup) { $r.Detail += " (backup: $($m.Backup))" }
                Write-KitRunLog "essentials: Terminal starting folder $($start.Path) ($($start.Source)$(if ($start.Created) { ', created' }))"
            }
        }
        $out.Status = [string]$r.Status; $out.Detail = [string]$r.Detail
    } catch { $out.Status = 'failed'; $out.Detail = "$($_.Exception.Message)" }
    return $out
}

# ---------------------------------------------------------------- update everything (kit apps + the rest of the PC)

function ConvertFrom-KitWingetUpgradeText {
    <#
    Rows of `winget upgrade` output: @{ Name; Id; Version; Available; Source }.
    Reads the first table only: the "require explicit targeting" table after
    it and the "N upgrades available" footer are left out.
    #>
    param([string[]]$Lines = @())
    $Lines = @($Lines)
    $sep = -1
    for ($j = 0; $j -lt $Lines.Count; $j++) { if ("$($Lines[$j])" -match '^-{4,}') { $sep = $j; break } }
    if ($sep -lt 1) { return @() }
    $hdr = "$($Lines[$sep - 1])"
    $iId = $hdr.IndexOf('Id'); $iVer = $hdr.IndexOf('Version'); $iAv = $hdr.IndexOf('Available'); $iSrc = $hdr.IndexOf('Source')
    if ($iId -lt 1 -or $iVer -le $iId -or $iAv -le $iVer) { return @() }
    $rows = @()
    for ($j = $sep + 1; $j -lt $Lines.Count; $j++) {
        $ln = "$($Lines[$j])"
        if (-not $ln.Trim()) { break }                                    # end of the first table
        if ($ln -match '^\s*\d+\s+(upgrades?|packages?)\b') { break }      # footer
        if ($ln.Length -le $iAv) { continue }
        $end = if ($iSrc -gt $iAv -and $ln.Length -gt $iSrc) { $iSrc } else { $ln.Length }
        $rows += [pscustomobject]@{
            Name = $ln.Substring(0, $iId).Trim(); Id = $ln.Substring($iId, $iVer - $iId).Trim()
            Version = $ln.Substring($iVer, $iAv - $iVer).Trim(); Available = $ln.Substring($iAv, $end - $iAv).Trim()
            Source = $(if ($iSrc -gt $iAv -and $ln.Length -gt $iSrc) { $ln.Substring($iSrc).Trim() } else { '' })
        }
    }
    return $rows
}

function Get-KitWingetPins {
    <# Ids pinned with `winget pin` (Update everything never touches them). #>
    if (-not (Test-KitWinget)) { return @() }
    return @(Get-KitWingetRows @(Get-KitWingetRaw @('pin', 'list', '--accept-source-agreements', '--disable-interactivity')) | ForEach-Object Id)
}

function Get-KitCatalogUpdateSet {
    <#
    Installed catalogue apps to update: a newer version is known
    (Get-KitUpdates), or the tool updates itself (script with a native
    updater such as `claude update`, npm tools: winget does not list those).
    Interactive, POST, and Unsigned items blocked by Smart App Control are
    left out (they need a person).
    #>
    param([Parameter(Mandatory)][hashtable]$Installed, [hashtable]$Updates = @{}, [object[]]$Packages = $script:Catalog)
    $sac = Test-KitSmartAppControl
    return @($Packages | Where-Object {
        $Installed.ContainsKey($_.Id) -and -not $_.Interactive -and $_.Group -ne 'POST' -and
        -not ($sac -and (Get-KitProp $_ 'Unsigned')) -and
        ($Updates.ContainsKey($_.Id) -or ($_.Method -eq 'script' -and $_.Update) -or $_.Method -eq 'npm')
    })
}

function New-KitPcUpgrade {
    <# A `winget upgrade` row outside the catalogue as a runnable item (Method winget-upgrade, negative Id, group PC). #>
    param([Parameter(Mandatory)]$Row, [int]$Id, [int]$GroupOrder = 999)
    $p = ConvertTo-KitPackage @{ Id = $Id; Name = $Row.Name; Group = 'PC'; On = $true; Method = 'winget-upgrade'; Ref = $Row.Id; Desc = 'other app on this PC (winget upgrade)' } @{ PC = $GroupOrder } 'pc'
    $p | Add-Member -NotePropertyName Current -NotePropertyValue ([string]$Row.Version)
    $p | Add-Member -NotePropertyName Latest -NotePropertyValue ([string]$Row.Available)
    $p | Add-Member -NotePropertyName Source -NotePropertyValue ([string]$Row.Source)
    return $p
}

function Get-KitUpdateAllPlan {
    <#
    .SYNOPSIS
        "Update everything": @{ Kit; Other; Run; Excluded }.
    .DESCRIPTION
        Kit   = Get-KitCatalogUpdateSet (catalogue apps, AI tools included, each
                through its own method), minus SelfUpdates apps.
        SelfUpdating = the SelfUpdates apps with an update: not in Run.
        Other = every other row of `winget upgrade` (apps on the PC that are not
                in the catalogue), as winget-upgrade items. Left out: rows whose Id
                is a catalogue winget/Store/fallback ID, pinned packages (`winget
                pin`), unknown or ranged versions, truncated Ids.
        Managers    = package-manager rows that start ticked (Get-KitManagerUpdates:
                      Store, npm, pip itself, pipx, uv, modules, dotnet, Scoop,
                      Chocolatey, rustup); in Run.
        ManagersOff = single pip packages: listed, unticked, not in Run.
        -UpgradeLines / -Pinned inject winget output (tests); by default the
        lines of the last Get-KitUpdates are reused, else `winget upgrade` runs.
        -ManagerItems injects the package-manager rows (tests; @() = none);
        by default Get-KitManagerUpdates lists them.
    #>
    param([Parameter(Mandatory)][hashtable]$Installed, [hashtable]$Updates = @{}, [string[]]$UpgradeLines = $null, [string[]]$Pinned = $null, [object[]]$Packages = $script:Catalog, [object[]]$ManagerItems = $null)
    $kit = @(Get-KitCatalogUpdateSet -Installed $Installed -Updates $Updates -Packages $Packages)
    if ($null -eq $UpgradeLines) {
        if ($null -ne $script:LastUpgradeRaw) { $UpgradeLines = @($script:LastUpgradeRaw) }
        elseif (Test-KitWinget) { $UpgradeLines = @(Get-KitWingetRaw @('upgrade', '--accept-source-agreements', '--disable-interactivity')) }
        else { $UpgradeLines = @() }
    }
    if ($null -eq $Pinned) { $Pinned = @(Get-KitWingetPins) }
    $kitRefs = @{}
    foreach ($p in $Packages) {
        if ($p.Method -in 'winget', 'msstore' -and $p.Ref) { $kitRefs[$p.Ref.ToLowerInvariant()] = $true }
        if ($p.Fallback) { $kitRefs[([string]$p.Fallback).ToLowerInvariant()] = $true }
    }
    $pinSet = @{}; foreach ($x in @($Pinned)) { if ($x) { $pinSet[$x.ToLowerInvariant()] = $true } }
    $others = @(); $excluded = @(); $n = 0
    $gOrder = @($script:Groups).Count + 1
    foreach ($row in @(ConvertFrom-KitWingetUpgradeText -Lines $UpgradeLines | Sort-Object Name)) {
        $key = $row.Id.ToLowerInvariant()
        $why = ''
        if ($kitRefs.ContainsKey($key)) { $why = 'in the catalogue' }
        elseif ($pinSet.ContainsKey($key)) { $why = 'pinned' }
        elseif (-not $row.Version -or $row.Version -match '^(?i)(unknown|<|>)') { $why = 'unknown version' }
        elseif ($row.Id -match '\.\.\.$' -or $row.Id.Contains([string][char]0x2026)) { $why = 'Id cut off by winget' }
        if ($why) { $excluded += [pscustomobject]@{ Id = $row.Id; Name = $row.Name; Why = $why }; continue }
        $n++
        $others += New-KitPcUpgrade -Row $row -Id (-$n) -GroupOrder $gOrder
    }
    if (Test-KitSmartAppControl) {
        foreach ($p in $Packages) {
            if ($Installed.ContainsKey($p.Id) -and -not $p.Interactive -and $p.Group -ne 'POST' -and (Get-KitProp $p 'Unsigned') -and
                ($Updates.ContainsKey($p.Id) -or ($p.Method -eq 'script' -and $p.Update) -or $p.Method -eq 'npm')) {
                $excluded += [pscustomobject]@{ Id = [string]$p.Ref; Name = $p.Name; Why = 'blocked by Smart App Control' }
            }
        }
    }
    # SelfUpdates apps (Chrome, Office, Teams ...) keep themselves current and run ahead of winget:
    # listed as "updates itself", left out of Run (a person can still tick them on the review screen)
    $self = @($kit | Where-Object SelfUpdates)
    $kit = @($kit | Where-Object { -not $_.SelfUpdates })
    # package managers; a Store row winget already lists above (or a catalogue / pinned one) is dropped
    if ($null -eq $ManagerItems) { $ManagerItems = @(Get-KitManagerUpdates -SkipNpm @($Packages | Where-Object { $_.Method -eq 'npm' } | ForEach-Object { $_.Ref })) }
    $otherRefs = @{}; foreach ($o in $others) { $otherRefs[$o.Ref.ToLowerInvariant()] = $true }
    $mgr = @()
    foreach ($m in @($ManagerItems)) {
        if ($m.Method -eq 'winget-upgrade') { $k = $m.Ref.ToLowerInvariant(); if ($kitRefs.ContainsKey($k) -or $pinSet.ContainsKey($k) -or $otherRefs.ContainsKey($k)) { continue } }
        $mgr += $m
    }
    $mOn = @($mgr | Where-Object { $_.Default }); $mOff = @($mgr | Where-Object { -not $_.Default })
    return [pscustomobject]@{ Kit = @($kit); SelfUpdating = @($self); Other = @($others); Managers = @($mOn); ManagersOff = @($mOff); Run = @(@(Get-KitRunOrder $kit) + @($others) + @($mOn)); Excluded = @($excluded) }
}

# ---------------------------------------------------------------- package managers (Update everything)
# Microsoft Store, npm, pip, pipx, uv, PowerShell modules, dotnet tools, Scoop, Chocolatey and rustup:
# each only when its manager is on this PC. The listings start together (Start-KitProcess), each with a
# time limit; the updates run through Invoke-KitPackage (Invoke-KitMgrPackage), the per-user ones
# (npm, pip in the user profile, pipx, uv, Scoop, dotnet tools, rustup, this user's modules) at the
# signed-in user's normal rights when the kit is elevated (NoAdmin), the Store scan, Chocolatey and
# all-users modules as administrator. Single pip packages start unticked and never run in /auto:
# upgrading every global pip package can break packages that pin older versions.
# Testing: MYWINKIT_SIMULATE_MANAGERS = none (no items) | sample (sample output, nothing runs).

$script:MgrIdBase = 1000
$script:StoreCimNs = 'root\cimv2\mdm\dmmap'
$script:StoreCimClass = 'MDM_EnterpriseModernAppManagement_AppManagement01'
$script:MgrMethods = @('store-scan', 'npm-global', 'pip', 'pipx-all', 'uv-all', 'psmodule', 'dotnet-tool', 'scoop-all', 'choco', 'rustup')

function ConvertFrom-KitNpmOutdated {
    <# `npm outdated -g --json` -> @{ Name; Current; Latest } (packages whose latest differs). #>
    param([string]$Json)
    if (-not "$Json".Trim()) { return @() }
    try { $j = $Json | ConvertFrom-Json } catch { return @() }
    if ($null -eq $j) { return @() }
    $rows = @()
    foreach ($pp in @($j.PSObject.Properties)) {
        $cur = [string](Get-KitProp $pp.Value 'current'); $lat = [string](Get-KitProp $pp.Value 'latest')
        if ($lat -and $cur -ne $lat) { $rows += [pscustomobject]@{ Name = [string]$pp.Name; Current = $cur; Latest = $lat } }
    }
    return @($rows | Sort-Object Name)
}

function ConvertFrom-KitPipOutdated {
    <# `pip list --outdated --format=json` -> @{ Name; Current; Latest }. #>
    param([string]$Json)
    if (-not "$Json".Trim()) { return @() }
    try { $j = @($Json | ConvertFrom-Json) } catch { return @() }
    $rows = @()
    # 5.1 hands a JSON array over as one object: @() + the inner foreach flatten both shapes
    foreach ($x in $j) {
        foreach ($e in @($x)) {
            $n = [string](Get-KitProp $e 'name')
            if ($n) { $rows += [pscustomobject]@{ Name = $n; Current = [string](Get-KitProp $e 'version'); Latest = [string](Get-KitProp $e 'latest_version') } }
        }
    }
    return @($rows | Sort-Object Name)
}

function ConvertFrom-KitPyLauncherList {
    <# `py -0p` lines (" -V:3.13 *   C:\...\python.exe") -> @{ Path; Tag }. #>
    param([string[]]$Lines = @())
    $out = @()
    foreach ($l in @($Lines)) {
        $m = [regex]::Match("$l", '^\s*-V:(\S+)\s+(?:\*\s+)?([A-Za-z]:\\.+?\.exe)\s*$')
        if ($m.Success) { $out += [pscustomobject]@{ Path = $m.Groups[2].Value; Tag = $m.Groups[1].Value } }
    }
    return $out
}

function ConvertFrom-KitChocoOutdated {
    <# `choco outdated -r` lines ("name|current|available|pinned") -> @{ Name; Current; Latest }; pinned ones left out. #>
    param([string[]]$Lines = @())
    $rows = @()
    foreach ($l in @($Lines)) {
        $f = "$l".Trim() -split '\|'
        if ($f.Count -ge 4 -and $f[0] -and $f[3] -ne 'true' -and $f[1] -ne $f[2]) { $rows += [pscustomobject]@{ Name = $f[0]; Current = $f[1]; Latest = $f[2] } }
    }
    return $rows
}

function ConvertFrom-KitRustupCheck {
    <# `rustup check` lines -> @{ Name; Current; Latest } for the toolchains with "Update available". #>
    param([string[]]$Lines = @())
    $rows = @()
    foreach ($l in @($Lines)) {
        $m = [regex]::Match("$l", '^\s*(\S+)\s+-\s+Update available\s*:\s*(\S+).*?->\s*(\S+)')
        if ($m.Success) { $rows += [pscustomobject]@{ Name = $m.Groups[1].Value; Current = $m.Groups[2].Value; Latest = $m.Groups[3].Value } }
    }
    return $rows
}

function ConvertFrom-KitDotnetToolList {
    <# `dotnet tool list -g` table -> package ids. #>
    param([string[]]$Lines = @())
    $ids = @(); $body = $false
    foreach ($l in @($Lines)) {
        if ("$l" -match '^-{4,}') { $body = $true; continue }
        if ($body -and "$l".Trim()) { $ids += ("$l".Trim() -split '\s+')[0] }
    }
    return $ids
}

function ConvertFrom-KitToolNames {
    <# `uv tool list` / `pipx list --short` -> tool names (lines "name vX" / "name X"; "- exe" lines and messages skipped). #>
    param([string[]]$Lines = @())
    return @(@($Lines) | Where-Object { "$_" -match '^[A-Za-z0-9][A-Za-z0-9._-]*\s+v?\d' } | ForEach-Object { ("$_".Trim() -split '\s+')[0] })
}

function Test-KitPythonUsable {
    <# A python.exe whose packages pip may upgrade: a real file, not the WindowsApps alias/stub, not uv-managed, not EXTERNALLY-MANAGED. #>
    param([string]$Path)
    if (-not $Path -or $Path -match '\\WindowsApps\\' -or $Path -match '\\uv\\python\\') { return $false }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    if (Test-Path -LiteralPath (Join-Path (Split-Path -Parent $Path) 'Lib\EXTERNALLY-MANAGED')) { return $false }
    return $true
}

function Get-KitPythonLabel {
    <# "3.13" from a py tag or a PythonNNN folder, else the folder name. #>
    param([string]$Path, [string]$Tag = '')
    if ($Tag -match '^\d+\.\d+') { return $Matches[0] }
    $m = [regex]::Match($Path, '\\Python(\d)(\d+)[^\\]*\\')
    if ($m.Success) { return "$($m.Groups[1].Value).$($m.Groups[2].Value)" }
    return (Split-Path -Leaf (Split-Path -Parent $Path))
}

function Get-KitPythons {
    <# Pythons to check with pip: `py -0p` + python/python3 on PATH, usable and deduplicated: @{ Path; Label; User }. #>
    $found = @()
    if (Get-Command py -CommandType Application -ErrorAction SilentlyContinue) {
        $r = Invoke-KitProcess -FilePath 'py' -ArgumentList @('-0p') -TimeoutSec 15
        if ($r.Started -and $r.Ec -eq 0) { $found += @(ConvertFrom-KitPyLauncherList -Lines $r.Out) }
    }
    foreach ($n in 'python', 'python3') {
        foreach ($c in @(Get-Command $n -CommandType Application -All -ErrorAction SilentlyContinue)) { $found += [pscustomobject]@{ Path = $c.Path; Tag = '' } }
    }
    $seen = @{}; $out = @()
    foreach ($f in $found) {
        if (-not (Test-KitPythonUsable $f.Path)) { continue }
        $k = $f.Path.ToLowerInvariant(); if ($seen.ContainsKey($k)) { continue }; $seen[$k] = $true
        $user = $f.Path.StartsWith($env:USERPROFILE, [StringComparison]::OrdinalIgnoreCase)
        $out += [pscustomobject]@{ Path = $f.Path; Label = (Get-KitPythonLabel -Path $f.Path -Tag $f.Tag); User = $user }
    }
    return $out
}

function Get-KitGalleryModules {
    <#
    PowerShell modules installed from the PowerShell Gallery (a PSGetModuleInfo.xml naming PSGallery),
    per edition and scope: @{ Edition = '7'|'5.1'; Scope = 'CurrentUser'|'AllUsers'; Names }.
    Reads folders only (no child process).
    #>
    $docs = [Environment]::GetFolderPath('MyDocuments')
    $roots = @(
        @{ Edition = '7'; Scope = 'CurrentUser'; Dir = (Join-Path $docs 'PowerShell\Modules') }
        @{ Edition = '5.1'; Scope = 'CurrentUser'; Dir = (Join-Path $docs 'WindowsPowerShell\Modules') }
        @{ Edition = '7'; Scope = 'AllUsers'; Dir = (Join-Path $env:ProgramFiles 'PowerShell\Modules') }
        @{ Edition = '5.1'; Scope = 'AllUsers'; Dir = (Join-Path $env:ProgramFiles 'WindowsPowerShell\Modules') }
    )
    $out = @()
    foreach ($r in $roots) {
        if (-not (Test-Path -LiteralPath $r.Dir)) { continue }
        $names = @()
        foreach ($m in @(Get-ChildItem -LiteralPath $r.Dir -Directory -ErrorAction SilentlyContinue)) {
            foreach ($v in @(Get-ChildItem -LiteralPath $m.FullName -Directory -ErrorAction SilentlyContinue)) {
                $x = Join-Path $v.FullName 'PSGetModuleInfo.xml'
                if ((Test-Path -LiteralPath $x) -and ([IO.File]::ReadAllText($x) -match '<S N="Repository">PSGallery</S>')) { $names += $m.Name; break }
            }
        }
        if ($names.Count) { $out += [pscustomobject]@{ Edition = $r.Edition; Scope = $r.Scope; Names = @($names | Sort-Object -Unique) } }
    }
    return $out
}

function Test-KitStorePresent {
    <# The Microsoft Store app is installed for this user (its package key in the AppModel repository). #>
    $k = 'HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\Repository\Packages'
    return [bool](@(Get-ChildItem -LiteralPath $k -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -like 'Microsoft.WindowsStore_*' }).Count)
}

function New-KitMgrItem {
    <# A package-manager row as a runnable item: negative Id (below -1000), group PKG, Where = the source shown on screen. #>
    param([int]$N, [string]$Name, [string]$Method, [string]$Ref = '', [string]$Where, [string]$How, [string]$Current = '', [string]$Latest = '',
        [switch]$Off, [switch]$User, [string]$Exe = '', [string[]]$Names = @(), [string]$Source = '')
    $order = @{ PKG = @($script:Groups).Count + 2 }
    $p = ConvertTo-KitPackage @{ Id = -($script:MgrIdBase + $N); Name = $Name; Group = 'PKG'; On = (-not $Off); Method = $Method; Ref = $Ref; Desc = $How; NoAdmin = [bool]$User; Exe = $Exe } $order 'pkg'
    $p | Add-Member -NotePropertyName Current -NotePropertyValue $Current
    $p | Add-Member -NotePropertyName Latest -NotePropertyValue $Latest
    $p | Add-Member -NotePropertyName Where -NotePropertyValue $Where
    $p | Add-Member -NotePropertyName How -NotePropertyValue $How
    $p | Add-Member -NotePropertyName Names -NotePropertyValue @($Names)
    $p | Add-Member -NotePropertyName Source -NotePropertyValue $Source
    return $p
}

function Get-KitManagerSample {
    <# MYWINKIT_SIMULATE_MANAGERS=sample: the raw outputs a PC with every manager could give (tests, screen renders). #>
    return @{
        Has = @{ npm = $true; pipx = $true; uv = $true; dotnet = $true; choco = $true; rustup = $true; scoop = $true; winget = $true }
        Store = $true; ScoopApps = 2
        Res = @{
            npm = @{ Ec = 1; Started = $true; Out = @('{ "typescript": { "current": "5.6.2", "wanted": "5.9.3", "latest": "5.9.3" }, "@kilocode/cli": { "current": "1.0.0", "latest": "1.2.0" }, "npm": { "current": "10.9.0", "latest": "11.6.2" } }') }
            pipx = @{ Ec = 0; Started = $true; Out = @('black 24.8.0', 'httpie 3.2.4') }
            uv = @{ Ec = 0; Started = $true; Out = @('ruff v0.14.0', '- ruff.exe') }
            dotnet = @{ Ec = 0; Started = $true; Out = @('Package Id      Version      Commands', '-------------------------------------', 'dotnet-ef       9.0.0        dotnet-ef') }
            choco = @{ Ec = 0; Started = $true; Out = @('git|2.47.0|2.51.0|false', 'vlc|3.0.20|3.0.21|true') }
            rustup = @{ Ec = 0; Started = $true; Out = @('stable-x86_64-pc-windows-msvc - Update available : 1.80.1 (3f5fd8dd4 2024-08-06) -> 1.91.0 (f8297e351 2025-10-28)', 'rustup - Up to date : 1.28.2') }
            msstore = @{ Ec = 0; Started = $true; Out = @('Name             Id           Version Available Source', '------------------------------------------------------', 'Sample Store App 9NBLGGH4NNS1 1.2.0   1.3.0     msstore') }
            'pip:0' = @{ Ec = 0; Started = $true; Out = @('[{"name": "pip", "version": "24.2", "latest_version": "25.3", "latest_filetype": "wheel"}, {"name": "requests", "version": "2.31.0", "latest_version": "2.32.5", "latest_filetype": "wheel"}]') }
        }
        Pythons = @([pscustomobject]@{ Path = 'C:\Python313\python.exe'; Label = '3.13'; User = $false })
        Modules = @([pscustomobject]@{ Edition = '7'; Scope = 'CurrentUser'; Names = @('Terminal-Icons') })
    }
}

function Get-KitManagerUpdates {
    <#
    .SYNOPSIS
        Package-manager rows for Update everything (see the section comment above).
    .DESCRIPTION
        Each source only when its manager is on this PC; the listings start together and each has a
        time limit (npm 60 s, pip 90 s per Python, pipx/uv/dotnet 30 s, choco 120 s, rustup 60 s,
        winget msstore 120 s). -SkipNpm = npm package names the catalogue already updates.
        Returns items (Method in $script:MgrMethods, or winget-upgrade with Source msstore), Default
        on except single pip packages.
    #>
    param([string[]]$SkipNpm = @())
    $sim = $env:MYWINKIT_SIMULATE_MANAGERS
    if ($sim -eq 'none') { return @() }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    if ($sim -eq 'sample') {
        $s = Get-KitManagerSample
        $has = $s.Has; $res = $s.Res; $pythons = @($s.Pythons); $modules = @($s.Modules); $store = $s.Store; $scoopApps = $s.ScoopApps
    } else {
        $has = @{}
        foreach ($m in 'npm', 'pipx', 'uv', 'dotnet', 'choco', 'rustup', 'scoop', 'winget') { $has[$m] = [bool](Get-Command $m -CommandType Application -ErrorAction SilentlyContinue) }
        $pythons = @(Get-KitPythons)
        $jobs = @{}
        if ($has['npm']) { $jobs['npm'] = @{ H = (Start-KitProcess -FilePath 'npm' -ArgumentList @('outdated', '-g', '--json')); T = 60 } }
        if ($has['pipx']) { $jobs['pipx'] = @{ H = (Start-KitProcess -FilePath 'pipx' -ArgumentList @('list', '--short')); T = 30 } }
        if ($has['uv']) { $jobs['uv'] = @{ H = (Start-KitProcess -FilePath 'uv' -ArgumentList @('tool', 'list')); T = 30 } }
        if ($has['dotnet']) { $jobs['dotnet'] = @{ H = (Start-KitProcess -FilePath 'dotnet' -ArgumentList @('tool', 'list', '-g')); T = 30 } }
        if ($has['choco']) { $jobs['choco'] = @{ H = (Start-KitProcess -FilePath 'choco' -ArgumentList @('outdated', '-r', '--ignore-unfound')); T = 120 } }
        if ($has['rustup']) { $jobs['rustup'] = @{ H = (Start-KitProcess -FilePath 'rustup' -ArgumentList @('check')); T = 60 } }
        if ($has['winget']) { $jobs['msstore'] = @{ H = (Start-KitProcess -FilePath 'winget' -ArgumentList @('upgrade', '--source', 'msstore', '--accept-source-agreements', '--disable-interactivity')); T = 120 } }
        for ($i = 0; $i -lt $pythons.Count; $i++) {
            $jobs["pip:$i"] = @{ H = (Start-KitProcess -FilePath $pythons[$i].Path -ArgumentList @('-m', 'pip', 'list', '--outdated', '--format=json', '--disable-pip-version-check')); T = 90 }
        }
        $res = @{}
        foreach ($k in @($jobs.Keys)) { $res[$k] = Wait-KitProcess -Handle $jobs[$k].H -TimeoutSec $jobs[$k].T }
        $store = Test-KitStorePresent
        $modules = @(Get-KitGalleryModules)
        $scoopDir = if ($env:SCOOP) { $env:SCOOP } else { Join-Path $env:USERPROFILE 'scoop' }
        $scoopApps = if ($has['scoop']) { @(Get-ChildItem -LiteralPath (Join-Path $scoopDir 'apps') -Directory -ErrorAction SilentlyContinue | Where-Object Name -ne 'scoop').Count } else { 0 }
    }
    $items = @(); $n = 0; $off = @()
    function Get-Out([string]$Key) { if ($res.ContainsKey($Key) -and $res[$Key].Started -and -not $res[$Key]['TimedOut']) { return @($res[$Key].Out) }; return @() }

    if ($store) { $n++; $items += New-KitMgrItem -N $n -Name 'Microsoft Store apps (all)' -Method 'store-scan' -Where 'Store' -How 'Store update scan' }
    foreach ($row in @(ConvertFrom-KitWingetUpgradeText -Lines (Get-Out 'msstore'))) {
        $n++; $items += New-KitMgrItem -N $n -Name $row.Name -Method 'winget-upgrade' -Ref $row.Id -Where 'Store' -How 'winget upgrade (msstore)' -Current $row.Version -Latest $row.Available -Source 'msstore'
    }
    $skip = @{}; foreach ($x in @($SkipNpm)) { if ($x) { $skip[([string]$x).ToLowerInvariant()] = $true } }
    foreach ($row in @(ConvertFrom-KitNpmOutdated -Json ((Get-Out 'npm') -join "`n"))) {
        if ($skip.ContainsKey($row.Name.ToLowerInvariant())) { continue }
        $n++; $items += New-KitMgrItem -N $n -Name $row.Name -Method 'npm-global' -Ref $row.Name -Where 'npm' -How 'npm install -g' -Current $row.Current -Latest $row.Latest -User
    }
    if (@(ConvertFrom-KitToolNames -Lines (Get-Out 'pipx')).Count) { $n++; $items += New-KitMgrItem -N $n -Name "pipx apps ($(@(ConvertFrom-KitToolNames -Lines (Get-Out 'pipx')).Count))" -Method 'pipx-all' -Where 'pipx' -How 'pipx upgrade-all' -User }
    if (@(ConvertFrom-KitToolNames -Lines (Get-Out 'uv')).Count) { $n++; $items += New-KitMgrItem -N $n -Name "uv tools ($(@(ConvertFrom-KitToolNames -Lines (Get-Out 'uv')).Count))" -Method 'uv-all' -Where 'uv' -How 'uv tool upgrade --all' -User }
    for ($i = 0; $i -lt $pythons.Count; $i++) {
        $py = $pythons[$i]
        foreach ($row in @(ConvertFrom-KitPipOutdated -Json ((Get-Out "pip:$i") -join "`n"))) {
            $n++
            if ($row.Name -eq 'pip') { $items += New-KitMgrItem -N $n -Name "pip (Python $($py.Label))" -Method 'pip' -Ref 'pip' -Where "pip $($py.Label)" -How 'pip install --upgrade pip' -Current $row.Current -Latest $row.Latest -Exe $py.Path -User:$py.User }
            else { $off += New-KitMgrItem -N $n -Name "$($row.Name) (Python $($py.Label))" -Method 'pip' -Ref $row.Name -Where "pip $($py.Label)" -How 'pip install --upgrade' -Current $row.Current -Latest $row.Latest -Exe $py.Path -User:$py.User -Off }
        }
    }
    foreach ($m in $modules) {
        $exe = if ($m.Edition -eq '7') { Get-KitPwshPath } else { Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe' }
        if (-not $exe) { continue }
        $who = if ($m.Scope -eq 'CurrentUser') { 'this user' } else { 'all users' }
        $ed = if ($m.Edition -eq '7') { 'PowerShell 7' } else { 'Windows PowerShell' }
        $n++; $items += New-KitMgrItem -N $n -Name "$ed modules, $who ($(@($m.Names).Count))" -Method 'psmodule' -Ref $m.Scope -Where 'PS Gallery' -How 'Update-PSResource' -Exe $exe -Names @($m.Names) -User:($m.Scope -eq 'CurrentUser')
    }
    $tools = @(ConvertFrom-KitDotnetToolList -Lines (Get-Out 'dotnet'))
    if ($tools.Count) { $n++; $items += New-KitMgrItem -N $n -Name "dotnet global tools ($($tools.Count))" -Method 'dotnet-tool' -Where 'dotnet' -How 'dotnet tool update -g' -Names $tools -User }
    if ($scoopApps -gt 0) { $n++; $items += New-KitMgrItem -N $n -Name "Scoop apps ($scoopApps)" -Method 'scoop-all' -Where 'Scoop' -How 'scoop update *' -User }
    foreach ($row in @(ConvertFrom-KitChocoOutdated -Lines (Get-Out 'choco'))) {
        $n++; $items += New-KitMgrItem -N $n -Name $row.Name -Method 'choco' -Ref $row.Name -Where 'Chocolatey' -How 'choco upgrade' -Current $row.Current -Latest $row.Latest
    }
    $rust = @(ConvertFrom-KitRustupCheck -Lines (Get-Out 'rustup'))
    if ($rust.Count) { $n++; $items += New-KitMgrItem -N $n -Name "Rust toolchains ($($rust.Count))" -Method 'rustup' -Where 'rustup' -How 'rustup update' -Current $rust[0].Current -Latest $rust[0].Latest -User }
    Write-KitLog ("managers: {0} items + {1} pip packages (off) in {2:N1} s; present: {3}" -f $items.Count, $off.Count, $sw.Elapsed.TotalSeconds, ((@($has.Keys | Where-Object { $has[$_] } | Sort-Object) + @(if ($pythons.Count) { "python x$($pythons.Count)" })) -join ', '))
    return @(@($items) + @($off))
}

function ConvertTo-KitEncodedCommand([string]$Text) { return [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Text)) }

function Get-KitMgrCommands {
    <# The programs an update row runs: @{ File; Args; Text } each (several for dotnet tools and Scoop). #>
    param([Parameter(Mandatory)]$Package)
    $p = $Package
    switch ($p.Method) {
        'npm-global' { return @{ File = 'npm'; Args = @('install', '-g', "$($p.Ref)@latest"); Text = "npm install -g $($p.Ref)@latest" } }
        'pip' { return @{ File = [string]$p.Exe; Args = @('-m', 'pip', 'install', '--upgrade', '--disable-pip-version-check', $p.Ref); Text = "python -m pip install --upgrade $($p.Ref) ($($p.Exe))" } }
        'pipx-all' { return @{ File = 'pipx'; Args = @('upgrade-all'); Text = 'pipx upgrade-all' } }
        'uv-all' { return @{ File = 'uv'; Args = @('tool', 'upgrade', '--all'); Text = 'uv tool upgrade --all' } }
        'psmodule' {
            $names = (@($p.Names) | ForEach-Object { ConvertTo-KitPsLiteral ([string]$_) }) -join ', '
            $script = @"
`$ErrorActionPreference = 'Continue'; `$bad = 0
foreach (`$n in @($names)) {
    try {
        if (Get-Command Update-PSResource -ErrorAction SilentlyContinue) { Update-PSResource -Name `$n -Scope $($p.Ref) -TrustRepository -AcceptLicense -ErrorAction Stop }
        else { Update-Module -Name `$n -Force -Confirm:`$false -ErrorAction Stop }
        "updated `$n"
    } catch { `$bad++; "FAILED `$n - `$(`$_.Exception.Message)" }
}
exit `$bad
"@
            return @{ File = [string]$p.Exe; Args = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', (ConvertTo-KitEncodedCommand $script)); Text = "Update-PSResource $(@($p.Names) -join ', ') -Scope $($p.Ref) ($(Split-Path -Leaf ([string]$p.Exe)))" }
        }
        'dotnet-tool' { return @(@($p.Names) | ForEach-Object { @{ File = 'dotnet'; Args = @('tool', 'update', '-g', $_); Text = "dotnet tool update -g $_" } }) }
        'scoop-all' { return @(@{ File = 'scoop'; Args = @('update'); Text = 'scoop update' }, @{ File = 'scoop'; Args = @('update', '*'); Text = 'scoop update *' }) }
        'choco' { return @{ File = 'choco'; Args = @('upgrade', $p.Ref, '-y', '--no-progress'); Text = "choco upgrade $($p.Ref) -y" } }
        'rustup' { return @{ File = 'rustup'; Args = @('update'); Text = 'rustup update' } }
    }
    return @()
}

function Invoke-KitMgrPackage {
    <#
    Run one package-manager row (Invoke-KitPackage hands these over). -DeElevate = per-user manager
    and an elevated kit: runs at the signed-in user's normal rights. The Store scan, Chocolatey and
    all-users modules need administrator rights (blocked without). Same result buckets as the rest.
    #>
    param([Parameter(Mandatory)]$Package, [switch]$DryRun, [switch]$DeElevate, [scriptblock]$OnStatus)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $p = $Package; $from = [string]$p.Current; $to = [string]$p.Latest
    $notify = $OnStatus
    function Step([string]$t) { if ($notify) { try { & $notify $t } catch {} } }
    $note = ''; if ($DeElevate) { $note = ' (at normal user rights, not as admin)' }
    $needsAdmin = ($p.Method -in 'store-scan', 'choco') -or ($p.Method -eq 'psmodule' -and $p.Ref -eq 'AllUsers')
    if ($p.Method -eq 'store-scan') {
        if ($DryRun) { return New-KitResult $p 'dryrun' '' '' 'ask the Microsoft Store to update all its apps (MDM UpdateScanMethod, as administrator)' '' $sw.Elapsed.TotalSeconds }
        if (-not (Test-KitAdmin)) { return New-KitResult $p 'blocked' '' '' 'needs administrator rights: start the kit as administrator' '' $sw.Elapsed.TotalSeconds }
        Step 'asking the Microsoft Store to update its apps'
        try {
            $ci = Get-CimInstance -Namespace $script:StoreCimNs -ClassName $script:StoreCimClass -ErrorAction Stop
            $r = @($ci | Invoke-CimMethod -MethodName 'UpdateScanMethod' -ErrorAction Stop)
            $rv = if ($r.Count) { Get-KitProp $r[0] 'ReturnValue' } else { 0 }
            Write-KitLog "  store scan: ReturnValue $rv"
            if ($null -eq $rv -or [int]$rv -eq 0) { return New-KitResult $p 'done' '' '' 'the Store is installing its updates in the background' '' $sw.Elapsed.TotalSeconds }
            return New-KitResult $p 'failed' '' '' "Store update scan returned $rv" '' $sw.Elapsed.TotalSeconds
        } catch { return New-KitResult $p 'failed' '' '' "Store update scan: $($_.Exception.Message)" '' $sw.Elapsed.TotalSeconds }
    }
    $cmds = @(Get-KitMgrCommands -Package $p)
    if (-not $cmds.Count) { return New-KitResult $p 'failed' $from '' "unknown package-manager method '$($p.Method)'" '' $sw.Elapsed.TotalSeconds }
    if ($DryRun) { return New-KitResult $p 'dryrun' $from $to ((@($cmds | ForEach-Object { $_.Text }) -join '; ') + $note) '' $sw.Elapsed.TotalSeconds }
    if ($needsAdmin -and -not (Test-KitAdmin)) { return New-KitResult $p 'blocked' $from '' 'needs administrator rights: start the kit as administrator' '' $sw.Elapsed.TotalSeconds }
    $restart = $false
    foreach ($c in $cmds) {
        Step "running $($c.Text)$note"
        Write-KitLog "  run $($c.Text)$(if ($DeElevate) { '  (de-elevated)' })"
        $r = Invoke-KitChild -FilePath $c.File -ArgumentList $c.Args -DeElevate:$DeElevate
        $lines = @(@($r.Out) + @($r.Err))
        foreach ($l in ($lines | Select-Object -Last 10)) { Write-KitLog "  | $l" }
        if ($r.Ec -in 3010, 1641) { $restart = $true; continue }
        if ($r.Ec -ne 0) {
            $last = @($lines | Where-Object { "$_".Trim() } | Select-Object -Last 1)
            $why = if ($last.Count) { "$($last[0])".Trim() } else { 'see log' }
            if ($why.Length -gt 90) { $why = $why.Substring(0, 87) + '...' }
            return New-KitResult $p 'failed' $from '' "$why (exit $($r.Ec))" '' $sw.Elapsed.TotalSeconds
        }
    }
    if ($restart) { return New-KitResult $p 'restart' $from $to 'Windows restart needed' '' $sw.Elapsed.TotalSeconds }
    return New-KitResult $p 'updated' $from $to '' '' $sw.Elapsed.TotalSeconds
}

# ---------------------------------------------------------------- unattended run (/auto)

function Get-KitAutoPlan {
    <#
    What `install.cmd /auto` does, with no questions:
      Install = recommended (On) apps that are missing
      Update  = the "update everything" kit half (Get-KitCatalogUpdateSet)
      Other   = the "update everything" rest-of-PC half (winget upgrade rows
                outside the catalogue; Get-KitUpdateAllPlan)
      Skipped = Interactive and POST items it would otherwise touch
                (recommended or installed): they need a person
      SelfUpdating = installed SelfUpdates apps with an update: left alone
      Managers = the package-manager rows that start ticked (never single pip packages)
    Returns @{ Install; Update; Other; Managers; Skipped; SelfUpdating; Run } (Run = Install + Update, in run order, then Other, then Managers).
    -UpgradeLines / -Pinned / -ManagerItems pass through to Get-KitUpdateAllPlan (tests).
    #>
    param([Parameter(Mandatory)][hashtable]$Installed, [hashtable]$Updates = @{}, [string[]]$UpgradeLines = $null, [string[]]$Pinned = $null, [object[]]$Packages = $script:Catalog, [object[]]$ManagerItems = $null)
    $all = Get-KitUpdateAllPlan -Installed $Installed -Updates $Updates -UpgradeLines $UpgradeLines -Pinned $Pinned -Packages $Packages -ManagerItems $ManagerItems
    $install = @(); $skipped = @()
    $sac = Test-KitSmartAppControl
    foreach ($p in $Packages) {
        $isInst = $Installed.ContainsKey($p.Id)
        if ($p.Interactive -or $p.Group -eq 'POST') { if ($p.Default -or $isInst) { $skipped += $p }; continue }
        if ($sac -and (Get-KitProp $p 'Unsigned')) { if ($p.Default -or $isInst) { $skipped += $p }; continue }
        if (-not $isInst -and $p.Default) { $install += $p }
    }
    return [pscustomobject]@{
        Install = @($install); Update = @($all.Kit); Other = @($all.Other); Managers = @($all.Managers); Skipped = @(Get-KitRunOrder $skipped)
        SelfUpdating = @($all.SelfUpdating)
        Run = @(@(Get-KitRunOrder (@($install) + @($all.Kit))) + @($all.Other) + @($all.Managers))
    }
}

function Get-KitAutoExitCode {
    <#
    Exit code of an unattended run: 1 = at least one failure; 2 = nothing failed
    but something is blocked (in use, Smart App Control, installer type changed,
    policy: needs a person); 0 = all ok. "restart needed" and "skipped" (pinned,
    updates itself) are not failures.
    #>
    param([object[]]$Results = @())
    if (@($Results | Where-Object { $_.Status -eq 'failed' }).Count) { return 1 }
    if (@($Results | Where-Object { $_.Status -eq 'blocked' }).Count) { return 2 }
    return 0
}

function Test-KitResultOk {
    <# A result that is not a problem: installed, updated, current, done, dryrun, restart (needed), skipped. #>
    param($Result)
    return ($Result.Status -notin 'failed', 'blocked')
}

function Get-KitAiUpdateSet {
    <#
    What "Update AI tools" updates: AI-flagged apps that are installed on this PC.
    The AI flag never installs anything and never ticks an app elsewhere.
    #>
    param([Parameter(Mandatory)][hashtable]$Installed, [object[]]$Packages = $script:Catalog)
    return @($Packages | Where-Object { $_.AI -and $Installed.ContainsKey($_.Id) } | Sort-Object GroupOrder, Id)
}

# ---------------------------------------------------------------- the one entry point

function New-KitResult {
    param($Package, [string]$Status, [string]$From = '', [string]$To = '', [string]$Detail = '', [string]$Healed = '', [double]$Seconds = 0)
    return [pscustomobject]@{
        Id = $Package.Id; Name = $Package.Name; Method = $Package.Method
        Status = $Status; From = $From; To = $To; Detail = $Detail; Healed = $Healed; Seconds = [Math]::Round($Seconds, 1)
    }
}

function Test-KitPackagePresent {
    <# $true when a script package's Detect or Exe confirms it is installed, or when the package declares neither. #>
    param([Parameter(Mandatory)]$Package)
    $hasCheck = $false
    if (Get-KitProp $Package 'Detect') {
        $hasCheck = $true
        if ($null -ne (Get-KitDetect -Name $Package.Detect)) { return $true }
    }
    if (Get-KitProp $Package 'Exe') {
        $hasCheck = $true
        if (Test-Path -LiteralPath ([Environment]::ExpandEnvironmentVariables($Package.Exe))) { return $true }
    }
    return (-not $hasCheck)
}

function Invoke-KitPackage {
    <#
    .SYNOPSIS
        Install or update one package. Returns a result object:
        Status = installed | updated | current | done | dryrun | restart (done,
        Windows restart needed) | skipped (pinned, updates itself) | blocked
        (needs a person: in use, Smart App Control, installer type changed,
        policy) | failed.
    .PARAMETER Installed
        Version from Get-KitInstalled ($null = not installed).
    .PARAMETER Mode
        install (default) or update (logged; installed script tools with an Update
        command always run their native updater in either mode).
    .PARAMETER OnStatus
        Optional scriptblock called with short progress text.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Package,
        $Installed = $null,
        [ValidateSet('install', 'update')][string]$Mode = 'install',
        [switch]$DryRun,
        [scriptblock]$OnStatus,
        [string]$Available = ''   # newer version the caller knows of (Get-KitUpdates): an upgrade will run, so check "in use"
    )
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $p = $Package
    $isInst = $null -ne $Installed
    $from = if ($isInst) { [string]$Installed } else { '' }
    function Step([string]$t) { if ($OnStatus) { try { & $OnStatus $t } catch {} } }
    function Get-InUseResult {
        # an upgrade replaces files that running programs hold open: report it, never kill anything
        $busy = @(Get-KitInUse -Package $p)
        if (-not $busy.Count) { return $null }
        $names = (@($busy | Select-Object -First 4) -join ', ') + $(if ($busy.Count -gt 4) { " +$($busy.Count - 4)" } else { '' })
        Write-KitLog "  blocked: in use by $($busy -join ', ')"
        return (New-KitResult $p 'blocked' $from '' "in use by $names - close it, then Retry" '' $sw.Elapsed.TotalSeconds)
    }
    # NoAdmin + elevated kit: the installer runs at the signed-in user's normal rights
    $de = Test-KitDeElevate -Package $p
    $deNote = ''; if ($de) { $deNote = ' (at normal user rights, not as admin)' }
    Write-KitLog "== $($p.Name) [$($p.Method) $($p.Ref)] installed='$from' mode=$Mode dry=$([bool]$DryRun)$(if ($de) { ' de-elevated' })"

    try {
        # Tests only, and only in a dry run: MYWINKIT_SIMULATE_OUTCOME="2=blocked,3=failed" gives those results
        if ($DryRun -and $env:MYWINKIT_SIMULATE_OUTCOME) {
            foreach ($pair in ($env:MYWINKIT_SIMULATE_OUTCOME -split '[,;]')) {
                $k, $v = $pair -split '=', 2
                if ("$k".Trim() -eq "$($p.Id)" -and $v) { return New-KitResult $p $v.Trim() $from '' "simulated $($v.Trim())" '' $sw.Elapsed.TotalSeconds }
            }
        }
        if ($p.Requires) {
            Update-KitPath
            if (-not (Get-Command $p.Requires -ErrorAction SilentlyContinue)) {
                return New-KitResult $p 'failed' $from '' "needs $($p.Requires) first (install it, then retry)" '' $sw.Elapsed.TotalSeconds
            }
        }
        # Smart App Control blocks unsigned programs without reputation: do not even try (Hermes' hermes.exe)
        if ((Get-KitProp $p 'Unsigned') -and (Test-KitSmartAppControl)) {
            return New-KitResult $p 'blocked' $from '' 'blocked by Smart App Control (its program is unsigned); use it in WSL, or turn Smart App Control off' '' $sw.Elapsed.TotalSeconds
        }
        if (-not $DryRun -and $isInst -and -not $p.Interactive -and (($p.Method -in 'winget', 'msstore' -and $Available) -or $p.Method -eq 'winget-upgrade')) {
            $iu = Get-InUseResult; if ($iu) { return $iu }
        }

        switch ($p.Method) {
            { $_ -in 'winget', 'msstore' } {
                # installer type / scope only for a fresh install: an upgrade keeps what is installed
                $itype = ''; $scope = ''
                if (-not $isInst) { $itype = [string](Get-KitProp $p 'InstallerType'); $scope = [string](Get-KitProp $p 'Scope') }
                $a = Get-KitWingetInstallArgs -WId $p.Ref -Method $p.Method -InstallerType $itype -Scope $scope -Upgrade:$isInst
                if ($DryRun) {
                    $verb = if ($isInst) { 'upgrade' } else { 'install' }
                    $what = "winget $verb $($p.Ref)"; if ($p.Method -eq 'msstore') { $what += ' (Store)' }
                    if ($itype) { $what += " --installer-type $itype" }
                    if ($scope) { $what += " --scope $scope" }
                    return New-KitResult $p 'dryrun' $from '' "$what$deNote" '' $sw.Elapsed.TotalSeconds
                }
                $actionWord = if ($isInst) { 'upgrading' } else { 'installing' }
                Step $(if ($de) { "$actionWord with winget at normal user rights" } else { "$actionWord with winget" })
                $r = Invoke-KitWinget $a -DeElevate:$de
                $healed = ''
                # The installer refuses an administrator context (manifest: elevationProhibited, or a
                # user-scope package): retry once at the signed-in user's normal rights.
                if (-not $de -and $r.Ec -in $script:WG_PROHIBITS_ELEVATION, $script:WG_ADMIN_CONTEXT_PROHIBITED -and (Test-KitAdmin)) {
                    $de = $true
                    Step 'the installer refuses admin rights - retrying at normal user rights'
                    $r = Invoke-KitWinget $a -DeElevate
                    if ($r.Ec -eq 0) { $healed = 'ran at normal user rights (installer refuses admin)' }
                }

                # An app detected by Uninstall regex or Appx may not match winget's upgrade table: fall back to install once
                if ($isInst -and $r.Ec -eq $script:WG_NOT_FOUND -and ((@($r.Out) -join "`n") -match 'No installed package found')) {
                    Write-KitLog '  winget upgrade did not match the installed package - trying winget install'
                    $a = Get-KitWingetInstallArgs -WId $p.Ref -Method $p.Method
                    $r = Invoke-KitWinget $a -DeElevate:$de
                }

                if ($r.Ec -eq $script:WG_NOT_FOUND) {
                    Step 'ID not in source - searching for its successor'
                    $newId = Find-KitReplacementId -Package $p
                    if ($newId) {
                        Save-KitOverride -Old $p.Ref -New $newId
                        $healed = "$($p.Ref) -> $newId"
                        $p.Ref = $newId
                        Step "healed to $newId - installing"
                        $a = Get-KitWingetInstallArgs -WId $p.Ref -Method $p.Method -InstallerType $itype -Scope $scope
                        $r = Invoke-KitWinget $a -DeElevate:$de
                    }
                }
                $bk = (Get-KitWingetOutcome -ExitCode $r.Ec -Out $r.Out).Status
                if ($bk -eq 'transient') {
                    # network / source hiccup: one automatic retry
                    Step 'temporary winget error - retrying once'
                    if ($script:RetryDelaySec -gt 0) { Start-Sleep -Seconds $script:RetryDelaySec }
                    $r = Invoke-KitWinget $a -DeElevate:$de
                    $bk = (Get-KitWingetOutcome -ExitCode $r.Ec -Out $r.Out).Status
                    if ($r.Ec -eq 0 -and -not $healed) { $healed = 'retried once (temporary winget error)' }
                }
                if ($bk -eq 'hash') {
                    # winget's manifest pins an older hash than the vendor's file: refresh the source once, retry once
                    if (Update-KitWingetSource) {
                        Step 'installer hash mismatch - refreshed the winget sources, retrying once'
                        $r = Invoke-KitWinget $a -DeElevate:$de
                        if ($r.Ec -eq 0 -and -not $healed) { $healed = 'retried after winget source update (hash mismatch)' }
                    }
                }
                if ($r.Ec -ne 0 -and -not $isInst -and (Test-KitDownloadFail $r.Out)) {
                    $vers = @(Get-KitPkgVersions -WId $p.Ref -Method $p.Method)
                    # older versions only help when they download from another URL (not Chrome / Office)
                    $shared = ($r.Ec -eq $script:WG_HASH_MISMATCH) -and (Test-KitSharedInstallerUrl -WId $p.Ref -Method $p.Method -Versions $vers)
                    if ($shared) { Write-KitLog '  every version shares one installer URL: older versions skipped' }
                    foreach ($v in @(if (-not $shared) { $vers | Select-Object -Skip 1 -First 2 })) {
                        Step "latest download broken - trying v$v"
                        $r2 = Invoke-KitWinget (Get-KitWingetInstallArgs -WId $p.Ref -Method $p.Method -Version $v -InstallerType $itype -Scope $scope) -DeElevate:$de
                        if ($r2.Ec -eq 0) { $r = $r2; $healed = "pinned v$v (latest installer download broken)"; break }
                    }
                    if ($r.Ec -ne 0 -and $p.Method -ne 'msstore') {
                        $sid = Find-KitStoreFallback -Package $p
                        if ($sid) {
                            Step "trying the Microsoft Store channel ($sid)"
                            $r2 = Invoke-KitWinget (Get-KitWingetInstallArgs -WId $sid -Method 'msstore') -DeElevate:$de
                            if ($r2.Ec -eq 0) {
                                $r = $r2
                                Save-KitOverride -Old $p.Ref -New "msstore:$sid"
                                $healed = "$($p.Ref) -> msstore:$sid (winget installer broken)"
                                $p.Ref = $sid; $p.Method = 'msstore'
                            }
                        }
                    }
                }

                $o = Get-KitWingetOutcome -ExitCode $r.Ec -Out $r.Out
                if ($o.Status -in 'ok', 'restart') {
                    Step 'verifying'
                    $post = Get-KitPkgVersion -WId $p.Ref -Method $p.Method
                    $st = if ($isInst) { 'updated' } else { 'installed' }
                    $det = ''
                    if ($isInst -and $post -and (Get-KitVersionText $post) -eq (Get-KitVersionText $from)) {
                        # winget ran an installer and exited 0, but the version did not move
                        $st = 'current'; $det = "winget exit 0, but the installed version is still $from"
                        Write-KitLog "  note: $det"
                    }
                    if ($o.Status -eq 'restart') { $st = 'restart'; $det = $o.Reason }
                    return New-KitResult $p $st $from "$post" $det $healed $sw.Elapsed.TotalSeconds
                }
                if ($o.Status -eq 'current') {
                    $det = ''; if (-not $isInst) { $det = 'winget: already installed, nothing newer' }
                    return New-KitResult $p 'current' $from $from $det $healed $sw.Elapsed.TotalSeconds
                }
                $wr = Get-KitWingetResult -Package $p -Outcome $o -IsInstalled $isInst
                Write-KitLog "  $($wr.Status): $($wr.Detail)"
                return New-KitResult $p $wr.Status $from '' $wr.Detail $healed $sw.Elapsed.TotalSeconds
            }

            'winget-upgrade' {
                # An app outside the catalogue that `winget upgrade` listed (Update everything, /auto)
                $from = [string]$p.Current; $to = [string]$p.Latest
                $a = @('upgrade', '--id', $p.Ref, '--exact', '--silent', '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')
                if ($p.Source) { $a += @('--source', [string]$p.Source) }
                if ($DryRun) { return New-KitResult $p 'dryrun' $from $to "winget upgrade $($p.Ref)" '' $sw.Elapsed.TotalSeconds }
                Step 'upgrading with winget'
                $r = Invoke-KitWinget $a
                $healed = ''
                if ($r.Ec -in $script:WG_PROHIBITS_ELEVATION, $script:WG_ADMIN_CONTEXT_PROHIBITED -and (Test-KitAdmin)) {
                    Step 'the installer refuses admin rights - retrying at normal user rights'
                    $r = Invoke-KitWinget $a -DeElevate
                    if ($r.Ec -eq 0) { $healed = 'ran at normal user rights (installer refuses admin)' }
                }
                $o = Get-KitWingetOutcome -ExitCode $r.Ec -Out $r.Out
                if ($o.Status -eq 'transient') {
                    Step 'temporary winget error - retrying once'
                    if ($script:RetryDelaySec -gt 0) { Start-Sleep -Seconds $script:RetryDelaySec }
                    $r = Invoke-KitWinget $a
                    $o = Get-KitWingetOutcome -ExitCode $r.Ec -Out $r.Out
                }
                if ($o.Status -eq 'ok') { return New-KitResult $p 'updated' $from $to '' $healed $sw.Elapsed.TotalSeconds }
                if ($o.Status -eq 'restart') { return New-KitResult $p 'restart' $from $to $o.Reason $healed $sw.Elapsed.TotalSeconds }
                if ($o.Status -eq 'current') { return New-KitResult $p 'current' $from $from 'winget: nothing to upgrade' $healed $sw.Elapsed.TotalSeconds }
                $wr = Get-KitWingetResult -Package $p -Outcome $o -IsInstalled $true
                Write-KitLog "  $($wr.Status): $($wr.Detail)"
                return New-KitResult $p $wr.Status $from '' $wr.Detail $healed $sw.Elapsed.TotalSeconds
            }

            'script' {
                # Already installed + has a native updater -> use it (claude update, agy update, hermes update --yes)
                $useUpdate = $isInst -and [bool]$p.Update
                $rawSa = Get-KitProp $p 'ScriptArgs'
                $scriptArgs = @()
                if ($rawSa -is [System.Collections.IList] -and $rawSa -isnot [string]) { $scriptArgs = @($rawSa | ForEach-Object { [string]$_ } | Where-Object { $_.Trim() }) }
                elseif ($rawSa) { $scriptArgs = @(([string]$rawSa) -split '\s+' | Where-Object { $_ }) }
                if ($DryRun) {
                    $child = if ($p.Shell -eq 'pwsh') { 'child pwsh' } else { 'child process' }
                    if ($p.Elevated) { $child += ', as administrator' }
                    $saText = if ($scriptArgs.Count) { ' ' + ($scriptArgs -join ' ') } else { '' }
                    $what = if ($useUpdate) { $p.Update } else { "irm $($p.Ref) | iex$saText ($child)" }
                    return New-KitResult $p 'dryrun' $from '' "$what$deNote" '' $sw.Elapsed.TotalSeconds
                }
                $script:LastFailLine = ''
                $script:LastOutput = @()
                if ($useUpdate) {
                    Step "running $($p.Update)"
                    $ec = Invoke-KitCommandLine -CommandLine $p.Update -Exe $p.Exe -DeElevate:$de
                } else {
                    Step 'running the official installer'
                    if ($p.Elevated -and -not (Test-KitAdmin)) { Step 'it opens its own administrator window (Windows asks first)' }
                    $ec = Invoke-KitRemoteScript -Url $p.Ref -ScriptArgs $scriptArgs -Attached:$p.Interactive -Shell ([string]$p.Shell) -Elevated:$p.Elevated -DeElevate:$de
                }
                if ($ec -eq 1223) { return New-KitResult $p 'failed' $from '' 'administrator prompt declined' '' $sw.Elapsed.TotalSeconds }
                if ($ec -ne 0) {
                    # Smart App Control on, and the tool's program was refused: not a failure of the kit or the tool
                    if ((Test-KitAppControlBlock -Out $script:LastOutput) -and (Test-KitSmartAppControl)) {
                        return New-KitResult $p 'blocked' $from '' 'blocked by Smart App Control (Windows refused its program); use it in WSL, or turn Smart App Control off' '' $sw.Elapsed.TotalSeconds
                    }
                    # a short reason from the child's own output when it names one (e.g. "blocked by an Application Control policy")
                    $why = if ($script:LastFailLine) { "$($script:LastFailLine) (exit $ec)" } else { "exit code $ec (see log)" }
                    return New-KitResult $p 'failed' $from '' $why '' $sw.Elapsed.TotalSeconds
                }
                if ($p.Interactive) { return New-KitResult $p 'done' $from '' '' '' $sw.Elapsed.TotalSeconds }
                Update-KitPath
                if (-not (Test-KitPackagePresent -Package $p)) {
                    $why = Get-KitFailLine -Out $script:LastOutput
                    $verb = if ($useUpdate) { 'updater' } else { 'installer' }
                    $det = if ($why) { "$why ($verb exit 0, but $($p.Name) was not found afterwards)" } else { "$verb exited 0, but $($p.Name) was not found afterwards" }
                    return New-KitResult $p 'failed' $from '' $det '' $sw.Elapsed.TotalSeconds
                }
                $to = Get-KitToolVersion -Package $p
                if ($isInst) {
                    if ($to) {
                        $st = if ((Get-KitVersionText $to) -eq (Get-KitVersionText $from)) { 'current' } else { 'updated' }
                        return New-KitResult $p $st $from "$to" '' '' $sw.Elapsed.TotalSeconds
                    }
                    return New-KitResult $p 'done' $from '' 'updater finished, version could not be read' '' $sw.Elapsed.TotalSeconds
                }
                return New-KitResult $p 'installed' $from "$to" '' '' $sw.Elapsed.TotalSeconds
            }

            'direct' {
                Step 'finding the latest official installer'
                $d = $null
                try { $d = Resolve-KitDirect -Key $p.Ref } catch {
                    Write-KitLog "  direct resolve failed: $_"
                    if (-not $p.Fallback) { throw }
                }
                if (-not $d) {
                    # Vendor page changed: fall back to winget for this run
                    $fb = $p.PSObject.Copy(); $fb.Method = 'winget'; $fb.Ref = $p.Fallback
                    $r = Invoke-KitPackage -Package $fb -Installed $Installed -Mode $Mode -DryRun:$DryRun -OnStatus $OnStatus
                    $r.Detail = "download page changed - used winget $($p.Fallback). $($r.Detail)".Trim()
                    $r.Method = 'direct'; $r.Id = $p.Id
                    return $r
                }
                if ($isInst -and (Test-KitVersionCurrent -Installed $from -Latest $d.Version)) {
                    return New-KitResult $p 'current' $from $from "latest is $($d.Version)" '' $sw.Elapsed.TotalSeconds
                }
                if ($isInst -and -not $DryRun) { $iu = Get-InUseResult; if ($iu) { return $iu } }
                if ($DryRun) {
                    Write-KitLog "  would download $($d.Url)"
                    return New-KitResult $p 'dryrun' $from $d.Version "download $($d.FileName) v$($d.Version) ($($d.Signer) signed), run $($d.Args)$deNote" '' $sw.Elapsed.TotalSeconds
                }

                $dir = Join-Path $env:TEMP 'my-win-kit'
                if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
                $file = Join-Path $dir $d.FileName
                Step "downloading v$($d.Version)"
                Write-KitLog "  download $($d.Url)"
                $oldPP = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
                try { Invoke-WebRequest -Uri $d.Url -OutFile $file -UseBasicParsing -UserAgent $script:UA } finally { $ProgressPreference = $oldPP }

                Step 'checking the signature'
                $sig = Get-AuthenticodeSignature -LiteralPath $file
                if ($sig.Status -ne 'Valid' -or -not $sig.SignerCertificate -or $sig.SignerCertificate.Subject -notlike "*$($d.Signer)*") {
                    Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
                    return New-KitResult $p 'failed' $from '' "installer signature not valid for $($d.Signer) ($($sig.Status))" '' $sw.Elapsed.TotalSeconds
                }
                Step "installing v$($d.Version)"
                Write-KitLog "  run $file $($d.Args)"
                if ($de) {
                    $ec = (Invoke-KitDeElevated -FilePath $file -ArgumentList @($d.Args -split '\s+' | Where-Object { $_ })).Ec
                } else {
                    # WaitForExit on this process only: Start-Process -Wait in PS 7
                    # also waits for the app the installer launches at the end.
                    $proc = Start-Process -FilePath $file -ArgumentList $d.Args -PassThru
                    $proc.WaitForExit()
                    $ec = $proc.ExitCode
                }
                Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
                Write-KitLog "  exit $ec"
                if ($ec -ne 0) { return New-KitResult $p 'failed' $from '' "installer exit code $ec" '' $sw.Elapsed.TotalSeconds }
                $st = if ($isInst) { 'updated' } else { 'installed' }
                return New-KitResult $p $st $from $d.Version '' '' $sw.Elapsed.TotalSeconds
            }

            'npm' {
                $a = @('install', '-g', "$($p.Ref)@latest")
                if ($DryRun) { return New-KitResult $p 'dryrun' $from '' ("npm " + ($a -join ' ') + $deNote) '' $sw.Elapsed.TotalSeconds }
                Step $(if ($isInst) { 'updating with npm' } else { 'installing with npm' })
                Write-KitLog ("npm " + ($a -join ' ') + $(if ($de) { '  (de-elevated)' } else { '' }))
                $nr = Invoke-KitChild -FilePath 'npm' -ArgumentList $a -DeElevate:$de -TimeoutSec $script:CliTimeoutSec
                $out = @(@($nr.Out) + @($nr.Err)); $ec = $nr.Ec
                foreach ($l in ($out | Select-Object -Last 10)) { Write-KitLog "  | $l" }
                if ($ec -ne 0) {
                    if ((Test-KitAppControlBlock -Out $out) -and (Test-KitSmartAppControl)) {
                        return New-KitResult $p 'blocked' $from '' 'blocked by Smart App Control (Windows refused its program); use it in WSL, or turn Smart App Control off' '' $sw.Elapsed.TotalSeconds
                    }
                    $why = Get-KitFailLine -Out $out
                    $det = if ($why) { "$why (exit $ec)" } else { "npm exit code $ec (see log)" }
                    return New-KitResult $p 'failed' $from '' $det '' $sw.Elapsed.TotalSeconds
                }
                $npm = Get-KitNpmGlobals
                $to = if ($npm.ContainsKey($p.Ref)) { [string]$npm[$p.Ref] } else { '' }
                if ($isInst) {
                    if ($to) {
                        $st = if ((Get-KitVersionText $to) -eq (Get-KitVersionText $from)) { 'current' } else { 'updated' }
                        return New-KitResult $p $st $from $to '' '' $sw.Elapsed.TotalSeconds
                    }
                    return New-KitResult $p 'done' $from '' 'npm finished, version could not be read' '' $sw.Elapsed.TotalSeconds
                }
                return New-KitResult $p 'installed' $from $to '' '' $sw.Elapsed.TotalSeconds
            }

            'builtin' {
                switch ($p.Ref) {
                    'enable-rdp' {
                        if ($DryRun) { return New-KitResult $p 'dryrun' '' '' 'enable RDP + NLA + firewall group (UAC)' '' $sw.Elapsed.TotalSeconds }
                        $r = Invoke-KitEnableRdp
                        $st = if ($r.Ec -eq 0) { 'done' } else { 'failed' }
                        return New-KitResult $p $st '' '' $r.Detail '' $sw.Elapsed.TotalSeconds
                    }
                    'dev-folder' {
                        $r = Invoke-KitDevFolder -DryRun:$DryRun
                        Write-KitLog "  dev folder: $($r.Status) - $($r.Detail)"
                        return New-KitResult $p $r.Status $from $r.To $r.Detail '' $sw.Elapsed.TotalSeconds
                    }
                    'tailnet' {
                        $r = Invoke-KitTailnetSetup -DryRun:$DryRun -OnStatus $OnStatus
                        Write-KitLog "  tailnet: $($r.Status) - $($r.Detail)"
                        return New-KitResult $p $r.Status $from $r.To $r.Detail '' $sw.Elapsed.TotalSeconds
                    }
                    'wsl-ubuntu' {
                        $r = Invoke-KitWslUbuntu -DryRun:$DryRun -OnStatus $OnStatus
                        Write-KitLog "  wsl: $($r.Status) - $($r.Detail)"
                        return New-KitResult $p $r.Status $from $r.To $r.Detail '' $sw.Elapsed.TotalSeconds
                    }
                    default { throw "unknown builtin '$($p.Ref)'" }
                }
            }

            { $_ -in $script:MgrMethods } {
                # Package managers (Update everything): Store scan, npm, pip, pipx, uv, modules, dotnet, Scoop, Chocolatey, rustup
                return (Invoke-KitMgrPackage -Package $p -DryRun:$DryRun -DeElevate:$de -OnStatus $OnStatus)
            }

            default { throw "unknown method '$($p.Method)'" }
        }
    } catch {
        Write-KitLog "  ERROR $($_.Exception.Message)"
        return New-KitResult $p 'failed' $from '' $_.Exception.Message '' $sw.Elapsed.TotalSeconds
    }
}

# ---------------------------------------------------------------- desktop shortcuts

function Get-KitDesktopShortcuts {
    $paths = @([Environment]::GetFolderPath('Desktop'), (Join-Path $env:PUBLIC 'Desktop'))
    return @(foreach ($dp in $paths) {
        if ($dp -and (Test-Path -LiteralPath $dp)) {
            Get-ChildItem -LiteralPath $dp -Filter '*.lnk' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty FullName
        }
    })
}

function Remove-KitNewShortcuts {
    <# Delete desktop shortcuts that appeared since $Before. Returns the removed names. #>
    param([string[]]$Before)
    $removed = @()
    foreach ($f in (Get-KitDesktopShortcuts)) {
        if ($Before -notcontains $f) {
            Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
            $removed += (Split-Path $f -Leaf)
        }
    }
    return $removed
}

Export-ModuleMember -Function Initialize-Kit, Get-KitVersion, Get-KitUpdates, Get-KitGroups, Get-KitWarnings,
    Get-KitSetting, Get-KitConfigInfo, Get-KitLocalOverrides, ConvertTo-KitJsonDocument, ConvertFrom-KitJsonText,
    Get-KitCatalog, Get-KitLogPath, Get-KitOverrideCount,
    Get-KitRunOrder, Test-KitAdmin, Test-KitWinget, Get-KitArch, Update-KitPath, Start-KitLog, Write-KitLog, Write-KitRunLog,
    Get-KitState, Save-KitState, Get-KitInstalled, Get-KitToolVersion, Get-KitVersionText, Resolve-KitDirect,
    Test-KitVersionCurrent, Get-KitLatestVersion, Get-KitWingetOutcome, Invoke-KitPackage, Invoke-KitProcess, Enable-KitConsoleVt, Get-KitDesktopShortcuts, Remove-KitNewShortcuts,
    Get-KitDevFolderPath, Invoke-KitDevFolder, Get-KitDriveType, Select-KitUbuntuDistro, ConvertFrom-KitWslText, Get-KitWslDistros, Test-KitRebootNeeded,
    Get-KitDetect, Test-KitCttProfile, Get-KitPwshProfilePath, Get-KitPwshPath, Get-KitLocalPrefs, Get-KitLocalPrefsFile, Set-KitLocalPref, Get-KitAutoInstallPwsh, Get-KitAiUpdateSet,
    Get-KitLocalSwitch, Get-KitElevateAtStart, Get-KitSessionUser, Test-KitDeElevate, Get-KitDeElevatedCommand, Invoke-KitDeElevated, Invoke-KitChild, Get-KitRemoteScriptArgs, Test-KitPackagePresent, Get-KitAutoPlan, Get-KitAutoExitCode,
    ConvertFrom-KitWingetUpgradeText, Get-KitWingetPins, Get-KitCatalogUpdateSet, Get-KitUpdateAllPlan,
    Get-KitAutoInstallEssentials, Invoke-KitEssential, Remove-KitJsonComments, ConvertFrom-KitJsoncText, ConvertTo-KitJsonPretty,
    Get-KitTerminalSettingsPath, Get-KitTerminalConfig, Resolve-KitTerminalStartDir, Merge-KitTerminalSettings, Get-KitMachineIds, Resolve-KitTerminalMachine, Set-KitDefaultTerminal,
    Test-KitNerdFont, Get-KitNerdFontRelease, Get-KitSha256FromList, Get-KitFileSha256, ConvertTo-KitFontRegName, Install-KitNerdFont,
    Test-KitClaudeCode, Install-KitClaudeCode,
    Get-KitWingetInstallArgs, Get-KitWingetResult, Get-KitInstallFolder, Get-KitBlockingProcesses, Get-KitInUse, Test-KitSmartAppControl, Test-KitAppControlBlock,
    Get-KitEnableRdpScript, Get-KitPwshMsixAsset, Test-KitResultOk,
    ConvertTo-KitCidr, Test-KitTailnetAddresses, Merge-KitAuthorizedKeys, Get-KitTailnetConfig, Get-KitTailnetState, Test-KitTailnetState,
    Get-KitTailnetAdminScript, Get-KitTailscaleSetArgs, Invoke-KitTailnetSetup,
    Start-KitProcess, Wait-KitProcess, ConvertFrom-KitNpmOutdated, ConvertFrom-KitPipOutdated, ConvertFrom-KitPyLauncherList,
    ConvertFrom-KitChocoOutdated, ConvertFrom-KitRustupCheck, ConvertFrom-KitDotnetToolList, ConvertFrom-KitToolNames,
    Test-KitPythonUsable, Get-KitPythonLabel, Get-KitPythons, Get-KitGalleryModules, Test-KitStorePresent, Get-KitManagerUpdates, Get-KitMgrCommands, Invoke-KitMgrPackage
