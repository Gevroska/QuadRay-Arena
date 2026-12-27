# SPDX-License-Identifier: GPL-2.0-or-later
extends "res://front.gd"

# The host supplies a synchronous main-thread lookup by absolute catalog index.
# Keep one texture (or a miss) until selection changes or the host replaces the catalog.
var preview_source := Callable()
var _preview: Texture2D
var _preview_index := -1
var _expanded := false
const CLOSE := Rect2(708, 16, 200, 40)

func clear_preview() -> void:
    _expanded = false
    _preview = null
    _preview_index = -1
    _bounds.erase("preview")
    _actions.erase("preview")
    if _focus == "preview":
        _focus = "back" if "back" in _actions else ""
    _release()

func _select_preview(index: int) -> void:
    if index == _preview_index:
        return
    clear_preview()
    if index < 0 or not preview_source.is_valid():
        return
    _preview_index = index
    var texture: Variant = preview_source.call(index)
    if texture is Texture2D and texture.get_width() > 0 and texture.get_height() > 0:
        _preview = texture

func _reset_input() -> void:
    _expanded = false
    super._reset_input()

func _toggle_preview() -> void:
    _expanded = not _expanded
    mouse_default_cursor_shape = CURSOR_ARROW
    _release()

func _input(event: InputEvent) -> void:
    if not is_visible_in_tree() or not event is InputEventKey or not event.pressed:
        return
    if event.alt_pressed or event.ctrl_pressed or event.meta_pressed:
        return
    if _expanded or (event.keycode == KEY_P and "preview" in _actions):
        get_viewport().set_input_as_handled()
        if not event.echo and event.keycode in [KEY_P, KEY_ESCAPE, KEY_ENTER, KEY_KP_ENTER, KEY_SPACE]:
            _toggle_preview()
        return
    _menu_input(event)

func _menu_input(event: InputEventKey) -> void:
    super._input(event)

func _gui_input(event: InputEvent) -> void:
    if not _expanded:
        super._gui_input(event)
        return
    if not event is InputEventMouse:
        return
    var hit := CLOSE.has_point((event.position - _origin()) / _zoom())
    mouse_default_cursor_shape = CURSOR_POINTING_HAND if hit else CURSOR_ARROW
    if event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT:
        if event.pressed:
            _held = "close" if hit else ""
            queue_redraw()
        elif hit and _held == "close":
            _toggle_preview()
        else:
            _release()

func _image_rect(box: Rect2) -> Rect2:
    var pixels := _preview.get_size()
    var fitted := pixels * minf(box.size.x / pixels.x, box.size.y / pixels.y)
    return Rect2(box.get_center() - fitted * 0.5, fitted)

func _draw_image(box: Rect2) -> void:
    draw_rect(box, INK)
    draw_texture_rect(_preview, _image_rect(box), false)

func _draw_preview() -> void:
    var box := _bounds["preview"]
    var caption := Rect2(box.position.x, box.end.y - 26, box.size.x, 26)
    _draw_image(Rect2(box.position, box.size - Vector2(0, 26)))
    _gradient(caption, Color("47171b" if _held == "preview" else "35333a"), Color("18191e"))
    var focused := _focus == "preview"
    draw_rect(box, BONE if focused else Color("585961"), false, 2 if focused else 1)
    _text(caption.position + Vector2(0, 18), "P    ENLARGE", 14, FIRE, box.size.x, true, true)

func _draw_expanded(title: String) -> void:
    _text(Vector2(52, 45), title, 23, BONE, 636, false, true)
    _gradient(CLOSE, Color("47171b" if _held == "close" else "35333a"), Color("18191e"))
    draw_rect(CLOSE, BONE, false, 2)
    _text(CLOSE.position + Vector2(0, 26), "ESC    Back", 16, BONE, CLOSE.size.x, true, true)
    var frame := Rect2(52, 72, 856, 446)
    _draw_image(frame)
    draw_rect(frame, Color("585961"), false, 1)
