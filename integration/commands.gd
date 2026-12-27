# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# The owner thread keeps separate Setup and binding drafts for one visit.
# Done returns settings to Setup. Only savebinds sends codes to the owner.
const Preferences := preload("res://preferences.gd")
const Bindings := preload("res://bindings.gd")
const Profile := preload("res://profile.gd")

# Use Setup names when a switch changes several cvars or restores a mode default.
const FIELDS := {
    "sensitivity": "sensitivity", "invert": "invert", "cg_fov": "fov",
    "cg_zoomFov": "zoom_fov", "zoom_sensitivity": "zoom_sensitivity",
    "cg_autoswitch": "autoswitch", "cg_drawGun": "weapon",
    "cg_simpleItems": "simple_items", "crosshair": "crosshair",
    "cg_crosshairSize": "crosshair_size", "reduce_bob": "reduce_bob",
    "cg_marks": "marks", "cg_drawFPS": "fps", "s_volume": "volume",
    "crosshair_style": "crosshair_style", "cg_crosshairHealth": "health_color",
    "cg_drawCrosshairNames": "target_names", "cg_drawTimer": "timer",
    "cg_drawRewards": "rewards", "cg_drawAttacker": "attacker",
    "cg_drawAmmoWarning": "ammo_warning", "cg_drawTeamOverlay": "team_overlay",
    "cg_drawFriend": "friend_marks", "cg_lagometer": "lagometer",
    "reduce_gore": "reduce_gore", "hide_brass": "hide_brass",
    "color1": "rail_core", "color2": "rail_rings", "hud_scale": "hud_scale"
}
const PLACES := {"sensitivity": 1, "zoom_fov": 1, "volume": 2}
const COMMANDS := ["help", "list", "bindlist", "bindactions", "bind", "unbind", "savebinds",
        "discardbinds", "set", "reset", "clear", "done", "cancel"]
const CONFIG_COMMANDS := ["configs", "writeconfig", "deleteconfig", "exec"]
const ALLOWED := " ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.+"
const HELP := [
    "list shows the Setup draft. Type a setting name to see its range.",
    "Use set <name> <value>, <name> <value> or reset <name>.",
    "Try sensitivity 3.5, cg_zoomFov 22.5 or s_volume 0.18.",
    "zoom_sensitivity takes a whole percent. Use 100 for the original zoom speed.",
    "bindlist shows controls. Try bind Mouse1. bindactions lists available actions.",
    "Use bind <key> <action> [primary|alternate] [replace] or unbind <key>.",
    "Try bind F +attack. Add replace to move a key or overwrite a slot.",
    "savebinds saves controls now. discardbinds undoes unsaved control edits.",
    "configs lists saved Setup snapshots. exec <name> replaces the draft only.",
    "Names ignore case. Start with a letter. Use up to 24 letters, digits or underscores.",
    "writeconfig <name> saves the draft now. Add replace to overwrite a snapshot.",
    "deleteconfig <name> confirm deletes it now. cancel cannot undo writes or deletes.",
    "Tab completes names. Up and Down recall commands. clear clears output.",
    "done returns the draft to Setup. cancel discards the draft. Apply in Setup saves."
]

var _values: Dictionary = {}
var _keys: Array = []
var _saved_keys: Array = []
var _save_keys := Callable()
var _configs := Callable()

func open(values: Dictionary, keys: Array, configs: Callable = Callable(),
        save_keys: Callable = Callable()) -> bool:
    close()
    if not Preferences.valid(values):
        return false
    _values = values.duplicate(true)
    _configs = configs
    if Bindings.valid(keys):
        _keys = keys.duplicate()
        _saved_keys = keys.duplicate()
        _save_keys = save_keys
    return true

func close() -> void:
    _values = {}
    _keys = []
    _saved_keys = []
    _save_keys = Callable()
    _configs = Callable()

func has_binding_edits() -> bool:
    return _keys != _saved_keys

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
    # Allow a partial action during completion. Execution requires an exact token.
    if line.contains("+"):
        var words := line.lstrip("/\\").to_lower().split(" ", false)
        return words.size() >= 3 and words[0] == "bind" and words[2].begins_with("+") \
                and line.count("+") == 1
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

static func _key_code(word: String) -> int:
    var keys := Bindings.key_words()
    for token in keys:
        if token.to_lower() == word:
            return keys[token]
    return 0

func _bindings(key: String) -> PackedStringArray:
    if _keys.is_empty():
        return PackedStringArray(["Error: Controls unavailable."])
    var output := PackedStringArray()
    for slot in _keys.size():
        if _keys[slot] == 0:
            continue
        var label := Bindings.key_word(_keys[slot])
        if key.is_empty() or key == label.to_lower():
            var row := "%s = %s" % [label, Bindings.title(1 + (slot >> 1))]
            if key.is_empty():
                row += " (primary)" if slot % 2 == 0 else " (alternate)"
            output.append(row)
    if output.is_empty():
        output.append("No keys bound." if key.is_empty() else "Error: No matching bound key.")
    return output

func _bind(words: PackedStringArray, code: int, source: int) -> String:
    var replace := words[-1] == "replace"
    var count := words.size() - int(replace)
    if count < 3 or count > 4 or (count == 4 and words[3] not in ["primary", "alternate"]):
        return "Error: Use bind <key> <action> [primary|alternate] [replace]."
    var action: int = Bindings.action_words().get(words[2], 0)
    if action == 0:
        return "Error: Unknown action. Use bindactions to list actions."
    if not Bindings.allowed(action, code):
        return "Error: Wheel inputs are only available for weapon selection."
    var target := (action - 1) * 2
    if count == 4:
        target += int(words[3] == "alternate")
    elif source in [target, target + 1]:
        return "Key already bound."
    elif _keys[target] != 0:
        target += 1
        if _keys[target] != 0:
            return "Error: Both slots are full. Choose primary or alternate and add replace."
    if source == target:
        return "Key already bound."
    if not replace and (source >= 0 or _keys[target] != 0):
        return "Error: Add replace to move a key or overwrite a slot."
    if source >= 0:
        _keys[source] = 0
    _keys[target] = code
    return "Bound %s to %s." % [Bindings.key_word(code), Bindings.title(action)]

func _edit_bindings(words: PackedStringArray) -> String:
    if _keys.is_empty() or not _save_keys.is_valid():
        return "Error: Control editing unavailable."
    if words[0] in ["savebinds", "discardbinds"]:
        if words.size() != 1:
            return "Error: Use savebinds or discardbinds without arguments."
        if not has_binding_edits():
            return "No unsaved control edits."
        if words[0] == "discardbinds":
            _keys = _saved_keys.duplicate()
            return "Control edits discarded."
        if not Bindings.valid(_keys):
            return "Error: Invalid controls. Use discardbinds."
        var saved: Variant = _save_keys.call(_keys.duplicate())
        if not saved is bool or not saved:
            return "Error: Save failed. If retry fails, reopen the console and redo your edits."
        _saved_keys = _keys.duplicate()
        return "Controls saved. Cancel will not undo this write."
    if words.size() < 2:
        return "Error: Specify a key. Type help for commands."
    var code := _key_code(words[1])
    if code == 0:
        return "Error: Unknown key."
    var source := _keys.find(code)
    if words[0] == "bind":
        return _bind(words, code, source)
    if words.size() != 2 or source < 0:
        return "Error: Use unbind <key> with a bound key."
    _keys[source] = 0
    return "Unbound %s." % Bindings.key_word(code)

# Ask the owner for the current player and mode on each operation, including
# completion. Never retain a bank across commands or after closing the page.
func _config_bank() -> Profile:
    if not _configs.is_valid():
        return null
    var bank := _configs.call() as Profile
    if bank == null or bank.settings.size() > Profile.MAX_CONFIGS:
        return null
    for label in bank.settings:
        var saved: Variant = bank.settings[label]
        if not label is String or not Profile.valid_config_name(label):
            return null
        if not saved is Dictionary or not Preferences.valid(saved):
            return null
    return bank

func _snapshot(bank: Profile, verb: String, label: String, overwrite: bool) -> String:
    if verb == "writeconfig":
        var status := bank.put_config(label, _values.duplicate(true), overwrite)
        if status == ERR_ALREADY_EXISTS and not overwrite and bank.settings.has(label):
            return "Error: Snapshot exists. Use writeconfig <name> replace to overwrite."
        if status == ERR_OUT_OF_MEMORY and bank.settings.size() == Profile.MAX_CONFIGS:
            return "Error: All %d snapshots are in use. Delete one first." % Profile.MAX_CONFIGS
        if status != OK:
            return "Error: Could not save snapshot. Reopen the console and try again."
        return "Snapshot saved. Cancel will not undo this write."
    if not bank.settings.has(label):
        return "Error: Unknown snapshot. Use configs to list saved names."
    if verb == "deleteconfig":
        if bank.remove_config(label) != OK:
            return "Error: Could not delete snapshot. Reopen the console and try again."
        return "Snapshot deleted. Cancel will not undo this deletion."
    _values = bank.settings[label].duplicate(true)
    return "Snapshot loaded into the draft. Choose Done and then Apply in Setup to save."

func _config_command(words: PackedStringArray) -> PackedStringArray:
    var verb := words[0]
    var count := words.size()
    match verb:
        "configs":
            if count != 1:
                return PackedStringArray(["Error: Use configs without arguments."])
        "exec":
            if count != 2:
                return PackedStringArray(["Error: Use exec <name> to load a Setup snapshot."])
        "writeconfig":
            if count != 2 and (count != 3 or words[2] != "replace"):
                return PackedStringArray(["Error: Use writeconfig <name> [replace]."])
        "deleteconfig":
            if count != 3 or words[2] != "confirm":
                return PackedStringArray(["Error: Use deleteconfig <name> confirm to delete now."])
    if count > 1 and not Profile.valid_config_name(words[1]):
        return PackedStringArray(["Error: Invalid snapshot name. Type help for naming rules."])
    var bank := _config_bank()
    if bank == null:
        return PackedStringArray(["Error: Setup snapshots unavailable. Reopen the console."])
    var recovery := "Using recovered snapshots." if bank.recovered else ""
    if verb == "configs":
        var names := PackedStringArray(bank.settings.keys())
        names.sort()
        if names.is_empty():
            names.append("No saved snapshots.")
        if not recovery.is_empty():
            names.append(recovery)
        return names
    var result := _snapshot(bank, verb, words[1], count == 3)
    if not recovery.is_empty():
        result += " " + recovery
    return PackedStringArray([result])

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
    if verb in CONFIG_COMMANDS:
        return _config_command(words)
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
        "bindactions":
            if words.size() == 1:
                return PackedStringArray(Bindings.action_words().keys())
        "bind", "unbind", "savebinds", "discardbinds":
            if verb == "bind" and words.size() == 2:
                return _bindings(words[1])
            return PackedStringArray([_edit_bindings(words)])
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
    if " " in partial:
        var verb := partial.get_slice(" ", 0)
        prefix += verb + " "
        partial = partial.substr(verb.length()).lstrip(" ")
        if verb in ["writeconfig", "deleteconfig", "exec"]:
            # Never complete the explicit overwrite or delete confirmation.
            if not partial.is_empty() and not Profile.valid_config_name(partial):
                return output
            var bank := _config_bank()
            if bank == null:
                return output
            names = bank.settings.keys()
        elif verb == "bind" and _save_keys.is_valid():
            names = Bindings.key_words().keys()
            if " " in partial:
                var key := partial.get_slice(" ", 0)
                var code := _key_code(key)
                if code == 0:
                    return output
                prefix += Bindings.key_word(code) + " "
                partial = partial.substr(key.length()).lstrip(" ")
                var actions := Bindings.action_words()
                names = []
                for token in actions:
                    if Bindings.allowed(actions[token], code):
                        names.append(token)
        elif verb == "bind" or (verb == "unbind" and _save_keys.is_valid()):
            names = []
            for bound in _keys:
                if bound != 0:
                    names.append(Bindings.key_word(bound))
        elif verb not in ["set", "reset"]:
            return output
    else:
        names.append_array(COMMANDS)
        names.append_array(CONFIG_COMMANDS)
    for candidate in names:
        if candidate.to_lower().begins_with(partial):
            output.append(prefix + candidate)
    output.sort()
    return output
