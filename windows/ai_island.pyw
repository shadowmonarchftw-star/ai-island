"""AI Island for Windows — floating status bar for AI coding agents.

Run directly (needs Python 3.9+): double-click this file, or `pythonw ai_island.pyw`.
Build a standalone .exe with build-exe.bat (PyInstaller).
"""
import sys
import threading
import time
import tkinter as tk

import ui_kit as kit
from pet import Pet

from ai_island_core import (
    AGENT_NAMES, AntigravityWatcher, CodexWatcher, HooklessWatcher,
    LivenessThread, NtfyReplyThread, Store, fetch_usage, hook_health,
    load_config, log, save_config, start_server,
)

try:
    import winsound
    def beep():
        winsound.MessageBeep(winsound.MB_ICONEXCLAMATION)
except ImportError:      # non-Windows dev machine
    def beep():
        print("\a", end="", flush=True)

BG = "#131417"
CARD = "#1c1e22"
FG = "#ffffff"
FG2 = "#b8b8b8"
FG3 = "#7a7a7a"
GREEN = "#73e673"
ORANGE = "#ffa040"
RED = "#ff5555"
BADGE = {"claude-code": "#d98040", "codex": "#4d73d9", "gemini": "#7359d9",
         "antigravity": "#26998c", "cursor": "#595e6b", "opencode": "#8c7333",
         "grok": "#33353d"}
STATUS_COLOR = {"idle": "#666666", "working": GREEN, "waiting": ORANGE,
                "done": GREEN, "error": RED}


class App:
    def __init__(self):
        self.store = Store()
        self.store.on_waiting = self.on_waiting
        self.usage = {}
        self.config = load_config()
        self.settings_win = None
        self.expanded = set()   # session keys with history shown

        # The bar is a Canvas so it can carry the same rounded "notch"
        # silhouette and pixel sprites as the macOS island.
        self.root = tk.Tk()
        self.root.overrideredirect(True)
        self.root.attributes("-topmost", True)
        self.root.configure(bg="black")
        self.bar_w, self.bar_h = 232, 30
        self.bar = tk.Canvas(self.root, width=self.bar_w, height=self.bar_h,
                             bg="black", highlightthickness=0, bd=0)
        self.bar.pack()
        self.bar.bind("<Button-1>", lambda e: self.toggle_panel())
        self.bar.bind("<Button-3>", self.bar_menu)   # right-click: quit lives here
        self._bar_sig = None
        self._bar_frame = 0
        self.place_bar()

        self.panel = None
        self.pinned = False
        self.pet = Pet(self)

        start_server(self.store)
        CodexWatcher(self.store).start()
        AntigravityWatcher(self.store).start()
        LivenessThread(self.store).start()
        HooklessWatcher(self.store).start()
        NtfyReplyThread(self.store, lambda: self.config).start()
        threading.Thread(target=self.usage_loop, daemon=True).start()
        self.start_tray()
        self.pet.apply_preference()
        self.apply_bar_preference()
        self.tick()

    # ------------------------------------------------------------ tray
    # System-tray icon (next to volume/clock). Needs pystray + Pillow;
    # silently absent without them — the bar's ⚙ button still opens Settings.
    def start_tray(self):
        try:
            import pystray
            from PIL import Image, ImageDraw
        except ImportError:
            log("tray: pystray/Pillow not installed — tray icon disabled")
            return

        img = Image.new("RGBA", (64, 64), (0, 0, 0, 0))
        d = ImageDraw.Draw(img)
        d.rounded_rectangle([4, 16, 60, 48], radius=14, fill=(10, 10, 12, 255))
        d.ellipse([44, 26, 56, 38], fill=(115, 230, 115, 255))

        def ui(fn):
            return lambda *a: self.root.after(0, fn)

        menu = pystray.Menu(
            pystray.MenuItem("Show board", ui(self.show_panel), default=True),
            pystray.MenuItem("Settings", ui(self.show_settings)),
            pystray.MenuItem("Toggle pet", ui(self.toggle_pet)),
            pystray.MenuItem("Quit AI Island", ui(self.root.destroy)),
        )
        icon = pystray.Icon("ai-island", img, "AI Island", menu)
        threading.Thread(target=icon.run, daemon=True).start()

    # -------------------------------------------------------- settings
    def show_settings(self):
        if self.settings_win and self.settings_win.winfo_exists():
            self.settings_win.lift()
            return
        w = tk.Toplevel(self.root)
        self.settings_win = w
        w.title("AI Island Settings")
        w.configure(bg=BG)
        w.attributes("-topmost", True)
        w.geometry("+120+120")
        frame = tk.Frame(w, bg=BG, padx=14, pady=12)
        frame.pack()

        tk.Label(frame, text="AI Island Settings", bg=BG, fg=FG,
                 font=("Segoe UI", 11, "bold")).pack(anchor="w", pady=(0, 8))

        muted_var = tk.BooleanVar(value=self.config.get("muted", False))

        def toggle_mute():
            self.config["muted"] = muted_var.get()
            save_config(self.config)

        tk.Checkbutton(frame, text="Mute needs-input sound", variable=muted_var,
                       command=toggle_mute, bg=BG, fg=FG2, selectcolor=CARD,
                       activebackground=BG, font=("Segoe UI", 9)).pack(anchor="w")

        # Surfaces — bar and pet are independent; run either, both or neither.
        tk.Label(frame, text="Surfaces", bg=BG, fg=FG,
                 font=("Segoe UI", 10, "bold")).pack(anchor="w", pady=(10, 2))
        tk.Label(frame, text="Bar and pet are independent. The tray icon stays as a fallback.",
                 bg=BG, fg=FG3, font=("Segoe UI", 8), wraplength=420,
                 justify="left").pack(anchor="w")
        bar_var = tk.BooleanVar(value=not self.config.get("hide_bar", False))
        pet_var = tk.BooleanVar(value=self.config.get("show_pet", False))

        def toggle_bar():
            self.config["hide_bar"] = not bar_var.get()
            save_config(self.config)
            self.apply_bar_preference()

        def toggle_pet_setting():
            self.config["show_pet"] = pet_var.get()
            save_config(self.config)
            self.pet.apply_preference()

        tk.Checkbutton(frame, text="Show bar (top of screen)", variable=bar_var,
                       command=toggle_bar, bg=BG, fg=FG2, selectcolor=CARD,
                       activebackground=BG, font=("Segoe UI", 9)).pack(anchor="w")
        tk.Checkbutton(frame, text="Show floating pet (drag anywhere, click for details)",
                       variable=pet_var, command=toggle_pet_setting, bg=BG, fg=FG2,
                       selectcolor=CARD, activebackground=BG,
                       font=("Segoe UI", 9)).pack(anchor="w")
        tk.Button(frame, text="Reset pet position", command=self.pet.reset_position,
                  bg=CARD, fg=FG, relief="flat", font=("Segoe UI", 8),
                  padx=8).pack(anchor="w", pady=(2, 0))

        # Phone / watch alerts via ntfy
        tk.Label(frame, text="Phone / watch alerts (ntfy)", bg=BG, fg=FG,
                 font=("Segoe UI", 10, "bold")).pack(anchor="w", pady=(10, 2))
        tk.Label(frame, text="Install the ntfy app, subscribe to a private topic, enter it. Blank = off.",
                 bg=BG, fg=FG3, font=("Segoe UI", 8), wraplength=420,
                 justify="left").pack(anchor="w")
        topic_var = tk.StringVar(value=self.config.get("ntfy_topic", ""))
        server_var = tk.StringVar(value=self.config.get("ntfy_server", "https://ntfy.sh"))

        def save_ntfy(*_):
            self.config["ntfy_topic"] = topic_var.get().strip()
            self.config["ntfy_server"] = server_var.get().strip()
            save_config(self.config)

        for label, var in [("Topic:", topic_var), ("Server:", server_var)]:
            r = tk.Frame(frame, bg=BG); r.pack(fill="x", pady=1)
            tk.Label(r, text=label, bg=BG, fg=FG2, font=("Segoe UI", 8),
                     width=7, anchor="w").pack(side="left")
            e = tk.Entry(r, textvariable=var, bg=CARD, fg=FG, insertbackground=FG,
                         relief="flat", font=("Segoe UI", 9))
            e.pack(side="left", fill="x", expand=True, ipady=2)
            e.bind("<FocusOut>", save_ntfy)

        push_status = tk.Label(frame, text="", bg=BG, fg=FG3, font=("Segoe UI", 8))

        def test_push():
            save_ntfy()
            topic = topic_var.get().strip()
            if not topic:
                push_status.config(text="Set a topic first."); return
            server = server_var.get().strip() or "https://ntfy.sh"
            threading.Thread(target=self._ntfy_post,
                             args=(f"{server}/{topic}", "AI Island test",
                                   "If you see this on your phone, push works."),
                             daemon=True).start()
            push_status.config(text=f"Test sent to {server}/{topic}")

        tk.Button(frame, text="Send test push", command=test_push, bg=CARD, fg=FG,
                  relief="flat", font=("Segoe UI", 8), padx=8).pack(anchor="w", pady=(2, 0))
        push_status.pack(anchor="w")

        # Two-way: Allow/Deny buttons in the phone notification.
        replies_var = tk.BooleanVar(value=self.config.get("ntfy_replies", False))
        reply_topic_var = tk.StringVar(value=self.config.get("ntfy_reply_topic", ""))

        def toggle_replies():
            self.config["ntfy_replies"] = replies_var.get()
            if replies_var.get() and not reply_topic_var.get().strip():
                import random
                rt = "ai-island-rp-" + "".join(random.choice("0123456789abcdef") for _ in range(12))
                reply_topic_var.set(rt)
                self.config["ntfy_reply_topic"] = rt
            save_config(self.config)

        tk.Checkbutton(frame, text="Allow approving from the phone (Allow/Deny buttons)",
                       variable=replies_var, command=toggle_replies, bg=BG, fg=FG2,
                       selectcolor=CARD, activebackground=BG,
                       font=("Segoe UI", 9)).pack(anchor="w", pady=(6, 0))
        tk.Label(frame, text="Anyone who learns the reply topic can approve commands on this PC. Keep it secret.",
                 bg=BG, fg=ORANGE, font=("Segoe UI", 8), wraplength=420,
                 justify="left").pack(anchor="w")
        rr = tk.Frame(frame, bg=BG); rr.pack(fill="x", pady=1)
        tk.Label(rr, text="Reply:", bg=BG, fg=FG2, font=("Segoe UI", 8),
                 width=7, anchor="w").pack(side="left")
        re_ = tk.Entry(rr, textvariable=reply_topic_var, bg=CARD, fg=FG,
                       insertbackground=FG, relief="flat", font=("Consolas", 8))
        re_.pack(side="left", fill="x", expand=True, ipady=2)
        re_.bind("<FocusOut>", lambda *_: (self.config.__setitem__("ntfy_reply_topic",
                                                                   reply_topic_var.get().strip()),
                                           save_config(self.config)))

        tk.Label(frame, text="Hook health", bg=BG, fg=FG,
                 font=("Segoe UI", 10, "bold")).pack(anchor="w", pady=(10, 3))
        for agent, ok, detail in hook_health():
            row = tk.Frame(frame, bg=BG)
            row.pack(fill="x", anchor="w")
            tk.Label(row, text="✓" if ok else "!", bg=BG,
                     fg=(GREEN if ok else ORANGE),
                     font=("Segoe UI", 9, "bold")).pack(side="left")
            tk.Label(row, text=f" {agent} — {detail}", bg=BG, fg=FG3,
                     font=("Segoe UI", 8)).pack(side="left")

        # The checks above only prove a config file mentions our adapter. This
        # is the live signal: the agent is running and nothing reaches us.
        hookless = sorted(AGENT_NAMES.get(a, a) for a in self.store.hookless)
        if hookless:
            warn = tk.Frame(frame, bg=BG)
            warn.pack(fill="x", anchor="w", pady=(6, 0))
            tk.Label(warn, text="!", bg=BG, fg=ORANGE,
                     font=("Segoe UI", 9, "bold")).pack(side="left", anchor="n")
            tk.Label(warn,
                     text=(f" Running now with no hook events reaching us: "
                           f"{', '.join(hookless)}.\n"
                           f" Re-run install_hooks.py — the checks above can pass "
                           f"while hooks still fail to fire."),
                     bg=BG, fg=ORANGE, font=("Segoe UI", 8), justify="left",
                     wraplength=430).pack(side="left", anchor="w")

        if self.store.ignored:
            tk.Label(frame, text="Ignored sessions", bg=BG, fg=FG,
                     font=("Segoe UI", 10, "bold")).pack(anchor="w", pady=(10, 3))
            for key in sorted(self.store.ignored):
                row = tk.Frame(frame, bg=BG)
                row.pack(fill="x", anchor="w")
                tk.Label(row, text=key[:50], bg=BG, fg=FG3,
                         font=("Consolas", 8)).pack(side="left")
                tk.Button(row, text="unignore", bg=CARD, fg=FG2, relief="flat",
                          font=("Segoe UI", 7), padx=6,
                          command=lambda k=key, win=w: (self.store.unignore(k),
                                                        win.destroy(),
                                                        self.show_settings())
                          ).pack(side="right")

        btns = tk.Frame(frame, bg=BG)
        btns.pack(fill="x", pady=(12, 0))
        tk.Button(btns, text="Close", command=w.destroy, bg=CARD, fg=FG,
                  relief="flat", padx=12).pack(side="left")
        tk.Button(btns, text="Quit AI Island", command=self.root.destroy,
                  bg="#7a2626", fg=FG, relief="flat", padx=12).pack(side="right")

    # ---------------------------------------------------------------- bar

    def apply_bar_preference(self):
        """The bar and the pet are independent surfaces — either can run alone."""
        if self.config.get("hide_bar"):
            self.root.withdraw()
        else:
            self.root.deiconify()

    def place_bar(self):
        self.root.update_idletasks()
        w = self.root.winfo_reqwidth()
        x = (self.root.winfo_screenwidth() - w) // 2
        self.root.geometry(f"+{x}+0")

    def draw_bar(self, snap):
        """Notch-style bar: rounded bottom, mini sprites left, count right."""
        c, w, h = self.bar, self.bar_w, self.bar_h
        c.delete("all")
        kit.round_rect(c, 0, -14, w, h, r=13, fill="black", outline="")
        waiting = sum(1 for s in snap if s["status"] == "waiting")

        x = 12
        for s in snap[:3]:
            agent = s.get("agent", "claude-code")
            grid = kit.creature_grid(agent)
            rows, cols = len(grid), len(grid[0])
            bob = s["status"] in ("working", "waiting") and self._bar_frame
            col = ORANGE if s["status"] == "waiting" else kit._CREATURE_TINT.get(agent, GREEN)
            cell = 2
            top = (h - rows * cell) // 2 + (cell if bob else 0)
            for r in range(rows):
                for xx in range(cols):
                    if grid[r][xx]:
                        c.create_rectangle(x + xx * cell, top + r * cell,
                                           x + xx * cell + cell - 1,
                                           top + r * cell + cell - 1,
                                           fill=col, outline="")
            x += cols * cell + 6
        if not snap:
            c.create_text(16, h / 2, text="*", fill="#5b5f66",
                          anchor="w", font=kit.font(10, "bold"))

        if waiting:
            c.create_oval(w - 30, h / 2 - 4, w - 22, h / 2 + 4,
                          fill=ORANGE, outline="")
            c.create_text(w - 16, h / 2, text=str(waiting), fill=ORANGE,
                          font=kit.font(9, "bold"))
        elif snap:
            c.create_oval(w - 30, h / 2 - 3, w - 24, h / 2 + 3,
                          fill=GREEN, outline="")
            c.create_text(w - 16, h / 2, text=str(len(snap)), fill="#c0c4ca",
                          font=kit.font(9, "bold"))

    def tick(self):
        snap = self.store.snapshot()
        self._bar_frame ^= 1
        # Redraw only when something actually changed, or while animating.
        sig = tuple((s["id"], s["status"]) for s in snap)
        animating = any(s["status"] in ("working", "waiting") for s in snap)
        if sig != self._bar_sig or animating:
            self._bar_sig = sig
            self.draw_bar(snap)
            self.place_bar()
        if self.store.changed.is_set():
            self.store.changed.clear()
            if self.panel:
                self.render_panel()
            self.pet.refresh_popover()
        self.root.after(450, self.tick)

    def on_waiting(self, session):
        if not self.config.get("muted"):
            beep()
        self.push_ntfy(session)
        self.root.after(0, self.pet.alert)
        if not self.config.get("hide_bar"):
            self.root.after(0, self.show_panel)

    def push_ntfy(self, session):
        topic = (self.config.get("ntfy_topic") or "").strip()
        if not topic:
            return
        server = (self.config.get("ntfy_server") or "https://ntfy.sh").strip()
        title = f"{session.get('label', 'Session')} needs your input"
        p = session.get("pending") or {}
        body = (f"{p['tool_name']}: {p.get('summary', '')[:140]}" if p
                else session.get("activity") or "waiting")
        # Allow/Deny buttons when phone replies are on and something is pending.
        actions = None
        reply_topic = (self.config.get("ntfy_reply_topic") or "").strip()
        if p and self.config.get("ntfy_replies") and reply_topic:
            reply_url = f"{server}/{reply_topic}"
            rid = p["request_id"]
            actions = (f"http, Allow, {reply_url}, method=POST, body=allow:{rid}, clear=true; "
                       f"http, Deny, {reply_url}, method=POST, body=deny:{rid}, clear=true")
        threading.Thread(target=self._ntfy_post,
                         args=(f"{server}/{topic}", title, body, actions),
                         daemon=True).start()

    @staticmethod
    def _ntfy_post(url, title, body, actions=None):
        import urllib.request
        # Header values must be ASCII — emoji here makes ntfy reject the push.
        def ascii_safe(s):
            return "".join(c if ord(c) < 128 else " " for c in s).strip()
        headers = {"Title": ascii_safe(title), "Tags": "orange_circle",
                   "Priority": "default"}
        if actions:
            headers["Actions"] = ascii_safe(actions)
        try:
            req = urllib.request.Request(url, data=body.encode(), headers=headers)
            with urllib.request.urlopen(req, timeout=10) as r:
                log(f"ntfy push HTTP {r.status}")
        except Exception as e:
            log(f"ntfy push failed: {e}")

    # -------------------------------------------------------------- panel

    def toggle_panel(self):
        if self.panel:
            self.hide_panel()
        else:
            self.pinned = True
            self.show_panel()

    def show_panel(self):
        if self.panel:
            self.render_panel()
            return
        self.panel = tk.Toplevel(self.root)
        self.panel.overrideredirect(True)
        self.panel.attributes("-topmost", True)
        self.panel.configure(bg=BG)
        self.frame = tk.Frame(self.panel, bg=BG, padx=10, pady=8)
        self.frame.pack()
        self.render_panel()

    def hide_panel(self):
        self.pinned = False
        if self.panel:
            self.panel.destroy()
            self.panel = None

    def render_panel(self):
        if not self.panel:
            return
        for w in self.frame.winfo_children():
            w.destroy()

        head = tk.Frame(self.frame, bg=BG)
        head.pack(fill="x", pady=(0, 8))
        mark = tk.Canvas(head, width=22, height=22, bg=BG, highlightthickness=0)
        kit.round_rect(mark, 0, 0, 21, 21, r=6, fill=ORANGE, outline="")
        mark.create_text(11, 11, text="*", fill=FG, font=kit.font(12, "bold"))
        mark.pack(side="left", padx=(0, 7))
        tk.Label(head, text="AI Island", bg=BG, fg=FG,
                 font=kit.font(11, "bold")).pack(side="left")
        snap = self.store.snapshot()
        if snap:
            tk.Label(head, text=f"{len(snap)} active", bg=BG, fg=FG2,
                     font=kit.font(9, "bold")).pack(side="left", padx=(8, 0))
        waiting = sum(1 for s in snap if s["status"] == "waiting")
        if waiting:
            pill = kit.Badge(head, f"{waiting} waiting", "#4a3418", bg=BG)
            pill.pack(side="left", padx=6)
        kit.FlatButton(head, "\u2715", self.hide_panel, bg=BG, fg=FG3,
                       padx=6, pady=2, weight="normal").pack(side="right")
        kit.FlatButton(head, "\u2699", self.show_settings, bg=BG, fg=FG3,
                       padx=6, pady=2, weight="normal").pack(side="right")

        if self.usage:
            self.render_usage()

        if not snap:
            tk.Label(self.frame, text="No active agent sessions", bg=BG, fg=FG3,
                     font=kit.font(9), pady=16).pack()
        for s in snap:
            self.render_card(s)

        self.panel.update_idletasks()
        w = self.panel.winfo_reqwidth()
        x = (self.panel.winfo_screenwidth() - w) // 2
        bar_h = self.root.winfo_height()
        self.panel.geometry(f"+{x}+{bar_h + 4}")

    def render_usage(self):
        strip = tk.Frame(self.frame, bg=BG)
        strip.pack(fill="x", pady=(0, 8))
        for agent, wins in self.usage.items():
            kit.Badge(strip, AGENT_NAMES.get(agent, agent),
                      kit.BADGE.get(agent, "#555"), bg=BG).pack(side="left", padx=(0, 6))
            for lbl, pct in wins:
                tk.Label(strip, text=lbl, bg=BG, fg=FG3,
                         font=kit.font(8)).pack(side="left")
                kit.UsageBar(strip, pct, bg=BG).pack(side="left", padx=3)
                col = RED if pct >= 85 else (ORANGE if pct >= 60 else GREEN)
                tk.Label(strip, text=f"{int(round(pct))}%", bg=BG, fg=col,
                         font=kit.font(9, "bold")).pack(side="left", padx=(0, 10))

    def render_card(self, s):
        key = s["id"]
        waiting = s["status"] == "waiting"
        card = kit.Card(self.frame, waiting=waiting)
        card.pack(fill="x", pady=3)
        inner = card.body
        cbg = kit.WAIT_BG if waiting else CARD

        top = tk.Frame(inner, bg=cbg)
        top.pack(fill="x")
        kit.Sprite(top, s.get("agent", "claude-code"), s["status"], cell=4, bg=cbg,
                   seed=key).pack(side="left", padx=(0, 9))

        titles = tk.Frame(top, bg=cbg)
        titles.pack(side="left", fill="x", expand=True)
        title = s["label"] + (f" \u00b7 {s['title']}" if s.get("title") else "")
        tl = tk.Label(titles, text=title[:60], bg=cbg, fg=FG, anchor="w",
                      font=kit.font(10, "bold"), cursor="hand2")
        tl.pack(fill="x")
        tl.bind("<Button-1>", lambda e, k=key: self.toggle_expand(k))

        right = tk.Frame(top, bg=cbg)
        right.pack(side="right")
        kit.StatusDot(right, s["status"], bg=cbg).pack(side="right", padx=(6, 0))
        kit.Badge(right, AGENT_NAMES.get(s["agent"], s["agent"]),
                  kit.BADGE.get(s["agent"], "#555"), bg=cbg).pack(side="right")
        if s.get("model"):
            tk.Label(right, text=s["model"], bg=cbg, fg=FG2,
                     font=kit.font(8, "bold")).pack(side="right", padx=(0, 6))
        # Compact, dim row actions — kept out of the card body so every card
        # stays two or three lines tall like the macOS one.
        for glyph, tip, cmd in (
                ("\u2715", "remove", lambda k=key: self.store.remove(k)),
                ("\u25CB", "mute", lambda k=key: self.store.ignore(k)),
                ("\u270e", "rename", lambda k=key, l=s["label"]: self.rename_session(k, l))):
            kit.FlatButton(right, glyph, cmd, bg=cbg, fg="#5b5f66", padx=4,
                           pady=0, size=9, weight="normal").pack(side="right")

        if s.get("user_prompt"):
            row = tk.Frame(inner, bg=cbg)
            row.pack(fill="x", pady=(3, 0))
            tk.Label(row, text="You:", bg=cbg, fg=FG2,
                     font=kit.font(9, "bold")).pack(side="left")
            tk.Label(row, text=s["user_prompt"][:78], bg=cbg, fg=FG2, anchor="w",
                     font=kit.font(9)).pack(side="left", fill="x", expand=True)

        tasks = s.get("tasks") or []
        prog = [t for t in tasks if t["status"] == "in_progress"]
        done = sum(1 for t in tasks if t["status"] == "done")
        if s.get("activity") and s["status"] in ("working", "waiting"):
            col = ORANGE if waiting else GREEN
            tk.Label(inner, text=s["activity"][:80], bg=cbg, fg=col, anchor="w",
                     font=kit.font(9, "bold")).pack(fill="x", pady=(2, 0))
        elif s.get("assistant_reply"):
            tk.Label(inner, text=s["assistant_reply"][:80], bg=cbg, fg=FG3,
                     anchor="w", font=kit.font(9)).pack(fill="x", pady=(2, 0))

        if tasks:
            if prog and s["status"] == "working":
                tk.Label(inner, text=f"Step {done + 1}/{len(tasks)} \u00b7 {prog[0]['subject']}"[:78],
                         bg=cbg, fg=GREEN, anchor="w",
                         font=kit.font(9, "bold")).pack(fill="x")
            tk.Label(inner, text=f"{done} done \u00b7 {len(prog)} in progress \u00b7 "
                                 f"{len(tasks) - done - len(prog)} open",
                     bg=cbg, fg=FG3, anchor="w", font=kit.font(8)).pack(fill="x")

        if key in self.expanded:
            box = tk.Frame(inner, bg="#101114")
            box.pack(fill="x", pady=(6, 0), ipady=4, ipadx=6)
            icons = {"prompt": "\u203a", "reply": "*", "tool": "\u00b7", "error": "!"}
            dot = "\u00b7"
            for item in (s.get("history") or [])[-8:]:
                t = time.strftime("%H:%M", time.localtime(item.get("time", 0)))
                icon = icons.get(item["kind"], dot)
                tk.Label(box, text=f"{t} {icon} {item['text'][:88]}",
                         bg="#101114", fg=FG3, anchor="w", justify="left",
                         font=kit.mono(8)).pack(fill="x")
            tk.Label(box, text=s.get("cwd") or "", bg="#101114", fg="#5b5f66",
                     anchor="w", font=kit.mono(7)).pack(fill="x")

        p = s.get("pending")
        if p:
            self.render_pending(inner, p, cbg)
        card.finish()

    def render_pending(self, inner, p, cbg):
        box = tk.Frame(inner, bg="#1d1710")
        box.pack(fill="x", pady=(6, 0), ipady=6, ipadx=8)
        rid = p["request_id"]
        options = p.get("options") or []
        if options:
            tk.Label(box, text=p.get("summary") or "The agent has a question",
                     bg="#1d1710", fg=ORANGE, anchor="w", justify="left",
                     wraplength=400, font=kit.font(9, "bold")).pack(fill="x")
            for opt in options:
                kit.FlatButton(box, opt[:60],
                               lambda o=opt: self.store.resolve(rid, "deny",
                                                                f"The user answered: {o}"),
                               bg="#3a2f1d", fg=FG, padx=10, pady=4,
                               size=9, weight="normal").pack(fill="x", pady=1)
            kit.FlatButton(box, "answer in the app instead",
                           lambda: self.store.resolve(rid, "none"),
                           bg="#1d1710", fg=FG3, padx=2, pady=2, size=8,
                           weight="normal").pack(anchor="w", pady=(3, 0))
            return

        tk.Label(box, text=f"\u270b {p['tool_name']}", bg="#1d1710", fg=ORANGE,
                 anchor="w", font=kit.font(9, "bold")).pack(fill="x")
        if p.get("summary"):
            tk.Label(box, text=p["summary"][:220], bg="#141017", fg=FG2, anchor="w",
                     justify="left", wraplength=396, font=kit.mono(8),
                     padx=6, pady=4).pack(fill="x", pady=(3, 0))
        # tkinter Entry has no placeholder; fake one so the field doesn't read
        # as an empty dead band.
        reason = tk.StringVar()
        ent = tk.Entry(box, textvariable=reason, bg="#2a2118", fg="#6a6e75",
                       insertbackground=FG2, relief="flat", font=kit.font(8))
        ent.pack(fill="x", pady=(5, 0), ipady=2)
        hint = "deny reason (optional) \u2014 sent to the agent"
        ent.insert(0, hint)

        def _focus_in(_e):
            if reason.get() == hint:
                ent.delete(0, "end")
                ent.configure(fg=FG2)

        def _focus_out(_e):
            if not reason.get().strip():
                ent.insert(0, hint)
                ent.configure(fg="#6a6e75")

        ent.bind("<FocusIn>", _focus_in)
        ent.bind("<FocusOut>", _focus_out)
        row = tk.Frame(box, bg="#1d1710")
        row.pack(fill="x", pady=(5, 0))
        kit.FlatButton(row, "\u2713  Allow", lambda: self.store.resolve(rid, "allow"),
                       bg="#1f7a33", hover="#279440", padx=18,
                       pady=5).pack(side="left", padx=(0, 6))
        kit.FlatButton(row, "\u2715  Deny",
                       lambda: self.store.resolve(rid, "deny",
                                                  (reason.get().strip() if reason.get().strip() != hint else "") or "Denied from AI Island"),
                       bg="#7a2626", hover="#943030", padx=18,
                       pady=5).pack(side="left")
        # Only when the adapter could name a narrow rule. The rule is printed
        # verbatim so a persisted grant is never a surprise.
        arule = p.get("always_rule")
        if arule:
            kit.FlatButton(box, f"\u2713 Always allow   {arule[:52]}",
                           lambda: self.store.resolve(rid, "allow_always"),
                           bg="#1b4d2a", hover="#236434", fg=FG, padx=10,
                           pady=4, size=8, weight="normal").pack(fill="x", pady=(5, 0))

    def bar_menu(self, event):
        m = tk.Menu(self.root, tearoff=0, bg=CARD, fg=FG)
        m.add_command(label="Show board", command=self.show_panel)
        m.add_command(label="Settings", command=self.show_settings)
        m.add_command(label=("Hide pet" if self.config.get("show_pet") else "Show pet"),
                      command=self.toggle_pet)
        m.add_separator()
        m.add_command(label="Quit AI Island", command=self.root.destroy)
        m.tk_popup(event.x_root, event.y_root)

    def toggle_pet(self):
        self.config["show_pet"] = not self.config.get("show_pet")
        save_config(self.config)
        self.pet.apply_preference()

    def toggle_expand(self, key):
        if key in self.expanded:
            self.expanded.discard(key)
        else:
            self.expanded.add(key)
        self.render_panel()

    def rename_session(self, key, current):
        from tkinter import simpledialog
        label = simpledialog.askstring("Rename session", "Label:",
                                       initialvalue=current, parent=self.panel or self.root)
        if label is not None:
            self.store.rename(key, label.strip())
            self.render_panel()

    # -------------------------------------------------------------- usage

    def usage_loop(self):
        while True:
            self.usage = fetch_usage()
            time.sleep(120)

    def run(self):
        self.root.mainloop()


if __name__ == "__main__":
    if "--headless" in sys.argv:      # server + watchers only, for testing
        store = Store()
        start_server(store)
        CodexWatcher(store).start()
        AntigravityWatcher(store).start()
        print(f"headless on 127.0.0.1: ready")
        try:
            while True:
                time.sleep(3600)
        except KeyboardInterrupt:
            pass
    else:
        App().run()
