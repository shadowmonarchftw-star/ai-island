"""Floating pet for the Windows island — a small draggable sprite you can
park anywhere. Independent of the bar: either surface can run alone.

Clicking it opens a compact popover with just the session that needs you,
including Allow/Deny, rather than the full board.
"""
import sys
import tkinter as tk

try:
    import ctypes
except ImportError:
    ctypes = None

import ui_kit as kit
from ai_island_core import AGENT_NAMES, save_config

SIZE = 58
DRAG_THRESHOLD = 4      # px of movement before a press counts as a drag

SM_XVIRTUALSCREEN = 76
SM_YVIRTUALSCREEN = 77
SM_CXVIRTUALSCREEN = 78
SM_CYVIRTUALSCREEN = 79


def _virtual_screen_bounds(root):
    """Bounds of the full desktop spanning every monitor.

    Tk's winfo_screenwidth/height only report the primary display, which
    clamps dragging to it even when extended screens are attached. Falls
    back to the primary screen off Windows (dev-only; -transparentcolor
    is Windows-only too).
    """
    if sys.platform == "win32" and ctypes:
        user32 = ctypes.windll.user32
        left = user32.GetSystemMetrics(SM_XVIRTUALSCREEN)
        top = user32.GetSystemMetrics(SM_YVIRTUALSCREEN)
        width = user32.GetSystemMetrics(SM_CXVIRTUALSCREEN)
        height = user32.GetSystemMetrics(SM_CYVIRTUALSCREEN)
        return left, top, left + width, top + height
    w, h = root.winfo_screenwidth(), root.winfo_screenheight()
    return 0, 0, w, h


class Pet:
    def __init__(self, app):
        self.app = app          # the App instance (store, config, root)
        self.win = None
        self.popover = None
        self._frame = 0
        self._job = None
        self._press = None
        self._moved = False

    # ------------------------------------------------------------- state
    @property
    def store(self):
        return self.app.store

    def focus_session(self):
        """Waiting beats working beats most recent."""
        snap = self.store.snapshot()
        for status in ("waiting", "working"):
            for s in snap:
                if s["status"] == status:
                    return s
        return snap[0] if snap else None

    # ----------------------------------------------------------- lifecycle
    def apply_preference(self):
        if self.app.config.get("show_pet"):
            self.show()
        else:
            self.hide()

    def show(self):
        if self.win:
            return
        w = tk.Toplevel(self.app.root)
        w.overrideredirect(True)
        w.attributes("-topmost", True)
        # -transparentcolor is Windows-only; elsewhere the pet just keeps a
        # solid dark square, which is fine for development.
        try:
            w.attributes("-transparentcolor", "#010203")
            bg = "#010203"
        except tk.TclError:
            bg = "#101114"
        w.configure(bg=bg)
        self.bg = bg
        self.canvas = tk.Canvas(w, width=SIZE, height=SIZE, bg=bg,
                                highlightthickness=0, bd=0)
        self.canvas.pack()
        self.canvas.bind("<Button-1>", self._on_press)
        self.canvas.bind("<B1-Motion>", self._on_drag)
        self.canvas.bind("<ButtonRelease-1>", self._on_release)
        self.canvas.bind("<Button-3>", lambda e: self.app.bar_menu(e))
        self.win = w
        x = self.app.config.get("pet_x")
        y = self.app.config.get("pet_y")
        if x is None or y is None:
            x = w.winfo_screenwidth() - SIZE - 60
            y = 80
        x, y = self._clamp(x, y)
        w.geometry(f"+{int(x)}+{int(y)}")
        self.draw()
        self._tick()

    def hide(self):
        self.close_popover()
        if self._job:
            try:
                self.app.root.after_cancel(self._job)
            except Exception:
                pass
            self._job = None
        if self.win:
            self.win.destroy()
            self.win = None

    def reset_position(self):
        self.app.config.pop("pet_x", None)
        self.app.config.pop("pet_y", None)
        save_config(self.app.config)
        if self.win:
            self.hide()
            self.show()

    def alert(self):
        """A session needs input — surface the pet and pop its card."""
        if not self.app.config.get("show_pet"):
            return
        self.show()
        self.open_popover()

    def _clamp(self, x, y):
        left, top, right, bottom = _virtual_screen_bounds(self.app.root)
        return (max(left, min(int(x), right - SIZE)),
                max(top, min(int(y), bottom - SIZE)))

    # ---------------------------------------------------------------- draw
    def draw(self):
        if not self.win:
            return
        c, s = self.canvas, self.focus_session()
        c.delete("all")
        waiting = bool(s and s["status"] == "waiting")
        ring = kit.ORANGE if waiting else "#3a3d44"
        c.create_oval(2, 2, SIZE - 2, SIZE - 2, fill="#0b0c0e",
                      outline=ring, width=2 if waiting else 1)
        if s:
            agent = s.get("agent", "claude-code")
            grid = kit.creature_grid(agent)
            rows, cols = len(grid), len(grid[0])
            bob = s["status"] in ("working", "waiting") and self._frame
            col = kit.ORANGE if waiting else kit._CREATURE_TINT.get(agent, kit.GREEN)
            cell = 4
            ox = (SIZE - cols * cell) // 2
            oy = (SIZE - rows * cell) // 2 + (cell if bob else 0)
            for r in range(rows):
                for x in range(cols):
                    if grid[r][x]:
                        c.create_rectangle(ox + x * cell, oy + r * cell,
                                           ox + x * cell + cell - 1,
                                           oy + r * cell + cell - 1,
                                           fill=col, outline="")
        else:
            c.create_text(SIZE / 2, SIZE / 2, text="*", fill="#5b5f66",
                          font=kit.font(14, "bold"))

        waiting_n = sum(1 for x in self.store.snapshot() if x["status"] == "waiting")
        if waiting_n:
            c.create_oval(SIZE - 22, 2, SIZE - 2, 22, fill=kit.ORANGE, outline="")
            c.create_text(SIZE - 12, 12, text=str(waiting_n), fill="#1a1205",
                          font=kit.font(9, "bold"))

    def _tick(self):
        self._frame ^= 1
        self.draw()
        if self.win:
            self._job = self.app.root.after(450, self._tick)

    # ---------------------------------------------------------------- drag
    def _on_press(self, e):
        self._press = (e.x_root, e.y_root,
                       self.win.winfo_x(), self.win.winfo_y())
        self._moved = False

    def _on_drag(self, e):
        if not self._press:
            return
        px, py, wx, wy = self._press
        dx, dy = e.x_root - px, e.y_root - py
        if abs(dx) > DRAG_THRESHOLD or abs(dy) > DRAG_THRESHOLD:
            self._moved = True
        x, y = self._clamp(wx + dx, wy + dy)
        self.win.geometry(f"+{x}+{y}")
        if self.popover:
            self.position_popover()

    def _on_release(self, _e):
        if not self._press:
            return
        self._press = None
        if self._moved:                     # a drag — remember where it landed
            self.app.config["pet_x"] = self.win.winfo_x()
            self.app.config["pet_y"] = self.win.winfo_y()
            save_config(self.app.config)
        else:                               # a click — show the card
            self.toggle_popover()

    # ------------------------------------------------------------- popover
    def toggle_popover(self):
        if self.popover:
            self.close_popover()
        else:
            self.open_popover()

    def close_popover(self):
        if self.popover:
            self.popover.destroy()
            self.popover = None

    def open_popover(self):
        self.close_popover()
        if not self.win:
            return
        p = tk.Toplevel(self.app.root)
        p.overrideredirect(True)
        p.attributes("-topmost", True)
        p.configure(bg=kit.BG)
        self.popover = p
        frame = tk.Frame(p, bg=kit.BG, padx=11, pady=10)
        frame.pack()
        self.render_popover(frame)
        self.position_popover()

    def render_popover(self, frame):
        s = self.focus_session()
        if not s:
            tk.Label(frame, text="No active agent sessions", bg=kit.BG,
                     fg=kit.FG3, font=kit.font(9)).pack()
            return
        cbg = kit.BG
        top = tk.Frame(frame, bg=cbg)
        top.pack(fill="x")
        kit.Sprite(top, s.get("agent", "claude-code"), s["status"], cell=3, bg=cbg,
                   seed=s["id"]).pack(side="left", padx=(0, 7))
        tk.Label(top, text=s["label"][:26], bg=cbg, fg=kit.FG,
                 font=kit.font(10, "bold")).pack(side="left")
        kit.Badge(top, AGENT_NAMES.get(s["agent"], s["agent"]),
                  kit.BADGE.get(s["agent"], "#555"), bg=cbg).pack(side="right")

        if s.get("activity") and s["status"] != "done":
            col = kit.ORANGE if s["status"] == "waiting" else kit.GREEN
            tk.Label(frame, text=s["activity"][:60], bg=cbg, fg=col, anchor="w",
                     justify="left", wraplength=270,
                     font=kit.font(9, "bold")).pack(fill="x", pady=(4, 0))
        elif s.get("assistant_reply"):
            tk.Label(frame, text=s["assistant_reply"][:70], bg=cbg, fg=kit.FG3,
                     anchor="w", justify="left", wraplength=270,
                     font=kit.font(9)).pack(fill="x", pady=(4, 0))

        p = s.get("pending")
        if p:
            self.app.render_pending(frame, p, cbg)

        others = len(self.store.snapshot()) - 1
        if others > 0:
            tk.Label(frame, text=f"+{others} other session" + ("" if others == 1 else "s"),
                     bg=cbg, fg="#5b5f66", anchor="w",
                     font=kit.font(8)).pack(fill="x", pady=(5, 0))

    def refresh_popover(self):
        if not self.popover:
            return
        for w in self.popover.winfo_children():
            w.destroy()
        frame = tk.Frame(self.popover, bg=kit.BG, padx=11, pady=10)
        frame.pack()
        self.render_popover(frame)
        self.position_popover()

    def position_popover(self):
        """Under the pet, flipping above near the bottom, clamped horizontally."""
        if not (self.popover and self.win):
            return
        self.popover.update_idletasks()
        pw = self.popover.winfo_reqwidth()
        ph = self.popover.winfo_reqheight()
        left, top, right, bottom = _virtual_screen_bounds(self.app.root)
        px, py = self.win.winfo_x(), self.win.winfo_y()
        x = max(left + 8, min(px + SIZE // 2 - pw // 2, right - pw - 8))
        y = py + SIZE + 8
        if y + ph > bottom - 8:
            y = max(top + 8, py - ph - 8)
        self.popover.geometry(f"+{int(x)}+{int(y)}")
