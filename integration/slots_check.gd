# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# The runner supplies and disposes of a dedicated empty local directory.
const Slots := preload("res://slots.gd")
const Profile := preload("res://profile.gd")
const ALL := ["classic", "free", "live"]
var folder := OS.get_environment("QR_SLOT_TEST")
var directory: DirAccess
var failed := false

class InterruptedProfile:
    extends "res://profile.gd"

    func _write_new(file_name: String, text: String) -> Error:
        # A short scratch write must fail readback before either bank changes.
        return super._write_new(file_name, text.left(1))

func _initialize() -> void:
    if Profile._valid_root(folder):
        directory = DirAccess.open(folder)
    if directory == null or not _empty():
        push_error("Provide an empty QR_SLOT_TEST directory.")
        quit(2)
        return
    _initial()
    _discovery()
    _restored_slots()
    _switch()
    _path_preset()
    _damage()
    _exhaustion()
    _free_only()
    _setup_banks()
    _legacy_setup()
    _appearance_banks()
    _binding_banks()
    _display_banks()
    _display_discovery()
    _audio_banks()
    _audio_discovery()
    _dlss_banks()
    _career_reset()
    _career_failures()
    _check(directory.make_dir("banks") == OK and Profile.self_test(folder.path_join("banks")) == OK,
            "profile and named config storage")
    if not failed:
        print("QR_SLOTS_OK")
    quit(1 if failed else 0)

func _empty() -> bool:
    directory.include_hidden = true
    if directory.list_dir_begin() != OK:
        return false
    var empty := directory.get_next() == ""
    directory.list_dir_end()
    return empty

func _check(condition: bool, label: String) -> void:
    if not condition:
        failed = true
        push_error("Slot check failed: " + label)

func _initial() -> void:
    _check(Slots.is_fresh(folder, ALL) and Slots.is_fresh(folder, ["free"]), "new installation")
    for modes in [[], ["free", "../live"], ["free", "free"], [1], [""]]:
        _check(not Slots.is_fresh(folder, modes), "invalid supported modes")
    for path in ["", "relative", folder.path_join(".."), folder.path_join("missing")]:
        _check(not Slots.is_fresh(path, ALL), "invalid or absent directory")
    _check(Slots.latest(folder, ALL) == {}, "no former selection")
    var rows := Slots.entries(folder, "classic")
    _check(rows.size() == 8, "eight slots")
    for row in rows:
        _check(row == {"available": true, "used": false, "name": "Player", "recovered": false}, "unused")
    for row in Slots.entries(folder, "../free"):
        _check(not row.available, "invalid mode")
    _check(Slots.choose(folder, "../free", 0, "One", "rt") == ERR_INVALID_PARAMETER, "mode")
    for slot in [-1, 8]:
        _check(Slots.choose(folder, "classic", slot, "One", "rt") == ERR_INVALID_PARAMETER, "range")
    _check(Slots.choose(folder, "live", 0, "bad;name", "rt") == ERR_INVALID_DATA, "name")
    _check(Slots.choose(folder, "live", 0, "One", "broken") == ERR_INVALID_DATA, "preset")
    _check(_empty(), "read-only listing and rejected writes")

func _discovery() -> void:
    var root := folder.path_join("runtime")
    _check(directory.make_dir("runtime") == OK, "runtime folder")
    var profile := Profile.new()
    _check(profile.open_setup(root, "live", 7) == OK, "discovery setup")
    for name in ["session.log", "runtime.json", "profile-free-0.a.json.log", "profile-live-8.a.json",
            "display-free-0.a.json", "display.a.json.log", "display.c.json",
            "audio-free-0.a.json", "audio.a.json.log", "audio.c.json"]:
        _check(profile._write_new(name, "{}") == OK, "unrelated file")
    _check(Slots.is_fresh(root, ALL), "ignore unrelated files")
    _check(profile.save() == OK and not Slots.is_fresh(root, ALL), "setup alone in last slot")
    _check(Slots.is_fresh(root, ["free", "classic"]), "ignore unsupported setup")
    _check(profile.open_bindings(root, "free", 6) == OK and profile.save() == OK, "controls alone")
    _check(not Slots.is_fresh(root, ["free"]) and Slots.is_fresh(root, ["classic"]), "controls by mode")
    _check(Slots.choose(root, "classic", 5, "Player", "faithful") == OK
            and not Slots.is_fresh(root, ["classic"]), "default identity alone")

    root = folder.path_join("configs")
    _check(directory.make_dir("configs") == OK and profile.open_configs(root, "free", 2) == OK, "configs folder")
    _check(Slots.is_fresh(root, ALL) and not Slots.entries(root, "free")[2].used, "empty configs")
    _check(profile.put_config("duel", Profile.Preferences.DEFAULTS) == OK, "save a config")
    _check(not Slots.is_fresh(root, ALL) and Slots.is_fresh(root, ["live"]), "config discovery")
    _check(Slots.entries(root, "free")[2].used and not Slots.entries(root, "classic")[2].used, "config owner")
    _check(profile.remove_config("duel") == OK and not Slots.entries(root, "free")[2].used, "last config removed")

    root = folder.path_join("broken")
    _check(directory.make_dir("broken") == OK and profile.open_profile(root, "free", 0) == OK, "damage folder")
    _check(profile._write_new("profile-free-0.b.json", "{") == OK
            and not Slots.is_fresh(root, ["free"]), "sole corrupt second bank")
    _check(profile._write_new("SETUP-LIVE-7.A.JSON", "{}") == OK
            and not Slots.is_fresh(root, ["live"]), "case-insensitive damaged setup")
    _check(DirAccess.make_dir_absolute(root.path_join("bindings-classic-3.a.json")) == OK
            and not Slots.is_fresh(root, ["classic"]), "obstructed controls")

    root = folder.path_join("residue")
    _check(directory.make_dir("residue") == OK and profile.open_profile(root, "live", 0) == OK, "residue folder")
    _check(profile._write_new("setup-classic-0.a.json.damaged-1", "{") == OK
            and not Slots.is_fresh(root, ["classic"]), "retained damage")
    _check(profile._write_new("bindings-free-7.b.json.tmp-0", "{") == OK
            and not Slots.is_fresh(root, ["free"]), "interrupted save")
    _check(Slots.is_fresh(folder, ALL), "no recursive discovery")

func _restored_slots() -> void:
    var root := folder.path_join("restored")
    var key := "f".repeat(64)
    var profile := Profile.new()
    _check(directory.make_dir("restored") == OK and profile.open_profile(root, "live", 7, key) == OK
            and profile.save() == OK and profile.save() == OK, "paired career banks")
    var dir := DirAccess.open(root)
    _check(dir != null and dir.remove("profile-live-7-%s.a.json" % key) == OK, "restore second bank only")
    for template in ["profile-live-0-%s.b.json.tmp-1", "profile-live-1-%s.a.json.damaged-2",
            "profile-live-2-%sx.a.json", "profile-live-3-%s.c.json", "setup-live-4-%s.b.json"]:
        _check(profile._write_new(template % key, "{}") == OK, "unrelated career filename")
    _check(dir.make_dir("profile-live-5-%s.b.json" % key) == OK, "directory is not a career")
    var rows := Slots.entries(root, "live")
    for slot in rows.size():
        _check(rows[slot].used == (slot == 7), "recognize only a direct career bank")
    _check(not Slots.entries(root, "classic")[7].used and Slots.latest(root, ALL).is_empty(),
            "restored career cannot select player or mode")
    if OS.get_name() == "Windows":
        var mixed := "Profile-CLASSIC-6-%s.A.Json" % key.to_upper()
        var path := root.path_join(mixed)
        _check(profile.open_profile(root, "classic", 6, key) == OK
                and profile._write_new(mixed, profile._encode(Profile._empty_profile(1))) == OK,
                "create mixed-case Classic bank")
        _check(Slots.entries(root, "classic")[6].used, "mixed-case bank marks its slot used")
        _check(FileAccess.set_hidden_attribute(path, true) == OK and FileAccess.get_hidden_attribute(path),
                "hide restored bank")
        _check(Slots.entries(root, "classic")[6].used and not Slots.entries(root, "live")[6].used
                and Slots.latest(root, ALL).is_empty(), "hidden bank marks only its own slot used")
        _check(FileAccess.set_hidden_attribute(path, false) == OK, "restore visible attribute")

func _switch() -> void:
    var profile := Profile.new()
    var key := "a".repeat(64)
    _check(profile.open_profile(folder, "classic", 0, key) == OK, "campaign open")
    _check(profile.record(0, 3, 2, Profile.EMPTY) == OK, "campaign save")
    _check(not Slots.is_fresh(folder, ALL) and Slots.is_fresh(folder, ["free"]), "campaign alone")
    var before := _bank_bytes(folder)
    for mode in ALL:
        var entries := Slots.entries(folder, mode)
        for slot in entries.size():
            _check(entries[slot].used == (mode == "classic" and slot == 0),
                    "restored career marks only its own slot used")
    _check(_bank_bytes(folder) == before, "listing leaves restored career intact")
    _check(Slots.latest(folder, ALL) == {}, "ignore campaign banks")
    _check(profile.open_profile(folder, "classic", 0) == OK, "legacy open")
    profile.settings.name = "Original"
    _check(profile.record(0, 5, 1, [1, 0, 0, 0, -2, 0]) == OK, "legacy save")
    _check(Slots.latest(folder, ALL) == {"mode": "classic", "slot": 0,
            "name": "Original", "preset": "faithful"}, "legacy selection")

    # No delays between writes. Verify the persisted tie-breaker even if the
    # filesystem clock rolls into a new second while the test runs.
    var generation := 1
    for sample in [["live", 7, "Seven", "rt"], ["free", 0, "First", "faithful"],
            ["classic", 0, "Renamed", "enhanced"], ["live", 7, "Last", "faithful"]]:
        _check(Slots.choose(folder, sample[0], sample[1], sample[2], sample[3]) == OK, "switch")
        _check(Slots.latest(folder, ALL) == {"mode": sample[0], "slot": sample[1],
                "name": sample[2], "preset": sample[3]}, "restore")
        _check(profile.open_profile(folder, sample[0], sample[1]) == OK, "reopen")
        generation += 1
        _check(profile._progress.generation == generation, "persistent sequence")
    _check(directory.get_files().size() == 6, "only profile banks")
    _check(Slots.latest(folder, ["../free", "classic", "free"]).get("name") == "Renamed", "supported subset")
    _check(Slots.latest(folder, []) == {}, "no supported mode")
    _check(Slots.entries(folder, "free")[0].name == "First", "separate modes")
    _check(not Slots.entries(folder, "live")[0].used, "separate slots")
    _check(profile.open_profile(folder, "classic", 0) == OK and profile.is_unlocked(1)
            and profile.best_rank(0, 5) == 1 and profile.medal_totals() == [1, 0, 0, 0, -2, 0],
            "preserve progress on rename")
    _check(profile.open_profile(folder, "classic", 0, key) == OK and profile.best_rank(0, 3) == 2
            and profile.settings == Profile.DEFAULTS, "campaign unchanged")

func _path_preset() -> void:
    var root := folder.path_join("graphics")
    var key := "f".repeat(64)
    var profile := Profile.new()
    _check(directory.make_dir("graphics") == OK
            and Slots.choose(root, "classic", 2, "Pilot", "rt") == OK
            and Slots.choose(root, "classic", 2, "Pilot", "path") == OK, "upgrade RT slot")
    var saved := Slots.latest(root, ALL)
    _check(saved == {"mode": "classic", "slot": 2, "name": "Pilot", "preset": "path"}
            and not Slots.entries(root, "classic")[2].recovered, "restore Path Tracing selection")
    _check(profile.open_profile(root, "classic", 2, key) == OK, "open campaign with Path Tracing")
    profile.settings.preset = "path"
    _check(profile.record(0, 3, 1, Profile.EMPTY) == OK
            and profile.open_profile(root, "classic", 2, key) == OK and not profile.recovered
            and profile.settings.preset == "path" and profile.is_unlocked(1), "restore campaign with Path Tracing")
    var before := _bank_bytes(root)
    _check(Slots.choose(root, "classic", 2, "Pilot", "Path Tracing") == ERR_INVALID_DATA
            and Slots.latest(root, ALL) == saved and _bank_bytes(root) == before,
            "reject a display label without replacing a valid preset or campaign")

func _damage() -> void:
    var profile := Profile.new()
    _check(profile.open_profile(folder, "live", 7) == OK, "damage fixture")
    var bank := profile._current
    _check(directory.rename(bank, bank + ".original") == OK, "retain original")
    _check(profile._write_new(bank, "{") == OK, "truncated newest bank")
    _check(Slots.entries(folder, "live")[7] == {"available": true, "used": true,
            "name": "Seven", "recovered": true}, "validated fallback")
    _check(Slots.latest(folder, ["live"]).get("preset") == "rt", "recover preset")
    _check(not Slots.is_fresh(folder, ["live"]), "recovered identity")
    _check(Slots.choose(folder, "live", 7, "Recovered", "rt") == OK, "save recovered")
    _check(not Slots.entries(folder, "live")[7].recovered, "repaired bank")

    var corrupt := "profile-free-6.a.json"
    _check(profile._write_new(corrupt, "{}") == OK, "invalid sole bank")
    _check(not Slots.entries(folder, "free")[6].available, "unavailable slot")
    _check(Slots.choose(folder, "free", 6, "New", "rt") == ERR_FILE_CORRUPT, "no reset")
    _check(FileAccess.get_file_as_string(folder.path_join(corrupt)) == "{}"
            and not directory.file_exists("profile-free-6.b.json"), "preserve damage")
    _check(directory.make_dir("profile-free-5.b.json") == OK, "obstruct bank")
    _check(Slots.choose(folder, "free", 5, "New", "rt") == ERR_FILE_BAD_PATH, "directory refused")
    _check(Slots.latest(folder, ["free"]).get("name") == "First", "skip bad slots")

func _free_only() -> void:
    var profile := Profile.new()
    _check(profile.open_profile(folder, "classic", 4) == OK, "separate selection")
    var candidate := profile._progress.duplicate()
    candidate.generation = 10000
    _check(profile._commit(candidate) == OK, "high counter")
    var free := ["free"]
    _check(Slots.choose(folder, "live", 3, "Pilot", "rt", free) == ERR_INVALID_PARAMETER, "unsupported")
    _check(Slots.choose(folder, "free", 4, "Pilot", "faithful", free) == OK, "standalone")
    _check(profile.open_profile(folder, "free", 4) == OK and profile._progress.generation < 10000,
            "Free selection ignores other counters")

func _setup_banks() -> void:
    var profile := Profile.new()
    var latest := Slots.latest(folder, ALL)
    var defaults := Profile.Preferences.DEFAULTS
    _check(profile.open_setup(folder, "free", 7) == OK and profile.save() == OK, "setup before player")
    _check(Slots.entries(folder, "free")[7].used, "settings alone count as saved")
    _check(profile.open_setup(folder, "classic", 0) == OK and profile.settings == defaults, "setup defaults")
    _check(not profile.is_unlocked(0) and profile.record(0, 1, 1, Profile.EMPTY) != OK, "separate career")
    for value in [true, -1, 101, 2.5, "12"]:
        profile.settings.volume = value
        _check(profile.save() == ERR_INVALID_DATA, "reject bad volume")
    profile.settings.volume = 12
    profile.settings.extra = 0
    _check(profile.save() == ERR_INVALID_DATA, "unknown setting")
    profile.settings.erase("extra")
    _check(profile.save() == OK, "save setup")
    var stale := Profile.new()
    _check(stale.open_setup(folder, "classic", 0) == OK, "second reader")
    profile.settings.fov = 103
    _check(profile.save() == OK and stale.save() == ERR_BUSY, "prevent stale updates")
    for sample in [["live", 0], ["free", 0], ["classic", 1]]:
        _check(profile.open_setup(folder, sample[0], sample[1]) == OK and profile.settings == defaults,
                "mode and slot isolation")
    _check(profile.open_setup(folder, "classic", 0) == OK and profile.settings.fov == 103, "restore setup")
    var bank := profile._current
    _check(directory.rename(bank, bank + ".original") == OK, "retain setup")
    _check(profile._write_new(bank, "{") == OK, "truncate setup")
    _check(profile.open_setup(folder, "classic", 0) == OK and profile.recovered
            and profile.settings.volume == 12 and profile.settings.fov == 90, "restore earlier setup")
    _check(profile.save() == OK and not profile.recovered, "repair setup")
    _check(Slots.latest(folder, ALL) == latest, "setup does not select a player")
    _check(profile.open_profile(folder, "classic", 0) == OK and profile.settings.name == "Renamed"
            and profile.best_rank(0, 5) == 1, "setup leaves identity and results intact")

func _legacy_setup() -> void:
    var root := folder.path_join("legacy-setup")
    var profile := Profile.new()
    var stale := Profile.new()
    var legacy := {
        "sensitivity": 51, "invert": 1, "fov": 103, "zoom_fov": 211, "autoswitch": 0,
        "weapon": 0, "simple_items": 1, "crosshair": 0, "crosshair_size": 40,
        "reduce_bob": 1, "marks": 0, "fps": 1, "volume": 12
    }
    var original := {"generation": 7, "settings": legacy}
    var expected := Profile.Preferences.DEFAULTS.duplicate()
    expected.merge(legacy, true)
    var first := "setup-free-0.a.json"
    var second := "setup-free-0.b.json"
    _check(directory.make_dir("legacy-setup") == OK and profile.open_setup(root, "free", 0) == OK
            and profile._write_new(first, profile._encode(original)) == OK, "legacy setup fixture")
    var before := _bank_bytes(root)
    _check(profile.open_setup(root, "free", 0) == OK and not profile.recovered
            and profile._progress == original and profile.settings == expected
            and profile.settings.crosshair_style == 0 and profile.settings.rail_rings == 5
            and profile.settings.hud_scale == 100 and profile.settings.zoom_sensitivity == 100
            and Profile.Preferences.valid(profile.settings), "legacy setup gains editable defaults")
    _check(stale.open_setup(root, "free", 0) == OK and _bank_bytes(root) == before,
            "legacy setup reads leave both banks untouched")
    stale.settings = legacy.duplicate()
    _check(stale.save() == ERR_INVALID_DATA and _bank_bytes(root) == before, "legacy schema is read-only")
    _check(stale.open_setup(root, "free", 0) == OK, "reopen legacy reader")
    profile.settings.crosshair_style = 10
    profile.settings.rail_rings = 1
    var edited := profile.settings.duplicate()
    _check(profile.save() == OK and profile._current == second and profile._progress.generation == 8
            and _bank_bytes(root, second) == before, "explicit save preserves original setup bank")
    var migrated := _bank_bytes(root)
    _check(stale.save() == ERR_BUSY and _bank_bytes(root) == migrated, "reject stale legacy writer")
    _check(profile.open_setup(root, "free", 0) == OK and not profile.recovered
            and profile._progress.settings == edited and profile.settings == edited, "reload migrated setup")
    _check(profile._dir.rename(second, second + ".original") == OK and profile._write_new(second, "{") == OK,
            "damage migrated bank")
    var interrupted := InterruptedProfile.new()
    _check(interrupted.open_setup(root, "free", 0) == OK and interrupted.save() == ERR_FILE_CANT_WRITE
            and interrupted._progress == original and FileAccess.get_file_as_string(root.path_join(second)) == "{",
            "interrupted migration keeps the original snapshot and damaged bank")
    var damaged := _bank_bytes(root)
    _check(profile.open_setup(root, "free", 0) == OK and profile.recovered and profile.settings == expected
            and profile._progress == original and _bank_bytes(root) == damaged, "recover original without writing")
    _check(profile.save() == OK and not profile.recovered and profile._progress.settings == expected
            and FileAccess.get_file_as_bytes(root.path_join(first)) == before[first], "migrate recovered setup")

    var mixed := legacy.duplicate()
    mixed.erase("volume")
    mixed.crosshair_style = 1
    var partial := expected.duplicate()
    partial.erase("rail_rings")
    var invalid := [legacy.merged({"volume": 101}, true), mixed, legacy.merged({"crosshair_style": 0}),
            partial, expected.merged({"extra": 0}), expected.merged({"rail_rings": 0}, true)]
    for i in invalid.size():
        var slot: int = i + 1
        _check(profile.open_setup(root, "free", slot) == OK and profile._write_new("setup-free-%d.a.json" % slot,
                profile._encode({"generation": 1, "settings": invalid[i]})) == OK, "invalid setup fixture")
        _check(profile.open_setup(root, "free", slot) == ERR_FILE_CORRUPT and profile.save() == ERR_UNCONFIGURED,
                "reject malformed setup even with valid digest")
    _check(profile.open_setup(root, "free", 7) == OK, "legacy digest fixture")
    var tampered := profile._encode(original).replace('"volume":12', '"volume":13')
    _check(profile._write_new("setup-free-7.a.json", tampered) == OK
            and profile.open_setup(root, "free", 7) == ERR_FILE_CORRUPT and profile.save() == ERR_UNCONFIGURED,
            "reject tampered legacy setup before migration")
    _legacy_hud(legacy)

func _legacy_hud(base: Dictionary) -> void:
    # Freeze all 27 previous fields independently of the current defaults.
    var old := base.merged({
        "crosshair_style": 7, "health_color": 0, "target_names": 0, "timer": 1, "rewards": 0,
        "attacker": 0, "ammo_warning": 0, "team_overlay": 2, "friend_marks": 0, "lagometer": 0,
        "reduce_gore": 1, "hide_brass": 1, "rail_core": 6, "rail_rings": 3
    })
    var full := old.merged({"hud_scale": 100, "zoom_sensitivity": 100})
    var scaled := old.merged({"hud_scale": 81, "zoom_sensitivity": 100})
    var root := folder.path_join("legacy-hud")
    var profile := Profile.new()
    var stale := Profile.new()
    var setup := {"generation": 4, "settings": old}
    _check(directory.make_dir("legacy-hud") == OK and profile.open_setup(root, "live", 4) == OK
            and profile._write_new("setup-live-4.a.json", profile._encode(setup)) == OK, "old HUD setup")
    var before := _bank_bytes(root)
    _check(profile.open_setup(root, "live", 4) == OK and not profile.recovered
            and profile._progress == setup and profile.settings == full
            and _bank_bytes(root) == before, "setup read supplies scale and zoom sensitivity defaults")
    profile.settings = old.duplicate()
    _check(profile.save() == ERR_INVALID_DATA, "old setup requires all fields on write")
    profile.settings = scaled.duplicate()
    _check(profile.save() == OK and _bank_bytes(root, "setup-live-4.b.json") == before
            and profile.open_setup(root, "live", 4) == OK and profile.settings == scaled
            and profile._progress.settings == scaled, "persist scaled setup without replacing old bank")

    var configs := {"generation": 2, "settings": {"duel": old, "team": old}}
    _check(profile.open_configs(root, "live", 4) == OK and profile._write_new(
            "configs-live-4.a.json", profile._encode(configs)) == OK, "old HUD snapshots")
    before = _bank_bytes(root)
    _check(profile.open_configs(root, "live", 4) == OK and not profile.recovered
            and profile._progress == configs and profile.settings == {"duel": full, "team": full}
            and stale.open_configs(root, "live", 4) == OK and _bank_bytes(root) == before,
            "snapshot reads preserve the original bank and supply missing defaults")
    _check(profile.put_config("new", old) == ERR_INVALID_DATA and _bank_bytes(root) == before,
            "new snapshots require all fields")
    _check(profile.put_config("duel", scaled, true) == OK
            and stale.remove_config("team") == ERR_BUSY and _bank_bytes(root, "configs-live-4.b.json") == before,
            "migrating one snapshot preserves the old bank and rejects stale deletion")
    _check(profile.open_configs(root, "live", 4) == OK and not profile.recovered
            and profile.settings == {"duel": scaled, "team": full} and profile._progress.settings == profile.settings,
            "reload edited and untouched snapshots after migration")
    var prior := old.merged({"hud_scale": 81})
    var invalid := {"generation": 3, "settings": {"duel": prior, "team": old.merged({"hud_scale": 74})}}
    _check(profile.open_configs(root, "live", 5) == OK and profile._write_new(
            "configs-live-5.a.json", profile._encode(invalid)) == OK
            and profile.open_configs(root, "live", 5) == ERR_FILE_CORRUPT,
            "invalid scale cannot receive a default during migration")
    _legacy_zoom(prior)

func _legacy_zoom(prior: Dictionary) -> void:
    var root := folder.path_join("legacy-zoom")
    var setup := Profile.new()
    var configs := Profile.new()
    var stale_setup := Profile.new()
    var stale_configs := Profile.new()
    var original := {"generation": 5, "settings": prior}
    var snapshots := {"generation": 7, "settings": {"duel": prior, "team": prior}}
    var expected := prior.merged({"zoom_sensitivity": 100})
    var slow := prior.merged({"zoom_sensitivity": 10})
    var fast := prior.merged({"zoom_sensitivity": 300})
    _check(directory.make_dir("legacy-zoom") == OK and setup.open_setup(root, "classic", 0) == OK
            and configs.open_configs(root, "classic", 0) == OK
            and setup._write_new("setup-classic-0.a.json", setup._encode(original)) == OK
            and configs._write_new("configs-classic-0.a.json", configs._encode(snapshots)) == OK,
            "pre-zoom banks with custom HUD scale")
    var before := _bank_bytes(root)
    _check(setup.open_setup(root, "classic", 0) == OK and setup._progress == original
            and setup.settings == expected and configs.open_configs(root, "classic", 0) == OK
            and configs._progress == snapshots and configs.settings == {"duel": expected, "team": expected}
            and stale_setup.open_setup(root, "classic", 0) == OK
            and stale_configs.open_configs(root, "classic", 0) == OK and _bank_bytes(root) == before,
            "supply neutral zoom without changing HUD scale, aim settings or verified banks")
    setup.settings = prior.duplicate()
    _check(setup.save() == ERR_INVALID_DATA and configs.put_config("new", prior) == ERR_INVALID_DATA,
            "only reads may omit zoom sensitivity")
    for value in [9, 301, 100.0, 100.5, true, "100"]:
        setup.settings = prior.merged({"zoom_sensitivity": value})
        _check(setup.save() == ERR_INVALID_DATA and configs.put_config("new", setup.settings) == ERR_INVALID_DATA
                and _bank_bytes(root) == before, "reject invalid zoom without writing")
    setup.settings = slow.duplicate()
    _check(setup.save() == OK and configs.put_config("duel", fast, true) == OK,
            "migrate both banks at independent zoom limits")
    var saved := _bank_bytes(root)
    _check(stale_setup.save() == ERR_BUSY and stale_configs.remove_config("team") == ERR_BUSY
            and _bank_bytes(root) == saved, "stale migrations cannot overwrite new zoom values")
    _check(setup.open_setup(root, "classic", 0) == OK and not setup.recovered and setup.settings == slow
            and configs.open_configs(root, "classic", 0) == OK and not configs.recovered
            and configs.settings == {"duel": fast, "team": expected} and configs._progress.settings == configs.settings,
            "reload zoom and untouched snapshot after migration")
    setup.settings = configs.settings.duel.duplicate()
    _check(setup.save() == OK and setup.open_setup(root, "classic", 0) == OK and setup.settings == fast,
            "restore named zoom to Setup")

    # A missing HUD scale with zoom present has the previous field count but the wrong keys.
    var partial := fast.duplicate()
    partial.erase("hud_scale")
    var invalid := [partial, prior.merged({"zoom_sensitivity": 9}), prior.merged({"zoom_sensitivity": 301}),
            prior.merged({"zoom_sensitivity": 99.5}), prior.merged({"zoom_sensitivity": true})]
    for i in invalid.size():
        var slot: int = i + 1
        _check(setup.open_setup(root, "classic", slot) == OK and configs.open_configs(root, "classic", slot) == OK
                and setup._write_new("setup-classic-%d.a.json" % slot,
                    setup._encode({"generation": 1, "settings": invalid[i]})) == OK
                and configs._write_new("configs-classic-%d.a.json" % slot,
                    configs._encode({"generation": 1, "settings": {"duel": invalid[i]}})) == OK,
                "malformed zoom fixtures with matching digests")
        _check(setup.open_setup(root, "classic", slot) == ERR_FILE_CORRUPT and setup.save() == ERR_UNCONFIGURED
                and configs.open_configs(root, "classic", slot) == ERR_FILE_CORRUPT
                and configs.put_config("new", fast) == ERR_UNCONFIGURED, "reject malformed zoom records")
    var mixed := {"generation": 1, "settings": {"duel": fast, "team": prior}}
    _check(setup.open_setup(root, "classic", 6) == OK and setup._write_new("setup-classic-6.a.json",
            setup._encode({"generation": 1, "settings": fast}).replace(',"zoom_sensitivity":300', '')) == OK
            and setup.open_setup(root, "classic", 6) == ERR_FILE_CORRUPT,
            "deleting zoom from a current setup cannot bypass its digest")
    _check(configs.open_configs(root, "classic", 6) == OK
            and configs._write_new("configs-classic-6.a.json", configs._encode(mixed)) == OK
            and configs.open_configs(root, "classic", 6) == ERR_FILE_CORRUPT,
            "one missing zoom in a current snapshot bank invalidates the bank")
    _check(setup.open_setup(root, "classic", 7) == OK and configs.open_configs(root, "classic", 7) == OK
            and setup._write_new("setup-classic-7.a.json", setup._encode(original).replace(
                '"hud_scale":81', '"hud_scale":80')) == OK
            and configs._write_new("configs-classic-7.a.json", configs._encode(snapshots).replace(
                '"hud_scale":81', '"hud_scale":80')) == OK
            and setup.open_setup(root, "classic", 7) == ERR_FILE_CORRUPT
            and configs.open_configs(root, "classic", 7) == ERR_FILE_CORRUPT,
            "verify both pre-zoom digests before adding defaults")

func _appearance_banks() -> void:
    var root := folder.path_join("appearance")
    var profile := Profile.new()
    var key := "c".repeat(64)
    _check(directory.make_dir("appearance") == OK and Slots.choose(root, "classic", 0, "Pilot", "rt") == OK
            and profile.open_setup(root, "classic", 0) == OK and profile.save() == OK
            and profile.open_bindings(root, "classic", 0) == OK and profile.save() == OK
            and profile.open_display(root) == OK and profile.save() == OK
            and profile.open_audio(root) == OK and profile.save() == OK
            and profile.open_profile(root, "classic", 0, key) == OK and profile.record(0, 3, 1, Profile.EMPTY) == OK,
            "appearance neighbors")
    var neighbors := _bank_bytes(root)
    var latest := Slots.latest(root, ALL)
    for mode in ["free", "live"]:
        _check(profile._open(root, mode, 0, "", Profile.Bank.APPEARANCE) == ERR_INVALID_PARAMETER
                and profile.save() == ERR_UNCONFIGURED, "Classic appearance only")
    _check(profile._open(root, "classic", 0, key, Profile.Bank.APPEARANCE) == ERR_INVALID_PARAMETER,
            "appearance has no campaign version")
    for slot in [-1, 8]:
        _check(profile.open_appearance(root, slot) == ERR_INVALID_PARAMETER
                and profile.save() == ERR_UNCONFIGURED, "reject appearance slot")
    _check(profile.open_appearance(root, 0) == OK and profile.settings == {"choice": ""}
            and not profile.is_unlocked(0) and profile.reset_career() == ERR_INVALID_PARAMETER,
            "independent appearance default")
    var choice := "a".repeat(42) + "/b9_-z"
    for invalid in [null, 1, true, [], "model", "/", "a/", "/b", "a//b", "a/b/c", "A/b", "a/B",
            "a\\b", "../b", "a/b.c", "a/b;", "a/ b", "a/b\n", "a/\u00e9", choice + "a"]:
        profile.settings.choice = invalid
        _check(profile.save() == ERR_INVALID_DATA, "reject invalid appearance")
    for malformed in [{}, {"skin": "a/b"}, {"choice": "", "extra": 0}]:
        profile.settings = malformed
        _check(profile.save() == ERR_INVALID_DATA, "strict appearance schema")
    _check(_bank_bytes(root) == neighbors, "rejected appearances leave all banks untouched")

    var first := "appearance-classic-0.a.json"
    var second := "appearance-classic-0.b.json"
    profile.settings = {"choice": choice}
    _check(profile.save() == OK and profile._current == first and _bank_bytes(root, first) == neighbors,
            "save 48-character appearance separately")
    var stale := Profile.new()
    _check(stale.open_appearance(root, 0) == OK and stale.settings == {"choice": choice}, "restore appearance")
    profile.settings.choice = ""
    _check(profile.save() == OK and profile._current == second and stale.save() == ERR_BUSY,
            "appearance rejects stale writer")
    _check(profile.open_appearance(root, 0) == OK and profile.settings == {"choice": ""} and not profile.recovered,
            "restore mode default")
    var interrupted := InterruptedProfile.new()
    _check(interrupted.open_appearance(root, 0) == OK and interrupted.save() == ERR_FILE_CANT_WRITE
            and profile.open_appearance(root, 0) == OK and not profile.recovered and profile.settings.choice == "",
            "interrupted appearance write keeps both banks")

    var bad := profile._encode({"generation": 2, "settings": {"choice": "a/B"}})
    _check(profile._dir.rename(second, second + ".original") == OK and profile._write_new(second, bad) == OK
            and profile.save() == ERR_FILE_CORRUPT, "unexpected appearance damage blocks save")
    _check(profile.open_appearance(root, 0) == OK and profile.recovered and profile.settings.choice == choice
            and profile.save() == OK and not profile.recovered, "repair malformed choice despite valid digest")
    var preserved := false
    for name in DirAccess.get_files_at(root):
        if name.begins_with(second + ".damaged-"):
            preserved = FileAccess.get_file_as_string(root.path_join(name)) == bad
    _check(preserved, "preserve damaged appearance bytes")
    _check(profile.open_appearance(root, 7) == OK and profile.settings.choice == "", "independent appearance slot")
    profile.settings.choice = "x/y"
    _check(profile.save() == OK and profile.open_appearance(root, 0) == OK and profile.settings.choice == choice
            and profile.open_appearance(root, 7) == OK and profile.settings.choice == "x/y", "separate choices")
    var corrupt := "appearance-classic-1.a.json"
    _check(profile._write_new(corrupt, "{") == OK and profile.open_appearance(root, 1) == ERR_FILE_CORRUPT
            and profile.save() == ERR_UNCONFIGURED and FileAccess.get_file_as_string(root.path_join(corrupt)) == "{",
            "sole corrupt appearance blocks replacement")
    _check(Slots.latest(root, ALL) == latest, "appearance leaves player selection intact")
    for name in neighbors:
        _check(FileAccess.get_file_as_bytes(root.path_join(name)) == neighbors[name], "unchanged neighboring bank")

func _binding_banks() -> void:
    var profile := Profile.new()
    var latest := Slots.latest(folder, ALL)
    var defaults := Profile.Bindings.defaults()
    _check(profile.open_bindings(folder, "classic", 0) == OK, "bindings open")
    _check(profile.settings == {"keys": defaults} and not profile.is_unlocked(0), "independent controls")
    var alternate := defaults.duplicate()
    alternate[1] = -MOUSE_BUTTON_XBUTTON2
    profile.settings["keys"] = alternate
    _check(profile.save() == OK, "save alternate")
    alternate[1] = KEY_W
    _check(profile.save() == ERR_INVALID_DATA, "reject conflict")
    alternate[1] = KEY_F5
    _check(profile.save() == ERR_INVALID_DATA, "reject reserved")
    alternate[1] = KEY_J
    _check(profile.save() == OK, "save second generation")
    var bank := profile._current
    _check(directory.rename(bank, bank + ".original") == OK and profile._write_new(bank, "{") == OK,
            "damage newest controls")
    _check(profile.open_bindings(folder, "classic", 0) == OK and profile.recovered
            and profile.settings["keys"][1] == -MOUSE_BUTTON_XBUTTON2, "recover alternate")
    _check(profile.save() == OK and not profile.recovered, "repair controls")
    _check(profile.open_setup(folder, "classic", 0) == OK and profile.settings.volume == 12, "setup intact")
    for pair in [["live", 0], ["free", 0], ["classic", 5]]:
        _check(profile.open_bindings(folder, pair[0], pair[1]) == OK and profile.settings["keys"] == defaults,
                "mode and slot bindings")
    _check(profile.save() == OK and Slots.entries(folder, "classic")[5].used, "bindings count as saved")
    _check(Slots.latest(folder, ALL) == latest, "bindings leave player selection unchanged")

func _display_banks() -> void:
    var root := folder.path_join("video")
    var profile := Profile.new()
    _check(profile.open_display("relative") == ERR_INVALID_PARAMETER
            and profile.save() == ERR_UNCONFIGURED, "reject relative display root")
    _check(directory.make_dir("video") == OK and profile.open_display(root) == OK, "open display")
    _check(profile._current == "" and not profile.recovered and profile.settings == Profile.Display.DEFAULTS,
            "display defaults")
    _check(not profile.is_unlocked(0) and profile.record(0, 1, 1, Profile.EMPTY) == ERR_INVALID_PARAMETER,
            "no display career")
    for value in [true, -2, -1, 1001, 144.0, 1.5, "144", Profile.LIMIT + 1]:
        profile.settings.fps = value
        _check(profile.save() == ERR_INVALID_DATA, "reject bad frame cap")
    profile.settings.fps = 144
    profile.settings.extra = 0
    _check(profile.save() == ERR_INVALID_DATA, "reject extra display setting")
    profile.settings.erase("extra")
    profile.settings.erase("mode")
    _check(profile.save() == ERR_INVALID_DATA and DirAccess.get_files_at(root).is_empty()
            and Slots.is_fresh(root, ALL), "rejected display saves leave no files")

    var selected := {"monitor": 1, "mode": 2, "width": 1280, "height": 720, "fps": 137, "sync": 0}
    profile.settings = selected.duplicate()
    _check(profile.save() == OK and profile._current == "display.a.json", "first display bank")
    _check(not Slots.is_fresh(root, ["free"]) and Slots.latest(root, ALL) == {}, "display alone")
    for mode in ALL:
        for row in Slots.entries(root, mode):
            _check(row.available and not row.used, "display leaves slots empty")
    var stale := Profile.new()
    _check(stale.open_display(root) == OK and stale.settings == selected
            and Profile.Display.valid(stale.settings), "restore display integers")
    profile.settings = Profile.Display.DEFAULTS.duplicate()
    _check(profile.save() == OK and profile._current == "display.b.json" and stale.save() == ERR_BUSY,
            "second display bank rejects stale writer")
    _check(profile.open_display(root) == OK and profile.settings == Profile.Display.DEFAULTS
            and not profile.recovered, "newest display bank")
    var bank := profile._current
    _check(directory.rename("video/" + bank, "video/" + bank + ".original") == OK
            and profile._write_new(bank, "{") == OK, "damage newest display bank")
    _check(profile.open_display(root) == OK and profile.recovered and profile.settings == selected,
            "recover earlier display bank")
    _check(profile.save() == OK and not profile.recovered, "repair display")
    _check(Slots.choose(root, "live", 7, "Pilot", "faithful") == OK, "select with display")
    _check(profile.open_setup(root, "free", 0) == OK and profile.settings == Profile.Preferences.DEFAULTS
            and profile.save() == OK, "independent setup with separate fps setting")
    _check(profile.open_display(root) == OK and profile.settings == selected and profile.save() == OK,
            "shared display survives player and setup changes")
    _check(Slots.latest(root, ALL).get("name") == "Pilot" and profile.open_setup(root, "free", 0) == OK
            and profile.settings == Profile.Preferences.DEFAULTS, "display leaves player and setup intact")

func _display_discovery() -> void:
    var profile := Profile.new()
    for name in ["display.a.json", "DISPLAY.B.JSON.DAMAGED-1", "display.a.json.tmp-0"]:
        var root := folder.path_join(name)
        _check(directory.make_dir(name) == OK and profile.open_display(root) == OK
                and profile._write_new(name, "{") == OK, "display damage fixture")
        _check(not Slots.is_fresh(root, ["live"]), "display damage or residue alone")
        if name == "display.a.json":
            _check(profile.open_display(root) == ERR_FILE_CORRUPT and profile.save() == ERR_UNCONFIGURED,
                    "no reset on sole corrupt display bank")
    var blocked := folder.path_join("obstructed")
    _check(directory.make_dir_recursive("obstructed/display.b.json") == OK
            and not Slots.is_fresh(blocked, ALL) and profile.open_display(blocked) == ERR_FILE_BAD_PATH
            and profile.save() == ERR_UNCONFIGURED, "obstructed display bank")

func _audio_banks() -> void:
    var root := folder.path_join("sound")
    var profile := Profile.new()
    _check(profile.open_audio("relative") == ERR_INVALID_PARAMETER
            and profile.save() == ERR_UNCONFIGURED, "reject relative audio root")
    _check(directory.make_dir("sound") == OK and profile.open_audio(root) == OK, "open audio")
    _check(profile._current == "" and not profile.recovered and profile.settings == {"device": "", "master": 100},
            "audio defaults")
    _check(not profile.is_unlocked(0) and profile.record(0, 1, 1, Profile.EMPTY) == ERR_INVALID_PARAMETER,
            "no audio career")
    var key := "0123456789abcdef".repeat(4)
    for device in [null, 1, true, "Speakers", "../output", key.left(63), key + "0", key.to_upper(),
            key.left(63) + "g", key.left(63) + " "]:
        profile.settings.device = device
        _check(profile.save() == ERR_INVALID_DATA, "reject invalid audio device")
    profile.settings.device = key
    for level in [null, true, -1, 101, 42.0, 0.5, "12"]:
        profile.settings.master = level
        _check(profile.save() == ERR_INVALID_DATA, "reject invalid master volume")
    for malformed in [{"master": 100}, {"device": ""}, {"master": 100, "device": "", "label": ""}]:
        profile.settings = malformed
        _check(profile.save() == ERR_INVALID_DATA, "strict audio schema")
    _check(DirAccess.get_files_at(root).is_empty() and Slots.is_fresh(root, ALL), "no rejected audio writes")

    var selected := {"device": key, "master": 0}
    profile.settings = selected.duplicate()
    _check(profile.save() == OK and profile._current == "audio.a.json", "first audio bank")
    _check(Slots.latest(root, ALL) == {}, "audio does not select a player")
    for mode in ALL:
        _check(not Slots.is_fresh(root, [mode]), "audio alone counts across modes")
        for row in Slots.entries(root, mode):
            _check(row.available and not row.used, "audio leaves slots empty")
    var stale := Profile.new()
    _check(stale.open_audio(root) == OK and stale.settings == selected and stale.settings.master is int,
            "restore device and integer mute")
    profile.settings = Profile.AUDIO_DEFAULTS.duplicate()
    _check(profile.save() == OK and profile._current == "audio.b.json" and stale.save() == ERR_BUSY,
            "second audio bank rejects stale writer")
    _check(profile.open_audio(root) == OK and profile.settings == Profile.AUDIO_DEFAULTS and not profile.recovered,
            "restore system default")
    # Even with a correct digest a malformed device must not reach the host.
    var bank := profile._current
    var bad := profile._progress.duplicate(true)
    bad.settings.device = key.to_upper()
    _check(directory.rename("sound/" + bank, "sound/" + bank + ".original") == OK
            and profile._write_new(bank, profile._encode(bad)) == OK, "damage newest audio bank")
    _check(profile.open_audio(root) == OK and profile.recovered and profile.settings == selected,
            "recover earlier audio bank")
    _check(profile.save() == OK and not profile.recovered, "repair audio")
    _check(Slots.choose(root, "classic", 1, "Pilot", "faithful") == OK, "select with audio")
    _check(profile.open_setup(root, "classic", 1) == OK, "open independent setup")
    profile.settings.volume = 12
    _check(profile.save() == OK and profile.open_display(root) == OK and profile.save() == OK,
            "independent setup and display")
    _check(profile.open_audio(root) == OK and not profile.recovered and profile.settings == selected,
            "shared audio survives player and display changes")
    profile.settings.master = 55
    _check(profile.save() == OK and Slots.latest(root, ALL).get("name") == "Pilot"
            and profile.open_setup(root, "classic", 1) == OK and profile.settings.volume == 12
            and profile.open_display(root) == OK and profile._current == "display.a.json",
            "audio leaves player, setup and display intact")

func _audio_discovery() -> void:
    var profile := Profile.new()
    for name in ["audio.a.json", "AUDIO.B.JSON.DAMAGED-1", "audio.a.json.tmp-0"]:
        var root := folder.path_join(name)
        _check(directory.make_dir(name) == OK and profile.open_audio(root) == OK
                and profile._write_new(name, "{") == OK, "audio damage fixture")
        _check(not Slots.is_fresh(root, ["free"]), "audio damage or residue alone")
        if name == "audio.a.json":
            _check(profile.open_audio(root) == ERR_FILE_CORRUPT and profile.save() == ERR_UNCONFIGURED,
                    "no reset on sole corrupt audio bank")
    var blocked := folder.path_join("blocked")
    _check(directory.make_dir_recursive("blocked/audio.b.json") == OK
            and not Slots.is_fresh(blocked, ALL) and profile.open_audio(blocked) == ERR_FILE_BAD_PATH
            and profile.save() == ERR_UNCONFIGURED, "obstructed audio bank")

func _exhaustion() -> void:
    var profile := Profile.new()
    _check(profile.open_profile(folder, "classic", 1) == OK, "counter fixture")
    var candidate := profile._progress.duplicate()
    candidate.generation = Profile.LIMIT - 1
    _check(profile._commit(candidate) == OK, "final generation")
    _check(Slots.choose(folder, "classic", 1, "Again", "rt") == ERR_INVALID_DATA, "no wraparound")
    for label in ["Next", "Next again"]:
        _check(Slots.choose(folder, "free", 2, label, "rt") == OK, "independent counter")
        _check(Slots.latest(folder, ALL).get("name") == label, "exhaustion fallback")

func _bank_bytes(root: String, exclude: String = "") -> Dictionary:
    var banks := {}
    for file_name in DirAccess.get_files_at(root):
        if file_name != exclude:
            banks[file_name] = FileAccess.get_file_as_bytes(root.path_join(file_name))
    return banks

func _dlss_banks() -> void:
    var root := folder.path_join("scaling")
    _check(directory.make_dir("scaling") == OK, "scaling fixture")
    var bank := Profile.new()
    _check(bank.open_dlss(root) == OK and bank.settings == Profile.DLSS_DEFAULTS
            and Slots.is_fresh(root, ALL), "new profile defaults to native with Auto saved")
    for bad in [{"target": "1080p"}, {"mode": "both"}, {"rr_preferred": "Finest"},
            {"sr_manual": 1}, {"sr_manual": true}, {"sr_preferred": 11},
            {"rr_effective": "F"}, {"gpu": "device"}]:
        bank.settings = Profile.DLSS_DEFAULTS.duplicate()
        bank.settings.merge(bad, true)
        _check(bank.save() == ERR_INVALID_DATA and Slots.is_fresh(root, ALL), "reject invalid DLSS record")
    bank.settings = Profile.DLSS_DEFAULTS.duplicate()
    for feature: String in ["sr", "rr"]:
        for target: String in ["1440p", "4k"]:
            for manual: bool in [true, false]:
                bank.settings.mode = feature
                bank.settings.target = target
                bank.settings[feature + "_manual"] = manual
                if manual: bank.settings[feature + "_preferred"] = "K" if feature == "sr" else "F"
                var wanted := bank.settings.duplicate()
                _check(bank.save() == OK and not Slots.is_fresh(root, ["free"]), "shared DLSS bank")
                bank = Profile.new()
                _check(bank.open_dlss(root) == OK and bank.settings == wanted, "DLSS round trip")
    _check(bank.settings.sr_preferred == "K" and bank.settings.rr_preferred == "F"
            and not bank.settings.sr_manual and not bank.settings.rr_manual,
            "returning to Auto preserves both independent letters")
    _check(Slots.latest(root, ALL).is_empty(), "DLSS preferences cannot select a player")
    var stale := Profile.new()
    var prior := bank.settings.duplicate()
    _check(stale.open_dlss(root) == OK, "open a second DLSS handle")
    bank.settings.mode = "off"
    _check(bank.save() == OK and stale.save() == ERR_BUSY, "reject a stale DLSS writer")
    var damaged := bank._current
    var original := "scaling/" + damaged
    _check(directory.rename(original, original + ".original") == OK and bank._write_new(damaged, "{") == OK
            and bank.open_dlss(root) == OK and bank.recovered and bank.settings == prior,
            "recover the earlier DLSS preferences")
    _check(directory.rename(original, original + ".moved") == OK and bank.save() == OK
            and not bank.recovered and bank.open_dlss(root) == OK and bank.settings == prior,
            "retry when the damaged DLSS bank has already been moved")
    var scale := preload("res://dlss_page.gd").upgrade(bank.settings)
    scale.target = "auto"
    scale.output_percent = 175
    scale.target_fps = 144
    bank.settings = scale.duplicate()
    _check(bank.save() == OK and bank.open_dlss(root) == OK and bank.settings == scale,
            "custom output percentage and manual preferences survive reopening")

func _career_reset() -> void:
    var root := folder.path_join("career")
    var key := "a".repeat(64)
    var other := key.left(63) + "b"
    var profile := Profile.new()
    _check(directory.make_dir("career") == OK and not profile.has_career_results()
            and profile.reset_career() == ERR_UNCONFIGURED, "unopened career")
    for sample in [["classic", 2, key], ["classic", 1, other], ["classic", 1, ""],
            ["live", 1, key], ["free", 1, key]]:
        _check(profile.open_profile(root, sample[0], sample[1], sample[2]) == OK
                and profile.record(0, 3, 1, Profile.EMPTY) == OK
                and not profile.matches_career(root, 1, key), "other career or player")
        if sample[0] != "classic" or sample[2] == "":
            _check(not profile.has_career_results() and profile.reset_career() == ERR_INVALID_PARAMETER
                    and profile.is_unlocked(1), "only versioned Classic campaigns support reset")
    for open_bank in [profile.open_setup.bind(root, "classic", 1), profile.open_bindings.bind(root, "classic", 1),
            profile.open_display.bind(root), profile.open_audio.bind(root), profile.open_dlss.bind(root)]:
        _check(open_bank.call() == OK and profile.save() == OK and not profile.matches_career(root, 1, key)
                and not profile.has_career_results() and profile.reset_career() == ERR_INVALID_PARAMETER,
                "settings banks reject reset")
    var neighbors := _bank_bytes(root)
    _check(profile.open_profile(root, "classic", 1, key) == OK
            and profile.career_slot == 1 and profile.matches_career(root.replace("\\", "/"), 1, key)
            and profile.matches_career(root.replace("/", "\\"), 1, key), "career target and separators")
    _check(not profile.matches_career(folder, 1, key) and not profile.matches_career(root, 0, key)
            and not profile.matches_career(root, 1, other) and not profile.matches_career(root, 1, "")
            and not profile.matches_career("relative", 1, key), "wrong career target")
    _check(not profile.has_career_results() and profile.reset_career() == ERR_DOES_NOT_EXIST
            and _bank_bytes(root) == neighbors, "no write on a new career")
    var player := {"name": "Pilot", "preset": "enhanced"}
    profile.settings = player.duplicate()
    _check(profile.record(0, 1, 2, Profile.EMPTY) == OK and profile.has_career_results()
            and not profile.is_unlocked(1), "a loss without awards counts")
    for generation in [2, 5]:
        if generation == 5:
            _check(profile.record(0, 3, 1, [1, 0, 0, 0, -2, 0]) == OK
                    and profile.record(4, 5, 1, [0, 1, 2, 3, 0, 4]) == OK
                    and profile.has_career_results() and profile.is_unlocked(4), "wins and awards")
        var old := profile._current
        var before := FileAccess.get_file_as_bytes(root.path_join(old))
        _check(profile.reset_career() == OK and profile._current != old and not profile.has_career_results()
                and profile.settings == player and profile._progress.generation == generation
                and FileAccess.get_file_as_bytes(root.path_join(old)) == before, "reset advances one bank")
        _check(profile.open_profile(root, "classic", 1, key) == OK and not profile.recovered
                and profile._progress.generation == generation and profile.settings == player
                and not profile.has_career_results() and profile.medal_totals() == Profile.EMPTY
                and profile.last_stage == 0 and profile.last_skill == 1 and profile.is_unlocked(0)
                and not profile.is_unlocked(1) and not profile.is_complete(), "reload reset career")
        for row in profile._progress.rows:
            _check(row.is_empty(), "all ranks and awards cleared")
        var after := _bank_bytes(root, profile._current)
        after.erase(old)
        _check(after == neighbors and profile.reset_career() == ERR_DOES_NOT_EXIST
                and profile._progress.generation == generation, "other banks intact and repeated reset rejected")
    _check(profile.open_profile(root, "classic", 1, "invalid") == ERR_INVALID_PARAMETER
            and not profile.matches_career(root, 1, key) and profile.reset_career() == ERR_UNCONFIGURED,
            "failed open forgets previous career")

func _career_failures() -> void:
    var root := folder.path_join("career-errors")
    var key := "b".repeat(64)
    var profile := Profile.new()
    var stale := Profile.new()
    _check(directory.make_dir("career-errors") == OK and profile.open_profile(root, "classic", 0, key) == OK
            and profile.record(0, 2, 2, Profile.EMPTY) == OK and stale.open_profile(root, "classic", 0, key) == OK
            and profile.record(0, 4, 1, [0, 1, 0, 0, -1, 0]) == OK, "career failure fixture")
    var expected := profile._progress.duplicate(true)
    var before := _bank_bytes(root)
    _check(stale.reset_career() == ERR_BUSY and stale.best_rank(0, 2) == 2 and _bank_bytes(root) == before,
            "stale reset cannot clear newer results")
    var interrupted := InterruptedProfile.new()
    _check(interrupted.open_profile(root, "classic", 0, key) == OK
            and interrupted.reset_career() == ERR_FILE_CANT_WRITE and interrupted._progress == expected,
            "failed reset keeps in-memory progress")
    _check(profile.open_profile(root, "classic", 0, key) == OK and profile._progress == expected
            and not profile.recovered, "interrupted reset preserves saved progress")
    for bank in before:
        _check(FileAccess.get_file_as_bytes(root.path_join(bank)) == before[bank], "unchanged bank after failure")
    var damaged := stale._current
    _check(profile._dir.rename(damaged, damaged + ".original") == OK and profile._write_new(damaged, "{") == OK
            and profile.reset_career() == ERR_FILE_CORRUPT and profile._progress == expected,
            "unexpected bank damage blocks reset")
    _check(profile.open_profile(root, "classic", 0, key) == OK and profile.recovered
            and profile._progress == expected and profile.reset_career() == OK and not profile.recovered,
            "validated fallback resets through normal recovery")
    var preserved := false
    for file_name in DirAccess.get_files_at(root):
        if file_name.begins_with(damaged + ".damaged-"):
            preserved = FileAccess.get_file_as_string(root.path_join(file_name)) == "{"
    _check(preserved, "reset preserves damaged bytes")
