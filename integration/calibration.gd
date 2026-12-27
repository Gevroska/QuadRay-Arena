# SPDX-License-Identifier: GPL-2.0-or-later
extends "res://front.gd"

# Main thread only. The host owns visibility and commits settings in Setup.
# This page owns mouse capture only between Start and a reset or tree exit.
signal back()
signal accept(values: Dictionary)

const Preferences := preload("res://preferences.gd")
const Bindings := preload("res://bindings.gd")
const ATTACK := 8
const FIELD := Rect2(52, 124, 490, 198)
const TARGETS := [Vector2(132, -42), Vector2(-146, 50), Vector2(-45, -58),
        Vector2(164, 40), Vector2(-176, -24), Vector2(28, 12)]
const RADIUS := 17.0
const MINT := Color("78ebce")

var _welcome := false
var _draft: Dictionary = {}
var _bindings := Bindings.new()
var _labels: Array[String] = []
var _pressed: Dictionary[int, bool] = {}
var _running := false
var _pending := false
var _start_click := false
var _aim := Vector2.ZERO
var _shots := 0
var _hits := 0
var _result := ""

func _init() -> void:
    _begin(Page.HOME)

func show_calibration(mode: String, values: Dictionary, keys: Array, welcome: bool) -> void:
    _reset_input()
    _begin(Page.HOME)
    _pending = false
    _welcome = welcome
    _profile = mode if mode in PROFILES else ""
    _draft = {}
    _labels.clear()
    _reset_range()
    if _profile.is_empty() or not Preferences.valid(values) or not _bindings.configure(keys):
        _add("cancel", 726, 420, 182, 46)
        _focus = "cancel"
        return
    _draft = values.duplicate()
    for i in ATTACK:
        var names := PackedStringArray()
        for slot in [2 * i, 2 * i + 1]:
            if keys[slot] != 0:
                names.append(Bindings.label(keys[slot]))
        _labels.append("Unbound" if names.is_empty() else " / ".join(names))
    _add("start", 52, 420, 490, 46)
    _add("slower", 178, 365, 40, 40)
    _add("faster", 286, 365, 40, 40)
    _add("invert", 342, 365, 200, 40)
    _add("cancel", 574, 420, 152, 46)
    _add("accept", 738, 420, 170, 46)
    _focus = "start"

func _reset_range() -> void:
    _aim = Vector2.ZERO
    _shots = 0
    _hits = 0
    _result = ""

# front.gd calls this on visibility changes and window focus loss. A hidden
# page must never release the mouse from a subsequent match.
func _reset_input() -> void:
    if _running:
        _running = false
        Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
    _start_click = false
    _bindings.reset()
    _pressed.clear()
    mouse_default_cursor_shape = CURSOR_ARROW
    _release()

func _exit_tree() -> void:
    _reset_input()

func _adjust(step: int) -> void:
    var limits: Array = Preferences.LIMITS.sensitivity
    _draft.sensitivity = clampi(_draft.sensitivity + step, limits[0], limits[1])
    queue_redraw()

func _activate(action: String) -> void:
    if _pending or _running or action not in _actions:
        return
    _release()
    match action:
        "start":
            _reset_range()
            _running = true
            Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
        "slower", "faster":
            _adjust(-1 if action == "slower" else 1)
        "invert":
            _draft.invert = 1 - _draft.invert
        "cancel":
            _pending = true
            back.emit()
        "accept":
            if Preferences.valid(_draft):
                _pending = true
                accept.emit(_draft.duplicate())

func _target() -> Vector2:
    return TARGETS[_hits % TARGETS.size()]

func _exercise(event: InputEvent) -> void:
    if event is InputEventMouseMotion:
        # A flat preview with ten design pixels per degree of base mouse
        # rotation. No projection, movement simulation or engine commands.
        var motion: Vector2 = event.screen_relative
        if not motion.is_finite():
            return
        if _draft.invert:
            motion.y = -motion.y
        var edge := FIELD.size * 0.5 - Vector2(14, 14)
        _aim = (_aim + motion * (0.022 * _draft.sensitivity)).clamp(-edge, edge)
        queue_redraw()
        return
    if event is InputEventMouseButton and event.pressed and _start_click:
        _start_click = false
        if event.double_click and event.button_index == MOUSE_BUTTON_LEFT:
            return
    for change: Vector2i in _bindings.route(event):
        if change.x > ATTACK:
            continue
        if change.y == 0:
            _pressed.erase(change.x)
        else:
            _pressed[change.x] = true
            if change.x == ATTACK:
                _shots += 1
                _result = "MISS"
                if _aim.distance_to(_target()) <= RADIUS:
                    _hits += 1
                    _result = "HIT"
        queue_redraw()

func _input(event: InputEvent) -> void:
    if not is_visible_in_tree() or _actions.is_empty():
        return
    if not event is InputEventKey and not ((_running or _pending) and event is InputEventMouse):
        return
    get_viewport().set_input_as_handled()
    if _pending or event.is_echo():
        return
    if event is InputEventKey and event.pressed and (
            event.keycode == KEY_ESCAPE or event.physical_keycode == KEY_ESCAPE):
        if _running:
            _reset_input()
        else:
            _activate("cancel")
        return
    if _running:
        _exercise(event)
        return
    if not event is InputEventKey or not event.pressed or event.alt_pressed or event.ctrl_pressed or event.meta_pressed:
        return
    _release()
    match event.keycode:
        KEY_ENTER, KEY_KP_ENTER, KEY_SPACE:
            _activate(_focus)
        KEY_LEFT, KEY_RIGHT:
            if not _draft.is_empty():
                var step := 10 if event.shift_pressed else 1
                _adjust(-step if event.keycode == KEY_LEFT else step)
        KEY_TAB, KEY_UP, KEY_DOWN:
            var reverse: bool = event.keycode == KEY_UP or (event.keycode == KEY_TAB and event.shift_pressed)
            _focus = _actions[posmod(_actions.find(_focus) + (-1 if reverse else 1), _actions.size())]

func _gui_input(event: InputEvent) -> void:
    if _pending or _running or not event is InputEventMouse:
        return
    if event is InputEventMouseButton and event.double_click and event.pressed:
        _release()
        return
    super._gui_input(event)
    if _running:
        _start_click = true

func _button(action: String, title: String, primary := false) -> void:
    var box := _bounds[action]
    var focused := action == _focus and not _running
    var high := FIRE if primary else Color("35333a")
    var low := Color("f25224") if primary else Color("18191e")
    _gradient(box, low if action == _held else high, low)
    draw_rect(box, BONE if focused else Color("585961"), false, 2 if focused else 1)
    _text(Vector2(box.position.x, box.get_center().y + 6), title, 17,
            INK if primary else BONE, box.size.x, true, true)

func _draw_range() -> void:
    var center := FIELD.get_center()
    _gradient(FIELD, Color("101018"), Color("282029"))
    for i in range(-7, 8):
        var x := center.x + i * 32
        draw_line(Vector2(x, FIELD.position.y), Vector2(x, FIELD.end.y), Color("362f39"))
    for i in range(-3, 4):
        var y := center.y + i * 32
        draw_line(Vector2(FIELD.position.x, y), Vector2(FIELD.end.x, y), Color("362f39"))
    draw_rect(FIELD, MINT if _running else Color("585961"), false)
    var bull := center + _target()
    draw_circle(bull, RADIUS, Color("9c2c21"))
    draw_circle(bull, RADIUS, FIRE, false, 2, true)
    draw_circle(bull, 8, INK, true, -1, true)
    draw_circle(bull, 4, FIRE, true, -1, true)
    var cursor := center + _aim
    for i in 4:
        var axis := Vector2.from_angle(i * TAU / 4.0)
        draw_line(cursor + axis * 4, cursor + axis * 13, INK, 4)
        draw_line(cursor + axis * 4, cursor + axis * 13, MINT, 2)
    draw_circle(cursor, 1.5, BONE)
    _text(Vector2(52, 110), "TARGET PRACTICE", 15, FIRE, 178, false, true)
    _text(Vector2(246, 110), _result, 15, MINT if _result == "HIT" else FIRE, 72, true, true)
    _text(Vector2(342, 110), "%d HITS     /     %d SHOTS" % [_hits, _shots], 15, BONE, 200, true, true)
    var tip := "Aim at the orange ring and fire. Try moving, too."
    if _labels[ATTACK - 1] == "Unbound":
        tip = "Bind Attack in Setup > Controls to try firing."
    _text(Vector2(52, 346), tip, 16, STEEL, 490)

func _draw_mappings() -> void:
    _text(Vector2(574, 110), "CONTROLS    /    US KEY POSITIONS", 15, FIRE, 334, false, true)
    for i in _labels.size():
        var row := Rect2(574, 124 + i * 35, 334, 32)
        var active := _pressed.has(i + 1)
        draw_rect(row, Color("19443f") if active else Color("202129"))
        if active:
            draw_line(row.position, row.position + Vector2(0, 32), MINT, 4)
        _text(row.position + Vector2(12, 22), Bindings.title(i + 1), 16, BONE, 120)
        _text(row.position + Vector2(132, 22), _labels[i], 15, MINT if active else FIRE, 200, true, true)

func _draw() -> void:
    _gradient(Rect2(Vector2.ZERO, size), Color("191920"), INK)
    draw_set_transform(_origin(), 0, Vector2.ONE * _zoom())
    _text(Vector2(52, 48), "WELCOME TO QUADRAY" if _welcome else "INPUT CALIBRATION",
            29, BONE, 490, false, true)
    _text(Vector2(574, 45), _profile.to_upper() + "    /    MOUSE & KEYS", 18, FIRE, 334, false, true)
    if _actions.is_empty():
        return
    var cancel := "Skip to menu" if _welcome else "Cancel"
    if _draft.is_empty():
        _text(Vector2(52, 116), "Settings or controls unavailable. Check your profile in Setup.", 17, BONE, 856)
        _button("cancel", cancel)
        return
    var intro := "Test your settings here. Use Apply in Setup to save changes."
    if _welcome:
        intro = "Try your controls here. Choose Free in the menu to play without a separate installation."
    _text(Vector2(52, 76), intro, 16, STEEL, 856)
    _draw_range()
    _draw_mappings()
    _text(Vector2(52, 391), "Sensitivity", 17, BONE, 120, false, true)
    _text(Vector2(218, 391), "%.1f" % (_draft.sensitivity / 10.0), 17, FIRE, 68, true, true)
    _button("slower", "−")
    _button("faster", "+")
    _button("invert", "Invert Y     " + ("On" if _draft.invert else "Off"))
    if _running:
        _text(Vector2(52, 451), "ESC    Release mouse to adjust settings", 20, MINT, 856, true, true)
    else:
        _button("start", "Start test    /    Capture mouse", true)
        _button("cancel", cancel)
        _button("accept", "Review setup" if _welcome else "Use in Setup")
    draw_line(Vector2(52, 484), Vector2(908, 484), Color("4a3836"), 1)
    draw_line(Vector2(52, 484), Vector2(133, 484), RED, 3)
    var hint := "TAB   Navigate     ENTER   Select     Left / Right   Sensitivity     SHIFT   ×10     ESC   " + cancel
    if _running:
        hint = "Use your mapped keys and mouse buttons. Held controls light up on the right."
    _text(Vector2(52, 516), hint, 15, STEEL, 856)
