# SPDX-License-Identifier: GPL-2.0-or-later
extends "res://front.gd"

# Main thread only. The host owns visibility, storage and match startup.
# Replace the draft on entry. Give the host a separate snapshot on Apply.
signal back()
signal controls_requested()
signal console_requested()
signal calibration_requested()
signal video_requested()
signal audio_requested()
signal apply(values: Dictionary)

const Preferences := preload("res://preferences.gd")
const LEFT := ["sensitivity", "invert", "fov", "zoom_fov", "zoom_sensitivity",
        "autoswitch", "weapon", "reduce_bob"]
const RIGHT := ["crosshair", "crosshair_size", "simple_items", "marks", "fps", "hud", "volume"]
const HUD_LEFT := ["crosshair_style", "health_color", "target_names", "timer", "rewards",
        "attacker", "ammo_warning"]
const HUD_RIGHT := ["team_overlay", "friend_marks", "lagometer", "reduce_gore", "hide_brass",
        "rail_core", "rail_rings"]
const OVERLAYS := ["Off", "Top right", "Bottom right", "Bottom left"]
const RAIL_NAMES := ["Blue", "Green", "Cyan", "Red", "Magenta", "Yellow", "White"]
const RAIL_COLORS := [Color.BLUE, Color.GREEN, Color.CYAN, Color.RED, Color.MAGENTA,
        Color.YELLOW, Color.WHITE]
const TITLES := {
    "sensitivity": "Mouse sensitivity", "invert": "Invert mouse Y",
    "fov": "Field of view", "zoom_fov": "Zoom field of view",
    "zoom_sensitivity": "Zoom sensitivity",
    "autoswitch": "Switch on weapon pickup", "weapon": "Show weapon",
    "reduce_bob": "Reduce bob (pitch and roll)", "crosshair": "Show crosshair",
    "crosshair_size": "Crosshair size", "simple_items": "Simple item icons",
    "marks": "Impact marks", "fps": "Show frame rate", "volume": "Effects volume",
    "hud": "HUD & effects", "done": "Done", "console": "Console",
    "crosshair_style": "Crosshair style", "health_color": "Color crosshair by health",
    "target_names": "Show target names", "timer": "Match timer", "rewards": "Show rewards",
    "attacker": "Show last attacker", "ammo_warning": "Low ammo warning",
    "team_overlay": "Team overlay", "friend_marks": "Mark teammates", "lagometer": "Lagometer",
    "reduce_gore": "Reduce gore", "hide_brass": "Hide shell casings",
    "rail_core": "Railgun core", "rail_rings": "Railgun rings", "hud_scale": "HUD scale",
    "controls": "Controls", "calibrate": "Calibrate", "video": "Video", "audio": "Audio", "defaults": "Restore defaults", "cancel": "Cancel", "apply": "Apply",
}

var _draft: Dictionary = {}
var _hud := false
var _first_click := true
var _player_name := ""
var _pending := false
var _error := ""

func _init() -> void:
    _begin(Page.HOME)

func show_setup(mode: String, player_name: String, values: Dictionary) -> void:
    _pending = false
    _profile = mode if mode in PROFILES else ""
    _player_name = player_name if player_name.length() <= 22 else player_name.left(21) + "…"
    _draft = {}
    _error = ""
    if _profile.is_empty() or not Preferences.valid(values):
        _error = "Settings unavailable. Return to the menu and try again."
    else:
        _draft = values.duplicate()
    _layout(false, LEFT[0])

# Switching pages replaces only the input targets. Both pages edit one draft.
func _layout(hud: bool, focus: String) -> void:
    _begin(Page.HOME)
    _hud = hud
    _first_click = true
    if _draft.is_empty():
        _add("cancel", 748, 420, 160, 46)
        _focus = "cancel"
        return
    _focus = focus
    var left := HUD_LEFT if hud else LEFT
    var right := HUD_RIGHT if hud else RIGHT
    var row_step := 42 if hud else 40
    for i in left.size():
        _add(left[i], 52, 94 + i * row_step, 414, 36)
    for i in right.size():
        _add(right[i], 494, 94 + i * row_step, 414, 36)
    if hud:
        _add("hud_scale", 52, 425, 414, 36)
        _add("done", 748, 420, 160, 46)
        return
    _add("defaults", 52, 420, 178, 46)
    _add("controls", 240, 420, 106, 46)
    _add("video", 356, 420, 88, 46)
    _add("calibrate", 454, 420, 112, 46)
    _add("audio", 576, 420, 88, 46)
    _add("cancel", 674, 420, 110, 46)
    _add("apply", 794, 420, 114, 46)
    _add("console", 784, 16, 124, 44)

func accept_console(values: Dictionary) -> void:
    if _pending or _hud or not Preferences.valid(_draft) or not Preferences.valid(values): return
    _draft = values.duplicate()
    _error = ""
    _layout(false, "console")

# Independent banks stay accessible if this player's setup is unreadable.
func allow_controls() -> void:
    if _draft.is_empty() and _actions == ["cancel"]:
        _add("controls", 258, 420, 160, 46)
        _add("audio", 430, 420, 140, 46)
        _add("video", 582, 420, 140, 46)
        queue_redraw()

func calibration_draft() -> Dictionary:
    return {} if _pending else _draft.duplicate()

# Only the two aim fields belong to the exercise. Setup still owns Apply.
func accept_calibration(values: Dictionary) -> void:
    if _pending or not Preferences.valid(_draft) or not Preferences.valid(values): return
    _draft.sensitivity = values.sensitivity
    _draft.invert = values.invert
    queue_redraw()

func show_error(message: String) -> void:
    _pending = false
    _error = message
    _release()

func _toggle(field: String) -> bool:
    return Preferences.LIMITS[field][1] == 1

func _display_value(field: String) -> String:
    var value: int = _draft[field]
    match field:
        "sensitivity": return "%.1f" % (value / 10.0)
        "zoom_fov": return "%.1f°" % (value / 10.0)
        "fov": return "%d°" % value
        "volume", "hud_scale", "zoom_sensitivity": return "%d%%" % value
        "crosshair_size": return str(value)
        "crosshair_style": return "Mode default" if value == 0 else str(value)
        "team_overlay": return OVERLAYS[value]
        "rail_core", "rail_rings": return RAIL_NAMES[value - 1]
    return "On" if value else "Off"

func _change(field: String, step: int) -> void:
    var bounds: Array = Preferences.LIMITS[field]
    if _toggle(field):
        _draft[field] = 1 - _draft[field]
    else:
        _draft[field] = clampi(_draft[field] + step, bounds[0], bounds[1])
    _error = ""
    queue_redraw()

func _activate(action: String) -> void:
    if _pending or action not in _actions:
        return
    _release()
    match action:
        "hud":
            _layout(true, HUD_LEFT[0])
        "done":
            _layout(false, "hud")
        "cancel":
            back.emit()
        "controls":
            controls_requested.emit()
        "console":
            if action in _actions: console_requested.emit()
        "calibrate":
            calibration_requested.emit()
        "video":
            video_requested.emit()
        "audio":
            audio_requested.emit()
        "defaults":
            _draft = Preferences.DEFAULTS.duplicate()
            _error = ""
        "apply":
            if not Preferences.valid(_draft):
                show_error("Invalid settings. Restore defaults and try again.")
                return
            _pending = true
            _error = ""
            apply.emit(_draft.duplicate())
        _:
            _change(action, 1)

func _input(event: InputEvent) -> void:
    if not is_visible_in_tree() or not event is InputEventKey or not event.pressed:
        return
    if event.alt_pressed or event.ctrl_pressed or event.meta_pressed:
        return
    var key: Key = event.keycode
    if (event.physical_keycode == KEY_QUOTELEFT or key == KEY_QUOTELEFT) and "console" in _actions:
        get_viewport().set_input_as_handled()
        if not event.echo: _activate("console")
        return
    if key not in [KEY_ESCAPE, KEY_ENTER, KEY_KP_ENTER, KEY_SPACE, KEY_TAB,
            KEY_UP, KEY_DOWN, KEY_LEFT, KEY_RIGHT]:
        return
    get_viewport().set_input_as_handled()
    if _pending or _actions.is_empty():
        return
    _release()
    if key == KEY_ESCAPE:
        if not event.echo:
            _activate("done" if _hud else "cancel")
    elif key in [KEY_ENTER, KEY_KP_ENTER, KEY_SPACE]:
        if not event.echo:
            _activate(_focus)
    elif key in [KEY_LEFT, KEY_RIGHT] and _focus in _draft:
        if not event.echo or not _toggle(_focus):
            var step := 10 if event.shift_pressed else 1
            _change(_focus, -step if key == KEY_LEFT else step)
    else:
        var reverse: bool = key in [KEY_UP, KEY_LEFT] or (key == KEY_TAB and event.shift_pressed)
        _focus = _actions[posmod(_actions.find(_focus) + (-1 if reverse else 1), _actions.size())]

func _step_box(field: String, step: int) -> Rect2:
    var box := _bounds[field]
    var width := 218 if _hud else 168
    return Rect2(box.end.x - (width if step < 0 else 36), box.position.y, 36, 36)

func _gui_input(event: InputEvent) -> void:
    if _pending or not event is InputEventMouse:
        return
    var point: Vector2 = (event.position - _origin()) / _zoom()
    var row := ""
    var hit := ""
    var step := 0
    for action in _actions:
        if not _bounds[action].has_point(point):
            continue
        row = action
        if action not in _draft or _toggle(action):
            hit = action
        elif _step_box(action, -1).has_point(point):
            hit = action + "-"
            step = -1
        elif _step_box(action, 1).has_point(point):
            hit = action + "+"
            step = 1
        break
    mouse_default_cursor_shape = CURSOR_ARROW if hit.is_empty() else CURSOR_POINTING_HAND
    if event is InputEventMouseButton and not event.pressed:
        if event.button_index == MOUSE_BUTTON_LEFT:
            var accepted := not hit.is_empty() and _held == hit
            _release()
            if accepted:
                _focus = row
                if step:
                    _change(row, step * (10 if event.shift_pressed else 1))
                else:
                    _activate(row)
        return
    if event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT:
        # A second click must not edit a new page or apply after Done.
        var ignore: bool = event.double_click and (_first_click or row not in _draft)
        _first_click = false
        if ignore:
            _release()
            return
    if not row.is_empty() and _focus != row:
        _focus = row
        queue_redraw()
    if event is InputEventMouseButton:
        if event.button_index == MOUSE_BUTTON_LEFT:
            _held = hit
            queue_redraw()
        elif row in _draft and not _toggle(row) and event.button_index in [
                MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN]:
            _change(row, 1 if event.button_index == MOUSE_BUTTON_WHEEL_UP else -1)

func _button(box: Rect2, action: String, title: String, primary: bool) -> void:
    var high := FIRE if primary else Color("35333a")
    var low := Color("f25224") if primary else Color("18191e")
    _gradient(box, low if _held == action else high, low)
    var focused := _focus == action
    draw_rect(box, BONE if focused else Color("585961"), false, 2 if focused else 1)
    _text(Vector2(box.position.x, box.get_center().y + 6), title, 17,
            INK if primary else BONE, box.size.x, true, true)

func _draw_setting(field: String) -> void:
    var box := _bounds[field]
    var focused := _focus == field
    draw_rect(box, Color("35333a") if focused else Color("202129"))
    var value_box := Rect2(box.end.x - 168, box.position.y, 168, 36)
    var color := FIRE
    if _toggle(field):
        if _draft[field] == 0:
            color = STEEL
        var mark := Rect2(box.end.x - 23, box.position.y + 13, 10, 10)
        draw_rect(mark, color, _draft[field] == 1)
    else:
        var minus := _step_box(field, -1)
        var plus := _step_box(field, 1)
        _button(minus, field + "-", "−", false)
        _button(plus, field + "+", "+", false)
        value_box = Rect2(minus.end.x, box.position.y, plus.position.x - minus.end.x, 36)
        if field in ["rail_core", "rail_rings"]:
            var swatch := Rect2(value_box.position + Vector2(10, 11), Vector2(14, 14))
            draw_rect(swatch, RAIL_COLORS[_draft[field] - 1])
            draw_rect(swatch, STEEL, false, 1)
            value_box.position.x += 24
            value_box.size.x -= 24
    var title_width := 180 if _hud and not _toggle(field) else 230
    _text(box.position + Vector2(12, 24), TITLES[field], 16, BONE, title_width)
    _text(value_box.position + Vector2(0, 24), _display_value(field), 17, color, value_box.size.x, true, true)
    if focused:
        draw_rect(box, BONE, false, 2)
        draw_line(box.position, box.position + Vector2(0, 36), FIRE, 4)

func _draw() -> void:
    _gradient(Rect2(Vector2.ZERO, size), Color("191920"), INK)
    draw_set_transform(_origin(), 0, Vector2.ONE * _zoom())
    _text(Vector2(52, 50), "HUD & EFFECTS" if _hud else "SETUP", 30, BONE, 310, false, true)
    _text(Vector2(376, 47), _profile.to_upper() + "     /     " + _player_name, 18, FIRE, 398 if "console" in _actions else 532, false, true)
    if not _draft.is_empty():
        _text(Vector2(52, 82), "AIM & FEEDBACK" if _hud else "CONTROLS & VIEW", 14, FIRE, 414, false, true)
        _text(Vector2(494, 82), "TEAM & EFFECTS" if _hud else "DISPLAY & AUDIO", 14, FIRE, 414, false, true)
    for action in _actions:
        if action in _draft:
            _draw_setting(action)
        else:
            _button(_bounds[action], action, TITLES[action], action in ["apply", "done"] and not _pending)
    var status := "Saving…" if _pending else "Changes take effect next match."
    if _hud:
        status = "Done keeps your changes in Setup. Choose Apply there to save them."
    elif _focus == "zoom_sensitivity" and not _pending:
        status = "100% keeps the original zoom sensitivity. Normal aiming is unchanged."
    _text(Vector2(52, 500), status if _error.is_empty() else _error, 16,
            STEEL if _error.is_empty() else FIRE, 856)
    draw_line(Vector2(52, 478), Vector2(908, 478), Color("4a3836"), 1)
    draw_line(Vector2(52, 478), Vector2(133, 478), RED, 3)
    var hint := "ESC    %s       TAB    Navigate       ENTER    Select       Left / Right    Adjust       SHIFT    ×10"
    hint = hint % ("Back" if _hud else "Cancel")
    _text(Vector2(52, 525), hint, 15, STEEL, 856)
