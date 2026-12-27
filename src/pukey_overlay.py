"""Always-on-top thought overlay for the game window's top-right corner.

Two independent feeds:
  * work/pukey-mailbox/hud.json - written by the Lua bridge: latest action.
  * work/thinking.txt          - written by the MCP client: what the agent is doing.

The overlay hides when there is no thought text and exits once the game has closed.
"""

import argparse
import ctypes
import json
import os
import re
from ctypes import wintypes
from pathlib import Path
import sys
import time
import tkinter as tk
import tkinter.font as tkfont

from pukey_input import game_running, is_game_process


DEBUG = bool(os.environ.get("PUKEY_OVERLAY_DEBUG"))
ROOT = Path(__file__).resolve().parent.parent
DEFAULT_TEXT = ROOT / "work" / "thinking.txt"
DEFAULT_HUD = ROOT / "work" / "pukey-mailbox" / "hud.json"

BACKGROUND = "#141018"
EXIT_GRACE = 15  # seconds without a game process before the overlay exits
START_GRACE = 300  # the same, while the game has not been seen yet
HUD_STALE = 25  # seconds without a bridge update before the counters read as unknown

user32 = ctypes.WinDLL("user32", use_last_error=True)

# Declare signatures explicitly: ctypes assumes int, which can truncate 64-bit handles.
user32.EnumWindows.argtypes = [ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM),
                               wintypes.LPARAM]
user32.IsWindowVisible.argtypes = [wintypes.HWND]
user32.GetWindowRect.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.RECT)]
user32.GetWindowThreadProcessId.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.DWORD)]
user32.GetAncestor.argtypes = [wintypes.HWND, wintypes.UINT]
user32.GetWindowLongW.argtypes = [wintypes.HWND, ctypes.c_int]
user32.SetWindowLongW.argtypes = [wintypes.HWND, ctypes.c_int, ctypes.c_long]

# Extended window styles used to let mouse clicks pass through the overlay.
GWL_EXSTYLE = -20
WS_EX_LAYERED = 0x00080000
WS_EX_TRANSPARENT = 0x00000020
GA_ROOT = 2


def wrap_text(text, font, limit):
    """Wrap with real font metrics: between words, or between any two Chinese characters."""
    lines = []
    for raw in text.splitlines():
        line = ""
        # A token is a run of spaces, a whole word, or a single CJK character.
        for token in re.findall(r"\s+|[^\s\u2E80-\uFFFF]+|.", raw):
            if font.measure(line + token) <= limit:
                line += token
                continue
            if line:
                lines.append(line.rstrip())
                line = ""
            if token.isspace():
                continue
            # A word wider than the whole overlay still has to be split.
            for char in token:
                if line and font.measure(line + char) > limit:
                    lines.append(line)
                    line = ""
                line += char
        lines.append(line)
    # Chinese typesetting never starts a line with closing punctuation, so pull the previous
    # glyph down instead of leaving it dangling.
    for index in range(1, len(lines)):
        if lines[index] and lines[index][0] in "，。、；：？！）》”’…" and len(lines[index - 1]) > 1:
            lines[index] = lines[index - 1][-1] + lines[index]
            lines[index - 1] = lines[index - 1][:-1]
    return "\n".join(lines)


def find_game_window():
    """Return the handle and rectangle of the main game window, or (None, None)."""
    found = []

    def callback(hwnd, _):
        if not user32.IsWindowVisible(hwnd):
            return True
        pid = wintypes.DWORD()
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
        if not pid.value:
            return True
        if not is_game_process(pid.value):
            return True
        rect = wintypes.RECT()
        if not user32.GetWindowRect(hwnd, ctypes.byref(rect)):
            return True
        # Skip splash screens and helper windows that are too small to be the game.
        if rect.right - rect.left < 320 or rect.bottom - rect.top < 240:
            return True
        found.append((hwnd, rect))
        return True

    user32.EnumWindows(ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)(callback), 0)
    if not found:
        return (None, None)
    # Several processes share the game name; the playable window is the big one.
    hwnd, rect = max(found, key=lambda item: (item[1].right - item[1].left) * (item[1].bottom - item[1].top))
    return hwnd, rect


class Overlay:
    """Borderless Tk window that follows the game and shows the latest thought."""

    def __init__(self, text_path, hud_path, width, top_offset, margin, max_chars, alpha,
                 window_finder=find_game_window):
        self.text_path = text_path
        self.hud_path = hud_path
        self.window_finder = window_finder
        self.width = width
        self.top_offset = top_offset
        self.margin = margin
        self.max_chars = max_chars
        self.alpha = alpha
        self.current_text = None
        self.last_hud = None
        self.geometry = None
        self.shown = False
        self.hwnd = None
        # Used by game_gone() to decide when to exit.
        self.game_seen = False
        self.last_alive = self.last_check = time.monotonic()

        self.root = tk.Tk()
        self.root.title("pukey-think")
        # A borderless, topmost, slightly transparent window.
        self.root.overrideredirect(True)
        self.root.attributes("-topmost", True)
        self.root.attributes("-alpha", alpha)
        self.root.configure(bg=BACKGROUND)

        self.body_font = tkfont.Font(family="Microsoft YaHei UI", size=13)
        self.label = tk.Label(
            self.root, text="", font=self.body_font, fg="#F6EEF7", bg=BACKGROUND,
            justify="left", anchor="nw", wraplength=0, padx=12, pady=8,
        )

        self.root.update_idletasks()
        self.make_click_through()
        self.root.withdraw()

    def make_click_through(self):
        """Let mouse input reach the game underneath."""
        hwnd = user32.GetAncestor(self.root.winfo_id(), GA_ROOT)
        style = user32.GetWindowLongW(hwnd, GWL_EXSTYLE)
        user32.SetWindowLongW(hwnd, GWL_EXSTYLE, style | WS_EX_LAYERED | WS_EX_TRANSPARENT)

    def read_text(self, hud=None):
        """Show one natural sentence for the latest action or plan."""
        last = (hud or {}).get("last") or {}
        ran_at = last.get("at")
        try:
            plan = self.text_path.read_text(encoding="utf-8").strip()
            planned_at = self.text_path.stat().st_mtime
        except OSError:
            plan, planned_at = "", 0.0
        # Whichever is newer wins: the client's text or the action the bridge really ran.
        if plan and (not isinstance(ran_at, (int, float)) or planned_at >= ran_at):
            text = plan
        elif last.get("label"):
            label = str(last["label"])
            reason = re.sub(r"^(?:(?:因为|理由|依据)[：:，,\s]*|Reason:\s*)", "", str(last.get("reason") or "").strip())
            if reason and not reason.endswith(("。", "！", "？", "…", ".", "!", "?")):
                reason += "."
            text = f"I choose “{label}”. {reason}".rstrip()
        else:
            return ""
        if len(text) > self.max_chars:
            text = text[:self.max_chars].rstrip() + "…"
        return wrap_text(text, self.body_font, self.width - 36)

    def read_hud(self):
        """The bridge rewrites the file about twice a second; a stale one means no live game."""
        try:
            data = json.loads(self.hud_path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            # The bridge may be replacing the file right now, so reuse the last good copy for a while.
            return self.last_hud if self._fresh(self.last_hud) else None
        if not isinstance(data, dict):
            return None
        updated = data.get("updated")
        if not isinstance(updated, (int, float)) or time.time() - updated > HUD_STALE:
            return None
        self.last_hud = data
        return data

    @staticmethod
    def _fresh(data):
        """Whether a HUD snapshot is recent enough to trust."""
        return isinstance(data, dict) and isinstance(data.get("updated"), (int, float)) \
            and time.time() - data["updated"] <= HUD_STALE

    def refresh_text(self, text):
        """Update the label only when the text has changed."""
        if text == self.current_text:
            return
        self.current_text = text
        if text:
            self.label.pack(fill="both", expand=True)
            self.label.configure(text=text)
        else:
            self.label.pack_forget()

    def place(self):
        """Pin the overlay to the game window; return whether it is visible."""
        hwnd, rect = self.window_finder()
        self.hwnd = hwnd
        if not hwnd or not self.current_text:
            if self.shown:
                self.root.withdraw()
                self.shown = False
            return False
        self.root.update_idletasks()
        height = max(44, self.root.winfo_reqheight())
        x = rect.right - self.width - self.margin
        y = rect.top + self.top_offset
        geometry = f"{self.width}x{height}+{x}+{y}"
        # Avoid needless window moves, which can flicker.
        if geometry != self.geometry:
            self.geometry = geometry
            self.root.geometry(geometry)
        if not self.shown:
            self.root.deiconify()
            self.shown = True
        if DEBUG:
            print(f"hwnd={hwnd} rect={rect.left},{rect.top},{rect.right},{rect.bottom} "
                  f"at {x},{y} {self.width}x{height}", flush=True)
        return True

    def game_gone(self):
        """Check about every two seconds; the grace period covers launcher hand-offs."""
        now = time.monotonic()
        if now - self.last_check < 2:
            return False
        self.last_check = now
        if game_running():
            self.game_seen = True
            self.last_alive = now
            return False
        return now - self.last_alive >= (EXIT_GRACE if self.game_seen else START_GRACE)

    def update(self):
        """Run one polling step and schedule the next one."""
        if self.game_gone():
            self.root.destroy()
            return
        hud = self.read_hud()
        self.refresh_text(self.read_text(hud))
        visible = self.place()
        # Poll faster while visible so the overlay follows the game window smoothly.
        self.root.after(260 if visible else 600, self.update)

    def run(self):
        """Start polling and enter the Tk main loop."""
        self.update()
        self.root.mainloop()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--text", type=Path, default=DEFAULT_TEXT)
    parser.add_argument("--hud", type=Path, default=DEFAULT_HUD)
    parser.add_argument("--width", type=int, default=380)
    parser.add_argument("--top", type=int, default=58, help="distance from the game window top")
    parser.add_argument("--margin", type=int, default=14, help="distance from the right edge")
    parser.add_argument("--max-chars", type=int, default=300)
    parser.add_argument("--alpha", type=float, default=0.9)
    args = parser.parse_args()
    Overlay(args.text, args.hud, args.width, args.top, args.margin, args.max_chars, args.alpha).run()


if __name__ == "__main__":
    sys.exit(main())
