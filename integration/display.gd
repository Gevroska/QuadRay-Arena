# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# Display v1. The desktop owns this setting across players and modes.
# Screen dimensions and refresh describe the live desktop. Persist only
# an ordinal or -1 for the primary monitor, never a device identifier.
const DEFAULTS := {"monitor": -1, "mode": 0, "width": 960, "height": 540, "fps": 0, "sync": 1}
const SIZES := [Vector2i(640, 360), Vector2i(800, 450), Vector2i(960, 540),
        Vector2i(1024, 768), Vector2i(1280, 720), Vector2i(1280, 800), Vector2i(1366, 768),
        Vector2i(1600, 900), Vector2i(1680, 1050), Vector2i(1920, 1080), Vector2i(1920, 1200),
        Vector2i(2560, 1440), Vector2i(2560, 1600), Vector2i(3440, 1440), Vector2i(3840, 2160)]
# Presets are shortcuts. Only the presentation window is capped. Zero is unlimited.
const MAX_FPS := 1000
const CAPS := [0, 30, 60, 75, 90, 100, 120, 125, 144, 165, 180, 200, 240, 300, 360, 480]

static func valid(values: Dictionary) -> bool:
    if values.size() != DEFAULTS.size(): return false
    for field in DEFAULTS:
        if not values.get(field) is int: return false
    # Compare before constructing Vector2i, whose components are 32-bit.
    if values.monitor < -1 or values.monitor >= 64 or values.mode not in [0, 1, 2] \
            or values.fps < 0 or values.fps > MAX_FPS or values.sync not in [0, 1]:
        return false
    for size in SIZES:
        if size.x == values.width and size.y == values.height: return true
    return false

static func valid_screens(screens: Array) -> bool:
    if screens.is_empty() or screens.size() > 64: return false
    var primaries := 0
    for screen in screens:
        if (not screen is Dictionary or not screen.get("primary") is bool
                or not screen.get("size") is Vector2i or not screen.get("usable") is Vector2i
                or not screen.get("hz") is int or screen.size.x <= 0 or screen.size.y <= 0
                or screen.usable.x <= 0 or screen.usable.y <= 0):
            return false
        if screen.primary: primaries += 1
    return primaries == 1

static func index(values: Dictionary, screens: Array) -> int:
    if not valid(values) or not valid_screens(screens): return -1
    if values.monitor >= 0:
        return values.monitor if values.monitor < screens.size() else -1
    for i in screens.size():
        if screens[i].primary: return i
    return -1

static func supports(values: Dictionary, screens: Array) -> bool:
    var i := index(values, screens)
    if i < 0: return false
    if values.mode != 2: return true
    var usable: Vector2i = screens[i].usable
    return values.width + 32 <= usable.x and values.height + 64 <= usable.y

static func safe(screens: Array) -> Dictionary:
    var window := DEFAULTS.duplicate()
    window.mode = 2
    if supports(window, screens): return window
    window.width = 640
    window.height = 360
    return window if supports(window, screens) else DEFAULTS.duplicate()
