"""Real keyboard/mouse input for the game window.

Some screens (dialogue choices, navigation menus) only react to genuine device input, so the
bridge cannot drive them from inside the game process. This module focuses the play window and
sends ordinary key presses through Win32, which is exactly what a player does.

The local MCP uses these helpers for its explicitly listed keyboard actions.
"""

import ctypes
import time
from ctypes import wintypes
from pathlib import Path

PROCESS_NAME = "PUKEY_GODDESS_SHOT_TRICK"
WINDOW_CLASS = "UnrealWindow"  # Excludes the UE4SS console, which shares the process.

user32 = ctypes.WinDLL("user32", use_last_error=True)
kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
gdi32 = ctypes.WinDLL("gdi32")

# Win32 constants and virtual-key codes.
KEYEVENTF_KEYUP = 0x0002
SW_RESTORE = 9

VK = {
    "up": 0x26,
    "down": 0x28,
    "left": 0x25,
    "right": 0x27,
    "enter": 0x0D,
    "space": 0x20,
    "esc": 0x1B,
    "tab": 0x09,
    "f": 0x46,
}

# Declare signatures explicitly: ctypes assumes int, which can truncate 64-bit handles.
user32.FindWindowW.restype = wintypes.HWND
user32.FindWindowW.argtypes = [wintypes.LPCWSTR, wintypes.LPCWSTR]
user32.GetWindowThreadProcessId.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.DWORD)]
user32.SetForegroundWindow.argtypes = [wintypes.HWND]
user32.GetForegroundWindow.restype = wintypes.HWND
user32.GetWindowThreadProcessId.restype = wintypes.DWORD
user32.AttachThreadInput.argtypes = [wintypes.DWORD, wintypes.DWORD, wintypes.BOOL]
kernel32.GetCurrentThreadId.restype = wintypes.DWORD
user32.ShowWindow.argtypes = [wintypes.HWND, ctypes.c_int]
user32.BringWindowToTop.argtypes = [wintypes.HWND]
kernel32.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
kernel32.QueryFullProcessImageNameW.argtypes = [wintypes.HANDLE, wintypes.DWORD,
                                                wintypes.LPWSTR, ctypes.POINTER(wintypes.DWORD)]
kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
kernel32.K32EnumProcesses.argtypes = [ctypes.POINTER(wintypes.DWORD), wintypes.DWORD,
                                      ctypes.POINTER(wintypes.DWORD)]


class RECT(ctypes.Structure):
    """Win32 RECT in screen coordinates."""

    _fields_ = [("left", wintypes.LONG), ("top", wintypes.LONG),
                ("right", wintypes.LONG), ("bottom", wintypes.LONG)]


user32.GetClassNameW.argtypes = [wintypes.HWND, wintypes.LPWSTR, ctypes.c_int]
user32.GetWindowRect.argtypes = [wintypes.HWND, ctypes.POINTER(RECT)]
user32.GetDC.restype = wintypes.HDC
user32.GetDC.argtypes = [wintypes.HWND]
user32.ReleaseDC.argtypes = [wintypes.HWND, wintypes.HDC]
gdi32.GetPixel.restype = wintypes.DWORD
gdi32.GetPixel.argtypes = [wintypes.HDC, ctypes.c_int, ctypes.c_int]


def process_name(pid):
    """Lower-case executable name of a process, or an empty string if it cannot be read."""
    # 0x1000 is PROCESS_QUERY_LIMITED_INFORMATION, enough to read the image path.
    handle = kernel32.OpenProcess(0x1000, False, pid)
    if not handle:
        return ""
    try:
        buffer = ctypes.create_unicode_buffer(1024)
        size = wintypes.DWORD(len(buffer))
        if kernel32.QueryFullProcessImageNameW(handle, 0, buffer, ctypes.byref(size)):
            return Path(buffer.value).name.lower()
    finally:
        kernel32.CloseHandle(handle)
    return ""


def is_game_process(pid):
    """Match both the launcher and the Win64-Shipping executable by their common prefix."""
    return process_name(pid).startswith(PROCESS_NAME.lower())


def game_running():
    """Whether any game process exists, even when its window is hidden."""
    pids = (wintypes.DWORD * 16384)()
    # K32EnumProcesses reports the filled size in bytes, not the number of ids.
    used = wintypes.DWORD()
    if not kernel32.K32EnumProcesses(pids, ctypes.sizeof(pids), ctypes.byref(used)):
        return True  # Unknown is not proof that the game has closed.
    return any(is_game_process(pid) for pid in pids[:used.value // ctypes.sizeof(wintypes.DWORD)] if pid)


def find_game_window():
    """The largest visible Unreal window that belongs to the game process.

    The title is no guide: it changes with the game language, and a browser tab can carry it too.
    """
    # EnumWindows stops when the callback returns False, so skipped windows still return True.
    best = (None, None)
    area = 0

    @ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)
    def walk(hwnd, _):
        nonlocal best, area
        if not user32.IsWindowVisible(hwnd):
            return True
        buffer = ctypes.create_unicode_buffer(256)
        user32.GetClassNameW(hwnd, buffer, len(buffer))
        if buffer.value != WINDOW_CLASS:
            return True
        pid = wintypes.DWORD()
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
        if not is_game_process(pid.value):
            return True
        rect = RECT()
        if not user32.GetWindowRect(hwnd, ctypes.byref(rect)):
            return True
        size = (rect.right - rect.left) * (rect.bottom - rect.top)
        if size > area:
            best, area = (hwnd, rect), size
        return True

    user32.EnumWindows(walk, 0)
    return best


def focus(hwnd):
    """Restore the window and bring it to the front; Windows may still refuse the focus change."""
    user32.ShowWindow(hwnd, SW_RESTORE)
    # Windows lets only the active window's thread hand the focus over, so join that thread for a moment.
    current = user32.GetForegroundWindow()
    owner = user32.GetWindowThreadProcessId(current, None) if current else 0
    here = kernel32.GetCurrentThreadId()
    joined = bool(owner and owner != here and user32.AttachThreadInput(owner, here, True))
    try:
        user32.BringWindowToTop(hwnd)
        return bool(user32.SetForegroundWindow(hwnd))
    finally:
        if joined:
            user32.AttachThreadInput(owner, here, False)


# Menu buttons as fractions of the window, at a point beside the caption.
SHOWDOWNS_BUTTON = (0.432, 0.689)
TITLE_SCREEN_BUTTON = (0.560, 0.599)
YES_BUTTON = (0.400, 0.569)


def button_lit(hwnd, x, y):
    """Whether the menu button at this point of the window has the focus: the game paints it pink."""
    rect = RECT()
    if not user32.GetWindowRect(hwnd, ctypes.byref(rect)):
        return False
    screen = user32.GetDC(None)
    try:
        color = gdi32.GetPixel(screen, int(rect.left + (rect.right - rect.left) * x),
                               int(rect.top + (rect.bottom - rect.top) * y))
    finally:
        user32.ReleaseDC(None, screen)
    # COLORREF keeps red in the lowest byte.
    return color & 0xFF > 190 and color >> 8 & 0xFF < 70


def tap(name, pause=0.12):
    """Press and release one key from VK in whichever window has the focus."""
    vk = VK.get(name.lower())
    if vk is None:
        raise ValueError(f"Unknown key: {name}")
    user32.keybd_event(vk, 0, 0, 0)
    time.sleep(0.03)
    user32.keybd_event(vk, 0, KEYEVENTF_KEYUP, 0)
    time.sleep(pause)


MOUSEEVENTF_LEFTDOWN = 0x0002
MOUSEEVENTF_LEFTUP = 0x0004


def click(x, y):
    """Click a screen position with the real cursor, which Slate honours where delegates do not."""
    user32.SetCursorPos(int(x), int(y))
    time.sleep(0.15)
    user32.mouse_event(MOUSEEVENTF_LEFTDOWN, 0, 0, 0, 0)
    time.sleep(0.06)
    user32.mouse_event(MOUSEEVENTF_LEFTUP, 0, 0, 0, 0)
    time.sleep(0.2)
