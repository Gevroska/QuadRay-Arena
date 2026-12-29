# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# Synthetic viewport events only. No storage, match or private data.
const Controls := preload("res://controls.gd")
const Bindings := preload("res://bindings.gd")
var viewport := SubViewport.new()
var menu := Controls.new()
var submissions: Array = []
var cancelled := 0
var failed := false

func _initialize() -> void:
    _run.call_deferred()

func _check(condition: bool, label: String) -> void:
    if not condition:
        failed = true
        push_error("Controls check failed: " + label)

func _key(code: Key, echo := false, physical: Key = KEY_NONE) -> void:
    for down in [true, false]:
        var event := InputEventKey.new()
        event.keycode = code
        event.physical_keycode = physical if physical != KEY_NONE else code
        event.pressed = down
        event.echo = echo
        viewport.push_input(event, true)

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

func _key_edge(code: Key, down: bool, held: Key = KEY_NONE) -> void:
    var event := InputEventKey.new()
    event.keycode = code
    event.physical_keycode = code
    event.pressed = down
    event.alt_pressed = held == KEY_ALT
    event.ctrl_pressed = held == KEY_CTRL
    event.shift_pressed = held == KEY_SHIFT
    viewport.push_input(event, true)

func _modifiers() -> void:
    var blank := Bindings.defaults()
    blank.fill(0)
    menu.show_controls("classic", "Pilot", blank)
    _key(KEY_ENTER)
    _key_edge(KEY_ALT, true, KEY_ALT)
    _key_edge(KEY_TAB, true, KEY_ALT)
    _check(menu._target == -1 and menu._draft == blank, "Alt+Tab cancels without binding either key")
    root.focus_exited.emit()
    _key_edge(KEY_TAB, false, KEY_ALT)
    _key_edge(KEY_ALT, false)
    _check(menu._draft == blank, "shortcut releases cannot bind")
    _key(KEY_ENTER)
    _key_edge(KEY_ALT, true, KEY_ALT)
    root.focus_exited.emit()
    _key(KEY_ENTER)
    _key_edge(KEY_ALT, false)
    _check(menu._target == 0 and menu._draft == blank, "focus loss before Tab discards Alt")
    _key_edge(KEY_J, true, KEY_CTRL)
    _key_edge(KEY_J, false, KEY_CTRL)
    _check(menu._target == -1 and menu._draft == blank, "ignore a shortcut with Ctrl already held")
    for modifier in [KEY_SHIFT, KEY_CTRL, KEY_ALT]:
        _key(KEY_ENTER)
        _key_edge(modifier, true, modifier)
        _check(menu._target == 0 and menu._draft == blank, "wait for modifier release")
        _key_edge(modifier, false)
        _check(menu._target == -1 and menu._draft[0] == modifier and Bindings.valid(menu._draft),
                "bind lone modifier on release")
        _key(KEY_DELETE)

func _keyboard() -> void:
    var original := Bindings.defaults()
    original.make_read_only()
    menu.show_controls("classic", "Pilot", original)
    for slot in 46:
        if slot in [16, 32]:
            _key(KEY_PAGEDOWN)
        _key(KEY_ENTER)
        _check(menu._target == slot, "keyboard access to slot %d" % slot)
        _key(KEY_ESCAPE)
        _key(KEY_TAB)
        _key(KEY_TAB)
    _check(menu._draft == original and cancelled == 0, "escape aborts capture only")
    _key(KEY_PAGEUP)
    _key(KEY_PAGEUP)
    _key(KEY_RIGHT)
    _key(KEY_RIGHT)
    _key(KEY_SPACE)
    _key(KEY_SPACE, true)
    _key(KEY_F6)
    _check(menu._target == 1 and menu._draft == original and not menu._error.is_empty(),
            "ignore echo and reject reserved keys")
    _key(KEY_A, false, KEY_Q)
    var changed := original.duplicate()
    changed[1] = KEY_Q
    _check(menu._draft == changed and original == Bindings.defaults(), "physical key and draft isolation")
    _key(KEY_DELETE)
    _check(menu._draft == original, "clear only the alternate")
    _key(KEY_LEFT)
    _key(KEY_LEFT)
    _key(KEY_BACKSPACE)
    _key(KEY_ENTER)
    _key(KEY_UP)
    changed = original.duplicate()
    changed[0] = KEY_UP
    _check(menu._draft == changed, "bind a navigation key")
    _click(820, 442)
    _key(KEY_ESCAPE)
    _click(820, 442)
    _check(submissions == [changed] and cancelled == 0, "single pending submission")
    if not submissions.is_empty():
        submissions[0][0] = 0
    submissions.clear()
    menu.show_error("Could not save controls.")
    _check(not menu._error.is_empty() and menu._draft == changed, "failed save retains draft")
    _key(KEY_ENTER, true)
    _check(submissions.is_empty(), "echo cannot retry")
    _key(KEY_KP_ENTER)
    _check(submissions == [changed], "retry independent snapshot")
    submissions.clear()

func _weapon_names() -> void:
    var names := ["Gauntlet", "Machinegun", "Shotgun", "Grenade Launcher", "Rocket Launcher",
            "Lightning Gun", "Railgun", "Plasma Gun", "BFG10K"]
    var words := Bindings.action_words()
    var font := ThemeDB.fallback_font
    for i in names.size():
        var title: String = names[i]
        var action := 12 + i
        _check(words.get("weapon%d" % (i + 1)) == action and Bindings.title(action) == title,
                "weapon command and title for " + title)
        _check(font.get_string_size(title, HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x <= 240,
                "action column fits " + title)
        for alternate in 2:
            var label := menu._slot_name(2 * (action - 1) + alternate)
            var prompt := menu._binding_prompt(2 * (action - 1) + alternate)
            _check(prompt.begins_with(label) and font.get_string_size(prompt,
                    HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x <= 856, "prompt fits " + label)
            _check(label == title + ("  /  Primary" if alternate == 0 else "  /  Alternate"),
                    "weapon slot for " + title)
            _check(font.get_string_size(label, HORIZONTAL_ALIGNMENT_LEFT, -1, 18).x <= 320
                    and menu._bold.get_string_size(label, HORIZONTAL_ALIGNMENT_LEFT, -1, 18).x <= 320,
                    "both conflict rows fit " + label)
    for mode: String in ["classic", "free", "live"]:
        menu.show_controls(mode, "Pilot", Bindings.defaults())
        _key(KEY_PAGEDOWN)
        _click(700, 325)
        _key(KEY_9)
        _check(menu.is_confirming() and menu._slot_name(menu._target) == "Grenade Launcher  /  Alternate"
                and menu._slot_name(menu._source) == "BFG10K  /  Primary",
                "cross-page weapon conflict in " + mode)
        _key(KEY_ESCAPE)
        _check(menu._draft == Bindings.defaults(), "cancel weapon conflict in " + mode)

func _weapon_retry() -> void:
    var original := Bindings.defaults()
    menu.show_controls("classic", "Pilot", original, true)
    _key(KEY_PAGEDOWN)
    _click(700, 325)
    _key(KEY_F6)
    _check(menu._target == 29 and menu._draft == original and submissions.is_empty(),
            "reserved key leaves Grenade Launcher alternate capture active")
    _check(menu._error.begins_with("Grenade Launcher  /  Alternate") and "Try" in menu._error
            and ThemeDB.fallback_font.get_string_size(menu._error, HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x <= 856,
            "retry message keeps the weapon name and slot in view")
    _key(KEY_J)
    _click(820, 442)
    var expected := original.duplicate()
    expected[29] = KEY_J
    _check(menu._error.is_empty() and submissions == [expected], "retry applies only the new alternate")
    if submissions.size() == 1:
        var router := Bindings.new()
        var key := InputEventKey.new()
        key.physical_keycode = KEY_J
        key.pressed = true
        _check(router.configure(submissions[0]) and router.route(key) == [Vector2i(15, 1)],
                "retry selects Grenade Launcher")
        key.pressed = false
        _check(router.route(key) == [Vector2i(15, 0)], "retry releases Grenade Launcher")
    submissions.clear()

func _conflicts() -> void:
    var original := Bindings.defaults()
    menu.show_controls("free", "Pilot", original)
    _key(KEY_ENTER)
    _key(KEY_ENTER)
    _check(menu.is_confirming() and menu._source == 42 and menu._focus == "keep"
            and menu._draft == original, "cross-page conflict keeps both slots untouched")
    _key(KEY_ENTER)
    _check(not menu.is_confirming() and menu._draft == original, "default decision keeps bindings")
    _key(KEY_ENTER)
    _key(KEY_W)
    _check(not menu.is_confirming() and menu._target == -1, "same slot is not a conflict")
    _key(KEY_ENTER)
    _key(KEY_ENTER)
    _key(KEY_TAB)
    _check(menu._focus == "swap", "swap follows the safe default")
    _key(KEY_TAB)
    _key(KEY_ENTER, true)
    _check(menu._focus == "move" and menu._draft == original, "echo cannot replace")
    _key(KEY_ENTER)
    var changed := original.duplicate()
    changed[0] = KEY_ENTER
    changed[42] = 0
    _check(menu._draft == changed and Bindings.valid(changed), "move binding and clear old slot")
    _click(140, 442)
    _check(menu._draft == original and submissions.is_empty(), "restore draft only")
    _click(500, 442)
    _click(500, 442)
    _click(700, 325)
    _key(KEY_E)
    _check(menu._source == 44 and menu._target == 45, "same action conflict on final row")
    _key(KEY_ESCAPE)
    _check(menu._draft == original and menu._focus == "set45" and cancelled == 0, "cancel conflict")
    _click(300, 442)
    _check(menu._sheet == 1, "previous page")

func _swaps() -> void:
    var original := Bindings.defaults()
    original[1] = KEY_J
    original[43] = KEY_K
    original.make_read_only()
    menu.show_controls("classic", "Pilot", original, true)
    _click(700, 109)
    _key(KEY_K)
    await process_frame
    var changed := original.duplicate()
    changed[1] = KEY_K
    changed[43] = KEY_J
    _check(menu._actions == ["keep", "swap", "move"] and menu._focus == "keep"
            and menu._conflict_preview("swap") == changed and menu._draft == original,
            "preview cross-page alternate swap without editing")
    _key(KEY_RIGHT)
    _key(KEY_PAGEDOWN)
    _key(KEY_ENTER)
    _check(menu._sheet == 0 and menu._focus == "set1" and menu._draft == changed
            and Bindings.valid(changed) and original[1] == KEY_J and submissions.is_empty(),
            "swap only selected slots and return to the target")
    _key(KEY_ENTER)
    _key(KEY_W)
    _mouse(644, 339, true)
    _mouse(824, 339, false)
    _check(menu.is_confirming() and menu._draft == changed, "drag cannot change decision")
    _mouse(644, 339, true)
    root.focus_exited.emit()
    _mouse(644, 339, false)
    _check(not menu.is_confirming() and menu._draft == changed and menu._focus == "set1",
            "focus loss abandons only the pending swap")
    _key(KEY_ENTER)
    _key(KEY_W)
    _click(644, 339)
    changed[0] = KEY_K
    changed[1] = KEY_W
    _check(menu._draft == changed and Bindings.valid(changed) and submissions.is_empty(),
            "swap primary and alternate for one action")
    _click(820, 442)
    _check(submissions == [changed] and original[0] == KEY_W and original[43] == KEY_K,
            "apply submits the combined draft and preserves caller data")
    submissions.clear()

func _wheel() -> void:
    var blank := Bindings.defaults()
    blank.fill(0)
    for slot in 46:
        menu.show_controls("live", "Pilot", blank)
        for _page in (slot >> 4):
            _key(KEY_PAGEDOWN)
        _click(400 if slot % 2 == 0 else 700, 109 + ((slot >> 1) % 8) * 36)
        var wheel := MOUSE_BUTTON_WHEEL_UP if slot % 2 == 0 else MOUSE_BUTTON_WHEEL_DOWN
        _click(820, 442, wheel)
        var expected := blank.duplicate()
        if slot >= 18 and slot <= 39:
            expected[slot] = -wheel
        else:
            _check(menu._target == slot and menu._draft == blank and "weapon selection" in menu._error,
                    "wheel rejected without leaving capture at slot %d" % slot)
            _check(menu._error.begins_with(menu._slot_name(slot)) and
                    ThemeDB.fallback_font.get_string_size(menu._error, HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x <= 856,
                    "wheel retry fits and identifies slot %d" % slot)
            _key(KEY_J)
            expected[slot] = KEY_J
        _check(menu._draft == expected and Bindings.valid(menu._draft) and menu._target == -1
                and submissions.is_empty(), "wheel rule and retry at slot %d" % slot)
    var original := Bindings.defaults()
    menu.show_controls("classic", "Pilot", original)
    _key(KEY_ENTER)
    _click(820, 442, MOUSE_BUTTON_WHEEL_UP)
    _check(menu._target == 0 and not menu.is_confirming() and menu._draft == original,
            "reject before offering to move an existing wheel binding")
    _key(KEY_ESCAPE)
    _key(KEY_PAGEDOWN)
    _click(400, 145)
    _key(KEY_W)
    _check(menu._actions == ["keep", "move"], "never offer a wheel step for movement")
    _key(KEY_LEFT)
    _key(KEY_RIGHT)
    _key(KEY_ENTER)
    _check(menu._draft == original, "restricted swap defaults to cancel")
    _click(400, 145)
    _click(644, 339, MOUSE_BUTTON_WHEEL_DOWN)
    _click(644, 339)
    _check(menu._draft[18] == -MOUSE_BUTTON_WHEEL_DOWN and menu._draft[20] == -MOUSE_BUTTON_WHEEL_UP
            and Bindings.valid(menu._draft), "swap two legal weapon wheel bindings")
    _click(140, 442)
    _click(700, 217)
    _click(820, 442, MOUSE_BUTTON_WHEEL_UP)
    _check(menu.is_confirming() and menu._source == 18 and menu._draft == original,
            "confirm wheel move to weapon alternate")
    _click(824, 339)
    _check(menu._draft[18] == 0 and menu._draft[23] == -MOUSE_BUTTON_WHEEL_UP
            and Bindings.valid(menu._draft), "valid weapon wheel reassignment")

func _pointer() -> void:
    var blank := Bindings.defaults()
    blank.fill(0)
    menu.show_controls("live", "Pilot", blank)
    var changed := blank.duplicate()
    var buttons := [MOUSE_BUTTON_LEFT, MOUSE_BUTTON_RIGHT, MOUSE_BUTTON_MIDDLE,
            MOUSE_BUTTON_XBUTTON1, MOUSE_BUTTON_XBUTTON2]
    for i in buttons.size():
        _click(400, 109 + i * 36)
        _click(820, 442, buttons[i])
        changed[2 * i] = -buttons[i]
        _check(menu._draft == changed and submissions.is_empty(), "capture over Apply %d" % i)
    _click(700, 109)
    _mouse(700, 109, true, MOUSE_BUTTON_LEFT, true)
    _mouse(700, 109, false)
    _check(menu._target == 1 and not menu.is_confirming(), "double click cannot bind")
    _click(824, 339)
    _check(menu._actions == ["keep", "move"] and menu._draft == changed,
            "empty target offers only cancel and replace, stale release cannot confirm")
    _click(644, 339)
    _check(menu._draft == changed and menu._focus == "set1", "pointer cancel restores target focus")
    _key(KEY_ENTER)
    _click(824, 339)
    _click(824, 339)
    changed[0] = 0
    changed[1] = -MOUSE_BUTTON_LEFT
    _check(menu._draft == changed, "pointer reassign")
    _click(875, 109)
    changed[1] = 0
    _check(menu._draft == changed, "pointer clear")
    _mouse(400, 109, true)
    _mouse(700, 109, false)
    _check(menu._target == -1, "drag between slots")
    _click(400, 109)
    root.focus_exited.emit()
    _key(KEY_J)
    _check(menu._target == -1 and menu._draft == changed, "focus loss abandons capture")
    _mouse(820, 442, true)
    menu.show_controls("classic", "Other", Bindings.defaults())
    _mouse(820, 442, false)
    _check(submissions.is_empty(), "stale release on entry")
    _click(400, 109)
    _key(KEY_A)
    menu.hide()
    _key(KEY_ESCAPE)
    _click(820, 442)
    menu.show()
    _check(not menu.is_confirming() and menu._target == -1 and cancelled == 0
            and submissions.is_empty(), "hide abandons conflict and ignores input")

func _run() -> void:
    viewport.size = Vector2i(960, 540)
    viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
    root.add_child(viewport)
    viewport.add_child(menu)
    menu.apply.connect(func(values: Array) -> void: submissions.append(values))
    menu.back.connect(func() -> void: cancelled += 1)
    menu.show_controls("classic", "Pilot", Bindings.defaults())
    await process_frame
    await process_frame
    _check(menu.size == Vector2(960, 540), "fill host")
    _keyboard()
    _modifiers()
    _weapon_names()
    _weapon_retry()
    _conflicts()
    await _swaps()
    _wheel()
    _pointer()
    var invalid := Bindings.defaults()
    invalid[1] = invalid[0]
    menu.show_controls("classic", "Other", invalid)
    _key(KEY_PAGEDOWN)
    _check(menu._actions == ["cancel"], "invalid input allows only cancel")
    _click(820, 442)
    menu.show_controls("unknown", "Other", Bindings.defaults())
    _key(KEY_ESCAPE, true)
    _key(KEY_ESCAPE)
    _check(cancelled == 2 and submissions.is_empty(), "invalid entry never submits")
    viewport.size = Vector2i(1600, 720)
    var expected := Bindings.defaults()
    menu.show_controls("classic", "Other", expected)
    await process_frame
    _click(120, 590)
    _click(1093, 145)
    _key(KEY_J)
    _click(1093, 145)
    _key(KEY_A)
    _click(1139, 452)
    _check(menu.is_confirming(), "scaled gap between swap and replace")
    _click(1019, 452)
    _click(1253, 590)
    expected[1] = KEY_A
    expected[2] = KEY_J
    _check(submissions == [expected] and cancelled == 2, "scaled hits and side margin")
    viewport.queue_free()
    await process_frame
    if not failed:
        print("QR_CONTROLS_OK")
    quit(1 if failed else 0)
