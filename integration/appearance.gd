# SPDX-License-Identifier: GPL-2.0-or-later
extends Control

# Main thread only. The host owns visibility and persistence. Portrait lookup
# and Apply both use the original catalog order, with -1 reserved for default.
signal back()
signal apply(index: int)

var portrait_source := Callable()
var pose_source := Callable()

const Pose := preload("res://pose_view.gd")
var _view: Pose
var _delay := -1.0

const DESIGN := Vector2(960, 540)
const ROWS := 8
const DEFAULT := -1
const NONE := -2
const PREVIOUS := -3
const NEXT := -4
const APPLY := -5
const CANCEL := -6
const BUTTONS := {
    DEFAULT: Rect2(52, 70, 420, 38),
    PREVIOUS: Rect2(52, 422, 126, 40),
    NEXT: Rect2(346, 422, 126, 40),
    APPLY: Rect2(506, 414, 242, 48),
    CANCEL: Rect2(760, 414, 148, 48),
}
const FRAME := Rect2(506, 70, 402, 230)
const BONE := Color("fff3dc")
const STEEL := Color("b8b9bc")
const FIRE := Color("ff9c51")
const INK := Color("0d0e13")

var _slot := -1
var _choices: Array[String] = []
var _saved := NONE
var _selected := NONE
var _focus := CANCEL
var _hover := NONE
var _held := NONE
var _pending := false
var _message := ""
var _portrait: Texture2D
var _bold := FontVariation.new()

func _init() -> void:
    process_mode = Node.PROCESS_MODE_ALWAYS
    set_process(false)
    mouse_filter = Control.MOUSE_FILTER_STOP
    mouse_force_pass_scroll_events = false
    _bold.base_font = ThemeDB.fallback_font
    _bold.variation_embolden = 0.7

func _ready() -> void:
    set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
    visibility_changed.connect(_release)
    resized.connect(_release)
    get_window().focus_exited.connect(_release)

func _release() -> void:
    _held = NONE
    _hover = NONE
    mouse_default_cursor_shape = CURSOR_ARROW
    queue_redraw()

# Drop the texture and all slot state, but retain the host's lookup callback.
func clear_choices() -> void:
    _drop_view()
    _portrait = null
    _choices.clear()
    _slot = -1
    _selected = NONE
    _saved = NONE
    _focus = CANCEL
    _pending = false
    _message = ""
    _release()

func show_choices(slot: int, choices: Array, current: String) -> void:
    clear_choices()
    if slot < 0 or slot >= 8 or choices.size() > 256:
        show_error("The appearance list is unavailable.")
        return
    for item in choices:
        if not item is String or not _valid_key(item) or item in _choices:
            clear_choices()
            show_error("The appearance list is unavailable.")
            return
        _choices.append(item)
    _slot = slot
    if not current.is_empty() and current not in _choices:
        _focus = NONE
        _message = "Choose a replacement or cancel to keep your save."
        return
    _saved = DEFAULT if current.is_empty() else _choices.find(current)
    _select(_saved)

func _valid_key(value: String) -> bool:
    if value.length() > 48 or value.count("/") != 1 or value.begins_with("/") or value.ends_with("/"):
        return false
    for ch in value:
        if ch not in "abcdefghijklmnopqrstuvwxyz0123456789_-/":
            return false
    return true

# Host errors are short, player-facing messages. Keep the draft for retry.
func show_error(message: String) -> void:
    _message = message
    _pending = false
    _release()

func _select(index: int) -> void:
    _focus = index
    if index == _selected:
        return
    _drop_view()
    _selected = index
    if index >= 0 and pose_source.is_valid():
        _delay = 0.12
        set_process(true)
    _message = ""
    _portrait = null
    if index >= 0 and portrait_source.is_valid():
        var texture: Variant = portrait_source.call(index)
        if texture is Texture2D and texture.get_width() > 0 and texture.get_height() > 0:
            _portrait = texture

func _drop_view() -> void:
    set_process(false)
    _delay = -1.0
    if _view != null:
        _view.render_target_update_mode = SubViewport.UPDATE_DISABLED
        _view.queue_free()
        _view = null
        queue_redraw()

func _read_part(part: int) -> PackedByteArray:
    return pose_source.call(_selected, part)

# Wait for browsing to settle before decoding the selected model. Retain the
# portrait if any part is missing or a later animation segment is invalid.
func _process(delta: float) -> void:
    if not is_visible_in_tree() or _selected < 0:
        _drop_view()
    elif _view != null:
        if not _view.advance(delta): _drop_view()
    elif _delay >= 0.0:
        _delay -= delta
        if _delay > 0.0: return
        _view = Pose.new()
        add_child(_view)
        if not _view.prepare(_choices[_selected].get_slice("/", 0), _read_part):
            _drop_view()
        queue_redraw()

func _first() -> int:
    var index := maxi(0, _selected)
    return index - index % ROWS

func _enabled(action: int) -> bool:
    if _pending:
        return false
    if action == CANCEL:
        return true
    if _slot < 0:
        return false
    match action:
        APPLY:
            return _selected != NONE
        PREVIOUS:
            return _first() > 0
        NEXT:
            return _first() + ROWS < _choices.size()
    return action >= DEFAULT and action < _choices.size()

func _activate(action: int) -> void:
    _release()
    if not _enabled(action):
        return
    match action:
        CANCEL:
            _pending = true
            back.emit()
        APPLY:
            _pending = true
            _focus = APPLY
            apply.emit(_selected)
        PREVIOUS, NEXT:
            var offset := -ROWS if action == PREVIOUS else ROWS
            _select(mini(maxi(0, _selected) + offset, _choices.size() - 1))
        _:
            _select(action)

func _step(delta: int) -> void:
    var start := maxi(DEFAULT, _selected)
    _activate(clampi(start + delta, DEFAULT, _choices.size() - 1))

func _input(event: InputEvent) -> void:
    if not is_visible_in_tree() or not event is InputEventKey or not event.pressed:
        return
    if event.alt_pressed or event.ctrl_pressed or event.meta_pressed:
        return
    var key: Key = event.keycode
    if key not in [KEY_ESCAPE, KEY_TAB, KEY_ENTER, KEY_KP_ENTER, KEY_SPACE, KEY_UP,
            KEY_DOWN, KEY_LEFT, KEY_RIGHT, KEY_HOME, KEY_END, KEY_PAGEUP, KEY_PAGEDOWN]:
        return
    get_viewport().set_input_as_handled()
    if _pending:
        return
    _release()
    match key:
        KEY_ESCAPE:
            if not event.echo:
                _activate(CANCEL)
        KEY_ENTER, KEY_KP_ENTER, KEY_SPACE:
            if not event.echo:
                _activate(CANCEL if _focus == CANCEL else APPLY)
        KEY_TAB:
            if _slot < 0:
                return
            var stops: Array = [_selected, APPLY, CANCEL] if _enabled(APPLY) else [DEFAULT, CANCEL]
            var delta := -1 if event.shift_pressed else 1
            var start := stops.find(_focus) if _focus != NONE else (-1 if delta > 0 else 0)
            _focus = stops[posmod(start + delta, stops.size())]
            if _focus == DEFAULT:
                _activate(DEFAULT)
        KEY_UP, KEY_DOWN:
            _step(-1 if key == KEY_UP else 1)
        KEY_HOME, KEY_END:
            _activate(DEFAULT if key == KEY_HOME else _choices.size() - 1)
        KEY_LEFT, KEY_PAGEUP:
            _activate(PREVIOUS)
        KEY_RIGHT, KEY_PAGEDOWN:
            _activate(NEXT)

func _zoom() -> float:
    return maxf(0.001, minf(size.x / DESIGN.x, size.y / DESIGN.y))

func _origin() -> Vector2:
    return (size - DESIGN * _zoom()) * 0.5

func _row(index: int) -> Rect2:
    return Rect2(52, 116 + index % ROWS * 38, 420, 33)

func _hit(point: Vector2) -> int:
    for action: int in BUTTONS:
        if _enabled(action) and BUTTONS[action].has_point(point):
            return action
    for index in range(_first(), mini(_first() + ROWS, _choices.size())):
        if _row(index).has_point(point):
            return index
    return NONE

func _gui_input(event: InputEvent) -> void:
    if _pending or not event is InputEventMouse:
        return
    var point: Vector2 = (event.position - _origin()) / _zoom()
    _hover = _hit(point)
    mouse_default_cursor_shape = CURSOR_ARROW if _hover == NONE else CURSOR_POINTING_HAND
    queue_redraw()
    if not event is InputEventMouseButton:
        return
    accept_event()
    if event.button_index == MOUSE_BUTTON_LEFT:
        if event.pressed:
            # The first click may have opened this panel from a different one.
            _held = NONE if event.double_click and _hover in [APPLY, CANCEL] else _hover
        elif _held != NONE and _held == _hover:
            _activate(_held)
        else:
            _release()
    elif event.pressed and event.button_index in [MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN]:
        if Rect2(Vector2.ZERO, DESIGN).has_point(point):
            _step(-1 if event.button_index == MOUSE_BUTTON_WHEEL_UP else 1)

func _text(at: Vector2, value: String, pixels: int, color: Color, width: float,
        centered := false, bold := false) -> void:
    var font: Font = _bold if bold else ThemeDB.fallback_font
    var align := HORIZONTAL_ALIGNMENT_CENTER if centered else HORIZONTAL_ALIGNMENT_LEFT
    draw_string(font, at, value, align, width, pixels, color)

func _gradient(box: Rect2, top: Color, bottom: Color) -> void:
    var p := box.position
    var e := box.end
    draw_polygon(PackedVector2Array([p, Vector2(e.x, p.y), e, Vector2(p.x, e.y)]),
            PackedColorArray([top, top, bottom, bottom]))

func _plate(action: int, title: String) -> void:
    var box: Rect2 = BUTTONS[action] if action < 0 else _row(action)
    var enabled := _enabled(action)
    var focused := enabled and action in [_focus, _hover]
    var primary := enabled and action == APPLY
    var chosen := action == _selected
    var top := FIRE if primary else Color("8c291e" if chosen else "35333a")
    var bottom := Color("f25224") if primary else Color("47171b" if chosen else "18191e")
    if not enabled:
        bottom = INK
    _gradient(box, bottom if action == _held or not enabled else top, bottom)
    draw_rect(box, BONE if focused else Color("585961"), false, 2 if focused else 1)
    if chosen:
        draw_line(box.position, box.position + Vector2(0, box.size.y), FIRE, 4)
    var at := Vector2(box.position.x, box.get_center().y + 6)
    if action < 0:
        _text(at, title, 17, INK if primary else (BONE if enabled else STEEL), box.size.x, true, true)
    else:
        _text(at + Vector2(14, -1), "%03d" % (action + 1), 14, FIRE, 38, false, true)
        if _bold.get_string_size(title, HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x > 352:
            title = title.left(10) + "…" + title.right(10)
        _text(at + Vector2(54, 0), title, 16, BONE, 352, false, true)

func _image_rect() -> Rect2:
    var pixels := _portrait.get_size()
    var fit := minf(FRAME.size.x / pixels.x, FRAME.size.y / pixels.y)
    return Rect2(FRAME.get_center() - pixels * fit * 0.5, pixels * fit)

func _draw_portrait() -> void:
    _gradient(FRAME, Color("35232a"), INK)
    var center := FRAME.get_center()
    if _view != null:
        draw_texture_rect(_view.get_texture(), Rect2(592, 70, 230, 230), false)
        if _portrait != null:
            draw_texture_rect(_portrait, Rect2(518, 82, 56, 56), false)
            draw_rect(Rect2(518, 82, 56, 56), Color("765450"), false)
    elif _portrait != null:
        draw_texture_rect(_portrait, _image_rect(), false)
    else:
        var tint := Color("765450")
        draw_circle(center - Vector2(0, 27), 32, tint)
        draw_arc(center + Vector2(0, 49), 51, PI, TAU, 48, tint, 18, true)
        var caption := "No portrait available"
        if _selected == DEFAULT:
            caption = "Mode default"
        elif _selected == NONE:
            caption = "Saved appearance unavailable"
        _text(Vector2(506, 273), caption, 17, STEEL, 402, true, true)
    draw_rect(FRAME, Color("585961"), false, 1)
    for x in [FRAME.position.x, FRAME.end.x]:
        for y in [FRAME.position.y, FRAME.end.y]:
            var corner := Vector2(x, y)
            draw_line(corner, corner + Vector2(18 * signf(center.x - x), 0), FIRE, 2)
            draw_line(corner, corner + Vector2(0, 18 * signf(center.y - y)), FIRE, 2)
    if _selected >= 0:
        var title := _choices[_selected]
        if _bold.get_string_size(title, HORIZONTAL_ALIGNMENT_LEFT, -1, 19).x > 402:
            _text(Vector2(506, 322), title.left(24), 15, BONE, 402, true, true)
            _text(Vector2(506, 342), title.substr(24), 15, BONE, 402, true, true)
        else:
            _text(Vector2(506, 333), title, 19, BONE, 402, true, true)
    elif _selected == DEFAULT:
        _text(Vector2(506, 333), "Let Classic choose the appearance.", 16, BONE, 402, true)

func _draw() -> void:
    _gradient(Rect2(Vector2.ZERO, size), Color("191920"), INK)
    draw_set_transform(_origin(), 0, Vector2.ONE * _zoom())
    _text(Vector2(52, 50), "APPEARANCE", 30, BONE, 420, false, true)
    if _slot >= 0:
        _text(Vector2(506, 47), "CLASSIC     /     SLOT %02d" % (_slot + 1), 19, FIRE, 402, false, true)
        _plate(DEFAULT, "Mode default")
        var end := mini(_first() + ROWS, _choices.size())
        for index in range(_first(), end):
            _plate(index, _choices[index])
        _plate(PREVIOUS, "Previous")
        _plate(NEXT, "Next")
        var count := "No entries" if end == 0 else "%d–%d of %d" % [_first() + 1, end, _choices.size()]
        _text(Vector2(178, 448), count, 15, STEEL, 168, true)
        _draw_portrait()
        _plate(APPLY, "Apply to slot %02d" % (_slot + 1))
    _plate(CANCEL, "Cancel")
    var status := _message
    if status.is_empty() and _slot >= 0:
        status = "Saved selection" if _selected == _saved else "Preview only. Apply to save this change."
    draw_multiline_string(ThemeDB.fallback_font, Vector2(506, 370), status,
            HORIZONTAL_ALIGNMENT_LEFT, 402, 15, 2, STEEL if _message.is_empty() else FIRE)
    draw_line(Vector2(52, 484), Vector2(908, 484), Color("4a3836"), 1)
    draw_line(Vector2(52, 484), Vector2(133, 484), Color("ed3e29"), 3)
    var hint := "↑ ↓  or wheel   Browse       ← →  or PgUp / PgDn   Page       TAB   Focus       ENTER   Select       ESC   Cancel"
    _text(Vector2(52, 516), hint, 15, STEEL, 856)
