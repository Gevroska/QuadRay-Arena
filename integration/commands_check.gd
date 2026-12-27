# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# Pure synthetic snapshots. No match, storage, input events or command transport.
const Commands := preload("res://commands.gd")
const Preferences := preload("res://preferences.gd")
const Bindings := preload("res://bindings.gd")
var console := Commands.new()
var failed := false

# Keep the production name and value validators. Simulate only the owner's
# selection and persistence so these checks never need a player directory.
class MemoryBank:
    extends "res://profile.gd"

    var available := true
    var writable := true
    var requests := 0

    func _init() -> void:
        settings = {}

    func fetch() -> RefCounted:
        requests += 1
        return self if available else null

    func put_config(label: String, values: Dictionary, overwrite: bool = false) -> Error:
        if not writable:
            return ERR_BUSY
        if settings.has(label):
            if not overwrite:
                return ERR_ALREADY_EXISTS
        elif settings.size() >= MAX_CONFIGS:
            return ERR_OUT_OF_MEMORY
        settings[label] = values
        return OK

    func remove_config(label: String) -> Error:
        if not writable:
            return ERR_FILE_CANT_WRITE
        return OK if settings.erase(label) else ERR_DOES_NOT_EXIST

func _check(condition: bool, description: String) -> void:
    if not condition:
        failed = true
        push_error("Console command check failed: " + description)

func _reject(line: String) -> void:
    var before := console.draft()
    var keys := console._keys.duplicate()
    var saved := console._saved_keys.duplicate()
    var result := console.execute(line)
    _check(result.size() == 1 and result[0].begins_with("Error: ")
            and console.draft() == before and console._keys == keys
            and console._saved_keys == saved, "rejected command leaves drafts intact")

func _snapshots() -> void:
    var values := Preferences.DEFAULTS.duplicate()
    var keys := Bindings.defaults()
    keys[1] = KEY_SEMICOLON
    _check(console.open(values, keys), "open")
    values.fov = 110
    keys[0] = KEY_UP
    var copy := console.draft()
    copy.fov = 100
    _check(console.draft() == Preferences.DEFAULTS, "independent draft")
    _check(console.execute("bind w") == PackedStringArray(["W = Forward"])
            and console.execute("bind SEMICOLON") == PackedStringArray(["Semicolon = Forward"])
            and console.execute("bind mouse1") == PackedStringArray(["Mouse1 = Attack"])
            and console.execute("bindlist").size() == 24, "copied primary and alternate controls")
    _reject("bind W Jump")
    _reject("bind F +attack")
    _reject("unbind W")
    _reject("bind ;")
    console.close()
    _check(console.draft().is_empty() and console.complete("").is_empty(), "closed")
    _reject("list")
    keys[1] = KEY_UP
    _check(console.open(values, keys) and console.complete("bind ").is_empty(),
            "duplicate keys disable queries")
    _reject("bindlist")
    _reject("bind W")
    console.execute("cg_fov 115")
    _check(console.draft().get("fov") == 115 and values.fov == 110, "independent settings")
    values.fov = 131
    _check(not console.open(values, Bindings.defaults()) and console.draft().is_empty(),
            "invalid reopen clears prior draft")
    _reject("help")
    _reject("bind W")

func _settings() -> void:
    _check(console.open(Preferences.DEFAULTS, []), "settings without saved bindings")
    _reject("bindlist")
    var rows := console.execute("list")
    _check(rows.size() == Preferences.DEFAULTS.size(), "one row per setting")
    for field in Preferences.DEFAULTS:
        var setting: Variant = Commands.FIELDS.find_key(field)
        _check(setting is String, "covered field " + field)
        if not setting is String:
            continue
        var query := console.execute(setting)
        _check(query.size() == 1 and query[0] in rows, "query matches list")
        var high: int = Preferences.LIMITS[field][1]
        var maximum := {"sensitivity": "30.0", "volume": "1.00", "zoom_fov": "75.0"}
        var changed := Preferences.DEFAULTS.duplicate()
        changed[field] = high
        console.execute("set %s %s" % [setting, maximum.get(field, str(high))])
        _check(console.draft() == changed, "upper bound " + field)
        console.execute("reset " + setting)
        _check(console.draft() == Preferences.DEFAULTS, "reset " + field)
    console.execute("/SET cg_zoomFov 10.1")
    console.execute("\\SENSITIVITY 0.1")
    console.execute("cg_drawGun 0")
    console.execute("set s_volume 0.5")
    console.execute("cg_fov 75")
    var expected := Preferences.DEFAULTS.duplicate()
    expected.merge({"zoom_fov": 101, "sensitivity": 1, "weapon": 0, "volume": 50, "fov": 75}, true)
    _check(console.draft() == expected, "exact integer Setup units")
    _check(" ".join(console.execute("s_volume")).begins_with("s_volume = 0.50 ")
            and " ".join(console.execute("cg_zoomfov")).begins_with("cg_zoomFov = 10.1 "),
            "player-facing units")
    console.execute("s_volume 0.03")
    _check(console.draft().get("volume") == 3, "hundredths")
    console.execute("set hud_scale 75")
    _check(console.draft().get("hud_scale") == 75 and console.execute("hud_scale")
            == PackedStringArray(["hud_scale = 75  (75 to 100, default 100)"]), "HUD scale percent")
    console.execute("reset hud_scale")
    _check(console.draft().get("hud_scale") == 100, "reset HUD scale")
    var before := console.draft()
    console.execute("set zoom_sensitivity 10")
    _check(console.execute("zoom_sensitivity") == PackedStringArray([
            "zoom_sensitivity = 10  (10 to 300, default 100)"]), "zoom sensitivity percent")
    console.execute("reset zoom_sensitivity")
    _check(console.draft() == before, "reset zoom independently of sensitivity and field of view")

func _syntax() -> void:
    for line in ["", "/", "  ", "help extra", "set", "set cg_fov", "set cg_fov 90 91",
            "reset", "reset cg_fov 1", "cg_drawCrosshair 1", "m_pitch 1", "cg_fov 74",
            "cg_fov 131", "cg_fov 90.0", "cg_zoomFov 9.9", "cg_zoomFov 75.1", "cg_drawGun 2",
            "hud_scale 74", "hud_scale 101", "hud_scale 75.5", "hud_scale 90%",
            "zoom_sensitivity 9", "zoom_sensitivity 301", "zoom_sensitivity 50.5", "zoom_sensitivity 75%",
            "s_volume 18", "s_volume 1.01", "s_volume 0.001", "sensitivity 0", "sensitivity 30.1",
            "cg_fov 90;list", "cg_fov 90\n", "cg_fov\t90", "cg_fov 90\r", "//cg_fov 90",
            "exec ../file", "set cg_fov $(cmd)", "cg_fov ９０", "cg_fov 90".rpad(97)]:
        _reject(line)
    for token in [".5", "1.", "1.00", "-1", "+1", "01", "1e1", "1.2.3", "NaN", "9".repeat(76)]:
        _reject("sensitivity " + token)
    _check(not " ".join(console.execute("echo marker")).contains("marker"), "no input echo")
    console.execute("cg_fov 90".rpad(96))
    _check(console.draft().get("fov") == 90, "96 characters accepted")

func _completion() -> void:
    _check(console.open(Preferences.DEFAULTS, Bindings.defaults()), "open for completion")
    var options := console.complete("")
    var ordered := options.duplicate()
    ordered.sort()
    _check(options == ordered and options.size() == Preferences.DEFAULTS.size() + 17, "sorted names")
    var help := " ".join(console.execute("help"))
    for action in ["clear", "done", "cancel", "configs", "exec", "writeconfig", "deleteconfig",
            "bindactions", "unbind", "savebinds", "discardbinds"]:
        _check(action in options and help.contains(action), "view action " + action)
    _check(console.complete("/Set CG_z") == PackedStringArray(["/set cg_zoomFov"])
            and console.complete("set ZOOM") == PackedStringArray(["set zoom_sensitivity"])
            and console.complete("\\reset cg_f") == PackedStringArray(["\\reset cg_fov"])
            and console.complete("bind mouse") == PackedStringArray(["bind Mouse1", "bind Mouse2"])
            and console.complete("set ").size() == Preferences.DEFAULTS.size(),
            "whole-line replacements")
    _check(console.complete("set cg_fov 9").is_empty() and console.complete("bind ;").is_empty()
            and console.complete("help\n").is_empty(), "no invalid completions")

func _binding_syntax() -> void:
    var saves: Array[Array] = []
    var persist := func(keys: Array) -> bool:
        saves.append(keys)
        return true
    _check(console.open(Preferences.DEFAULTS, [], Callable(), persist), "no controls")
    _reject("bind J +attack")
    _reject("savebinds")
    _check(console.open(Preferences.DEFAULTS, Bindings.defaults(), Callable(), persist), "controls")
    _check(console.execute("bindactions") == PackedStringArray(Bindings.action_words().keys()),
            "list supported action words")
    _check(console.complete("bind mouse").size() == 5
            and console.complete("unbind mouse").size() == 2
            and console.complete("/BIND  j  +At") == PackedStringArray(["/bind J +attack"])
            and console.complete("bind wheelup ").size() == 11
            and console.complete("bind wheelup +").is_empty(), "key and action completion")
    for line in ["bind J +attack r", "bind J +attack primary ", "bind unknown +", "bind J ++",
            "unbind W ", "bind J weapon1 replace ", "savebinds "]:
        _check(console.complete(line).is_empty(), "no invalid or replacement completions")
    for line in ["bind", "bindactions x", "bind unknown +attack", "bind J +", "bind J +1",
            "bind J ++attack", "bind J +attack+", "bind J +attack;quit", "bind J +exec",
            "bind J +attack\nunbind W", "bind J attack", "bind J weapon 1", "bind J weapon10",
            "bind J +attack second", "bind J +attack replace primary", "bind J +attack replace x",
            "bind J +attack primary replace x", "bind J +attack replace replace", "unbind",
            "unbind J", "unbind W replace", "bind WheelUp +attack primary replace",
            "savebinds now", "discardbinds now", "+attack", "set cg_fov +90", "s_volume 0.+1"]:
        _reject(line)
    _check(not console.has_binding_edits() and saves.is_empty(), "syntax failures never save")

func _binding_edits() -> void:
    var saves: Array[Array] = []
    var persist := func(keys: Array) -> bool:
        saves.append(keys.duplicate())
        keys.clear()
        return saves.size() > 1
    var original := Bindings.defaults()
    _check(console.open(Preferences.DEFAULTS, original, Callable(), persist), "editable controls")
    original.clear()
    console.execute("cg_fov 103")
    console.execute("bind W +forward")
    console.execute("savebinds")
    _check(not console.has_binding_edits() and saves.is_empty(), "unchanged controls")
    console.execute("/BIND J +ATTACK")
    console.execute("bind J +attack")
    _check(console.has_binding_edits() and console._keys[15] == KEY_J
            and console.execute("bind J") == PackedStringArray(["J = Attack"]), "first free slot")
    _check("Mouse1 = Attack (primary)" in console.execute("bindlist"), "show primary binding")
    console.execute("unbind Mouse1")
    var rows := console.execute("bindlist")
    _check("J = Attack (alternate)" in rows and "J = Attack (primary)" not in rows,
            "distinguish a lone alternate from a primary")
    console.execute("bind Mouse1 +attack primary")
    _reject("bind K +attack replace")
    _reject("bind K +attack alternate")
    _reject("bind J +attack primary")
    _reject("bind J +zoom")
    _reject("savebinds")
    _check(saves.size() == 1 and saves[0] == console._keys and console.has_binding_edits(),
            "failed save retains detached draft")
    console.execute("discardbinds")
    _check(console._keys == Bindings.defaults() and not console.has_binding_edits(),
            "discard after failure restores original")
    console.execute("bind J +attack")
    console.execute("bind J +zoom replace")
    console.execute("bind Semicolon +zoom alternate replace")
    console.execute("bind WheelDown weapon1 primary replace")
    console.execute("unbind W")
    console.execute("bind Up +forward")
    var expected := Bindings.defaults()
    expected[0] = KEY_UP
    expected[17] = KEY_SEMICOLON
    expected[20] = 0
    expected[22] = -MOUSE_BUTTON_WHEEL_DOWN
    console.execute("savebinds")
    _check(saves.size() == 2 and saves[1] == expected and Bindings.valid(saves[1])
            and console._keys == expected and not console.has_binding_edits(), "save moved keys")
    console.execute("unbind Up")
    console.execute("discardbinds")
    _check(console._keys == expected and console.draft().fov == 103, "discard to last save only")
    console.execute("unbind Up")
    console.close()
    _check(not console.has_binding_edits() and not console._save_keys.is_valid()
            and console._keys.is_empty() and console._saved_keys.is_empty(), "forget control drafts")
    _check(console.open(Preferences.DEFAULTS, Bindings.defaults()), "new read-only session")
    _reject("savebinds")
    _check(saves.size() == 2 and not console.has_binding_edits(), "no implicit save")

func _configs() -> void:
    var bank := MemoryBank.new()
    _check(console.open(Preferences.DEFAULTS, Bindings.defaults(), bank.fetch), "snapshot session")
    for line in ["configs extra", "writeconfig", "writeconfig a confirm", "writeconfig a replace x",
            "deleteconfig a", "deleteconfig a replace", "deleteconfig a confirm x", "exec",
            "exec a b", "exec a.cfg", "exec ../file", "writeconfig 1", "writeconfig _a",
            "deleteconfig .. confirm", "writeconfig " + "a".repeat(25), "exec a;list"]:
        _reject(line)
    _check(console.complete("exec a.").is_empty() and console.complete("exec a ").is_empty()
            and bank.requests == 0, "reject malformed commands before requesting a bank")
    _check(console.execute("configs") == PackedStringArray(["No saved snapshots."]), "empty list")
    _reject("exec missing")
    _reject("deleteconfig missing confirm")
    console.execute("cg_fov 103")
    console.execute("color2 7")
    console.execute("hud_scale 83")
    console.execute("zoom_sensitivity 117")
    var original := console.draft()
    console.execute("/WrItEcOnFiG Zoom_1")
    console.execute("cg_fov 112")
    _reject("writeconfig ZOOM_1")
    _check(bank.settings.get("zoom_1") == original, "independent case-folded snapshot")
    console.execute("writeconfig Alpha")
    console.execute("writeconfig ZOOM_1 RePlAcE")
    var replacement := console.draft()
    _check(bank.settings.get("zoom_1") == replacement, "explicit overwrite")
    _check(console.execute("configs") == PackedStringArray(["alpha", "zoom_1"])
            and console.complete("/EXEC ") == PackedStringArray(["/exec alpha", "/exec zoom_1"])
            and console.complete("\\writeconfig Z") == PackedStringArray(["\\writeconfig zoom_1"])
            and console.complete("deleteconfig A") == PackedStringArray(["deleteconfig alpha"])
            and console.complete("deleteconfig alpha ").is_empty()
            and console.complete("writeconfig zoom_1 r").is_empty(), "sorted list and safe completion")
    console.close()
    _check(not console._configs.is_valid(), "close releases the owner callback")
    _check(console.open(Preferences.DEFAULTS, [], bank.fetch), "new draft after cancel")
    console.execute("exec ZoOm_1")
    _check(console.draft() == replacement and console.draft().get("hud_scale") == 83
            and console.draft().get("zoom_sensitivity") == 117,
            "load saved HUD scale and zoom sensitivity after cancel")
    console.execute("reset color2")
    _check(bank.settings.get("zoom_1") == replacement, "exec does not alias saved values")
    var before := console.draft()
    _reject("deleteconfig alpha")
    _check(bank.settings.has("alpha"), "missing confirmation preserves snapshot")
    console.execute("deleteconfig ALPHA CoNfIrM")
    _check(not bank.settings.has("alpha") and console.draft() == before, "immediate delete")
    console.close()

func _config_failures() -> void:
    var bank := MemoryBank.new()
    bank.settings["saved"] = Preferences.DEFAULTS.duplicate()
    bank._damaged = "synthetic"
    _check(console.open(Preferences.DEFAULTS, [], bank.fetch), "recovered session")
    for line in ["configs", "exec saved", "writeconfig saved", "writeconfig other"]:
        _check(" ".join(console.execute(line)).contains("recovered"), "recovery notice")
    console.execute("cg_fov 108")
    bank.writable = false
    var saved := bank.settings.duplicate(true)
    _reject("writeconfig saved replace")
    _reject("deleteconfig saved confirm")
    _check(bank.settings == saved, "write failures preserve snapshots")
    bank.writable = true
    bank.available = false
    for line in ["configs", "exec saved", "writeconfig stale", "deleteconfig saved confirm"]:
        _reject(line)
    _check(console.complete("exec ").is_empty() and bank.settings == saved, "stale session")
    bank.available = true
    bank.settings["saved"] = {"fov": 100}
    _reject("exec saved")
    bank.settings = {}
    for i in MemoryBank.MAX_CONFIGS:
        console.execute("writeconfig player_%d" % i)
    _reject("writeconfig overflow")
    console.execute("reset cg_fov")
    console.execute("writeconfig player_0 replace")
    _check(bank.settings.size() == MemoryBank.MAX_CONFIGS
            and bank.settings.get("player_0") == Preferences.DEFAULTS, "replace at capacity")
    _check(console.open(Preferences.DEFAULTS, []), "reopen without bank")
    _reject("configs")
    _reject("writeconfig another")
    _check(console.complete("exec ").is_empty(), "no names from previous player")

func _initialize() -> void:
    _snapshots()
    _settings()
    _syntax()
    _completion()
    _binding_syntax()
    _binding_edits()
    _configs()
    _config_failures()
    if not failed:
        print("QR_COMMANDS_OK")
    quit(1 if failed else 0)
