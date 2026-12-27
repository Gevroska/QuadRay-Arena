# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# Standalone synthetic project. No gameplay, extensions, files or content.
const Front := preload("res://front.gd")
const RUNNING := "Gameplay continues while this menu is open."
var stage := SubViewport.new()
var menu: Front
var events: Array[String] = []
var failed := false

func _initialize() -> void:
    _run.call_deferred()

func _check(condition: bool, label: String) -> void:
    if not condition:
        failed = true
        push_error("Menu check failed: " + label)

func _expect(value: String) -> void:
    _check(events.size() == 1 and events[0] == value, value)
    events.clear()

func _key_edge(code: Key, down: bool, echo := false) -> void:
    var event := InputEventKey.new()
    event.keycode = code
    event.pressed = down
    event.echo = echo
    stage.push_input(event, true)

func _key(code: Key, echo := false) -> void:
    _key_edge(code, true, echo)
    _key_edge(code, false)

func _mouse(point: Vector2, down: bool, twice := false) -> void:
    var event := InputEventMouseButton.new()
    event.position = point
    event.global_position = point
    event.button_index = MOUSE_BUTTON_LEFT
    event.button_mask = MOUSE_BUTTON_MASK_LEFT if down else 0
    event.pressed = down
    event.double_click = twice
    stage.push_input(event, true)

func _click(x: int, y: int) -> void:
    _mouse(Vector2(x, y), true)
    _mouse(Vector2(x, y), false)

func _run() -> void:
    stage.size = Vector2i(960, 540)
    stage.render_target_update_mode = SubViewport.UPDATE_ALWAYS
    root.add_child(stage)
    var host := Node.new()
    stage.add_child(host)
    menu = Front.new()
    host.add_child(menu)
    menu.launch.connect(func(profile: String, preset: String) -> void:
        events.append(profile + "/" + preset))
    menu.content_requested.connect(func(profile: String, preset: String) -> void:
        events.append("content/" + profile + "/" + preset))
    menu.setup_requested.connect(func(profile: String, preset: String) -> void:
        events.append("setup/" + profile + "/" + preset))
    menu.players_requested.connect(func(profile: String, preset: String) -> void:
        events.append("players/" + profile + "/" + preset))
    menu.single_player.connect(func(preset: String) -> void: events.append("campaign/" + preset))
    menu.skirmish_requested.connect(func(preset: String) -> void: events.append("skirmish/" + preset))
    menu.locate.connect(func(profile: String) -> void: events.append("locate/" + profile))
    menu.cancel_loading.connect(func() -> void: events.append("cancel"))
    menu.resume.connect(func() -> void: events.append("resume"))
    menu.restart.connect(func() -> void: events.append("restart"))
    menu.leave.connect(func() -> void: events.append("leave"))
    menu.exit_game.connect(func() -> void: events.append("quit"))
    await process_frame
    await process_frame
    _check(menu.size == Vector2(960, 540), "fill host")
    var content := menu._bounds["content"]
    _check(content.position.y > 137 and content.end.y <= 188, "Content clears title and profiles")
    _check(menu._bold.get_string_size(Front.LABEL.content, HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x
            <= content.size.x - 16, "Content label fits")
    for action in menu._actions:
        if action != "content":
            _check(not content.intersects(menu._bounds[action]), "Content clears " + action)
    var rendered := DisplayServer.get_name() != "headless"
    if rendered:
        var image := stage.get_texture().get_image()
        if image == null or image.get_size() != stage.size:
            _check(false, "viewport readback")
        else:
            _check(image.get_pixel(716, 220).g > 0.6, "seal center")
            _check(image.get_pixel(112, 404).r > 0.7, "primary action")
            _check(image.get_pixel(20, 20).r < 0.3, "steel background")
    _key(KEY_ENTER)
    _expect("classic/faithful")
    _click(338, 413)
    _expect("skirmish/faithful")
    menu.show_fault("SYNTHETIC", "Check the roster", false, true)
    _key(KEY_ENTER)
    _expect("skirmish/faithful")
    _key(KEY_ESCAPE)
    _click(220, 413)
    _expect("campaign/faithful")
    menu.show_fault("SYNTHETIC", "Check the catalog", true)
    _key(KEY_ENTER)
    _expect("campaign/faithful")
    _key(KEY_ESCAPE)
    for i in 3:
        for j in 3:
            var selection: String = ["classic", "free", "live"][i] + "/" + ["faithful", "enhanced", "rt"][j]
            _click(120 + i * 144, 220)
            _click(120 + j * 144, 316)
            _click(408, 168)
            _expect("content/" + selection)
            _click(850, 380)
            _expect("setup/" + selection)
            _click(640, 380)
            _expect("players/" + selection)
            _click(112, 413)
            _expect(selection)
    _click(408, 220)
    _key(KEY_UP)
    _key(KEY_ENTER)
    _key(KEY_ENTER, true)
    _expect("content/live/rt")
    menu.hide()
    menu.show_home("live", "rt")
    menu.show()
    _mouse(content.get_center(), true, true)
    _mouse(content.get_center(), false)
    _check(events.is_empty() and menu._focus == "play", "ignore second click on return home")
    _mouse(Vector2(400, 413), true)
    _mouse(Vector2(90, 413), false)
    _key(KEY_ENTER, true)
    _check(events.is_empty(), "drag cancellation and key repeat")
    menu.show_loading("Leaving match", false)
    await process_frame
    _click(410, 413)
    _key(KEY_ENTER)
    _key(KEY_ESCAPE)
    _check(events.is_empty() and menu._actions.is_empty(), "mandatory loading")
    menu.show_loading("Preparing match")
    await process_frame
    _key(KEY_ESCAPE, true)
    _check(events.is_empty(), "held escape during loading")
    _key(KEY_ESCAPE)
    _key(KEY_ESCAPE)
    _click(410, 413)
    _expect("cancel")
    _check(menu._page == Front.Page.LOADING, "wait for cancellation by host")
    menu.show_loading("Preparing match")
    _click(410, 413)
    _expect("cancel")
    menu.show_fault("SYNTHETIC", "Check the selected content. ".repeat(18))
    await process_frame
    _key(KEY_PAGEDOWN)
    _check(menu._scroll > 0, "scroll forward")
    _key(KEY_PAGEUP)
    _check(menu._scroll == 0, "scroll back")
    _key(KEY_ENTER)
    _expect("live/rt")
    _key(KEY_RIGHT)
    _key(KEY_SPACE)
    _expect("locate/live")
    _click(120, 415)
    _expect("live/faithful")
    _key(KEY_ESCAPE)
    _key(KEY_ENTER)
    _expect("live/faithful")
    menu.show_home("free", "rt")
    menu.show_fault("SYNTHETIC", "Bundled files missing.")
    await process_frame
    _check(not menu._actions.has("locate"), "Free has no external content")
    _click(370, 352)
    _expect("free/rt")
    _key(KEY_DOWN)
    _key(KEY_ENTER)
    _expect("free/faithful")
    _key(KEY_RIGHT)
    _key(KEY_ENTER)
    _key(KEY_ENTER)
    _expect("free/faithful")
    # A press may change pages before its matching release arrives.
    for code in [KEY_ENTER, KEY_KP_ENTER, KEY_SPACE]:
        menu.show_home("classic", "enhanced")
        _key_edge(code, true)
        _expect("classic/enhanced")
        menu.show_loading("Preparing match")
        _key_edge(code, false)
        _check(events.is_empty(), "action release after launch")
    menu.show_home("classic", "enhanced")
    _mouse(Vector2(410, 413), true)
    menu.show_loading("Preparing match")
    _mouse(Vector2(410, 413), false)
    _check(events.is_empty(), "mouse release after page change")
    menu.show_home("classic", "enhanced")
    _mouse(Vector2(410, 390), true)
    menu.show_pause()
    _check(menu._pause_status() == RUNNING, "opening the menu does not imply a pause")
    _mouse(Vector2(410, 390), false)
    _check(events.is_empty() and menu._focus == "resume", "overlapping quit buttons")
    menu.hide()
    _key_edge(KEY_ESCAPE, true)
    menu.show_pause()
    menu.show()
    _key_edge(KEY_ESCAPE, false)
    _mouse(Vector2(410, 370), false)
    _check(events.is_empty() and menu._focus == "resume", "opening input release")
    await process_frame
    _key(KEY_ESCAPE)
    _expect("resume")
    _key(KEY_DOWN)
    menu.set_paused(true)
    await process_frame
    _check(menu._pause_status() == "Match paused." and menu._focus == "restart",
            "pause acknowledgement preserves selection")
    _key(KEY_ENTER)
    _expect("restart")
    menu.show_confirmation("restart")
    await process_frame
    _check(menu._pause_status() == "Match paused." and menu._focus == "resume",
            "confirmation keeps the applied pause")
    _key(KEY_RIGHT)
    menu.set_paused(false)
    await process_frame
    _check(menu._pause_status() == RUNNING and menu._focus == "restart" and menu.is_confirming(),
            "pause withdrawal preserves the pending decision")
    _key(KEY_ENTER)
    _expect("restart")
    menu.set_paused(true)
    menu.show_pause()
    _check(menu._pause_status() == "Match paused.", "pause applied before opening")
    menu.set_paused(false)
    _key(KEY_DOWN)
    _key(KEY_TAB)
    _key(KEY_ENTER)
    _expect("leave")
    _click(410, 370)
    _expect("quit")
    for action in ["restart", "leave", "quit"]:
        menu.show_pause()
        _check(not menu.is_confirming(), "pause is a request")
        menu.show_confirmation(action)
        await process_frame
        _check(menu.is_confirming() and menu._focus == "resume", "safe default")
        _check(menu._pause_status() == RUNNING, "unpaused confirmation")
        _click(150, 310)
        _click(150, 370)
        _click(410, 370)
        _key(KEY_ENTER, true)
        _check(events.is_empty(), "pause double click and held enter")
        _key(KEY_ENTER)
        _expect("resume")
        menu.show_confirmation(action)
        _key(KEY_RIGHT)
        _key(KEY_ESCAPE)
        _expect("resume")
        menu.show_confirmation(action)
        _key(KEY_TAB)
        _key(KEY_ENTER)
        _key(KEY_ENTER)
        _click(390, 430)
        _expect(action)
        _check(menu.is_confirming(), "confirmation identity survives dispatch")
        menu.show_confirmation(action)
        _click(390, 430)
        _click(390, 430)
        _key(KEY_ESCAPE)
        _expect(action)
    menu.show_confirmation("leave")
    _mouse(Vector2(390, 430), true)
    menu.hide()
    menu.show()
    _mouse(Vector2(390, 430), false)
    _check(events.is_empty() and menu._focus == "resume", "discard hidden confirmation press")
    _click(160, 430)
    _expect("resume")
    menu.show_confirmation("invalid")
    _check(not menu.is_confirming(), "invalid confirmation returns to pause")
    menu.hide()
    _key(KEY_ESCAPE)
    _click(410, 370)
    _check(events.is_empty(), "hidden input")
    stage.size = Vector2i(1600, 720)
    menu.show_home("free", "enhanced")
    menu.show()
    await process_frame
    _check(menu.size == Vector2(1600, 720), "wide host")
    _click(60, 550)
    _check(events.is_empty(), "wide margin")
    _click(416, 550)
    _expect("free/enhanced")
    menu.free_only = true
    menu.show_home("classic", "faithful")
    _key(KEY_ENTER)
    _expect("free/faithful")
    _check("classic" not in menu._actions and "live" not in menu._actions, "Free only")
    _click(704, 224)
    _expect("content/free/faithful")
    _key(KEY_LEFT)
    _key(KEY_TAB)
    _key(KEY_SPACE)
    _expect("content/free/faithful")
    stage.queue_free()
    await process_frame
    if not failed:
        print("QR_UI_OK profiles=3 presets=3 readback=", rendered)
    quit(1 if failed else 0)
