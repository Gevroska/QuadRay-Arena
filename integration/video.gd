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
const CUSTOM := Rect2(178, 264, 104, 34)
const SET_CAP := Rect2(416, 264, 94, 34)
const TITLES := {
    "dlss": "DLSS settings",
    "monitor": "Monitor", "mode": "Display mode", "resolution": "Window size",
    "fps": "Frame limit", "sync": "Vertical sync", "defaults": "Restore defaults",
    "custom": "Custom", "cancel_cap": "Cancel", "set_cap": "Set",
    "preview": "Preview", "cancel": "Cancel", "keep": "Keep", "revert": "Revert",
}

var _draft: Dictionary = {}
var _screens: Array = []
var _sizes: Array[Vector2i] = []
var _screen := -1
var _message := ""
var _welcome := false
var _pending := false
var _seconds := 0
var _editing_cap := false
var _cap_text := ""
var _replace_cap := false

func _init() -> void:
    _begin(Page.HOME)

func show_video(values: Dictionary, screens: Array, message: String = "", welcome := false) -> void:
    _editing_cap = false
    _pending = false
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
    if _draft.mode == WINDOWED and _screen >= 0:
        var candidate := _draft.duplicate()
        for choice: Vector2i in Display.SIZES:
            candidate.width = choice.x
            candidate.height = choice.y
            if Display.supports(candidate, _screens):
                _sizes.append(choice)
        # Only an explicit edit may replace a window size that no longer fits.
        if focus in ["monitor", "mode"] and not _sizes.is_empty() and _window_size() not in _sizes:
            _set_size_choice(_sizes[0])
    for i in FIELDS.size():
        var field: String = FIELDS[i]
        if field == "resolution" and _sizes.is_empty():
            continue
        _add(field, 52, 94 + i * 55, 506, 44)
    _add("defaults", 52, 420, 194, 46)
    _add("dlss", 258, 420, 194, 46)
    _add("cancel", 576, 420, 160, 46)
    if Display.supports(_draft, _screens):
        _add("preview", 748, 420, 160, 46)
    _focus = focus if focus in _actions else "monitor"

func show_confirmation_page(seconds: int) -> void:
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
    _editing_cap = false
    if is_confirming():
        _focus = "revert"
    mouse_default_cursor_shape = CURSOR_ARROW
    _release()

func _change(field: String, step: int) -> void:
    match field:
        "monitor":
            _draft.monitor = posmod(_draft.monitor + 1 + step, _screens.size() + 1) - 1 if _screen >= 0 else -1
        "mode":
            _draft.mode = posmod(_draft.mode + step, MODES.size())
        "resolution":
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
        "defaults":
            _draft = Display.DEFAULTS.duplicate()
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

func _activate(action: String) -> void:
    if _pending or action not in _actions:
        return
    if action == "fps":
        _start_cap()
        return
    if action in FIELDS or action == "defaults":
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

func _input(event: InputEvent) -> void:
    if not is_visible_in_tree() or not event is InputEventKey or not event.pressed:
        return
    if event.alt_pressed or event.ctrl_pressed or event.meta_pressed:
        return
    var key: Key = event.keycode
    var digit := _cap_digit(event) if _focus == "fps" else -1
    var edit := _editing_cap or digit >= 0 or (_focus == "fps" and key in [KEY_BACKSPACE, KEY_DELETE])
    if not edit and key not in [KEY_ESCAPE, KEY_ENTER, KEY_KP_ENTER, KEY_SPACE, KEY_TAB,
            KEY_UP, KEY_DOWN, KEY_LEFT, KEY_RIGHT]:
        return
    get_viewport().set_input_as_handled()
    if _pending or _actions.is_empty() or event.echo:
        return
    _release()
    if edit:
        _edit_cap(key, digit)
    elif key == KEY_ESCAPE:
        _activate("revert" if is_confirming() else "cancel")
    elif key in [KEY_ENTER, KEY_KP_ENTER, KEY_SPACE]:
        _activate(_focus)
    elif key in [KEY_LEFT, KEY_RIGHT] and _focus in FIELDS:
        _change(_focus, -1 if key == KEY_LEFT else 1)
    else:
        var reverse: bool = key in [KEY_UP, KEY_LEFT] or (key == KEY_TAB and event.shift_pressed)
        _focus = _actions[posmod(_actions.find(_focus) + (-1 if reverse else 1), _actions.size())]

func _gui_input(event: InputEvent) -> void:
    if _pending or not event is InputEventMouse:
        return
    var point: Vector2 = (event.position - _origin()) / _zoom()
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
        elif row in FIELDS:
            if point.x >= box.end.x - 264 and point.x < box.end.x - 220:
                step = -1
            hit += "-" if step < 0 else "+"
        break
    mouse_default_cursor_shape = CURSOR_ARROW if hit.is_empty() else CURSOR_POINTING_HAND
    # Resizing can move the cursor over Keep. Hover never arms it for Enter.
    if (not _editing_cap and not is_confirming() and event is InputEventMouseMotion
            and not row.is_empty() and _focus != row):
        _focus = row
        queue_redraw()
    if not event is InputEventMouseButton:
        return
    if event.button_index == MOUSE_BUTTON_LEFT:
        if event.pressed:
            # Set disappears on the first release. Its second click must not
            # select the preset underneath and overwrite the entered limit.
            var repeatable := (row in FIELDS and not _editing_cap and hit != "custom"
                    and not (row == "fps" and SET_CAP.has_point(point)))
            _held = "" if event.double_click and not repeatable else hit
            queue_redraw()
            return
        var accepted := not hit.is_empty() and _held == hit
        _release()
        if accepted:
            if _editing_cap:
                _finish_cap(hit == "set_cap")
            elif hit == "custom":
                _start_cap()
            elif row in FIELDS:
                _change(row, step)
            else:
                _activate(row)
    elif not _editing_cap and event.pressed and row in FIELDS and event.button_index in [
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
            if _draft.mode != WINDOWED: return "Desktop"
            return "Unavailable" if _sizes.is_empty() else _dimensions(_window_size())
        "fps": return "Unlimited" if _draft.fps == 0 else "%d FPS" % _draft.fps
        "sync": return "On" if _draft.sync else "Off"
    return ""

func _draw_row(field: String, box: Rect2) -> void:
    var enabled := field in _actions and not _editing_cap
    var focused := field == _focus
    var at := box.position + Vector2(14, 28)
    draw_rect(box, Color("35333a") if focused else Color("202129"))
    _text(at, TITLES[field], 17, BONE if enabled or focused else STEEL, 108 if field == "fps" else 220)
    if field == "fps":
        _button("cancel_cap" if _editing_cap else "custom", CUSTOM)
        if _editing_cap:
            _button("set_cap", SET_CAP)
            var entry := Rect2(294, 264, 110, 34)
            draw_rect(entry, FIRE if _replace_cap else INK)
            draw_rect(entry, BONE if _valid_cap() else RED, false, 1)
            _text(Vector2(entry.position.x, at.y), _cap_text + ("" if _replace_cap else "_"),
                    17, INK if _replace_cap else BONE, entry.size.x, true, true)
            draw_rect(box, BONE, false, 2)
            return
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

func _scene_size() -> String:
    if _screen < 0 or not Display.supports(_draft, _screens): return "Unavailable"
    var pixels: Vector2i = _window_size() if _draft.mode == WINDOWED else _screens[_screen].size
    return _dimensions(preload("res://native_render.gd").scene_extent(pixels))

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
    _text(Vector2(586, 80), "DESKTOP", 14, FIRE, 322, false, true)
    _gradient(Rect2(586, 94, 322, 264), Color("30232a"), Color("191920"))
    _text(Vector2(606, 124), label, 14, FIRE, 282, false, true)
    _text(Vector2(606, 165), desktop, 26, BONE, 282, false, true)
    _text(Vector2(606, 193), rate, 18, BONE, 282)
    _text(Vector2(606, 225), "Windows sets the refresh rate.", 16, STEEL, 282)
    draw_line(Vector2(606, 249), Vector2(888, 249), Color("584148"), 1)
    _text(Vector2(606, 280), "MATCH TARGET    /    AUTO", 14, FIRE, 282, false, true)
    _text(Vector2(606, 319), _scene_size(), 21, BONE, 282, false, true)

func _status() -> String:
    if _pending: return "Waiting for display…"
    if _editing_cap:
        if not _valid_cap(): return "Enter a whole number from 1 to %d, or 0 for Unlimited." % Display.MAX_FPS
        return "1 to %d FPS or 0 for Unlimited. Select Set, then Preview to try the limit." % Display.MAX_FPS
    if not _message.is_empty(): return _message
    if _screen < 0: return "Choose a connected monitor or restore defaults."
    if "preview" not in _actions:
        if _sizes.is_empty(): return "No window size fits. Change the monitor or display mode."
        return "Choose a smaller window size for this monitor."
    if _focus == "fps": return "Type a number or press Enter for a custom limit. Use the arrows or wheel for presets."
    return "Preview your changes. Select Keep to save them."

func _draw() -> void:
    _gradient(Rect2(Vector2.ZERO, size), Color("191920"), INK)
    draw_set_transform(_origin(), 0, Vector2.ONE * _zoom())
    _text(Vector2(52, 50), _heading(), 30, BONE, 856, false, true)
    var hint := "ESC    %s       TAB    Navigate       ENTER    Select       Left / Right or wheel    Adjust" % _button_title("cancel")
    if is_confirming():
        _text(Vector2(52, 172), "Keep these display settings?", 31, BONE, 856, true, true)
        _text(Vector2(52, 232), "Reverting automatically in %d s" % _seconds, 22, FIRE, 856, true, true)
        hint = "ESC    Revert       TAB    Navigate       ENTER    Select"
    elif not _draft.is_empty():
        if _editing_cap: hint = "ESC    Cancel       BACKSPACE    Erase       DELETE    Clear       ENTER    Set"
        _text(Vector2(52, 80), "DISPLAY", 14, FIRE, 506, false, true)
        for i in FIELDS.size():
            _draw_row(FIELDS[i], Rect2(52, 94 + i * 55, 506, 44))
        _draw_details()
        if "preview" not in _actions:
            _button("preview", Rect2(748, 420, 160, 46))
    for action in _actions:
        if action not in FIELDS:
            _button(action, _bounds[action])
    if not is_confirming():
        if _welcome:
            _text(Vector2(52, 378), WELCOME_HINT, 16, BONE, 856)
        var warning := not _valid_cap() if _editing_cap else (not _message.is_empty() or "preview" not in _actions)
        _text(Vector2(52, 398), _status(), 16, FIRE if warning else STEEL, 856)
    draw_line(Vector2(52, 484), Vector2(908, 484), Color("4a3836"), 1)
    draw_line(Vector2(52, 484), Vector2(133, 484), RED, 3)
    _text(Vector2(52, 516), hint, 15, STEEL, 856)
