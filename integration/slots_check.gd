# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# The runner supplies and disposes of a dedicated empty local directory.
const Slots := preload("res://slots.gd")
const Profile := preload("res://profile.gd")
const ALL := ["classic", "free", "live"]
var folder := OS.get_environment("QR_SLOT_TEST")
var directory: DirAccess
var failed := false

func _initialize() -> void:
    if Profile._valid_root(folder):
        directory = DirAccess.open(folder)
    if directory == null or not _empty():
        push_error("Provide an empty QR_SLOT_TEST directory.")
        quit(2)
        return
    _initial()
    _switch()
    _damage()
    _exhaustion()
    _free_only()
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

func _switch() -> void:
    var profile := Profile.new()
    var key := "a".repeat(64)
    _check(profile.open_profile(folder, "classic", 0, key) == OK, "campaign open")
    _check(profile.record(0, 3, 2, Profile.EMPTY) == OK, "campaign save")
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

func _damage() -> void:
    var profile := Profile.new()
    _check(profile.open_profile(folder, "live", 7) == OK, "damage fixture")
    var bank := profile._current
    _check(directory.rename(bank, bank + ".original") == OK, "retain original")
    _check(profile._write_new(bank, "{") == OK, "truncated newest bank")
    _check(Slots.entries(folder, "live")[7] == {"available": true, "used": true,
            "name": "Seven", "recovered": true}, "validated fallback")
    _check(Slots.latest(folder, ["live"]).get("preset") == "rt", "recover preset")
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
