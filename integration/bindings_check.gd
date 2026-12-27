# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

const Bindings := preload("res://bindings.gd")
var failed := false

func _check(condition: bool, description: String) -> void:
    if not condition:
        failed = true
        push_error("Binding check failed: " + description)

func _key(physical: Key, down := true, logical: Key = KEY_NONE) -> InputEventKey:
    var event := InputEventKey.new()
    event.physical_keycode = physical
    event.keycode = logical
    event.pressed = down
    return event

func _mouse(button: MouseButton, down := true) -> InputEventMouseButton:
    var event := InputEventMouseButton.new()
    event.button_index = button
    event.pressed = down
    return event

func _protocol() -> void:
    var router := Bindings.new()
    var values := Bindings.defaults()
    var expected := [KEY_W, KEY_A, KEY_S, KEY_D, KEY_SPACE, KEY_CTRL, KEY_SHIFT,
        -MOUSE_BUTTON_LEFT, -MOUSE_BUTTON_RIGHT, -MOUSE_BUTTON_WHEEL_UP, -MOUSE_BUTTON_WHEEL_DOWN,
        KEY_1, KEY_2, KEY_3, KEY_4, KEY_5, KEY_6, KEY_7, KEY_8, KEY_9, KEY_TAB, KEY_ENTER, KEY_E]
    _check(values.size() == 46 and Bindings.valid(values), "default schema")
    if values.size() != 46:
        return
    for i in expected.size():
        var action := i + 1
        var value: int = expected[i]
        var name := Bindings.title(action)
        _check(not name.is_empty() and not Bindings.label(value).is_empty(), "default names")
        _check(values[2 * i] == value and values[2 * i + 1] == 0, name + " default pair")
        var down: InputEvent
        var up: InputEvent
        if value > 0:
            down = _key(value as Key)
            up = _key(value as Key, false)
        else:
            down = _mouse((-value) as MouseButton)
            up = _mouse((-value) as MouseButton, false)
        var press := [Vector2i(action, 1)]
        var release := [Vector2i(action, 0)]
        if action in [10, 11]:
            _check(router.route(down) == press + release, name + " pulse")
            _check(router.route(down) == press + release, name + " without wheel release")
        else:
            _check(router.route(down) == press, name + " press")
            _check(router.route(down).is_empty(), name + " duplicate press")
            _check(router.route(up) == release, name + " release")
        _check(router.route(up).is_empty(), name + " redundant release")
    _check(Bindings.title(22) == "Engine Enter" and Bindings.title(23) == "Use item", "last actions")

func _safe_words(words: Dictionary, actions: bool) -> void:
    var seen := {}
    for word: String in words:
        var folded := word.to_lower()
        _check(not seen.has(folded), "unique folded word " + word)
        seen[folded] = true
        var token := folded.trim_prefix("+") if actions else folded
        _check(not token.is_empty(), "nonempty word")
        for character in token:
            _check("abcdefghijklmnopqrstuvwxyz0123456789".contains(character), "safe word " + word)

func _key_words() -> void:
    var expected := {
        "Up": KEY_UP, "Down": KEY_DOWN, "Left": KEY_LEFT, "Right": KEY_RIGHT,
        "Space": KEY_SPACE, "Shift": KEY_SHIFT, "Ctrl": KEY_CTRL, "Alt": KEY_ALT,
        "Tab": KEY_TAB, "Enter": KEY_ENTER, "PadEnter": KEY_KP_ENTER,
        "Home": KEY_HOME, "End": KEY_END, "PageUp": KEY_PAGEUP, "PageDown": KEY_PAGEDOWN,
        "Minus": KEY_MINUS, "Equal": KEY_EQUAL, "LeftBracket": KEY_BRACKETLEFT,
        "RightBracket": KEY_BRACKETRIGHT, "Comma": KEY_COMMA, "Period": KEY_PERIOD,
        "Slash": KEY_SLASH, "Backslash": KEY_BACKSLASH, "Semicolon": KEY_SEMICOLON,
        "Apostrophe": KEY_APOSTROPHE,
        "Mouse1": -MOUSE_BUTTON_LEFT, "Mouse2": -MOUSE_BUTTON_RIGHT,
        "Mouse3": -MOUSE_BUTTON_MIDDLE, "Mouse4": -MOUSE_BUTTON_XBUTTON1,
        "Mouse5": -MOUSE_BUTTON_XBUTTON2, "WheelUp": -MOUSE_BUTTON_WHEEL_UP,
        "WheelDown": -MOUSE_BUTTON_WHEEL_DOWN
    }
    for letter in "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789":
        expected[letter] = letter.unicode_at(0)
    for digit in 10:
        expected["Pad%d" % digit] = KEY_KP_0 + digit
    var words := Bindings.key_words()
    _safe_words(words, false)
    _check(words == expected, "complete physical key vocabulary")
    for word in expected:
        var value: int = expected[word]
        _check(Bindings.allowed(10, value) and Bindings.key_word(value) == word, "key " + word)
    for invalid in [0, KEY_ESCAPE, KEY_F1, KEY_MASK_CTRL | KEY_W, -MOUSE_BUTTON_WHEEL_LEFT, -1234]:
        _check(Bindings.key_word(invalid).is_empty(), "no word for " + str(invalid))
    words.clear()
    _check(Bindings.key_words() == expected, "independent key words")

func _action_words() -> void:
    var expected := ["+forward", "+moveleft", "+back", "+moveright", "+moveup", "+movedown",
        "+speed", "+attack", "+zoom", "weapnext", "weapprev", "weapon1", "weapon2",
        "weapon3", "weapon4", "weapon5", "weapon6", "weapon7", "weapon8", "weapon9",
        "+scores", "enter", "+button2"]
    var words := Bindings.action_words()
    _safe_words(words, true)
    _check(words.size() == expected.size() and words.size() == Bindings.TITLES.size() - 1,
            "complete action vocabulary")
    for i in expected.size():
        _check(words.get(expected[i]) == i + 1, "action " + expected[i])
    for invalid in [-1, 0, 24]:
        _check(words.find_key(invalid) == null and Bindings.title(invalid).is_empty(),
                "unknown action " + str(invalid))
    words.clear()
    _check(Bindings.action_words().size() == expected.size(), "independent action words")

func _validation() -> void:
    var values := Bindings.defaults()
    values.fill(0)
    _check(Bindings.valid(values) and Bindings.defaults()[0] == KEY_W, "independent blank map")
    _check(not Bindings.valid(values.slice(1)) and not Bindings.valid(values + [0]), "size")
    for invalid in [true, null, "87", 87.0, [], {}, KEY_ESCAPE, KEY_F1, KEY_F10, KEY_META,
            KEY_BACKSPACE, KEY_DELETE, KEY_MASK_CTRL | KEY_W, -MOUSE_BUTTON_WHEEL_LEFT,
            -MOUSE_BUTTON_WHEEL_RIGHT, -1234, 9999999999]:
        values[45] = invalid
        _check(not Bindings.valid(values), "unsupported value " + str(invalid))
    for allowed in [KEY_0, KEY_Z, KEY_UP, KEY_DOWN, KEY_LEFT, KEY_RIGHT, KEY_ALT, KEY_KP_9,
            -MOUSE_BUTTON_MIDDLE, -MOUSE_BUTTON_XBUTTON1, -MOUSE_BUTTON_XBUTTON2]:
        values[45] = allowed
        _check(Bindings.valid(values) and not Bindings.label(allowed).is_empty(), "allowed input")
        values[0] = allowed
        _check(not Bindings.valid(values), "duplicate across actions")
        values[0] = 0

func _wheel() -> void:
    var values := Bindings.defaults()
    values.fill(0)
    _check(not Bindings.allowed(0, 0) and not Bindings.allowed(24, KEY_W), "invalid actions")
    for action in range(1, 24):
        var weapon: bool = action >= 10 and action <= 20
        _check(Bindings.allowed(action, 0) and Bindings.allowed(action, KEY_W), "ordinary input")
        for value in [-MOUSE_BUTTON_WHEEL_UP, -MOUSE_BUTTON_WHEEL_DOWN]:
            _check(Bindings.allowed(action, value) == weapon, "wheel capture for %d" % action)
            for column in 2:
                var slot: int = 2 * (action - 1) + column
                values[slot] = value
                _check(Bindings.valid(values) == weapon, "wheel slot %d" % slot)
                values[slot] = 0
    var router := Bindings.new()
    values[39] = -MOUSE_BUTTON_WHEEL_DOWN
    _check(router.configure(values), "wheel on last weapon alternate")
    values[39] = 0
    values[40] = -MOUSE_BUTTON_WHEEL_DOWN
    _check(not router.configure(values), "reject wheel on scores")
    _check(router.route(_mouse(MOUSE_BUTTON_WHEEL_DOWN)) == [Vector2i(20, 1), Vector2i(20, 0)],
            "rejected map keeps the last weapon pulse")

func _layout() -> void:
    var router := Bindings.new()
    var echo := _key(KEY_W)
    echo.echo = true
    for event in [echo, InputEventMouseMotion.new(), _key(KEY_F5, true, KEY_W),
            _mouse(MOUSE_BUTTON_WHEEL_LEFT)]:
        _check(Bindings.code(event) == 0 and router.route(event).is_empty(), "ignored event")
    _check(router.route(_key(KEY_Z, true, KEY_W)).is_empty(), "unbound physical key")
    _check(router.route(_key(KEY_W, true, KEY_A)) == [Vector2i(1, 1)], "physical first")
    _check(router.route(_key(KEY_W, false, KEY_Z)) == [Vector2i(1, 0)], "layout changed")
    _check(router.route(_key(KEY_NONE, true, KEY_A)) == [Vector2i(2, 1)], "missing physical")
    router.reset()
    _check(router.route(_key(KEY_A, false)).is_empty(), "release after focus loss")
    _check(router.route(_key(KEY_A)) == [Vector2i(2, 1)], "reacquired after reset")

func _holds() -> void:
    var router := Bindings.new()
    var values := Bindings.defaults()
    values[0] = KEY_UP
    values[1] = -MOUSE_BUTTON_XBUTTON1
    values[19] = KEY_Q
    _check(router.configure(values), "custom map")
    values[0] = values[1]
    _check(router.route(_key(KEY_W)).is_empty(), "old key unbound")
    _check(router.route(_key(KEY_UP)) == [Vector2i(1, 1)], "map copied")
    _check(not router.configure(values), "duplicate in one action")
    _check(router.route(_mouse(MOUSE_BUTTON_XBUTTON1)).is_empty(), "alternate overlaps")
    _check(router.route(_key(KEY_UP, false)).is_empty(), "alternate remains held")
    _check(router.route(_mouse(MOUSE_BUTTON_XBUTTON1, false)) == [Vector2i(1, 0)], "last release")
    _check(router.route(_key(KEY_Q)) == [Vector2i(10, 1)], "hold wheel action")
    _check(router.route(_mouse(MOUSE_BUTTON_WHEEL_UP)).is_empty(), "wheel cannot break hold")
    _check(router.route(_key(KEY_Q, false)) == [Vector2i(10, 0)], "release wheel action")
    var left := _key(KEY_SHIFT)
    var right := _key(KEY_SHIFT)
    left.location = KEY_LOCATION_LEFT
    right.location = KEY_LOCATION_RIGHT
    _check(router.route(left) == [Vector2i(7, 1)] and router.route(right).is_empty(), "two shifts")
    left.pressed = false
    right.pressed = false
    _check(router.route(right).is_empty() and router.route(left) == [Vector2i(7, 0)], "last shift")
    _check(router.route(_key(KEY_UP)) == [Vector2i(1, 1)], "hold before reconfigure")
    _check(router.configure(Bindings.defaults()), "restore defaults")
    _check(router.route(_key(KEY_W)) == [Vector2i(1, 1)], "new map starts released")

func _initialize() -> void:
    _protocol()
    _key_words()
    _action_words()
    _validation()
    _wheel()
    _layout()
    _holds()
    if not failed:
        print("QR_BINDINGS_OK")
    quit(1 if failed else 0)
