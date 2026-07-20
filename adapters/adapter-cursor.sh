#!/bin/bash
# AI Island adapter for Cursor agent hooks (~/.cursor/hooks.json, version 1).
# Wired to: beforeSubmitPrompt, beforeShellExecution, beforeMCPExecution,
# beforeReadFile, afterFileEdit, stop.
# beforeShellExecution / beforeMCPExecution block on the AI Island GUI and
# answer in Cursor's directive shape:
#   {"continue": true, "permission": "allow"|"deny", "agentMessage": "..."}
# No output = Cursor's own flow continues.
set -u
PORT="${ISLAND_PORT:-43117}"
URL="http://127.0.0.1:${PORT}/event"
LOG="$HOME/Library/Logs/AIIsland/adapter.log"
[ "$(uname)" = "Darwin" ] || LOG="$HOME/.aiisland/adapter.log"   # Linux/remote hosts
mkdir -p "$(dirname "$LOG")" 2>/dev/null

log() { echo "$(date -u +%FT%TZ) [cursor] $*" >> "$LOG"; }

[ -n "${AI_ISLAND_SKIP:-}${OPEN_ISLAND_SKIP_HOOKS:-}" ] && exit 0

payload=$(cat)

norm=$(printf '%s' "$payload" | /usr/bin/python3 -c '
import json, os, sys
from datetime import datetime, timezone

raw = sys.stdin.read()
p = json.loads(raw)
hook = p.get("hook_event_name", "")

type_map = {
    "beforeSubmitPrompt": "notification",
    "beforeShellExecution": "permission_request",
    "beforeMCPExecution": "permission_request",
    "beforeReadFile": "tool_start",
    "afterFileEdit": "tool_end",
    "stop": "notification",
}
if hook not in type_map:
    sys.exit(3)

roots = p.get("workspace_roots") or []
cwd = p.get("cwd") or (roots[0] if roots else None)

event = {
    "agent": "cursor",
    "session_id": p.get("conversation_id", "unknown"),
    "event_type": type_map[hook],
    "cwd": cwd,
    "origin": "cursor",
    "timestamp": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
}

if hook == "beforeSubmitPrompt":
    event["user_prompt"] = (p.get("prompt") or "")[:300]
elif hook == "beforeShellExecution":
    event["tool_name"] = "Shell"
    event["tool_input_summary"] = (p.get("command") or "")[:300]
elif hook == "beforeMCPExecution":
    event["tool_name"] = "MCP: " + (p.get("tool_name") or p.get("server") or "tool")
    ti = p.get("tool_input")
    event["tool_input_summary"] = (ti if isinstance(ti, str) else json.dumps(ti or {}))[:300]
elif hook == "beforeReadFile":
    event["tool_name"] = "Read"
    event["tool_input_summary"] = (p.get("file_path") or "")[:300]
elif hook == "afterFileEdit":
    event["tool_name"] = "Edit"
    event["tool_input_summary"] = (p.get("file_path") or "")[:300]
elif hook == "stop":
    event["status"] = "done"

print(hook)
print(json.dumps(event))
' 2>>"$LOG") || {
  code=$?
  [ "$code" -ne 3 ] && log "failed to parse hook payload (exit $code): $(printf '%s' "$payload" | head -c 300)"
  exit 0
}

hook_name=$(printf '%s' "$norm" | head -n1)
event_json=$(printf '%s' "$norm" | tail -n +2)

MAXT=590
case "$hook_name" in beforeShellExecution|beforeMCPExecution) MAXT=3550;; esac
resp=$(printf '%s' "$event_json" | curl -s --max-time "$MAXT" -X POST \
  -H 'Content-Type: application/json' --data-binary @- "$URL") || {
  log "AI Island unreachable on port $PORT (is the app running?)"
  exit 0
}

case "$hook_name" in
  beforeShellExecution|beforeMCPExecution)
    [ -n "$resp" ] && printf '%s' "$resp" | /usr/bin/python3 -c '
import json, sys
try:
    r = json.load(sys.stdin)
except Exception:
    sys.exit(0)
d = r.get("decision")
if d == "allow":
    print(json.dumps({"continue": True, "permission": "allow"}))
elif d == "deny":
    print(json.dumps({"continue": True, "permission": "deny",
                      "agentMessage": r.get("reason") or "Denied from AI Island"}))
# none: stay silent, Cursor prompts as usual.
' || log "failed to map server response: $resp"
    ;;
esac
exit 0
