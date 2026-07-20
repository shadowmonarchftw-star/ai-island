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

## Debug

- `python ai_island.pyw --headless` — server + watchers without UI
- `curl http://127.0.0.1:43117/sessions` — board state
- Logs: `%USERPROFILE%\.aiisland\app.log` and `adapter.log`

## Known gaps vs the macOS app

- Plainer UI (tkinter): no pixel sprites, no hover-expand (click the bar), no
  per-row timeline yet
- No click-to-open-app on session rows
- Codex Desktop on Windows was not tested against a live install — the rollout
  format is the same cross-platform, but if rows don't appear, check
  `%USERPROFILE%\.codex\sessions` exists and `app.log` for parse errors
