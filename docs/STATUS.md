# Status: where the kit is

> **Owns:** every volatile fact (counts, dates, last merge, open bugs, what's next). Other docs link here.
> _Last updated: 2026-12-21._

## ▶ Resume here (current focus)

_A new session can start from this line, no handover needed._

- **2026-12-21 (memory guard, on main since 2026-12-22, no KitVersion bump):** `tools/memory-guard.ps1` + config + `register-memory-guard.ps1`, installed and running on the Lenovo. See architecture.md "Memory guard". Open: `tools/reap-orphans.ps1` fails under Windows PowerShell 5.1 with `-File` (`$PSScriptRoot` in a parameter default); its task uses pwsh, where it works.
- **2026-12-07 (branch `terminal-machine-override`, v2.8.9, NOT merged, waiting for Daniel's go):** per-machine Windows Terminal layout via `machines` in `config/terminal.json` (hardware hash match; first entry = Daniel's Lenovo 21SR007EUS: Agent Julia + Agent Bernard on top, default Agent Julia). Tests green (lint 5.1 + 7, test-core, smoke-tui; test-config passes with a clean `PSModulePath`, see Open item 2). Dry run on a copy of this PC's real settings.json: nothing to change. Merging to `main` reaches every PC.
- **2026-12-05 (orphan reaper, uncommitted, no KitVersion bump):** new `tools/reap-orphans.ps1` + `tools/reaper.config.json` + `tools/register-reaper.ps1`. Task "my-win-kit - orphan reaper" (daily 04:30 + at logon, hidden) and a Claude Code `SessionEnd` hook in `~/.claude/settings.json` (`schtasks /run`) run it with `-Apply`. Tested dry run + real kill of a dummy `nohup python -m http.server`. See architecture.md "Orphan reaper". Not yet through CI lint on a branch.
- **Kit v2.8.8 is live (2026-12-02):** Merged `fix/cli-updates` into `main` with Daniel's go ("merge and close the session"); all lint and test suites green on PowerShell 7 and 5.1. Fixed all CLI update bugs from `docs/research/cli-tool-updates-2026-12-02.md`: added `NoAdmin: true` to Antigravity CLI (57), Hermes CLI (56), and KiloCode CLI (47) + `Invoke-KitChild` headless/same-account fallback; changed Hermes to `hermes update --yes` + `ScriptArgs: "-NonInteractive"` + 600 s timeouts on CLI/script/npm runs; hardened `script` (`$global:LASTEXITCODE` propagation, `Test-KitPackagePresent` check, unreadable version -> `done`, full-output SAC check) and `npm` (`@latest`, version diff, `Get-KitFailLine`, SAC check); skipped SAC-blocked `Unsigned` tools in Update everything / `/auto` (no permanent exit `2`); added `Detect: "claude"` (46) to match loader detection; switched installed `winget`/`msstore` updates to `winget upgrade` (with install fallback on unmatched ARP/Appx). See CHANGELOG.
- **2026-12-02 (config + research):** Replaced RealVNC Viewer (Id 21 → `Removed`) with **TigerVNC** (Id 64, `TigerVNC.TigerVNC`, on), added **NoMachine** (Id 65, `NoMachine.NoMachine`, off) in Remote access, renamed Id 56 to **Hermes CLI** (next free Id = 66). Saved deep CLI update research in `docs/research/cli-tool-updates-2026-12-02.md`.
- **Next (agreed order, 2026-11-27):** 1. Daniel runs `install-online.cmd` on the main PC (Start menu + Desktop icon)
  and a real Update everything. 2. Fix Open item 2 (self-update unzip fails under an inherited pwsh `PSModulePath`:
  use `[IO.Compression.ZipFile]` instead of `Expand-Archive`); more urgent now that updates are automatic. 3. Tailnet
  setup for real on a second PC. 4. v2.9 (close-and-retry for blocked + update at next sign-in). 5. Delete merged
  branches and leftover `.claude/worktrees`. Open question for Daniel: delete the old kit files in
  `OneDrive\[98] Shortcuts` once every PC has run the online installer?
- **Kit v2.8.7 is live:** PR #11 merged into `main` (ed3d0a6) on 2026-11-27 with Daniel's go ("merge 11"); CI green on both jobs (after a smoke-tui fix: the pick screen jumps to End so the package groups show on any PC). Daniel: "can you include
  update all from windows store that is installed as well as pip npx and other packages". Update everything (and
  `/auto`) now also covers the Microsoft Store (update scan, as admin), npm globals, pip itself, pipx, uv,
  PowerShell Gallery modules, dotnet tools, Scoop, Chocolatey and rustup; single pip packages are listed unticked.
  Read-only listing on the main PC: Store scan, 1 npm package, uv tools, pip in Python 3.14 and 3.13, PowerShell 7
  and 5.1 modules ticked; 47 pip packages unticked. Listing time: ~4.5 s warm (38 s cold: pip fetching its index).
  Not run for real yet. See CHANGELOG.
- **Kit v2.8.6 is live (Tailnet setup):** PR #10 merged into `main` on 2026-11-26 (CI green) with Daniel's go ("merge both");
  version raised from 2.8.4 to 2.8.6 so it lands above PR #9. New **Tailnet setup** (catalogue Id 63, Remote access,
  off) + `config/tailnet.json`. Daniel: "add to the kit script that will setup the machine to work in my tailnet";
  his choices: SSH/RDP from the tailnet only, trust this PC's 3 public SSH keys. Tested with stubbed cmdlets and a
  read-only dry run on the main PC (it would limit the SSH, RDP and ping rules to the tailnet; the rest already
  holds). Not yet run for real on any PC. See CHANGELOG.
- **Kit v2.8.5 is live:** PR #9 merged into `main` (551c11b) on 2026-11-26 with Daniel's go ("merge both"). No more
  OneDrive publish: `tools/publish.ps1` and `.githooks/` are gone (this clone's `core.hooksPath` unset); the
  Terminal *my-win-kit* profile runs `%LOCALAPPDATA%\my-win-kit\launch.ps1` (kept current by the loader at every
  start); `install-online.cmd` is in the repo as the front door. The old OneDrive copies are left in place
  (Daniel's call whether to delete them).
- **Kit v2.8.3 is live:** PR #8 merged into `main` (6190c65) on 2026-11-26 with Daniel's go ("merge"); CI green on both jobs; the post-merge publish copied 4 files to OneDrive. USB stick folder (Desktop `my-win-kit-usb`: online installer `.cmd` + v2.8.2 zip) made for Daniel.
  Daniel: "i want instaler to add menu start icon and desktop icon also have uninstaller in the menu ... script link
  does [need the icon] and build one from scratch". The online install now adds a Start menu folder (my-win-kit +
  Uninstall my-win-kit), a Desktop shortcut and a Settings > Apps entry, per user; new icon drawn by
  `tools/build-icon.ps1`. Not yet run for real on a PC (tested in scratch folders only). See CHANGELOG.
- **Kit v2.8.2 is live:** PR #7 merged into `main` (f252f62) on 2026-11-26 with Daniel's go ("merge"); CI green on both jobs; the post-merge publish copied 3 files to OneDrive. The loader updates the kit to
  the newest GitHub version at every start without asking (was a Y/n question). `-NoUpdate` skips it. PCs still on
  v2.8.1 ask one last time. Also fixes the `irm | iex` one-liner (broken by a BOM in `install.ps1`). See CHANGELOG.
- **Kit v2.8.1 is live:** PR #6 merged into `main` (72b7f06) on 2026-11-26 with Daniel's go ("merge"); CI green on both jobs; the post-merge publish copied 2 files to OneDrive. Fixes "Update everything" hanging on
  "Checking what's installed" on a laptop: `hermes --version` ran a git fetch that never finished, and
  `Invoke-KitProcess` had no time limit (see CHANGELOG). Now: Hermes's version is read from its package metadata
  (`Detect: hermes`) and scans/probes have time limits. Confirmed working on that laptop 2026-11-26 (Daniel: "it is working now").
  - **Laptop cleaned 2026-11-26** (Daniel: "clean stacy"): the hung `hermes --version` scans and their `git fetch`
    processes ended, 8 leftover `tmp_pack_*` files (2.55 GB) deleted from Hermes's `.git\objects\pack`; its real
    packs untouched. Open question: `hermes update` on that shallow clone may be just as slow (same full fetch); not checked yet.
  - `tools/test-config.ps1` has 4 failures (self-update / `irm | iex` checks) when started from a pwsh-based shell:
    the cause is Open item 2 (pwsh's `PSModulePath` inherited into 5.1 breaks `Expand-Archive`). With a clean
    module path (`env -u PSModulePath powershell -File tools/test-config.ps1` from Git Bash) all pass (checked 2026-11-26).
- **Session paused 2026-11-26 (Daniel: "commit and push and close this session").** `main` = kit v2.8.0, published;
  no open PRs. Open threads, in Daniel's order:
  1. **Git on the main PC is still 2.55.0.5.** The upgrade to 2.56.1 is blocked because Git for Windows refuses to
     install while any `bash.exe`/`sleep.exe` from Git's folder runs, and every Claude Code session runs its shell
     commands through Git Bash (the installer log names the PIDs; with `/SUPPRESSMSGBOXES` it auto-cancels, exit 1).
     Fix by hand: let other Claude Code sessions go idle, then `winget upgrade --id Git.Git --exact` from a plain
     PowerShell window.
  2. **Proposed v2.9 (not started, waiting for "do v2.9"):** for a `blocked` (in use) result, list the processes,
     mark leftovers whose parent is gone, and offer "close these and retry" after an on-screen confirmation; plus
     "update at next sign-in" (one-off scheduled task, runs before Claude Code starts), the dependable fix for Git.
  3. **Smart App Control:** Daniel chose to turn it off on the main PC so Hermes can run (manual step in Windows
     Security, then a restart; on many builds it can't be turned back on without a reset). The kit already reports
     SAC refusals as `blocked by Smart App Control`.
  4. **Package research (2026-11-26)** is saved locally, not in the public repo (it holds PC-specific details):
     `.local/research/package-audit-2026-11-26.md` (git-ignored). Its fixes shipped in v2.8.0; its "not done"
     list is in Open items. A sanitized public copy was offered ("publish research"), not requested yet.
- **Kit v2.8.0 is live:** PR #5 merged into `main` (1bdf12e) on 2026-11-26 with Daniel's go ("merge 5"); the post-merge publish copied 6 files to OneDrive. Daniel: "do v2.8" (the 2026-11-26
  package check) plus "can app open in terminal instead blue ps shell". Catalogue fixes (Python 3.14 on Id 62,
  PowerToys / Node.js detection, Hermes, Antigravity IDE, Acrobat Reader, Notepad++ installer type, SelfUpdates on
  8 apps), winget outcome buckets (restart / blocked / skipped), in-use check + Retry failed, hash-mismatch
  handling, PowerShell 7 `.msixbundle` fallback, RDP firewall group by resource string, Smart App Control, Terminal
  start folder on kit profiles, the kit running inside **Windows Terminal** (elevated or not), and the dev folder
  named **dev\github** (an existing `dev\github` or `dev\git` is reused: of Daniel's 4 PCs two keep their `dev\github`, two their
  `C:\dev\git`; a PC without one gets `D:\dev\github` or `C:\dev\github`).
- **Kit v2.7.0 is live:** PR #4 merged into `main` (f28612d) on 2026-11-26 with Daniel's go ("merge 4"); the
  post-merge publish copied 8 files to OneDrive (incl. the new `config/terminal.json`). The essentials step: at
  every start, without asking, in order: PowerShell 7, Windows Terminal, Claude Code CLI, CaskaydiaCove Nerd Font,
  the Windows Terminal settings tidied from the reference PC (`config/terminal.json`) and Windows Terminal as the default
  terminal app. Setting `autoInstallEssentials` (was `autoInstallPwsh`, still read). Not yet run for real (Open
  items 1).
- **Kit v2.6.0 is live:** PR #3 merged into `main` (6b9fcc5) on 2026-11-26 with Daniel's go ("merge 3"); the
  post-merge publish copied 7 files to OneDrive. Admin once at start, unattended `install.cmd /auto`, the Update
  menu (Update everything + Update AI tools), `NoAdmin` installs at normal user rights.
- **Next on this PC:** run `install.cmd` once (one UAC prompt, then no others). Expect the essentials
  to add the Nerd Font and change this PC's Terminal (Claude Code profile as default, start folder
  = the dev folder, `C:\dev\github` on this PC from v2.8, no acrylic; backup next to it as `settings.json.bak-my-win-kit-<date>`). Then try
  `install.cmd /auto /dryrun`, then Update → Update everything for real.
- **The rebuild is live (kit v2.4.2 on `main`).** PR #1 merged into `main` on 2026-11-25 with Daniel's go ("fix both and
  merge comit push to mainn"); the post-merge publish copied 8 files to OneDrive. Every PC now gets the modern
  menu + classic fallback, always-latest AI tools, **config read from GitHub `main`** at each start (raw URL →
  cache → bundled copy) and **self-update** from GitHub. The menu never writes config: Daniel edits
  `config/*.json` in the repo and commits to `main`; PCs pick it up at their next start (raw CDN can lag ~5 min).
- **Repo is public since 2026-11-25** (history rewritten to the noreply address; old repo deleted).
- **Next:** try it on a second PC: `install-online.cmd` (or the `irm | iex` one-liner) on a fresh one.
  Untested so far: real keyboard on the app search (`/`), PS7 install on a PC without it.
- Git on Daniel's PC is still 2.55.0.5: its upgrade needs the admin prompt answered (run the kit again, or
  `winget upgrade Git.Git` from an elevated shell).
- If anything looks wrong, read the newest `%LOCALAPPDATA%\my-win-kit\logs\run-*.log` first.
- Watch-outs: `main` is live (every PC self-updates from it at its next start); do multi-step work on a branch.

## What's live

| Fact | Value |
|---|---|
| Repo | github.com/1nst4ll/my-win-kit (**public**). `main` = the rebuild (merged 2026-11-25); `rebuild-tui` merged, can be deleted |
| Config home | `config/catalog.json`, `config/settings.json`, `config/winget-id-overrides.json`, `config/terminal.json` on GitHub `main`, edited by hand |
| Delivery | GitHub `main` only: PCs self-update at start; new PCs use `install-online.cmd`. OneDrive publish removed (v2.8.5); old copies in `OneDrive\[98] Shortcuts` are left in place and still update themselves |
| Last merge to `main` | 2026-12-02: `fix/cli-updates` (kit v2.8.8, CLI update hardening). Before that: 2026-11-27 PR #11 (kit v2.8.7, ed3d0a6, Update everything covers the package managers); PR #10 (kit v2.8.6, Tailnet setup); PR #9 (kit v2.8.5, 551c11b, no more OneDrive publish) |
| Apps in `config/catalog.json` | 61 total: 33 in the recommended set, 22 DEV (off), 3 POST (off), Obsidian (off), NoMachine (off), Tailnet setup (off); 4 removed (Perplexity 8, RealVNC Viewer 21, Samsung Quick Share 33, Python 3.13 41). NoAdmin: 9 (OneDrive, VS Code, GitHub Desktop, Claude Code CLI, KiloCode CLI, Cursor, Antigravity IDE, Hermes CLI, Antigravity CLI). SelfUpdates: 8 (Office, Chrome, OneDrive, Dropbox, Acrobat Reader, Teams, WhatsApp, AnyDesk). Unsigned: 1 (Hermes CLI) |
| By method | 47 winget, 1 Store, 6 script, 2 direct, 1 npm, 4 builtin. AI-flagged (Update AI tools): 9 (Claude Desktop, Claude Code CLI, KiloCode CLI, Cursor, Codex CLI, Antigravity IDE, Antigravity, Antigravity CLI, Hermes CLI) |
| Next free app Id | 66 (above every Id in Packages, Removed, RetiredIds; use it when adding an app to `config/catalog.json` by hand) |
| Kit version | 2.8.8 (`$script:KitVersion` in src/core.psm1) |
| Shared settings | `removeShortcuts` true, `dryRunByDefault` false, `elevateAtStart` true; `autoInstallEssentials` true (was `autoInstallPwsh`, still read) |
| Modern menu needs | PowerShell 7.4+, PwshSpectreConsole ≥ 2.3 (tested with 2.6.3 on pwsh 7.7.0); no GitHub CLI or sign-in |
| Startup (this PC) | ~750 ms launch → banner → quit, plus the config fetch (5 small files). The essentials checks add ~0.3 s when everything is already set up (core import ~55 ms, Terminal settings compare ~260 ms in 5.1) |
| Screen heights (120 × 30) | main 17, start 14, app picker 29, review ≤ 29, results ≤ 25 (26 with the Retry row), Update 11, Update everything review ≤ 28, AI 26 (9 tools; pick 18), tweaks ≤ 24, settings 25 (27 with local fixes), classic 30 incl. the prompt line (0 rows spare: any more rows of apps in a group needs a layout change) |
| Run logs | `%LOCALAPPDATA%\my-win-kit\logs\run-*.log` (newest 30 kept); config cache and this PC's learned heals (`local-overrides.json`) in `...\cache`, downloaded kit copies in `...\app`, per-PC preferences in `...\local-settings.json`, the loader's "failed today, retry tomorrow" notes (Terminal, Claude Code, font) in `...\loader.json`. Terminal settings backups: `settings.json.bak-my-win-kit-<date>` next to Terminal's `settings.json` |
| Latest direct versions seen | Antigravity IDE 2.8.0, Antigravity 2.35.1 (2026-11-25, from antigravity.google/download); Nerd Fonts v3.5.1 (`CascadiaCode.zip`, 56.6 MB, 2026-11-26) |
| CI | lint.yml: ps51 job (parse, test-core, smoke-loader, test-config) + pwsh job (lint, test-core -Online, test-config, smoke-tui) |

## Open items (priority order)

1. **Untested for real (needs a person or a spare PC):** the **real UAC relaunch** (`install.cmd` from Explorer:
   one prompt, the admin window, the first window waiting and closing; declined → carries on) and a **real
   `install.cmd /auto`** run; the over-the-shoulder hand-back with a real standard account; a real NoAdmin
   de-elevated install (the scheduled-task runner itself was checked by hand on the main PC with `cmd /c`); a real
   Update everything run (rest-of-PC `winget upgrade` items, e.g. Visual C++ / .NET runtimes, which may want a
   restart); whether Dropbox's post-install launch runs elevated (no evidence either way, not NoAdmin);
   an actual install through each method;
   the **essentials step** on a fresh PC (PowerShell 7 + Windows Terminal install; Claude Code installed
   de-elevated from the elevated kit; the Nerd Font download + machine-wide install; Terminal's settings created
   before its first start and then filled in by Terminal; the default-terminal switch). Tested with dry run,
   `MYWINKIT_SIMULATE_*`, scratch files and a registry stub only; a read-only dry run on this PC found Claude Code
   and the default terminal already set, the font missing and four Terminal settings to change; a **real WSL + Ubuntu install** (UAC prompt, possible restart, Ubuntu's
   user set-up in the kit's console, distro detection afterwards); the **real Chris Titus profile install** (its
   own administrator window under pwsh; this PC's profile is already the CTT one and is detected as installed);
   the Dev folder on a PC with a D: disk; first-run PwshSpectreConsole install; the elevated tweaks window;
   self-update and `irm | iex` against the real GitHub URLs (tested with `file:///` stand-ins). Raw-URL config
   read from `main` answers HTTP 200 since the merge.
2. **Self-update under an inherited PowerShell 7 `PSModulePath`:** when Windows PowerShell 5.1 is started from a
   shell that inherited pwsh's module path, `Expand-Archive` fails ("Cannot find an overload for
   ExtractToDirectory") and the update is skipped; the running copy is kept, so nothing strands. Seen in local test
   runs (`test-config.ps1` under 5.1 passes with a clean `PSModulePath`); `install.cmd` from Explorer is not
   affected. Not fixed yet.
3. Claude Desktop stays on winget: Anthropic's latest-download redirect returns HTTP 403 to scripted clients.

4. Hermes Agent on this PC: Smart App Control (Enforce) blocks its unsigned `hermes.exe`. From v2.8 the kit reports
   "blocked by Smart App Control" and skips it (no more failed `hermes update`); to use Hermes here, run it in WSL or
   turn Smart App Control off. Detection uses the install folder (a custom `HERMES_HOME` is not detected).
5. **v2.8 untested for real:** the elevated Windows Terminal relaunch (one UAC prompt for wt.exe, the hand-off file,
   the first window closing), the non-elevated relaunch, Terminal as the default terminal app taking over a started
   console (detected by its pseudo-console window), the PowerShell 7 `.msixbundle` signature check + `Add-AppxPackage`
   (Get-AuthenticodeSignature on a bundle not tried here) and the Store fallback, a real in-use block (e.g. Git with
   Git Bash open) and Retry, a real hash mismatch (Office) going through `winget source update`, the my-win-kit
   Terminal profile.
6. **Report items not done in v2.8 (Daniel's call):** Bitwarden `InstallerType` nullsoft + `Scope` user (winget
   picks the APPX), Affinity rename ("Affinity", Canva account), PostgreSQL password note in Desc, Zoom per-user
   package for new PCs, MAS DoH fallback, the Chris Titus profile exit-0 check, `Microsoft.WinGet.Client` instead of CLI parsing.

## What's next

- Run `install.cmd` once to see the Terminal
  window and the new result badges.
- The real checks in Open items 1 (UAC once, the essentials on this PC and on a fresh one, `/auto`, Update everything).

- Run `irm https://raw.githubusercontent.com/1nst4ll/my-win-kit/main/install.ps1 | iex`
  on a spare PC, and bump `KitVersion` once to see the update prompt on a second PC.
