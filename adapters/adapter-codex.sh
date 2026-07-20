#!/bin/bash
# AI Island adapter for Codex CLI hooks.
# Wired to: SessionStart, PreToolUse, PermissionRequest, PostToolUse, Stop.
# PermissionRequest blocks on the AI Island GUI; the decision is echoed in
# Codex's hookSpecificOutput.decision.behavior shape.
# Note: current Codex docs expose no approval_route/auto-review field on the
# PermissionRequest payload — the hook only fires when Codex would actually
# prompt, so every request is surfaced. If a payload stops parsing, it is
# logged loudly rather than dropped silently.
set -u
PORT="${ISLAND_PORT:-43117}"
URL="http://127.0.0.1:${PORT}/event"
LOG="$HOME/Library/Logs/AIIsland/adapter.log"
[ "$(uname)" = "Darwin" ] || LOG="$HOME/.aiisland/adapter.log"   # Linux/remote hosts
mkdir -p "$(dirname "$LOG")" 2>/dev/null

log() { echo "$(date -u +%FT%TZ) [codex] $*" >> "$LOG"; }

# Escape hatch: another controller owns this run (also honors Open Island's var).
[ -n "${AI_ISLAND_SKIP:-}${OPEN_ISLAND_SKIP_HOOKS:-}" ] && exit 0

# Detect the hosting terminal/IDE from our own environment. TERM_PROGRAM is
# authoritative; per-app vars are fallback only (GUI env inheritance leaks).
detect_origin() {
  [ -n "${SSH_CONNECTION:-}" ] && { echo "ssh"; return; }
  local tp; tp=$(printf '%s' "${TERM_PROGRAM:-}" | tr '[:upper:]' '[:lower:]')
  case "$tp" in
    apple_terminal) echo "terminal"; return;;
    iterm.app|iterm2) echo "iterm"; return;;
    *warp*) echo "warp"; return;;
    *ghostty*) echo "ghostty"; return;;
    wezterm) echo "wezterm"; return;;
    vscode) if [ -n "${CURSOR_TRACE_ID:-}" ]; then echo "cursor"; else echo "vscode"; fi; return;;
  esac
  [ -n "${ITERM_SESSION_ID:-}" ] && { echo "iterm"; return; }
  [ -n "${WARP_IS_LOCAL_SHELL_SESSION:-}" ] && { echo "warp"; return; }
  [ -n "${GHOSTTY_RESOURCES_DIR:-}" ] && { echo "ghostty"; return; }
  case "${TERMINAL_EMULATOR:-}" in *[Jj]et[Bb]rains*) echo "jetbrains"; return;; esac
  echo ""
}
AI_ISLAND_ORIGIN=$(detect_origin)
export AI_ISLAND_ORIGIN

payload=$(cat)

norm=$(printf '%s' "$payload" | /usr/bin/python3 -c '
import json, os, subprocess, sys
from datetime import datetime, timezone

raw = sys.stdin.read()
p = json.loads(raw)
hook = p.get("hook_event_name", "")

type_map = {
    "SessionStart": "session_start",
    "PreToolUse": "tool_start",
    "PermissionRequest": "permission_request",
    "PostToolUse": "tool_end",
    "Stop": "notification",
    "UserPromptSubmit": "notification",
}
if hook not in type_map:
    sys.exit(3)

tool_input = p.get("tool_input") or {}
def summary():
    cmd = tool_input.get("command")
    if isinstance(cmd, list):
        return " ".join(str(c) for c in cmd)[:300]
    if isinstance(cmd, str) and cmd:
        return cmd[:300]
    for key in ("description", "file_path", "path", "patch"):
        v = tool_input.get(key)
        if isinstance(v, str) and v:
            return v[:300]
    s = json.dumps(tool_input)
    return s[:300] if s != "{}" else ""

def proc_chain():
    chain, pid = [], os.getppid()
    for _ in range(15):
        if pid <= 1:
            break
        try:
            out = subprocess.run(["ps", "-o", "ppid=,comm=", "-p", str(pid)],
                                 capture_output=True, text=True, timeout=2).stdout.strip()
            ppid, _, comm = out.partition(" ")
            chain.append((pid, comm.strip()))
            pid = int(ppid)
        except Exception:
            break
    return chain

chain = proc_chain()
def warp_pid():
    return next((pid for pid, comm in chain if "Warp" in comm), None)

def agent_pid():
    return next((pid for pid, comm in chain
                 if "codex" in os.path.basename(comm).lower()), None)

event = {
    "agent": "codex",
    "session_id": p.get("session_id") or p.get("thread_id", "unknown"),
    "event_type": type_map[hook],
    "tool_name": p.get("tool_name"),
    "tool_input_summary": summary(),
    "cwd": p.get("cwd"),
    "timestamp": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
}
pid = warp_pid()
if pid:
    event["terminal_pid"] = pid
apid = agent_pid()
if apid:
    event["agent_pid"] = apid
origin = os.environ.get("AI_ISLAND_ORIGIN", "")
if origin:
    event["origin"] = origin
if hook == "Stop":
    event["status"] = "done"
    reply = p.get("last_assistant_message")
    if reply:
        event["assistant_reply"] = reply[:500]
elif hook == "UserPromptSubmit":
    event["user_prompt"] = (p.get("prompt") or "")[:300]
elif hook == "PreToolUse" and p.get("tool_name") == "update_plan":
    # Codex plan tool ≈ todo list; statuses: pending/in_progress/completed.
    status_map = {"completed": "done", "in_progress": "in_progress", "pending": "open"}
    plan = tool_input.get("plan") or []
    if isinstance(plan, list):
        event["tasks"] = [
            {"subject": (t.get("step") or t.get("content") or "")[:120],
             "status": status_map.get(t.get("status"), "open")}
            for t in plan if isinstance(t, dict)
        ][:20]

print(hook)
print(json.dumps(event))
' 2>>"$LOG") || {
  code=$?
  [ "$code" -ne 3 ] && log "failed to parse hook payload (exit $code): $(printf '%s' "$payload" | head -c 300)"
  exit 0
}

hook_name=$(printf '%s' "$norm" | head -n1)
event_json=$(printf '%s' "$norm" | tail -n +2)

# Permission requests may sit until the user notices — give them an hour.
MAXT=590
[ "$hook_name" = "PermissionRequest" ] && MAXT=3550
resp=$(printf '%s' "$event_json" | curl -s --max-time "$MAXT" -X POST \
  -H 'Content-Type: application/json' --data-binary @- "$URL") || {
  log "AI Island unreachable on port $PORT (is the app running?)"
  exit 0
}

if [ "$hook_name" = "PermissionRequest" ] && [ -n "$resp" ]; then
  printf '%s' "$resp" | /usr/bin/python3 -c '
import json, sys
try:
    r = json.load(sys.stdin)
except Exception:
    sys.exit(0)
d = r.get("decision")
if d == "allow":
    out = {"hookSpecificOutput": {"hookEventName": "PermissionRequest",
                                  "decision": {"behavior": "allow"}}}
elif d == "deny":
    out = {"hookSpecificOutput": {"hookEventName": "PermissionRequest",
                                  "decision": {"behavior": "deny",
                                               "message": r.get("reason") or "Denied from AI Island"}}}
else:
    sys.exit(0)  # no decision — Codex shows its own prompt
print(json.dumps(out))
' || log "failed to map server response: $resp"
fi
exit 0
