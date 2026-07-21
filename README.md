# AI Island

macOS notch/menu-bar monitor for AI coding agent sessions — **Claude Code**, **Codex** (CLI + Desktop), **Gemini CLI**, **Antigravity**, **Cursor**, and **OpenCode**. One glance shows every session's status; permission requests get Allow/Deny buttons in the island so you never have to switch back to the terminal to unblock an agent.

A deliberately scoped clone of "Vibe Island" — 3 agents, 1 terminal, no more.

## How it works

```
Claude Code ──hook──▶ adapter-claude.sh ──┐
Codex CLI   ──hook──▶ adapter-codex.sh  ──┼─▶ POST http://127.0.0.1:43117/event
Gemini CLI  ──hook──▶ adapter-gemini.sh ──┘        │
                                          embedded HTTP server (in-app)
                                                   │
                                          menu-bar / notch panel UI
                                                   │
                                 decision JSON ◀── Allow / Deny click
                                 (held HTTP response → adapter stdout → agent)
```

Adapter scripts block on the HTTP call; the app holds the response open until you click Allow/Deny, then the adapter echoes the decision in each agent's native hook-output shape. If the app isn't running, adapters fail instantly and silently — agents fall back to their normal terminal prompts.

## Install

**One command (recommended):**

macOS (builds locally — no Gatekeeper warnings; needs Xcode Command Line Tools):
```bash
curl -fsSL https://raw.githubusercontent.com/shadowmonarchftw-star/ai-island/main/install.sh | bash
```

Windows (runs from source — no SmartScreen; needs Python 3.9+ on PATH):
```powershell
irm https://raw.githubusercontent.com/shadowmonarchftw-star/ai-island/main/install.ps1 | iex
```

Re-run either command to update. Uninstall instructions print at the end of each install.

**From a checkout:**

```bash
# 1. Build the menu-bar app (dist/AIIsland.app)
scripts/make-app.sh                  # add --install-login for start-at-login
open dist/AIIsland.app

# 2. Wire the hooks into the agents (backs up each config to .bak first)
scripts/install-hooks.sh             # --dry-run to preview, --uninstall to remove
```

**Prebuilt installers:** `scripts/package-dmg.sh` produces the macOS dmg (Apple Silicon; unsigned — right-click → Open or Settings → Open Anyway once). Windows exe: run `windows/build-exe.bat` on any Windows machine with Python (`pip install pyinstaller`), ship `dist\AIIsland.exe` (unsigned — SmartScreen → More info → Run anyway once).

After install, run `/hooks` inside Codex CLI once to trust the new hooks. The installer also enables Codex's hook feature flag (`[features] hooks = true` in `~/.codex/config.toml`) — without it Codex silently ignores `hooks.json`.

Adapters detect their hosting terminal/IDE from the environment (`TERM_PROGRAM` first — it can't leak across apps; per-app vars as fallback): Warp, iTerm, Terminal, Ghostty, WezTerm, VS Code, Cursor, JetBrains IDEs, Claude desktop. Clicking a session row opens that exact app. Set `AI_ISLAND_SKIP=1` on an agent process to keep it off the island entirely (Open Island's `OPEN_ISLAND_SKIP_HOOKS=1` is honored too).

## Using it

- **Menu bar icon**: grid = idle, filled grid + count = active sessions, orange ⚠ + count = sessions waiting on you. Click to toggle the panel.
- **Panel**: one row per session — agent glyph, status dot (gray idle / blue working / orange waiting / green done), label from `basename(cwd)`. Click a row to expand; pencil to rename (in-memory only).
- **Permission request**: panel opens itself, plays a sound, shows tool + command preview with **Allow** (⏎) / **Deny** (⎋).
- **Warp button**: brings Warp to the front. That is all it can do — see limitations.
- Debug: `scripts/fake-events.sh demo|perm|gemini-gated|clear` drives the UI with synthetic events; `GET /sessions` dumps state; `POST /decide {"request_id","decision"}` resolves a pending request headlessly.

## Per-agent wiring

| Agent | Config touched | Hooks | GUI decision path |
|---|---|---|---|
| Claude Code | `~/.claude/settings.json` | SessionStart, SessionEnd, PreToolUse, PermissionRequest, Notification, Stop, UserPromptSubmit | `PermissionRequest` → `hookSpecificOutput.decision.behavior` |
| Codex CLI | `~/.codex/hooks.json` | SessionStart, PreToolUse, PermissionRequest, PostToolUse, Stop, UserPromptSubmit | `PermissionRequest` → `hookSpecificOutput.decision.behavior` |
| Gemini CLI | `~/.gemini/settings.json` | SessionStart, SessionEnd, BeforeTool (`.*`), AfterTool (`.*`), Notification, BeforeAgent, AfterAgent | `BeforeTool` → `{"decision": "allow"\|"deny"}` |
| Cursor | `~/.cursor/hooks.json` (`version: 1`, flat entries) | beforeSubmitPrompt, beforeShellExecution, beforeMCPExecution, beforeReadFile, afterFileEdit, stop | shell/MCP → `{"continue": true, "permission": "allow"\|"deny"}` |
| OpenCode | `~/.config/opencode/plugins/ai-island.js` (managed plugin, not hooks) | session/message/tool/permission event bus | `permission.asked` → reply via OpenCode's local `/permission/<id>/reply` |

Rich card data per session: title (`SessionStart.session_title`, Claude only), "You:" line (`UserPromptSubmit` / `BeforeAgent`), reply preview (`Stop.last_assistant_message` / `AfterAgent.prompt_response`), tasks card (Claude `TodoWrite` / Codex `update_plan` tool inputs).

### Monitor-only watchers (no hooks, no Allow/Deny)

Two desktop surfaces have no hook API, so the app tails their session files instead — sessions appear on the board with status/prompt/reply/tasks, but approvals must happen in the app's own UI:

| Surface | Watched path | Notes |
|---|---|---|
| Codex Desktop / IDE (also CLI) | `~/.codex/sessions/**/rollout-*.jsonl` | Merges with CLI hook events on session id. Approval requests show as `waiting` with a "switch to the app" note. |
| Antigravity + Antigravity IDE | `~/.gemini/antigravity/brain/<id>/` and `~/.gemini/antigravity-ide/brain/<id>/` (`transcript.jsonl`, `task.md`, metadata) | Both app variants, same format. Reverse-engineered, undocumented — may break on Antigravity updates; failures log to the app log. Title comes from the task summary; tasks card from `task.md` checkboxes. |

### Usage meters

The expanded panel shows per-agent usage against plan limits:

- **Claude**: the same OAuth usage endpoint Claude Code's `/usage` reads (5h + 7d utilization %). Token comes from the "Claude Code-credentials" keychain item — macOS shows one consent prompt on first launch; click Always Allow. No token is ever logged or displayed.
- **Codex**: exact `used_percent` per rate-limit window, parsed from `rate_limits` in the newest rollout file. No network call. Updates when Codex runs.
- **Antigravity**: none — quota is server-side only, no local or API source. Deliberately absent rather than guessed.

Watchers skip pre-existing history at launch and only follow new activity. Override roots for testing with `ISLAND_CODEX_DIR` / `ISLAND_ANTIGRAVITY_DIR`.

Gemini has no permission-request hook, so the app gates its mutating tools (`run_shell_command`, `write_file`, `replace`) at `BeforeTool`: those block on the GUI; everything else passes straight through to Gemini's normal flow. Edit `geminiGatedTools` in `Sources/AIIsland/Models.swift` to change the set.

## Phone / watch alerts (ntfy)

Get a push on your phone — and, for free, your paired Apple Watch / Wear OS
watch (both mirror phone notifications) — whenever a session needs input:

1. Install the **ntfy** app (iOS / Android), subscribe to a private topic
   name you invent (e.g. `ai-island-3f9k2` — anyone who guesses it can read
   your alerts, so make it unguessable).
2. In AI Island → Settings → "Phone / watch alerts", enter the same topic.
   Click **Send test push** to confirm.

Blank topic = off. Self-hostable: point the server field at your own ntfy
instance. Works identically on macOS and Windows.

### Approving from the phone (two-way)

Turn on **"Allow approving from the phone"** in the same Settings section. The
alert then carries **Allow / Deny** buttons; tapping one posts the decision to
a private *reply topic*, which the island polls (outbound only — no tunnel, no
open port, nothing exposed). The agent's held request resolves exactly as if
you had clicked in the panel.

Safety model:

- The reply topic is randomly generated and separate from your alert topic, so
  a leaked alert topic can't be used to approve anything. **Anyone who learns
  the reply topic can approve commands on your machine — treat it as a
  password**, and use "Regenerate" if it leaks.
- A reply is honoured only while a request with that exact id is still
  pending; stale, replayed, or forged ids are logged and ignored.
- Off by default; disabling it stops the poller entirely.

## Remote sessions over SSH

Agents on a remote host can report to your local island — with working
Allow/Deny — via an SSH reverse tunnel:

```bash
# One command from your machine — copies the adapters over SSH and wires the
# remote hooks. No repo access needed on the remote (Linux fine — adapters
# are bash+python3+curl):
scripts/setup-remote.sh user@host

# Connect with the tunnel (or add "RemoteForward 43117 127.0.0.1:43117"
# to that host's block in ~/.ssh/config to make it automatic):
ssh -R 43117:127.0.0.1:43117 user@host
```

Remote hooks POST to the remote's localhost:43117, the tunnel delivers them
to your island, and your Allow/Deny travels back through the same held
connection. Sessions show a "Remote (SSH)" badge. Without the tunnel the
adapters fail open in <1s — remote agents behave stock. Remote adapter log:
`~/.aiisland/adapter.log` on the remote host.

## Known limitations (by design — see the project brief)

- **No jump-to-pane.** Warp has no AppleScript dictionary, CLI scripting surface, or per-pane identifiers (open upstream feature request). The button is honestly labeled "bring Warp to front" and does exactly that, nothing more.
- **Only these 3 agents, only Warp.** The 23 other agents / other terminals of the original are intentionally out of scope.
- **No persistence** — sessions vanish when the app quits. Renames are in-memory.
- **No plan-review rendering, sound packs, SSH monitoring, or quota tracking.** The usage-quota bar from the original (5h/7d percentages) needs token accounting outside hook data — deliberately not built.
- **Hook contracts drift.** Adapters fail loud: unparseable payloads are logged to `~/Library/Logs/AIIsland/adapter.log` (app log: `~/Library/Logs/AIIsland/app.log`) and the agent continues with its normal prompt. If approvals stop appearing in the panel, check that log first, then re-verify the agent's current hook schema.
- **Codex auto-review filter**: the spec anticipated an `approval_route` field to filter auto-approved requests; current Codex docs expose no such field, and `PermissionRequest` only fires when Codex would genuinely prompt. If a future Codex version reintroduces false positives, filter them in `adapters/adapter-codex.sh`.
- **User notifications** (banner) only work when running from `dist/AIIsland.app` (needs a bundle id); the bare `swift run` binary plays sounds only.

## Hook schema sources (verified 2026-07-18)

- Claude Code: https://code.claude.com/docs/en/hooks
- Codex CLI: https://developers.openai.com/codex/hooks
- Gemini CLI: https://github.com/google-gemini/gemini-cli/blob/main/docs/hooks/reference.md
