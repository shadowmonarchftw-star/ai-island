"""AI Island universal hook adapter (Windows) — stdlib only.

Usage in hook configs:  python C:\\path\\to\\adapter.py <claude|codex|gemini>
Reads the agent's hook payload on stdin, POSTs a normalized event to the AI
Island app, and for blocking hooks echoes the agent's decision JSON. Always
exits 0; failures are logged to ~/.aiisland/adapter.log so a broken adapter
never wedges the agent.
"""
import json
import os
import sys
import urllib.request
from datetime import datetime, timezone

PORT = os.environ.get("ISLAND_PORT", "43117")
URL = f"http://127.0.0.1:{PORT}/event"
LOG = os.path.join(os.path.expanduser("~"), ".aiisland", "adapter.log")


def log(msg):
    try:
        os.makedirs(os.path.dirname(LOG), exist_ok=True)
        with open(LOG, "a", encoding="utf-8") as f:
            f.write(f"{datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')} {msg}\n")
    except OSError:
        pass


TYPE_MAPS = {
    "claude": {
        "SessionStart": "session_start", "SessionEnd": "session_end",
        "PreToolUse": "tool_start", "PermissionRequest": "permission_request",
        "PostToolUse": "tool_end", "Notification": "notification",
        "Stop": "notification", "UserPromptSubmit": "notification",
    },
    "codex": {
        "SessionStart": "session_start", "PreToolUse": "tool_start",
        "PermissionRequest": "permission_request", "PostToolUse": "tool_end",
        "Stop": "notification", "UserPromptSubmit": "notification",
    },
    "gemini": {
        "SessionStart": "session_start", "SessionEnd": "session_end",
        "BeforeTool": "tool_start", "AfterTool": "tool_end",
        "Notification": "notification", "BeforeAgent": "notification",
        "AfterAgent": "notification",
    },
    "cursor": {
        "beforeSubmitPrompt": "notification",
        "beforeShellExecution": "permission_request",
        "beforeMCPExecution": "permission_request",
        "beforeReadFile": "tool_start",
        "afterFileEdit": "tool_end",
        "stop": "notification",
    },
}
AGENT_ID = {"claude": "claude-code", "codex": "codex", "gemini": "gemini",
            "cursor": "cursor", "grok": "grok"}


def summary_of(tool_input):
    cmd = tool_input.get("command")
    if isinstance(cmd, list):
        return " ".join(str(c) for c in cmd)[:300]
    for key in ("command", "file_path", "path", "prompt", "url", "pattern",
                "description", "patch"):
        v = tool_input.get(key)
        if isinstance(v, str) and v:
            return v[:300]
    s = json.dumps(tool_input)
    return s[:300] if s != "{}" else ""


def detect_origin():
    env = os.environ
    if env.get("SSH_CONNECTION"):
        return "ssh"
    tp = (env.get("TERM_PROGRAM") or "").lower()
    if tp == "vscode":
        return "cursor" if env.get("CURSOR_TRACE_ID") else "vscode"
    if "warp" in tp:
        return "warp"
    if env.get("TERMINAL_EMULATOR", "").lower().find("jetbrains") >= 0:
        return "jetbrains"
    return None


def model_name(p):
    """Model id from the hook payload, or the latest assistant message in the
    transcript. Reads only the tail so a large transcript stays cheap."""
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


def host_of(url):
    s = url.split("://", 1)
    h = s[1] if len(s) > 1 else s[0]
    h = h.split("/", 1)[0].split("?", 1)[0]
    return h.split("@")[-1].split(":")[0]


def always_rule(tool, tool_input):
    """Narrowest rule that would stop this exact request from asking again,
    as Claude Code addRules {toolName, ruleContent}. None when we cannot name
    one — the island then hides the button rather than offering a grant it
    cannot describe."""
    if not tool:
        return None
    if tool == "Bash":
        cmd = (tool_input.get("command") or "").strip()
        # Bash rules match the whole command string, so a prefix only means
        # something for a single simple command.
        for bad in ("\n", "&&", "||", ";", "|", "$(", "`", ">", "<"):
            if bad in cmd:
                return None
        toks = cmd.split()
        if not toks or "=" in toks[0]:      # leading VAR=value assignment
            return None
        parts = [toks[0]]
        if len(toks) > 1 and not toks[1].startswith("-") and "/" not in toks[1]:
            parts.append(toks[1])
        return {"toolName": "Bash", "ruleContent": " ".join(parts) + ":*"}
    if tool == "WebFetch":
        h = host_of(tool_input.get("url") or "")
        return {"toolName": "WebFetch", "ruleContent": "domain:" + h} if h else None
    if tool in ("Read", "Edit", "Write", "Glob", "Grep", "NotebookEdit"):
        d = os.path.dirname(tool_input.get("file_path") or tool_input.get("path") or "")
        return {"toolName": tool, "ruleContent": d + "/**"} if d else None
    # MCP and other tools expose no sub-granularity.
    return {"toolName": tool, "ruleContent": None}


def rule_label(r):
    if r.get("ruleContent"):
        return r["toolName"] + "(" + r["ruleContent"] + ")"
    return r["toolName"]


def build_event_grok(p):
    """Grok CLI uses camelCase keys and snake_case event values, always-approve
    (no permission hook), model in the session summary.json. Report-only."""
    tmap = {"session_start": "session_start", "session_end": "session_end",
            "pre_tool_use": "tool_start", "post_tool_use": "tool_end",
            "user_prompt_submit": "notification", "notification": "notification",
            "stop": "notification"}
    hook = p.get("hookEventName", "")
    if hook not in tmap:
        return None, hook
    ti = p.get("toolInput") or {}
    summary = ""
    for k in ("command", "file_path", "path", "pattern", "query", "url"):
        v = ti.get(k)
        if isinstance(v, str) and v:
            summary = v[:300]
            break
    grok_home = os.environ.get("GROK_HOME") or os.path.expanduser("~/.grok")
    model = None
    tp = p.get("transcriptPath")
    if tp:
        try:
            model = json.load(open(os.path.join(os.path.dirname(tp), "summary.json"))).get("current_model_id")
        except Exception:
            model = None
    apid = None
    try:
        for s in json.load(open(os.path.join(grok_home, "active_sessions.json"))):
            if s.get("session_id") == p.get("sessionId"):
                apid = s.get("pid")
                break
    except Exception:
        pass
    ev = {
        "agent": "grok",
        "session_id": p.get("sessionId", "unknown"),
        "event_type": tmap[hook],
        "tool_name": p.get("toolName"),
        "tool_input_summary": summary,
        "cwd": p.get("cwd") or p.get("workspaceRoot"),
        "timestamp": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    }
    if apid:
        ev["agent_pid"] = apid
    if model:
        ev["model"] = model
    if hook == "user_prompt_submit":
        raw = (p.get("prompt") or "").replace("<user_query>", "").replace("</user_query>", "").strip()
        ev["user_prompt"] = raw[:300]
    elif hook == "stop":
        ev["status"] = "done"
        if p.get("lastAssistantMessage"):
            ev["assistant_reply"] = p["lastAssistantMessage"][:500]
    return ev, hook


def build_event(agent, p):
    if agent == "grok":
        return build_event_grok(p)
    hook = p.get("hook_event_name", "")
    tmap = TYPE_MAPS[agent]
    if hook not in tmap:
        return None, None
    tool_input = p.get("tool_input") or {}
    roots = p.get("workspace_roots") or []
    ev = {
        "agent": AGENT_ID[agent],
        "session_id": p.get("session_id") or p.get("conversation_id")
                      or p.get("thread_id") or "unknown",
        "event_type": tmap[hook],
        "tool_name": p.get("tool_name"),
        "tool_input_summary": summary_of(tool_input),
        "cwd": p.get("cwd") or (roots[0] if roots else None),
        "timestamp": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    }
    ppid = os.getppid()
    if ppid > 1:
        ev["agent_pid"] = ppid
    origin = detect_origin()
    if origin and agent != "cursor":
        ev["origin"] = origin
    mdl = model_name(p)
    if mdl:
        ev["model"] = mdl
    if agent == "claude" and hook == "PermissionRequest":
        r = always_rule(p.get("tool_name"), tool_input)
        if r:
            ev["always_rule"] = rule_label(r)
            ev["_rule"] = r          # stripped before POST; used to build the reply
    if agent == "cursor":
        if hook == "beforeSubmitPrompt":
            ev["user_prompt"] = (p.get("prompt") or "")[:300]
        elif hook == "beforeShellExecution":
            ev["tool_name"] = "Shell"
            ev["tool_input_summary"] = (p.get("command") or "")[:300]
        elif hook == "beforeMCPExecution":
            ev["tool_name"] = "MCP: " + (p.get("tool_name") or p.get("server") or "tool")
        elif hook in ("beforeReadFile", "afterFileEdit"):
            ev["tool_name"] = "Read" if hook == "beforeReadFile" else "Edit"
            ev["tool_input_summary"] = (p.get("file_path") or "")[:300]
        elif hook == "stop":
            ev["status"] = "done"
        return ev, hook
    if hook == "SessionStart" and p.get("session_title"):
        ev["session_title"] = p["session_title"][:120]
    elif hook == "UserPromptSubmit":
        ev["user_prompt"] = (p.get("prompt") or "")[:300]
    elif hook == "BeforeAgent":
        ev["user_prompt"] = (p.get("prompt") or "")[:300]
    elif hook == "AfterAgent":
        ev["status"] = "done"
        if p.get("prompt_response"):
            ev["assistant_reply"] = p["prompt_response"][:500]
    elif hook == "Stop":
        ev["status"] = "done"
        if p.get("last_assistant_message"):
            ev["assistant_reply"] = p["last_assistant_message"][:500]
    elif hook == "Notification":
        ntype = p.get("notification_type", "")
        if ntype in ("permission_prompt", "idle_prompt", "agent_needs_input",
                     "elicitation_dialog", "ToolPermission"):
            ev["status"] = "waiting"
        elif ntype == "agent_completed":
            ev["status"] = "done"
        ev["tool_input_summary"] = (p.get("message") or "")[:300]
    elif hook == "PreToolUse" and p.get("tool_name") in ("TodoWrite", "update_plan"):
        smap = {"completed": "done", "in_progress": "in_progress", "pending": "open"}
        items = tool_input.get("todos") or tool_input.get("plan") or []
        if isinstance(items, list):
            ev["tasks"] = [
                {"subject": (t.get("content") or t.get("step") or t.get("subject") or "")[:120],
                 "status": smap.get(t.get("status"), "open")}
                for t in items if isinstance(t, dict)][:20]
    return ev, hook


def decision_json(agent, hook, resp, rule=None):
    d = resp.get("decision")
    if d == "allow_always" and hook == "PermissionRequest":
        # Allow now and persist the same narrow rule the island displayed,
        # into settings.local.json (gitignored, never the shared project file).
        dec = {"behavior": "allow"}
        if rule:
            entry = {"toolName": rule["toolName"]}
            if rule.get("ruleContent"):
                entry["ruleContent"] = rule["ruleContent"]
            dec["permissionUpdates"] = [{"type": "addRules", "rules": [entry],
                                         "behavior": "allow",
                                         "destination": "localSettings"}]
        return {"hookSpecificOutput": {"hookEventName": "PermissionRequest",
                                       "decision": dec}}
    if d not in ("allow", "deny"):
        return None
    if agent == "cursor" and hook in ("beforeShellExecution", "beforeMCPExecution"):
        out = {"continue": True, "permission": d}
        if d == "deny":
            out["agentMessage"] = resp.get("reason") or "Denied from AI Island"
        return out
    if agent == "gemini" and hook == "BeforeTool":
        out = {"decision": d}
        if d == "deny":
            out["reason"] = resp.get("reason") or "Denied from AI Island"
        return out
    if hook == "PermissionRequest":
        dec = {"behavior": d}
        if d == "deny" and agent == "codex":
            dec["message"] = resp.get("reason") or "Denied from AI Island"
        return {"hookSpecificOutput": {"hookEventName": "PermissionRequest",
                                      "decision": dec}}
    return None


def main():
    if os.environ.get("AI_ISLAND_SKIP") or os.environ.get("OPEN_ISLAND_SKIP_HOOKS"):
        return
    agent = sys.argv[1] if len(sys.argv) > 1 else ""
    if agent not in TYPE_MAPS and agent != "grok":
        log(f"bad agent arg: {agent!r}")
        return
    raw = sys.stdin.read()
    try:
        payload = json.loads(raw)
    except json.JSONDecodeError:
        log(f"[{agent}] unparseable payload: {raw[:200]}")
        return
    ev, hook = build_event(agent, payload)
    if ev is None:
        return
    rule = ev.pop("_rule", None)      # local only — never goes over the wire
    # Blocking hooks may sit until the user notices — give them an hour.
    max_wait = 3550 if hook in ("PermissionRequest", "BeforeTool",
                                "beforeShellExecution", "beforeMCPExecution") else 590
    try:
        req = urllib.request.Request(URL, data=json.dumps(ev).encode(),
                                     headers={"Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=max_wait) as r:
            resp = json.load(r)
    except Exception as e:
        log(f"[{agent}] AI Island unreachable: {e}")
        return
    out = decision_json(agent, hook, resp, rule)
    if out:
        print(json.dumps(out))


if __name__ == "__main__":
    try:
        main()
    except Exception as e:
        log(f"adapter crash: {e}")
    sys.exit(0)
