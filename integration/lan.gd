# SPDX-License-Identifier: GPL-2.0-or-later
extends "res://front.gd"

# Main thread only. The desktop owns visibility, revalidation, network work
# and cancellation. Results are only valid for the current visit.
signal back()
signal check_peer(role: String, local_ip: String, peer_ip: String, port: int)

const ROLES := ["host", "join", "spectate"]
const FIELDS := ["local", "peer", "port"]
const PAD := ["7", "8", "9", "4", "5", "6", "1", "2", "3", ".", "0", "Erase"]
const ORDER := ["host", "join", "spectate", "local", "peer", "port", "check", "back"]

var _context := ""
var _role := "host"
var _field := "local"
var _values: Dictionary[String, String] = {}
var _caret := 0
var _busy := false

func _init() -> void:
    _clear_visit()
    hidden.connect(_clear_visit)
    tree_exiting.connect(_clear_visit)

func _clear_visit() -> void:
    _begin(Page.HOME)
    _context = ""
    _values.clear()
    _role = "host"
    _field = "local"
    _caret = 0
    _busy = false

func show_peer(profile: String, arena: String, rule: String) -> void:
    _clear_visit()
    _context = _fit_field("%s    /    %s    /    %s" % [profile.to_upper(), rule, arena], 516)
    _values = {"local": "", "peer": "", "port": "27980"}
    for i in 3:
        _add(ROLES[i], 52 + i * 180, 136, 172, 42)
        _add(FIELDS[i], 224, 199 + i * 59, 360, 46)
    _add("Clear field", 774, 136, 134, 38)
    for i in PAD.size():
        _add(PAD[i], 614 + (i % 3) * 100, 185 + (i / 3) * 46, 94, 40)
    _add("back", 52, 428, 172, 46)
    _add("check", 614, 428, 294, 46)
    _focus = _field

func show_match(reply: String) -> void:
    if not _busy:
        return
    var ping := "unavailable"
    if reply != "LAN_MATCH":
        var sample := reply.trim_prefix("LAN_MATCH ")
        # String.to_int accepts partial numbers. Require the exact canonical reply.
        var ms := sample.to_int() if sample.length() <= 5 else -1
        if ms < 0 or ms >= 90000 or reply != "LAN_MATCH %d" % ms:
            show_status("Invalid LAN check result. Please try again.", false)
            return
        ping = "<1 ms" if ms == 0 else "%d ms" % ms
    show_status("Build, gameplay modules, arena and game type match.\n" +
            "Compatibility check ping was %s. No match has started." % ping, false)

func show_status(message: String, busy: bool) -> void:
    if _actions.is_empty():
        return
    if _busy != busy:
        _busy = busy
        # A second Enter after submission must not cancel the check.
        _focus = "" if busy else "check"
        _release()
    _lines.clear()
    for paragraph in message.left(160).split("\n", false):
        var line: String = paragraph.strip_edges()
        if _width(line) > 856:
            var count := line.length() - 1
            while _width(line.left(count)) > 856:
                count -= 1
            var space := line.left(count).rfind(" ")
            if space > 0 and _width(line.substr(space + 1)) <= 856:
                count = space
            _lines.append(line.left(count))
            line = line.substr(count).strip_edges()
        if not line.is_empty():
            _lines.append(_fit_field(line, 856))
    queue_redraw()

func _width(value: String, pixels := 16) -> float:
    return ThemeDB.fallback_font.get_string_size(value, HORIZONTAL_ALIGNMENT_LEFT, -1, pixels).x

static func _scope(address: String) -> String:
    if address in ["127.0.0.1", "127.0.0.2"]:
        return "loopback"
    var parts := address.split(".")
    if parts.size() != 4:
        return ""
    for part in parts:
        if part.is_empty() or part.length() > 3:
            return ""
        var number: int = part.to_int()
        if number < 0 or number > 255 or str(number) != part:
            return ""
    if parts[3] in ["0", "255"]:
        return ""
    if parts[0] == "10" or (parts[0] == "192" and parts[1] == "168") or (
            parts[0] == "172" and parts[1].to_int() in range(16, 32)):
        return "lan"
    return ""

func _select(action: String) -> void:
    _focus = action
    if action in FIELDS:
        _field = action
        _caret = _values[action].length()
    _release()

func _submit() -> void:
    for field in ["local", "peer"]:
        if _scope(_values[field]).is_empty():
            _select(field)
            show_status("Enter a private IPv4 address with four decimal numbers and no leading zeros.", false)
            return
    if _values.local == _values.peer:
        _select("peer")
        show_status("This PC and the other player need different addresses.", false)
        return
    if _scope(_values.local) != _scope(_values.peer):
        _select("peer")
        show_status("Use two private LAN addresses or the two loopback addresses.", false)
        return
    var port: int = _values.port.to_int()
    if port < 1024 or port > 65535 or str(port) != _values.port:
        _select("port")
        show_status("Enter the same host port on both PCs, from 1024 to 65535.", false)
        return
    show_status("Checking files with the other player…", true)
    check_peer.emit(_role, _values.local, _values.peer, port)

func _edit(key: String) -> void:
    var value := _values[_field]
    _focus = _field
    match key:
        "Clear field":
            value = ""
            _caret = 0
        "Erase":
            if _caret == 0:
                return
            _caret -= 1
            value = value.erase(_caret, 1)
        "Delete":
            if _caret >= value.length():
                return
            value = value.erase(_caret, 1)
        _:
            if key == "." and _field == "port":
                return
            # Keep one excess character so an overlong input cannot submit a valid prefix.
            if value.length() >= (6 if _field == "port" else 16):
                return
            value = value.insert(_caret, key)
            _caret += 1
    _values[_field] = value
    _lines.clear()
    _release()

func _activate(action: String) -> void:
    if action not in _actions or not is_visible_in_tree() or (_busy and action != "back"):
        return
    if action == "back":
        _clear_visit()
        back.emit()
    elif action == "check":
        _submit()
    elif action in ROLES:
        if _role != action:
            _lines.clear()
        _role = action
        _select(_field)
    elif action in FIELDS:
        _select(action)
    else:
        _edit(action)

func _input(event: InputEvent) -> void:
    if not is_visible_in_tree() or _actions.is_empty() or not event is InputEventKey:
        return
    get_viewport().set_input_as_handled()
    if not event.pressed or event.alt_pressed or event.ctrl_pressed or event.meta_pressed:
        return
    var key: Key = event.keycode
    _release()
    if key == KEY_ESCAPE:
        if not event.echo:
            _activate("back")
    elif _busy:
        if key == KEY_TAB:
            _select("back")
        elif not event.echo and key in [KEY_ENTER, KEY_KP_ENTER, KEY_SPACE]:
            _activate(_focus)
    elif key in [KEY_ENTER, KEY_KP_ENTER, KEY_SPACE]:
        if not event.echo:
            if _focus in FIELDS:
                _select(ORDER[ORDER.find(_focus) + 1])
            else:
                _activate(_focus)
    elif key in [KEY_TAB, KEY_UP, KEY_DOWN] or (key in [KEY_LEFT, KEY_RIGHT] and _focus not in FIELDS):
        var reverse: bool = key in [KEY_LEFT, KEY_UP] or (key == KEY_TAB and event.shift_pressed)
        _select(ORDER[posmod(ORDER.find(_focus) + (-1 if reverse else 1), ORDER.size())])
    elif _focus in FIELDS:
        match key:
            KEY_HOME: _caret = 0
            KEY_END: _caret = _values[_field].length()
            KEY_LEFT: _caret = maxi(0, _caret - 1)
            KEY_RIGHT: _caret = mini(_values[_field].length(), _caret + 1)
            KEY_BACKSPACE: _edit("Erase")
            KEY_DELETE: _edit("Clear field" if event.shift_pressed else "Delete")
            KEY_KP_PERIOD: _edit(".")
            _:
                var code: int = event.unicode
                if code == 0 and key >= KEY_KP_0 and key <= KEY_KP_9:
                    code = 48 + key - KEY_KP_0
                elif code == 0 and (key == KEY_PERIOD or (key >= KEY_0 and key <= KEY_9)):
                    code = key
                if code == 46 or (code >= 48 and code <= 57):
                    _edit(String.chr(code))

func _gui_input(event: InputEvent) -> void:
    if not event is InputEventMouse:
        return
    var point: Vector2 = (event.position - _origin()) / _zoom()
    var hit := ""
    for action in _actions:
        if (not _busy or action == "back") and _bounds[action].has_point(point):
            hit = action
            break
    mouse_default_cursor_shape = CURSOR_ARROW if hit.is_empty() else CURSOR_POINTING_HAND
    if not event is InputEventMouseButton or event.button_index != MOUSE_BUTTON_LEFT:
        return
    if event.pressed:
        _held = hit
        queue_redraw()
        return
    var clicked := not hit.is_empty() and _held == hit
    _release()
    if clicked:
        _activate(hit)
        if hit in FIELDS:
            var x := point.x - _bounds[hit].position.x - 16
            while _caret > 0 and _width(_values[hit].left(_caret), 20) > x + 4:
                _caret -= 1

func _draw_field(action: String) -> void:
    var box := _bounds[action]
    var label := "This PC’s IPv4"
    if action == "peer":
        label = "Peer’s IPv4" if _role == "host" else "Host’s IPv4"
    elif action == "port":
        label = "Host port"
    var active := _focus == action
    _text(Vector2(52, box.position.y + 29), label, 17, FIRE if active else BONE, 168)
    draw_rect(box, Color("202129"))
    draw_rect(box, FIRE if active else Color("585961"), false, 2 if active else 1)
    var at := box.position + Vector2(16, 30)
    var value := _values[action]
    _text(at, "Enter address" if value.is_empty() else value, 20, STEEL if value.is_empty() else BONE, 322)
    if active:
        draw_rect(Rect2(at.x + _width(value.left(_caret), 20) - 2, at.y - 20, 2, 24), FIRE)

func _draw_button(action: String) -> void:
    var box := _bounds[action]
    var primary := action == "check" and not _busy
    var chosen := action == _role
    var high := FIRE if primary else Color("8c291e" if chosen else "35333a")
    var low := Color("f25224") if primary else Color("47171b" if chosen else "18191e")
    _gradient(box, low if _held == action else high, low)
    var active := _focus == action
    draw_rect(box, BONE if active else Color("585961"), false, 2 if active else 1)
    if chosen:
        draw_line(box.position, box.position + Vector2(0, box.size.y), FIRE, 4)
    var label := action.capitalize()
    if action == "check":
        label = "Checking…" if _busy else "Check files"
    elif action == "back" and _busy:
        label = "Cancel"
    var at := Vector2(box.position.x, box.get_center().y + 6)
    _text(at, label, 18 if primary else 16, INK if primary else BONE, box.size.x, true, true)
    if _busy and action != "back":
        draw_rect(box, Color("0d0e1380"))

func _draw() -> void:
    _gradient(Rect2(Vector2.ZERO, size), Color("191920"), INK)
    draw_set_transform(_origin(), 0, Vector2.ONE * _zoom())
    if _actions.is_empty():
        return
    _text(Vector2(52, 50), "DIRECT LAN", 30, BONE, 320, false, true)
    _text(Vector2(392, 47), _context, 16, FIRE, 516)
    _text(Vector2(52, 85), "Select the same arena on both PCs. Enter both private IPv4 addresses and the same host port.", 17, BONE, 856)
    _text(Vector2(52, 111), "Shares one-time file checks with the selected PC. Use a trusted peer. No match will start.", 16, STEEL, 856)
    _text(Vector2(614, 161), "NUMBER PAD", 14, FIRE, 150, false, true)
    for action in _actions:
        if action in FIELDS:
            _draw_field(action)
        else:
            _draw_button(action)
    if _lines.is_empty():
        _text(Vector2(52, 398), "Choose Host on one PC and Join or Spectate on the other. The host checks first.", 16, STEEL, 856)
    for i in mini(_lines.size(), 2):
        _text(Vector2(52, 392 + 21 * i), _lines[i], 16, FIRE, 856)
    draw_line(Vector2(52, 489), Vector2(908, 489), Color("4a3836"), 1)
    draw_line(Vector2(52, 489), Vector2(133, 489), RED, 3)
    var keys := "ESC    Back       TAB    Navigate       ENTER    Select       Left / Right    Move caret       Shift + Del    Clear field"
    _text(Vector2(52, 518), "ESC    Cancel" if _busy else keys, 15, STEEL, 856)
