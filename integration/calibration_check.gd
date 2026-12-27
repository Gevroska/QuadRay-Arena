# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# Synthetic viewport events only. No settings storage or match.
const Calibration := preload("res://calibration.gd")
const Preferences := preload("res://preferences.gd")
const Bindings := preload("res://bindings.gd")
var viewport := SubViewport.new()
var menu := Calibration.new()
var submissions: Array[Dictionary] = []
var cancelled := 0
var failed := false

func _initialize() -> void:
    _run.call_deferred()

func _check(condition: bool, label: String) -> void:
    if not condition:
        failed = true
        push_error("Calibration check failed: " + label)

func _edge(code: Key, down: bool, echo := false, shift := false, physical: Key = KEY_NONE) -> void:
    var event := InputEventKey.new()
    event.keycode = code
    event.physical_keycode = physical if physical != KEY_NONE else code
    event.pressed = down
    event.echo = echo
    event.shift_pressed = shift
    viewport.push_input(event, true)

func _key(code: Key, shift := false) -> void:
    _edge(code, true, false, shift)
    _edge(code, false)

func _mouse(x: int, y: int, down: bool, button := MOUSE_BUTTON_LEFT, twice := false) -> void:
    var event := InputEventMouseButton.new()
    event.position = Vector2(x, y)
    event.global_position = event.position
    event.button_index = button
    event.button_mask = MOUSE_BUTTON_MASK_LEFT if down and button == MOUSE_BUTTON_LEFT else 0
    event.pressed = down
    event.double_click = twice
    viewport.push_input(event, true)

func _click(x: int, y: int, button := MOUSE_BUTTON_LEFT) -> void:
    _mouse(x, y, true, button)
    _mouse(x, y, false, button)

func _move(delta: Vector2) -> void:
    var event := InputEventMouseMotion.new()
    event.screen_relative = delta
    viewport.push_input(event, true)

func _released(label: String) -> void:
    _check(not menu._running and menu._held.is_empty() and menu._pressed.is_empty()
            and Input.mouse_mode == Input.MOUSE_MODE_VISIBLE, label)

func _welcome() -> void:
    _released("no automatic capture")
    _key(KEY_ENTER)
    _check(menu._running, "Enter starts")
    _key(KEY_ESCAPE)
    _released("immediate Escape")
    _check(cancelled == 0 and submissions.is_empty(), "Escape only stops exercise")
    _edge(KEY_ENTER, true, true)
    _mouse(280, 443, false)
    _released("echo and inherited release cannot start")
    _mouse(280, 443, true, MOUSE_BUTTON_LEFT, true)
    _mouse(280, 443, false)
    _released("double click cannot start")
    _click(280, 443)
    _check(menu._running and menu._shots == 0, "deliberate start")
    _mouse(280, 443, true, MOUSE_BUTTON_LEFT, true)
    _mouse(280, 443, false)
    _check(menu._shots == 0, "second click of start gesture cannot fire")
    _click(820, 443)
    _check(menu._shots == 1 and menu._hits == 0 and menu._result == "MISS"
            and submissions.is_empty(), "captured click over accept only fires")
    _move(Vector2(200, -64))
    _check(menu._aim.distance_to(menu._target()) < 1, "raw motion with default sensitivity")
    var first := menu._target()
    _mouse(650, 443, true)
    _check(menu._shots == 2 and menu._hits == 1 and menu._result == "HIT"
            and menu._target() != first and menu._pressed.has(8), "hit advances target")
    _edge(KEY_W, true)
    _edge(KEY_ESCAPE, true, true)
    _check(menu._running and menu._pressed.has(1), "held movement and ignored Escape echo")
    _key(KEY_ESCAPE)
    _released("Escape stops test")
    _mouse(650, 443, false)
    _edge(KEY_W, false)
    _check(cancelled == 0 and submissions.is_empty(), "late release does not cancel")
    _key(KEY_RIGHT, true)
    _key(KEY_LEFT)
    _edge(KEY_RIGHT, true, true)
    _key(KEY_TAB)
    _key(KEY_TAB)
    _key(KEY_TAB)
    _key(KEY_SPACE)
    _check(menu._draft.sensitivity == 39 and menu._draft.invert == 1, "keyboard adjustments")
    _key(KEY_TAB)
    _key(KEY_TAB)
    _key(KEY_KP_ENTER)
    _key(KEY_ESCAPE)
    _click(820, 443)
    var expected := Preferences.DEFAULTS.duplicate()
    expected.sensitivity = 39
    expected.invert = 1
    _check(cancelled == 0 and submissions == [expected], "single welcome handoff")
    if not submissions.is_empty():
        submissions[0].sensitivity = 1
        _check(menu._draft == expected, "independent handoff")
    submissions.clear()
    menu.show_calibration("free", Preferences.DEFAULTS, Bindings.defaults(), true)
    _click(650, 443)
    _check(cancelled == 1 and submissions.is_empty(), "skip welcome")

func _remaps() -> void:
    var draft := Preferences.DEFAULTS.duplicate()
    draft.volume = 47
    draft.fov = 106
    draft.make_read_only()
    var keys := Bindings.defaults()
    keys[0] = KEY_Q
    keys[1] = KEY_UP
    keys[14] = -MOUSE_BUTTON_MIDDLE
    keys[15] = KEY_J
    menu.show_calibration("live", draft, keys, false)
    keys.fill(0)
    _check(menu._labels[0] == "Q / Up" and menu._labels[7] == "Mouse 3 / J", "mapping labels")
    _click(200, 385)
    _click(306, 385)
    _click(306, 385)
    _click(406, 385)
    _mouse(200, 385, true)
    _mouse(306, 385, false)
    var expected := draft.duplicate()
    expected.sensitivity = 31
    expected.invert = 1
    _check(menu._draft == expected and draft.sensitivity == 30 and draft.invert == 0, "local edits")
    _click(280, 443)
    _move(Vector2(100, 50))
    _check(menu._aim.is_equal_approx(Vector2(68.2, -34.1)), "mouse adjustments affect aim")
    _move(Vector2(9999, -9999))
    _check(Calibration.FIELD.has_point(Calibration.FIELD.get_center() + menu._aim), "bounded aim")
    _edge(KEY_W, true)
    _click(820, 443)
    _check(menu._pressed.is_empty() and menu._shots == 0, "former bindings inactive")
    _edge(KEY_A, true, false, false, KEY_Q)
    _check(menu._pressed.has(1) and not menu._pressed.has(2), "physical movement binding")
    _edge(KEY_UP, true)
    _edge(KEY_A, false, false, false, KEY_Q)
    _check(menu._pressed.has(1), "alternate hold survives primary release")
    _edge(KEY_UP, false)
    _edge(KEY_J, true)
    _edge(KEY_J, true, true)
    _click(820, 443, MOUSE_BUTTON_MIDDLE)
    _check(menu._shots == 1 and menu._pressed.has(8) and not menu._pressed.has(1),
            "alternate attack suppresses held repeat")
    _edge(KEY_J, false)
    _click(820, 443, MOUSE_BUTTON_MIDDLE)
    _key(KEY_RIGHT)
    _key(KEY_SPACE)
    _key(KEY_ENTER)
    _check(menu._shots == 2 and menu._draft == expected and submissions.is_empty(),
            "remapped mouse and captured menu shortcuts")
    _key(KEY_ESCAPE)
    _click(820, 443)
    _check(submissions == [expected], "manual draft preserves unrelated fields")
    submissions.clear()

func _transitions() -> void:
    menu.show_calibration("classic", Preferences.DEFAULTS, Bindings.defaults(), false)
    _key(KEY_ENTER)
    _edge(KEY_D, true)
    _mouse(820, 443, true)
    root.focus_exited.emit()
    _released("window focus loss")
    _mouse(820, 443, false)
    _check(submissions.is_empty(), "release after focus loss")
    _key(KEY_ENTER)
    _edge(KEY_D, true)
    _check(menu._running and menu._shots == 0 and menu._pressed.has(4), "fresh bindings on restart")
    menu.hide()
    _released("hide")
    _key(KEY_ESCAPE)
    _click(820, 443)
    menu.show()
    _released("show requires new start")
    _mouse(820, 443, true)
    root.focus_exited.emit()
    _mouse(820, 443, false)
    _click(280, 443)
    _edge(KEY_SPACE, true)
    menu.show_calibration("free", Preferences.DEFAULTS, Bindings.defaults(), false)
    _released("replace active draft")
    _mouse(820, 443, true)
    menu.show_calibration("live", Preferences.DEFAULTS, Bindings.defaults(), false)
    _mouse(820, 443, false)
    _key(KEY_RIGHT)
    _key(KEY_ESCAPE)
    _check(cancelled == 2 and submissions.is_empty(), "manual cancel and stale releases")

func _invalid() -> void:
    var bad := Bindings.defaults()
    bad[1] = bad[0]
    for args in [["unknown", Preferences.DEFAULTS, Bindings.defaults()],
            ["live", {}, Bindings.defaults()], ["free", Preferences.DEFAULTS, bad]]:
        menu.show_calibration(args[0], args[1], args[2], false)
        _check(menu._actions == ["cancel"], "invalid draft allows only cancel")
        _key(KEY_RIGHT)
        _click(280, 443)
        _released("invalid draft blocks start")
        _key(KEY_ESCAPE)
    _check(cancelled == 5 and submissions.is_empty(), "invalid entry never submits")
    var blank := Bindings.defaults()
    blank.fill(0)
    for limit in Preferences.LIMITS.sensitivity:
        var values := Preferences.DEFAULTS.duplicate()
        values.sensitivity = limit
        menu.show_calibration("free", values, blank, true)
        _key(KEY_LEFT if limit == 1 else KEY_RIGHT, true)
        _check(menu._draft == values and menu._labels[7] == "Unbound", "limits and blank controls")

func _run() -> void:
    viewport.size = Vector2i(960, 540)
    viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
    root.add_child(viewport)
    viewport.add_child(menu)
    menu.back.connect(func() -> void: cancelled += 1)
    menu.accept.connect(func(values: Dictionary) -> void: submissions.append(values))
    menu.hide()
    menu.show_calibration("classic", Preferences.DEFAULTS, Bindings.defaults(), true)
    menu.show()
    await process_frame
    await process_frame
    _check(menu.size == Vector2(960, 540), "fill host")
    _welcome()
    _remaps()
    _transitions()
    _invalid()
    viewport.size = Vector2i(1600, 720)
    menu.show_calibration("free", Preferences.DEFAULTS, Bindings.defaults(), false)
    await process_frame
    _click(120, 590)
    _released("side margin")
    # 960 × 540 fits at 4/3 scale, with a 160 px margin on each side.
    _click(568, 513)
    _check(menu._draft.sensitivity == 31, "scaled mouse edit")
    _click(533, 590)
    _check(menu._running, "scaled start")
    _edge(KEY_A, true)
    viewport.remove_child(menu)
    _released("tree exit")
    menu.free()
    viewport.queue_free()
    await process_frame
    if not failed:
        print("QR_CALIBRATION_OK")
    quit(1 if failed else 0)
