"""AI Island (Windows) — core: event store, HTTP server, file watchers.

Same protocol as the macOS app: adapters POST normalized events to
http://127.0.0.1:43117/event; permission requests hold the HTTP response
open until the user clicks Allow/Deny (or POST /decide). Stdlib only.
"""
import json
import os
import re
import shlex
import subprocess
import threading
import time
import uuid
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("ISLAND_PORT", "43117"))
HOME = os.path.expanduser("~")
LOG_PATH = os.path.join(HOME, ".aiisland", "app.log")

AGENT_NAMES = {
    "claude-code": "Claude Code",
    "codex": "Codex",
    "gemini": "Gemini",
    "antigravity": "Antigravity",
    "cursor": "Cursor",
    "opencode": "OpenCode",
    "grok": "Grok",
}
GEMINI_GATED = {"run_shell_command", "write_file", "replace"}
ORIGIN_APPS = {
    "codex-desktop": "ChatGPT",
    "antigravity": "Antigravity",
    "antigravity-ide": "Antigravity IDE",
}


CONFIG_PATH = os.path.join(HOME, ".aiisland", "config.json")


def load_config():
    try:
        with open(CONFIG_PATH, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, json.JSONDecodeError):
        return {}


def save_config(cfg):
    try:
        os.makedirs(os.path.dirname(CONFIG_PATH), exist_ok=True)
        with open(CONFIG_PATH, "w", encoding="utf-8") as f:
            json.dump(cfg, f, indent=2)
    except OSError:
        pass


def hook_health():
    """[(agent, ok, detail)] — mirrors the macOS HookHealth checks."""
    adapter = os.path.join(HOME, ".aiisland", "adapter.py")
    out = []
    for agent, path in [
        ("Claude Code", os.path.join(HOME, ".claude", "settings.json")),
        ("Codex CLI", os.path.join(HOME, ".codex", "hooks.json")),
        ("Gemini CLI", os.path.join(HOME, ".gemini", "settings.json")),
        ("Cursor", os.path.join(HOME, ".cursor", "hooks.json")),
    ]:
        try:
            with open(path, encoding="utf-8") as f:
                text = f.read()
            json.loads(text)
            ok = adapter.replace("\\", "\\\\") in text or adapter in text
            out.append((agent, ok, "hooks wired" if ok else "our entries missing (run install_hooks.py)"))
        except FileNotFoundError:
            out.append((agent, False, "no config (run install_hooks.py)"))
        except (OSError, json.JSONDecodeError):
            out.append((agent, False, "config unreadable/invalid"))
    plugin = os.path.join(HOME, ".config", "opencode", "plugins", "ai-island.js")
    out.append(("OpenCode", os.path.exists(plugin),
                "plugin installed" if os.path.exists(plugin) else "plugin not installed"))
    return out


def log(msg):
    line = f"{datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')} {msg}\n"
    try:
        os.makedirs(os.path.dirname(LOG_PATH), exist_ok=True)
        with open(LOG_PATH, "a", encoding="utf-8") as f:
            f.write(line)
    except OSError:
        pass


def pretty_model(raw):
    """Short label from a raw model id — mirrors the macOS prettyModelName.
    claude-opus-4-8 -> Opus 4.8, gpt-5.5 -> GPT-5.5, gemini-2.5-pro -> Gemini 2.5 Pro."""
    if not raw:
        return raw
    i = raw.lower()
    if i.startswith("claude"):
        for fam in ("opus", "sonnet", "haiku"):
            if fam in i:
                tail = i.split(fam, 1)[1].lstrip("-")
                digits = ""
                for ch in tail:
                    if ch.isdigit() or ch in "-.":
                        digits += ch
                    else:
                        break
                num = digits.replace("-", ".")
                return fam.capitalize() + ((" " + num) if num else "")
        return raw
    if i.startswith(("gpt", "o1", "o3", "codex")):
        return raw.upper().replace("CODEX-", "")
    if i.startswith("gemini"):
        return " ".join(part.upper() if len(part) <= 2 else part.capitalize()
                        for part in raw.split("-"))
    return raw


def activity_line(tool, summary):
    t = (tool or "").lower()
    first = (summary or "").split("\n", 1)[0]
    short = first[:70]
    fname = os.path.basename(first.strip()) if first else ""
    if t in ("bash", "run_shell_command", "shell", "exec_command", "local_shell_call", "run_command"):
        return f"Running: {short}" if short else "Running a command"
    if t in ("edit", "write", "write_file", "replace", "apply_patch", "code_action", "notebookedit"):
        return f"Editing {fname}" if fname else "Editing files"
    if t in ("read", "read_file", "view_file", "read_many_files"):
        return f"Reading {fname}" if fname else "Reading files"
    if t in ("grep", "grep_search", "search_file_content", "glob"):
        return f"Searching: {short}" if short else "Searching code"
    if t in ("list_directory", "ls"):
        return "Browsing files"
    if t in ("webfetch", "web_fetch", "websearch", "web_search", "google_web_search"):
        return "Fetching from the web"
    if t in ("todowrite", "update_plan"):
        return "Updating plan"
    if t in ("task", "agent"):
        return "Delegating to a subagent"
    if t == "generic":
        return short or "Working…"
    return f"Using {tool}"


def _indicates_progress(ev, etype):
    """Did the session carry on past a pending approval? A new permission
    request supersedes rather than settles, so it is excluded."""
    if etype in ("tool_start", "tool_end", "session_end"):
        return True
    if etype == "notification":
        return (ev.get("status") == "done" or ev.get("user_prompt")
                or ev.get("assistant_reply"))
    return False


# ------------------------------------------------ hookless agent detection
#
# hook_health() above only proves a config file *mentions* our adapter. Both
# Windows breakages so far passed that check green: the PowerShell quoting bug
# (path present, correctly spelled, did nothing when invoked) and the missing
# Codex `[features] hooks = true` flag. This is the live signal instead — an
# agent process is running and nothing has ever reached us from it.
#
# Deliberately not the macOS "no hooks" session rows: Win32 exposes no cheap
# way to read another process's working directory, so rows would be unlabeled,
# and WSL agents are invisible to a Win32 process list entirely.

_AGENT_EXE = {
    "claude": "claude-code",
    "codex": "codex",
    "gemini": "gemini",
    "opencode": "opencode",
}
# Agents that ship as scripts appear as `node ...\gemini` — matching only
# argv[0] would never see them.
_INTERPRETERS = {"node", "bun", "deno", "python", "pythonw", "python3",
                 "sh", "bash", "zsh", "cmd", "powershell", "pwsh", "ruby", "perl"}
_DROP_EXT = (".exe", ".cmd", ".bat", ".ps1", ".js", ".mjs", ".cjs")
# Windows has no console-window flash if we ask for none.
_NO_WINDOW = 0x08000000 if os.name == "nt" else 0


def _basename(token):
    for sep in ("\\", "/"):
        token = token.rsplit(sep, 1)[-1]
    token = token.strip('"').lower()
    for ext in _DROP_EXT:
        if token.endswith(ext):
            return token[: -len(ext)]
    return token


# npm installs a `claude.cmd` shim, but the shim is not the long-lived
# process — what actually runs is `node.exe ...\node_modules\@anthropic-ai\
# claude-code\cli.js`. So the package directory in the path is the only
# reliable marker for script-based agents. Codex ships a native binary, so
# argv[0] covers it.
_PATH_MARKERS = (
    ("claude-code", "claude-code"),
    ("gemini-cli", "gemini"),
    ("opencode", "opencode"),
)
# Our own adapter is invoked as `python adapter.py claude` — matching the
# agent name inside our own tooling would report a phantom every poll.
_NOT_AN_AGENT = ("adapter.py", "ai_island", "aiisland", "install_hooks")


def classify_command(cmdline):
    """Agent key for a process command line, or None if it isn't an agent."""
    if not cmdline or not cmdline.strip():
        return None
    low = cmdline.lower()
    if any(x in low for x in _NOT_AN_AGENT):
        return None
    try:
        # posix=False keeps Windows backslashes intact (posix mode eats them).
        tokens = shlex.split(cmdline, posix=False)
    except ValueError:
        tokens = cmdline.split()
    if not tokens:
        return None
    name = _basename(tokens[0])
    if name in _INTERPRETERS:
        for nxt in tokens[1:]:
            if nxt.strip('"').startswith(("-", "/")):
                continue           # a flag, not the script being run
            name = _basename(nxt)
            break
    if name in _AGENT_EXE:
        return _AGENT_EXE[name]
    for marker, agent in _PATH_MARKERS:
        if marker in low:
            return agent
    return None


def list_agent_processes():
    """{(agent_key, pid)} for agent processes running now.

    Uses CIM rather than `wmic`, which Windows 11 24H2 removed.
    """
    if os.name != "nt":
        return set()
    ps = (
        "Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | "
        "ForEach-Object { \"$($_.ProcessId)`t$($_.CommandLine)\" }"
    )
    try:
        out = subprocess.run(
            ["powershell", "-NoProfile", "-NonInteractive", "-Command", ps],
            capture_output=True, text=True, timeout=15,
            creationflags=_NO_WINDOW,
        ).stdout
    except (OSError, subprocess.SubprocessError) as e:
        log(f"process scan failed: {e}")
        return set()
    return parse_process_table(out)


def parse_process_table(text):
    """Parse `<pid>\\t<command line>` lines into {(agent_key, pid)}."""
    found = set()
    for line in (text or "").splitlines():
        pid, _, cmd = line.partition("\t")
        pid = pid.strip()
        if not pid.isdigit():
            continue
        agent = classify_command(cmd)
        if agent:
            found.add((agent, int(pid)))
    return found


class HooklessWatcher(threading.Thread):
    """Flags agents that are running while none of their hooks reach us."""

    # Each poll shells out to PowerShell, which is not free. Stay responsive
    # while processes are coming and going, back off once nothing moves.
    ACTIVE_POLL = 10
    IDLE_POLL = 30
    SETTLE_AFTER = 4        # consecutive identical scans before backing off
    # An agent whose hooks work announces itself almost immediately (Claude and
    # Codex both fire a session hook on start), so silence past this window is
    # a real signal rather than an agent someone left open without typing.
    GRACE = 120

    def __init__(self, store, lister=None):
        super().__init__(daemon=True)
        self.store = store
        self._lister = lister or list_agent_processes
        self._first_seen = {}      # (agent, pid) -> when we first saw it
        self.interval = self.ACTIVE_POLL
        self._unchanged = 0
        self._last_scan = None     # None, so the first scan always counts

    def run(self):
        while True:
            time.sleep(self.interval)
            try:
                self.poll()
            except Exception as e:
                log(f"hookless watcher error: {e}")

    def _adjust_cadence(self, found):
        if found == self._last_scan:
            self._unchanged += 1
        else:
            self._unchanged = 0
            self._last_scan = set(found)
        nxt = self.IDLE_POLL if self._unchanged >= self.SETTLE_AFTER else self.ACTIVE_POLL
        if nxt != self.interval:
            log(f"hookless cadence -> {nxt}s")
            self.interval = nxt

    def poll(self, now=None):
        now = now or time.time()
        found = self._lister()
        self._adjust_cadence(found)
        # Forget processes that exited, so a recycled pid restarts the clock.
        self._first_seen = {k: v for k, v in self._first_seen.items() if k in found}
        for key in found:
            self._first_seen.setdefault(key, now)
        stale = {
            agent
            for (agent, _pid), seen in self._first_seen.items()
            if now - seen >= self.GRACE and not self.store.seen_event_from(agent)
        }
        self.store.set_hookless(stale)
        return stale


class Store:
    """Thread-safe session board. Sessions keyed by 'agent:session_id'."""

    def __init__(self):
        self.lock = threading.Lock()
        self.sessions = {}   # key -> dict
        self.pending = {}    # request_id -> {"event": threading.Event, "decision": (str, str|None)}
        self.on_waiting = None   # callback(session dict)
        self.changed = threading.Event()
        self.ignored = set(load_config().get("ignored_sessions", []))
        self._save_timer = None
        # Agents we have ever received an event from, and those running with
        # no events at all — see HooklessWatcher.
        self.seen_agents = set()
        self.hookless = set()
        self._restore()

    def seen_event_from(self, agent):
        with self.lock:
            return agent in self.seen_agents

    def set_hookless(self, agents):
        with self.lock:
            if agents == self.hookless:
                return
            self.hookless = set(agents)
        if agents:
            log("hookless agents running: " + ", ".join(sorted(agents)))
        self._touch()

    STATE_PATH = os.environ.get("ISLAND_STATE_FILE") \
        or os.path.join(HOME, ".aiisland", "sessions.json")

    def _touch(self):
        self.changed.set()
        # Debounced persistence — the board survives app restarts.
        if self._save_timer:
            self._save_timer.cancel()
        self._save_timer = threading.Timer(3.0, self._save)
        self._save_timer.daemon = True
        self._save_timer.start()

    def _save(self):
        try:
            with self.lock:
                items = []
                for s in self.sessions.values():
                    c = {k: v for k, v in s.items() if k != "pending"}
                    items.append(c)
            os.makedirs(os.path.dirname(self.STATE_PATH), exist_ok=True)
            with open(self.STATE_PATH, "w", encoding="utf-8") as f:
                json.dump(items, f)
        except OSError as e:
            log(f"persist failed: {e}")

    def _restore(self):
        try:
            with open(self.STATE_PATH, encoding="utf-8") as f:
                items = json.load(f)
        except (OSError, json.JSONDecodeError):
            return
        cutoff = time.time() - 48 * 3600
        for s in items:
            key = s.get("id")
            if not key or key in self.ignored or s.get("last_activity", 0) < cutoff:
                continue
            s["pending"] = None
            if s.get("status") == "waiting":
                s["status"] = "working"   # held request died with the old process
            self.sessions[key] = s

    def handle(self, ev):
        """Returns (decision, reason) — blocks for permission requests."""
        agent = ev.get("agent")
        sid = ev.get("session_id", "unknown")
        etype = ev.get("event_type")
        if agent not in AGENT_NAMES or not etype:
            raise ValueError("bad event")
        # Proof this agent's hooks reach us — clears any hookless warning.
        with self.lock:
            self.seen_agents.add(agent)
            self.hookless.discard(agent)
        key = f"{agent}:{sid}"
        if key in self.ignored:
            return ("none", None)

        # Server-side gating for Gemini mutating tools (same as macOS app).
        if agent == "gemini" and etype == "tool_start" and ev.get("tool_name") in GEMINI_GATED:
            etype = "permission_request"

        waiting_cb = None
        with self.lock:
            s = self.sessions.get(key) or {
                "id": key, "agent": agent, "session_id": sid, "cwd": "",
                "label": None, "status": "idle", "last_tool": None,
                "title": None, "user_prompt": None, "assistant_reply": None,
                "tasks": [], "origin": None, "history": [], "activity": None,
                "pending": None, "last_activity": time.time(),
            }
            if ev.get("cwd"):
                s["cwd"] = ev["cwd"]
            if ev.get("origin"):
                s["origin"] = ev["origin"]
            if ev.get("session_title"):
                s["title"] = ev["session_title"][:120]
            if ev.get("user_prompt"):
                s["user_prompt"] = ev["user_prompt"]
                s["assistant_reply"] = None
                s["status"] = "working"
                s["activity"] = "Thinking…"
                self._hist(s, "prompt", ev["user_prompt"])
            if ev.get("assistant_reply"):
                s["assistant_reply"] = ev["assistant_reply"]
                s["activity"] = None
                kind = "error" if ev["assistant_reply"].startswith("⚠") else "reply"
                self._hist(s, kind, ev["assistant_reply"])
            if ev.get("tasks") is not None:
                s["tasks"] = ev["tasks"][:20]
            if etype in ("tool_start", "permission_request") and ev.get("tool_name"):
                summary = ev.get("tool_input_summary") or ""
                self._hist(s, "tool", f"{ev['tool_name']}: {summary}" if summary else ev["tool_name"])
            s["last_activity"] = time.time()

            decision = ("none", None)
            # Answered in the agent's own prompt? Our hook is still blocked and
            # the card would sit forever. Any sign of forward progress means
            # it was settled there: release with no decision, drop the card.
            if s.get("pending") and _indicates_progress(ev, etype):
                log(f"pending {s['pending']['request_id']} settled in the agent — clearing")
                self._resolve_pending_locked(s, ("none", None))
                s["status"] = "working"
                s["activity"] = None

            if ev.get("agent_pid"):
                s["agent_pid"] = ev["agent_pid"]
            if ev.get("model"):
                s["model"] = pretty_model(ev["model"])
            if etype == "session_start":
                s["status"] = "idle"
            elif etype == "session_end":
                self._resolve_pending_locked(s, ("none", None))
                self.sessions.pop(key, None)
                self._touch()
                return decision
            elif etype == "tool_start":
                s["status"] = "working"
                s["last_tool"] = ev.get("tool_name")
                s["activity"] = activity_line(ev.get("tool_name"), ev.get("tool_input_summary"))
            elif etype == "tool_end":
                if s["status"] != "waiting":
                    s["status"] = "working"
            elif etype == "notification":
                st = ev.get("status")
                if st == "done":
                    s["status"] = "done"
                    s["activity"] = None
                elif st == "working":
                    s["status"] = "working"
                elif st == "waiting":
                    s["status"] = "waiting"
                    s["activity"] = ev.get("tool_input_summary") or "Waiting for your input"
                    waiting_cb = dict(s)
            elif etype == "permission_request":
                self._resolve_pending_locked(s, ("none", None))
                rid = str(uuid.uuid4())
                s["pending"] = {
                    "request_id": rid,
                    "tool_name": ev.get("tool_name") or "unknown tool",
                    "summary": ev.get("tool_input_summary") or "",
                    "options": (ev.get("question_options") or [])[:6],
                    # Rule an "Always allow" would persist, e.g.
                    # "Bash(git clone:*)". None hides the button — never offer
                    # a persisted grant we cannot name.
                    "always_rule": ev.get("always_rule"),
                }
                s["status"] = "waiting"
                s["last_tool"] = ev.get("tool_name")
                s["activity"] = "Waiting for your approval"
                gate = threading.Event()
                self.pending[rid] = {"event": gate, "decision": ("none", None), "key": key}
                waiting_cb = dict(s)
            self.sessions[key] = s
            self._touch()

        if waiting_cb and self.on_waiting:
            try:
                self.on_waiting(waiting_cb)
            except Exception:
                pass

        if etype == "permission_request":
            gate.wait(timeout=590)
            with self.lock:
                entry = self.pending.pop(rid, None)
                decision = entry["decision"] if entry and gate.is_set() else ("none", None)
                s = self.sessions.get(key)
                # "pending" may be present-but-None once a card is cleared, so
                # the dict default is not enough here.
                if s is not None and (s.get("pending") or {}).get("request_id") == rid:
                    s["pending"] = None
                    s["status"] = "working"
                    s["activity"] = None
                self._touch()
        return decision

    def _resolve_pending_locked(self, s, decision):
        p = s.get("pending")
        if p and p["request_id"] in self.pending:
            entry = self.pending[p["request_id"]]
            entry["decision"] = decision
            entry["event"].set()
        s["pending"] = None

    def _hist(self, s, kind, text):
        item = {"kind": kind, "text": text[:400], "time": time.time()}
        h = s["history"]
        if kind != "tool" and h and h[-1]["kind"] == kind:
            h[-1] = item
        else:
            h.append(item)
        del h[:-30]

    def remove(self, key):
        with self.lock:
            s = self.sessions.pop(key, None)
            if s:
                self._resolve_pending_locked(s, ("none", None))
                self._touch()

    def ignore(self, key):
        self.ignored.add(key)
        cfg = load_config()
        cfg["ignored_sessions"] = sorted(self.ignored)
        save_config(cfg)
        self.remove(key)

    def unignore(self, key):
        self.ignored.discard(key)
        cfg = load_config()
        cfg["ignored_sessions"] = sorted(self.ignored)
        save_config(cfg)

    def rename(self, key, label):
        with self.lock:
            if key in self.sessions:
                self.sessions[key]["custom_label"] = label or None
                self._touch()

    def resolve(self, request_id, decision, reason=None):
        with self.lock:
            entry = self.pending.get(request_id)
            if not entry:
                return False
            entry["decision"] = (decision, reason)
            entry["event"].set()
            self._touch()
            return True

    def remove(self, key):
        with self.lock:
            s = self.sessions.get(key)
            if s:
                self._resolve_pending_locked(s, ("none", None))
                self.sessions.pop(key, None)
                self._touch()

    def snapshot(self):
        with self.lock:
            out = []
            for s in self.sessions.values():
                c = {k: v for k, v in s.items() if k != "history"}
                c["history"] = list(s["history"])
                c["label"] = s.get("custom_label") or (
                    os.path.basename(s["cwd"]) if s["cwd"] else s["session_id"][:8])
                out.append(c)
            return out


class Handler(BaseHTTPRequestHandler):
    store = None  # injected

    def log_message(self, *a):
        pass

    def _json(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/health":
            self._json(200, {"ok": True, "app": "AIIsland-Windows"})
        elif self.path == "/sessions":
            self._json(200, self.store.snapshot())
        else:
            self._json(404, {"error": "not found"})

    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0))
        try:
            body = json.loads(self.rfile.read(length) or b"{}")
        except json.JSONDecodeError:
            self._json(400, {"error": "bad json"})
            return
        if self.path == "/event":
            try:
                decision, reason = self.store.handle(body)
            except ValueError:
                log(f"unparseable /event: {str(body)[:200]}")
                self._json(400, {"error": "bad event payload"})
                return
            out = {"decision": decision}
            if reason:
                out["reason"] = reason
            self._json(200, out)
        elif self.path == "/decide":
            ok = self.store.resolve(body.get("request_id", ""),
                                    body.get("decision", "none"), body.get("reason"))
            self._json(200 if ok else 404, {"ok": ok})
        else:
            self._json(404, {"error": "not found"})


class NtfyReplyThread(threading.Thread):
    """Polls the private reply topic for Allow/Deny taps from the phone.

    Outbound only — no tunnel, no open port. A reply is honoured solely while
    a request with that exact id is still live, so stale or forged ids are
    ignored. Off unless a reply topic is set and replies are enabled.
    """

    def __init__(self, store, config_getter):
        super().__init__(daemon=True)
        self.store = store
        self.config = config_getter
        self.since = int(time.time())
        self.seen = []

    def run(self):
        import urllib.request
        while True:
            time.sleep(3)
            try:
                cfg = self.config()
                topic = (cfg.get("ntfy_reply_topic") or "").strip()
                if not cfg.get("ntfy_replies") or not topic:
                    continue
                with self.store.lock:
                    has_pending = any(s.get("pending") for s in self.store.sessions.values())
                if not has_pending:
                    continue
                server = (cfg.get("ntfy_server") or "https://ntfy.sh").strip()
                url = f"{server}/{topic}/json?poll=1&since={self.since}"
                with urllib.request.urlopen(url, timeout=10) as r:
                    text = r.read().decode("utf-8", "replace")
                for line in text.splitlines():
                    if not line.strip():
                        continue
                    try:
                        d = json.loads(line)
                    except json.JSONDecodeError:
                        continue
                    if d.get("event") != "message":
                        continue
                    self.since = max(self.since, d.get("time", self.since))
                    mid = d.get("id")
                    if mid:
                        if mid in self.seen:
                            continue
                        self.seen.append(mid)
                        del self.seen[:-200]
                    self.apply(d.get("message", "").strip())
            except Exception as e:
                log(f"ntfy reply poll failed: {e}")

    def apply(self, reply):
        verb, _, rid = reply.partition(":")
        verb = verb.lower()
        if verb not in ("allow", "deny") or not rid:
            return
        with self.store.lock:
            live = any((s.get("pending") or {}).get("request_id") == rid
                       for s in self.store.sessions.values())
        if not live:
            log(f"ntfy reply for unknown/expired request {rid} — ignored")
            return
        log(f"ntfy reply: {verb} {rid}")
        self.store.resolve(rid, verb, "Denied from phone" if verb == "deny" else None)


def pid_alive(pid):
    """Windows-safe process existence check."""
    try:
        import ctypes
        SYNCHRONIZE = 0x00100000
        h = ctypes.windll.kernel32.OpenProcess(SYNCHRONIZE, False, int(pid))
        if h:
            ctypes.windll.kernel32.CloseHandle(h)
            return True
        return False
    except AttributeError:      # non-Windows (dev machine)
        try:
            os.kill(int(pid), 0)
            return True
        except OSError:
            return False


# Finished sessions older than this are dropped even if their app is still
# open. Desktop-app sessions can't be proven dead while the app lives, so
# without this a done card lingers for the whole restore window. Never applies
# to working/waiting sessions. Mirrors the macOS EventStore.finishedTTL.
FINISHED_TTL = float(os.environ.get("ISLAND_FINISHED_TTL", 2 * 3600))


class LivenessThread(threading.Thread):
    """Evicts sessions whose agent process died, and ages out finished ones."""

    def __init__(self, store):
        super().__init__(daemon=True)
        self.store = store

    def run(self):
        while True:
            time.sleep(10)
            try:
                self._sweep()
            except Exception as e:
                log(f"liveness error: {e}")

    def _sweep(self):
        now = time.time()
        with self.store.lock:
            doomed = []
            for k, s in self.store.sessions.items():
                idle = now - s["last_activity"]
                # Dead hook process.
                if s.get("agent_pid") and idle > 20 and not pid_alive(s["agent_pid"]):
                    doomed.append((k, "process gone"))
                    continue
                # Aged-out finished session — only done/idle, never a live turn.
                if (not s.get("pending")
                        and s.get("status") in ("done", "idle")
                        and idle > FINISHED_TTL):
                    doomed.append((k, f"aged out (idle {int(idle)}s)"))
            for k, why in doomed:
                s = self.store.sessions[k]
                self.store._resolve_pending_locked(s, ("none", None))
                del self.store.sessions[k]
                log(f"liveness: evicted {k} ({why})")
            if doomed:
                self.store._touch()


def start_server(store):
    Handler.store = store
    srv = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    log(f"listening on 127.0.0.1:{PORT}")
    return srv


# ---------------------------------------------------------------- watchers

class TailWatcher(threading.Thread):
    """Base: poll files, feed appended complete lines to parse()."""
    interval = 2.0

    def __init__(self, store):
        super().__init__(daemon=True)
        self.store = store
        self.offsets = {}
        self.seeded = False

    def run(self):
        while True:
            try:
                self.scan()
            except Exception as e:
                log(f"{type(self).__name__} scan error: {e}")
            self.seeded = True
            time.sleep(self.interval)

    def consume(self, path, cb):
        try:
            size = os.path.getsize(path)
        except OSError:
            return
        if path not in self.offsets and not self.seeded:
            self.offsets[path] = size
            return
        off = self.offsets.get(path, 0)
        if size <= off:
            return
        with open(path, "rb") as f:
            f.seek(off)
            chunk = f.read(size - off)
        consumed = off
        for raw in chunk.split(b"\n")[:-1]:
            consumed += len(raw) + 1
            if raw.strip():
                try:
                    cb(json.loads(raw))
                except (json.JSONDecodeError, UnicodeDecodeError):
                    pass
        self.offsets[path] = consumed

    def emit(self, ev):
        try:
            self.store.handle(ev)
        except ValueError:
            pass


class CodexWatcher(TailWatcher):
    # Codex writes no approval events to rollouts; a tool call with no
    # output for this long usually means its approval dialog is up.
    STALL_SECS = int(os.environ.get("ISLAND_CODEX_STALL_SECS", "45"))

    def __init__(self, store, root=None):
        super().__init__(store)
        self.root = root or os.environ.get("ISLAND_CODEX_DIR") \
            or os.path.join(HOME, ".codex", "sessions")
        self.pending_call_at = {}
        self.stall_flagged = set()

    def scan(self):
        if self.seeded:
            self._check_stalls()
        cutoff = time.time() - 48 * 3600
        for dirpath, _, files in os.walk(self.root):
            for name in files:
                if not (name.startswith("rollout-") and name.endswith(".jsonl")):
                    continue
                path = os.path.join(dirpath, name)
                try:
                    if os.path.getmtime(path) < cutoff:
                        continue
                except OSError:
                    continue
                sid = name[:-6][-36:] if len(name) > 44 else name
                self.consume(path, lambda obj, sid=sid: self.parse(obj, sid))

    def parse(self, obj, sid):
        t = obj.get("type")
        p = obj.get("payload") or {}
        base = {"agent": "codex", "session_id": sid, "event_type": "notification"}
        if t == "session_meta":
            base["event_type"] = "session_start"
            base["cwd"] = p.get("cwd")
            orig = (p.get("originator") or "").lower()
            base["origin"] = "codex-desktop" if "desktop" in orig else None
        elif t == "turn_context":
            base["cwd"] = p.get("cwd")
            base["status"] = "working"
            if isinstance(p.get("model"), str):
                base["model"] = p["model"]
        elif t == "event_msg":
            sub = p.get("type") or ""
            if sub == "thread_settings_applied":
                ts = p.get("thread_settings") or {}
                if isinstance(ts.get("model"), str):
                    base["model"] = ts["model"]
                    base["status"] = "working"
                else:
                    return None
            elif sub == "task_started":
                base["status"] = "working"
            elif sub in ("task_complete", "turn_complete"):
                base["status"] = "done"
                if p.get("last_agent_message"):
                    base["assistant_reply"] = p["last_agent_message"][:500]
            elif sub == "user_message" and p.get("message"):
                base["user_prompt"] = p["message"][:300]
            elif sub == "agent_message" and p.get("message"):
                base["assistant_reply"] = p["message"][:500]
            elif "approval_request" in sub:
                base["status"] = "waiting"
            else:
                return
        elif t == "response_item":
            sub = p.get("type")
            if sub == "message":
                text = " ".join(c.get("text", "") for c in (p.get("content") or [])
                                if isinstance(c, dict)).strip()
                if not text:
                    return
                role = p.get("role")
                if role == "user" and not text.startswith("<"):
                    base["user_prompt"] = text[:300]
                elif role == "assistant":
                    base["assistant_reply"] = text[:500]
                else:
                    return
            elif sub in ("function_call", "custom_tool_call", "local_shell_call"):
                base["event_type"] = "tool_start"
                base["tool_name"] = p.get("name") or "shell"
                if isinstance(p.get("arguments"), str):
                    base["tool_input_summary"] = p["arguments"][:300]
            elif sub == "function_call_output":
                base["event_type"] = "tool_end"
            else:
                return
        else:
            return
        self._track_stall(base)
        self.emit(base)

    def _track_stall(self, ev):
        sid = ev["session_id"]
        et = ev["event_type"]
        if et == "tool_start":
            self.pending_call_at[sid] = time.time()
            self._clear_stall(sid)
        elif et == "tool_end" or ev.get("status") == "done" or ev.get("user_prompt"):
            self.pending_call_at.pop(sid, None)
            self._clear_stall(sid)

    def _clear_stall(self, sid):
        if sid in self.stall_flagged:
            self.stall_flagged.discard(sid)
            self.emit({"agent": "codex", "session_id": sid,
                       "event_type": "notification", "status": "working"})

    def _check_stalls(self):
        now = time.time()
        for sid, at in list(self.pending_call_at.items()):
            if sid in self.stall_flagged or now - at < self.STALL_SECS:
                continue
            self.stall_flagged.add(sid)
            self.emit({"agent": "codex", "session_id": sid,
                       "event_type": "notification", "status": "waiting",
                       "tool_input_summary": "May need your approval in Codex (command pending)"})


class AntigravityWatcher(TailWatcher):
    interval = 2.5

    # A command step stuck in RUNNING this long likely means Antigravity is
    # waiting for the user's approval in its own window. Best-effort nudge —
    # long builds can false-positive; tune via env.
    STALL_SECS = int(os.environ.get("ISLAND_AG_STALL_SECS", "45"))

    def __init__(self, store, roots=None):
        super().__init__(store)
        env = os.environ.get("ISLAND_ANTIGRAVITY_DIR")
        self.roots = [env] if env else (roots or [
            os.path.join(HOME, ".gemini", "antigravity", "brain"),
            os.path.join(HOME, ".gemini", "antigravity-ide", "brain"),
        ])
        self.sidecar_mtimes = {}
        self.last_step = {}   # convo -> (type, status, seen_at, origin)
        self.stalled = set()
        self.question_flagged = set()

    def scan(self):
        self._check_stalls()
        if self.seeded:
            for root in self.roots:
                self._check_conversations(root)
        cutoff = time.time() - 48 * 3600
        for root in self.roots:
            if not os.path.isdir(root):
                continue
            origin = "antigravity-ide" if "antigravity-ide" in root else "antigravity"
            for convo in os.listdir(root):
                if convo.startswith(".") or "temp" in convo:
                    continue
                d = os.path.join(root, convo)
                transcript = os.path.join(d, ".system_generated", "logs", "transcript.jsonl")
                try:
                    if os.path.getmtime(transcript) < cutoff:
                        continue
                except OSError:
                    continue
                before = self.offsets.get(transcript, 0)
                self.consume(transcript, lambda obj, c=convo, o=origin: self.parse(obj, c, o))
                if self.offsets.get(transcript, 0) != before:
                    self.sidecars(d, convo, origin)

    def parse(self, obj, convo, origin):
        t = obj.get("type")
        content = (obj.get("content") or "").strip()
        base = {"agent": "antigravity", "session_id": convo,
                "event_type": "notification", "origin": origin}
        if t == "USER_INPUT":
            m = re.search(r"<USER_REQUEST>\s*(.*?)\s*(</USER_REQUEST>|$)", content, re.S)
            text = (m.group(1) if m else content).strip()
            if not text:
                return
            base["user_prompt"] = text[:300]
            base["status"] = "working"
        elif t == "PLANNER_RESPONSE":
            if not content:
                return
            base["assistant_reply"] = content[:500]
            base["status"] = "done"
            self.last_step.pop(convo, None)
            self.stalled.discard(convo)
        elif t in ("RUN_COMMAND", "CODE_ACTION", "VIEW_FILE", "GREP_SEARCH",
                   "LIST_DIRECTORY", "GENERIC"):
            base["event_type"] = "tool_start"
            base["tool_name"] = t.lower()
            base["tool_input_summary"] = content[:300]
            self.last_step[convo] = (t, obj.get("status"), time.time(), origin)
            self.stalled.discard(convo)
        elif t == "ERROR_MESSAGE":
            if not content:
                return
            base["assistant_reply"] = "⚠ " + content[:400]
        else:
            return
        self.emit(base)

    def _check_stalls(self):
        """Command step stuck in RUNNING → orange 'check Antigravity' nudge."""
        now = time.time()
        for convo, (typ, status, seen_at, origin) in list(self.last_step.items()):
            if convo in self.stalled or status != "RUNNING":
                continue
            if typ not in ("RUN_COMMAND", "GENERIC"):
                continue
            if now - seen_at < self.STALL_SECS:
                continue
            self.stalled.add(convo)
            self.emit({
                "agent": "antigravity", "session_id": convo,
                "event_type": "notification", "status": "waiting",
                "origin": origin,
                "tool_input_summary": "May need your attention in Antigravity (command pending)",
            })

    def _check_conversations(self, root):
        """Pending-attention pass over conversation dbs — questions AND
        command approvals never reach the transcript. Any last step with
        status 9 awaits the user (138 = question, 21 = command approval, …).
        Display-only; reverse-engineered schema, fails silent."""
        conv_dir = os.path.join(os.path.dirname(root), "conversations")
        origin = "antigravity-ide" if "antigravity-ide" in root else "antigravity"
        cutoff = time.time() - 48 * 3600
        try:
            files = os.listdir(conv_dir)
        except OSError:
            return
        for f in files:
            if not f.endswith(".db"):
                continue
            path = os.path.join(conv_dir, f)
            try:
                if os.path.getmtime(path) < cutoff:
                    continue
            except OSError:
                continue
            self._check_pending_attention(path, f[:-3], origin)

    def _check_pending_attention(self, db_path, convo, origin):
        import sqlite3 as sq
        try:
            con = sq.connect(f"file:{db_path}?mode=ro&immutable=1", uri=True)
            row = con.execute(
                "SELECT step_type, status, step_payload FROM steps ORDER BY idx DESC LIMIT 1"
            ).fetchone()
            con.close()
        except sq.Error:
            return
        if not row:
            return
        _, status, payload = row
        pending = status == 9
        if pending and convo not in self.question_flagged:
            self.question_flagged.add(convo)
            message = self._attention_message(payload) or "Needs your attention in Antigravity"
            self.emit({"agent": "antigravity", "session_id": convo,
                       "event_type": "notification", "status": "waiting",
                       "origin": origin,
                       "tool_input_summary": f"{message} — respond in Antigravity"})
        elif not pending and convo in self.question_flagged:
            self.question_flagged.discard(convo)
            self.emit({"agent": "antigravity", "session_id": convo,
                       "event_type": "notification", "status": "working",
                       "origin": origin})

    @staticmethod
    def _attention_message(payload):
        try:
            blob = payload if isinstance(payload, bytes) else str(payload or "").encode()
            i = blob.find(b'{"')
            if i < 0:
                return None
            obj = json.JSONDecoder().raw_decode(blob[i:i + 8192].decode("utf-8", "replace"))[0]
        except (ValueError, IndexError):
            return None
        qs = obj.get("questions")
        if isinstance(qs, list) and qs and qs[0].get("question"):
            return "Q: " + qs[0]["question"][:180]
        if obj.get("toolSummary"):
            cmd = obj.get("CommandLine")
            return "Approve: " + obj["toolSummary"][:120] + (f" ({cmd[:60]})" if cmd else "")
        if obj.get("CommandLine"):
            return "Approve command: " + obj["CommandLine"][:120]
        return None

    def sidecars(self, d, convo, origin):
        base = {"agent": "antigravity", "session_id": convo,
                "event_type": "notification", "origin": origin}
        task_md = os.path.join(d, "task.md")
        try:
            m = os.path.getmtime(task_md)
            if self.sidecar_mtimes.get(task_md) != m:
                self.sidecar_mtimes[task_md] = m
                tasks = []
                with open(task_md, encoding="utf-8", errors="replace") as f:
                    for line in f:
                        line = line.strip()
                        mm = re.match(r"- \[(.)\]\s*(.+)", line)
                        if mm:
                            mark, subject = mm.group(1), mm.group(2)
                            status = "done" if mark in "xX" else \
                                     "in_progress" if mark in "/-" else "open"
                            tasks.append({"subject": subject[:120], "status": status})
                if tasks:
                    self.emit({**base, "tasks": tasks[:20]})
        except OSError:
            pass
        meta = os.path.join(d, "task.md.metadata.json")
        try:
            m = os.path.getmtime(meta)
            if self.sidecar_mtimes.get(meta) != m:
                self.sidecar_mtimes[meta] = m
                with open(meta, encoding="utf-8") as f:
                    summary = (json.load(f).get("summary") or "")[:120]
                if summary:
                    self.emit({**base, "session_title": summary})
        except (OSError, json.JSONDecodeError):
            pass


# ------------------------------------------------------------- usage meter

def fetch_usage():
    """{'claude-code': [(label, pct)], 'codex': [...]} — best-effort."""
    out = {}
    # Claude: on Windows/Linux the OAuth token lives in ~/.claude/.credentials.json
    try:
        with open(os.path.join(HOME, ".claude", ".credentials.json"), encoding="utf-8") as f:
            token = json.load(f)["claudeAiOauth"]["accessToken"]
        import urllib.request
        req = urllib.request.Request(
            "https://api.anthropic.com/api/oauth/usage",
            headers={"Authorization": f"Bearer {token}",
                     "anthropic-beta": "oauth-2025-04-20"})
        with urllib.request.urlopen(req, timeout=15) as r:
            data = json.load(r)
        wins = []
        for key, label in (("five_hour", "5h"), ("seven_day", "7d")):
            w = data.get(key) or {}
            if isinstance(w.get("utilization"), (int, float)):
                wins.append((label, float(w["utilization"])))
        if wins:
            out["claude-code"] = wins
    except Exception:
        pass
    # Codex: rate_limits in the newest rollout file
    try:
        root = os.path.join(HOME, ".codex", "sessions")
        newest, mt = None, 0
        for dirpath, _, files in os.walk(root):
            for n in files:
                if n.startswith("rollout-") and n.endswith(".jsonl"):
                    p = os.path.join(dirpath, n)
                    m = os.path.getmtime(p)
                    if m > mt:
                        newest, mt = p, m
        if newest:
            with open(newest, "rb") as f:
                f.seek(max(0, os.path.getsize(newest) - 512 * 1024))
                lines = f.read().decode("utf-8", "replace").splitlines()
            for line in reversed(lines):
                if '"rate_limits"' not in line:
                    continue
                limits = json.loads(line)["payload"]["rate_limits"]
                wins = []
                for k in ("primary", "secondary"):
                    w = limits.get(k)
                    if w and isinstance(w.get("used_percent"), (int, float)):
                        mins = w.get("window_minutes") or 0
                        label = f"{mins // 60}h" if mins < 1440 else f"{mins // 1440}d"
                        wins.append((label, float(w["used_percent"])))
                if wins:
                    out["codex"] = wins
                break
    except Exception:
        pass
    return out


if __name__ == "__main__":
    # Diagnostics, so detection can be checked on a real Windows box:
    #   python ai_island_core.py processes   what we classify as an agent
    #   python ai_island_core.py raw         every command line we can see
    import sys
    what = sys.argv[1] if len(sys.argv) > 1 else "processes"
    if what == "raw":
        if os.name != "nt":
            print("raw dump is Windows-only")
        else:
            ps = ("Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | "
                  "ForEach-Object { \"$($_.ProcessId)`t$($_.CommandLine)\" }")
            print(subprocess.run(
                ["powershell", "-NoProfile", "-NonInteractive", "-Command", ps],
                capture_output=True, text=True, timeout=15,
                creationflags=_NO_WINDOW).stdout)
    else:
        found = list_agent_processes()
        if not found:
            print("no agent processes detected"
                  + ("" if os.name == "nt" else " (not Windows — always empty here)"))
        for agent, pid in sorted(found):
            print(f"{agent}\tpid={pid}")
