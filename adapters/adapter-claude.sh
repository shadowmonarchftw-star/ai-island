#!/bin/bash
# AI Island adapter for Claude Code hooks.
# Wired to: SessionStart, SessionEnd, PreToolUse, PermissionRequest,
# Notification, Stop.
# PermissionRequest blocks on the AI Island GUI; the decision is echoed in
# Claude Code's hookSpecificOutput.decision.behavior shape. PreToolUse is
# report-only (no output → normal permission flow applies).
set -u
PORT="${ISLAND_PORT:-43117}"
URL="http://127.0.0.1:${PORT}/event"
LOG="$HOME/Library/Logs/AIIsland/adapter.log"
[ "$(uname)" = "Darwin" ] || LOG="$HOME/.aiisland/adapter.log"   # Linux/remote hosts
mkdir -p "$(dirname "$LOG")" 2>/dev/null

log() { echo "$(date -u +%FT%TZ) [claude] $*" >> "$LOG"; }

# Escape hatch: another controller owns this run (also honors Open Island's var).
[ -n "${AI_ISLAND_SKIP:-}${OPEN_ISLAND_SKIP_HOOKS:-}" ] && exit 0

# Detect the hosting terminal/IDE from our own environment. TERM_PROGRAM is
# authoritative (set per-shell, immune to GUI env inheritance leaks);
# per-app vars are fallback only. Claude desktop entrypoint checked first.
detect_origin() {
  [ -n "${SSH_CONNECTION:-}" ] && { echo "ssh"; return; }
  case "${CLAUDE_CODE_ENTRYPOINT:-}" in claude-desktop) echo "claude-desktop"; return;; esac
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
    "SessionEnd": "session_end",
    "PreToolUse": "tool_start",
    "PermissionRequest": "permission_request",
    "PostToolUse": "tool_end",
    "Notification": "notification",
    "Stop": "notification",
    "UserPromptSubmit": "notification",
}
if hook not in type_map:
    sys.exit(3)

tool_input = p.get("tool_input") or {}
def summary():
    for key in ("command", "file_path", "path", "prompt", "url", "pattern"):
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

def model_name():
    # The hook payload sometimes carries the model directly; otherwise the
    # transcript most recent assistant message does. Read only the tail so a
    # large transcript stays cheap.
    m = p.get("model")
    if isinstance(m, str) and m:
        return m
    tp = p.get("transcript_path")
    if not (tp and os.path.exists(tp)):
        return None
    try:
        with open(tp, "rb") as f:
            f.seek(0, 2)
            size = f.tell()
            f.seek(max(0, size - 65536))
            chunk = f.read().decode("utf-8", "replace")
        for line in reversed(chunk.splitlines()):
            try:
                o = json.loads(line)
            except Exception:
                continue
            mm = o.get("model") or (o.get("message") or {}).get("model")
            if isinstance(mm, str) and mm and mm != "<synthetic>":
                return mm
    except Exception:
        pass
    return None

def always_rule():
    # Claude Code computes the exact rule its own "do not ask again" option
    # would persist and ships it in the payload as permission_suggestions,
    # already in addRules shape. Use it verbatim rather than guessing: it
    # matches what the terminal offers, it scopes compound commands the way
    # Claude Code decided to, and there is no heuristic to drift.
    sugg = p.get("permission_suggestions")
    if not isinstance(sugg, list) or not sugg:
        return None
    keep = [s for s in sugg
            if isinstance(s, dict) and s.get("type") == "addRules" and s.get("rules")]
    return keep or None

def rule_label(suggestions):
    # One readable line naming every rule that would be persisted.
    parts = []
    for s in suggestions:
        for r in s.get("rules", []):
            name = r.get("toolName") or "?"
            body = r.get("ruleContent")
            parts.append(name + "(" + body + ")" if body else name)
    if not parts:
        return None
    head = parts[0]
    if len(head) > 60:
        head = head[:57] + "..."
    return head if len(parts) == 1 else head + " +%d more" % (len(parts) - 1)

chain = proc_chain()
def warp_pid():
    return next((pid for pid, comm in chain if "Warp" in comm), None)

def agent_pid():
    # Nearest ancestor that is the agent binary itself, for liveness probes.
    return next((pid for pid, comm in chain
                 if "claude" in os.path.basename(comm).lower()), None)

event = {
    "agent": "claude-code",
    "session_id": p.get("session_id", "unknown"),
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
mdl = model_name()
if mdl:
    event["model"] = mdl

rule = always_rule() if hook == "PermissionRequest" else None
label = rule_label(rule) if rule else None
if label:
    event["always_rule"] = label
else:
    rule = None      # nothing nameable: hide the button rather than guess

if hook == "SessionStart":
    title = p.get("session_title")
    if title:
        event["session_title"] = title[:120]
elif hook == "UserPromptSubmit":
    event["user_prompt"] = (p.get("prompt") or "")[:300]
elif hook == "Stop":
    event["status"] = "done"
    reply = p.get("last_assistant_message")
    if reply:
        event["assistant_reply"] = reply[:500]
elif hook == "PreToolUse" and p.get("tool_name") == "AskUserQuestion":
    # Surface the question on the island with clickable options. The chosen
    # answer rides back as a deny reason ("The user answered: X") which the
    # model receives as feedback — the terminal prompt is skipped.
    hook = "AskUserQuestion"
    event["event_type"] = "permission_request"
    questions = tool_input.get("questions") or []
    if questions and isinstance(questions[0], dict):
        q = questions[0]
        event["tool_input_summary"] = (q.get("question") or "")[:300]
        opts = [(o.get("label") or "")[:80] for o in (q.get("options") or [])
                if isinstance(o, dict) and o.get("label")]
        if opts:
            event["question_options"] = opts[:6]
elif hook == "PreToolUse" and p.get("tool_name") == "TodoWrite":
    status_map = {"completed": "done", "in_progress": "in_progress", "pending": "open"}
    todos = tool_input.get("todos") or []
    if isinstance(todos, list):
        event["tasks"] = [
            {"subject": (t.get("content") or t.get("subject") or "")[:120],
             "status": status_map.get(t.get("status"), "open")}
            for t in todos if isinstance(t, dict)
        ][:20]
elif hook == "Notification":
    ntype = p.get("notification_type", "")
    # idle_prompt just means "turn over, user typing next" — NOT attention.
    if ntype in ("permission_prompt", "agent_needs_input", "elicitation_dialog"):
        event["status"] = "waiting"
    elif ntype == "agent_completed":
        event["status"] = "done"
    event["tool_input_summary"] = (p.get("message") or "")[:300]

print(hook)
print(json.dumps(rule) if rule else "")
print(json.dumps(event))
' 2>>"$LOG") || {
  code=$?
  [ "$code" -ne 3 ] && log "failed to parse hook payload (exit $code): $(printf '%s' "$payload" | head -c 300)"
  exit 0
}

hook_name=$(printf '%s' "$norm" | head -n1)
# Line 2 is the always-allow rule (empty when there is none), event from 3 on.
rule_json=$(printf '%s' "$norm" | sed -n '2p')
event_json=$(printf '%s' "$norm" | tail -n +3)

# Permission requests may sit until the user notices — give them an hour.
MAXT=590
case "$hook_name" in PermissionRequest|AskUserQuestion) MAXT=3550;; esac
resp=$(printf '%s' "$event_json" | curl -s --max-time "$MAXT" -X POST \
  -H 'Content-Type: application/json' --data-binary @- "$URL") || {
  log "AI Island unreachable on port $PORT (is the app running?)"
  exit 0
}

if [ "$hook_name" = "AskUserQuestion" ] && [ -n "$resp" ]; then
  printf '%s' "$resp" | /usr/bin/python3 -c '
import json, sys
try:
    r = json.load(sys.stdin)
except Exception:
    sys.exit(0)
if r.get("decision") == "deny" and r.get("reason"):
    out = {"hookSpecificOutput": {"hookEventName": "PreToolUse",
                                  "permissionDecision": "deny",
                                  "permissionDecisionReason": r["reason"]}}
    print(json.dumps(out))
# allow/none: silent — the question renders in the terminal as usual.
' || log "failed to map question response: $resp"
elif [ "$hook_name" = "PermissionRequest" ] && [ -n "$resp" ]; then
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
elif d == "allow_always":
    # Allow now and persist the same narrow rule the island displayed, into
    # .claude/settings.local.json (gitignored -- never the shared project file).
    try:
        rule = json.loads(sys.argv[1]) if len(sys.argv) > 1 and sys.argv[1] else None
    except Exception:
        rule = None
    if not rule:
        out = {"hookSpecificOutput": {"hookEventName": "PermissionRequest",
                                      "decision": {"behavior": "allow"}}}
    else:
        # rule is Claude Code own permission_suggestions list, passed straight
        # back so the persisted rules are exactly what it would have written.
        out = {"hookSpecificOutput": {"hookEventName": "PermissionRequest",
               "decision": {"behavior": "allow", "permissionUpdates": rule}}}
elif d == "deny":
    out = {"hookSpecificOutput": {"hookEventName": "PermissionRequest",
                                  "decision": {"behavior": "deny"}}}
else:
    sys.exit(0)  # no decision — Claude Code shows its own prompt
print(json.dumps(out))
' "$rule_json" || log "failed to map server response: $resp"
fi
exit 0
