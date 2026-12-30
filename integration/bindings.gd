# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# Main thread only. Each pair is a primary and alternate physical input for
# one QR key ID. The host owns focus, capture and transport release packets.
const TITLES := [
    "", "Forward", "Strafe left", "Back", "Strafe right", "Jump", "Crouch",
    "Walk", "Attack", "Zoom", "Next weapon", "Previous weapon", "Gauntlet",
    "Machinegun", "Shotgun", "Grenade Launcher", "Rocket Launcher", "Lightning Gun",
    "Railgun", "Plasma Gun", "BFG10K", "Scores", "Engine Enter", "Use item"
]
const WHEEL := [-MOUSE_BUTTON_WHEEL_UP, -MOUSE_BUTTON_WHEEL_DOWN]
const NAMES := {
    KEY_UP: "Up", KEY_DOWN: "Down", KEY_LEFT: "Left", KEY_RIGHT: "Right",
    KEY_SPACE: "Space", KEY_SHIFT: "Shift", KEY_CTRL: "Ctrl", KEY_ALT: "Alt",
    KEY_TAB: "Tab", KEY_ENTER: "Enter", KEY_KP_ENTER: "Pad Enter",
    KEY_HOME: "Home", KEY_END: "End", KEY_PAGEUP: "Page Up", KEY_PAGEDOWN: "Page Down",
    KEY_MINUS: "-", KEY_EQUAL: "=", KEY_BRACKETLEFT: "[", KEY_BRACKETRIGHT: "]",
    KEY_COMMA: ",", KEY_PERIOD: ".", KEY_SLASH: "/", KEY_BACKSLASH: "\\",
    KEY_SEMICOLON: ";", KEY_APOSTROPHE: "'",
    -MOUSE_BUTTON_LEFT: "Mouse 1", -MOUSE_BUTTON_RIGHT: "Mouse 2",
    -MOUSE_BUTTON_MIDDLE: "Mouse 3", -MOUSE_BUTTON_XBUTTON1: "Mouse 4",
    -MOUSE_BUTTON_XBUTTON2: "Mouse 5", -MOUSE_BUTTON_WHEEL_UP: "Wheel Up",
    -MOUSE_BUTTON_WHEEL_DOWN: "Wheel Down"
}
# Console vocabulary v1. Spell punctuation out and keep action IDs explicit.
const KEY_WORDS := {
    KEY_MINUS: "Minus", KEY_EQUAL: "Equal", KEY_BRACKETLEFT: "LeftBracket",
    KEY_BRACKETRIGHT: "RightBracket", KEY_COMMA: "Comma", KEY_PERIOD: "Period",
    KEY_SLASH: "Slash", KEY_BACKSLASH: "Backslash", KEY_SEMICOLON: "Semicolon",
    KEY_APOSTROPHE: "Apostrophe"
}
const ACTION_WORDS := {
    "+forward": 1, "+moveleft": 2, "+back": 3, "+moveright": 4,
    "+moveup": 5, "+movedown": 6, "+speed": 7, "+attack": 8, "+zoom": 9,
    "weapnext": 10, "weapprev": 11, "weapon1": 12, "weapon2": 13, "weapon3": 14,
    "weapon4": 15, "weapon5": 16, "weapon6": 17, "weapon7": 18, "weapon8": 19,
    "weapon9": 20, "+scores": 21, "enter": 22, "+button2": 23
}

var _values := defaults()
var _held: Dictionary[Vector2i, int] = {}

static func defaults() -> Array:
    return [
        KEY_W, 0, KEY_A, 0, KEY_S, 0, KEY_D, 0, KEY_SPACE, 0, KEY_CTRL, 0, KEY_SHIFT, 0,
        -MOUSE_BUTTON_LEFT, 0, -MOUSE_BUTTON_RIGHT, 0,
        -MOUSE_BUTTON_WHEEL_UP, 0, -MOUSE_BUTTON_WHEEL_DOWN, 0,
        KEY_1, 0, KEY_2, 0, KEY_3, 0, KEY_4, 0, KEY_5, 0, KEY_6, 0, KEY_7, 0,
        KEY_8, 0, KEY_9, 0, KEY_TAB, 0, KEY_ENTER, 0, KEY_E, 0
    ]

static func title(action: int) -> String:
    return TITLES[action] if action > 0 and action < TITLES.size() else ""

static func _alphanumeric(value: int) -> bool:
    return (value >= KEY_A and value <= KEY_Z) or (value >= KEY_0 and value <= KEY_9)

static func _keypad(value: int) -> bool:
    return value >= KEY_KP_0 and value <= KEY_KP_9

static func _supported(value: int) -> bool:
    return _alphanumeric(value) or _keypad(value) or NAMES.has(value)

static func label(value: int) -> String:
    # Keep physical positions stable when the logical keyboard layout changes.
    if value == 0:
        return "Unbound"
    if _alphanumeric(value):
        return String.chr(value)
    if _keypad(value):
        return "Pad %d" % (value - KEY_KP_0)
    return NAMES.get(value, "")

static func key_word(code: int) -> String:
    if code == 0:
        return ""
    return KEY_WORDS.get(code, label(code).replace(" ", ""))

# Callers own each lookup table. Key and action names occupy separate positions.
static func key_words() -> Dictionary:
    var words := {}
    for value in range(KEY_A, KEY_Z + 1):
        words[key_word(value)] = value
    for value in range(KEY_0, KEY_9 + 1):
        words[key_word(value)] = value
    for value in range(KEY_KP_0, KEY_KP_9 + 1):
        words[key_word(value)] = value
    for value in NAMES:
        words[key_word(value)] = value
    return words

static func action_words() -> Dictionary:
    return ACTION_WORDS.duplicate()

static func allowed(action: int, value: int) -> bool:
    if action < 1 or action >= TITLES.size():
        return false
    # A wheel pulse can end before the engine samples held buttons.
    if value in WHEEL:
        return action >= 10 and action <= 20
    return value == 0 or _supported(value)

static func valid(values: Array) -> bool:
    if values.size() != 2 * (TITLES.size() - 1):
        return false
    var seen := {}
    for slot in values.size():
        var value: Variant = values[slot]
        if typeof(value) != TYPE_INT or not allowed(1 + (slot >> 1), value):
            return false
        if value == 0:
            continue
        if seen.has(value):
            return false
        seen[value] = true
    return true

static func code(event: InputEvent) -> int:
    if event is InputEventKey and not event.echo:
        var key: int = event.physical_keycode if event.physical_keycode != 0 else event.keycode
        if key > 0 and _supported(key):
            return key
    elif event is InputEventMouseButton and event.button_index > 0:
        if NAMES.has(-event.button_index):
            return -event.button_index
    return 0

# Invalid changes leave both the old bindings and current holds intact.
# Release active inputs in the host before replacing or resetting a map.
func configure(values: Array) -> bool:
    if not valid(values):
        return false
    _values = values.duplicate()
    reset()
    return true

func reset() -> void:
    _held.clear()

func has_holds() -> bool:
    return not _held.is_empty()

func route(event: InputEvent) -> Array:
    var value := code(event)
    if value == 0:
        return []
    var slot := _values.find(value)
    if slot < 0:
        return []
    var action := 1 + (slot >> 1)
    var down := event.is_pressed()
    var active := _held.find_key(action) != null
    if value in WHEEL:
        if down and not active:
            return [Vector2i(action, 1), Vector2i(action, 0)]
        return []

    # Left and right modifiers share a binding but can be held independently.
    var source := Vector2i(value, event.location if event is InputEventKey else 0)
    if down:
        _held[source] = action
        if not active:
            return [Vector2i(action, 1)]
    elif _held.erase(source) and _held.find_key(action) == null:
        return [Vector2i(action, 0)]
    return []
