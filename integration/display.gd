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
    if values.size() != DEFAULTS.size() + int(values.has("hz")): return false
    for field in DEFAULTS:
        if not values.get(field) is int: return false
    var rate: Variant = values.get("hz", 0)
    if not rate is int: return false
    if rate != 0 and (values.mode != 1 or rate < 2 or rate > 1000
            or values.width < 640 or values.width > 16384
            or values.height < 360 or values.height > 16384):
        return false
    # Compare before constructing Vector2i, whose components are 32-bit.
    if values.monitor < -1 or values.monitor >= 64 or values.mode not in [0, 1, 2] \
            or values.fps < 0 or values.fps > MAX_FPS or values.sync not in [0, 1]:
        return false
    # A saved native size may belong to a disconnected or rotated monitor.
    # Check live eligibility separately so the bank can be restored later.
    return values.width > 0 and values.width <= 2147483647 \
            and values.height > 0 and values.height <= 2147483647

static func _valid_extent(screen: Dictionary) -> bool:
    return (screen.get("size") is Vector2i and screen.get("usable") is Vector2i
            and screen.size.x > 0 and screen.size.y > 0
            and screen.usable.x > 0 and screen.usable.y > 0
            and screen.usable.x <= screen.size.x and screen.usable.y <= screen.size.y)

static func _fits_frame(size: Vector2i, usable: Vector2i) -> bool:
    return size.x + 32 <= usable.x and size.y + 64 <= usable.y

static func window_sizes(screen: Dictionary) -> Array[Vector2i]:
    var choices: Array[Vector2i] = []
    if not _valid_extent(screen): return choices
    for size: Vector2i in SIZES:
        if _fits_frame(size, screen.usable): choices.append(size)
    # The monitor itself is the only frameless choice. It cannot also
    # satisfy the decorated-work-area test, even with a hidden taskbar.
    choices.append(screen.size)
    return choices

static func valid_screens(screens: Array) -> bool:
    if screens.is_empty() or screens.size() > 64: return false
    var primaries := 0
    for screen in screens:
        if (not screen is Dictionary or not screen.get("primary") is bool
                or not screen.get("hz") is int or not _valid_extent(screen)):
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
    if values.get("hz", 0) > 0:
        var modes: Variant = screens[i].get("modes", [])
        return modes is Array and Vector3i(values.width, values.height, values.hz) in modes
    if values.mode != 2: return true
    return Vector2i(values.width, values.height) in window_sizes(screens[i])

static func safe(screens: Array) -> Dictionary:
    var window := DEFAULTS.duplicate()
    window.mode = 2
    var i := index(window, screens)
    if i < 0: return DEFAULTS.duplicate()
    # Recovery should retain a title bar whenever a decorated preset fits.
    var usable: Vector2i = screens[i].usable
    if _fits_frame(Vector2i(window.width, window.height), usable): return window
    window.width = 640
    window.height = 360
    return window if _fits_frame(Vector2i(640, 360), usable) else DEFAULTS.duplicate()
