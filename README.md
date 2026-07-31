<div align="center">

<img src="docs/icon.png" width="128" alt="AI Island icon">

# AI Island

**Every AI coding agent you're running, in one glance — and approve them without switching windows.**

Claude Code · Codex (CLI + Desktop) · Gemini CLI · Antigravity (app + IDE) · Cursor · OpenCode · Grok CLI

macOS · Windows · local-only: no server, no account, no telemetry

</div>

A notch/menu-bar (macOS) and floating-bar (Windows) monitor for AI coding
agents. One glance shows every live session — what it's working on, which step
of its plan it's on, and whether it's stuck waiting for you. When an agent asks
permission, **Allow / Deny buttons appear on the island** (and optionally on
your phone and watch), so you never have to hunt for the right terminal window.

<div align="center">

<img src="docs/island.png" width="470" alt="The AI Island panel: three agent sessions, one mid-task with plan progress, one waiting on a permission request with Allow and Deny buttons, one finished.">

<sub>Demo sessions. Rendered straight from the app's own views with
<code>ISLAND_SHOT</code>, so it can't drift from the real UI.</sub>

</div>

---

## Contents

- [What you get](#what-you-get)
- [Install — macOS](#install--macos)
- [Install — Windows](#install--windows)
- [Using it](#using-it)
- [Phone / watch alerts (ntfy)](#phone--watch-alerts-ntfy)
- [Remote sessions over SSH](#remote-sessions-over-ssh)
- [How it works](#how-it-works)
- [Per-agent wiring](#per-agent-wiring)
- [Troubleshooting](#troubleshooting)
- [Known limitations](#known-limitations)

---

## What you get

| | |
|---|---|
| **Live session board** | One card per session: folder name, session title, your last prompt, the agent's last reply, and what it's doing right now ("Running: npm test", "Editing App.tsx") |
| **Plan progress** | `Step 2/5 · Wire the parser` for agents that publish a task list |
| **Approve without switching** | Allow / Deny straight from the island, with an optional deny reason sent back to the agent |
| **Always allow** | The same "don't ask again" option the terminal offers, showing the exact rule it will save — Claude Code computes it, so the island never invents a broader grant than you saw |
| **Answer questions** | Multiple-choice agent questions render as buttons |
| **Usage meters** | Claude 5h/7d and Codex rate-limit windows as coloured bars — including a second Claude account signed into the desktop app, on its own row |
| **Model in use** | Each session shows the model it's running — "Opus 4.8", "GPT-5.5", "Sonnet 5" — pulled from the agent, not typed in |
| **Touch Bar** | On Touch Bar Macs, a Control Strip item that expands to Allow/Deny — approve without leaving the keyboard |
| **Floating pet** | Optional draggable sprite with its own compact approval card — an alternative to the bar, or alongside it |
| **Phone + watch** | Optional ntfy push on "needs input", with Allow/Deny buttons you can tap from your wrist |
| **Voice callout** | Optional spoken heads-up when an agent finishes, a distinct voice per agent — built-in macOS voices, fully local (Settings → Notifications) |
| **Desktop-app agents** | Codex Desktop and Antigravity are watched via their session files — no setup, monitor-only |
| **Works before setup** | macOS finds running agents by process, so the board isn't empty before you've wired hooks — and it tells you when a hook has silently stopped firing |
| **Liveness** | Sessions whose process died disappear on their own |

---

## Install — macOS

**Requirements:** macOS 14+ and Xcode Command Line Tools
(`xcode-select --install`) — needed for the hook scripts. Building from
source (Option A or C) works on Intel too; the prebuilt dmg is Apple
Silicon only.

### Option A — one command (recommended)

Builds locally, so there is **no Gatekeeper warning** and it works on Intel too:

```bash
curl -fsSL https://raw.githubusercontent.com/shadowmonarchftw-star/ai-island/main/install.sh | bash
```

Clones to `~/.aiisland/src`, builds, installs to `/Applications`, wires the
hooks, launches. Re-run the same command any time to update.

Already have a checkout? Run the script from inside it — it detects that and
skips cloning:

```bash
bash install.sh
```

### Option B — prebuilt `AIIsland.dmg`

Grab the dmg from [Releases](https://github.com/shadowmonarchftw-star/ai-island/releases),
or build one yourself with `scripts/package-dmg.sh`.

1. Open the dmg, drag **AIIsland** to **Applications**
2. Launch it. The app is unsigned, so macOS blocks it the first time: click
   **Done** (*not* "Move to Trash") → **System Settings → Privacy & Security**
   → scroll down → **Open Anyway** → confirm.
   Terminal equivalent:
   ```bash
   xattr -rd com.apple.quarantine /Applications/AIIsland.app && open /Applications/AIIsland.app
   ```
3. Back in the mounted dmg, run **Install Hooks.command** to wire the agents.
   *Skip this if you only use desktop apps (Codex Desktop / Antigravity) — those
   need no setup.*

### Option C — from a checkout

```bash
scripts/make-app.sh                  # builds dist/AIIsland.app
open dist/AIIsland.app
scripts/install-hooks.sh             # --dry-run to preview, --uninstall to remove
scripts/make-app.sh --install-login  # optional: start at login
```

### After installing (macOS)

- **Codex CLI users:** run `/hooks` inside Codex once and trust the entries.
  (The installer already sets the `[features] hooks = true` flag Codex needs —
  without it Codex silently ignores `hooks.json`.)
- Approve the one-time **keychain prompt** if you want the Claude usage meter.
  It reads your existing Claude login token, never logs it, and only talks to
  Anthropic's own usage endpoint. Deny it and everything else still works.

### Keeping it running

A dead island is invisible to you but not to your agents — their hooks fail
and they quietly fall back to terminal prompts, so it looks like the island
"missed" a request. Install the LaunchAgent so macOS starts it at login and
restarts it if it ever dies:

```bash
scripts/island install
```

Quitting deliberately (menu → Quit, or `scripts/island stop`) stays quit —
only an abnormal exit is restarted.

`scripts/island` is also the answer to "is it even running?":

```bash
scripts/island status     # process, server, launchd, and how many hook calls have hit a dead island
scripts/island start | stop | restart
scripts/island logs       # follow the app log
scripts/island uninstall  # remove the LaunchAgent, keep the app
```

**Uninstall:** `scripts/install-hooks.sh --uninstall`, then delete the app.
Configs restore from the `.bak` files the installer left beside them.

---

## Install — Windows

**Requirements:** Python 3.9+ on `PATH`
(`winget install Python.Python.3.12`, or the python.org installer with
*"Add python.exe to PATH"* ticked).

### Option A — one command (recommended)

```powershell
irm https://raw.githubusercontent.com/shadowmonarchftw-star/ai-island/main/install.ps1 | iex
```

Downloads to `%LOCALAPPDATA%\AIIsland`, installs the optional tray-icon
support, wires the hooks, adds a Startup shortcut and launches. Runs from
Python source, so **there is no SmartScreen warning**. Re-run to update.

### Option B — `AIIsland-windows.zip`

Grab the zip from [Releases](https://github.com/shadowmonarchftw-star/ai-island/releases),
or build one with `scripts/package-windows-zip.sh`.

1. Unzip somewhere permanent, e.g. `C:\Users\you\AIIsland`
2. Optional but recommended — system-tray icon next to the clock:
   ```
   pip install pystray pillow
   ```
3. Start it: double-click `windows\ai_island.pyw`
4. For CLI agents (Claude Code / Codex CLI / Gemini CLI / Cursor / OpenCode):
   ```
   python windows\install_hooks.py
   ```
   *Skip step 4 if you only use desktop apps (Codex Desktop / Antigravity).*
5. Start at login: <kbd>Win</kbd>+<kbd>R</kbd> → `shell:startup` → drop a
   shortcut to `ai_island.pyw` in there

### Upgrading an existing Windows install

1. Right-click the black bar → **Quit AI Island**
2. Replace the folder with the new zip contents
3. **Re-run `python windows\install_hooks.py`** — required, it rewrites the
   Claude hook commands in the PowerShell-safe form
4. Start `windows\ai_island.pyw` again

Your settings, ignored sessions and saved board live in
`%USERPROFILE%\.aiisland`, outside the folder, so they survive upgrades.

### After installing (Windows)

- **Codex CLI users:** run `/hooks` inside Codex once and trust the entries.
- A standalone `.exe` can be built on any Windows machine with
  `pip install pyinstaller` then `windows\build-exe.bat`. It will be unsigned,
  so SmartScreen shows *More info → Run anyway* once — the Python route above
  avoids that entirely.

**Uninstall:** `python windows\install_hooks.py --uninstall`, delete the folder
and the Startup shortcut.

---

## Using it

**macOS** — the island sits in/at the notch:

- **Hover** it to expand the board; it tucks away when you move off
- **Click a session row** to jump to the app that owns it (Warp sessions jump
  to the exact pane when possible)
- **Chevron** on a row opens that session's activity timeline
- Row buttons: ✎ rename · 🔕 ignore permanently · ✕ remove
- On a pending approval: **⏎ allow**, **⎋ deny**, or type a deny reason first
- **Always allow** appears under Allow/Deny whenever the agent itself offers a
  "don't ask again" option, printing the rule it will save (e.g.
  `Bash(git clone:*)`). It writes to that project's
  `.claude/settings.local.json` — gitignored, never the shared project file
- **⚙ in the island header** opens Settings; right-clicking the menu-bar icon
  also gets you Settings, Hide island and Quit

**Windows** — the bar sits top-centre:

- **Click the bar** to open the board, **right-click** it for Settings/Quit
- **Click a card title** to expand its activity timeline
- Header glyphs on each card: ✎ rename · ○ ignore · ✕ remove
- On a pending approval: **Allow** / **Deny**, with an optional reason
- Tray icon (if `pystray` is installed) → Show board / Settings / Quit

### Touch Bar (optional, macOS with a Touch Bar)

On Touch Bar MacBooks, enable **Settings → Surfaces → Touch Bar**. A
small item sits in the Control Strip — `✳ 3` while sessions run, `⚠ 1` when one
needs you — and tapping it expands to the waiting session with **Allow / Deny**
right on the bar, so you can approve without your hands leaving the keyboard.

The toggle only appears on machines where it can actually work. It relies on
private Control Strip APIs (the same ones Pock and BetterTouchTool use), so an
Apple change could disable it; it degrades to simply not showing, never a
crash. Apple has discontinued Touch Bar hardware, so this benefits 2016–2022
MacBook Pros only.

### Floating pet (optional, both platforms)

Prefer a small companion to a bar? Enable **Settings → Surfaces → Floating
pet**: a draggable sprite you can park anywhere on screen. It shows
the session that matters most — green while working, orange with a count badge
when something needs you — and clicking it opens a compact card with just that
session, including Allow/Deny.

The pet and the island are **independent**: run either, both, or neither
(the menu-bar/tray icon is always there as a fallback). So one person can live
in the notch and another can use only the pet. Its position is remembered;
"Reset pet position" puts it back if it ends up off-screen.

### Agents without hooks (macOS)

Hooks are what make approvals possible, but they need the installer to have
run — and a hook that breaks does so silently, leaving an empty board that
looks like a broken app. So the island also finds agents the way the OS sees
them: `ps` for terminal-attached `claude` / `codex` / `gemini` / `opencode`
processes, and one batched `lsof` for each one's working directory and open
transcript.

Sessions found this way are marked **`no hooks`** and are read-only — no
Allow/Deny, because there is no hook holding the agent open to answer. They
never overwrite a session a hook owns, and they aren't saved to disk.

The more useful half is the warning: **Settings → Integrations** lists any
agent running *right now* with no hook events arriving. A config-file check
can pass while hooks still fail to fire; this is the live signal that they do.

Scanning is adaptive — every ~3s while processes are appearing and
disappearing, backing off to ~15s once the picture settles (~30s on Windows,
where each poll shells out to PowerShell).

Turn it off with **Settings → Integrations → Detect agents without hooks**.
To see exactly what it finds:

```bash
ISLAND_DISCOVERY_DUMP=1 .build/debug/AIIsland
```

**Windows gets the warning but not the rows.** Its Settings shows the same
"running now with no hook events reaching us" line — the check that matters,
given both Windows breakages so far left the config check green. It can't do
the rows: Win32 exposes no cheap way to read another process's working
directory, and WSL agents are invisible to a Win32 process list, so the
warning never fires for them. Check what it sees with
`python ai_island_core.py processes`.

**Both:** a session needing input turns orange, plays a sound and pops the
board open. Settings has a **hook health** panel that tells you, per agent,
whether the wiring is actually live.

Try it without any real agents:

```bash
scripts/fake-events.sh demo    # three synthetic sessions
scripts/fake-events.sh perm    # a blocking permission request
scripts/fake-events.sh clear
```

---

## Phone / watch alerts (ntfy)

Get a push when a session needs input — and, for free, on your paired Apple
Watch or Wear OS watch, since both mirror phone notifications. No watch app
needed.

1. Pick a **secret** topic name (anyone who knows it can read your alerts):
   ```bash
   python3 -c "import secrets; print('ai-island-'+secrets.token_hex(6))"
   ```
2. **Settings → Phone & Watch** → paste it into **Topic**
3. Install the **ntfy** app on your phone → **+** → Subscribe to the *same*
   topic
4. Click **Send test push** — your phone should buzz

Blank topic = off. Point **Server** at your own instance if you self-host.

### Approving from the phone (two-way)

Tick **"Allow approving from the phone"**. Alerts then carry **Allow / Deny**
buttons; tapping one posts the decision to a private *reply topic* that the
island polls (outbound only — no tunnel, no open port, nothing exposed). The
agent's held request resolves exactly as if you had clicked on the desktop.

Safety model:

- The reply topic is random and separate from your alert topic, so a leaked
  alert topic can't approve anything. **Anyone who learns the reply topic can
  approve commands on your machine — treat it as a password.** Use
  **Regenerate** if it leaks.
- A reply is honoured only while a request with that exact id is still
  pending; stale, replayed and forged ids are logged and ignored.
- Off by default; turning it off stops the poller entirely.

---

## Remote sessions over SSH

Agents on a remote host can report to your local island — with working
Allow/Deny — through an SSH reverse tunnel.

```bash
# From your machine. Copies the adapters over SSH and wires the remote hooks;
# the remote needs no repo access (Linux is fine — adapters are bash+python3+curl):
scripts/setup-remote.sh user@host

# Then connect with the tunnel:
ssh -R 43117:127.0.0.1:43117 user@host
```

Make it automatic by adding this under that host in `~/.ssh/config`:

```
RemoteForward 43117 127.0.0.1:43117
```

Remote sessions show a **Remote (SSH)** badge. Without the tunnel the adapters
fail open in under a second, so remote agents behave exactly as stock. Remote
log: `~/.aiisland/adapter.log` on that host. From Windows, run
`setup-remote.sh` under Git Bash or WSL (both ship in the zip).

---

## How it works

```
Claude Code ──hook──▶ adapter-claude.sh ──┐
Codex CLI   ──hook──▶ adapter-codex.sh  ──┤
Gemini CLI  ──hook──▶ adapter-gemini.sh ──┼─▶ POST http://127.0.0.1:43117/event
Cursor      ──hook──▶ adapter-cursor.sh ──┤          │
OpenCode    ─plugin─▶ ai-island-opencode ─┘   embedded HTTP server (in-app)
                                                     │
Codex Desktop ─┐                            session board UI
Antigravity   ─┴── session files ──watchers──▶       │
                                     decision ◀── Allow / Deny
                                (held HTTP response → adapter stdout → agent)

any agent without hooks ── ps + lsof ──▶ read-only "no hooks" rows (macOS)
```

Hook adapters block on the HTTP call; the app holds the response open until you
decide, then answers in each agent's native hook format. If the app isn't
running, adapters fail instantly and agents fall back to their normal terminal
prompts. Set `AI_ISLAND_SKIP=1` on an agent process to keep it off the island.

---

## Per-agent wiring

| Agent | Config touched | GUI decision path |
|---|---|---|
| Claude Code | `~/.claude/settings.json` | `PermissionRequest` → `hookSpecificOutput.decision.behavior` |
| Codex CLI | `~/.codex/hooks.json` + `[features] hooks = true` in `config.toml` | `PermissionRequest` → `hookSpecificOutput.decision.behavior` |
| Gemini CLI | `~/.gemini/settings.json` | `BeforeTool` → `{"decision": "allow"\|"deny"}` |
| Cursor | `~/.cursor/hooks.json` (`version: 1`) | shell/MCP → `{"continue": true, "permission": …}` |
| OpenCode | `~/.config/opencode/plugins/ai-island.js` | replies via OpenCode's `/permission/<id>/reply` |
| Grok CLI | `~/.grok/hooks/ai-island.json` | monitor-only (always-approve — no decision hook) |
| Codex Desktop | *watched:* `~/.codex/sessions/**/rollout-*.jsonl` | monitor-only |
| Antigravity (+ IDE) | *watched:* `~/.gemini/antigravity*/brain/<id>/` | monitor-only |

Gemini has no permission hook, so the app gates its mutating tools
(`run_shell_command`, `write_file`, `replace`) at `BeforeTool`; everything else
passes straight through. Adapters detect their host terminal/IDE from the
environment (`TERM_PROGRAM` first) so clicking a row opens the right app.

**Watched agents** expose no decision channel — approvals must happen in their
own window. The island still turns the card orange and beeps: for Antigravity
it reads the pending question/approval out of the conversation database, and
for Codex Desktop it flags a tool call that has sat without output for 45s
(`ISLAND_CODEX_STALL_SECS`).

---

## Troubleshooting

| Symptom | Check |
|---|---|
| Nothing works at all | `scripts/island status` — the island may simply not be running. `scripts/island install` stops that recurring |
| No sessions appear | Settings → **Integrations → Hook health**. Then `~/Library/Logs/AIIsland/adapter.log` (macOS) or `%USERPROFILE%\.aiisland\adapter.log` (Windows) |
| Rows say **`no hooks`** | The agent is running but its hooks aren't reaching us — re-run the installer. Those rows can't be approved from the island |
| Codex CLI hooks do nothing | Run `/hooks` in Codex and trust them; confirm `[features] hooks = true` in `~/.codex/config.toml` |
| Phone gets nothing | Topic mismatch is the usual cause (case-sensitive). App log shows `ntfy push HTTP 200` when the send succeeded — then it's phone-side |
| Alerts arrive without buttons | "Allow approving from the phone" is off |
| Board state / debugging | `curl http://127.0.0.1:43117/sessions` |
| Windows: no tray icon | `pip install pystray pillow`, restart. Settings is still on the panel's ⚙ button |

Run the full regression suite (macOS) any time — it boots a sandboxed instance
on its own port and asserts 35 behaviours end to end:

```bash
scripts/smoke-test.sh
```

Other handles for debugging:

```bash
curl http://127.0.0.1:43117/sessions        # current board as JSON
kill -USR1 $(pgrep -f AIIsland.app/Contents/MacOS/AIIsland)   # toggle the panel
ISLAND_DISCOVERY_DUMP=1 .build/debug/AIIsland                 # what discovery sees
ISLAND_SHOT=docs/island.png .build/debug/AIIsland             # re-render the README image
swift scripts/make-icon.swift                                 # re-render the app icon
```

---

## Known limitations

- **Watched agents can't be approved from the island** — Codex Desktop and
  Antigravity accept input only in their own windows. The island tells you
  they're waiting; the click still happens there.
- **GitHub Copilot is not supported** — no hooks API.
- **Warp pane jumping** reads Warp's internal SQLite and drives its menu via
  the Accessibility API. Unsupported by Warp, so it may break on their
  updates; it degrades to plain app activation.
- **The Antigravity integration is reverse-engineered** from undocumented
  files; an Antigravity update can break it. It fails quiet, never wrong.
- **Both apps are unsigned.** Proper signing needs a paid Apple Developer ID
  (macOS) or a code-signing certificate (Windows).
- **Windows uses tkinter**, so it's close to but not pixel-identical with the
  SwiftUI island — no translucency or spring animations.
- **Hookless detection can't see every agent.** macOS finds terminal-attached
  processes only — not agents inside a desktop app or over SSH. Windows gets
  the warning but not the session rows, and can't see WSL at all.
- **Memory grows under sustained agent traffic (macOS).** Each event that
  redraws the board leaks a couple of Core Animation layers, so a machine
  running agents all day can reach a gigabyte or so and want a restart
  (`scripts/island restart`). Roughly halved as of the latest build; the
  remainder is still being tracked down.
- Hook contracts change between agent versions. Adapters fail loud into their
  log rather than dropping events silently.

## Hook schema sources

Verified against the live docs on 2026-07-18:
[Claude Code](https://code.claude.com/docs/en/hooks) ·
[Codex](https://developers.openai.com/codex/hooks) ·
[Gemini CLI](https://github.com/google-gemini/gemini-cli/blob/main/docs/hooks/reference.md)
