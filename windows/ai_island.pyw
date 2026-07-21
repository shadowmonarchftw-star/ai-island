"""AI Island for Windows — floating status bar for AI coding agents.

Run directly (needs Python 3.9+): double-click this file, or `pythonw ai_island.pyw`.
Build a standalone .exe with build-exe.bat (PyInstaller).
"""
import sys
import threading
import time
import tkinter as tk

from ai_island_core import (
    AGENT_NAMES, AntigravityWatcher, CodexWatcher, LivenessThread,
    NtfyReplyThread, Store, fetch_usage, hook_health, load_config, log,
    save_config, start_server,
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
         "antigravity": "#26998c"}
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

        self.root = tk.Tk()
        self.root.overrideredirect(True)
        self.root.attributes("-topmost", True)
        self.root.configure(bg="black")
        self.bar = tk.Label(self.root, text="", bg="black", fg=FG2,
                            font=("Segoe UI", 9, "bold"), padx=14, pady=3)
        self.bar.pack()
        self.bar.bind("<Button-1>", lambda e: self.toggle_panel())
        self.bar.bind("<Button-3>", self.bar_menu)   # right-click: quit lives here
        self.place_bar()

        self.panel = None
        self.pinned = False

        start_server(self.store)
        CodexWatcher(self.store).start()
        AntigravityWatcher(self.store).start()
        LivenessThread(self.store).start()
        NtfyReplyThread(self.store, lambda: self.config).start()
        threading.Thread(target=self.usage_loop, daemon=True).start()
        self.start_tray()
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

    def place_bar(self):
        self.root.update_idletasks()
        w = self.root.winfo_reqwidth()
        x = (self.root.winfo_screenwidth() - w) // 2
        self.root.geometry(f"+{x}+0")

    def tick(self):
        snap = self.store.snapshot()
        waiting = sum(1 for s in snap if s["status"] == "waiting")
        if waiting:
            self.bar.config(text=f"⚠ {waiting} waiting — click", fg=ORANGE)
        elif snap:
            self.bar.config(text=f"✳ {len(snap)} active", fg=GREEN)
        else:
            self.bar.config(text="✳ AI Island", fg=FG3)
        self.place_bar()
        if self.store.changed.is_set():
            self.store.changed.clear()
            if self.panel:
                self.render_panel()
        self.root.after(500, self.tick)

    def on_waiting(self, session):
        if not self.config.get("muted"):
            beep()
        self.push_ntfy(session)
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
        head.pack(fill="x", pady=(0, 6))
        tk.Label(head, text="AI Island", bg=BG, fg=FG,
                 font=("Segoe UI", 10, "bold")).pack(side="left")
        parts = []
        for agent, wins in self.usage.items():
            txt = " ".join(f"{lbl} {int(round(pct))}%" for lbl, pct in wins)
            parts.append(f"{AGENT_NAMES[agent]}: {txt}")
        if parts:
            tk.Label(head, text="   ".join(parts), bg=BG, fg=FG3,
                     font=("Segoe UI", 8)).pack(side="left", padx=10)
        tk.Button(head, text="✕", command=self.hide_panel, bg=BG, fg=FG3,
                  relief="flat", font=("Segoe UI", 9)).pack(side="right")
        tk.Button(head, text="⚙", command=self.show_settings, bg=BG, fg=FG3,
                  relief="flat", font=("Segoe UI", 9)).pack(side="right")

        snap = self.store.snapshot()
        if not snap:
            tk.Label(self.frame, text="No active agent sessions", bg=BG, fg=FG3,
                     font=("Segoe UI", 9), pady=12).pack()
        for s in snap:
            self.render_card(s)

        self.panel.update_idletasks()
        w = self.panel.winfo_reqwidth()
        x = (self.panel.winfo_screenwidth() - w) // 2
        bar_h = self.root.winfo_height()
        self.panel.geometry(f"+{x}+{bar_h + 4}")

    def render_card(self, s):
        key = s["id"]
        card = tk.Frame(self.frame, bg=CARD, padx=8, pady=6)
        card.pack(fill="x", pady=3)
        top = tk.Frame(card, bg=CARD)
        top.pack(fill="x")
        title = s["label"] + (f" · {s['title']}" if s.get("title") else "")
        title_lbl = tk.Label(top, text=title[:70], bg=CARD, fg=FG,
                             font=("Segoe UI", 9, "bold"), cursor="hand2")
        title_lbl.pack(side="left")
        title_lbl.bind("<Button-1>", lambda e, k=key: self.toggle_expand(k))

        def small_btn(text, cmd, tip_color=FG3):
            tk.Button(top, text=text, command=cmd, bg=CARD, fg=tip_color,
                      relief="flat", font=("Segoe UI", 8), padx=2).pack(side="right")

        small_btn("✕", lambda k=key: self.store.remove(k))
        small_btn("🔕", lambda k=key: self.store.ignore(k))
        small_btn("✎", lambda k=key, lbl=s["label"]: self.rename_session(k, lbl))
        tk.Label(top, text="●", bg=CARD, fg=STATUS_COLOR.get(s["status"], FG3),
                 font=("Segoe UI", 9)).pack(side="right")
        tk.Label(top, text=AGENT_NAMES.get(s["agent"], s["agent"]), bg=BADGE.get(s["agent"], "#555"),
                 fg=FG, font=("Segoe UI", 7, "bold"), padx=6, pady=1).pack(side="right", padx=4)

        if s.get("user_prompt"):
            tk.Label(card, text=("You: " + s["user_prompt"])[:90], bg=CARD, fg=FG2,
                     font=("Segoe UI", 8), anchor="w").pack(fill="x")
        if s.get("activity") and s["status"] in ("working", "waiting"):
            color = ORANGE if s["status"] == "waiting" else GREEN
            tk.Label(card, text=s["activity"][:90], bg=CARD, fg=color,
                     font=("Segoe UI", 8), anchor="w").pack(fill="x")
        elif s.get("assistant_reply"):
            tk.Label(card, text=s["assistant_reply"][:90], bg=CARD, fg=FG3,
                     font=("Segoe UI", 8), anchor="w").pack(fill="x")

        tasks = s.get("tasks") or []
        if tasks:
            done = sum(1 for t in tasks if t["status"] == "done")
            prog = [t for t in tasks if t["status"] == "in_progress"]
            if prog and s["status"] == "working":
                tk.Label(card, text=f"Step {done + 1}/{len(tasks)} · {prog[0]['subject']}"[:90],
                         bg=CARD, fg=GREEN, font=("Segoe UI", 8, "bold"), anchor="w").pack(fill="x")
            tk.Label(card, text=f"Tasks: {done} done, {len(prog)} in progress, "
                                f"{len(tasks) - done - len(prog)} open",
                     bg=CARD, fg=FG3, font=("Segoe UI", 8), anchor="w").pack(fill="x")

        if key in self.expanded:
            hist = s.get("history") or []
            box = tk.Frame(card, bg="#101114", padx=6, pady=4)
            box.pack(fill="x", pady=(4, 0))
            icons = {"prompt": "›", "reply": "✳", "tool": "⚙", "error": "!"}
            for item in hist[-8:]:
                t = time.strftime("%H:%M", time.localtime(item.get("time", 0)))
                tk.Label(box, text=f"{t} {icons.get(item['kind'], '·')} {item['text'][:100]}",
                         bg="#101114", fg=FG3, font=("Consolas", 8), anchor="w",
                         justify="left").pack(fill="x")
            tk.Label(box, text=s.get("cwd") or "", bg="#101114", fg=FG3,
                     font=("Consolas", 7), anchor="w").pack(fill="x")

        p = s.get("pending")
        if p:
            box = tk.Frame(card, bg="#26211a", padx=6, pady=5)
            box.pack(fill="x", pady=(4, 0))
            rid = p["request_id"]
            options = p.get("options") or []
            if options:
                # Question card: options as buttons; answer rides the reason.
                tk.Label(box, text=f"❓ {p['summary'] or 'The agent has a question'}",
                         bg="#26211a", fg=ORANGE, font=("Segoe UI", 9, "bold"),
                         anchor="w", justify="left", wraplength=430).pack(fill="x")
                for opt in options:
                    tk.Button(box, text=opt, bg="#3a2f1d", fg=FG, relief="flat",
                              font=("Segoe UI", 9), anchor="w", padx=10,
                              command=lambda o=opt: self.store.resolve(
                                  rid, "deny", f"The user answered: {o}")
                              ).pack(fill="x", pady=1)
                tk.Button(box, text="Answer in the app instead", bg="#26211a", fg=FG3,
                          relief="flat", font=("Segoe UI", 8),
                          command=lambda: self.store.resolve(rid, "none")
                          ).pack(anchor="w", pady=(3, 0))
            else:
                tk.Label(box, text=f"✋ {p['tool_name']}", bg="#26211a", fg=ORANGE,
                         font=("Consolas", 9, "bold"), anchor="w").pack(fill="x")
                if p["summary"]:
                    tk.Label(box, text=p["summary"][:200], bg="#26211a", fg=FG2,
                             font=("Consolas", 8), anchor="w", justify="left",
                             wraplength=430).pack(fill="x")
                reason_var = tk.StringVar()
                entry = tk.Entry(box, textvariable=reason_var, bg="#1a1712", fg=FG2,
                                 insertbackground=FG2, relief="flat",
                                 font=("Segoe UI", 8))
                entry.pack(fill="x", pady=(4, 0), ipady=2)
                entry.insert(0, "")
                tk.Label(box, text="deny reason (optional) — sent to the agent",
                         bg="#26211a", fg=FG3, font=("Segoe UI", 7),
                         anchor="w").pack(fill="x")
                btns = tk.Frame(box, bg="#26211a")
                btns.pack(fill="x", pady=(4, 0))

                def do_deny(r=rid, v=reason_var):
                    reason = v.get().strip() or "Denied from AI Island"
                    self.store.resolve(r, "deny", reason)

                tk.Button(btns, text="✓ Allow", bg="#1f7a33", fg=FG, relief="flat",
                          font=("Segoe UI", 9, "bold"), padx=14,
                          command=lambda: self.store.resolve(rid, "allow")).pack(side="left", padx=(0, 6))
                tk.Button(btns, text="✕ Deny", bg="#7a2626", fg=FG, relief="flat",
                          font=("Segoe UI", 9, "bold"), padx=14,
                          command=do_deny).pack(side="left")

    def bar_menu(self, event):
        m = tk.Menu(self.root, tearoff=0, bg=CARD, fg=FG)
        m.add_command(label="Show board", command=self.show_panel)
        m.add_command(label="Settings", command=self.show_settings)
        m.add_separator()
        m.add_command(label="Quit AI Island", command=self.root.destroy)
        m.tk_popup(event.x_root, event.y_root)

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
