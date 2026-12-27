# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# The host supplies only synthetic names and a procedural texture.
const Appearance := preload("res://appearance.gd")
var viewport := SubViewport.new()
var menu := Appearance.new()
var events: Array[String] = []
var calls: Array[int] = []
var choices: Array[String] = []
var failed := false

func _initialize() -> void:
    _run.call_deferred()

func _check(condition: bool, label: String) -> void:
    if not condition:
        failed = true
        push_error("Appearance check failed: " + label)

func _expect(value: String) -> void:
    _check(events.size() == 1 and events[0] == value, value)
    events.clear()

func _key(code: Key, echo := false, shift := false) -> void:
    for down in [true, false]:
        var event := InputEventKey.new()
        event.keycode = code
        event.pressed = down
        event.echo = echo
        event.shift_pressed = shift
        viewport.push_input(event, true)

func _mouse(x: int, y: int, down: bool, button := MOUSE_BUTTON_LEFT, double_click := false) -> void:
    var event := InputEventMouseButton.new()
    event.position = Vector2(x, y)
    event.global_position = event.position
    event.button_index = button
    event.button_mask = MOUSE_BUTTON_MASK_LEFT if down and button == MOUSE_BUTTON_LEFT else 0
    event.double_click = double_click
    event.pressed = down
    viewport.push_input(event, true)

func _click(x: int, y: int) -> void:
    _mouse(x, y, true)
    _mouse(x, y, false)

func _check_navigation() -> void:
    _key(KEY_PAGEDOWN)
    _key(KEY_PAGEUP)
    _key(KEY_RIGHT)
    _key(KEY_LEFT)
    _check(calls == [7, 15, 7, 15, 7], "page keys retain row and absolute index")
    _key(KEY_DOWN)
    _click(90, 130)
    _check(menu._selected == 8 and menu._portrait == null and calls.size() == 6,
            "cross page and cache a missing portrait")
    _key(KEY_END)
    _key(KEY_DOWN)
    _key(KEY_PAGEDOWN)
    _check(menu._selected == 255 and calls.size() == 7, "last page clamps without reload")
    _key(KEY_TAB)
    _key(KEY_ENTER, true)
    _check(events.is_empty() and menu._focus == Appearance.APPLY, "no implicit save")
    _key(KEY_KP_ENTER)
    _click(600, 435)
    _key(KEY_ESCAPE)
    _expect("255")
    menu.show_error("Could not save this appearance.")
    _check(not menu._message.is_empty() and menu._selected == 255, "host error retains draft")
    _click(600, 435)
    _expect("255")

func _check_default() -> void:
    calls.clear()
    menu.show_choices(0, choices, "absent/skin")
    _key(KEY_ENTER)
    _click(600, 435)
    _check(events.is_empty() and not menu._message.is_empty() and calls.is_empty(),
            "missing saved key needs an explicit choice")
    _click(100, 89)
    _click(600, 435)
    _expect("-1")
    menu.show_choices(0, choices, "")
    _check(menu._selected == -1 and calls.is_empty(), "mode default has no catalog portrait")
    _key(KEY_DOWN)
    _key(KEY_UP)
    _check(menu._portrait == null and calls == [0], "returning to default drops portrait")
    _key(KEY_TAB, false, true)
    _key(KEY_SPACE)
    _expect("back")
    menu.show_choices(0, [], "")
    _key(KEY_END)
    _key(KEY_PAGEDOWN)
    _key(KEY_ENTER)
    _expect("-1")

func _check_pointer() -> void:
    var page := choices.slice(0, 10)
    menu.show_choices(2, page, choices[0])
    page.clear()
    _click(400, 440)
    _click(100, 170)
    _click(100, 206)
    _check(menu._selected == 9, "short final page ignores empty rows and caller mutation")
    _mouse(100, 167, true, MOUSE_BUTTON_WHEEL_UP)
    _check(menu._selected == 8, "wheel up")
    _mouse(100, 167, true, MOUSE_BUTTON_WHEEL_DOWN)
    _click(100, 440)
    _check(menu._selected == 1, "wheel down then previous page")
    _mouse(600, 435, true)
    _mouse(800, 435, false)
    _mouse(600, 435, true)
    menu.show_choices(3, choices, choices[5])
    _mouse(600, 435, false)
    _mouse(600, 435, true, MOUSE_BUTTON_LEFT, true)
    _mouse(600, 435, false)
    _mouse(600, 435, true)
    _key(KEY_HOME)
    _mouse(600, 435, false)
    _key(KEY_ESCAPE, true)
    _check(events.is_empty() and menu._selected == -1, "ignore drag, stale release, double click and echo")
    _key(KEY_ESCAPE)
    _expect("back")

func _check_validation() -> void:
    calls.clear()
    var oversized := choices.duplicate()
    oversized.append("extra/entry")
    for bad in [["a/b", "a/b"], ["a/"], ["/b"], ["a/b/c"], ["A/b"], ["a/b.c"],
            ["a/b c"], ["a/é"], [42], ["a/" + "b".repeat(47)], oversized]:
        menu.show_choices(1, bad, "")
        _key(KEY_DOWN)
        _click(600, 435)
        _check(menu._slot < 0 and not menu._message.is_empty(), "invalid snapshot rejected")
    for slot in [-1, 8]:
        menu.show_choices(slot, choices, choices[0])
        _click(600, 435)
    _check(events.is_empty() and calls.is_empty(), "invalid snapshots never submit or read portraits")

func _run() -> void:
    viewport.size = Vector2i(960, 540)
    viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
    root.add_child(viewport)
    viewport.add_child(menu)
    menu.apply.connect(func(index: int) -> void: events.append(str(index)))
    menu.back.connect(func() -> void: events.append("back"))
    for i in 256:
        choices.append("unit_%d/paint-1" % i)
    choices[255] = "w".repeat(24) + "/" + "w".repeat(23)
    choices.make_read_only()
    var image := Image.create_empty(16, 32, false, Image.FORMAT_RGB8)
    image.fill(Color.BLUE)
    var texture := ImageTexture.create_from_image(image)
    menu.portrait_source = func(index: int) -> Texture2D:
        calls.append(index)
        return null if index == 8 else texture
    menu.show_choices(7, choices, choices[7])
    await process_frame
    await process_frame
    _check(menu.size == Vector2(960, 540), "fill host")
    _check(menu._portrait == texture and calls == [7], "only current portrait requested")
    if menu._portrait != null:
        _check(menu._image_rect() == Rect2(649.5, 70, 115, 230), "preserve portrait aspect ratio")
    _check_navigation()
    await process_frame
    _check_default()
    _check_pointer()
    _check_validation()

    menu.show_choices(0, choices, choices[1])
    menu.hide()
    _key(KEY_ENTER)
    _click(600, 435)
    _check(events.is_empty(), "ignore hidden input")
    viewport.size = Vector2i(1600, 720)
    menu.show()
    await process_frame
    _click(60, 176)
    _check(menu._selected == 1, "ignore letterbox")
    _click(293, 176)
    _click(986, 584)
    _expect("0")
    menu.clear_choices()
    _check(menu._portrait == null and menu._choices.is_empty(), "release on reset")
    menu.portrait_source = Callable()
    menu.show_choices(3, choices, choices[0])
    _check(menu._portrait == null, "absent callback uses fallback")
    _click(1260, 584)
    _expect("back")
    viewport.queue_free()
    await process_frame
    if not failed:
        print("QR_APPEARANCE_OK")
    quit(1 if failed else 0)
