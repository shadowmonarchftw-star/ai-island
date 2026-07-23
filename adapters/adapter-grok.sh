#!/bin/bash
# AI Island adapter for Grok CLI hooks.
# Grok uses a Claude-Code-style hooks system but a camelCase payload
# (hookEventName, sessionId, toolName, toolInput, transcriptPath). It runs in
# always-approve mode with no permission/decision hook, so this adapter is
# report-only: it POSTs activity and never blocks. Wire in ~/.grok/hooks/.
set -u
PORT="${ISLAND_PORT:-43117}"
URL="http://127.0.0.1:${PORT}/event"
LOG="$HOME/Library/Logs/AIIsland/adapter.log"
[ "$(uname)" = "Darwin" ] || LOG="$HOME/.aiisland/adapter.log"
mkdir -p "$(dirname "$LOG")" 2>/dev/null

log() { echo "$(date -u +%FT%TZ) [grok] $*" >> "$LOG"; }

[ -n "${AI_ISLAND_SKIP:-}${OPEN_ISLAND_SKIP_HOOKS:-}" ] && exit 0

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
  echo ""
}
AI_ISLAND_ORIGIN=$(detect_origin)
export AI_ISLAND_ORIGIN

payload=$(cat)

event_json=$(printf '%s' "$payload" | /usr/bin/python3 -c '
import json, os, sys
from datetime import datetime, timezone

p = json.loads(sys.stdin.read())
hook = p.get("hookEventName", "")

type_map = {
    "session_start": "session_start",
    "session_end": "session_end",
    "pre_tool_use": "tool_start",
    "post_tool_use": "tool_end",
    "user_prompt_submit": "notification",
    "notification": "notification",
    "stop": "notification",
}
if hook not in type_map:
    sys.exit(3)

tool_input = p.get("toolInput") or {}
def summary():
    for key in ("command", "file_path", "path", "pattern", "query", "url"):
        v = tool_input.get(key)
        if isinstance(v, str) and v:
            return v[:300]
    s = json.dumps(tool_input)
    return s[:300] if s != "{}" else ""

grok_home = os.environ.get("GROK_HOME") or os.path.expanduser("~/.grok")

def model_name():
    # The model is not in the payload; the sessions summary.json sibling of the
    # transcript carries current_model_id.
    tp = p.get("transcriptPath")
    if tp:
        sp = os.path.join(os.path.dirname(tp), "summary.json")
        try:
            m = json.load(open(sp)).get("current_model_id")
            if isinstance(m, str) and m:
                return m
        except Exception:
            pass
    return None

def agent_pid():
    # active_sessions.json maps the session id to the live grok pid.
    try:
        arr = json.load(open(os.path.join(grok_home, "active_sessions.json")))
        for s in arr:
            if s.get("session_id") == p.get("sessionId"):
                return s.get("pid")
    except Exception:
        pass
    return None

event = {
    "agent": "grok",
    "session_id": p.get("sessionId", "unknown"),
    "event_type": type_map[hook],
    "tool_name": p.get("toolName"),
    "tool_input_summary": summary(),
    "cwd": p.get("cwd") or p.get("workspaceRoot"),
    "timestamp": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
}
apid = agent_pid()
if apid:
    event["agent_pid"] = apid
origin = os.environ.get("AI_ISLAND_ORIGIN", "")
if origin:
    event["origin"] = origin
mdl = model_name()
if mdl:
    event["model"] = mdl

if hook == "user_prompt_submit":
    raw = p.get("prompt") or ""
    # Grok wraps the prompt in <user_query> ... </user_query>.
    raw = raw.replace("<user_query>", "").replace("</user_query>", "").strip()
    event["user_prompt"] = raw[:300]
elif hook == "stop":
    event["status"] = "done"
    reply = p.get("lastAssistantMessage")
    if reply:
        event["assistant_reply"] = reply[:500]

print(json.dumps(event))
' 2>>"$LOG") || {
  code=$?
  [ "$code" -ne 3 ] && log "failed to parse hook payload (exit $code): $(printf '%s' "$payload" | head -c 300)"
  exit 0
}

# Report-only: fire the event and move on (Grok cannot be gated from here).
curl -s -m 3 -X POST "$URL" -H 'Content-Type: application/json' \
     -d "$event_json" >/dev/null 2>>"$LOG" || true
exit 0
