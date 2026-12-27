# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# Setup console v1. The owner thread keeps one private draft per open page.
# Only Done in the view may return a copy to Setup. Nothing runs in the engine.
const Preferences := preload("res://preferences.gd")
const Bindings := preload("res://bindings.gd")

# Use Setup names when a switch changes several cvars or restores a mode default.
const FIELDS := {
    "sensitivity": "sensitivity", "invert": "invert", "cg_fov": "fov",
    "cg_zoomFov": "zoom_fov", "cg_autoswitch": "autoswitch", "cg_drawGun": "weapon",
    "cg_simpleItems": "simple_items", "crosshair": "crosshair",
    "cg_crosshairSize": "crosshair_size", "reduce_bob": "reduce_bob",
    "cg_marks": "marks", "cg_drawFPS": "fps", "s_volume": "volume",
    "crosshair_style": "crosshair_style", "cg_crosshairHealth": "health_color",
    "cg_drawCrosshairNames": "target_names", "cg_drawTimer": "timer",
    "cg_drawRewards": "rewards", "cg_drawAttacker": "attacker",
    "cg_drawAmmoWarning": "ammo_warning", "cg_drawTeamOverlay": "team_overlay",
    "cg_drawFriend": "friend_marks", "cg_lagometer": "lagometer",
    "reduce_gore": "reduce_gore", "hide_brass": "hide_brass",
    "color1": "rail_core", "color2": "rail_rings"
}
const PLACES := {"sensitivity": 1, "zoom_fov": 1, "volume": 2}
const COMMANDS := ["help", "list", "bindlist", "bind", "set", "reset", "clear", "done", "cancel"]
const ALLOWED := " ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_."
# Keep punctuation out of the input grammar, even when it is a bound key.
const KEY_WORDS := {
    KEY_MINUS: "Minus", KEY_EQUAL: "Equal", KEY_BRACKETLEFT: "LeftBracket",
    KEY_BRACKETRIGHT: "RightBracket", KEY_COMMA: "Comma", KEY_PERIOD: "Period",
    KEY_SLASH: "Slash", KEY_BACKSLASH: "Backslash", KEY_SEMICOLON: "Semicolon",
    KEY_APOSTROPHE: "Apostrophe"
}
const HELP := [
    "list shows the Setup draft. Type a setting name to see its range.",
    "Use set <name> <value>, <name> <value> or reset <name>.",
    "Try sensitivity 3.5, cg_zoomFov 22.5 or s_volume 0.18.",
    "bindlist shows controls, including defaults for new players. Try bind Mouse1.",
    "Tab completes names. Up and Down recall commands. clear clears output.",
    "done returns edits to Setup. cancel discards edits. Apply in Setup saves."
]

var _values: Dictionary = {}
var _keys: Array = []

func open(values: Dictionary, keys: Array) -> bool:
    close()
    if not Preferences.valid(values):
        return false
    _values = values.duplicate(true)
    if Bindings.valid(keys):
        _keys = keys.duplicate(true)
    return true

func close() -> void:
    _values = {}
    _keys = []

func draft() -> Dictionary:
    return _values.duplicate(true)

static func _valid_line(line: String) -> bool:
    if line.length() > 96:
        return false
    for i in line.length():
        if i == 0 and line[i] in ["/", "\\"]:
            continue
        if not ALLOWED.contains(line[i]):
            return false
    return true

static func _display(field: String, value: int) -> String:
    var places: int = PLACES.get(field, 0)
    if places == 0:
        return str(value)
    var digits := str(value).pad_zeros(places + 1)
    return digits.insert(digits.length() - places, ".")

# Parse unsigned fixed point directly into Setup units. A negative result
# means invalid input. No rounding, signs, exponents or implicit zeroes.
static func _parse(field: String, token: String) -> int:
    var places: int = PLACES.get(field, 0)
    var parts := token.split(".")
    var whole := parts[0]
    if parts.size() > 2 or whole.length() > 3 or not whole.is_valid_int():
        return -1
    if whole.length() > 1 and whole.begins_with("0"):
        return -1
    var fraction := ""
    if parts.size() == 2:
        fraction = parts[1]
        if fraction.length() > places or not fraction.is_valid_int():
            return -1
    var value := (whole + fraction.rpad(places, "0")).to_int()
    var bounds: Array = Preferences.LIMITS[field]
    return value if value >= bounds[0] and value <= bounds[1] else -1

func _describe(setting: String) -> String:
    var field: String = FIELDS[setting]
    var bounds: Array = Preferences.LIMITS[field]
    return "%s = %s  (%s to %s, default %s)" % [setting, _display(field, _values[field]),
            _display(field, bounds[0]), _display(field, bounds[1]),
            _display(field, Preferences.DEFAULTS[field])]

static func _key_name(code: int) -> String:
    return KEY_WORDS.get(code, Bindings.label(code).replace(" ", ""))

func _bindings(key: String) -> PackedStringArray:
    if _keys.is_empty():
        return PackedStringArray(["Error: Controls unavailable."])
    var output := PackedStringArray()
    for slot in _keys.size():
        if _keys[slot] == 0:
            continue
        var label := _key_name(_keys[slot])
        if key.is_empty() or key == label.to_lower():
            output.append("%s = %s" % [label, Bindings.title(1 + (slot >> 1))])
    if output.is_empty():
        output.append("No keys bound." if key.is_empty() else "Error: No matching bound key.")
    return output

# The view can filter rejected lines from history by the single Error prefix.
func execute(line: String) -> PackedStringArray:
    if _values.is_empty():
        return PackedStringArray(["Error: Setup unavailable."])
    if not _valid_line(line):
        return PackedStringArray(["Error: Enter one command of up to 96 characters."])
    var words := line.lstrip("/\\").to_lower().split(" ", false)
    if words.is_empty():
        return PackedStringArray(["Error: Type help for commands."])
    var verb := words[0]
    match verb:
        "help":
            if words.size() == 1:
                return PackedStringArray(HELP)
        "list":
            if words.size() == 1:
                var output := PackedStringArray()
                for setting in FIELDS:
                    output.append(_describe(setting))
                return output
        "bindlist":
            if words.size() == 1:
                return _bindings("")
        "bind":
            if words.size() == 2:
                return _bindings(words[1])
        "set", "reset":
            if words.size() != (3 if verb == "set" else 2):
                return PackedStringArray(["Error: Use set <name> <value> or reset <name>."])
            words.remove_at(0)
    if words.size() <= 2:
        for setting in FIELDS:
            if words[0] != setting.to_lower():
                continue
            var field: String = FIELDS[setting]
            if verb == "reset":
                _values[field] = Preferences.DEFAULTS[field]
            elif words.size() == 2:
                var value := _parse(field, words[1])
                if value < 0:
                    return PackedStringArray(["Error: Invalid value. " + _describe(setting)])
                _values[field] = value
            return PackedStringArray([_describe(setting)])
    return PackedStringArray(["Error: Unknown command or arguments. Type help."])

func complete(line: String) -> PackedStringArray:
    var output := PackedStringArray()
    if _values.is_empty() or not _valid_line(line):
        return output
    var prefix := line.left(1) if line.begins_with("/") or line.begins_with("\\") else ""
    var partial := line.substr(prefix.length()).lstrip(" ").to_lower()
    var names := FIELDS.keys()
    if partial.begins_with("set ") or partial.begins_with("reset ") or partial.begins_with("bind "):
        var verb := partial.get_slice(" ", 0)
        prefix += verb + " "
        partial = partial.substr(verb.length()).lstrip(" ")
        if verb == "bind":
            names = []
            for code in _keys:
                if code != 0:
                    names.append(_key_name(code))
    else:
        names.append_array(COMMANDS)
    for candidate in names:
        if candidate.to_lower().begins_with(partial):
            output.append(prefix + candidate)
    output.sort()
    return output
