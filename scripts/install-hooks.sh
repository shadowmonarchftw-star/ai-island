#!/bin/bash
# Installs AI Island hook entries into the three agents' config files.
# - Merges into existing JSON without clobbering hooks you already have.
# - Backs up each touched file to <file>.bak first.
# - Idempotent: re-running never duplicates entries.
#
# Usage:
#   scripts/install-hooks.sh              # install into ~/.claude, ~/.codex, ~/.gemini
#   scripts/install-hooks.sh --dry-run    # print what would change, touch nothing
#   scripts/install-hooks.sh --uninstall  # remove AI Island entries (backs up first)
#   HOME_OVERRIDE=/tmp/fakehome scripts/install-hooks.sh   # for testing
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
ADAPTER_DIR="${ADAPTER_SRC:-$REPO_DIR/adapters}"
TARGET_HOME="${HOME_OVERRIDE:-$HOME}"
MODE="install"
DRY=0
COPY_LOCAL=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY=1 ;;
    --uninstall) MODE="uninstall" ;;
    --copy-local) COPY_LOCAL=1 ;;
    *) echo "unknown flag: $arg" >&2; exit 1 ;;
  esac
done

# --copy-local: copy adapters to a stable per-user location and wire hooks
# there. Used by the .dmg installer so hooks survive after the dmg unmounts.
if [ "$COPY_LOCAL" = "1" ]; then
  DEST="$TARGET_HOME/.aiisland/adapters"
  mkdir -p "$DEST"
  cp "$ADAPTER_DIR"/adapter-*.sh "$DEST/"
  chmod +x "$DEST"/adapter-*.sh
  echo "Copied adapters to $DEST"
  ADAPTER_DIR="$DEST"
fi

export ADAPTER_DIR TARGET_HOME MODE DRY

/usr/bin/python3 <<'PYEOF'
import json, os, shlex, shutil, sys

adapter_dir = os.environ["ADAPTER_DIR"]
home = os.environ["TARGET_HOME"]
mode = os.environ["MODE"]
dry = os.environ["DRY"] == "1"

def entry(cmd, timeout, matcher=None, name=None):
    # Hook commands run through a shell — quote paths (this repo has a space).
    hook = {"type": "command", "command": shlex.quote(cmd), "timeout": timeout}
    if name:
        hook["name"] = name
    e = {"hooks": [hook]}
    if matcher is not None:
        e["matcher"] = matcher
    return e

claude_cmd = os.path.join(adapter_dir, "adapter-claude.sh")
codex_cmd = os.path.join(adapter_dir, "adapter-codex.sh")
gemini_cmd = os.path.join(adapter_dir, "adapter-gemini.sh")
cursor_cmd = os.path.join(adapter_dir, "adapter-cursor.sh")

# (path, command, {event: entry}) per agent. Timeouts: Claude/Codex use
# seconds, Gemini uses milliseconds.
targets = [
    (os.path.join(home, ".claude", "settings.json"), claude_cmd, {
        "SessionStart": entry(claude_cmd, 600),
        "SessionEnd": entry(claude_cmd, 600),
        "PreToolUse": entry(claude_cmd, 600, matcher="*"),
        "PostToolUse": entry(claude_cmd, 600, matcher="*"),
        "PermissionRequest": entry(claude_cmd, 3600, matcher="*"),
        "Notification": entry(claude_cmd, 600),
        "Stop": entry(claude_cmd, 600),
        "UserPromptSubmit": entry(claude_cmd, 600),
    }),
    (os.path.join(home, ".codex", "hooks.json"), codex_cmd, {
        "SessionStart": entry(codex_cmd, 600),
        "PreToolUse": entry(codex_cmd, 600, matcher="*"),
        "PermissionRequest": entry(codex_cmd, 3600, matcher="*"),
        "PostToolUse": entry(codex_cmd, 600, matcher="*"),
        "Stop": entry(codex_cmd, 600),
        "UserPromptSubmit": entry(codex_cmd, 600),
    }),
    (os.path.join(home, ".gemini", "settings.json"), gemini_cmd, {
        "SessionStart": entry(gemini_cmd, 600000, name="ai-island"),
        "SessionEnd": entry(gemini_cmd, 600000, name="ai-island"),
        "BeforeTool": entry(gemini_cmd, 3600000, matcher=".*", name="ai-island"),
        "AfterTool": entry(gemini_cmd, 600000, matcher=".*", name="ai-island"),
        "Notification": entry(gemini_cmd, 600000, name="ai-island"),
        "BeforeAgent": entry(gemini_cmd, 600000, name="ai-island"),
        "AfterAgent": entry(gemini_cmd, 600000, name="ai-island"),
    }),
]

def uses_our_adapter(e, cmd):
    ours = {cmd, shlex.quote(cmd)}
    return any(h.get("command") in ours for h in e.get("hooks", []))

changed_any = False
for path, cmd, events in targets:
    if not os.path.exists(cmd):
        print(f"ERROR: adapter missing: {cmd}", file=sys.stderr)
        sys.exit(1)
    config = {}
    existed = os.path.exists(path)
    if existed:
        try:
            with open(path) as f:
                config = json.load(f)
        except (json.JSONDecodeError, OSError) as err:
            print(f"SKIP {path}: cannot parse existing JSON ({err}) — fix it by hand first", file=sys.stderr)
            continue
    hooks = config.setdefault("hooks", {})

    changed = False
    if mode == "install":
        ours_cmds = {cmd, shlex.quote(cmd)}
        for event, new_entry in events.items():
            entries = hooks.setdefault(event, [])
            existing = [e for e in entries if uses_our_adapter(e, cmd)]
            if existing:
                # Keep already-installed entries' timeouts in sync.
                want = new_entry["hooks"][0]["timeout"]
                for e in existing:
                    for h in e.get("hooks", []):
                        if h.get("command") in ours_cmds and h.get("timeout") != want:
                            h["timeout"] = want
                            changed = True
                            print(f"  ~ {os.path.basename(os.path.dirname(path))}: {event} timeout -> {want}")
                continue
            entries.append(new_entry)
            changed = True
            print(f"  + {os.path.basename(os.path.dirname(path))}: {event}")
    else:
        for event in list(hooks.keys()):
            kept = [e for e in hooks[event] if not uses_our_adapter(e, cmd)]
            if len(kept) != len(hooks[event]):
                changed = True
                print(f"  - {os.path.basename(os.path.dirname(path))}: {event}")
            if kept:
                hooks[event] = kept
            else:
                del hooks[event]

    if not changed:
        print(f"OK {path}: no changes needed")
        continue
    changed_any = True
    if dry:
        print(f"DRY-RUN {path}: would write changes above")
        continue
    if existed:
        shutil.copy2(path, path + ".bak")
        print(f"  backed up to {path}.bak")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        json.dump(config, f, indent=2)
        f.write("\n")
    print(f"WROTE {path}")

if not changed_any:
    print("Nothing to do.")

# Cursor hooks: flat {"version": 1, "hooks": {event: [{"command": ...}]}} —
# a different shape from the Claude-style configs above.
cursor_path = os.path.join(home, ".cursor", "hooks.json")
cursor_events = ("beforeSubmitPrompt", "beforeShellExecution", "beforeMCPExecution",
                 "beforeReadFile", "afterFileEdit", "stop")
cursor_quoted = shlex.quote(cursor_cmd)
config, existed = {}, os.path.exists(cursor_path)
if existed:
    try:
        with open(cursor_path) as f:
            config = json.load(f)
    except (json.JSONDecodeError, OSError) as err:
        print(f"SKIP {cursor_path}: cannot parse existing JSON ({err})", file=sys.stderr)
        config = None
if config is not None:
    hooks = config.setdefault("hooks", {})
    changed = False
    if mode == "install":
        config["version"] = 1
        for ev in cursor_events:
            entries = hooks.setdefault(ev, [])
            if any(cursor_cmd in e.get("command", "") for e in entries):
                continue
            entries.append({"command": cursor_quoted})
            changed = True
            print(f"  + .cursor: {ev}")
    else:
        for ev in list(hooks.keys()):
            kept = [e for e in hooks[ev] if cursor_cmd not in e.get("command", "")]
            if len(kept) != len(hooks[ev]):
                changed = True
                print(f"  - .cursor: {ev}")
            if kept:
                hooks[ev] = kept
            else:
                del hooks[ev]
    if changed and not dry:
        if existed:
            shutil.copy2(cursor_path, cursor_path + ".bak")
        os.makedirs(os.path.dirname(cursor_path), exist_ok=True)
        with open(cursor_path, "w") as f:
            json.dump(config, f, indent=2)
            f.write("\n")
        print(f"WROTE {cursor_path}")
    elif changed:
        print(f"DRY-RUN {cursor_path}: would write changes above")
    else:
        print(f"OK {cursor_path}: no changes needed")

# OpenCode: managed plugin file (event bridge, no hooks config).
oc_plugin_src = os.path.join(adapter_dir, "ai-island-opencode.js")
oc_plugin_dst = os.path.join(home, ".config", "opencode", "plugins", "ai-island.js")
if mode == "install":
    if not os.path.exists(oc_plugin_src):
        print(f"SKIP OpenCode: plugin source missing at {oc_plugin_src}", file=sys.stderr)
    elif dry:
        print(f"DRY-RUN would copy plugin to {oc_plugin_dst}")
    else:
        os.makedirs(os.path.dirname(oc_plugin_dst), exist_ok=True)
        shutil.copy2(oc_plugin_src, oc_plugin_dst)
        print(f"WROTE {oc_plugin_dst}")
elif os.path.exists(oc_plugin_dst):
    if dry:
        print(f"DRY-RUN would remove {oc_plugin_dst}")
    else:
        os.remove(oc_plugin_dst)
        print(f"REMOVED {oc_plugin_dst}")

# Grok CLI: a directory of hook files (~/.grok/hooks/<name>.json), Claude-style
# shape with capitalized event names. One dedicated file, like other plugins.
grok_cmd = os.path.join(adapter_dir, "adapter-grok.sh")
grok_home = os.environ.get("GROK_HOME") or os.path.join(home, ".grok")
grok_path = os.path.join(grok_home, "hooks", "ai-island.json")
if mode == "install":
    if not os.path.exists(grok_cmd):
        print(f"SKIP Grok: adapter missing at {grok_cmd}", file=sys.stderr)
    elif not os.path.isdir(grok_home):
        print(f"OK Grok: not installed ({grok_home} absent) — skipped")
    else:
        # Quote the path — the hook command runs through a shell and this repo
        # path can contain a space.
        gq = shlex.quote(grok_cmd)
        def gentry():
            return [{"hooks": [{"command": gq, "type": "command"}], "matcher": "*"}]
        def gnomatch():
            return [{"hooks": [{"command": gq, "type": "command"}]}]
        grok_cfg = {"hooks": {
            "SessionStart": gnomatch(),
            "SessionEnd": gnomatch(),
            "PreToolUse": gentry(),
            "PostToolUse": gentry(),
            "Notification": gentry(),
            "UserPromptSubmit": gnomatch(),
            "Stop": gnomatch(),
        }}
        if dry:
            print(f"DRY-RUN would write {grok_path}")
        else:
            os.makedirs(os.path.dirname(grok_path), exist_ok=True)
            with open(grok_path, "w") as f:
                json.dump(grok_cfg, f, indent=2)
                f.write("\n")
            print(f"WROTE {grok_path}")
elif os.path.exists(grok_path):
    if dry:
        print(f"DRY-RUN would remove {grok_path}")
    else:
        os.remove(grok_path)
        print(f"REMOVED {grok_path}")

# Codex CLI ignores hooks.json entirely unless the feature flag is on:
# [features] hooks = true in ~/.codex/config.toml (older builds: codex_hooks).
if mode == "install":
    toml_path = os.path.join(home, ".codex", "config.toml")
    lines, existed = [], os.path.exists(toml_path)
    if existed:
        with open(toml_path) as f:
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
        print(f"OK {toml_path}: hooks feature already enabled")
    elif dry:
        print(f"DRY-RUN {toml_path}: would enable [features] hooks = true")
    else:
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
            shutil.copy2(toml_path, toml_path + ".bak")
        os.makedirs(os.path.dirname(toml_path), exist_ok=True)
        with open(toml_path, "w") as f:
            f.write("\n".join(out) + "\n")
        print(f"WROTE {toml_path}: enabled [features] hooks = true")
PYEOF

echo
echo "Note: Codex also needs hooks trusted — run /hooks inside Codex CLI after install."
