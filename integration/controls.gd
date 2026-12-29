# SPDX-License-Identifier: GPL-2.0-or-later
extends "res://front.gd"

# Main thread only. The host owns visibility and storage. Editing and resolving
# conflicts affect only this draft. Apply hands the host a separate snapshot.
signal back()
signal apply(values: Array)

const Bindings := preload("res://bindings.gd")
const ROWS := 8
const TITLES := {
    "defaults": "Restore defaults", "prev": "Previous", "next": "Next",
    "cancel": "Cancel", "apply": "Apply", "keep": "Cancel", "swap": "Swap", "move": "Replace",
}
const CONFLICT_COLUMNS := {"keep": "CURRENT", "swap": "AFTER SWAP", "move": "AFTER REPLACE"}

var _in_match := false
var _draft: Array = []
var _player_name := ""
var _sheet := 0
var _target := -1
var _source := -1
var _modifier := 0
var _modifier_location := 0
var _pending := false
var _error := ""

func _init() -> void:
    _begin(Page.HOME)

func show_controls(mode: String, player_name: String, values: Array, in_match := false) -> void:
    _begin(Page.HOME)
    _in_match = in_match
    _pending = false
    _target = -1
    _source = -1
    _modifier = 0
    _profile = mode if mode in PROFILES else ""
    _player_name = player_name if player_name.length() <= 22 else player_name.left(21) + "…"
    _draft = []
    _error = ""
    if _profile.is_empty() or not Bindings.valid(values):
        _error = "Controls unavailable. Return to Setup and try again."
        _add("cancel", 748, 420, 160, 46)
        _focus = "cancel"
        return
    _draft = values.duplicate()
    _show_sheet(0)

func _sheets() -> int:
    return ceili(_draft.size() / (2.0 * ROWS))

func _show_sheet(index: int) -> void:
    _begin(Page.HOME)
    _sheet = posmod(index, _sheets())
    var first := _sheet * ROWS * 2
    for i in mini(ROWS * 2, _draft.size() - first):
        var x := 304 + (i % 2) * 308
        var y := 94 + (i >> 1) * 36
        _add("set%d" % (first + i), x, y, 222, 30)
        _add("clear%d" % (first + i), x + 228, y, 68, 30)
    _add("defaults", 52, 420, 182, 46)
    _add("prev", 260, 420, 108, 46)
    _add("next", 450, 420, 100, 46)
    _add("cancel", 578, 420, 158, 46)
    _add("apply", 748, 420, 160, 46)
    _focus = "set%d" % first

func _reset_input() -> void:
    _modifier = 0
    if _target >= 0:
        if _source >= 0:
            _show_sheet(_sheet)
        _focus = "set%d" % _target
        _target = -1
        _source = -1
        _error = ""
    _release()

# The host can report a load warning or unlock a failed save for retry.
func show_error(message: String) -> void:
    _reset_input()
    _pending = false
    _error = message

func _capture(event: InputEventWithModifiers) -> void:
    if event.is_echo():
        return
    var value := Bindings.code(event)
    # Alt+Tab may leave the window before Tab arrives. Commit a lone modifier
    # only on its matching release. Visibility and focus loss discard it.
    if event.is_pressed():
        if _modifier != 0 or event.meta_pressed or (event.alt_pressed and value != KEY_ALT) or (
                event.ctrl_pressed and value != KEY_CTRL) or (event.shift_pressed and value != KEY_SHIFT):
            _reset_input()
            return
        if event is InputEventKey:
            if event.keycode == KEY_ESCAPE or event.physical_keycode == KEY_ESCAPE:
                _reset_input()
                return
            if value in [KEY_SHIFT, KEY_CTRL, KEY_ALT]:
                _modifier = value
                _modifier_location = event.location
                _error = ""
                queue_redraw()
                return
        elif event is InputEventMouseButton and event.double_click:
            return
    elif _modifier != 0 and value == _modifier and event is InputEventKey and event.location == _modifier_location:
        _modifier = 0
    else:
        return
    if value == 0:
        _error = _slot_name(_target) + "    Input unavailable. Try another key or mouse button."
        queue_redraw()
        return
    if not Bindings.allowed((_target >> 1) + 1, value):
        _error = _slot_name(_target) + "    Wheel steps are only for weapon selection. Try a key or button."
        queue_redraw()
        return
    var other := _draft.find(value)
    if other < 0 or other == _target:
        _draft[_target] = value
        _reset_input()
        return
    _source = other
    _begin(Page.CONFIRM)
    # The reverse assignment may put a weapon wheel step on a held action.
    var can_swap: bool = _draft[_target] != 0 and Bindings.allowed((_source >> 1) + 1, _draft[_target])
    _add("keep", 380 if can_swap else 560, 316, 168, 46)
    if can_swap:
        _add("swap", 560, 316, 168, 46)
    _add("move", 740, 316, 168, 46)
    _focus = "keep"

func _conflict_preview(action: String) -> Array:
    var result := _draft.duplicate()
    if action != "keep":
        result[_target] = _draft[_source]
        result[_source] = _draft[_target] if action == "swap" else 0
    return result

func _activate(action: String) -> void:
    if _pending or action not in _actions or (_target >= 0 and _source < 0):
        return
    _release()
    _error = ""
    match action:
        "cancel":
            back.emit()
        "prev", "next":
            _show_sheet(_sheet + (-1 if action == "prev" else 1))
            _focus = action
        "keep", "swap", "move":
            _draft = _conflict_preview(action)
            _reset_input()
        "defaults":
            _draft = Bindings.defaults()
        "apply":
            if not Bindings.valid(_draft):
                show_error("Invalid controls. Restore defaults and try again.")
                return
            _pending = true
            apply.emit(_draft.duplicate())
        _:
            if action.begins_with("set"):
                _target = action.trim_prefix("set").to_int()
                mouse_default_cursor_shape = CURSOR_ARROW
            else:
                _draft[action.trim_prefix("clear").to_int()] = 0

func _input(event: InputEvent) -> void:
    if not is_visible_in_tree() or _actions.is_empty() or _pending:
        return
    if _target >= 0 and _source < 0:
        # Capture before GUI dispatch. A click over Apply must only bind the button.
        if event is InputEventKey or event is InputEventMouseButton:
            get_viewport().set_input_as_handled()
            _capture(event)
        return
    if not event is InputEventKey or not event.pressed:
        return
    if event.alt_pressed or event.ctrl_pressed or event.meta_pressed:
        return
    var key: Key = event.keycode
    if key not in [KEY_ESCAPE, KEY_ENTER, KEY_KP_ENTER, KEY_SPACE, KEY_TAB, KEY_UP,
            KEY_DOWN, KEY_LEFT, KEY_RIGHT, KEY_PAGEUP, KEY_PAGEDOWN, KEY_DELETE, KEY_BACKSPACE]:
        return
    get_viewport().set_input_as_handled()
    _release()
    if event.echo:
        return
    match key:
        KEY_ESCAPE:
            _activate("keep" if is_confirming() else "cancel")
        KEY_ENTER, KEY_KP_ENTER, KEY_SPACE:
            _activate(_focus)
        KEY_DELETE, KEY_BACKSPACE:
            if _focus.begins_with("set"):
                _activate("clear" + _focus.trim_prefix("set"))
            elif _focus.begins_with("clear"):
                _activate(_focus)
        KEY_PAGEUP, KEY_PAGEDOWN:
            if "next" in _actions:
                _show_sheet(_sheet + (-1 if key == KEY_PAGEUP else 1))
        KEY_UP, KEY_DOWN:
            _move_row(-1 if key == KEY_UP else 1)
        KEY_TAB, KEY_LEFT, KEY_RIGHT:
            var reverse: bool = key == KEY_LEFT or (key == KEY_TAB and event.shift_pressed)
            _focus = _actions[posmod(_actions.find(_focus) + (-1 if reverse else 1), _actions.size())]

func _gui_input(event: InputEvent) -> void:
    if _pending or (_target >= 0 and _source < 0):
        return
    if event is InputEventMouseButton and event.double_click:
        _release()
        return
    super._gui_input(event)

func _button(action: String, title: String, primary := false) -> void:
    var box := _bounds[action]
    var high := FIRE if primary else Color("35333a")
    var low := Color("f25224") if primary else Color("18191e")
    _gradient(box, low if _held == action else high, low)
    var focused := _focus == action
    draw_rect(box, BONE if focused else Color("585961"), false, 2 if focused else 1)
    _text(Vector2(box.position.x, box.get_center().y + 6), title, 16,
            INK if primary else BONE, box.size.x, true, true)

func _slot_name(slot: int) -> String:
    return Bindings.title((slot >> 1) + 1) + ("  /  Primary" if slot % 2 == 0 else "  /  Alternate")

func _binding_prompt(slot: int) -> String:
    var action := "Press a key or click a mouse button."
    if Bindings.allowed((slot >> 1) + 1, -MOUSE_BUTTON_WHEEL_UP):
        action = "Press a key, click a mouse button or scroll the wheel."
    if _modifier != 0:
        action = "Release " + Bindings.label(_modifier) + " to bind it."
    return _slot_name(slot) + "    " + action

func _draw_conflict() -> void:
    var question := "Assign %s to %s?" % [Bindings.label(_draft[_source]), _slot_name(_target)]
    _text(Vector2(52, 126), question, 24, FIRE, 856, true, true)
    _text(Vector2(52, 188), "ACTION  /  SLOT", 14, FIRE, 320, false, true)
    _text(Vector2(52, 232), _slot_name(_target), 18, BONE, 320, false, true)
    _text(Vector2(52, 272), _slot_name(_source), 18, BONE, 320)
    for action in _actions:
        var box := _bounds[action]
        var preview := _conflict_preview(action)
        var x := box.position.x
        _text(Vector2(x, 188), CONFLICT_COLUMNS[action], 14, FIRE, box.size.x, true, true)
        _text(Vector2(x, 232), Bindings.label(preview[_target]), 18, BONE, box.size.x, true, true)
        _text(Vector2(x, 272), Bindings.label(preview[_source]), 18, BONE, box.size.x, true)
    if "swap" not in _actions:
        var reason := "This slot is unbound, so there is no key to swap."
        if _draft[_target] != 0:
            reason = "Cannot swap. Wheel steps are only for weapon selection."
        _text(Vector2(52, 406), reason, 16, STEEL, 856, true)

func _draw() -> void:
    _gradient(Rect2(Vector2.ZERO, size), Color("191920"), INK)
    draw_set_transform(_origin(), 0, Vector2.ONE * _zoom())
    _text(Vector2(52, 50), "CONTROLS", 30, BONE, 280, false, true)
    _text(Vector2(376, 47), _profile.to_upper() + "     /     " + _player_name, 18, FIRE, 532, false, true)
    var hint := "ESC    Cancel      TAB    Navigate      ENTER    Bind or select      DEL    Clear      PgUp / PgDn    Page"
    if is_confirming():
        _draw_conflict()
        hint = "ESC    Cancel       TAB    Navigate       ENTER    Select"
    else:
        var status := "Match paused. Apply to use these controls when you resume." if _in_match else "Changes take effect next match."
        if _pending: status = "Saving…"
        if _draft.is_empty():
            hint = "ESC    Cancel"
        else:
            _text(Vector2(52, 82), "ACTION", 14, FIRE, 240, false, true)
            _text(Vector2(304, 82), "PRIMARY", 14, FIRE, 222, true, true)
            _text(Vector2(612, 82), "ALTERNATE", 14, FIRE, 222, true, true)
            _text(Vector2(368, 449), "%d / %d" % [_sheet + 1, _sheets()], 16, BONE, 82, true)
            if _target >= 0:
                status = _binding_prompt(_target)
                hint = "ESC    Cancel binding"
        _text(Vector2(52, 406), status if _error.is_empty() else _error, 16,
                STEEL if _error.is_empty() else FIRE, 856)
    for action in _actions:
        if action.begins_with("set"):
            var slot := action.trim_prefix("set").to_int()
            if slot % 2 == 0:
                var at := Vector2(52, _bounds[action].get_center().y + 6)
                _text(at, Bindings.title((slot >> 1) + 1), 16, BONE, 240)
            _button(action, "Press input…" if slot == _target else Bindings.label(_draft[slot]), slot == _target)
        elif action.begins_with("clear"):
            _button(action, "Clear")
        else:
            _button(action, TITLES[action], action == "apply" and not _pending and _target < 0)
    draw_line(Vector2(52, 484), Vector2(908, 484), Color("4a3836"), 1)
    draw_line(Vector2(52, 484), Vector2(133, 484), RED, 3)
    _text(Vector2(52, 516), hint, 15, STEEL, 856)
