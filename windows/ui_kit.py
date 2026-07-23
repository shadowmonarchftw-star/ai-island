"""Small tkinter drawing kit so the Windows island can look like the macOS one.

Plain tkinter has no rounded corners, no translucency and no animation, so the
pieces the Mac app gets from SwiftUI are drawn here on a Canvas instead:
rounded cards, the animated pixel sprites, pulsing status dots and usage bars.
No third-party dependencies — the zip must stay "unzip and run".
"""
import tkinter as tk

BG = "#131417"
CARD = "#1c1e22"
CARD_HI = "#24262c"
WAIT_BG = "#2a2118"
WAIT_EDGE = "#8a5a20"
FG = "#ffffff"
FG2 = "#b8b8b8"
FG3 = "#7a7a7a"
GREEN = "#73e673"
ORANGE = "#ffa040"
RED = "#ff5555"

BADGE = {"claude-code": "#d98040", "codex": "#4d73d9", "gemini": "#7359d9",
         "antigravity": "#26998c", "cursor": "#5a616b", "opencode": "#8c7333"}
STATUS_COLOR = {"idle": "#666666", "working": GREEN, "waiting": ORANGE,
                "done": GREEN, "error": RED}

# Segoe UI Variable is Windows 11; the others are fallbacks so the file also
# renders sanely on macOS/Linux while developing.
def font(size, weight="normal"):
    for family in ("Segoe UI Variable Text", "Segoe UI", "SF Pro Text", "Helvetica"):
        try:
            return (family, size, weight)
        except tk.TclError:
            continue
    return ("TkDefaultFont", size, weight)


def mono(size, weight="normal"):
    return ("Cascadia Mono", size, weight)


def round_rect(canvas, x1, y1, x2, y2, r=12, **kw):
    """Rounded rectangle as a smoothed polygon — tkinter has no native one."""
    r = min(r, (x2 - x1) / 2, (y2 - y1) / 2)
    pts = [
        x1 + r, y1, x2 - r, y1, x2, y1, x2, y1 + r,
        x2, y2 - r, x2, y2, x2 - r, y2, x1 + r, y2,
        x1, y2, x1, y2 - r, x1, y1 + r, x1, y1,
    ]
    return canvas.create_polygon(pts, smooth=True, splinesteps=16, **kw)


# One hand-drawn creature per agent — a straight port of the macOS
# AgentCreatures. "#" lit, "." empty; eyes are empty cells that read against
# the dark card. 9 wide x 8 tall. Not anyone's trademarked mascot.
_CREATURE_ART = {
    "claude-code": [".#######.", "#########", "##..#..##", "##..#..##",
                    "#########", "#########", "#########", ".#.#.#.#."],
    "codex":       ["....#....", "..#####..", ".#######.", ".##.#.##.",
                    ".#######.", ".#######.", ".#.#.#.#.", ".#.....#."],
    "gemini":      [".##...##.", ".###.###.", ".#######.", ".#######.",
                    ".##.#.##.", ".#######.", ".#.....#.", ".#.....#."],
    "antigravity": ["..#####..", ".#######.", "##.###.##", ".#######.",
                    ".#######.", "..#####..", ".........", ".#.#.#.#."],
    "cursor":      ["#........", "##.......", "###......", "####.....",
                    "#####....", "######...", "##.###...", "....##..."],
    "opencode":    ["##.....##", "#.......#", "#.#####.#", "#.##.##.#",
                    "#.#####.#", "#.#####.#", "#.......#", "##.....##"],
    "grok":        ["##.....##", ".##...##.", "..##.##..", "...###...",
                    "..##.##..", ".##.#.##.", "##..#..##", "#.......#"],
}
_CREATURE_TINT = {
    "claude-code": "#f28c4d", "codex": "#739eff", "gemini": "#9e80fa",
    "antigravity": "#40ccb8", "cursor": "#b3b8c7", "opencode": "#f2b84d",
    "grok": "#d1d6e6",
}


def creature_grid(agent):
    rows = _CREATURE_ART.get(agent) or _CREATURE_ART["claude-code"]
    return [[ch == "#" for ch in row] for row in rows]


class Sprite(tk.Canvas):
    """Per-agent pixel creature. Bobs while working/waiting, still otherwise."""

    def __init__(self, parent, agent, status, cell=4, bg=CARD, seed=""):
        self.agent, self.status, self.cell = agent, status, cell
        grid = creature_grid(agent)
        self.rows, self.cols = len(grid), len(grid[0])
        # Reserve one extra row of height for the bob.
        super().__init__(parent, width=self.cols * cell, height=(self.rows + 1) * cell,
                         bg=bg, highlightthickness=0, bd=0)
        self.bob = False
        self._job = None
        self.draw()
        if status in ("working", "waiting"):
            self._tick()

    def color(self):
        if self.status == "waiting":
            return ORANGE
        return _CREATURE_TINT.get(self.agent, GREEN)

    def draw(self):
        self.delete("all")
        grid = creature_grid(self.agent)
        col, c = self.color(), self.cell
        y0 = c if self.bob else 0   # 1-cell lift on the bob frame
        for r in range(self.rows):
            for x in range(self.cols):
                if grid[r][x]:
                    self.create_rectangle(x * c, y0 + r * c, x * c + c - 1, y0 + r * c + c - 1,
                                          fill=col, outline="")

    def _tick(self):
        self.bob = not self.bob
        self.draw()
        self._job = self.after(500, self._tick)

    def destroy(self):
        if self._job:
            self.after_cancel(self._job)
        super().destroy()


class StatusDot(tk.Canvas):
    """Status dot; breathes while waiting, steady otherwise."""

    def __init__(self, parent, status, size=10, bg=CARD):
        super().__init__(parent, width=size, height=size, bg=bg,
                         highlightthickness=0, bd=0)
        self.status, self.size = status, size
        self.phase = 0
        self._job = None
        self.draw(1.0)
        if status == "waiting":
            self._tick()

    def draw(self, scale):
        self.delete("all")
        col = STATUS_COLOR.get(self.status, FG3)
        s = self.size
        pad = (s - s * scale) / 2 + 1
        self.create_oval(pad, pad, s - pad, s - pad, fill=col, outline="")

    def _tick(self):
        self.phase = (self.phase + 1) % 20
        # 0..1..0 triangle wave → gentle pulse
        t = self.phase / 10.0
        scale = 0.62 + 0.38 * (t if t <= 1 else 2 - t)
        self.draw(scale)
        self._job = self.after(70, self._tick)

    def destroy(self):
        if self._job:
            self.after_cancel(self._job)
        super().destroy()


class Badge(tk.Canvas):
    """Rounded agent pill (tk has no rounded labels)."""

    def __init__(self, parent, text, color, bg=CARD):
        f = font(8, "bold")
        tmp = tk.Label(parent, text=text, font=f)
        w = tmp.winfo_reqwidth() + 16
        h = 18
        tmp.destroy()
        super().__init__(parent, width=w, height=h, bg=bg,
                         highlightthickness=0, bd=0)
        round_rect(self, 0, 0, w - 1, h - 1, r=h / 2, fill=color, outline="")
        self.create_text(w / 2, h / 2, text=text, fill=FG, font=f)


class UsageBar(tk.Canvas):
    """Percentage bar matching the macOS usage strip."""

    def __init__(self, parent, pct, width=44, height=6, bg=BG):
        super().__init__(parent, width=width, height=height, bg=bg,
                         highlightthickness=0, bd=0)
        col = RED if pct >= 85 else (ORANGE if pct >= 60 else GREEN)
        round_rect(self, 0, 0, width - 1, height - 1, r=height / 2,
                   fill="#2c2f36", outline="")
        fill_w = max(height, (width - 1) * min(pct, 100) / 100)
        round_rect(self, 0, 0, fill_w, height - 1, r=height / 2,
                   fill=col, outline="")


class Card(tk.Frame):
    """A session card with a rounded, optionally highlighted background.

    tkinter frames are always rectangular, so the rounded shape is painted on
    a Canvas underneath and the real widgets are placed on top of it.
    """

    def __init__(self, parent, waiting=False, width=452, pad=11):
        super().__init__(parent, bg=BG)
        self.canvas = tk.Canvas(self, bg=BG, highlightthickness=0, bd=0,
                                width=width, height=40)
        self.canvas.pack()
        self.body = tk.Frame(self.canvas, bg=WAIT_BG if waiting else CARD)
        self._win = self.canvas.create_window(pad, pad, anchor="nw",
                                              window=self.body,
                                              width=width - pad * 2)
        self.waiting, self.width, self.pad = waiting, width, pad

    def finish(self):
        """Call once the card's children are packed — tkinter can't tell us
        the natural height until then, and a canvas-embedded frame never
        fires <Configure> on its own."""
        self.body.update_idletasks()
        h = self.body.winfo_reqheight() + self.pad * 2
        self.canvas.configure(height=h)
        self.canvas.delete("bg")
        round_rect(self.canvas, 2, 2, self.width - 2, h - 2, r=13,
                   fill=WAIT_BG if self.waiting else CARD,
                   outline=WAIT_EDGE if self.waiting else CARD,
                   width=1, tags="bg")
        self.canvas.tag_lower("bg")


class FlatButton(tk.Label):
    """Label-based button with a hover state (tk.Button ignores bg on Windows)."""

    def __init__(self, parent, text, command, bg=CARD_HI, fg=FG, hover=None,
                 padx=12, pady=5, size=9, weight="bold"):
        super().__init__(parent, text=text, bg=bg, fg=fg, padx=padx, pady=pady,
                         font=font(size, weight), cursor="hand2")
        self.base, self.hover = bg, hover or _lighten(bg)
        self.command = command
        self.bind("<Button-1>", lambda e: self.command())
        self.bind("<Enter>", lambda e: self.configure(bg=self.hover))
        self.bind("<Leave>", lambda e: self.configure(bg=self.base))


def _lighten(hexcolor, amount=22):
    c = hexcolor.lstrip("#")
    rgb = [min(255, int(c[i:i + 2], 16) + amount) for i in (0, 2, 4)]
    return "#%02x%02x%02x" % tuple(rgb)
