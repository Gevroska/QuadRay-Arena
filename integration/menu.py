# SPDX-License-Identifier: GPL-2.0-or-later
"""Offline launcher. Only play.py handles installations and match setup."""

import argparse
from itertools import product
import os
from pathlib import Path
import subprocess
import sys

PLAY = Path(__file__).resolve().with_name("play.py")
COMMON = ("QUADRAY_LAB", "QUADRAY_GODOT", "QUADRAY_RUNS")
DATA = {"classic": "QUADRAY_DATA", "live": "QR_LIVE_ROOT"}
OPTIONS = {
    "Content": {"free": "Free", "classic": "Classic", "live": "Live"},
    "Renderer": {"native": "Godot native", "comparison": "Comparison"},
    "Graphics": {"faithful": "Faithful", "enhanced": "Enhanced", "rt": "Hardware RT"},
}
BG, TILE, TEAL = "#09191e", "#17343c", "#56efce"
TEXT, MUTED, WARNING = "#effcf9", "#a3c4c6", "#ffcb85"


def route(mode: str, renderer: str, preset: str, env: dict[str, str]) -> tuple[list[str], dict[str, str]]:
    """Return a new child environment without touching the parent session."""
    for choice, allowed in zip((mode, renderer, preset), OPTIONS.values(), strict=True):
        if choice not in allowed:
            raise ValueError("Choose a listed match option.")
    child = env.copy()
    for source, name in DATA.items():
        if mode != source:
            child.pop(name, None)
    required = COMMON + ((DATA[mode],) if mode in DATA else ())
    missing = [key for key in required if not child.get(key, "").strip()]
    if missing:
        raise ValueError("Set " + ", ".join(missing) + " and reopen the menu.")
    return [sys.executable, "-B", str(PLAY), mode, "--renderer", renderer, "--preset", preset], child


def check() -> None:
    env = dict.fromkeys((*COMMON, *DATA.values()), "fixture")
    count = 0
    for mode, renderer, preset in product(*OPTIONS.values()):
        args, child = route(mode, renderer, preset, env)
        expected = set(COMMON)
        if mode != "free":
            expected.add("QUADRAY_DATA" if mode == "classic" else "QR_LIVE_ROOT")
        command = [sys.executable, "-B", str(PLAY), mode, "--renderer", renderer, "--preset", preset]
        if args != command or child != dict.fromkeys(expected, "fixture"):
            raise RuntimeError("Unexpected launch arguments or mode isolation failure.")
        for key in expected:
            try:
                route(mode, renderer, preset, env | {key: " "})
            except ValueError:
                continue
            raise RuntimeError("Missing session variable accepted.")
        count += 1
    if count != 18:
        raise RuntimeError("Incomplete launch matrix.")
    print("Checked 18 offline launch combinations.")


def menu(test: bool) -> int:
    try:
        import tkinter as tk
    except ImportError:
        print("Install Python with Tcl/Tk support.", file=sys.stderr)
        return 1
    try:
        root = tk.Tk()
    except tk.TclError:
        print("Open the launcher in a desktop session with working Tcl/Tk.", file=sys.stderr)
        return 1

    root.title("QuadRay Arena  /  Offline match")
    root.configure(bg=BG, padx=28, pady=22)
    root.resizable(False, False)
    selection = {group: next(iter(items)) for group, items in OPTIONS.items()}
    buttons: dict[tuple[str, str], tk.Button] = {}
    process: subprocess.Popen | None = None

    def label(parent: tk.Misc, text: str, size: int = 10, color: str = MUTED) -> tk.Label:
        return tk.Label(parent, text=text, fg=color, bg=BG, font=("Segoe UI", size, "bold"), anchor="w")

    def refresh() -> None:
        for (group, value), button in buttons.items():
            active = selection[group] == value
            button.configure(bg=TEAL if active else TILE, fg=BG if active else TEXT,
                             state="disabled" if process else "normal")
        baseline = tuple(selection.values()) == ("classic", "comparison", "faithful")
        note.configure(text="Click to capture the mouse." + ("   Classic baseline disables F6–F8." if baseline else ""))
        start.configure(state="disabled" if process or test else "normal")
        status.configure(text="Match running" if process else "Offline match", fg=MUTED)
        if not process and not test:
            try:
                route(*selection.values(), dict(os.environ))
            except ValueError as error:
                status.configure(text=str(error), fg=WARNING)
                start.configure(state="disabled")

    def choose(group: str, value: str) -> None:
        selection[group] = value
        refresh()

    def poll() -> None:
        nonlocal process
        if process is None:
            return
        code = process.poll()
        if code is None:
            root.after(350, poll)
            return
        process = None
        refresh()
        if code:
            status.configure(text=f"Match exited with code {code}. Check local setup and content.", fg=WARNING)
        else:
            status.configure(text="Match ended. Choose another match or close the menu.")

    def launch() -> None:
        nonlocal process
        if process is not None or test:
            return
        try:
            args, child = route(*selection.values(), dict(os.environ))
        except ValueError as error:
            status.configure(text=str(error), fg=WARNING)
            return
        try:
            process = subprocess.Popen(args, cwd=PLAY.parent.parent, env=child,
                                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except (OSError, ValueError):
            status.configure(text="Cannot start Python. Check the launcher installation.", fg=WARNING)
            return
        refresh()
        root.after(350, poll)

    def close() -> None:
        if process is None:
            root.destroy()
        else:
            status.configure(text="Press F10 in the game to quit before closing the menu.", fg=WARNING)

    header = tk.Frame(root, bg=BG)
    header.pack(fill="x")
    label(header, "QuadRay Arena", 22, TEXT).pack(side="left")
    label(header, "OFFLINE", 10, TEAL).pack(side="right")
    style = dict(relief="flat", bd=0, pady=9, activebackground="#9affea", activeforeground=BG,
                 disabledforeground="#729898", font=("Segoe UI", 11, "bold"), cursor="hand2")
    for group, choices in OPTIONS.items():
        label(root, group).pack(fill="x", pady=(12, 4))
        row = tk.Frame(root, bg=BG)
        row.pack(fill="x")
        for i, (key, title) in enumerate(choices.items()):
            row.columnconfigure(i, weight=1, uniform="option")
            button = tk.Button(row, text=title, command=lambda g=group, k=key: choose(g, k), **style)
            button.grid(row=0, column=i, sticky="ew", padx=(7 if i else 0, 0))
            buttons[group, key] = button

    note = label(root, "", 10, TEAL)
    note.pack(fill="x", pady=(18, 5))
    keys = tk.Frame(root, bg=BG)
    keys.pack(fill="x")
    for i, hint in enumerate(("F5   Restart", "F10   Quit", "Esc   Release mouse",
                              "F6   Faithful", "F7     Enhanced", "F8     Hardware RT")):
        keys.columnconfigure(i % 3, weight=1, uniform="shortcut")
        label(keys, hint).grid(row=i // 3, column=i % 3, sticky="w")
    status = label(root, "", 10)
    status.configure(width=60, height=2, wraplength="360p", justify="left")
    status.pack(fill="x", pady=(10, 5))
    start = tk.Button(root, text="Start match", command=launch, bg=TEAL, fg=BG, **style)
    start.pack(fill="x")
    root.protocol("WM_DELETE_WINDOW", close)
    refresh()
    if test:
        root.after(300, close)
    root.mainloop()
    if test:
        print("Offline menu rendered with launch disabled.")
    return 0


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--check", action="store_true", help="Check all routes without opening a window")
    group.add_argument("--ui-test", action="store_true", help="Show the menu briefly with launch disabled")
    options = parser.parse_args()
    if options.check:
        check()
    else:
        sys.exit(menu(options.ui_test))
