# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

const Display := preload("res://display.gd")
const BORDERLESS := 0
const EXCLUSIVE := 1
const WINDOWED := 2

# Main thread only. One adapter per host, targeting Godot's main window.
# A mode change may dispatch resize or focus events before apply returns.
var _applying := false

# Indices are valid for this snapshot only. Never filter a bad entry and
# accidentally redirect a saved index to a different display.
func screens() -> Array:
    if DisplayServer.get_name() == "headless":
        return []
    var count := DisplayServer.get_screen_count()
    if count <= 0 or count > 64:
        return []
    var primary := DisplayServer.get_primary_screen()
    if primary < 0 or primary >= count:
        return []
    var result := []
    for i in count:
        if DisplayServer.get_screen_count() != count:
            return []
        var size := DisplayServer.screen_get_size(i)
        var usable := DisplayServer.screen_get_usable_rect(i).size
        if size.x <= 0 or size.y <= 0 or usable.x <= 0 or usable.y <= 0:
            return []
        if usable.x > size.x or usable.y > size.y:
            return []
        var rate := DisplayServer.screen_get_refresh_rate(i)
        var hz := roundi(rate) if is_finite(rate) and rate > 0 else 0
        result.append({"size": size, "usable": usable, "hz": hz, "primary": i == primary})
    if DisplayServer.get_screen_count() != count or DisplayServer.get_primary_screen() != primary:
        return []
    return result

func _monitor(values: Dictionary) -> int:
    var available := screens()
    return Display.index(values, available) if Display.supports(values, available) else -1

func _vsync(values: Dictionary) -> DisplayServer.VSyncMode:
    return DisplayServer.VSYNC_ENABLED if values.sync == 1 else DisplayServer.VSYNC_DISABLED

# True means the request was issued. Only the host decides when to verify
# the settled state or issue another apply for rollback.
func apply(values: Dictionary) -> bool:
    if _applying:
        return false
    var monitor := _monitor(values)
    if monitor < 0:
        return false
    _applying = true
    var requested := values.duplicate()
    var ok := _place(requested, monitor)
    if ok:
        DisplayServer.window_set_vsync_mode(_vsync(requested))
        Engine.max_fps = requested.fps
    _applying = false
    return ok

# On Windows a manually sized frameless window covering a monitor can
# be promoted to exclusive fullscreen. Select Godot's modes explicitly.
static func window_mode(choice: int) -> DisplayServer.WindowMode:
    if choice == BORDERLESS: return DisplayServer.WINDOW_MODE_FULLSCREEN
    if choice == EXCLUSIVE: return DisplayServer.WINDOW_MODE_EXCLUSIVE_FULLSCREEN
    return DisplayServer.WINDOW_MODE_WINDOWED

func _place(values: Dictionary, monitor: int) -> bool:
    var mode := DisplayServer.window_get_mode()
    var target := window_mode(values.mode)
    if mode != target and mode != DisplayServer.WINDOW_MODE_WINDOWED:
        # Leave the old fullscreen surface before changing its type.
        DisplayServer.window_set_mode(DisplayServer.WINDOW_MODE_WINDOWED)
        if _monitor(values) != monitor:
            return false
    if values.mode != WINDOWED:
        if mode != target:
            DisplayServer.window_set_mode(target)
            if _monitor(values) != monitor:
                return false
        if DisplayServer.window_get_current_screen() != monitor:
            DisplayServer.window_set_current_screen(monitor)
        return DisplayServer.window_get_current_screen() == monitor

    if DisplayServer.window_get_flag(DisplayServer.WINDOW_FLAG_BORDERLESS):
        DisplayServer.window_set_flag(DisplayServer.WINDOW_FLAG_BORDERLESS, false)
    if _monitor(values) != monitor:
        return false
    var area := DisplayServer.screen_get_usable_rect(monitor)
    var size := Vector2i(values.width, values.height)

    # A cross-screen move can change DPI and frame insets.
    var moving := DisplayServer.window_get_current_screen() != monitor
    _fit(area, size)
    if moving and DisplayServer.window_get_current_screen() == monitor:
        _fit(area, size)
    return true

func _fit(area: Rect2i, size: Vector2i) -> void:
    if DisplayServer.window_get_size() != size:
        DisplayServer.window_set_size(size)
    var client := DisplayServer.window_get_position()
    var frame := DisplayServer.window_get_size_with_decorations()
    var inset := client - DisplayServer.window_get_position_with_decorations()
    var position := area.position + (area.size - frame) / 2 + inset
    if client != position:
        DisplayServer.window_set_position(position)

# Readback covers Godot's settings. Driver overrides and physical frame
# delivery cannot be inferred from the configured VSync mode or cap.
func matches(values: Dictionary) -> bool:
    if _applying:
        return false
    var monitor := _monitor(values)
    if monitor < 0 or DisplayServer.window_get_current_screen() != monitor:
        return false
    if Engine.max_fps != values.fps or DisplayServer.window_get_vsync_mode() != _vsync(values):
        return false
    if DisplayServer.window_get_mode() != window_mode(values.mode):
        return false
    var size := DisplayServer.window_get_size()
    if values.mode != WINDOWED:
        return size == DisplayServer.screen_get_size(monitor)
    return not DisplayServer.window_get_flag(DisplayServer.WINDOW_FLAG_BORDERLESS) \
            and size == Vector2i(values.width, values.height)
