# SPDX-License-Identifier: GPL-2.0-or-later
extends "res://front.gd"

# Main thread only. The host owns playback, stopping, storage and visibility.
# Labels live only on this page. Refresh must reopen it with draft() and a
# fresh list. A failed request returns a player-facing message, never raw logs.
signal back()
signal refresh()
signal test(values: Dictionary)
signal apply(values: Dictionary)

const BUTTONS := {
    "refresh": Rect2(52, 420, 192, 46), "test": Rect2(256, 420, 200, 46),
    "back": Rect2(576, 420, 160, 46), "apply": Rect2(748, 420, 160, 46),
}
const TITLES := {"refresh": "Refresh devices", "test": "Test stereo", "back": "Back to Setup", "apply": "Apply audio"}
const WELCOME_HINT := "Apply or skip audio to continue to Video. Use Apply in Setup to save your input settings."
const TRACK := Rect2(116, 286, 320, 12)

var _draft: Dictionary = {}
var _keys: Array[String] = []
var _labels: Array[String] = []
var _index := -1
var _effects := 0
var _welcome := false
var _pending := false
var _testing := false
var _message := ""

func _init() -> void:
    _begin(Page.HOME)

func _valid_key(value: Variant) -> bool:
    if not value is String or value.length() != 64:
        return false
    for digit in value:
        if digit not in "0123456789abcdef":
            return false
    return true

# Never use the presentation string as an identifier. Keep text direction
# controls and line separators out of the surrounding layout.
func _label(value: String) -> String:
    var clean := ""
    for letter in value:
        var code: int = letter.unicode_at(0)
        if code < 32 or (code >= 127 and code <= 159) or (code >= 0x2028 and code <= 0x202f) \
                or (code >= 0x2066 and code <= 0x2069):
            clean += " "
        else:
            clean += letter
    clean = clean.strip_edges()
    return "Unnamed output" if clean.is_empty() else clean

func show_sound(values: Dictionary, devices: Array, effects: int, welcome: bool) -> void:
    _begin(Page.HOME)
    _draft = {}
    _keys.clear()
    _labels.clear()
    _index = -1
    _effects = effects
    _welcome = welcome
    _pending = false
    _testing = false
    _message = ""
    if values.size() != 2 or not values.get("master") is int or values.master < 0 or values.master > 100 \
            or not values.get("device") is String or (values.device != "" and not _valid_key(values.device)) \
            or effects < 0 or effects > 100:
        _message = "Audio settings unavailable. Return to Setup and try again."
        _layout("back")
        return
    _draft = values.duplicate()
    _keys.append("")
    _labels.append("System default")
    for device in devices:
        if device is Dictionary and _valid_key(device.get("key")) and device.key not in _keys \
                and device.get("label") is String:
            _keys.append(device.key)
            _labels.append(_label(device.label))
    _index = _keys.find(_draft.device)
    _layout("device")

func draft() -> Dictionary:
    return _draft.duplicate()

func show_message(text: String) -> void:
    _message = text
    _pending = false
    _release()

func silence() -> void:
    _testing = false
    queue_redraw()

func _capacity() -> int:
    return 4

func _layout(field: String) -> void:
    _begin(Page.HOME)
    if not _draft.is_empty():
        _wrap(_labels[_index] if _index >= 0 else "Output unavailable")
        _add("device", 52, 94, 532, 112)
        _add("master", 52, 260, 532, 64)
    for action: String in BUTTONS:
        if action != "back" and _draft.is_empty(): continue
        if action in ["test", "apply"] and _index < 0: continue
        if action == "test" and (_effects == 0 or _draft.master == 0): continue
        _actions.append(action)
        _bounds[action] = BUTTONS[action]
    _focus = field

func _adjust(field: String, step: int) -> void:
    if field == "master":
        _draft.master = clampi(_draft.master + step, 0, 100)
    else:
        if _index < 0 and step < 0:
            _index = 0
        _index = posmod(_index + step, _keys.size())
        _draft.device = _keys[_index]
    _message = ""
    _layout(field)

func _activate(action: String) -> void:
    if _pending or action not in _actions:
        return
    _release()
    _focus = action
    if action in ["device", "master"]:
        _adjust(action, 1)
        return
    if action == "test":
        if not _testing:
            _testing = true
            _message = ""
            test.emit(draft())
        return
    _pending = true
    match action:
        "back": back.emit()
        "refresh": refresh.emit()
        "apply": apply.emit(draft())

func _input(event: InputEvent) -> void:
    if not is_visible_in_tree() or not event is InputEventKey or not event.pressed:
        return
    if event.alt_pressed or event.ctrl_pressed or event.meta_pressed:
        return
    var key: Key = event.keycode
    if key not in [KEY_ESCAPE, KEY_ENTER, KEY_KP_ENTER, KEY_SPACE, KEY_TAB,
            KEY_UP, KEY_DOWN, KEY_LEFT, KEY_RIGHT, KEY_PAGEUP, KEY_PAGEDOWN, KEY_HOME, KEY_END]:
        return
    get_viewport().set_input_as_handled()
    if _pending or _actions.is_empty():
        return
    _release()
    if key in [KEY_PAGEUP, KEY_PAGEDOWN]:
        _scroll_by(-4 if key == KEY_PAGEUP else 4)
    elif key in [KEY_HOME, KEY_END] and _focus == "master":
        _adjust("master", -100 if key == KEY_HOME else 100)
    elif key in [KEY_LEFT, KEY_RIGHT] and _focus in _draft:
        var step := 10 if event.shift_pressed and _focus == "master" else 1
        _adjust(_focus, -step if key == KEY_LEFT else step)
    elif not event.echo:
        match key:
            KEY_ESCAPE: _activate("back")
            KEY_ENTER, KEY_KP_ENTER, KEY_SPACE: _activate(_focus)
            KEY_TAB, KEY_UP, KEY_DOWN, KEY_LEFT, KEY_RIGHT:
                var reverse: bool = key in [KEY_LEFT, KEY_UP] or (key == KEY_TAB and event.shift_pressed)
                _focus = _actions[posmod(_actions.find(_focus) + (-1 if reverse else 1), _actions.size())]

func _gui_input(event: InputEvent) -> void:
    if _pending or not event is InputEventMouse:
        return
    var point: Vector2 = (event.position - _origin()) / _zoom()
    var row := ""
    var hit := ""
    for action in _actions:
        var box := _bounds[action]
        if not box.has_point(point): continue
        row = action
        hit = row
        if row in _draft:
            if point.x < box.position.x + 44: hit += "-"
            elif point.x >= box.end.x - 44: hit += "+"
            elif row == "master" and (point.x < TRACK.position.x - 8 or point.x > TRACK.end.x + 8): hit = ""
        break
    mouse_default_cursor_shape = CURSOR_ARROW if hit.is_empty() else CURSOR_POINTING_HAND
    if event is InputEventMouseMotion and not row.is_empty() and _focus != row:
        _focus = row
        queue_redraw()
    if not event is InputEventMouseButton:
        return
    var step := 10 if event.shift_pressed and row == "master" else 1
    if event.button_index == MOUSE_BUTTON_LEFT:
        if event.pressed:
            _held = "" if event.double_click and row not in _draft else hit
            queue_redraw()
            return
        var accepted := not hit.is_empty() and _held == hit
        _release()
        if not accepted: return
        if hit != row:
            _adjust(row, -step if hit.ends_with("-") else step)
        elif hit == "master":
            _adjust(row, roundi((point.x - TRACK.position.x) * 100 / TRACK.size.x) - _draft.master)
        else:
            _activate(row)
    elif event.pressed and row in _draft and event.button_index in [MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN]:
        var up: bool = event.button_index == MOUSE_BUTTON_WHEEL_UP
        if hit == "device" and _lines.size() > 4:
            _scroll_by(-1 if up else 1)
        else:
            _adjust(row, step if up else -step)

func _status() -> String:
    if _pending: return "Waiting for audio settings…"
    if not _message.is_empty(): return _message
    if _index < 0: return "Reconnect the output and refresh, or choose another device. Your selection is unchanged."
    if _effects == 0: return "Test muted. Raise this player's effects volume in Setup to hear the pulses."
    if _draft.master == 0: return "Test muted. Raise the master volume to hear the pulses."
    return "Apply audio saves the output and master volume for all players."

func _heading() -> String:
    return "WELCOME    /    AUDIO    /    STEP 2 OF 3" if _welcome else "SETUP    /    AUDIO"

func _button_title(action: String) -> String:
    if _welcome and action == "back": return "Skip audio"
    if _testing and action == "test": return "Testing…"
    return TITLES[action]

func _draw_row(field: String) -> void:
    var box := _bounds[field]
    var focused := field == _focus
    draw_rect(box, Color("35333a") if focused else Color("202129"))
    for side in [-1, 1]:
        var held := _held == field + ("-" if side < 0 else "+")
        var left := box.position.x if side < 0 else box.end.x - 44
        draw_rect(Rect2(left, box.position.y, 44, box.size.y), INK if held else Color("30313a"))
        var symbol := ("−" if side < 0 else "+") if field == "master" else ("‹" if side < 0 else "›")
        _text(Vector2(left, box.get_center().y + 8), symbol, 26, FIRE if held else BONE, 44, true, true)
    if focused:
        draw_rect(box, BONE, false, 2)
        draw_line(box.position, box.position + Vector2(0, box.size.y), FIRE, 4)

func _draw_output() -> void:
    _text(Vector2(52, 80), "OUTPUT DEVICE", 14, FIRE, 196, false, true)
    var slot := "UNAVAILABLE" if _index < 0 else "%d    /    %d" % [_index + 1, _keys.size()]
    _text(Vector2(442, 80), slot, 14, STEEL, 142, true)
    _draw_row("device")
    var count := mini(4, _lines.size() - _scroll)
    for i in count:
        _text(Vector2(110, 156 + i * 22 - (count - 1) * 11), _lines[_scroll + i], 16,
                FIRE if _index < 0 else BONE, 416, true)
    if _lines.size() > 4:
        var hint := "PgUp / PgDn or wheel    •    Lines %d–%d of %d" % [_scroll + 1, _scroll + count, _lines.size()]
        _text(Vector2(52, 225), hint, 14, STEEL, 532)
    _text(Vector2(52, 248), "MASTER VOLUME", 14, FIRE, 532, false, true)
    _draw_row("master")
    draw_rect(TRACK, INK)
    var width: float = TRACK.size.x * _draft.master / 100.0
    draw_rect(Rect2(TRACK.position, Vector2(width, TRACK.size.y)), FIRE)
    draw_rect(Rect2(TRACK.position + Vector2(width - 2, -5), Vector2(4, 22)), BONE)
    _text(Vector2(448, 299), "%d%%" % _draft.master, 20, BONE, 82, true, true)

func _draw_test() -> void:
    _text(Vector2(606, 80), "STEREO TEST", 14, FIRE, 302, false, true)
    _gradient(Rect2(606, 94, 302, 230), Color("30232a"), Color("191920"))
    _text(Vector2(624, 128), "1   LEFT       →       2   RIGHT", 18, BONE, 266, true, true)
    _text(Vector2(624, 160), "Two short pulses at your", 16, STEEL, 266, true)
    _text(Vector2(624, 182), "master and effects levels.", 16, STEEL, 266, true)
    draw_line(Vector2(624, 205), Vector2(890, 205), Color("584148"), 1)
    _text(Vector2(624, 236), "PLAYER EFFECTS", 14, FIRE, 266, true, true)
    _text(Vector2(624, 272), "%d%%" % _effects, 24, BONE, 266, true, true)
    _text(Vector2(624, 303), "Adjust in Setup.", 16, STEEL, 266, true)

func _draw_button(action: String) -> void:
    var box: Rect2 = BUTTONS[action]
    var enabled := action in _actions and not _pending
    var focused := enabled and action == _focus
    var primary := enabled and action == "apply"
    var high := FIRE if primary else Color("35333a")
    var low := Color("f25224") if primary else Color("18191e")
    _gradient(box, low if _held == action or not enabled else high, low)
    draw_rect(box, BONE if focused else Color("585961"), false, 2 if focused else 1)
    _text(Vector2(box.position.x, box.get_center().y + 6), _button_title(action), 17,
            INK if primary else (BONE if enabled else STEEL), box.size.x, true, true)

func _draw() -> void:
    _gradient(Rect2(Vector2.ZERO, size), Color("191920"), INK)
    draw_set_transform(_origin(), 0, Vector2.ONE * _zoom())
    _text(Vector2(52, 50), _heading(), 30, BONE, 856, false, true)
    if _actions.is_empty(): return
    if not _draft.is_empty():
        _draw_output()
        _draw_test()
    if _welcome:
        _text(Vector2(52, 346), WELCOME_HINT, 16, BONE, 856)
    var status_color := FIRE if not _message.is_empty() or "test" not in _actions else STEEL
    draw_multiline_string(ThemeDB.fallback_font, Vector2(52, 368), _status(),
            HORIZONTAL_ALIGNMENT_LEFT, 856, 16, 2, status_color)
    for action: String in BUTTONS:
        if action == "back" or not _draft.is_empty(): _draw_button(action)
    draw_line(Vector2(52, 484), Vector2(908, 484), Color("4a3836"), 1)
    draw_line(Vector2(52, 484), Vector2(133, 484), RED, 3)
    var escape := _button_title("back") if _welcome else "Back"
    var hint := "ESC    %s       TAB    Navigate       ENTER    Select       Left / Right    Adjust       SHIFT    ×10 volume"
    _text(Vector2(52, 516), hint % escape, 15, STEEL, 856)
