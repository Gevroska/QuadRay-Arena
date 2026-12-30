# SPDX-License-Identifier: GPL-2.0-or-later
extends "res://front.gd"

# Main thread only. The host owns the display, timeout, persistence and visibility.
# Every host reply replaces the draft or opens a separate one-shot decision.
signal back()
signal dlss_requested()
signal preview(values: Dictionary)
signal keep()
signal revert()

const Display := preload("res://display.gd")
const MODES := ["Borderless", "Exclusive", "Windowed"]
const WINDOWED := 2
const WELCOME_HINT := "Back to Setup discards unsaved video changes. Use Apply there to save your input settings."
const FIELDS := ["monitor", "mode", "resolution", "fps", "sync"]
var CUSTOM := Rect2(178, 264, 104, 34)
var SET_CAP := Rect2(416, 264, 94, 34)
const Graphics := preload("res://dlss_page.gd")
var graphics: Graphics
var renderer_choice := "faithful"
# The desktop enables this only when it can provide raster camera packets.
var raster_supported := false
var remember_rr := false
var _effects_open := false
var _rows: Array[String] = []
var _offset := 0
var _rates: Array[int] = []
var _exclusive: Array[Vector2i] = []
const TITLES := {
    "output_scale": "Output scale",
    "dlss": "Apply graphics", "output": "Output resolution", "upscale": "DLSS",
    "target_fps": "Auto scaling target FPS",
    "scale_floor": "Minimum input", "scale_ceiling": "Maximum input",
    "quality": "Scaling quality", "percent": "Render scale", "reconstruction": "Ray Reconstruction",
    "model": "DLSS Model", "letter": "Model preset", "hz": "Refresh rate",
    "trace": "Trace limit", "samples": "Paths per pixel",
    "rt_effects": "Ray Tracing effects", "rt_defaults": "Restore Ray Tracing effect defaults",
    "reflection_rt": "RT reflections", "reflection_depth": "Reflection depth",
    "shadow_rt": "RT shadows", "shadow_samples": "Shadow samples",
    "gi_rt": "Global illumination", "gi_depth": "Diffuse bounces",
    "dynamic_rt": "Dynamic effects lighting", "dynamic_samples": "Dynamic light samples",
    "emissive_rt": "Emissive lighting", "emissive_samples": "Emissive samples",
    "direct_rt": "Direct lighting", "direct_samples": "Direct light samples",
    "renderer": "Renderer", "bounces": "Indirect bounces", "jump": "Graphics",
    "monitor": "Monitor", "mode": "Display mode", "resolution": "Window size",
    "fps": "Frame limit", "sync": "Vertical sync", "reflex": "NVIDIA Reflex", "defaults": "Display defaults",
    "custom": "Custom", "cancel_cap": "Cancel", "set_cap": "Set",
    "preview": "Preview", "cancel": "Cancel", "keep": "Keep", "revert": "Revert",
}

var _draft: Dictionary = {}
var _screens: Array = []
var _sizes: Array[Vector2i] = []
var _screen := -1
var _message := ""
var _welcome := false
# Session-only diagnostic. The next match snapshots this before renderer creation.
var raw_path := false
var reflex_available := false
var reflex_requested := false
var _pending := false
var _seconds := 0
var _editing_cap := false
var _cap_text := ""
var _replace_cap := false
var _repeat_hit := ""

func _init() -> void:
    _begin(Page.HOME)

var _active_cap := 0

func show_video(values: Dictionary, screens: Array, message: String = "", welcome := false) -> void:
    _repeat_hit = ""
    _effects_open = false
    _editing_cap = false
    _pending = false
    _offset = 0
    _welcome = welcome
    _message = message
    _draft = {}
    _screens = []
    _screen = -1
    _sizes.clear()
    if not Display.valid(values) or not Display.valid_screens(screens):
        _begin(Page.HOME)
        if _message.is_empty():
            _message = "Display settings unavailable. Return to Setup and try again."
        _add("cancel", 748, 420, 160, 46)
        _focus = "cancel"
        return
    _active_cap = values.fps
    _draft = values.duplicate()
    _screens = screens.duplicate(true)
    _layout()

func _window_size() -> Vector2i:
    return Vector2i(_draft.width, _draft.height)

func _set_size_choice(choice: Vector2i) -> void:
    _draft.width = choice.x
    _draft.height = choice.y

func _layout(focus: String = "") -> void:
    _begin(Page.HOME)
    _screen = Display.index(_draft, _screens)
    _sizes.clear()
    _exclusive.clear()
    _rates.clear()
    if _screen >= 0:
        if _draft.mode == WINDOWED:
            _sizes = Display.window_sizes(_screens[_screen])
        elif _draft.mode == 1:
            for timing: Vector3i in _screens[_screen].get("modes", []):
                var pair := Vector2i(timing.x, timing.y)
                if pair not in _exclusive: _exclusive.append(pair)
                if pair == _window_size() and timing.z not in _rates: _rates.append(timing.z)
            if not _exclusive.is_empty():
                _sizes = _exclusive.duplicate()
                if _draft.get("hz", 0) > 0 and not _rates.is_empty() and _draft.hz not in _rates:
                    _draft.hz = _rates[0]
        if focus in ["monitor", "mode"] and _draft.mode == WINDOWED and _window_size() not in _sizes:
            _set_size_choice(_sizes[0])
    _rows.assign(FIELDS)
    if not _exclusive.is_empty(): _rows.append("hz")
    if reflex_available and not _welcome: _rows.append("reflex")
    if graphics:
        graphics.raster_route = _raster_enabled()
        if _path_enabled() and remember_rr:
            graphics._draft.mode = "rr"
            remember_rr = false
        elif _raster_enabled() and graphics._draft.mode == "rr":
            remember_rr = true
            graphics._draft.mode = "sr" if graphics._draft.upscale else "off"
        graphics.auto_size = _display_pixels()
        graphics._layout("mode")
        _rows.append_array(["renderer", "output", "output_scale"])
        for option: String in graphics.options():
            if _raster_enabled() and option in ["reconstruction", "trace"]: continue
            _rows.append(option)
        if not _raster_enabled(): _rows.append_array(["bounces", "samples"])
        if _path_enabled():
            _rows.append("rt_effects")
            if _effects_open:
                _rows.append("reflection_rt")
                if graphics._draft.reflection_rt: _rows.append("reflection_depth")
                _rows.append("shadow_rt")
                if graphics._draft.shadow_rt: _rows.append("shadow_samples")
                _rows.append("gi_rt")
                if graphics._draft.gi_rt: _rows.append("gi_depth")
                _rows.append("dynamic_rt")
                if graphics._draft.dynamic_rt: _rows.append("dynamic_samples")
                _rows.append("emissive_rt")
                if graphics._draft.emissive_rt: _rows.append("emissive_samples")
                _rows.append("direct_rt")
                if graphics._draft.direct_rt: _rows.append("direct_samples")
                _rows.append("rt_defaults")
    _offset = clampi(_offset, 0, _rows.size() - 5)
    var selected := _rows.find(focus)
    if selected >= 0: _offset = clampi(_offset, selected - 4, selected)
    for i in _rows.size():
        var field := _rows[i]
        if graphics and not graphics._writable and field not in FIELDS and field not in ["hz", "reflex"]: continue
        if field == "resolution" and _sizes.is_empty(): continue
        if field == "hz" and _draft.get("hz", 0) == 0: continue
        var y := 94 + (i - _offset) * 55
        if field == "fps":
            CUSTOM.position.y = y + 5
            SET_CAP.position.y = y + 5
        _add(field, 52, y, 506, 44)
        if i < _offset or i >= _offset + 5: _bounds[field] = Rect2()
    if not _welcome: _add("raw_path", 606, 204, 282, 40)
    if not _welcome and graphics and graphics._writable and (_path_enabled() or _raster_enabled()):
        _add("target_jump", 586, 16, 322, 40)
    _add("defaults", 52, 420, 194, 46)
    if graphics:
        _add("jump", 254, 420, 130, 46)
        if graphics._writable: _add("dlss", 392, 420, 176, 46)
    _add("cancel", 576, 420, 160, 46)
    if Display.supports(_draft, _screens):
        _add("preview", 748, 420, 160, 46)
    _focus = focus if focus in _actions else "monitor"

func show_confirmation_page(seconds: int) -> void:
    _repeat_hit = ""
    _editing_cap = false
    _begin(Page.CONFIRM)
    _pending = false
    # Both targets are clear of Preview even before rejecting double clicks.
    _add("revert", 250, 302, 220, 54)
    _add("keep", 490, 302, 220, 54)
    _focus = "revert"
    _seconds = -1
    countdown(seconds)

func countdown(seconds: int) -> void:
    if not is_confirming() or _pending or _seconds == 0:
        return
    if _seconds > 0 and seconds >= _seconds:
        return
    _seconds = maxi(seconds, 0)
    if _seconds == 0:
        _actions.erase("keep")
        _bounds.erase("keep")
        _reset_input()
    queue_redraw()

func _reset_input() -> void:
    _repeat_hit = ""
    _editing_cap = false
    if is_confirming():
        _focus = "revert"
    mouse_default_cursor_shape = CURSOR_ARROW
    _release()

func _change(field: String, step: int) -> void:
    if field not in _actions: return
    if field in ["mode", "monitor"]: _draft.erase("hz")
    match field:
        "monitor":
            _draft.monitor = posmod(_draft.monitor + 1 + step, _screens.size() + 1) - 1 if _screen >= 0 else -1
        "mode":
            _draft.mode = posmod(_draft.mode + step, MODES.size())
        "hz":
            if _rates.is_empty(): return
            _draft.hz = _rates[posmod(_rates.find(_draft.hz) + step, _rates.size())]
        "renderer":
            var choices := PRESETS if path_supported else PRESETS.slice(0, 3)
            renderer_choice = choices[posmod(choices.find(renderer_choice) + step, choices.size())]
        "rt_effects":
            _effects_open = not _effects_open
            if _effects_open: _offset = _rows.find(field)
        "resolution":
            if _draft.mode == 1:
                var pos := _sizes.find(_window_size()) + 1 if _draft.get("hz", 0) else 0
                pos = posmod(pos + step, _sizes.size() + 1)
                _draft.erase("hz")
                if pos > 0:
                    _set_size_choice(_sizes[pos - 1])
                    for timing: Vector3i in _screens[_screen].modes:
                        if Vector2i(timing.x, timing.y) == _window_size():
                            if not _draft.has("hz") or timing.z == _screens[_screen].hz:
                                _draft.hz = timing.z
                _layout(field)
                return
            var index := _sizes.find(_window_size())
            if index < 0 and step < 0:
                index = 0
            _set_size_choice(_sizes[posmod(index + step, _sizes.size())])
        "fps":
            # The insertion point of a custom value is the next higher preset.
            var index := Display.CAPS.bsearch(_draft.fps, step < 0)
            _draft.fps = Display.CAPS[posmod(index - (1 if step < 0 else 0), Display.CAPS.size())]
        "sync":
            _draft.sync = 1 - _draft.sync
        "reflex":
            reflex_requested = not reflex_requested
            print("QR_REFLEX_REQUEST ", int(reflex_requested))
        "defaults":
            _draft = Display.DEFAULTS.duplicate()
            _offset = 0
        _:
            if graphics: graphics.adjust(field, step)
    _message = ""
    _layout(field)

func _start_cap() -> void:
    _focus = "fps"
    _editing_cap = true
    _cap_text = str(_draft.fps)
    _replace_cap = true

func _valid_cap() -> bool:
    return not _cap_text.is_empty() and _cap_text.to_int() <= Display.MAX_FPS

func _finish_cap(accept: bool) -> void:
    if accept:
        if not _valid_cap(): return
        _draft.fps = _cap_text.to_int()
        _message = ""
    _editing_cap = false
    _layout("fps")

func _cap_digit(event: InputEventKey) -> int:
    if event.unicode != 0:
        return event.unicode - 48 if event.unicode >= 48 and event.unicode <= 57 else -1
    if event.keycode >= KEY_KP_0 and event.keycode <= KEY_KP_9:
        return event.keycode - KEY_KP_0
    if event.keycode >= KEY_0 and event.keycode <= KEY_9:
        return event.keycode - KEY_0
    return -1

func _edit_cap(key: Key, digit: int) -> void:
    if not _editing_cap: _start_cap()
    if key == KEY_ESCAPE:
        _finish_cap(false)
    elif key in [KEY_ENTER, KEY_KP_ENTER]:
        _finish_cap(true)
    elif key in [KEY_BACKSPACE, KEY_DELETE]:
        _cap_text = "" if key == KEY_DELETE else _cap_text.left(-1)
        _replace_cap = false
    elif digit >= 0:
        if _replace_cap or _cap_text == "0": _cap_text = ""
        _replace_cap = false
        # Show one excess digit so invalid values cannot silently become valid prefixes.
        if _cap_text.length() <= str(Display.MAX_FPS).length():
            _cap_text += str(digit)

func resume_display(message: String) -> void:
    _pending = false
    _message = message
    _layout("dlss")

# Shortcut only. Never change the renderer, enable DLSS or discard an RR
# preference just because the player wants to inspect the frame budget.
func _target_row() -> String:
    if _path_enabled() and raw_path: return "raw_path"
    if graphics._draft.mode == "rr": return "reconstruction"
    if not graphics._draft.upscale: return "upscale"
    if graphics._draft.quality == "dlaa": return "quality"
    if graphics._draft.quality == "custom" and graphics._draft.percent == 100: return "percent"
    return "target_fps"

func _target_title() -> String:
    var state := "Off"
    match _target_row():
        "raw_path": state = "Raw"
        "reconstruction": state = "Fixed (RR)"
        "quality", "percent": state = "Fixed (100%)"
        "target_fps":
            if not graphics._available(): state = "Unavailable"
            elif graphics.fixed_sr_input(): state = "Fixed"
            elif graphics._draft.target_fps:
                state = str(graphics._draft.target_fps) if graphics.adaptive_available() else "Fixed"
    return "DLSS target FPS    " + state

func _activate(action: String) -> void:
    if _pending or action not in _actions:
        return
    if action == "raw_path":
        raw_path = not raw_path
        _focus = action
        _release()
        queue_redraw()
        return
    if action == "fps":
        _start_cap()
        return
    if action == "target_jump":
        var field := _target_row()
        # Keep the control and the adjacent DLSS options in view, including
        # the extra percentage row for Custom. Raw is a separate button.
        var first := _rows.find("upscale")
        _offset = maxi(first, _rows.find(field) - 4)
        _layout(field)
        return
    if action == "jump":
        var first := _rows.find("renderer")
        if _offset + 5 <= first:
            _offset = mini(first, _rows.size() - 5)
            _layout("renderer" if graphics._writable else "jump")
        else:
            _layout("monitor")
        return
    if action in _rows or action == "defaults":
        _change(action, 1)
        return
    _pending = true
    _release()
    match action:
        "cancel": back.emit()
        "dlss": dlss_requested.emit()
        "preview": preview.emit(_draft.duplicate())
        "keep": keep.emit()
        "revert": revert.emit()

# Reset is an action in the scrolling list. Only a click or explicit
# activation should reset the draft, never an arrow key or Shift + wheel.
func _adjustable(row: String) -> bool:
    return row in _rows and row != "rt_defaults"

func _input(event: InputEvent) -> void:
    if not is_visible_in_tree() or not event is InputEventKey or not event.pressed:
        return
    if event.alt_pressed or event.ctrl_pressed or event.meta_pressed:
        return
    var key: Key = event.keycode
    var digit := _cap_digit(event) if _focus == "fps" else -1
    var edit := _editing_cap or digit >= 0 or (_focus == "fps" and key in [KEY_BACKSPACE, KEY_DELETE])
    if not edit and key not in [KEY_ESCAPE, KEY_ENTER, KEY_KP_ENTER, KEY_SPACE, KEY_TAB,
            KEY_UP, KEY_DOWN, KEY_LEFT, KEY_RIGHT, KEY_PAGEUP, KEY_PAGEDOWN]:
        return
    get_viewport().set_input_as_handled()
    if _pending or _actions.is_empty() or event.echo:
        return
    _repeat_hit = ""
    _release()
    if edit:
        _edit_cap(key, digit)
    elif key == KEY_ESCAPE:
        _activate("revert" if is_confirming() else "cancel")
    elif key in [KEY_ENTER, KEY_KP_ENTER, KEY_SPACE]:
        _activate(_focus)
    elif key in [KEY_PAGEUP, KEY_PAGEDOWN]:
        if not is_confirming(): _scroll_rows(5 if key == KEY_PAGEDOWN else -5)
    elif key in [KEY_LEFT, KEY_RIGHT] and _adjustable(_focus):
        _change(_focus, -1 if key == KEY_LEFT else 1)
    else:
        var reverse: bool = key in [KEY_UP, KEY_LEFT] or (key == KEY_TAB and event.shift_pressed)
        _focus = _actions[posmod(_actions.find(_focus) + (-1 if reverse else 1), _actions.size())]

        if not is_confirming() and _focus in _rows and not _bounds[_focus].has_area():
            _layout(_focus)

func _scroll_rows(amount: int) -> void:
    if _draft.is_empty() or _rows.size() <= 5: return
    _offset = clampi(_offset + amount, 0, _rows.size() - 5)
    for i in range(_offset, _offset + 5):
        if _rows[i] in _actions:
            _layout(_rows[i])
            return
    # A read-only graphics page has no selectable rows. Keep the return
    # button in focus and update all hit rectangles for the new scroll.
    _layout("jump")

# The slider uses virtual menu coordinates, including when the window is
# letterboxed. Keep the end buttons available for single percentage steps.
static func _track(box: Rect2) -> Rect2:
    return Rect2(box.end.x - 212, box.position.y, 160, box.size.y)

func _slide(point: Vector2, box: Rect2, dragging: bool) -> void:
    var track := _track(box)
    var value := 50 + roundi(150.0 * clampf((point.x - track.position.x) / track.size.x, 0.0, 1.0))
    graphics.set_output_percent(value)
    _message = ""
    _layout("output_scale")
    if dragging: _held = "scale_drag"
    queue_redraw()

func _gui_input(event: InputEvent) -> void:
    if _pending or not event is InputEventMouse:
        return
    var previous := _repeat_hit
    if event is InputEventMouseButton and event.pressed:
        _repeat_hit = ""
    var point: Vector2 = (event.position - _origin()) / _zoom()
    if not _editing_cap and "output_scale" in _actions and _bounds.output_scale.has_area():
        var slider: Rect2 = _bounds.output_scale
        if _held == "scale_drag":
            if event is InputEventMouseMotion:
                if event.button_mask & MOUSE_BUTTON_MASK_LEFT: _slide(point, slider, true)
                else: _release()
            elif event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT and not event.pressed:
                _slide(point, slider, false)
                _repeat_hit = "scale_drag"
            return
        if (event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT
                and event.pressed and _track(slider).grow_individual(8, 0, 8, 0).has_point(point)):
            if not event.double_click or previous == "scale_drag":
                _slide(point, slider, true)
            return
    if (event is InputEventMouseButton and event.pressed and not _editing_cap
            and not is_confirming() and _rows.size() > 5 and not event.shift_pressed
            and event.button_index in [MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN]):
        _scroll_rows(-1 if event.button_index == MOUSE_BUTTON_WHEEL_UP else 1)
        return
    var row := ""
    var hit := ""
    var step := 1
    for action in _actions:
        var box := _bounds[action]
        if not box.has_point(point):
            continue
        row = action
        hit = row
        if _editing_cap:
            hit = ""
            if CUSTOM.has_point(point): hit = "cancel_cap"
            elif SET_CAP.has_point(point) and _valid_cap(): hit = "set_cap"
        elif row == "fps" and CUSTOM.has_point(point):
            hit = "custom"
        elif _adjustable(row):
            if point.x >= box.end.x - 264 and point.x < box.end.x - 220:
                step = -1
            hit += "-" if step < 0 else "+"
        break
    mouse_default_cursor_shape = CURSOR_ARROW if hit.is_empty() else CURSOR_POINTING_HAND
    # Stationary pointer events after scrolling must not redirect keyboard input.
    # Resizing can move the cursor over Keep. Hover never arms it for Enter.
    if (not _editing_cap and not is_confirming() and event is InputEventMouseMotion
            and event.relative != Vector2.ZERO and not row.is_empty() and _focus != row):
        _focus = row
        queue_redraw()
    if not event is InputEventMouseButton:
        return
    if event.button_index == MOUSE_BUTTON_LEFT:
        if event.pressed:
            # Rows can move after the first release. Repeat only the same
            # field and direction, even when the pointer has not moved.
            _held = "" if event.double_click and hit != previous else hit
            queue_redraw()
            return
        var accepted := not hit.is_empty() and _held == hit
        _release()
        if accepted:
            if _editing_cap:
                _finish_cap(hit == "set_cap")
            elif hit == "custom":
                _start_cap()
            elif _adjustable(row):
                _repeat_hit = hit
                _change(row, step)
            else:
                _activate(row)
    elif not _editing_cap and event.pressed and _adjustable(row) and event.button_index in [
            MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN]:
        _change(row, 1 if event.button_index == MOUSE_BUTTON_WHEEL_UP else -1)

func _dimensions(value: Vector2i) -> String:
    return "%d × %d" % [value.x, value.y]

func _value(field: String) -> String:
    match field:
        "monitor":
            if _screen < 0: return "Disconnected"
            return "Primary" if _draft.monitor == -1 else "Monitor %d" % (_screen + 1)
        "mode": return MODES[_draft.mode]
        "resolution":
            if _draft.mode != WINDOWED and not _draft.get("hz", 0): return "Desktop"
            return "Unavailable" if _sizes.is_empty() else _dimensions(_window_size())
        "fps": return "Unlimited" if _draft.fps == 0 else "%d FPS" % _draft.fps
        "sync": return "On" if _draft.sync else "Off"
        "reflex": return "On" if reflex_requested else "Off"
        "hz": return "%d Hz" % _draft.hz if _draft.get("hz", 0) else "Desktop"
        "renderer": return ["Faithful", "Enhanced", "RT Shadows", "Path Tracing"][PRESETS.find(renderer_choice)]
        "rt_effects": return "Collapse" if _effects_open else "Expand"
        _:
            if graphics: return graphics.option_text(field)
    return ""

func _draw_row(field: String, box: Rect2) -> void:
    if field == "rt_defaults":
        _button(field, box)
        return
    var enabled := field in _actions and not _editing_cap
    var focused := field == _focus
    var at := box.position + Vector2(14, 28)
    draw_rect(box, Color("35333a") if focused else Color("202129"))
    var title: String = TITLES[field]
    if field == "resolution" and _draft.mode != WINDOWED: title = "Resolution"
    if field == "model" and graphics._draft.mode == "rr": title = "RR Model"
    _text(at, title, 17, BONE if enabled or focused else STEEL, 108 if field == "fps" else 220)
    if field == "fps":
        _button("cancel_cap" if _editing_cap else "custom", CUSTOM)
        if _editing_cap:
            _button("set_cap", SET_CAP)
            var entry := Rect2(294, box.position.y + 5, 110, 34)
            draw_rect(entry, FIRE if _replace_cap else INK)
            draw_rect(entry, BONE if _valid_cap() else RED, false, 1)
            _text(Vector2(entry.position.x, at.y), _cap_text + ("" if _replace_cap else "_"),
                    17, INK if _replace_cap else BONE, entry.size.x, true, true)
            draw_rect(box, BONE, false, 2)
            return
    if field == "output_scale":
        var track := _track(box)
        var left := Vector2(track.position.x, track.get_center().y)
        var ratio := clampf((graphics.output_percent() - 50) / 150.0, 0.0, 1.0)
        var knob := left + Vector2(track.size.x * ratio, 0)
        var native := left + Vector2(track.size.x / 3.0, 0)
        var tint := FIRE if enabled else STEEL
        _text(Vector2(box.position.x + 169, at.y), _value(field), 17, tint, 66, true, true)
        draw_line(left, left + Vector2(track.size.x, 0), STEEL, 3)
        draw_line(left, knob, tint, 3)
        draw_line(native - Vector2(0, 7), native + Vector2(0, 7), BONE, 1)
        draw_circle(knob, 7, BONE if _held == "scale_drag" else tint)
    else:
        _text(Vector2(box.end.x - 220, at.y), _value(field), 17, FIRE if enabled else STEEL, 176, true, true)
    if enabled:
        for side in [-1, 1]:
            var center := box.get_center() + Vector2(121 + 110 * side, 0)
            var held := _held == field + ("-" if side < 0 else "+")
            draw_rect(Rect2(center - Vector2(22, 22), Vector2(44, 44)), INK if held else Color("30313a"))
            var point := center + Vector2(side * 4, 0)
            draw_polyline(PackedVector2Array([center + Vector2(-4 * side, -7), point,
                    center + Vector2(-4 * side, 7)]), FIRE if held else BONE, 2, true)
    if focused:
        draw_rect(box, BONE, false, 2)
        draw_line(box.position, box.position + Vector2(0, 44), FIRE, 4)

func _heading() -> String:
    return "WELCOME    /    VIDEO    /    STEP 3 OF 3" if _welcome else "SETUP    /    VIDEO"

func _button_title(action: String) -> String:
    if action == "target_jump": return _target_title()
    if action == "jump": return "Graphics" if _offset + 5 <= _rows.find("renderer") else "Display"
    if action == "raw_path": return "Raw Path Tracing    %s" % ("On" if raw_path else "Off")
    return "Back to Setup" if _welcome and action == "cancel" else TITLES[action]

func _button(action: String, box: Rect2) -> void:
    var enabled := not _pending and (action in _actions or action == "custom")
    if _editing_cap:
        enabled = action == "cancel_cap" or (action == "set_cap" and _valid_cap())
    var primary := enabled and action in ["preview", "revert", "set_cap"]
    var focused := enabled and action == _focus
    var high := FIRE if primary else Color("35333a")
    var low := Color("f25224") if primary else Color("18191e")
    _gradient(box, low if _held == action or not enabled else high, low)
    draw_rect(box, BONE if focused else Color("585961"), false, 2 if focused else 1)
    _text(Vector2(box.position.x, box.get_center().y + 6), _button_title(action), 17,
            INK if primary else (BONE if enabled else STEEL), box.size.x, true, true)

func _display_pixels() -> Vector2i:
    if _screen < 0: return Vector2i.ZERO
    var requested: bool = _draft.mode == WINDOWED or _draft.get("hz", 0) > 0
    var size_px: Vector2i = _window_size() if requested else _screens[_screen].size
    return preload("res://native_render.gd").scene_extent(size_px)

func _scene_size() -> String:
    if _screen < 0 or not Display.supports(_draft, _screens): return "Unavailable"
    return _dimensions(graphics.output_pixels() if graphics else _display_pixels())

func _show_graphics() -> bool:
    if not graphics or _focus in FIELDS or _focus == "hz": return false
    return _offset + 5 > _rows.find("renderer")

func _path_enabled() -> bool:
    return renderer_choice == "path" and path_supported

func _raster_enabled() -> bool:
    return raster_supported and renderer_choice in ["faithful", "enhanced", "rt"]

func graphics_to_save() -> Dictionary:
    var values := graphics._draft.duplicate()
    if remember_rr and _raster_enabled(): values.mode = "rr"
    return values

func _request_available() -> bool:
    if _raster_enabled(): return graphics._draft.mode == "sr" and graphics._available()
    return _path_enabled() and not raw_path and graphics._draft.mode != "off" and graphics._available()

func _render_label() -> String:
    if _raster_enabled() and _request_available(): return _value("renderer") + " + DLSS SR"
    if not _path_enabled(): return _value("renderer") if renderer_choice != "path" else "Faithful"
    if raw_path: return "Raw samples"
    if not _request_available(): return "Native denoising"
    return "RR requested" if graphics._draft.mode == "rr" else "DLSS SR requested"

func _render_sizes() -> String:
    if not Display.supports(_draft, _screens): return "Unavailable"
    if _raster_enabled() and _request_available():
        return _dimensions(graphics.input_pixels()) + " → " + _scene_size()
    if not _path_enabled(): return "Output    " + _scene_size()
    # Mirror the desktop trace cap until the provider accepts a different pair.
    var output := graphics.output_pixels()
    var limit := Graphics.trace_limit(graphics._draft, raw_path)
    var source := limit if output.x > limit.x else output
    if _request_available(): source = graphics.input_pixels()
    return _dimensions(source) + " → " + _dimensions(output)

func _render_status() -> String:
    if not graphics._writable: return "Graphics preferences read-only"
    if not _path_enabled() and not _raster_enabled(): return "Path tracing options inactive"
    if _path_enabled() and raw_path: return "Denoising and DLSS bypassed"
    if graphics._draft.mode == "off": return "DLSS off"
    if not _request_available(): return "DLSS unavailable"
    var requested: String = graphics._result.get("requested", "")
    if requested.is_empty(): requested = "default"
    return "Request %s / active %s" % [requested, graphics._result.get("effective", "unconfirmed")]

func _scaling_help() -> String:
    if graphics._draft.mode == "off":
        return "Enable DLSS to show Scaling quality and Auto scaling target FPS. Frame limit is separate."
    if graphics._draft.mode == "rr":
        if not _request_available():
            return "Ray Reconstruction is unavailable at this size. Turn it off and enable DLSS for Auto scaling target FPS."
        return ("Ray Reconstruction uses a fixed input. Turn it off to use Auto scaling target FPS."
                if graphics._draft.upscale else "For Auto scaling target FPS, turn off Ray Reconstruction and enable DLSS.")
    if not _request_available():
        if graphics._draft.quality == "performance":
            return "Performance is unavailable at this output. Change Scaling quality or Output resolution."
        return "%s is unavailable at this output. Try Performance or change Output resolution." % graphics.option_text("quality")
    if graphics._draft.quality == "dlaa":
        return "DLAA uses full resolution. Choose a lower Scaling quality for Auto scaling target FPS."
    return "Scroll below Scaling quality to set Auto scaling target FPS. Frame limit is separate."

func _gi_help() -> String:
    if not graphics._draft.gi_rt:
        return "Off skips diffuse light bounces. Direct lighting and reflection settings stay unchanged."
    if graphics._draft.bounces == 0:
        return "Direct only disables diffuse light bounces. Raise Indirect bounces to use global illumination."
    var cap := mini(graphics._draft.gi_depth, graphics._draft.bounces)
    return "Diffuse light can bounce up to %d time%s per path. The Indirect bounces setting limits the whole path." % [
            cap, "" if cap == 1 else "s"]

func _draw_details() -> void:
    var label := "MONITOR UNAVAILABLE"
    var desktop := "Select a monitor"
    var rate := "Refresh unavailable"
    if _screen >= 0:
        var screen: Dictionary = _screens[_screen]
        label = "MONITOR %d" % (_screen + 1) + ("    /    PRIMARY" if screen.primary else "")
        desktop = _dimensions(screen.size)
        if screen.hz > 0:
            rate = "%d Hz" % screen.hz
    if _show_graphics():
        _text(Vector2(586, 80), "RENDERING    /    NEXT MATCH", 14, FIRE, 322, false, true)
        _gradient(Rect2(586, 94, 322, 264), Color("30232a"), Color("191920"))
        _text(Vector2(606, 124), _render_label(), 18, BONE, 285, false, true)
        _text(Vector2(606, 157), _render_sizes(), 16, STEEL, 285)
        _text(Vector2(606, 185), _render_status(), 15, FIRE, 285)
        var help := "Select the output independently of your monitor. Higher sizes cost more GPU time."
        if graphics._draft.mode != "off": help = graphics._result.get("reason", help)
        if _focus == "letter": help = graphics._description()
        if _focus == "trace": help = "Trace up to this size with DLSS off. Match output for full detail at higher GPU cost."
        if _focus == "samples": help = "More paths reduce lighting noise and take more GPU time. The primary hit stays fixed."
        if _focus == "bounces": help = "Extra light bounces after the first hit. More bounces cost more GPU time."
        if _focus in ["upscale", "quality", "reconstruction"] and _path_enabled():
            help = _scaling_help()
        if _focus == "target_fps": help = graphics.target_help(_active_cap)
        if _focus in ["scale_floor", "scale_ceiling"]:
            help = "Choose a supported input size. The range includes your starting quality. Auto uses the available limit."
        if _focus == "percent":
            help = "Percentage per axis. Use Left and Right for 1% steps."
            if graphics._draft.percent == 100:
                help = "100% uses a fixed input. Use Left to lower Render scale before choosing a target FPS."
            elif graphics.custom_minimum() > 34:
                help = "Custom starts at %d%% for this output. For a smaller input, try Ultra Performance." % graphics.custom_minimum()
            elif not _request_available():
                help = "This percentage is unavailable. Try a higher percentage or select Ultra Performance."
        if _raster_enabled():
            if _focus in ["renderer", "upscale"]:
                help = "DLSS scales the 3D scene. Choose Auto scaling target FPS to vary the input where supported. Ray Reconstruction requires Path Tracing."
            if _focus == "quality": help = _scaling_help()
        elif not _path_enabled():
            help = ("Select Path Tracing to use DLSS, reconstruction and indirect bounces." if path_supported
                    else "Path Tracing is unavailable on this device. DLSS and indirect bounces are inactive.")
        elif raw_path:
            help = "Fixed grid for this session. No denoising, Super Resolution or Ray Reconstruction."
        match _focus:
            "rt_effects":
                help = "Adjust reflections, shadows and lighting, including direct light from fixtures and the sun. Each effect keeps its quality when off."
            "reflection_rt":
                help = "Off skips traced reflections. Direct highlights and diffuse light remain."
                if graphics._draft.reflection_rt and graphics._draft.bounces == 0:
                    help = "Direct only keeps the first visible mirror. Increase Indirect bounces for glossy reflections."
            "reflection_depth":
                help = "Limits reflections per path. A visible mirror can reflect once before indirect bounces begin."
            "shadow_rt":
                help = "Off skips shadow rays for direct light. Light can leak through walls and other objects."
            "shadow_samples":
                help = "Multiplies direct light samples per path, including glowing surfaces. More samples reduce noise at a higher GPU cost."
            "gi_rt", "gi_depth":
                help = _gi_help()
            "dynamic_rt":
                help = "Let effects such as explosions light nearby surfaces. Turning this off keeps your sample count."
            "dynamic_samples":
                help = "Samples per lighting draw when effects overlap. More samples can reduce noise at a higher GPU cost."
            "emissive_rt":
                help = "Off stops glowing surfaces from lighting the scene. The glow remains visible on the surface and in mirrors."
            "emissive_samples":
                help = "Samples of glowing surfaces per direct lighting draw. Higher values reduce noise at a GPU cost. Other lights, sky and flashes are unchanged."
            "direct_rt":
                help = "Off skips light from fixed lamps and the sun at every hit. The sky stays visible. Glowing surfaces and dynamic lights still work."
            "direct_samples":
                help = "Extra samples only affect fixed local lights. They can reduce noise at a higher GPU cost. Sunlight stays unchanged."
            "rt_defaults":
                help = "Reset only the Ray Tracing effects. Choose Apply graphics to save or Cancel to discard."
        if _focus in ["output", "output_scale"]:
            help = "100% matches the display. Drag to change both axes. Choose Match display to reset. DLSS quality adjusts input separately."
            if graphics._draft.has("output_percent") and graphics.output_pixels().x in [960, 7680]:
                help = "Output fits the 16:9 scene from 960 x 540 to 7680 x 4320. The size above includes these limits."
        if not graphics._writable: help = "Check your save folder, then reopen Video. You can still preview display settings."
        draw_multiline_string(ThemeDB.fallback_font, Vector2(606, 268), help,
                HORIZONTAL_ALIGNMENT_LEFT, 282, 15, 5, STEEL)
        return
    _text(Vector2(586, 80), "DESKTOP", 14, FIRE, 322, false, true)
    _gradient(Rect2(586, 94, 322, 264), Color("30232a"), Color("191920"))
    _text(Vector2(606, 124), label, 14, FIRE, 282, false, true)
    _text(Vector2(606, 165), desktop, 26, BONE, 282, false, true)
    _text(Vector2(606, 193), rate, 18, BONE, 282)
    if _welcome:
        var hint := "Windows sets the refresh rate." if _exclusive.is_empty() else "Choose a size to set refresh rate."
        _text(Vector2(606, 225), hint, 16, STEEL, 282)
    draw_line(Vector2(606, 249), Vector2(888, 249), Color("584148"), 1)
    _text(Vector2(606, 280), "MATCH OUTPUT", 14, FIRE, 282, false, true)
    _text(Vector2(606, 319), _scene_size(), 21, BONE, 282, false, true)

func _status() -> String:
    if _pending: return "Waiting for display…"
    if _editing_cap:
        if not _valid_cap(): return "Enter a whole number from 1 to %d, or 0 for Unlimited." % Display.MAX_FPS
        return "1 to %d FPS or 0 for Unlimited. Select Set, then Preview to try the limit." % Display.MAX_FPS
    if _focus == "reflex":
        return "Session only. Check status in Classic. If Reflex stays unavailable, try VSync Off."
    if _focus == "raw_path":
        if raw_path and graphics and _path_enabled():
            return "Raw trace limit %s. Denoising, DLSS and RR are off for this session." % [
                    _dimensions(Graphics.trace_limit(graphics._draft, true))]
        return "Debug for this session. Next Path Tracing match skips denoising, DLSS and RR when On."
    if _focus == "target_jump":
        return "Go to automatic DLSS scaling or see why the input is fixed. Frame limit is separate."
    if not _message.is_empty(): return _message
    if _screen < 0: return "Choose a connected monitor or restore defaults."
    if "preview" not in _actions:
        if _sizes.is_empty(): return "No window size fits. Change the monitor or display mode."
        return "Choose a smaller window size for this monitor."
    if _focus == "fps":
        if "target_jump" in _actions:
            return "This caps FPS. Use DLSS target FPS above for automatic scaling. Enter edits the cap."
        var wheel := "Shift + wheel" if _rows.size() > 5 else "wheel"
        return "Type a limit or press Enter. Use Left / Right or %s for presets." % wheel
    if _draft.mode == 1 and _focus in ["resolution", "hz", "mode"] and not _exclusive.is_empty():
        return "Choose a resolution, then a refresh rate. Desktop keeps the Windows timing."
    if _show_graphics():
        if not graphics._writable: return "Graphics preferences are read-only. You can still preview display settings."
        if _focus in ["output", "output_scale"]:
            return "Output %s    /    Drag or use Left and Right for 1%% steps. Apply graphics to save." % _scene_size()
        if _raster_enabled():
            if graphics._draft.upscale and not _request_available():
                return "This DLSS scale is unavailable. The game will use native rendering."
            return "Apply graphics to save. Ray Reconstruction requires Path Tracing."
        if not _path_enabled(): return "DLSS, reconstruction and indirect bounces apply only to Path Tracing."
        if raw_path: return "Raw Path Tracing bypasses denoising and DLSS for this session."
        if graphics._draft.mode != "off" and not graphics._available():
            return "Requested %s → %s is unavailable. Using native denoising." % [
                    _dimensions(graphics.input_pixels()), _scene_size()]
        return "Apply graphics saves rendering choices. Preview tests display changes separately."
    return "Preview your changes. Select Keep to save them."

func _draw() -> void:
    _gradient(Rect2(Vector2.ZERO, size), Color("191920"), INK)
    draw_set_transform(_origin(), 0, Vector2.ONE * _zoom())
    _text(Vector2(52, 50), _heading(), 30, BONE, 856, false, true)
    var hint := "ESC    %s       TAB    Navigate       ENTER    Select       Left / Right or wheel    Adjust" % _button_title("cancel")
    if _rows.size() > 5: hint = "ESC    Back       TAB    Navigate       Wheel    Scroll       Left / Right or Shift + wheel    Adjust"
    if is_confirming():
        _text(Vector2(52, 172), "Keep these display settings?", 31, BONE, 856, true, true)
        _text(Vector2(52, 232), "Reverting automatically in %d s" % _seconds, 22, FIRE, 856, true, true)
        hint = "ESC    Revert       TAB    Navigate       ENTER    Select"
    elif not _draft.is_empty():
        if _editing_cap: hint = "ESC    Cancel       BACKSPACE    Erase       DELETE    Clear       ENTER    Set"
        _text(Vector2(52, 80), "GRAPHICS" if _show_graphics() else "DISPLAY", 14, FIRE, 506, false, true)
        for i in 5:
            _draw_row(_rows[_offset + i], Rect2(52, 94 + i * 55, 506, 44))
        if _rows.size() > 5:
            draw_rect(Rect2(565, 94, 5, 264), Color("35333a"))
            var track := 264.0 / _rows.size()
            draw_rect(Rect2(565, 94 + track * _offset, 5, 5 * track), FIRE)
        _draw_details()
        if "preview" not in _actions:
            _button("preview", Rect2(748, 420, 160, 46))
    for action in _actions:
        if action not in _rows:
            _button(action, _bounds[action])
    if not is_confirming():
        if _welcome:
            _text(Vector2(52, 378), WELCOME_HINT, 16, BONE, 856)
        var warning := not _valid_cap() if _editing_cap else (not _message.is_empty() or "preview" not in _actions)
        _text(Vector2(52, 398), _status(), 16, FIRE if warning else STEEL, 856)
    draw_line(Vector2(52, 484), Vector2(908, 484), Color("4a3836"), 1)
    draw_line(Vector2(52, 484), Vector2(133, 484), RED, 3)
    _text(Vector2(52, 516), hint, 15, STEEL, 856)
