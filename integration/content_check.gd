# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# Synthetic host responses and viewport events only. No picker or file access.
const Content := preload("res://content.gd")
const ALL := ["classic", "free", "live"]
var viewport := SubViewport.new()
var menu := Content.new()
var events: Array[String] = []
var failed := false

func _initialize() -> void:
    _run.call_deferred()

func _check(condition: bool, label: String) -> void:
    if not condition:
        failed = true
        push_error("Content check failed: " + label)

func _expect(expected: Array, label: String) -> void:
    _check(events == expected, label)
    events.clear()

func _key(code: Key, echo := false, shift := false) -> void:
    for down in [true, false]:
        var event := InputEventKey.new()
        event.keycode = code
        event.physical_keycode = code
        event.pressed = down
        event.echo = down and echo
        event.shift_pressed = shift
        viewport.push_input(event, true)

func _mouse(x: int, y: int, down: bool, twice := false) -> void:
    var event := InputEventMouseButton.new()
    event.position = Vector2(x, y)
    event.global_position = event.position
    event.button_index = MOUSE_BUTTON_LEFT
    event.button_mask = MOUSE_BUTTON_MASK_LEFT if down else 0
    event.pressed = down
    event.double_click = twice
    viewport.push_input(event, true)

func _click(x: int, y: int, twice := false) -> void:
    _mouse(x, y, true, twice)
    _mouse(x, y, false)

func _welcome() -> void:
    _check(menu._actions == ["classic", "free", "live", "check", "browse", "back"], "full edition")
    _check(menu._caption("back") == "Skip to menu", "welcome exit")
    _key(KEY_ENTER, true)
    _key(KEY_ESCAPE, true)
    _key(KEY_UP)
    _key(KEY_RIGHT)
    _key(KEY_SPACE)
    _check(menu._profile == "free" and "browse" not in menu._actions, "select Free by keyboard")
    _key(KEY_DOWN)
    _key(KEY_ENTER)
    _key(KEY_ESCAPE)
    _click(120, 213)
    _click(140, 424)
    _check(menu._profile == "free", "profile locked after request")
    _expect(["check free"], "check once and wait for host")
    menu.show_content("free", ALL, true, "checking", "")
    _check(menu._actions == ["cancel"], "check in progress")
    _click(255, 424, true)
    _click(716, 424)
    _key(KEY_ESCAPE, true)
    _expect([], "second click cannot cancel and busy page cannot exit")
    _key(KEY_ESCAPE)
    _key(KEY_ENTER)
    _click(255, 424)
    _expect(["cancel"], "Escape cancels exactly once")
    menu.show_content("free", ALL, true, "stopping", "")
    _key(KEY_ESCAPE)
    _click(255, 424)
    _key(KEY_ENTER)
    _check(menu._actions.is_empty(), "wait for cancellation")
    _expect([], "stop in progress")
    menu.show_content("free", ALL, true, "choose", "")
    _click(716, 424)
    _key(KEY_ESCAPE)
    _expect(["back"], "skip welcome once")

func _picker() -> void:
    menu.show_content("classic", ALL, false, "choose", "")
    _check(menu._caption("back") == "Back", "management exit")
    _click(415, 218)
    _click(350, 424)
    _key(KEY_ENTER)
    _click(350, 424)
    _expect(["browse live"], "single folder request")
    menu.show_content("live", ALL, false, "choose", "")
    _click(350, 424, true)
    _key(KEY_KP_ENTER)
    _expect(["check live"], "picker dismissal restores check")
    menu.show_content("live", ALL, false, "checking", "")
    _click(255, 424)
    _key(KEY_ESCAPE)
    _expect(["cancel"], "pointer cancel")
    var detail := "W".repeat(105)
    menu.show_content("live", ALL, false, "error", detail)
    _check("".join(menu._lines) == detail and menu._lines.size() <= menu._capacity(), "long diagnostic")
    _check("proceed" not in menu._actions, "failure blocks continue")
    _key(KEY_TAB)
    _key(KEY_TAB, false, true)
    _key(KEY_ENTER)
    _expect(["check live"], "retry failed check")
    menu.show_content("live", ALL, false, "verified", "")
    _click(130, 220)
    _check(menu._profile == "classic" and "proceed" not in menu._actions
            and "check" in menu._actions and menu._phase == "choose", "switch discards verification")
    _key(KEY_DOWN)
    _key(KEY_ENTER)
    _expect(["check classic"], "check new selection")
    menu.show_content("classic", ALL, false, "verified", "")
    _check(menu._caption("proceed") == "Continue to menu", "management destination")
    _click(140, 424)
    _click(716, 424)
    _expect(["proceed classic"], "return with checked selection")

func _free_only() -> void:
    var modes := ["free"]
    menu.show_content("free", modes, true, "choose", "")
    modes.append("live")
    _click(397, 218)
    _check(menu._actions == ["free", "check", "back"], "only bundled content")
    _mouse(240, 424, true)
    _mouse(716, 424, false)
    _mouse(240, 424, true)
    root.focus_exited.emit()
    _mouse(240, 424, false)
    _mouse(240, 424, true)
    menu.hide()
    _key(KEY_ESCAPE)
    menu.show()
    _mouse(240, 424, false)
    _expect([], "drag, focus loss and hiding clear presses")
    _mouse(240, 424, true)
    menu.show_content("free", ["free"], true, "verified", "")
    _mouse(240, 424, false)
    _click(240, 424, true)
    _key(KEY_ENTER, true)
    _expect([], "verified page requires fresh input")
    _check(menu._caption("proceed") == "Set up controls", "welcome destination")
    _key(KEY_SPACE)
    _key(KEY_ENTER)
    _expect(["proceed free"], "continue to calibration once")
    menu.show_content("live", ["free"], false, "verified", "")
    _check(menu._actions == ["back"], "unsupported result cannot verify another profile")
    _key(KEY_ESCAPE)
    _expect(["back"], "invalid selection can exit")

func _run() -> void:
    viewport.size = Vector2i(960, 540)
    viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
    root.add_child(viewport)
    viewport.add_child(menu)
    menu.back.connect(func() -> void: events.append("back"))
    menu.check.connect(func(mode: String) -> void: events.append("check " + mode))
    menu.browse.connect(func(mode: String) -> void: events.append("browse " + mode))
    menu.cancel_check.connect(func() -> void: events.append("cancel"))
    menu.proceed.connect(func(mode: String) -> void: events.append("proceed " + mode))
    menu.show_content("classic", ALL, true, "choose", "")
    await process_frame
    await process_frame
    _check(menu.size == Vector2(960, 540), "fill host")
    _welcome()
    _picker()
    _free_only()
    viewport.size = Vector2i(1600, 720)
    menu.show_content("classic", ALL, false, "choose", "")
    await process_frame
    _click(120, 565)
    _click(627, 565)
    _expect(["browse classic"], "scaled browse and inactive side margin")
    viewport.queue_free()
    await process_frame
    if not failed:
        print("QR_CONTENT_OK")
    quit(1 if failed else 0)
