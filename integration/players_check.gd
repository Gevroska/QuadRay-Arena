# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# The host is replaced by a read-only synthetic snapshot and a signal recorder.
const Players := preload("res://players.gd")
var viewport := SubViewport.new()
var menu := Players.new()
var events: Array[String] = []
var failed := false

func _initialize() -> void:
    _run.call_deferred()

func _check(condition: bool, label: String) -> void:
    if not condition:
        failed = true
        push_error("Player selector check failed: " + label)

func _expect(value: String) -> void:
    _check(events.size() == 1 and events[0] == value, value)
    events.clear()

func _key(code: Key, echo := false, unicode := 0) -> void:
    for down in [true, false]:
        var event := InputEventKey.new()
        event.keycode = code
        event.unicode = unicode
        event.pressed = down
        event.echo = echo
        viewport.push_input(event, true)

func _mouse(x: int, y: int, down: bool, double := false) -> void:
    var event := InputEventMouseButton.new()
    event.position = Vector2(x, y)
    event.global_position = event.position
    event.button_index = MOUSE_BUTTON_LEFT
    event.double_click = double
    event.button_mask = MOUSE_BUTTON_MASK_LEFT if down else 0
    event.pressed = down
    viewport.push_input(event, true)

func _click(x: int, y: int) -> void:
    _mouse(x, y, true)
    _mouse(x, y, false)

func _edit(value: String) -> void:
    menu._editor.text = value
    menu._editor.text_changed.emit(value)

func _run() -> void:
    viewport.size = Vector2i(960, 540)
    viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
    root.add_child(viewport)
    viewport.add_child(menu)
    menu.choose.connect(func(slot: int, label: String) -> void: events.append("%d/%s" % [slot, label]))
    menu.back.connect(func() -> void: events.append("back"))
    menu.appearance_requested.connect(func(slot: int) -> void: events.append("look/%d" % slot))
    var entries: Array = []
    for i in 8:
        var entry := {"name": "Pilot %d" % (i + 1), "available": i != 1,
                "recovered": i == 2, "used": i != 1 and i != 7}
        if i == 1:
            entry.name = ""
        elif i == 7:
            entry.name = "Player"
        entry.make_read_only()
        entries.append(entry)
    entries.make_read_only()
    menu.show_players("classic", 0, entries)
    await process_frame
    await process_frame
    _check(menu.size == Vector2(960, 540), "fill host")
    _click(100, 150)
    _check(menu._slot == 0 and menu._editor.text == "Pilot 1", "unreadable slot disabled")
    _key(KEY_DOWN)
    _key(KEY_ENTER)
    _check(menu._slot == 2 and menu._editor.text == "Pilot 3", "skip unavailable and select recovered")
    _key(KEY_ENTER, true)
    _check(events.is_empty(), "selection and repeated key do not submit")
    _key(KEY_F2)
    _check(menu._editor.has_focus(), "keyboard editing")
    _key(KEY_A, false, 65)
    _key(KEY_SPACE, false, 32)
    _key(KEY_B, false, 66)
    await process_frame
    _check(menu._editor.text == "A B", "type a name with an internal space")
    _key(KEY_TAB)
    _key(KEY_ENTER)
    _expect("look/2")
    _click(650, 283)
    _expect("look/2")
    _mouse(550, 429, true, true)
    _mouse(550, 429, false)
    _check(events.is_empty() and not menu._pending, "ignore second click after appearance")
    _check(menu._editor.text == "A B", "appearance preserves the name draft")
    _key(KEY_F2)
    for invalid in ["", "  ", "A".repeat(32), "a;b", "a/b", "é", "A^2"]:
        _edit(invalid)
        _key(KEY_ENTER)
        _click(620, 438)
        _check(not menu._error.text.is_empty() and events.is_empty(), "invalid name rejected")
    _edit("  a-Z_3. 4  ")
    _key(KEY_KP_ENTER)
    _click(620, 438)
    _key(KEY_ENTER)
    _expect("2/a-Z_3. 4")
    _check(entries[2].name == "Pilot 3", "draft isolated from caller")
    menu.show_error("Could not save this player.")
    _check(menu._editor.text.strip_edges() == "a-Z_3. 4" and not menu._error.text.is_empty(),
            "host error retains draft")
    _click(620, 438)
    _expect("2/a-Z_3. 4")

    menu.show_players("free", 1, entries)
    _click(650, 283)
    _check(events.is_empty(), "no Classic picker on other modes")
    _click(620, 438)
    _check(menu._slot == -1 and events.is_empty(), "unreadable selection cannot be applied")
    _click(100, 443)
    _click(100, 443)
    _check(menu._slot == 7 and menu._editor.text == "Player" and events.is_empty(),
            "double click only selects the last slot")
    _click(620, 177)
    _check(menu._editor.has_focus(), "mouse editing")
    _edit("W".repeat(31))
    _key(KEY_TAB)
    _key(KEY_SPACE)
    _expect("7/" + "W".repeat(31))

    menu.show_players("live", 2, entries)
    _check(menu._editor.text == "Pilot 3", "new snapshot replaces prior draft")
    _key(KEY_F2)
    _edit("A")
    _key(KEY_ESCAPE, true)
    _key(KEY_ESCAPE)
    _expect("back")
    _mouse(620, 438, true)
    menu.show_players("classic", 0, entries)
    _mouse(620, 438, false)
    _mouse(620, 438, true)
    _mouse(802, 438, false)
    _check(events.is_empty(), "stale and dragged releases ignored")
    _key(KEY_ENTER)
    _expect("0/Pilot 1")

    var blocked: Array = []
    for i in 8:
        blocked.append(entries[1])
    menu.show_players("classic", 0, blocked)
    _key(KEY_F2)
    _click(100, 101)
    _click(620, 438)
    _check(not menu._editor.visible and not menu._error.text.is_empty(), "no readable slot")
    _key(KEY_ENTER)
    _expect("back")
    menu.show_players("classic", 0, entries)
    menu.hide()
    _key(KEY_ESCAPE)
    _click(620, 438)
    _check(events.is_empty(), "hidden input")
    viewport.size = Vector2i(1600, 720)
    menu.show()
    await process_frame
    _click(60, 584)
    _click(293, 591)
    _click(986, 584)
    _expect("7/Player")
    menu.show_players("classic", 0, entries)
    _click(1260, 584)
    _expect("back")
    viewport.queue_free()
    await process_frame
    if not failed:
        print("QR_PLAYERS_OK")
    quit(1 if failed else 0)
