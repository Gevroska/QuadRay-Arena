# SPDX-License-Identifier: GPL-2.0-or-later
extends Control

# Main thread only. The host owns visibility and persistence. Slot IDs are
# zero-based. A new snapshot replaces all drafts, including any failed edit.
signal back()
signal appearance_requested(slot: int)
signal choose(slot: int, player_name: String)

const DESIGN := Vector2(960, 540)
const COUNT := 8
const EDIT := 8
const APPLY := 9
const BACK := 10
const APPEARANCE := 11
const APPEARANCE_BOX := Rect2(506, 264, 402, 44)
const FIELD := Rect2(506, 155, 402, 48)
const CONFIRM := Rect2(506, 414, 242, 48)
const BACK_BOX := Rect2(760, 414, 148, 48)
const BONE := Color("fff3dc")
const STEEL := Color("b8b9bc")
const FIRE := Color("ff9c51")
const INK := Color("0d0e13")
const ALLOWED := "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 _.-"

var _entries: Array = []
var _mode := ""
var _slot := -1
var _focus := BACK
var _held := -1
var _hover := -1
var _pending := false
var _editor := LineEdit.new()
var _error := Label.new()
var _bold := FontVariation.new()

func _init() -> void:
    process_mode = Node.PROCESS_MODE_ALWAYS
    _bold.base_font = ThemeDB.fallback_font
    _bold.variation_embolden = 0.7
    _editor.add_theme_font_size_override("font_size", 18)
    _editor.add_theme_color_override("font_color", BONE)
    _editor.add_theme_color_override("caret_color", FIRE)
    _editor.add_theme_stylebox_override("normal", StyleBoxEmpty.new())
    _editor.add_theme_stylebox_override("focus", StyleBoxEmpty.new())
    _editor.placeholder_text = "Enter a player name"
    _editor.context_menu_enabled = false
    _editor.focus_entered.connect(_editing)
    _editor.text_changed.connect(_changed)
    _editor.hide()
    add_child(_editor)
    _error.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
    _error.clip_text = true
    _error.max_lines_visible = 4
    _error.mouse_filter = Control.MOUSE_FILTER_IGNORE
    _error.add_theme_font_size_override("font_size", 16)
    _error.add_theme_color_override("font_color", FIRE)
    add_child(_error)

func _ready() -> void:
    set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
    resized.connect(_layout)
    visibility_changed.connect(_release)
    get_window().focus_exited.connect(_release)
    _layout()

func _zoom() -> float:
    return maxf(0.001, minf(size.x / DESIGN.x, size.y / DESIGN.y))

func _origin() -> Vector2:
    return (size - DESIGN * _zoom()) * 0.5

func _layout() -> void:
    _editor.position = _origin() + (FIELD.position + Vector2(10, 4)) * _zoom()
    _editor.size = FIELD.size - Vector2(20, 8)
    _error.position = _origin() + Vector2(506, 311) * _zoom()
    _error.size = Vector2(402, 99)
    _editor.scale = Vector2.ONE * _zoom()
    _error.scale = _editor.scale
    _release()

func _release() -> void:
    _held = -1
    _hover = -1
    queue_redraw()

func _available(index: int) -> bool:
    return index >= 0 and index < _entries.size() and _entries[index].available

func show_players(mode: String, selected: int, entries: Array) -> void:
    _mode = mode.to_upper() if mode in ["classic", "free", "live"] else ""
    _entries = []
    _pending = false
    if not _mode.is_empty() and entries.size() == COUNT:
        _entries = entries.duplicate(true)
    _select(selected if _available(selected) else -1)

func _select(index: int) -> void:
    _release()
    _slot = index
    _focus = index if index >= 0 else BACK
    if _editor.has_focus():
        _editor.release_focus()
    _editor.visible = index >= 0
    _editor.text = _entries[index].name if index >= 0 else ""
    _editor.deselect()
    _error.text = _validation() if index >= 0 else "Select an available slot."
    if index < 0:
        for i in COUNT:
            if _available(i):
                _focus = i
                return
        _error.text = "No player slots are available."

# The host supplies a short player-facing error. Preserve the draft for retry.
func show_error(message: String) -> void:
    _pending = false
    _editor.visible = _available(_slot)
    _error.text = message
    _release()

func appearance_saved(slot: int) -> void:
    if _mode == "CLASSIC" and _available(slot):
        _entries[slot].used = true
        queue_redraw()

func _validation() -> String:
    var value := _editor.text.strip_edges()
    if value.is_empty() or value.length() > 31:
        return "Enter a name with 1 to 31 characters."
    for ch in _editor.text:
        if ch not in ALLOWED:
            return "This name contains an unsupported character."
    return ""

func _changed(value: String) -> void:
    if _available(_slot):
        _entries[_slot].name = value
        _error.text = _validation()
        queue_redraw()

func _editing() -> void:
    _focus = EDIT
    _release()

func _can_apply() -> bool:
    return _available(_slot) and _validation().is_empty()

func _activate(action: int) -> void:
    _release()
    if action == BACK:
        back.emit()
    elif action == APPEARANCE and _mode == "CLASSIC" and _available(_slot):
        _editor.release_focus()
        _focus = APPEARANCE
        appearance_requested.emit(_slot)
    elif action == EDIT:
        _editor.grab_focus()
        _editor.select_all()
    elif _available(action):
        _select(action)
    elif action == APPLY and _available(_slot):
        if not _can_apply():
            _error.text = _validation()
            _editor.grab_focus()
            return
        _pending = true
        _focus = APPLY
        _editor.hide()
        choose.emit(_slot, _editor.text.strip_edges())

func _navigate(step: int) -> void:
    var targets: Array[int] = []
    for i in COUNT:
        if _available(i):
            targets.append(i)
    if _available(_slot):
        targets.append(EDIT)
        if _mode == "CLASSIC": targets.append(APPEARANCE)
        if _can_apply():
            targets.append(APPLY)
    targets.append(BACK)
    _focus = targets[posmod(targets.find(_focus) + step, targets.size())]
    if _focus == EDIT:
        _activate(EDIT)
    else:
        _editor.release_focus()
    _release()

func _input(event: InputEvent) -> void:
    if not is_visible_in_tree() or not event is InputEventKey or not event.pressed:
        return
    if event.alt_pressed or event.ctrl_pressed or event.meta_pressed:
        return
    var key: Key = event.keycode
    if _editor.has_focus() and key not in [KEY_ESCAPE, KEY_TAB, KEY_ENTER, KEY_KP_ENTER]:
        return
    if key not in [KEY_ESCAPE, KEY_TAB, KEY_ENTER, KEY_KP_ENTER, KEY_SPACE, KEY_F2,
            KEY_UP, KEY_DOWN, KEY_LEFT, KEY_RIGHT]:
        return
    get_viewport().set_input_as_handled()
    if _pending:
        return
    if key in [KEY_TAB, KEY_UP, KEY_DOWN, KEY_LEFT, KEY_RIGHT]:
        var reverse: bool = key in [KEY_UP, KEY_LEFT] or (key == KEY_TAB and event.shift_pressed)
        _navigate(-1 if reverse else 1)
    elif not event.echo:
        if key == KEY_ESCAPE:
            _activate(BACK)
        elif key == KEY_F2:
            if _available(_slot):
                _activate(EDIT)
        else:
            _activate(APPLY if _editor.has_focus() or _focus == _slot else _focus)

func _row(index: int) -> Rect2:
    return Rect2(52, 80 + index * 49, 420, 42)

func _hit(point: Vector2) -> int:
    for i in COUNT:
        if _available(i) and _row(i).has_point(point):
            return i
    if _mode == "CLASSIC" and _available(_slot) and APPEARANCE_BOX.has_point(point):
        return APPEARANCE
    if FIELD.has_point(point) and _available(_slot):
        return EDIT
    if CONFIRM.has_point(point) and _can_apply():
        return APPLY
    return BACK if BACK_BOX.has_point(point) else -1

func _gui_input(event: InputEvent) -> void:
    if _pending or not event is InputEventMouse:
        return
    _hover = _hit((event.position - _origin()) / _zoom())
    mouse_default_cursor_shape = CURSOR_ARROW if _hover < 0 else CURSOR_POINTING_HAND
    queue_redraw()
    if event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT:
        if event.pressed:
            _held = -1 if event.double_click else _hover
        elif _held >= 0 and _held == _hover:
            _activate(_held)
        else:
            _release()

func _text(at: Vector2, value: String, pixels: int, color: Color, width: float,
        bold := false, centered := false) -> void:
    var font: Font = _bold if bold else ThemeDB.fallback_font
    var align := HORIZONTAL_ALIGNMENT_CENTER if centered else HORIZONTAL_ALIGNMENT_LEFT
    draw_string(font, at, value, align, width, pixels, color)

func _plate(box: Rect2, action: int, enabled: bool) -> void:
    var chosen := action == _slot
    var primary := action == APPLY and enabled
    var focused := enabled and (_focus == action or _hover == action)
    var high := FIRE if primary else Color("8c291e" if chosen else "35333a")
    var low := Color("f25224") if primary else Color("47171b" if chosen else "18191e")
    if not enabled or action == EDIT:
        high = INK
        low = INK
    var p := box.position
    var e := box.end
    if action == _held:
        high = low
    draw_polygon(PackedVector2Array([p, Vector2(e.x, p.y), e, Vector2(p.x, e.y)]),
            PackedColorArray([high, high, low, low]))
    draw_rect(box, BONE if focused else Color("585961"), false, 2 if focused else 1)
    if chosen:
        draw_line(p, Vector2(p.x, e.y), FIRE, 4)

func _draw() -> void:
    draw_rect(Rect2(Vector2.ZERO, size), Color("14151b"))
    draw_set_transform(_origin(), 0, Vector2.ONE * _zoom())
    _text(Vector2(52, 50), "PLAYERS", 30, BONE, 420, true)
    _text(Vector2(506, 47), _mode + "     /     LOCAL CAREERS", 19, FIRE, 402, true)
    for i in COUNT:
        var box := _row(i)
        var at := box.position + Vector2(14, 27)
        _plate(box, i, _available(i))
        _text(at, "%02d" % (i + 1), 15, FIRE if _available(i) else STEEL, 30, true)
        if not _available(i):
            _text(at + Vector2(40, 0), "Unavailable", 16, STEEL, 300)
            continue
        var item: Dictionary = _entries[i]
        var status := "Recovered" if item.recovered else ("Saved" if item.used else "New")
        _text(at + Vector2(40, 0), item.name.left(31), 16, BONE, 258, true)
        _text(at + Vector2(302, 0), status, 14, FIRE if item.recovered else STEEL, 96, false, true)
    if _available(_slot):
        _text(Vector2(506, 108), "SLOT %02d" % (_slot + 1), 24, BONE, 402, true)
        _text(Vector2(506, 144), "PLAYER NAME", 14, FIRE, 402, true)
        _plate(FIELD, EDIT, not _pending)
        _text(Vector2(506, 231), "Use 1–31 characters. Outer spaces are trimmed.", 15, STEEL, 402)
        _text(Vector2(506, 254), "A–Z, a–z, 0–9, spaces, hyphens, periods and _", 15, STEEL, 402)
        if _mode == "CLASSIC":
            _plate(APPEARANCE_BOX, APPEARANCE, not _pending)
            _text(Vector2(506, 292), "Model and skin", 17, BONE, 402, true, true)
    var enabled := _can_apply() and not _pending
    _plate(CONFIRM, APPLY, enabled)
    _plate(BACK_BOX, BACK, not _pending)
    _text(Vector2(506, 445), "Use player", 18, INK if enabled else STEEL, 242, true, true)
    _text(Vector2(760, 445), "Back", 16, BONE, 148, true, true)
    draw_line(Vector2(52, 484), Vector2(908, 484), Color("4a3836"), 1)
    draw_line(Vector2(52, 484), Vector2(133, 484), Color("ed3e29"), 3)
    var hint := "ESC    Back       TAB    Navigate       ENTER    Select       F2    Edit name"
    _text(Vector2(52, 516), hint, 15, STEEL, 856)
