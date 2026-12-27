# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# Synthetic viewport and signal snapshots only. No audio backend or files.
const Sound := preload("res://sound.gd")
const DEFAULT := {"device": "", "master": 52}
const FIRST := "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
const SECOND := "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
const DEVICES := [{"key": FIRST, "label": "Headset"}, {"key": SECOND, "label": "Speakers"}]
var viewport := SubViewport.new()
var menu := Sound.new()
var tests: Array[Dictionary] = []
var submissions: Array[Dictionary] = []
var refreshes: Array[Dictionary] = []
var returns := 0
var failed := false

func _initialize() -> void:
    _run.call_deferred()

func _check(condition: bool, label: String) -> void:
    if not condition:
        failed = true
        push_error("Sound check failed: " + label)

func _key(code: Key, shift := false, echo := false) -> void:
    for down in [true, false]:
        var event := InputEventKey.new()
        event.keycode = code
        event.pressed = down
        event.shift_pressed = shift
        event.echo = echo
        viewport.push_input(event, true)

func _mouse(x: int, y: int, down: bool, double := false, button := MOUSE_BUTTON_LEFT) -> void:
    var event := InputEventMouseButton.new()
    event.position = Vector2(x, y)
    event.global_position = event.position
    event.button_index = button
    event.button_mask = MOUSE_BUTTON_MASK_LEFT if down and button == MOUSE_BUTTON_LEFT else 0
    event.pressed = down
    event.double_click = double
    viewport.push_input(event, true)

func _click(x: int, y: int, double := false, button := MOUSE_BUTTON_LEFT) -> void:
    _mouse(x, y, true, double, button)
    _mouse(x, y, false, false, button)

func _welcome() -> void:
    menu.show_sound(DEFAULT, DEVICES, 18, true)
    await process_frame
    _check("STEP 2 OF 3" in menu._heading() and menu._button_title("back") == "Skip audio"
            and "all players" in menu._status(), "welcome audio step and save scope")
    _check("Video" in Sound.WELCOME_HINT and "input" in Sound.WELCOME_HINT
            and ThemeDB.fallback_font.get_string_size(Sound.WELCOME_HINT,
                    HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x <= 856, "welcome guidance fits")
    _key(KEY_RIGHT)
    _click(820, 442)
    _key(KEY_ESCAPE)
    _check(submissions == [{"device": FIRST, "master": 52}] and returns == 0, "apply waits for a reply")
    menu.show_message("Could not save audio.")
    _check(menu._status() == "Could not save audio." and menu.draft().device == FIRST
            and returns == 0, "failed welcome save stays on Audio")
    _key(KEY_ESCAPE)
    _click(660, 442)
    _check(returns == 1 and submissions.size() == 1, "explicit skip after failure")
    menu.show_sound({}, [], 18, true)
    _click(660, 442)
    _check(returns == 2 and submissions.size() == 1, "skip unavailable audio by pointer")
    submissions.clear()
    returns = 0

func _keyboard() -> void:
    var values := DEFAULT.duplicate()
    var devices := DEVICES.duplicate(true)
    menu.show_sound(values, devices, 18, true)
    values.master = 0
    devices[1].key = FIRST
    _check(menu.draft() == DEFAULT and menu._focus == "device", "isolated welcome draft")
    _key(KEY_LEFT)
    _key(KEY_DOWN)
    _key(KEY_RIGHT, true)
    _key(KEY_LEFT)
    var changed := {"device": SECOND, "master": 61}
    _check(menu.draft() == changed and tests.is_empty(), "wrap and volume steps are silent")
    _key(KEY_TAB)
    _key(KEY_TAB)
    _key(KEY_SPACE, false, true)
    _check(tests.is_empty() and menu._focus == "test", "echo cannot start playback")
    _key(KEY_KP_ENTER)
    _key(KEY_SPACE)
    _check(tests == [changed] and menu._testing and submissions.is_empty(), "one explicit test")
    if not tests.is_empty(): tests[0].master = 0
    menu.silence()
    _check(not menu._testing and menu.draft() == changed, "independent test snapshot")
    _key(KEY_TAB, true)
    _key(KEY_ENTER)
    _key(KEY_ENTER)
    _check(refreshes == [changed], "one refresh with retained draft")
    tests.clear()
    if not refreshes.is_empty(): refreshes[0].device = ""
    menu.show_sound(menu.draft(), [DEVICES[0]], 18, false)
    _check(menu._heading() == "SETUP    /    AUDIO" and menu._button_title("back") == "Back to Setup",
            "ordinary audio clears welcome labels")
    _click(820, 442)
    _click(350, 442)
    _check(menu.draft() == changed and "apply" not in menu._actions and "test" not in menu._actions
            and tests.is_empty() and submissions.is_empty(), "unplugged output is never substituted")
    _key(KEY_TAB)
    _key(KEY_RIGHT)
    _check(menu.draft().device == SECOND and "apply" not in menu._actions, "volume retains missing output")
    _click(116, 442)
    menu.show_sound(menu.draft(), [DEVICES[1], DEVICES[0]], 18, false)
    changed.master = 62
    _check(refreshes.size() == 2 and menu._index == 1 and menu.draft() == changed, "reconnect by key")
    _key(KEY_TAB, true)
    _key(KEY_ENTER)
    _click(820, 442)
    _key(KEY_ESCAPE)
    _check(submissions == [changed] and returns == 0, "apply waits for host")
    if not submissions.is_empty(): submissions[0].device = ""
    submissions.clear()
    menu.show_message("Could not save audio.")
    _check(menu._status() == "Could not save audio." and menu.draft() == changed, "save error preserves edits")
    _click(820, 442)
    _check(submissions == [changed], "retry saves only global values")
    submissions.clear()

func _pointer() -> void:
    menu.show_sound({"device": SECOND, "master": 52}, [], 18, false)
    _click(558, 148)
    _check(menu.draft() == DEFAULT and "apply" in menu._actions, "explicit recovery to system default")
    menu.show_sound(DEFAULT, DEVICES, 18, false)
    _mouse(74, 148, true)
    _mouse(558, 148, false)
    _mouse(350, 442, false)
    _click(350, 442, true)
    _check(menu.draft() == DEFAULT and tests.is_empty(), "crossed arrows and stale clicks ignored")
    _click(74, 148)
    _click(276, 292)
    _click(558, 292)
    _click(300, 292, false, MOUSE_BUTTON_WHEEL_DOWN)
    _check(menu.draft() == {"device": SECOND, "master": 50}, "step, track and wheel")
    _mouse(350, 442, true)
    menu.show_sound(menu.draft(), DEVICES, 18, false)
    _mouse(350, 442, false)
    _check(tests.is_empty(), "host reply disarms press")
    _click(350, 442)
    menu.silence()
    _check(tests == [menu.draft()], "pointer test")
    tests.clear()
    _click(74, 292)
    _key(KEY_HOME)
    _key(KEY_LEFT, true)
    _click(350, 442)
    _check(menu.draft().master == 0 and "muted" in menu._status() and tests.is_empty(), "muted master")
    _key(KEY_END)
    _key(KEY_RIGHT)
    _check(menu.draft().master == 100 and "test" in menu._actions, "master upper limit")
    menu.show_sound(DEFAULT, DEVICES, 0, false)
    _click(350, 442)
    _check(tests.is_empty() and "effects" in menu._status() and "apply" in menu._actions, "muted effects")
    _key(KEY_ESCAPE, false, true)
    _key(KEY_ESCAPE)
    _click(660, 442)
    _check(returns == 1 and submissions.is_empty(), "back once without saving")

func _labels_and_errors() -> void:
    for values in [{}, {"device": "", "master": -1}, {"device": "", "master": 101},
            {"device": FIRST.to_upper(), "master": 20}, {"device": "", "master": true}]:
        menu.show_sound(values, DEVICES, 18, false)
        _check(menu._actions == ["back"] and menu.draft().is_empty(), "invalid global settings")
    var devices := [{"key": FIRST, "label": "   \n\t "}, {"key": FIRST, "label": "Duplicate"},
            {"key": "bad", "label": "Invalid"}, {"key": SECOND, "label": "A%\n\u202e" + "W".repeat(256)}]
    menu.show_sound(DEFAULT, devices, 18, false)
    _key(KEY_RIGHT)
    _check(menu._keys.size() == 3 and menu._lines == ["Unnamed output"], "empty and duplicate labels")
    _key(KEY_RIGHT)
    _check(menu._lines.size() > 4 and "\u202e" not in menu._labels[2], "long label and direction control")
    _key(KEY_PAGEDOWN)
    _check(menu._scroll > 0 and menu.draft().device == SECOND, "page through label without editing")
    _key(KEY_PAGEUP)
    _check(menu._scroll == 0, "read first lines again")
    for i in menu._lines.size():
        _key(KEY_PAGEDOWN)
    _check(menu._scroll + 4 == menu._lines.size(), "can reach the final label line")

func _run() -> void:
    viewport.size = Vector2i(960, 540)
    viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
    root.add_child(viewport)
    viewport.add_child(menu)
    menu.test.connect(func(values: Dictionary) -> void: tests.append(values))
    menu.apply.connect(func(values: Dictionary) -> void: submissions.append(values))
    menu.refresh.connect(func() -> void: refreshes.append(menu.draft()))
    menu.back.connect(func() -> void: returns += 1)
    menu.show_sound(DEFAULT, DEVICES, 18, false)
    await process_frame
    await process_frame
    _check(menu.size == Vector2(960, 540), "fill host")
    await _welcome()
    _keyboard()
    _pointer()
    _labels_and_errors()
    await process_frame
    menu.hide()
    _key(KEY_ESCAPE)
    _click(350, 442)
    _check(returns == 1 and tests.is_empty(), "hidden input")
    viewport.size = Vector2i(1600, 720)
    menu.show()
    menu.show_sound(DEFAULT, DEVICES, 18, false)
    await process_frame
    _click(110, 590)
    _click(905, 198)
    _click(1260, 590)
    _check(submissions == [{"device": FIRST, "master": 52}] and returns == 1, "scaled controls and margin")
    viewport.queue_free()
    await process_frame
    if not failed: print("QR_SOUND_OK")
    quit(1 if failed else 0)
