# CLI Tool Updates on Windows: Native `<tool> update` vs. Package Managers

- **Date:** 2026-12-02
- **Question:** For already-installed CLI tools in `my-win-kit`, is it best to run native updaters like `claude update` or `agy update`?
- **Method:** Deep research across the `my-win-kit` codebase, live vendor install scripts and source code, official documentation, live WinGet/npm manifests, and GitHub issue trackers, followed by independent adversarial fact-checking of both upstream behavior and `my-win-kit` code paths.

---

## 1. Executive Answer (TL;DR)

**Yes for script-installed AI CLIs — and `my-win-kit` already does this today. No for package-manager CLIs — keep those on `winget` or `npm`.**

1. **What `my-win-kit` already does:** Whenever `Claude Code CLI` (Id 46), `Antigravity CLI` (Id 57), or `Hermes CLI` (Id 56) is detected as installed, `Invoke-KitPackage` ([src/core.psm1](../../src/core.psm1#L3594-L3627)) **already skips `install.ps1` and runs `claude update`, `agy update`, and `hermes update`** across Install apps, Update everything, Update AI tools, and `/auto`. The only exception is loader startup essentials (`Install-KitClaudeCode`, [src/core.psm1](../../src/core.psm1#L2762-L2763)), which intentionally skips updating if `claude.exe` is already present.
2. **Where native `<tool> update` is the right path (`claude`, `agy`, `hermes`):**
   - **`agy update` is mandatory:** Re-running `https://antigravity.google/cli/install.ps1` exits `0` immediately without updating when `%LOCALAPPDATA%\agy\bin\agy.exe` exists.
   - **`claude update` beats re-running `install.ps1`:** `claude.ai/install.ps1` unconditionally re-downloads the full binary (~75–400 MB) even when current, whereas `claude update` checks the version first and safely renames a running `claude.exe` in place.
   - **`hermes update --yes` beats re-running `install.ps1`:** It respects saved release channels (`stable` vs. `main`), takes pre-update snapshots, validates syntax/imports with automatic `git reset --hard` rollback, and heals legacy shallow clones.
3. **Where package-manager upgrades beat self-updaters (`codex`, `kilocode`, `gh`, `uv`, `oh-my-posh`):**
   - Follow the **single-owner rule**: always update a CLI through the exact channel that installed it.
   - Mixing native self-updaters onto `winget`/MSIX/`npm` installs either **aborts with an error** (`uv self update`, `codex update` on `OpenAI.Codex`), **exits `0` while silently doing nothing** (`oh-my-posh upgrade` on MSIX, `kilo upgrade` on failure), **hangs on an interactive prompt** (`kilo upgrade` on unknown/WinGet installs), or **creates ARP drift and duplicate `PATH`-shadowing binaries** (`Google.AntigravityCLI` on WinGet vs. `agy` self-updater).
4. **Concrete gaps/bugs found in `my-win-kit`'s current setup:**
   - **Missing `"NoAdmin": true`** on `Antigravity CLI` (Id 57), `Hermes CLI` (Id 56), and `KiloCode CLI` (Id 47) — running elevated writes `Administrators`-owned ACLs into per-user `%LOCALAPPDATA%` / `%APPDATA%` folders, breaking subsequent non-elevated runs and background updaters.
   - **No command timeout (`TimeoutSec = 0`)** on non-de-elevated `Invoke-KitCommandLine` runs ([src/core.psm1](../../src/core.psm1#L1091), [L2276](../../src/core.psm1#L2276)) — a stalled `hermes update` or hung updater blocks the menu or `/auto` indefinitely.
   - **`hermes update` omits `--yes`**, and adding `NoAdmin: true` to Hermes exposes a hidden `conhost --headless` TTY trap on fresh `irm | iex` installs unless `-NonInteractive` is passed via scriptblock.
   - **Result-handling and planning bugs:** `Get-KitRemoteScriptArgs` swallows `$LASTEXITCODE` on vendor `return`-guarded `iex` failures; empty post-update `$to` misreports `'updated'`; `'script'` Smart App Control detection checks only `$script:LastFailLine`; `Method: 'npm'` omits `@latest`, `'current'` detection, and fail-line extraction; `/auto` exits `2` on every run if Hermes is installed under enforcing Smart App Control; and `Invoke-KitDeElevated` lacks a fallback in headless/non-Explorer sessions.

---

## 2. Per-Tool Verdict Matrix

| Tool (Catalog Id) | Install method | Best update method when installed | What `my-win-kit` does today | Gaps / risks | Confidence |
|---|---|---|---|---|---|
| **Claude Code CLI** (Id 46) | Official native script (`https://claude.ai/install.ps1`) | **`claude update`** (non-elevated); also auto-updates in background by default | Runs `claude update` de-elevated (`NoAdmin: true`) in Install apps, Update everything, Update AI tools, `/auto`; loader essentials skips if installed | Loader (`PATH`) vs. catalog (`%USERPROFILE%\.local\bin\claude.exe`) detection mismatch can cause dual WinGet + native install; always queued in Update everything so "Everything is up to date" never shows; `NoAdmin` task runner untested on real PC; non-de-elevated runs have no timeout | **High** |
| **Antigravity CLI** (Id 57) | Official native script (`https://antigravity.google/cli/install.ps1`) | **`agy update`** (non-elevated); also auto-updates in background by default | Runs `agy update` in all update flows (and Install apps if ticked) | **Missing `NoAdmin: true`** (elevated runs risk breaking `%LOCALAPPDATA%\agy\bin` ownership); no timeout (`TimeoutSec = 0`); raw `*.run.app` manifest host can fail under TLS-inspecting AV; exact exit codes undocumented (mitigated by `agy --version` diff) | **High** *(exit codes: Medium)* |
| **Hermes CLI** (Id 56) | Official native script (`https://hermes-agent.nousresearch.com/install.ps1`) | **`hermes update --yes`** (non-elevated; close running gateway/sessions first) | Runs `hermes update` when SAC is off; returns `'blocked'` when SAC is enforcing (`Unsigned: true`) | **Missing `NoAdmin: true`** (elevated runs corrupt `%LOCALAPPDATA%\hermes` DACLs); **missing `--yes`**; no timeout (`TimeoutSec = 0`, worst-case 20 min silent git stall + `.git/config` partial-clone poisoning on failure); SAC causes permanent `/auto` exit `2` if installed; fresh `irm \| iex` needs `-NonInteractive` if de-elevated | **High** |
| **Codex CLI** (Id 54) | Official WinGet (`OpenAI.Codex`, portable zip published by OpenAI `komac` workflow) | **`winget upgrade --id OpenAI.Codex --exact`** *(never `codex update` on WinGet)* | Runs `winget install --id OpenAI.Codex --exact ...` when `winget upgrade` reports newer (or unconditionally in Update AI tools) | `codex update` fails on WinGet (`InstallMethod::Other`); running `codex.exe` locks upgrades; `my-win-kit` invokes `winget install` rather than `winget upgrade` (minor parity/UI label mismatch); fresh install needs admin only if `Microsoft.VCRedist.2015+` is absent | **High** |
| **KiloCode CLI** (Id 47) | Official npm global (`@kilocode/cli`) | **`npm install -g @kilocode/cli@latest`** (non-elevated) *(never `kilo upgrade`)* | Runs `npm install -g @kilocode/cli` unconditionally in Update everything, Update AI tools, `/auto` | **Missing `NoAdmin: true`** (inconsistent with `npm-global` rows); omits `@latest`; always reports `'updated'` with empty `To`; drops `Get-KitFailLine` on error; no timeout; active `kilo.exe` triggers `EBUSY`/`EPERM` | **High** |
| **GitHub CLI (`gh`)** (Id 39) | Official WinGet (`GitHub.cli`, WiX `.msi`) | **`winget upgrade --id GitHub.cli --exact`** | Runs `winget install --id GitHub.cli --exact ...` only when `winget upgrade` lists an update | No self-updater exists by design (`cli/cli#166`); `gh extension upgrade --all` updates extensions only; invokes `winget install` rather than `winget upgrade` | **High** |
| **`uv`** (Id 42) | WinGet (`astral-sh.uv`, portable zip) | **`winget upgrade --id astral-sh.uv --exact`** (plus `uv tool upgrade --all` for managed tools) | Updates `uv` via WinGet when outdated; separately runs `uv tool upgrade --all` (`NoAdmin: true`) via `uv-all` | `uv self update` hard-errors on WinGet installs (missing `uv-receipt.json`); `uv-all` sweep not yet live-tested; invokes `winget install` rather than `winget upgrade` | **High** |
| **Oh My Posh** (Id 43) | Official WinGet (`JanDeDobbeleer.OhMyPosh`, MSIX) | **`winget upgrade --id JanDeDobbeleer.OhMyPosh --exact`** | Runs `winget install --id JanDeDobbeleer.OhMyPosh --exact ...` only when `winget upgrade` lists an update | `oh-my-posh upgrade` fails on MSIX (`WindowsApps` read-only) **and silently exits `0`**; invokes `winget install` rather than `winget upgrade` (MSIX prefers `winget upgrade`) | **High** |

---

## 3. Deep Dive by Category

### 3.1 Script-Installed AI CLIs (`claude`, `agy`, `hermes`)

#### Native `update` vs. Re-Running `install.ps1` vs. Background Auto-Update

| Dimension | `claude` (Claude Code) | `agy` (Antigravity CLI) | `hermes` (Hermes CLI) |
|---|---|---|---|
| **Native updater** | `claude update` (alias `claude upgrade`) — non-interactive, defers consent prompts, exits `0` for updated or current | `agy update` — standalone subcommand, no TUI, no flags | `hermes update --yes` — auto-suppresses prompts when `!isatty()`, `--yes` guarantees zero prompts |
| **Re-running `install.ps1`** | Downloads full binary (~75–400 MB) every time, checks SHA-256, runs `claude install latest`. Works, but wastes bandwidth when already up to date. | **Exits `0` immediately without updating** whenever `%LOCALAPPDATA%\agy\bin\agy.exe` exists (`install.ps1` L44–50). | **Two paths** (`install.ps1` L1107–1212): if `config.yaml` records a non-`main` channel, exits `Stage-Repository` early without updating; on a default fresh install with no saved channel, fast-forwards to latest `stable` if clean, otherwise skips. Never unshallows legacy shallow clones, takes no snapshot, and has no syntax rollback. |
| **Background auto-update** | **On by default** (checks on startup + periodically, applies on next launch). `DISABLE_AUTOUPDATER=1` disables background only; `DISABLE_UPDATES=1` disables all updates including `claude update`. | **On by default** (Go self-updater with 15-min TTL in `%USERPROFILE%\.gemini\antigravity-cli\updater\last_check.timestamp`). Disable with literal `AGY_CLI_DISABLE_AUTO_UPDATE=true` (`=1` is silently ignored, `#1046`). | **None** on CLI — updates happen only when explicitly invoked. |
| **WinGet alternative** | Official `Anthropic.ClaudeCode` (portable), but **no background auto-update** by default (opt-in via `CLAUDE_CODE_PACKAGE_MANAGER_AUTO_UPDATE=1`) and **fails when `claude.exe` is open**. Never mix native + WinGet. | **Community-only** `Google.AntigravityCLI` (`YamlCreate.ps1 Dumplings Mod`). Collides with `agy`'s built-in self-updater, leaving `winget list` permanently out of sync (`#1057`). Stay on official script. | **None.** |

- **Hidden Hermes `irm | iex` + `NoAdmin` trap:** Hermes `install.ps1` has no environment variable for `-NonInteractive` (L24–36). Today, `my-win-kit`'s non-de-elevated `Start-KitProcess` redirects and closes stdin ([src/core.psm1](../../src/core.psm1#L1118-L1128)), so `hermes_cli/setup.py` sees `sys.stdin.isatty() == False` and exits cleanly instead of hanging. **However**, once `"NoAdmin": true` is added, `Invoke-KitDeElevated` ([src/core.psm1](../../src/core.psm1#L2218-L2222)) runs inside `conhost.exe --headless` without redirecting stdin — where `isatty()` can return `True` and block inside `hermes setup`. Fresh de-elevated Hermes installs must therefore invoke `install.ps1` with `-NonInteractive` via scriptblock (`& ([scriptblock]::Create((irm <url>))) -NonInteractive`).

#### Elevation (`NoAdmin`) Analysis

All three tools are **strictly per-user installs**:
- **Claude Code:** `%USERPROFILE%\.local\bin\claude.exe`, `.local\share\claude\`, `.claude\`. Official docs explicitly advise running non-elevated. Already `"NoAdmin": true` in [config/catalog.json](../../config/catalog.json#L70).
- **Antigravity CLI:** `%LOCALAPPDATA%\agy\bin\agy.exe`, `%LOCALAPPDATA%\antigravity\staging\`, `%USERPROFILE%\.gemini\antigravity-cli\updater\`, User `PATH`. Official troubleshooting docs explicitly require the normal user profile to own and have write access to `%LOCALAPPDATA%\agy\bin`. **Missing `"NoAdmin": true`** in [config/catalog.json](../../config/catalog.json#L76).
- **Hermes CLI:** `%LOCALAPPDATA%\hermes\`, `%LOCALAPPDATA%\hermes\hermes-agent\`, User `PATH`. Live `hermes_cli/update_windows_acl.py` plus open issues `#139870` and `#150458` prove elevated runs create `Administrators`/`SYSTEM`-only DACLs (including Python 3.13+ `0o700` cache folders), causing `PermissionError` on normal-user runs and triggering minute-long recursive ACL repairs. **Missing `"NoAdmin": true`** in [config/catalog.json](../../config/catalog.json#L77).

Two distinct failure modes occur when running per-user CLI updaters elevated:
1. **Same-account UAC elevation:** Newly created binaries, locks, or cache directories inherit `Administrators` ownership or restricted DACLs that deny write/rename access to the user's normal filtered token later — breaking background auto-updates and normal-shell `update` commands.
2. **Over-the-Shoulder UAC (separate admin account):** `%USERPROFILE%` and `%LOCALAPPDATA%` resolve to the administrator's profile, updating/installing into the wrong user's folders and `HKCU` `PATH` while leaving the actual user's CLI untouched.

**Important `my-win-kit` caveat before expanding `NoAdmin: true`:** Unlike `Install-KitClaudeCode` ([src/core.psm1](../../src/core.psm1#L2770-L2773)), `Invoke-KitCommandLine` ([L1254](../../src/core.psm1#L1254)) and `Invoke-KitRemoteScript` ([L1235](../../src/core.psm1#L1235)) do **not** fall back when `Invoke-KitDeElevated` returns `Started = $false` (e.g., headless/SSH/non-Explorer elevated `/auto` runs where `explorer.exe` is absent, [L2143](../../src/core.psm1#L2143), [L2209](../../src/core.psm1#L2209)). Expanding `NoAdmin: true` to `agy`, `hermes`, and `kilocode` should be paired with a safe fallback in `Invoke-KitChild`.

#### Hangs, Stalls, and Timeouts

- **`my-win-kit` timeout gap:** `Invoke-KitChild` ([src/core.psm1](../../src/core.psm1#L2272-L2277)) has no `-TimeoutSec` parameter.
  - Non-de-elevated commands (currently `agy update`, `hermes update`, and `claude update` when the kit is non-admin) run through `Invoke-KitProcess` with **`TimeoutSec = 0` (infinite wait)** ([L1091](../../src/core.psm1#L1091), [L1166](../../src/core.psm1#L1166)). If an updater hangs, the menu or `/auto` hangs forever and `taskkill /T /F` ([L1154-L1157](../../src/core.psm1#L1154-L1157)) never executes.
  - De-elevated commands poll via `Invoke-KitDeElevated` for up to **`TimeoutSec = 3600` (1 hour)** ([L2201](../../src/core.psm1#L2201), [L2249](../../src/core.psm1#L2249)), with Task Scheduler `ExecutionTimeLimit = 'PT2H'` ([L2239](../../src/core.psm1#L2239)). *(Note: [docs/architecture.md](../../docs/architecture.md#L294) states "2 h limit" for polling — minor doc drift.)*
- **Hermes git fetch stalls & partial-clone poisoning:** Fresh Hermes installs now use blobless clones (`git clone --filter=blob:none`), and legacy `--depth 1` checkouts now have internal git timeouts (`900 s` unshallow + `300 s` fetch in `hermes_cli/gitlock.py` and `update_cmd.py`). Two real risks remain:
  1. Worst-case silent stall is still **20 minutes** with `--quiet` (`#131270`).
  2. Verified in `hermes_cli/gitlock.py` (L799–802) and `#159011`: `git fetch --unshallow --filter=blob:none` writes `remote.origin.promisor` / `partialclonefilter` into `.git/config` *before* network transfer; if the fetch times out or fails, there is no rollback, permanently leaving a broken partial clone.
- **Claude Code & Antigravity hangs/errors:**
  - Claude Code has open Windows reports of silent indefinite hangs on Windows 10 (`#91881`), pre-AVX CPUs (`#102912`), and Windows Server 2022 (`#100969`).
  - Antigravity CLI fetches its release manifest from a raw Cloud Run host (`*.us-central1.run.app`), which endpoint AV / TLS inspection sometimes blocks (`#1292`, `#409`). Its background updater also spawns `agy --version` without `CREATE_NO_WINDOW`, occasionally flashing a console window (`#942`, `#1866`), and stale `%USERPROFILE%\.gemini\antigravity-cli\updater\update.lock` files block updates until removed.

#### File-in-Use Locking While Running

`my-win-kit` skips `Get-InUseResult` for `'script'` and `'npm'` packages ([src/core.psm1](../../src/core.psm1#L3460) checks `winget`, `msstore`, and `winget-upgrade`, and [L3647](../../src/core.psm1#L3647) checks `direct`).
- **`claude update` and `agy update` (generally safe while open):** Because Windows NTFS allows **renaming** a running `.exe`, both native updaters move the live binary aside (`claude.exe.old.<ts>.<pid>` / `agy.exe.<ts>.old`) and place the new binary at the original path. Running sessions continue on the `.old` image and pick up the update on restart. Known caveats remain: interrupted swaps without rollback in older builds (`claude-code#111067`, `#105554`, fixed in recent releases per changelog), concurrent Claude sessions downloading simultaneously (`#79942`), and `agy` `update.lock` collisions.
- **`hermes update` (unsafe while open):** Updating an active Hermes venv hits `WinError 32` on loaded `.pyd`/`.exe` files (`#79561`, `#91229`), exits `1` when venv holders are detected, and force-stops the Windows gateway *before* confirming an update exists (`#135184`, `#149597`).

#### Smart App Control (SAC)

- **Hermes CLI:** `install.ps1`, `hermes.exe`, bundled `python-build-standalone` `.pyd` files, and `llama-server.exe` are **unsigned** and actively blocked by Windows 11 SAC / WDAC (`WinError 4551`; issues `#55004`, `#72310`, `#154847`, `#159730`). `my-win-kit` correctly marks Hermes `"Unsigned": true` ([config/catalog.json](../../config/catalog.json#L77)) and pre-blocks it when SAC is enforcing ([src/core.psm1](../../src/core.psm1#L3457-L3459)).
- **Two `my-win-kit` SAC bugs:**
  1. If Hermes is already installed on a PC where SAC is enforcing, `Get-KitCatalogUpdateSet` ([src/core.psm1](../../src/core.psm1#L2887)) still unconditionally queues Hermes into `$plan.Run` → `Invoke-KitPackage` returns `'blocked'` → `Get-KitAutoExitCode` ([L3371](../../src/core.psm1#L3371)) returns **`2` on every `/auto` run forever**.
  2. In the `'script'` error handler ([src/core.psm1](../../src/core.psm1#L3615)), `Test-KitAppControlBlock -Out @($script:LastFailLine)` checks **only the single last matched error line**, not the full command output. If any later line (e.g., `"Update failed"`) overwrites `$script:LastFailLine`, a SAC block is misreported as `'failed'` instead of `'blocked'`.

#### Additional Engine Bugs Affecting Script CLIs

- **Fresh `irm | iex` exit-code swallow ([src/core.psm1](../../src/core.psm1#L1198-L1203), [L3622-L3626](../../src/core.psm1#L3622-L3626)):** `Get-KitRemoteScriptArgs` runs `powershell.exe -Command "...; irm '$Url' | iex"` without appending `; exit $LASTEXITCODE`. Both Hermes `install.ps1` and Antigravity `install.ps1` intentionally set `$global:LASTEXITCODE = 1; return` instead of `exit 1` under `iex`, so `powershell.exe` exits **`0`**, and `my-win-kit` can report a failed fresh install as `'installed'`.
- **Empty post-update version misreports `'updated'` ([src/core.psm1](../../src/core.psm1#L3622-L3624)):** On exit `0`, `$st` defaults to `'updated'` and flips to `'current'` only when `$to` is non-empty and equals `$from`. If `Get-KitToolVersion` returns empty (probe timeout or broken swap that deleted `claude.exe`), the kit falsely reports `'updated'`.
- **Claude Code loader vs. catalog detection mismatch ([src/core.psm1](../../src/core.psm1#L2742-L2749) vs. [L633-L638](../../src/core.psm1#L633-L638)):** `Test-KitClaudeCode` checks `%USERPROFILE%\.local\bin\claude.exe` *or* `claude.exe` on `PATH` (so it recognizes a WinGet install), while `Get-KitInstalled` checks *only* `%USERPROFILE%\.local\bin\claude.exe`. A WinGet-installed Claude Code is therefore treated as "installed" by the loader but "missing" by the menus, allowing Install apps to run `install.ps1` and create a conflicting dual install.

---

### 3.2 Package-Manager CLIs (`codex`, `kilocode`, `gh`, `uv`, `oh-my-posh`)

#### Why Mixing Native Self-Updaters with `winget` / MSIX / `npm` Breaks Things

Every package manager owns a specific install root, shim directory, and version database:
- **WinGet portable:** `%LOCALAPPDATA%\Microsoft\WinGet\Packages\<Id>\` + symlinks in `%LOCALAPPDATA%\Microsoft\WinGet\Links\` + ARP `DisplayVersion` registry entry.
- **WinGet MSIX:** Immutable `%ProgramFiles%\WindowsApps\<PackageFullName>\` (TrustedInstaller ACLs) + App Execution Aliases in `%LOCALAPPDATA%\Microsoft\WindowsApps\`.
- **WinGet MSI (WiX):** `%ProgramFiles%\<App>\` + Windows Installer `ProductCode` / ARP entry.
- **npm globals:** `%APPDATA%\npm\` + `node_modules\`.

Running a tool's built-in updater against a package-manager install causes concrete failures across every one of these five tools:

1. **`uv` (`astral-sh.uv`, WinGet portable zip):**
   - `uv self update` is explicitly restricted to standalone `cargo-dist` script installs. In live `crates/uv/src/commands/self_update.rs` (L92–143), `axoupdater` checks `%LOCALAPPDATA%\uv\uv-receipt.json` and verifies that the receipt matches the running executable. On a WinGet install (no receipt, or different path), `uv self update` **aborts with non-zero `ExitStatus::Error`**.
   - Keeping `uv` itself on `winget` while running `uv tool upgrade --all` for Python CLI tools *managed by* `uv` (as `my-win-kit` already does via `uv-all`) is the exact design Astral intends.
2. **`oh-my-posh` (`JanDeDobbeleer.OhMyPosh`, WinGet MSIX):**
   - Live `src/cli/upgrade.go` (L40–46) checks `GetCurrentPackageFamilyName`. When installed as MSIX (WinGet or Store), `oh-my-posh upgrade` prints `upgrade is not supported when installed as a MSIX package` and **returns exit code `0`** — silently fooling exit-code-only automation. Even without that check, `%ProgramFiles%\WindowsApps\` is read-only. (Standalone non-MSIX installs have a second silent exit-`0` trap on major-version upgrades unless `--force` is passed, L121–126.)
3. **`gh` (`GitHub.cli`, WinGet WiX `.msi`):**
   - Deliberately ships **no self-updater** (`cli/cli#166` open). Only a passive 24-hour TTY notifier exists. `gh extension upgrade --all` updates extensions, never `gh`. Always update via `winget`.
4. **`codex` (`OpenAI.Codex`, WinGet portable zip):**
   - Officially published by OpenAI's own release pipeline (`komac v2.16.0`) with same-day version parity (`0.173.0`) against GitHub and npm.
   - Live `codex-rs/install-context/src/lib.rs` (L291–307) and `codex-rs/tui/src/update_action.rs` (L31–44) confirm `codex update` has **no WinGet branch**: it classifies WinGet installs as `InstallMethod::Other` and aborts non-zero (`Could not detect the Codex installation method`).
   - Note: OpenAI also ships an Authenticode-signed standalone `install.ps1` (supports `$env:CODEX_NON_INTERACTIVE=1`, uses versioned release dirs + directory junction swap to avoid file locks, though bare `tar -xzf` fails if Git's `usr\bin\tar.exe` precedes `System32\tar.exe`, `#46738`). Staying on official WinGet `OpenAI.Codex` avoids that bug and keeps standard WinGet inventory; just note fresh install requires admin if `Microsoft.VCRedist.2015+` is not yet installed, and `codex.exe` must be closed during upgrades.
5. **`kilocode` (`@kilocode/cli`, official npm global):**
   - `@kilocode/cli` on npm is the only official Windows channel (`KiloCode.Kilo` on WinGet is community-maintained via `YamlCreate.ps1 Dumplings Mod`).
   - Live `packages/opencode/src/cli/cmd/upgrade.ts` (L30–75) and `src/installation/index.ts` (L28, L187–247) prove `kilo upgrade` is **unsuitable for automation**: it has no WinGet method, hangs on an interactive `prompts.select("Install anyways?")` with no `--yes` flag when method detection fails, catches upgrade exceptions and **exits `0`**, and for npm simply shells out to `npm install -g @kilocode/cli@<target>`.
   - **npm nuance (`npm install -g <pkg>@latest` vs. `npm update -g`):** Official `npm-update` docs confirm that globally installed packages have no `package.json` range, so `npm update -g` treats `wanted` as `latest` and **downgrades any global package currently newer than `latest`** (e.g., prereleases). Targeting a specific package with `npm install -g @kilocode/cli@latest` is safer and matches `my-win-kit`'s `npm-global` runner ([src/core.psm1](../../src/core.psm1#L3255)).
   - **Current `my-win-kit` `Method: 'npm'` gaps ([src/core.psm1](../../src/core.psm1#L3685-L3696)):** runs `npm install -g @kilocode/cli` (omitting `@latest`), lacks `NoAdmin: true` in [config/catalog.json](../../config/catalog.json#L71), always returns `'updated'` with `To = ''` (never `'current'`), omits `Get-KitFailLine` on failure, and has no timeout.

#### Minor WinGet Upgrade Consistency Note

In `Invoke-KitPackage` ([src/core.psm1](../../src/core.psm1#L3469), [L928](../../src/core.psm1#L928)), `Method: 'winget'` runs `winget install --id <Ref> --exact ...` even when `$isInst` is `$true` (while [src/tui-spectre.ps1](../../src/tui-spectre.ps1#L945) labels Codex's action as `'winget upgrade'`). Switching already-installed WinGet packages to `winget upgrade --id <Ref> --exact` aligns with Microsoft's documented upgrade path — particularly for MSIX (`OhMyPosh`, `PowerShell 7.7+`) and portable packages (`Codex`, `uv`) — and matches the UI label.

---

## 4. Actionable Recommendations for `my-win-kit`

Ranked by risk reduction and verified directly against the codebase and upstream sources.

### High Priority (Concrete Fixes)

1. **Add `"NoAdmin": true` to `Antigravity CLI` (Id 57), `Hermes CLI` (Id 56), and `KiloCode CLI` (Id 47) — paired with a headless fallback and Hermes `-NonInteractive`.**
   - *Files:* [config/catalog.json](../../config/catalog.json#L71), [L76-L77](../../config/catalog.json#L76-L77); [src/core.psm1](../../src/core.psm1#L1201), [L2272-L2277](../../src/core.psm1#L2272-L2277).
   - *Why:* Stops elevated kit runs from corrupting `%LOCALAPPDATA%\agy\bin`, `%LOCALAPPDATA%\hermes`, and `%APPDATA%\npm` ACLs.
   - *Required companions:*
     - Add the same `Started = $false` fallback in `Invoke-KitChild` that `Install-KitClaudeCode` ([L2770-L2773](../../src/core.psm1#L2770-L2773)) already uses, so headless/non-Explorer elevated `/auto` runs do not fail all `NoAdmin` tools.
     - Support passing script arguments (e.g., `-NonInteractive` via scriptblock) for Hermes fresh installs so de-elevated `conhost --headless` cannot enter interactive `hermes setup`.

2. **Change Hermes `Update` to `"hermes update --yes"` and add a bounded `-TimeoutSec` to `Invoke-KitCommandLine` / `Invoke-KitChild`.**
   - *Files:* [config/catalog.json](../../config/catalog.json#L77); [src/core.psm1](../../src/core.psm1#L1246-L1261), [L2272-L2277](../../src/core.psm1#L2272-L2277).
   - *Why:* `--yes` guarantees non-interactive execution in every runner; a finite timeout (e.g., 600 s default, configurable) ensures a stalled `hermes update` or hung `claude` binary kills its process tree instead of wedging `/auto` indefinitely.

3. **Do NOT blindly flip `"SelfUpdates": true` on `Claude Code CLI` or `Antigravity CLI` — keep native `update` in Update AI tools, and fix bulk-update planning explicitly if you want them skipped.**
   - *Files:* [src/core.psm1](../../src/core.psm1#L2877-L2889), [L2951-L2952](../../src/core.psm1#L2951-L2952); [src/tui-spectre.ps1](../../src/tui-spectre.ps1#L1007), [L1040](../../src/tui-spectre.ps1#L1040).
   - *Why:* Both `claude` and `agy` already auto-update in the background. Today, because `Get-KitCatalogUpdateSet` ([L2887](../../src/core.psm1#L2887)) unconditionally queues every installed `script`+`Update` tool, **every PC with Claude Code installed can never reach `"Everything is up to date"` in Update everything**. Simply setting `"SelfUpdates": true` on Ids 46/57 *without* changing `Get-KitCatalogUpdateSet` still puts them in `$plan.SelfUpdating` on every run, keeping the same broken empty-state UX.
   - *Two clean options:*
     - **Option A (recommended if you want Update everything + `/auto` to force fresh AI CLIs immediately):** Keep `SelfUpdates: false` on `claude`/`agy`, and keep `claude update` / `agy update` running (fast no-op when current). Accept that Update everything always shows "own updater" rows when those tools are installed.
     - **Option B (recommended if you want clean "Everything is up to date" and rely on background auto-updates):** Mark `claude` and `agy` with `"SelfUpdates": true` **and** update `Get-KitCatalogUpdateSet` to skip `SelfUpdates` `script` tools (they remain updatable on demand in `Update AI tools`, which ignores `SelfUpdates` at [L3387](../../src/core.psm1#L3387)).

4. **Harden `'script'` and `'npm'` result & error handling in `src/core.psm1`.**
   - Append `; exit $LASTEXITCODE` in `Get-KitRemoteScriptArgs` ([L1201](../../src/core.psm1#L1201)) and verify post-install `Exe`/`Detect` presence so vendor `return`-guarded failures never report `'installed'`.
   - When post-update `Get-KitToolVersion` (`$to`) returns empty ([L3622-L3624](../../src/core.psm1#L3622-L3624)), verify the binary still exists and avoid falsely reporting `'updated'`.
   - Pass full captured output (not only `$script:LastFailLine`) to `Test-KitAppControlBlock` ([L3615](../../src/core.psm1#L3615)).
   - Align `Method: 'npm'` ([L3685-L3696](../../src/core.psm1#L3685-L3696)) with `npm-global` ([L3255](../../src/core.psm1#L3255)): use `"$($p.Ref)@latest"`, check version before/after to distinguish `'current'` vs. `'updated'`, and extract `$script:LastFailLine` on failure.

### Follow-Up / Polish

5. **Prevent permanent `/auto` exit `2` for SAC-blocked installed tools and close minor drift:**
   - Skip or separate `Unsigned` tools in `Get-KitAutoPlan` / `Get-KitCatalogUpdateSet` when `Test-KitSmartAppControl` is enforcing, so an installed Hermes CLI does not make every `/auto` run exit `2`.
   - Align Claude Code detection between `Test-KitClaudeCode` ([L2742-L2749](../../src/core.psm1#L2742-L2749)) and `Get-KitInstalled` ([L633-L638](../../src/core.psm1#L633-L638)) so a WinGet-installed `claude.exe` is not overwritten by a competing native install.
   - Switch already-installed `winget` packages in `Invoke-KitPackage` ([L3469](../../src/core.psm1#L3469), [L928](../../src/core.psm1#L928)) to `winget upgrade --id <Ref> --exact`, and fix doc/comment drift in [docs/architecture.md](../../docs/architecture.md#L294) (1 h poll timeout vs. 2 h task limit) and [src/core.psm1](../../src/core.psm1#L3411) (`$Mode` docstring).

---

## 5. Disagreements, Unverified Items, and Rejected Claims

### Unverified / Conflicting Items
- **`agy update` exit codes:** Official Antigravity CLI docs (`cli/reference.md`, `cli/troubleshooting.md`) do not specify exit codes for "updated" vs. "already up to date", and `agy update` was not invoked live during research to avoid mutating the active CLI. Relying on before/after `agy --version` comparison (already done in [src/core.psm1](../../src/core.psm1#L3622-L3624)) mitigates this completely.
- **Claude Code `DISABLE_AUTOUPDATER` ignored (`#112856`):** One open GitHub issue claims the auto-updater ignores `DISABLE_AUTOUPDATER`, contradicting official `setup.md` and `env-vars.md`. Treat as unverified (single report bundled with unrelated complaints).
- **Untested live execution paths in `my-win-kit` ([docs/STATUS.md](../../docs/STATUS.md)):** Real-PC runs of the `NoAdmin` scheduled-task runner for Claude Code, fresh-PC loader essentials install, and live execution of the v2.8.7 `uv-all` / package-manager sweep have not yet been executed outside dry-run/simulation tests.

### Claims Rejected or Corrected During Fact-Checking
- **Rejected — "`@kilocode/cli-windows-arm64` is missing on npm (`E404`), breaking Windows ARM64"** (`Kilo-Org/kilocode#14769`): Live npm registry check returns HTTP 200 (`version 7.8.40`), listed in `@kilocode/cli@7.8.40`'s `optionalDependencies`. The open GitHub issue is stale.
- **Rejected — "`claude.ai/install.ps1` installs `win32-x64` on Windows ARM64"** (`anthropics/claude-code#106716`): Live `install.ps1` (L21–25) checks `$env:PROCESSOR_ARCHITECTURE -eq "ARM64"` and selects `win32-arm64` on native ARM64 PowerShell. *(Narrow edge case: it does not check `PROCESSOR_ARCHITEW6432`, so invoking from x64-emulated PowerShell on ARM64 still picks `win32-x64`.)*
- **Rejected — "`OpenAI.Codex` WinGet manifests lag behind npm/GitHub after `@oai-fork-bot` stopped"** (`openai/codex#46164`, `#62433`): `#46164` was closed 2026-10-01 and `#62433` is about the Codex Desktop app. Live `OpenAI.Codex` (`0.173.0`, automated by OpenAI's `komac` release workflow) has exact same-day parity with GitHub and npm.
- **Rejected — "Codex `install.ps1` crashes on PowerShell 5.1 / Windows 10 `OSArchitecture`"** (`openai/codex#19559`): Verified directly on Windows PowerShell 5.1 (.NET 4.8) — `[RuntimeInformation]::OSArchitecture` succeeds cleanly; it only fails on unpatched machines below .NET Framework 4.7.1.
- **Rejected — "Per-user tools in `my-win-kit` already de-elevate via `NoAdmin`":** False for 3 of the 4 per-user CLI tools (`Antigravity CLI`, `Hermes CLI`, and `KiloCode CLI` all lack `NoAdmin: true`).
- **Corrected nuance — "No WinGet package exists for `agy`":** No *official* WinGet package exists, but a community-maintained `Google.AntigravityCLI` (`YamlCreate.ps1 Dumplings Mod`, `1.5.22`) does exist on WinGet — confirming `#1057` collision risk and reinforcing why `my-win-kit` must stay on the official script.

---

## 6. Sources

### `my-win-kit` Repository Files
- [config/catalog.json](../../config/catalog.json#L57-L78) — DEV group and CLI tool definitions (audited CLI Ids 39, 42, 43, 46, 47, 54, 56, 57)
- [src/core.psm1](../../src/core.psm1#L534-L748) — Detection (`Get-KitInstalled`, `Get-KitToolVersion`), Smart App Control checks, WinGet outcomes, fail-line extraction
- [src/core.psm1](../../src/core.psm1#L918-L1261) — WinGet args, `Get-KitUpdates`, `Invoke-KitProcess`, `Get-KitRemoteScriptArgs`, `Invoke-KitRemoteScript`, `Invoke-KitCommandLine`
- [src/core.psm1](../../src/core.psm1#L2033-L2277) — `Get-KitDetect` (Hermes/CTT/WSL), `Test-KitDeElevate`, `Invoke-KitDeElevated`, `Invoke-KitChild`
- [src/core.psm1](../../src/core.psm1#L2742-L3736) — `Test-KitClaudeCode`, `Install-KitClaudeCode`, `Get-KitCatalogUpdateSet`, `Get-KitUpdateAllPlan`, `Get-KitManagerUpdates`, `Get-KitAutoPlan`, `Get-KitAutoExitCode`, `Get-KitAiUpdateSet`, `Invoke-KitPackage`
- [install.ps1](../../install.ps1#L902-L1039) — Loader essentials (`Claude Code CLI`, PowerShell 7, Windows Terminal) and `/auto` entry
- [src/tui-spectre.ps1](../../src/tui-spectre.ps1#L840-L1085) — `Show-Install`, `Show-UpdateAI`, `Show-UpdateAll`
- [src/tui-classic.ps1](../../src/tui-classic.ps1#L191-L353) — Classic menu runs and `-Auto` flow
- [docs/STATUS.md](../../docs/STATUS.md) — Open bugs and real-PC validation backlog
- [docs/architecture.md](../../docs/architecture.md#L294) — De-elevation polling architecture note

### Claude Code CLI
- Official setup & update docs: https://code.claude.com/docs/en/setup.md
- Install troubleshooting: https://code.claude.com/docs/en/troubleshoot-install.md
- CLI reference & env vars: https://code.claude.com/docs/en/cli-reference.md, https://code.claude.com/docs/en/env-vars.md
- Changelog: https://code.claude.com/docs/en/changelog.md
- Live installer script (read-only inspection): https://claude.ai/install.ps1
- Official WinGet manifest: https://github.com/microsoft/winget-pkgs/blob/master/manifests/a/Anthropic/ClaudeCode/2.1.334/Anthropic.ClaudeCode.installer.yaml
- GitHub issues: https://github.com/anthropics/claude-code/issues/111067, https://github.com/anthropics/claude-code/issues/105554, https://github.com/anthropics/claude-code/issues/106716, https://github.com/anthropics/claude-code/issues/103963, https://github.com/anthropics/claude-code/issues/108263, https://github.com/anthropics/claude-code/issues/79942, https://github.com/anthropics/claude-code/issues/91881, https://github.com/anthropics/claude-code/issues/102912, https://github.com/anthropics/claude-code/issues/100969, https://github.com/anthropics/claude-code/issues/112856

### Antigravity CLI (`agy`)
- Getting started, CLI reference, troubleshooting, changelog: https://antigravity.google/docs/getting-started.md, https://antigravity.google/docs/cli/reference.md, https://antigravity.google/docs/cli/troubleshooting.md, https://antigravity.google/docs/changelog.md
- Live installer script (read-only inspection): https://antigravity.google/cli/install.ps1
- GitHub issues & forum: https://github.com/google-antigravity/antigravity-cli/issues/1292, https://github.com/google-antigravity/antigravity-cli/issues/409, https://github.com/google-antigravity/antigravity-cli/issues/1057, https://github.com/google-antigravity/antigravity-cli/issues/1046, https://github.com/google-antigravity/antigravity-cli/issues/942, https://github.com/google-antigravity/antigravity-cli/issues/1866, https://discuss.ai.google.dev/t/antigravity-cli-auto-updater-fails-to-fetch-windows-release-manifest-manifests-windows-amd64-json-couldnt-load-this-view/198406

### Hermes CLI
- Installation & updating docs: https://hermes-agent.nousresearch.com/docs/getting-started/installation, https://hermes-agent.nousresearch.com/docs/getting-started/updating
- Live installer script (read-only inspection): https://hermes-agent.nousresearch.com/install.ps1
- Source files: https://github.com/NousResearch/hermes-agent/blob/main/hermes_cli/subcommands/update.py, https://github.com/NousResearch/hermes-agent/blob/main/hermes_cli/gitlock.py, https://github.com/NousResearch/hermes-agent/blob/main/hermes_cli/update_windows_acl.py
- GitHub issues: https://github.com/NousResearch/hermes-agent/issues/125437, https://github.com/NousResearch/hermes-agent/issues/131270, https://github.com/NousResearch/hermes-agent/issues/139870, https://github.com/NousResearch/hermes-agent/issues/159011, https://github.com/NousResearch/hermes-agent/issues/135184, https://github.com/NousResearch/hermes-agent/issues/149597, https://github.com/NousResearch/hermes-agent/issues/79561, https://github.com/NousResearch/hermes-agent/issues/91229, https://github.com/NousResearch/hermes-agent/issues/55004, https://github.com/NousResearch/hermes-agent/issues/72310, https://github.com/NousResearch/hermes-agent/issues/154847, https://github.com/NousResearch/hermes-agent/issues/159730, https://github.com/NousResearch/hermes-agent/issues/150458

### Codex CLI & KiloCode CLI
- Codex README, source & WinGet manifest: https://github.com/openai/codex/blob/main/README.md, https://github.com/openai/codex/blob/main/codex-rs/install-context/src/lib.rs, https://github.com/openai/codex/blob/main/codex-rs/tui/src/update_action.rs, https://github.com/microsoft/winget-pkgs/blob/master/manifests/o/OpenAI/Codex/0.173.0/OpenAI.Codex.installer.yaml
- Codex GitHub issues: https://github.com/openai/codex/issues/19559, https://github.com/openai/codex/issues/23320, https://github.com/openai/codex/issues/46164, https://github.com/openai/codex/issues/46738, https://github.com/openai/codex/issues/62433, https://github.com/openai/codex/issues/64689
- KiloCode docs, source & community WinGet manifest: https://github.com/Kilo-Org/kilocode/blob/main/packages/kilo-docs/pages/code-with-ai/platforms/cli.md, https://github.com/Kilo-Org/kilocode/blob/main/packages/opencode/src/cli/cmd/upgrade.ts, https://github.com/Kilo-Org/kilocode/blob/main/packages/opencode/src/installation/index.ts, https://github.com/microsoft/winget-pkgs/blob/master/manifests/k/KiloCode/Kilo/7.8.40/KiloCode.Kilo.installer.yaml
- KiloCode GitHub issue & npm registry verification: https://github.com/Kilo-Org/kilocode/issues/14769, https://registry.npmjs.org/@kilocode/cli-windows-arm64/latest

### General CLIs & Package-Manager Mechanics (`uv`, `oh-my-posh`, `gh`, WinGet, MSIX, npm)
- Astral `uv` docs & source: https://docs.astral.sh/uv/getting-started/installation/#upgrading-uv, https://docs.astral.sh/uv/reference/installer/, https://github.com/astral-sh/uv/blob/main/crates/uv/src/commands/self_update.rs, https://github.com/astral-sh/uv/blob/main/crates/uv/Cargo.toml
- Oh My Posh docs & source: https://ohmyposh.dev/docs/installation/windows, https://github.com/JanDeDobbeleer/oh-my-posh/blob/main/src/cli/upgrade.go, https://github.com/JanDeDobbeleer/oh-my-posh/blob/main/src/cli/upgrade/install.go, https://github.com/JanDeDobbeleer/oh-my-posh/blob/main/src/cli/upgrade/install_windows.go
- GitHub CLI (`gh`) docs & self-update issue: https://github.com/cli/cli/blob/trunk/docs/install_windows.md, https://github.com/cli/cli/issues/166, https://github.com/cli/cli/blob/trunk/internal/update/update.go
- Microsoft WinGet & MSIX docs/specs: https://learn.microsoft.com/en-us/windows/package-manager/winget/upgrade, https://learn.microsoft.com/en-us/windows/package-manager/winget/pin, https://learn.microsoft.com/en-us/windows/msix/overview, https://github.com/microsoft/winget-cli/blob/master/doc/specs/%23182%20-%20Support%20for%20installation%20of%20portable%20standalone%20apps.md, https://github.com/microsoft/winget-cli/blob/master/doc/specs/%23980%20-%20Apps%20and%20Features%20entries%20version%20mapping.md
- npm `npm-update` docs: https://docs.npmjs.com/cli/v10/commands/npm-update
