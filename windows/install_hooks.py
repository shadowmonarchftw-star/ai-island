"""Wire AI Island hooks into Claude Code / Codex / Gemini configs (Windows).

python install_hooks.py [--dry-run] [--uninstall]

Copies adapter.py to ~/.aiisland/adapter.py, then merges hook entries into
each agent's config without touching existing hooks. Backs up to <file>.bak.
Idempotent. Skip this entirely if you only use desktop apps (Codex Desktop,
Antigravity) — the watchers need no hooks.
"""
import json
import os
import shutil
import sys

HOME = os.path.expanduser("~")
HERE = os.path.dirname(os.path.abspath(__file__))
DEST_ADAPTER = os.path.join(HOME, ".aiisland", "adapter.py")
PY = sys.executable.replace("pythonw.exe", "python.exe") or "python"

DRY = "--dry-run" in sys.argv
UNINSTALL = "--uninstall" in sys.argv


def cmd_for(agent, powershell=False):
    # Claude Code executes hook commands via PowerShell on Windows, where a
    # leading quoted path is a string literal, not an invocation — it needs
    # the & call operator. cmd.exe (gemini/codex/cursor) executes the plain
    # quoted form fine and would choke on &.
    prefix = "& " if powershell else ""
    return f'{prefix}"{PY}" "{DEST_ADAPTER}" {agent}'


def entry(agent, timeout, matcher=None, name=None, powershell=False):
    hook = {"type": "command", "command": cmd_for(agent, powershell), "timeout": timeout}
    if powershell:
        hook["shell"] = "powershell"
    if name:
        hook["name"] = name
    e = {"hooks": [hook]}
    if matcher is not None:
        e["matcher"] = matcher
    return e


TARGETS = [
    (os.path.join(HOME, ".claude", "settings.json"), "claude", {
        "SessionStart": entry("claude", 600, powershell=True),
        "SessionEnd": entry("claude", 600, powershell=True),
        "PreToolUse": entry("claude", 600, matcher="*", powershell=True),
        "PostToolUse": entry("claude", 600, matcher="*", powershell=True),
        "PermissionRequest": entry("claude", 3600, matcher="*", powershell=True),
        "Notification": entry("claude", 600, powershell=True),
        "Stop": entry("claude", 600, powershell=True),
        "UserPromptSubmit": entry("claude", 600, powershell=True),
    }),
    (os.path.join(HOME, ".codex", "hooks.json"), "codex", {
        "SessionStart": entry("codex", 600),
        "PreToolUse": entry("codex", 600, matcher="*"),
        "PermissionRequest": entry("codex", 3600, matcher="*"),
        "PostToolUse": entry("codex", 600, matcher="*"),
        "Stop": entry("codex", 600),
        "UserPromptSubmit": entry("codex", 600),
    }),
    (os.path.join(HOME, ".gemini", "settings.json"), "gemini", {
        "SessionStart": entry("gemini", 600000, name="ai-island"),
        "SessionEnd": entry("gemini", 600000, name="ai-island"),
        "BeforeTool": entry("gemini", 3600000, matcher=".*", name="ai-island"),
        "AfterTool": entry("gemini", 600000, matcher=".*", name="ai-island"),
        "Notification": entry("gemini", 600000, name="ai-island"),
        "BeforeAgent": entry("gemini", 600000, name="ai-island"),
        "AfterAgent": entry("gemini", 600000, name="ai-island"),
    }),
]


def ours(e):
    return any(DEST_ADAPTER in h.get("command", "") for h in e.get("hooks", []))


def main():
    if not UNINSTALL and not DRY:
        os.makedirs(os.path.dirname(DEST_ADAPTER), exist_ok=True)
        shutil.copy2(os.path.join(HERE, "adapters", "adapter.py"), DEST_ADAPTER)
        print(f"Copied adapter to {DEST_ADAPTER}")

    for path, agent, events in TARGETS:
        config, existed = {}, os.path.exists(path)
        if existed:
            try:
                with open(path, encoding="utf-8") as f:
                    config = json.load(f)
            except (json.JSONDecodeError, OSError) as err:
                print(f"SKIP {path}: cannot parse ({err})", file=sys.stderr)
                continue
        hooks = config.setdefault("hooks", {})
        changed = False
        if UNINSTALL:
            for evname in list(hooks):
                kept = [e for e in hooks[evname] if not ours(e)]
                if len(kept) != len(hooks[evname]):
                    changed = True
                    print(f"  - {agent}: {evname}")
                if kept:
                    hooks[evname] = kept
                else:
                    del hooks[evname]
        else:
            for evname, new_entry in events.items():
                entries = hooks.setdefault(evname, [])
                if any(ours(e) for e in entries):
                    continue
                entries.append(new_entry)
                changed = True
                print(f"  + {agent}: {evname}")
        if not changed:
            print(f"OK {path}: no changes needed")
            continue
        if DRY:
            print(f"DRY-RUN {path}: would write changes above")
            continue
        if existed:
            shutil.copy2(path, path + ".bak")
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            json.dump(config, f, indent=2)
            f.write("\n")
        print(f"WROTE {path}")

    install_cursor()
    install_opencode_plugin()
    install_grok()
    if not UNINSTALL:
        ensure_codex_feature_flag()
    print("\nNote: Codex needs hooks trusted — run /hooks inside Codex CLI once.")


def install_grok():
    """Grok CLI: own hook file in ~/.grok/hooks/, Claude-style shape with
    capitalized event names. Only if Grok is installed."""
    grok_home = os.environ.get("GROK_HOME") or os.path.join(HOME, ".grok")
    path = os.path.join(grok_home, "hooks", "ai-island.json")
    if UNINSTALL:
        if os.path.exists(path) and not DRY:
            os.remove(path)
            print(f"REMOVED {path}")
        return
    if not os.path.isdir(grok_home):
        return
    cmd = cmd_for("grok")
    def block(matcher=False):
        h = {"hooks": [{"command": cmd, "type": "command"}]}
        if matcher:
            h["matcher"] = "*"
        return [h]
    cfg = {"hooks": {
        "SessionStart": block(), "SessionEnd": block(),
        "PreToolUse": block(True), "PostToolUse": block(True),
        "Notification": block(True), "UserPromptSubmit": block(), "Stop": block(),
    }}
    if DRY:
        print(f"DRY-RUN would write {path}")
        return
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=2)
        f.write("\n")
    print(f"WROTE {path}")


def install_cursor():
    """Cursor: flat {"version":1,"hooks":{event:[{"command":...}]}}."""
    path = os.path.join(HOME, ".cursor", "hooks.json")
    events = ("beforeSubmitPrompt", "beforeShellExecution", "beforeMCPExecution",
              "beforeReadFile", "afterFileEdit", "stop")
    cmd = f'"{PY}" "{DEST_ADAPTER}" cursor'
    config, existed = {}, os.path.exists(path)
    if existed:
        try:
            with open(path, encoding="utf-8") as f:
                config = json.load(f)
        except (json.JSONDecodeError, OSError) as err:
            print(f"SKIP {path}: cannot parse ({err})", file=sys.stderr)
            return
    hooks = config.setdefault("hooks", {})
    changed = False
    if UNINSTALL:
        for ev in list(hooks):
            kept = [e for e in hooks[ev] if DEST_ADAPTER not in e.get("command", "")]
            if len(kept) != len(hooks[ev]):
                changed = True
                print(f"  - cursor: {ev}")
            if kept:
                hooks[ev] = kept
            else:
                del hooks[ev]
    else:
        config["version"] = 1
        for ev in events:
            entries = hooks.setdefault(ev, [])
            if any(DEST_ADAPTER in e.get("command", "") for e in entries):
                continue
            entries.append({"command": cmd})
            changed = True
            print(f"  + cursor: {ev}")
    if not changed:
        print(f"OK {path}: no changes needed")
        return
    if DRY:
        print(f"DRY-RUN {path}: would write changes above")
        return
    if existed:
        shutil.copy2(path, path + ".bak")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        json.dump(config, f, indent=2)
        f.write("\n")
    print(f"WROTE {path}")


def install_opencode_plugin():
    src = os.path.join(HERE, "..", "adapters", "ai-island-opencode.js")
    dst = os.path.join(HOME, ".config", "opencode", "plugins", "ai-island.js")
    if UNINSTALL:
        if os.path.exists(dst) and not DRY:
            os.remove(dst)
            print(f"REMOVED {dst}")
        return
    if not os.path.exists(src):
        print(f"SKIP OpenCode: plugin source missing at {src}", file=sys.stderr)
        return
    if DRY:
        print(f"DRY-RUN would copy plugin to {dst}")
        return
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    shutil.copy2(src, dst)
    print(f"WROTE {dst}")


def ensure_codex_feature_flag():
    """Codex CLI ignores hooks.json unless [features] hooks = true in config.toml."""
    path = os.path.join(HOME, ".codex", "config.toml")
    lines, existed = [], os.path.exists(path)
    if existed:
        with open(path, encoding="utf-8") as f:
            lines = f.read().splitlines()
    enabled, in_features = False, False
    for line in lines:
        s = line.strip()
        if s.startswith("["):
            in_features = s == "[features]"
        elif in_features and "=" in s:
            key, _, val = s.partition("=")
            if key.strip() in ("hooks", "codex_hooks") and val.strip().lower() == "true":
                enabled = True
    if enabled:
        print(f"OK {path}: hooks feature already enabled")
        return
    if DRY:
        print(f"DRY-RUN {path}: would enable [features] hooks = true")
        return
    out, in_features, inserted = [], False, False
    for line in lines:
        s = line.strip()
        if s.startswith("["):
            if in_features and not inserted:
                out.append("hooks = true")
                inserted = True
            in_features = s == "[features]"
        out.append(line)
    if in_features and not inserted:
        out.append("hooks = true")
        inserted = True
    if not inserted:
        out += ["", "[features]", "hooks = true"]
    if existed:
        shutil.copy2(path, path + ".bak")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write("\n".join(out) + "\n")
    print(f"WROTE {path}: enabled [features] hooks = true")


if __name__ == "__main__":
    main()
