# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# Synthetic inputs and signal capture only. Never print field or signal values.
const PanelScript := preload("res://lan.gd")
var viewport := SubViewport.new()
var panel := PanelScript.new()
var requests: Array = []
var backs := 0
var failed := false

func _initialize() -> void:
    _run.call_deferred()

func _check(condition: bool, label: String) -> void:
    if not condition:
        failed = true
        push_error("LAN menu check failed: " + label)

func _open() -> void:
    panel.show_peer("free", "Synthetic", "Tournament")
    panel.show()

func _empty() -> bool:
    return panel._values.is_empty() and panel._actions.is_empty() and panel._lines.is_empty() \
            and panel._context.is_empty() and panel._held.is_empty() and not panel._busy

func _key(code: Key, unicode := 0, shift := false, echo := false) -> void:
    for down in [true, false]:
        var event := InputEventKey.new()
        event.keycode = code
        event.unicode = unicode
        event.pressed = down
        event.echo = echo
        event.shift_pressed = shift
        viewport.push_input(event, true)

func _type(value: String) -> void:
    for i in value.length():
        _key(KEY_NONE, value.unicode_at(i))

func _mouse(action: String, down: bool) -> void:
    var event := InputEventMouseButton.new()
    event.position = panel._origin() + panel._bounds[action].get_center() * panel._zoom()
    event.global_position = event.position
    event.button_index = MOUSE_BUTTON_LEFT
    event.button_mask = MOUSE_BUTTON_MASK_LEFT if down else 0
    event.pressed = down
    viewport.push_input(event, true)

func _click(action: String) -> void:
    _mouse(action, true)
    _mouse(action, false)

func _invalid() -> void:
    _open()
    _click("check")
    _check(panel._focus == "local" and not panel._lines.is_empty(), "require local address")
    panel._values.local = "10.0.0.1"
    for bad in ["", "10.0.0.1", "10.0.0.0", "10.1.1.255", "10.0.0.256", "10..1.1",
            "10.1.1", "10.1.1.1.1", "10.00.1.2", "10.-1.1.2", "10.+1.1.2", "10.1.1.2 ",
            "localhost", "::1", "127.0.0.1", "127.0.0.3", "172.15.0.1", "172.32.0.1",
            "192.169.0.1", "169.254.1.1", "192.0.2.1", "0.0.0.0", "224.1.1.1"]:
        panel._values.peer = bad
        _click("check")
        _check(panel._focus == "peer" and not panel._busy and requests.is_empty(), "invalid peer")
    panel._values.peer = "192.168.1.2"
    for bad in ["", "0", "1023", "01024", "65536", "123456", "1024x", "+1024"]:
        panel._values.port = bad
        _click("check")
        _check(panel._focus == "port" and not panel._busy and requests.is_empty(), "invalid port")
    for port in [1024, 65535]:
        panel._values.local = "172.16.0.1"
        panel._values.peer = "172.31.255.254"
        panel._values.port = str(port)
        _click("check")
        _check(requests == [["host", "172.16.0.1", "172.31.255.254", port]], "host bounds")
        requests.clear()
        panel.show_status("Ready", false)

func _keyboard() -> void:
    _open()
    _check(panel._values == {"local": "", "peer": "", "port": "27980"}, "fresh draft")
    _key(KEY_TAB, 0, true)
    _key(KEY_ENTER)
    _check(panel._role == "spectate" and panel._focus == "local", "keyboard role")
    _type("ab+/-")
    _key(KEY_KP_1)
    _key(KEY_KP_0)
    _key(KEY_KP_PERIOD)
    _type("0.0.4")
    _key(KEY_LEFT)
    _key(KEY_DELETE)
    _type("2")
    _key(KEY_HOME)
    _key(KEY_RIGHT)
    _type("9")
    _key(KEY_BACKSPACE)
    _key(KEY_END)
    _key(KEY_TAB)
    _type("192.168.0.5")
    _key(KEY_KP_ENTER)
    _key(KEY_DELETE, 0, true)
    _type("1.024")
    _key(KEY_TAB)
    _key(KEY_ENTER, 0, false, true)
    _mouse("check", true)
    _mouse("back", false)
    _check(requests.is_empty() and backs == 0, "ignore echo and drag")
    _key(KEY_ENTER)
    _check(requests == [["spectate", "10.0.0.2", "192.168.0.5", 1024]], "keyboard request")
    requests.clear()

func _busy() -> void:
    var before: Dictionary = panel._values.duplicate()
    _key(KEY_ENTER)
    _key(KEY_ESCAPE, 0, false, true)
    _type("33")
    for action in ["check", "join", "local", "Clear field", "Erase", "8"]:
        _click(action)
    _check(panel._busy and panel._values == before and panel._role == "spectate"
            and requests.is_empty() and backs == 0, "busy locks inputs and repeated submission")
    var status := "W".repeat(78)
    panel.show_status(status, true)
    _check(panel._lines.size() <= 2 and "".join(panel._lines) == status, "wide status fits")
    panel.show_status("Waiting for the host.\nKeep this menu open.", true)
    _check(panel._lines == ["Waiting for the host.", "Keep this menu open."], "two lines")
    _mouse("back", true)
    panel.show_status("Still checking…", true)
    _mouse("back", false)
    _key(KEY_ESCAPE)
    panel.show_status("Late result", false)
    _check(backs == 1 and _empty(), "cancel across status refresh and discard late result")

func _ping() -> void:
    _open()
    var samples := {"LAN_MATCH 0": "<1 ms", "LAN_MATCH 1": "1 ms",
            "LAN_MATCH 89999": "89999 ms", "LAN_MATCH": "unavailable"}
    for reply: String in samples:
        panel.show_status("Checking…", true)
        panel.show_match(reply)
        _check(not panel._busy and panel._lines == [
                "Build, gameplay modules, arena and game type match.",
                "Compatibility check ping was %s. No match has started." % samples[reply]],
                "complete compatibility result")
        for line in panel._lines:
            _check(panel._width(line) <= 856, "ping fits status panel")
    for bad in ["LAN_MATCH ", "LAN_MATCH  1", "LAN_MATCH 0 ", "LAN_MATCH 01", "LAN_MATCH +1",
            "LAN_MATCH -1", "LAN_MATCH -0", "LAN_MATCH 1.0", "LAN_MATCH 90000", "LAN_MATCH 100000",
            "LAN_MATCH 1 ms", "LAN_MATCH 1\n", "LAN_MATCH\t1", "LAN_MATCHED", "LAN_MATCH 1 2"]:
        panel.show_status("Checking…", true)
        panel.show_match(bad)
        _check(not panel._busy and panel._lines == ["Invalid LAN check result. Please try again."],
                "reject malformed ping")
    panel.show_status("Checking…", true)
    panel.show_match("LAN_MATCH 42")
    _click("join")
    _check(panel._lines.is_empty(), "role change clears ping")
    panel.show_status("Checking…", true)
    panel.show_match("LAN_MATCH 42")
    panel.hide()
    _check(_empty(), "hidden ping cleared")
    _open()
    panel.show_match("LAN_MATCH 42")
    _check(panel._lines.is_empty(), "ignore stale ping on return")

func _pointer() -> void:
    _open()
    _click("join")
    for digit in "127.0.0.2":
        _click(digit)
    _click("peer")
    for digit in "127.0.0.2":
        _click(digit)
    _click("Erase")
    _click("1")
    _click("port")
    _click("Clear field")
    for digit in "27980":
        _click(digit)
    _mouse("check", true)
    panel._reset_input()
    _mouse("check", false)
    _check(requests.is_empty(), "drop held click on focus loss")
    _click("check")
    _check(requests == [["join", "127.0.0.2", "127.0.0.1", 27980]], "mouse keypad")
    requests.clear()
    panel.show_match("LAN_MATCH 42")
    _check(not panel._busy and "42 ms" in " ".join(panel._lines), "finished check")
    _click("Erase")
    _check(panel._lines.is_empty(), "clear result on edit")
    _click("0")
    _click("check")
    _check(requests.size() == 1, "retry after completion")
    requests.clear()
    _key(KEY_ESCAPE)
    _check(backs == 2 and _empty(), "keyboard cancellation")

func _run() -> void:
    viewport.size = Vector2i(960, 540)
    viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
    root.add_child(viewport)
    viewport.add_child(panel)
    panel.check_peer.connect(func(role: String, local_ip: String, peer_ip: String, port: int) -> void:
        requests.append([role, local_ip, peer_ip, port]))
    panel.back.connect(func() -> void: backs += 1)
    _open()
    await process_frame
    await process_frame
    _invalid()
    _keyboard()
    await process_frame
    _busy()
    _ping()
    viewport.size = Vector2i(1600, 720)
    await process_frame
    _pointer()
    _open()
    _type("10.0.0.1")
    panel.hide()
    _key(KEY_ESCAPE)
    _check(backs == 2 and _empty(), "hidden draft and input")
    _open()
    _click("back")
    _check(backs == 3 and _empty(), "idle back")
    viewport.queue_free()
    await process_frame
    if not failed:
        print("QR_LAN_OK")
    quit(1 if failed else 0)
