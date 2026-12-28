# SPDX-License-Identifier: GPL-2.0-or-later
extends "res://front.gd"

# Main thread. The host owns validation, persistence and device changes.
# A policy result describes a request. Only host readback can confirm a preset.
signal back()
signal apply(values: Dictionary)

const MODES := ["off", "sr", "rr"]
const NAMES := {"off": "Off", "sr": "Super Resolution", "rr": "Ray Reconstruction"}
const TARGETS := ["1440p", "4k"]
const OUTPUTS := {"1440p": Vector2i(2560, 1440), "4k": Vector2i(3840, 2160)}
const INPUT := Vector2i(1280, 720)
const ROWS := ["mode", "target", "model", "letter"]
const TITLES := {"mode": "DLSS", "target": "Scaling target", "model": "DLSS Model",
        "letter": "Preset", "back": "Cancel", "apply": "Apply"}

var _saved: Dictionary = {}
var _draft: Dictionary = {}
var _context: Dictionary = {}
var _evaluate: Callable
var _result: Dictionary = {}
var _choices := PackedStringArray()
var _message := ""
var _pending := false
var _writable := true

func _init() -> void:
    _begin(Page.HOME)

func show_dlss(values: Dictionary, context: Dictionary, evaluate: Callable, message: String = "",
        writable := true) -> void:
    _writable = writable
    _saved = values.duplicate()
    _draft = _saved.duplicate()
    _context = context.duplicate(true)
    _evaluate = evaluate
    _message = message
    _pending = false
    _layout("mode")

# Replace a complete runtime snapshot without discarding unsaved preferences.
func refresh_context(context: Dictionary) -> void:
    if _pending or _draft.is_empty(): return
    _context = context.duplicate(true)
    _layout(_focus)

# Retain the last accepted snapshot when persistence rejects an edit.
func save_failed(message: String) -> void:
    _pending = false
    _message = message
    _layout("apply")

func _available() -> bool:
    if not _evaluate.is_valid() or not _context.get(_draft.mode + "_available", false):
        return false
    var runtime: Variant = _context.get(_draft.mode + "_runtime")
    if not runtime is String or runtime.is_empty(): return false
    var key: String = _draft.mode + "_targets"
    return not _context.has(key) or _context[key].has(_draft.target)

# Actual player readback belongs to a single feature and pair of extents.
# The menu may preview other targets. Do not reuse the previous letter.
func _matches_live() -> bool:
    return (_available() and _context.get("active_feature", "") == _draft.mode
            and _context.get("active_input", Vector2i.ZERO) == INPUT
            and _context.get("active_output", Vector2i.ZERO) == OUTPUTS[_draft.target])

func _layout(focus: String) -> void:
    _begin(Page.HOME)
    _result = {}
    _choices = PackedStringArray()
    _add("mode", 52, 94, 448, 44)
    var feature: String = _draft.mode
    if feature != "off":
        _add("target", 52, 149, 448, 44)
        var manual: bool = _draft[feature + "_manual"]
        var version: Variant = _context.get(feature + "_runtime")
        var runtime: String = version if version is String else ""
        var supported: PackedStringArray = _context.get(feature + "_supported", PackedStringArray())
        var effective := ""
        if _context.has(feature + "_targets"):
            var targets: Dictionary = _context[feature + "_targets"]
            supported = targets.get(_draft.target, PackedStringArray())
        var unchanged: bool = (_draft.mode == _saved.mode and _draft.target == _saved.target
                and manual == _saved[feature + "_manual"]
                and (not manual or _draft[feature + "_preferred"] == _saved[feature + "_preferred"]))
        # A saved choice may not have reached the provider yet. Require the
        # active request as well as a matching feature and pair of dimensions.
        if (unchanged and _matches_live() and _context.get("active_manual") == manual
                and (not manual or _context.get("active_preferred") == _draft[feature + "_preferred"])):
            effective = _context.get(feature + "_effective", "")
        if _evaluate.is_valid():
            _result = _evaluate.call(feature, _context.get("gpu", ""), INPUT, OUTPUTS[_draft.target],
                    runtime, supported if _available() else PackedStringArray(), manual,
                    _draft[feature + "_preferred"], effective)
            if _available():
                _choices = _result.choices
        if not _choices.is_empty() or manual:
            _add("model", 52, 204, 448, 44)
        if manual and not _choices.is_empty():
            _add("letter", 52, 259, 448, 44)
    _add("back", 576, 420, 160, 46)
    if _writable: _add("apply", 748, 420, 160, 46)
    _focus = focus if focus in _actions else "target"

func _change(row: String, step: int) -> void:
    var preferred: String = _draft.mode + "_preferred"
    var manual: String = _draft.mode + "_manual"
    match row:
        "mode": _draft.mode = MODES[posmod(MODES.find(_draft.mode) + step, MODES.size())]
        "target": _draft.target = TARGETS[posmod(TARGETS.find(_draft.target) + step, TARGETS.size())]
        "model":
            _draft[manual] = not _draft[manual]
            if _draft[manual] and _draft[preferred].is_empty():
                _draft[preferred] = _result.requested if _result.requested in _choices else _choices[0]
        "letter":
            var index := _choices.find(_draft[preferred])
            if index < 0 and step < 0: index = 0
            _draft[preferred] = _choices[posmod(index + step, _choices.size())]
    if _writable: _message = ""
    _layout(row)

func _activate(action: String) -> void:
    if _pending or action not in _actions: return
    if action in ROWS:
        _change(action, 1)
        return
    _pending = true
    _release()
    if action == "apply": apply.emit(_draft.duplicate())
    else: back.emit()

func _input(event: InputEvent) -> void:
    if not is_visible_in_tree() or not event is InputEventKey or not event.pressed:
        return
    if event.alt_pressed or event.ctrl_pressed or event.meta_pressed:
        return
    var key: Key = event.keycode
    if key not in [KEY_ESCAPE, KEY_ENTER, KEY_KP_ENTER, KEY_SPACE, KEY_TAB,
            KEY_UP, KEY_DOWN, KEY_LEFT, KEY_RIGHT]:
        return
    get_viewport().set_input_as_handled()
    if _pending or _actions.is_empty() or event.echo: return
    _release()
    if key == KEY_ESCAPE:
        _activate("back")
    elif key in [KEY_ENTER, KEY_KP_ENTER, KEY_SPACE]:
        _activate(_focus)
    elif key in [KEY_LEFT, KEY_RIGHT] and _focus in ROWS:
        _change(_focus, -1 if key == KEY_LEFT else 1)
    else:
        var reverse: bool = key in [KEY_UP, KEY_LEFT] or (key == KEY_TAB and event.shift_pressed)
        _focus = _actions[posmod(_actions.find(_focus) + (-1 if reverse else 1), _actions.size())]

func _gui_input(event: InputEvent) -> void:
    if _pending or not event is InputEventMouse: return
    var point: Vector2 = (event.position - _origin()) / _zoom()
    var row := ""
    var hit := ""
    var step := 1
    for action in _actions:
        var box := _bounds[action]
        if not box.has_point(point): continue
        row = action
        hit = row
        if row in ROWS:
            if point.x >= box.end.x - 308 and point.x < box.end.x - 264: step = -1
            hit += "-" if step < 0 else "+"
        break
    mouse_default_cursor_shape = CURSOR_ARROW if hit.is_empty() else CURSOR_POINTING_HAND
    if event is InputEventMouseMotion and not row.is_empty() and _focus != row:
        _focus = row
        queue_redraw()
    if not event is InputEventMouseButton: return
    if event.button_index == MOUSE_BUTTON_LEFT:
        if event.pressed:
            _held = "" if event.double_click and row not in ROWS else hit
            queue_redraw()
            return
        var accepted := not hit.is_empty() and _held == hit
        _release()
        if accepted:
            if row in ROWS: _change(row, step)
            else: _activate(row)
    elif event.pressed and row in ROWS and event.button_index in [
            MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN]:
        _change(row, 1 if event.button_index == MOUSE_BUTTON_WHEEL_UP else -1)

func _value(row: String) -> String:
    match row:
        "mode": return NAMES[_draft.mode]
        "target": return "1440p Performance" if _draft.target == "1440p" else "4K Ultra Performance"
        "model": return "Manual" if _draft[_draft.mode + "_manual"] else "Auto (recommended)"
        "letter":
            var preferred: String = _draft[_draft.mode + "_preferred"]
            if preferred.is_empty(): return "Choose a preset"
            return preferred if preferred in _choices else preferred + " (unavailable)"
    return ""

func _draw_row(row: String, y: int) -> void:
    var box := Rect2(52, y, 448, 44)
    var enabled := row in _actions
    var focused := row == _focus
    draw_rect(box, Color("35333a") if focused else Color("202129"))
    _text(Vector2(66, y + 28), TITLES[row], 16, BONE if enabled else STEEL, 124)
    _text(Vector2(236, y + 28), _value(row), 17, FIRE if enabled else STEEL, 220, true, true)
    if enabled:
        for side in [-1, 1]:
            var center := Vector2(346 + 132 * side, y + 22)
            var held := _held == row + ("-" if side < 0 else "+")
            draw_rect(Rect2(center - Vector2(22, 22), Vector2(44, 44)), INK if held else Color("30313a"))
            var point := center + Vector2(side * 4, 0)
            draw_polyline(PackedVector2Array([center + Vector2(-4 * side, -7), point,
                    center + Vector2(-4 * side, 7)]), FIRE if held else BONE, 2, true)
    if focused:
        draw_rect(box, BONE, false, 2)
        draw_line(box.position, box.position + Vector2(0, 44), FIRE, 4)

func _draw_button(action: String) -> void:
    var box := _bounds[action]
    var primary := action == "apply"
    var focused := _focus == action
    var top := FIRE if primary else Color("35333a")
    var bottom := Color("f25224") if primary else Color("18191e")
    _gradient(box, bottom if _held == action else top, bottom)
    draw_rect(box, BONE if focused else Color("585961"), false, 2 if focused else 1)
    _text(Vector2(box.position.x, box.get_center().y + 6), TITLES[action], 17,
            INK if primary else BONE, box.size.x, true, true)

func _status() -> String:
    if not _message.is_empty(): return _message
    if _draft.mode == "off": return "Path tracing uses native spatial and temporal denoising."
    if _draft.mode == "rr": return "Ray Reconstruction denoises and upscales in one pass."
    return "Super Resolution upscales the image after native denoising."

func _description() -> String:
    var preferred: String = _draft[_draft.mode + "_preferred"]
    if _draft[_draft.mode + "_manual"] and preferred in _choices:
        return _result.descriptions.get(preferred, "")
    return ""

func _draw_details() -> void:
    _gradient(Rect2(520, 94, 388, 282), Color("30232a"), Color("191920"))
    if _draft.mode == "off":
        _text(Vector2(536, 128), "Native denoising", 21, BONE, 356, false, true)
        draw_multiline_string(ThemeDB.fallback_font, Vector2(536, 165),
                "Choose Super Resolution or Ray Reconstruction to set a scaling target and review model options.",
                HORIZONTAL_ALIGNMENT_LEFT, 356, 16, 4, STEEL)
        return
    var available := _available()
    var requested: String = _result.get("requested", "")
    if requested.is_empty(): requested = "Runtime default" if available else "None"
    var effective: String = _result.get("effective", "unconfirmed")
    _text(Vector2(536, 126), "Preset request" if available else "Unavailable", 20, FIRE, 356, false, true)
    _text(Vector2(536, 155), "Requested", 16, STEEL, 104)
    _text(Vector2(640, 155), requested, 16, BONE, 252)
    _text(Vector2(536, 180), "Effective", 16, STEEL, 104)
    _text(Vector2(640, 180), effective, 16, BONE, 252)
    draw_line(Vector2(536, 198), Vector2(892, 198), Color("584148"), 1)
    draw_multiline_string(ThemeDB.fallback_font, Vector2(536, 223),
            _result.get("reason", "No model information is available."),
            HORIZONTAL_ALIGNMENT_LEFT, 356, 15, 4, BONE)
    draw_multiline_string(ThemeDB.fallback_font, Vector2(536, 310), _description(),
            HORIZONTAL_ALIGNMENT_LEFT, 356, 15, 3, STEEL)

func _draw() -> void:
    _gradient(Rect2(Vector2.ZERO, size), Color("191920"), INK)
    draw_set_transform(_origin(), 0, Vector2.ONE * _zoom())
    _text(Vector2(52, 50), "SETUP    /    DLSS", 30, BONE, 856, false, true)
    if _draft.is_empty(): return
    _text(Vector2(52, 80), "PREFERENCES", 14, FIRE, 448, false, true)
    _text(Vector2(520, 80), "PATH TRACING", 14, FIRE, 388, false, true)
    _draw_row("mode", 94)
    if _draft.mode != "off":
        _draw_row("target", 149)
        _draw_row("model", 204)
        if _draft[_draft.mode + "_manual"]: _draw_row("letter", 259)
        var output: Vector2i = OUTPUTS[_draft.target]
        _text(Vector2(52, 338), "Target    1280 × 720 → %d × %d" % [output.x, output.y], 17, BONE, 448)
        var detail := "Active render and display sizes verified." if _matches_live() else "Preview only. Active scale unconfirmed."
        _text(Vector2(52, 363), detail, 16, STEEL, 448)
    _draw_details()
    _text(Vector2(52, 400), _status(), 16, BONE, 856)
    if _writable and _draft.mode != "off" and not _available():
        _text(Vector2(52, 448), "DLSS unavailable. Apply saves preferences only.", 16, FIRE, 512)
    _draw_button("back")
    if _writable: _draw_button("apply")
    draw_line(Vector2(52, 484), Vector2(908, 484), Color("4a3836"), 1)
    draw_line(Vector2(52, 484), Vector2(133, 484), RED, 3)
    _text(Vector2(52, 516), "ESC    Cancel       TAB    Navigate       ENTER    Select       Left / Right or wheel    Adjust",
            15, STEEL, 856)
