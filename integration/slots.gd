# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# Menu slots v1. The host serializes all access to one trusted local directory
# on the main thread. No open handles survive a call. Campaign banks have a
# version key and are never opened here.
const Profile := preload("res://profile.gd")
const MODES := ["classic", "free", "live"]
const COUNT := 8

static func entries(folder: String, mode: String) -> Array:
    var result := []
    for slot in COUNT:
        var profile := Profile.new()
        var available := profile.open_profile(folder, mode, slot) == OK
        var used := available and profile._current != ""
        if available and not used:
            var options := Profile.new()
            used = options.open_setup(folder, mode, slot) == OK and options._current != ""
            if not used:
                used = options.open_bindings(folder, mode, slot) == OK and options._current != ""
        result.append({"name": profile.settings.name if available else "",
                "available": available, "recovered": profile.recovered, "used": used})
    return result

# Only profile.gd constructs bank names and validates their contents. Ignore
# unavailable slots during selection, but never treat them as new saves.
static func _stored(folder: String, supported: Array) -> Array:
    var result := []
    for mode in MODES:
        if mode not in supported:
            continue
        for slot in COUNT:
            var profile := Profile.new()
            if profile.open_profile(folder, mode, slot) == OK and profile._current != "":
                result.append({"mode": mode, "slot": slot, "profile": profile})
    return result

# Never propagate a nearly exhausted generation to unrelated slots. Reserve
# the upper half for independent saves. At equal timestamps these slots fall
# back to fixed mode and slot order behind the normal selection sequence.
static func _sequence(profile: Profile) -> int:
    var generation: int = profile._progress.generation
    return generation if generation < (1 << 30) else 0

static func choose(folder: String, mode: String, slot: int, player_name: String, preset: String,
        supported: Array = MODES) -> Error:
    if mode not in supported:
        return ERR_INVALID_PARAMETER
    var profile := Profile.new()
    var status := profile.open_profile(folder, mode, slot)
    if status != OK:
        return status
    profile.settings = {"name": player_name, "preset": preset}
    # File timestamps have second precision. Carry the next menu-wide sequence
    # in the existing bank generation so even rapid switches survive restart.
    # Only the candidate is advanced. _commit compares the original snapshot
    # with disk, validates settings, checks overflow and increments once.
    var candidate := profile._progress.duplicate()
    for item in _stored(folder, supported):
        candidate.generation = maxi(candidate.generation, _sequence(item.profile))
    return profile._commit(candidate)

static func latest(folder: String, supported: Array) -> Dictionary:
    var result := {}
    var newest := -1
    var generation := 0
    for item in _stored(folder, supported):
        var profile: Profile = item.profile
        # Older menu saves counted each slot separately. Compare the selected
        # valid bank's time first, never a newer corrupt or inactive bank.
        var stamp := FileAccess.get_modified_time(folder.path_join(profile._current))
        var sequence := _sequence(profile)
        if stamp < newest or (stamp == newest and sequence <= generation):
            continue
        newest = stamp
        generation = sequence
        result = {"mode": item.mode, "slot": item.slot,
                "name": profile.settings.name, "preset": profile.settings.preset}
    return result
