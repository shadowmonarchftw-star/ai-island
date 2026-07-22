# AI Island for Windows

Windows sibling of the macOS app: floating always-on-top bar at the top-center
of the screen (Windows has no notch), same local server protocol, same
watchers. Python 3.9+, stdlib only — no packages to install.

## What works

- **Codex Desktop / CLI / IDE** — watches `%USERPROFILE%\.codex\sessions` (no setup)
- **Antigravity / Antigravity IDE** — watches `%USERPROFILE%\.gemini\antigravity*\brain` (no setup)
- **Claude Code / Codex CLI / Gemini CLI hooks** — GUI Allow/Deny, via `install_hooks.py`
- Usage meters: Claude (reads `~/.claude/.credentials.json` OAuth token → same
  endpoint `/usage` uses), Codex (rate_limits from rollout files)
- Sound + auto-open panel on permission requests

## Run it

**Option A — with Python installed** (python.org, check "Add to PATH"):
double-click `ai_island.pyw`. That's it. Bar appears top-center.

Optional but recommended — system-tray icon next to the volume/clock
(menu: Show board / Settings / Quit):
```
pip install pystray pillow
```
Without it the app still runs; Settings opens from the ⚙ button on the panel.

**Option B — standalone .exe** (for machines without Python):
on any Windows machine with Python, run `build-exe.bat` (uses PyInstaller),
then ship `dist\AIIsland.exe`. First run shows a **SmartScreen** warning
("Windows protected your PC") because the exe is unsigned — click
**More info → Run anyway**. Once. Zero-warning distribution requires a paid
code-signing certificate, same story as Apple notarization.

## Hooks (only for CLI agents)

```
python install_hooks.py --dry-run   # preview
python install_hooks.py             # install (backs up configs to .bak)
python install_hooks.py --uninstall
```

Skip entirely if the machine only uses desktop apps — watchers need no hooks.

## Start at login

Win+R → `shell:startup` → put a shortcut to `ai_island.pyw` (or the exe) there.

## Is it actually wired up?

Settings lists a **hook health** check per agent, but that only proves a config
file mentions our adapter — both Windows breakages so far (the PowerShell
quoting bug, the missing Codex `[features] hooks = true` flag) left it green
while nothing worked.

So Settings also warns when an agent is **running right now with no hook events
reaching us**. That is the signal worth trusting: if it appears, re-run
`install_hooks.py`. It waits 2 minutes after a process appears before saying
anything, and any single event from that agent clears it.

Check what it detects on your machine:

```bat
python ai_island_core.py processes   :: what we classify as an agent
python ai_island_core.py raw         :: every command line we can see
```

If your agent is running and `processes` doesn't list it, paste the matching
line from `raw` into an issue — agents launched through unusual shims may need
another marker.

## Debug

- `python ai_island.pyw --headless` — server + watchers without UI
- `curl http://127.0.0.1:43117/sessions` — board state
- Logs: `%USERPROFILE%\.aiisland\app.log` and `adapter.log`

## Known gaps vs the macOS app

- Plainer UI (tkinter): no pixel sprites, no hover-expand (click the bar), no
  per-row timeline yet
- No click-to-open-app on session rows
- No hookless session rows. Windows gets only the *warning* that an agent is
  running unhooked, not macOS's read-only `no hooks` rows: Win32 exposes no
  cheap way to read another process's working directory, so rows would be
  unlabeled, and agents running under **WSL are invisible** to a Win32 process
  list — if you run your agents in WSL, the warning will never fire
- Codex Desktop on Windows was not tested against a live install — the rollout
  format is the same cross-platform, but if rows don't appear, check
  `%USERPROFILE%\.codex\sessions` exists and `app.log` for parse errors
