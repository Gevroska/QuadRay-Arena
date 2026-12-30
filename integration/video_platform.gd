# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

const Display := preload("res://display.gd")
const BORDERLESS := 0
const EXCLUSIVE := 1
const WINDOWED := 2

# Main thread only. One adapter per host, targeting Godot's main window.
# A mode change may dispatch resize or focus events before apply returns.
var _applying := false
var _pending_monitor := -1
var _pending_rect := Rect2i()
var _move_frame := 0
var transport: Callable
var _leased := -1
var _desktop: Dictionary = {}
var _release_due := false

func _request(command: String) -> String:
    if not transport.is_valid(): return ""
    var reply: Variant = transport.call(command)
    return reply if reply is String else ""

static func _rect(screen: Dictionary) -> String:
    var origin: Vector2i = screen.position
    var live: Vector3i = screen.get("active_mode", Vector3i(screen.size.x, screen.size.y, screen.hz))
    return "%d %d %d %d" % [origin.x, origin.y, live.x, live.y]

# Only publish complete, canonical tables containing the current timing.
# A malformed response must leave ordinary system timing available.
static func timings(reply: String, size: Vector2i) -> Dictionary:
    if not reply.begins_with("MODES ") or reply.length() > 73744: return {}
    var fields := reply.split(" ")
    if fields.size() < 5 or fields.size() > 12290 or fields.size() % 3 != 2: return {}
    for i in range(1, fields.size()):
        var word := fields[i]
        if word.length() > 5 or not word.is_valid_int() or str(word.to_int()) != word:
            return {}
    var active := Vector3i(size.x, size.y, fields[1].to_int())
    var modes: Array[Vector3i] = []
    for i in range(2, fields.size(), 3):
        var mode := Vector3i(fields[i].to_int(), fields[i + 1].to_int(), fields[i + 2].to_int())
        if (mode.x < 640 or mode.x > 16384 or mode.y < 360 or mode.y > 16384
                or mode.z < 2 or mode.z > 1000 or (not modes.is_empty() and mode <= modes.back())):
            return {}
        modes.append(mode)
    return {"modes": modes, "active_mode": active} if active in modes else {}

func _describe(screen: Dictionary, index: int) -> Dictionary:
    if not transport.is_valid(): return screen
    var data := timings(_request("DISPLAY_MODES " + _rect(screen)), screen.size)
    if data.is_empty(): return screen
    screen.merge(data)
    screen.hz = data.active_mode.z
    if index == _leased:
        # Show the original work area for window choices. Keep actual
        # dimensions and timing for SET and independent verification.
        for field in ["size", "usable", "hz"]:
            screen[field] = _desktop[field]
    return screen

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
        var screen := {"size": size, "usable": usable, "hz": hz, "primary": i == primary,
                "position": DisplayServer.screen_get_position(i)}
        result.append(_describe(screen, i))
    if DisplayServer.get_screen_count() != count or DisplayServer.get_primary_screen() != primary:
        return []
    return result

func _monitor(values: Dictionary) -> int:
    var available := screens()
    return Display.index(values, available) if Display.supports(values, available) else -1

# Keep the requested display cap distinct from the host polling rate.
# Every successful display apply takes ownership, even at the same rate.
var _poll_limit := 0
var _display_cap := 0

func initial_sync() -> int:
    return 0 if DisplayServer.window_get_vsync_mode() == DisplayServer.VSYNC_DISABLED else 1

func logical_cap() -> int:
    if _poll_limit and Engine.max_fps == _poll_limit: return _display_cap
    _poll_limit = 0
    return Engine.max_fps

func apply_cap(fps: int) -> void:
    _poll_limit = 0
    Engine.max_fps = fps

func limit_poll(limit: int) -> void:
    var cap := logical_cap()
    if limit <= 0:
        if _poll_limit: apply_cap(cap)
        return
    _display_cap = cap
    _poll_limit = limit
    if Engine.max_fps != limit: Engine.max_fps = limit

func _vsync(values: Dictionary) -> DisplayServer.VSyncMode:
    return DisplayServer.VSYNC_ENABLED if values.sync == 1 else DisplayServer.VSYNC_DISABLED

# Failed restores retain the lease. Block every subsequent SET until the
# native adapter confirms that the original desktop has been released.
func release() -> bool:
    _pending_monitor = -1
    if _leased < 0 and not _release_due: return true
    _release_due = true
    if _request("DISPLAY_RELEASE") != "READY": return false
    _leased = -1
    _desktop = {}
    _release_due = false
    return true

func _timing_matches(values: Dictionary, monitor: int, screen: Dictionary) -> bool:
    if _release_due: return false
    if values.get("hz", 0) == 0: return _leased < 0
    return (_leased == monitor and screen.get("active_mode")
            == Vector3i(values.width, values.height, values.hz))

func _switch(values: Dictionary, monitor: int) -> bool:
    var explicit: bool = values.get("hz", 0) > 0
    if _release_due or (_leased >= 0 and (not explicit or monitor != _leased)):
        if not release(): return false
    elif not explicit:
        # apply already checked the live desktop. Only a RELEASE can
        # invalidate the window-size choices before placement.
        return true
    var live := screens()
    if not Display.supports(values, live) or Display.index(values, live) != monitor: return false
    if not explicit: return true
    var screen: Dictionary = live[monitor]
    if not screen.has("active_mode"): return false
    var request := "DISPLAY_SET %s %d %d %d" % [_rect(screen), values.width, values.height, values.hz]
    _release_due = true
    if _request(request) != "READY":
        release()
        return false
    if _leased < 0: _desktop = screen.duplicate()
    _leased = monitor
    _release_due = false
    live = screens()
    return (Display.index(values, live) == monitor and Display.supports(values, live)
            and _timing_matches(values, monitor, live[monitor]))

# True means the request was issued. Only the host decides when to verify
# the settled state or issue another apply for rollback.
func apply(values: Dictionary) -> bool:
    if _applying:
        return false
    var monitor := _monitor(values)
    if monitor < 0:
        return false
    _applying = true
    _pending_monitor = -1
    var requested := values.duplicate()
    # Re-enter exclusive after a timing change so Godot sizes its surface
    # against the new live desktop, even for successive same-screen SETs.
    if (_leased >= 0 or requested.get("hz", 0) > 0) and DisplayServer.window_get_mode() \
            == DisplayServer.WINDOW_MODE_EXCLUSIVE_FULLSCREEN:
        DisplayServer.window_set_mode(DisplayServer.WINDOW_MODE_WINDOWED)
    var ok := _switch(requested, monitor) and _place(requested, monitor)
    if ok:
        DisplayServer.window_set_vsync_mode(_vsync(requested))
        apply_cap(requested.fps)
    else:
        release()
    _applying = false
    return ok

# A monitor-sized window still requests WINDOWED. A fullscreen readback
# cannot confirm it, even when the pixel dimensions are identical.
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
    var size := Vector2i(values.width, values.height)
    if values.mode == WINDOWED and size == DisplayServer.screen_get_size(monitor):
        return _full_window(monitor, size)
    if DisplayServer.window_get_flag(DisplayServer.WINDOW_FLAG_BORDERLESS):
        # A style change at an exact screen rectangle can be interpreted
        # as fullscreen. Move away first when restoring a title bar.
        if DisplayServer.window_get_mode() == DisplayServer.WINDOW_MODE_WINDOWED:
            DisplayServer.window_set_position(DisplayServer.window_get_position() + Vector2i.ONE)
        DisplayServer.window_set_flag(DisplayServer.WINDOW_FLAG_BORDERLESS, false)
        if _monitor(values) != monitor: return false
    if values.mode != WINDOWED:
        if mode != target:
            DisplayServer.window_set_mode(target)
            if _monitor(values) != monitor:
                return false
        if DisplayServer.window_get_current_screen() != monitor:
            DisplayServer.window_set_current_screen(monitor)
        return DisplayServer.window_get_current_screen() == monitor

    if _monitor(values) != monitor:
        return false
    var area := DisplayServer.screen_get_usable_rect(monitor)

    # A cross-screen move can change DPI and frame insets.
    var moving := DisplayServer.window_get_current_screen() != monitor
    _fit(area, size)
    if moving and DisplayServer.window_get_current_screen() == monitor:
        _fit(area, size)
    return true

func _full_window(monitor: int, size: Vector2i) -> bool:
    var origin := DisplayServer.screen_get_position(monitor)
    var flag := DisplayServer.WINDOW_FLAG_BORDERLESS
    if DisplayServer.window_get_mode() != DisplayServer.WINDOW_MODE_WINDOWED:
        return false
    if (DisplayServer.window_get_flag(flag) and DisplayServer.window_get_size() == size
            and DisplayServer.window_get_position() == origin):
        return true
    # Windows classifies an exact screen rectangle on frame/size changes.
    # Size away from that rectangle, then move the unchanged client into
    # place. Never accept a promoted fullscreen or an offset final window.
    var staging := origin + Vector2i.ONE
    DisplayServer.window_set_position(staging)
    if not DisplayServer.window_get_flag(flag):
        DisplayServer.window_set_flag(flag, true)
    if DisplayServer.window_get_position() != staging:
        DisplayServer.window_set_position(staging)
    if DisplayServer.window_get_size() != size:
        DisplayServer.window_set_size(size)
    if DisplayServer.window_get_mode() != DisplayServer.WINDOW_MODE_WINDOWED:
        return false
    # A queued frame or style change at the final position promotes the
    # window to exclusive. Let the resize settle off-origin before moving.
    _stage_move(monitor, Rect2i(origin, size), Engine.get_process_frames())
    return true

func _stage_move(monitor: int, rect: Rect2i, frame: int) -> void:
    _pending_monitor = monitor
    _pending_rect = rect
    _move_frame = frame + 4

# Called by the desktop poll on the main thread. A replacement apply,
# rollback or shutdown invalidates the old move. Never move a different
# window geometry after a topology change. Readback still decides success.
func settle_window(frame: int) -> void:
    if _applying or _pending_monitor < 0 or frame < _move_frame: return
    var monitor := _pending_monitor
    _pending_monitor = -1
    _finish_move(monitor, _pending_rect)

func _finish_move(monitor: int, rect: Rect2i) -> void:
    if (monitor >= DisplayServer.get_screen_count()
            or DisplayServer.window_get_current_screen() != monitor
            or DisplayServer.window_get_mode() != DisplayServer.WINDOW_MODE_WINDOWED
            or not DisplayServer.window_get_flag(DisplayServer.WINDOW_FLAG_BORDERLESS)
            or DisplayServer.screen_get_position(monitor) != rect.position
            or DisplayServer.screen_get_size(monitor) != rect.size
            or DisplayServer.window_get_size() != rect.size
            or DisplayServer.window_get_position() != rect.position + Vector2i.ONE):
        return
    DisplayServer.window_set_position(rect.position)

func _fit(area: Rect2i, size: Vector2i) -> void:
    if DisplayServer.window_get_size() != size:
        DisplayServer.window_set_size(size)
    var client := DisplayServer.window_get_position()
    var frame := DisplayServer.window_get_size_with_decorations()
    var inset := client - DisplayServer.window_get_position_with_decorations()
    var position := area.position + (area.size - frame) / 2 + inset
    if client != position:
        DisplayServer.window_set_position(position)

# The settled decoration insets may be larger than the preset allowance,
# particularly after a DPI change. Reject a clipped title bar or border.
static func window_fits(size: Vector2i, borderless: bool, frame: Rect2i,
        screen: Rect2i, usable: Rect2i) -> bool:
    if size == screen.size: return borderless and frame == screen
    return (not borderless and frame.size.x >= size.x and frame.size.y >= size.y
            and usable.encloses(frame))

# Readback covers Godot's settings. Driver overrides and physical frame
# delivery cannot be inferred from the configured VSync mode or cap.
func matches(values: Dictionary) -> bool:
    if _applying or _pending_monitor >= 0:
        return false
    var live := screens()
    var monitor := Display.index(values, live)
    if (monitor < 0 or not Display.supports(values, live)
            or not _timing_matches(values, monitor, live[monitor])
            or DisplayServer.window_get_current_screen() != monitor):
        return false
    if logical_cap() != values.fps or DisplayServer.window_get_vsync_mode() != _vsync(values):
        return false
    if DisplayServer.window_get_mode() != window_mode(values.mode):
        return false
    var size := DisplayServer.window_get_size()
    if values.mode != WINDOWED:
        return size == DisplayServer.screen_get_size(monitor)
    if size != Vector2i(values.width, values.height): return false
    var borderless := DisplayServer.window_get_flag(DisplayServer.WINDOW_FLAG_BORDERLESS)
    var frame := Rect2i(DisplayServer.window_get_position_with_decorations(),
            DisplayServer.window_get_size_with_decorations())
    var screen := Rect2i(DisplayServer.screen_get_position(monitor), DisplayServer.screen_get_size(monitor))
    return window_fits(size, borderless, frame, screen, DisplayServer.screen_get_usable_rect(monitor))
