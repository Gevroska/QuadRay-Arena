# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# Menu slots v1. The host serializes all access to one trusted local directory
# on the main thread. No open handles survive a call. Campaign banks have a
# version key and are never opened here.
const Profile := preload("res://profile.gd")
const MODES := ["classic", "free", "live"]
const COUNT := 8

# First-run discovery v1. The host checks the root before calling. Inspect
# only direct entry names, including hidden files, links and directories.
# Any matching bank or interrupted save counts, even if it cannot be read.
static func is_fresh(folder: String, supported: Array) -> bool:
    if not Profile._valid_root(folder) or supported.is_empty() or supported.size() > MODES.size():
        return false
    for mode in supported:
        if not mode is String or mode not in MODES or supported.count(mode) != 1:
            return false
    var bank := RegEx.new()
    if bank.compile(r"^(?:display|audio|dlss|(profile|setup|bindings|appearance|configs)-([a-z]+)-([0-9])(-[0-9a-f]{64})?)" +
            r"\.[ab]\.json(?:\.(?:tmp|damaged)-[0-9]+)?$") != OK:
        return false
    var directory := DirAccess.open(folder)
    if directory == null:
        return false
    directory.include_hidden = true
    if directory.list_dir_begin() != OK:
        return false
    var entry := directory.get_next()
    while not entry.is_empty():
        var found := bank.search(entry.to_lower())
        if found != null:
            # Display, DLSS and audio have no player or mode. Only campaigns carry a version key.
            var kind := found.get_string(1)
            if kind.is_empty() or (found.get_string(2) in supported and found.get_string(3).to_int() < COUNT
                    and (kind != "appearance" or found.get_string(2) == "classic")
                    and (kind == "profile" or found.get_string(4).is_empty())):
                directory.list_dir_end()
                return false
        entry = directory.get_next()
    directory.list_dir_end()
    return true

# A restored career can outlive its menu identity. Only count direct bank
# filenames here. Campaign loading still validates the selected content key
# and bank data before accepting progress, names or settings.
static func _career_slots(folder: String, mode: String) -> Dictionary:
    var found := {}
    if mode not in MODES or not Profile._valid_root(folder):
        return found
    var directory := DirAccess.open(folder)
    if directory == null:
        return found
    var bank := RegEx.new()
    if bank.compile(r"^profile-%s-([0-7])-[0-9a-f]{64}\.[ab]\.json\z" % mode) != OK:
        return found
    directory.include_hidden = true
    for file in directory.get_files():
        var match_name := bank.search(file.to_lower())
        if match_name != null and not directory.is_link(file):
            found[match_name.get_string(1).to_int()] = true
    return found

static func entries(folder: String, mode: String) -> Array:
    var result := []
    var careers := _career_slots(folder, mode)
    for slot in COUNT:
        var profile := Profile.new()
        var available := profile.open_profile(folder, mode, slot) == OK
        var used := available and (profile._current != "" or careers.has(slot))
        if available and not used:
            var options := Profile.new()
            used = options.open_setup(folder, mode, slot) == OK and options._current != ""
            if not used:
                used = options.open_bindings(folder, mode, slot) == OK and options._current != ""
            if not used:
                used = options.open_configs(folder, mode, slot) == OK and not options.settings.is_empty()
            if not used and mode == "classic":
                used = options.open_appearance(folder, slot) == OK and options._current != ""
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
        supported: Array = MODES, snapshot: Profile = null) -> Error:
    if mode not in supported:
        return ERR_INVALID_PARAMETER
    var profile := snapshot
    if profile == null:
        profile = Profile.new()
        var status := profile.open_profile(folder, mode, slot)
        if status != OK:
            return status
    elif not profile.identity_is_current(folder, mode, slot):
        return ERR_BUSY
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
