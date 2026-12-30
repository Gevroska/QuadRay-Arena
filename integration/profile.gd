# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# Main thread, one writer per bank pair. The host owns the trusted, local, versioned
# content directory. No path or command is ever constructed from saved values.
const Preferences := preload("res://preferences.gd")
const VERSION := 1
const ATTEMPT_HEADER := "QR_ATTEMPT_1 "
const STAGES := 26
const SKILLS := 5
const LIMIT := 2147483647
const FRAGS := 4
const MIN_FRAGS := -LIMIT - 1
const EMPTY := [0, 0, 0, 0, 0, 0]
const DEFAULTS := {"name": "Player", "preset": "faithful"}
const AUDIO_DEFAULTS := {"device": "", "master": 100}
const MAX_CONFIGS := 16

var settings: Dictionary = DEFAULTS.duplicate()
var last_stage: int:
    get: return _progress.get("last_stage", 0)
var last_skill: int:
    get: return _progress.get("last_skill", 1)
# Zero means no verified last-attempt metadata. Best ranks remain authoritative.
var _last_rank := 0
var last_rank: int:
    get: return _last_rank
# Only the advisory retry selection can fail after a successful career commit.
var _retry_unconfirmed := false
var retry_unconfirmed: bool:
    get: return _retry_unconfirmed
var recovered: bool:
    get: return _damaged != ""

const Bindings := preload("res://bindings.gd")
const Display := preload("res://display.gd")
enum Bank { PROFILE, SETUP, BINDINGS, DISPLAY, AUDIO, APPEARANCE, CONFIGS, DLSS }
var _bank := Bank.PROFILE
var _career_slot := -1
# Remember the other validated identity or career, even at a lower generation.
var _profile_backup := {}
var career_slot: int:
    get: return _career_slot
var _dir: DirAccess
var _prefix := ""
var _progress := {}
var _current := ""
var _damaged := ""

static func _valid_root(folder: String) -> bool:
    var path := folder.replace("\\", "/")
    if not path.is_absolute_path() or path.begins_with("//") or "://" in path:
        return false
    if OS.get_name() == "Windows":
        if path.length() < 3 or path.substr(1, 2) != ":/" or ":" in path.substr(2):
            return false
        if path.left(1).to_lower() not in "abcdefghijklmnopqrstuvwxyz":
            return false
    elif not path.begins_with("/"):
        return false
    for part in path.split("/", false):
        if part.ends_with(".") or part != part.strip_edges():
            return false
    return true

static func _valid_settings(value: Variant) -> bool:
    # Device capabilities affect playback only. A valid bank may travel between devices.
    if not value is Dictionary or value.size() != 2 or value.get("preset") not in ["faithful", "enhanced", "rt", "path"]:
        return false
    var label: Variant = value.get("name")
    if not label is String or label.length() < 1 or label.length() > 31 or label.strip_edges() != label:
        return false
    for ch in label:
        if ch not in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 _.-":
            return false
    return true

static func _valid_optional_hash(value: Variant) -> bool:
    if not value is String or (value != "" and value.length() != 64):
        return false
    for ch in value:
        if ch not in "0123456789abcdef":
            return false
    return true

static func _valid_audio(values: Dictionary) -> bool:
    return (values.size() == AUDIO_DEFAULTS.size() and _valid_optional_hash(values.get("device"))
            and values.get("master") is int and values.master >= 0 and values.master <= 100)

static func _valid_appearance(values: Dictionary) -> bool:
    if values.size() != 1 or not values.get("choice") is String:
        return false
    var choice: String = values.choice
    if choice.is_empty():
        return true
    if choice.length() > 48:
        return false
    var parts := choice.split("/")
    if parts.size() != 2 or parts[0].is_empty() or parts[1].is_empty():
        return false
    for part in parts:
        for ch in part:
            if ch not in "abcdefghijklmnopqrstuvwxyz0123456789_-":
                return false
    return true

static func _integer(value: Variant, low: int, high: int) -> bool:
    # Godot parses JSON numbers as doubles. Convert only after bounding them.
    return (value is int or value is float) and value >= low and value <= high and int(value) == value

static func valid_config_name(label: String) -> bool:
    if label.is_empty() or label.length() > 24 or label[0] not in "abcdefghijklmnopqrstuvwxyz":
        return false
    for ch in label:
        if ch not in "abcdefghijklmnopqrstuvwxyz0123456789_":
            return false
    return true

static func _valid_configs(configs: Dictionary, from_json: bool) -> bool:
    if configs.size() > MAX_CONFIGS:
        return false
    var field_count := 0
    for label in configs:
        if not label is String or not valid_config_name(label) or not configs[label] is Dictionary:
            return false
        if from_json:
            # Every save upgrades all snapshots together. A missing field in
            # one snapshot must not turn it into an older schema.
            var snapshot: Dictionary = configs[label]
            if field_count != 0 and snapshot.size() != field_count:
                return false
            if not _decode_preferences(snapshot, false):
                return false
            field_count = snapshot.size()
        elif not Preferences.valid(configs[label]):
            return false
    return true

static func _valid_award(index: int, value: Variant) -> bool:
    return _integer(value, MIN_FRAGS if index == FRAGS else 0, LIMIT)

static func _index(stage: int, skill: int) -> int:
    return stage * SKILLS + skill - 1

static func _won(rows: Array, stage: int) -> bool:
    for skill in range(1, SKILLS + 1):
        var row: Array = rows[_index(stage, skill)]
        if not row.is_empty() and row[0] == 1:
            return true
    return false

static func _unlocked(rows: Array, stage: int) -> bool:
    if stage == 0:
        return true
    if not _won(rows, 0):
        return false
    var tier_start := stage - (stage - 1) % 4
    for earlier in range(1, tier_start):
        if not _won(rows, earlier):
            return false
    return true

func is_unlocked(stage: int) -> bool:
    return _bank == Bank.PROFILE and _dir != null and stage >= 0 and stage < STAGES and _unlocked(_progress.rows, stage)

func is_complete() -> bool:
    return _bank == Bank.PROFILE and _dir != null and _won(_progress.rows, STAGES - 1)

func matches_career(folder: String, slot: int, version_key: String) -> bool:
    return (slot >= 0 and slot == _career_slot and _dir != null and _valid_root(folder)
            and _dir.get_current_dir().replace("\\", "/") == folder.replace("\\", "/")
            and _prefix == "profile-classic-%d-%s" % [slot, version_key])

# A restore while browsing can change unlocks or make the next result unsavable.
# Keep the open snapshot intact. A match still needs fresh checks at commit time.
func career_is_current(folder: String, slot: int, version_key: String) -> bool:
    return matches_career(folder, slot, version_key) and _check_banks(_next_bank()) == OK

# Menu identities have no content key. Never reuse a snapshot for a
# different mode, slot or folder when saving a confirmed selection.
func identity_is_current(folder: String, mode: String, slot: int) -> bool:
    return (_dir != null and _valid_root(folder) and _bank == Bank.PROFILE
            and _dir.get_current_dir().replace("\\", "/") == folder.replace("\\", "/")
            and _prefix == "profile-%s-%d" % [mode, slot] and _check_banks(_next_bank()) == OK)

func has_career_results() -> bool:
    # A validated nonempty history always points to a played row, even after a loss.
    return _career_slot >= 0 and best_rank(last_stage, last_skill) != 0

# A missing result has rank zero. Awards are independent personal bests.
func best_rank(stage: int, skill: int) -> int:
    if not is_unlocked(stage) or skill < 1 or skill > SKILLS:
        return 0
    var row: Array = _progress.rows[_index(stage, skill)]
    return 0 if row.is_empty() else row[0]

func best_awards(stage: int, skill: int) -> Array:
    if best_rank(stage, skill) == 0:
        return EMPTY.duplicate()
    return _progress.rows[_index(stage, skill)].slice(1)

func medal_totals() -> Array:
    return _progress.get("medals", EMPTY).duplicate()

# Validate all counts and reconstruct the only allowed JSON representation.
# Each stage has five rows, either [] or [rank, award_0, ..., award_5].
static func _valid_progress(data: Dictionary) -> bool:
    if not _integer(data.get("generation"), 1, LIMIT) or not _valid_settings(data.get("settings")):
        return false
    if not _integer(data.get("last_stage"), 0, STAGES - 1) or not _integer(data.get("last_skill"), 1, SKILLS):
        return false
    for key in ["generation", "last_stage", "last_skill"]:
        data[key] = int(data[key])
    if not data.get("medals") is Array or data.medals.size() != EMPTY.size():
        return false
    for i in EMPTY.size():
        if not _valid_award(i, data.medals[i]):
            return false
        data.medals[i] = int(data.medals[i])
    if not data.get("rows") is Array or data.rows.size() != STAGES * SKILLS:
        return false
    var minima := EMPTY.duplicate()
    var played := false
    for stage in STAGES:
        var allowed := _unlocked(data.rows, stage)
        for skill in range(1, SKILLS + 1):
            var row: Variant = data.rows[_index(stage, skill)]
            if not row is Array:
                return false
            if row.is_empty():
                continue
            if not allowed or row.size() != 7 or not _integer(row[0], 1, 64):
                return false
            played = true
            row[0] = int(row[0])
            for i in EMPTY.size():
                if not _valid_award(i, row[i + 1]):
                    return false
                row[i + 1] = int(row[i + 1])
                # Negative replays can lower lifetime frags below the sum of bests.
                if i == FRAGS:
                    continue
                minima[i] += row[i + 1]
                if minima[i] > data.medals[i]:
                    return false
    if not played:
        return data.last_stage == 0 and data.last_skill == 1 and data.medals == EMPTY
    return not data.rows[_index(data.last_stage, data.last_skill)].is_empty()

# Global preferences only. Support, resolution and effective presets originate
# from the current device and are never restored from a save.
const DLSS_DEFAULTS := {"mode": "off", "target": "auto", "sr_manual": false,
        "rr_manual": false, "sr_preferred": "", "rr_preferred": ""}
const RT_BASE_KEYS := ["reflection_rt", "reflection_depth", "shadow_rt", "shadow_samples"]
const RT_DEFAULTS := {"reflection_rt": true, "reflection_depth": 4,
        "shadow_rt": true, "shadow_samples": 1, "gi_rt": true, "gi_depth": 3,
        "dynamic_rt": true, "dynamic_samples": 1, "emissive_rt": true, "emissive_samples": 1,
        "direct_rt": true, "direct_samples": 1}

const FPS_TARGETS := [0, 30, 45, 60, 72, 90, 100, 120, 144, 165, 180, 240]

static func valid_dlss(values: Dictionary) -> bool:
    if not values.has_all(DLSS_DEFAULTS.keys()): return false
    # Keep the original bank byte-for-byte valid. Only an explicit save
    # adds the independent output, scaling and reconstruction preferences.
    if values.size() != DLSS_DEFAULTS.size():
        var extra := 4
        for key in ["scale_floor", "scale_ceiling"]:
            if not values.has(key): continue
            if (not values.has("target_fps") or not values[key] is int
                    or values[key] < 33 or values[key] > 100): return false
            extra += 1
        if values.get("scale_floor", 33) > values.get("scale_ceiling", 100): return false
        if values.has("target_fps"):
            if not values.target_fps is int or values.target_fps not in FPS_TARGETS: return false
            extra += 1
        if values.has("output_percent"):
            if (values.target != "auto" or not values.output_percent is int
                    or values.output_percent < 50 or values.output_percent > 200): return false
            extra += 1
        if values.has("trace"):
            if values.trace not in ["720p", "1080p", "1440p", "output"]: return false
            extra += 1
        if values.has("samples"):
            if not values.samples is int or values.samples not in [1, 2, 4]: return false
            extra += 1
        # Effects banks have 0, 4, 6, 8, 10 or 12 fields. Count only complete generations in order.
        if values.has_all(RT_BASE_KEYS):
            if (not values.reflection_rt is bool or not values.shadow_rt is bool
                    or not values.reflection_depth is int or values.reflection_depth not in [1, 2, 3, 4]
                    or not values.shadow_samples is int or values.shadow_samples not in [1, 2, 4]):
                return false
            extra += RT_BASE_KEYS.size()
            if values.has("gi_rt") and values.has("gi_depth"):
                if (not values.gi_rt is bool or not values.gi_depth is int
                        or values.gi_depth not in [1, 2, 3]): return false
                extra += 2
                for effect: String in ["dynamic", "emissive", "direct"]:
                    var toggle := effect + "_rt"
                    var count := effect + "_samples"
                    if not values.has(toggle) or not values.has(count): break
                    if (not values[toggle] is bool or not values[count] is int
                            or values[count] not in [1, 2, 4]): return false
                    extra += 2
        if (values.size() != DLSS_DEFAULTS.size() + extra or not values.get("upscale") is bool
                or not values.get("bounces") is int or values.bounces < 0 or values.bounces > 3
                or not values.get("percent") is int or values.percent < 34 or values.percent > 100
                or values.get("quality") not in ["dlaa", "ultra_quality", "quality", "balanced",
                        "performance", "ultra_performance", "custom"]
                or (values.mode != "rr" and values.upscale != (values.mode == "sr"))
                or values.target not in ["auto", "720p", "1080p", "1440p", "4k"]):
            return false
    elif values.target not in ["1440p", "4k"] and values != DLSS_DEFAULTS: return false
    for key in DLSS_DEFAULTS:
        if typeof(values[key]) != typeof(DLSS_DEFAULTS[key]): return false
    if values.mode not in ["off", "sr", "rr"]:
        return false
    for feature in ["sr", "rr"]:
        var letter: String = values[feature + "_preferred"]
        if letter.is_empty():
            if values[feature + "_manual"]: return false
        elif letter.length() != 1 or letter < "A" or letter > "Z":
            return false
    return true

# JSON numbers arrive as floats. Canonicalize only integral, bounded values
# before checking the digest. A setup bank never carries campaign rows.
func _valid_setup(data: Dictionary) -> bool:
    if not _integer(data.get("generation"), 1, LIMIT) or not data.get("settings") is Dictionary:
        return false
    data.generation = int(data.generation)
    var values: Dictionary = data.settings
    if _bank == Bank.CONFIGS:
        return _valid_configs(values, true)
    if _bank == Bank.APPEARANCE:
        return _valid_appearance(values)
    if _bank == Bank.BINDINGS:
        if values.size() != 1 or not values.get("keys") is Array or values["keys"].size() != 46:
            return false
        var codes: Array = values["keys"]
        for i in codes.size():
            if not _integer(codes[i], -LIMIT, LIMIT): return false
            codes[i] = int(codes[i])
        return Bindings.valid(codes)
    if _bank == Bank.DLSS:
        for key in ["scale_floor", "scale_ceiling"]:
            if not values.has(key): continue
            if not _integer(values[key], 33, 100): return false
            values[key] = int(values[key])
        if values.has("target_fps"):
            if not _integer(values.target_fps, 0, FPS_TARGETS.back()): return false
            values.target_fps = int(values.target_fps)
        if values.has("output_percent"):
            if not _integer(values.output_percent, 50, 200): return false
            values.output_percent = int(values.output_percent)
        for key in ["samples", "reflection_depth", "shadow_samples", "gi_depth",
                "dynamic_samples", "emissive_samples", "direct_samples"]:
            if not values.has(key): continue
            if not _integer(values[key], 1, 4): return false
            values[key] = int(values[key])
        if values.has("bounces"):
            if not _integer(values.bounces, 0, 3): return false
            values.bounces = int(values.bounces)
        if values.has("percent"):
            if not _integer(values.percent, 34, 100): return false
            values.percent = int(values.percent)
        return valid_dlss(values)
    if _bank == Bank.DISPLAY:
        if values.has("hz"):
            if not _integer(values.hz, 0, 1000): return false
            values.hz = int(values.hz)
        for key in Display.DEFAULTS:
            if not _integer(values.get(key), -1, LIMIT): return false
            values[key] = int(values[key])
        return Display.valid(values)
    if _bank == Bank.AUDIO:
        if not _integer(values.get("master"), 0, 100): return false
        values.master = int(values.master)
        return _valid_audio(values)
    return _decode_preferences(values, true)

# Both banks predate zoom sensitivity and HUD scale. Only Setup predates HUD fields.
# Decode an exact schema and keep its original keys through digest verification.
static func _decode_preferences(values: Dictionary, allow_base: bool) -> bool:
    var fields := Preferences.DEFAULTS.keys()
    if allow_base and values.size() == Preferences.BASE_FIELDS.size():
        fields = Preferences.BASE_FIELDS
    elif not values.has("zoom_sensitivity"):
        fields = Preferences.BASE_FIELDS + Preferences.HUD_FIELDS
        if values.has("hud_scale"):
            fields.append("hud_scale")
    if values.size() != fields.size(): return false
    for key in fields:
        var limits: Array = Preferences.LIMITS[key]
        if not _integer(values.get(key), limits[0], limits[1]): return false
        values[key] = int(values[key])
    return not values.has("zoom_sensitivity") or Preferences.valid(values)

func _encode(progress: Dictionary) -> String:
    var data := progress.duplicate()
    data["version"] = VERSION
    data["profile"] = _prefix
    data["digest"] = JSON.stringify(data).sha256_text()
    return JSON.stringify(data)

func _read(file_name: String, result: Dictionary) -> Error:
    if _dir.is_link(file_name) or _dir.dir_exists(file_name):
        return ERR_FILE_BAD_PATH
    var file := FileAccess.open(_dir.get_current_dir().path_join(file_name), FileAccess.READ)
    if file == null:
        return FileAccess.get_open_error()
    var length := file.get_length()
    if length > 32768:
        return ERR_FILE_UNRECOGNIZED
    if length <= 0:
        return ERR_FILE_CORRUPT
    var buffer := file.get_buffer(length)
    file.close()
    if buffer.size() != length:
        return ERR_FILE_CANT_READ
    var raw := buffer.get_string_from_utf8()
    var parser := JSON.new()
    if raw.to_utf8_buffer() != buffer or parser.parse(raw) != OK or not parser.data is Dictionary:
        return ERR_FILE_CORRUPT
    var data: Dictionary = parser.data
    if data.has("version") and not _integer(data.version, VERSION, VERSION):
        return ERR_FILE_UNRECOGNIZED
    if data.size() != (9 if _bank == Bank.PROFILE else 5) or not data.has_all(["version", "profile", "digest"]):
        return ERR_FILE_CORRUPT
    for key in ["version", "profile", "digest"]:
        data.erase(key)
    var valid := _valid_progress(data) if _bank == Bank.PROFILE else _valid_setup(data)
    if not valid or _encode(data) != raw:
        return ERR_FILE_CORRUPT
    result.merge(data)
    return OK

# An empty key keeps the original v1 filenames and embedded profile identity.
func open_profile(folder: String, mode: String, slot: int, version_key: String = "") -> Error:
    return _open(folder, mode, slot, version_key, Bank.PROFILE)

# Setup uses its own pair of banks so that older players can read careers.
func open_setup(folder: String, mode: String, slot: int) -> Error:
    return _open(folder, mode, slot, "", Bank.SETUP)

func open_configs(folder: String, mode: String, slot: int) -> Error:
    return _open(folder, mode, slot, "", Bank.CONFIGS)

# Empty selects the mode default. The host checks a saved identifier against
# the current Classic catalog before every match.
func open_appearance(folder: String, slot: int) -> Error:
    return _open(folder, "classic", slot, "", Bank.APPEARANCE)

func open_bindings(folder: String, mode: String, slot: int) -> Error:
    return _open(folder, mode, slot, "", Bank.BINDINGS)

func open_dlss(folder: String) -> Error:
    return _open(folder, "", -1, "", Bank.DLSS)

# Display v1 is shared by every mode and player in this local directory.
func open_display(folder: String) -> Error:
    return _open(folder, "", -1, "", Bank.DISPLAY)

# Audio v1 is global. The host supplies an opaque hash or "" for system default.
func open_audio(folder: String) -> Error:
    return _open(folder, "", -1, "", Bank.AUDIO)

func _open(folder: String, mode: String, slot: int, version_key: String, bank: Bank) -> Error:
    _bank = bank
    _career_slot = -1
    _profile_backup = {}
    _last_rank = 0
    _retry_unconfirmed = false
    _dir = null
    _progress = {}
    match _bank:
        Bank.PROFILE: settings = DEFAULTS.duplicate()
        Bank.SETUP: settings = Preferences.DEFAULTS.duplicate()
        Bank.BINDINGS: settings = {"keys": Bindings.defaults()}
        Bank.DISPLAY: settings = Display.DEFAULTS.duplicate()
        Bank.DLSS: settings = DLSS_DEFAULTS.duplicate()
        Bank.AUDIO: settings = AUDIO_DEFAULTS.duplicate()
        Bank.APPEARANCE: settings = {"choice": ""}
        Bank.CONFIGS: settings = {}
    _current = ""
    _damaged = ""
    if not _valid_root(folder):
        return ERR_INVALID_PARAMETER
    if bank not in [Bank.DISPLAY, Bank.AUDIO, Bank.DLSS] and (mode not in ["classic", "free", "live"] or slot < 0 or slot > 7):
        return ERR_INVALID_PARAMETER
    if bank == Bank.APPEARANCE and (mode != "classic" or version_key != ""):
        return ERR_INVALID_PARAMETER
    if bank == Bank.CONFIGS and version_key != "":
        return ERR_INVALID_PARAMETER
    if not _valid_optional_hash(version_key):
        return ERR_INVALID_PARAMETER
    _dir = DirAccess.open(folder)
    if _dir == null:
        return DirAccess.get_open_error()
    if bank == Bank.DISPLAY:
        _prefix = "display"
    elif bank == Bank.DLSS:
        _prefix = "dlss"
    elif bank == Bank.AUDIO:
        _prefix = "audio"
    elif bank == Bank.APPEARANCE:
        _prefix = "appearance-classic-%d" % slot
    elif bank == Bank.CONFIGS:
        _prefix = "configs-%s-%d" % [mode, slot]
    else:
        _prefix = "%s-%s-%d" % [["profile", "setup", "bindings"][bank], mode, slot]
        if version_key != "":
            _prefix += "-" + version_key
    var career := bank == Bank.PROFILE and mode == "classic" and version_key != ""
    var status := _load_banks()
    if status != OK:
        _dir = null
        _progress = {}
        _damaged = ""
    elif career:
        _career_slot = slot
        if has_career_results(): _last_rank = _read_attempt(_current, _progress)
    return status

static func _empty_profile(generation: int) -> Dictionary:
    var rows := []
    for i in STAGES * SKILLS:
        rows.append([])
    return {"generation": generation, "rows": rows, "medals": EMPTY.duplicate(),
            "last_stage": 0, "last_skill": 1, "settings": DEFAULTS.duplicate()}

func _load_banks() -> Error:
    for suffix in [".a.json", ".b.json"]:
        var file_name: String = _prefix + suffix
        var state := {}
        var status := _read(file_name, state)
        if status == ERR_FILE_NOT_FOUND:
            continue
        if status == ERR_FILE_CORRUPT:
            _damaged = file_name
            continue
        if status != OK:
            return status
        if not _progress.is_empty() and state.generation == _progress.generation and state != _progress:
            return ERR_FILE_CORRUPT
        if _progress.is_empty() or state.generation > _progress.generation:
            if _bank == Bank.PROFILE: _profile_backup = _progress
            _progress = state
            _current = file_name
        elif _bank == Bank.PROFILE:
            _profile_backup = state
    if _progress.is_empty():
        if _damaged != "":
            return ERR_FILE_CORRUPT
        if _bank != Bank.PROFILE:
            _progress = {"generation": 0, "settings": settings.duplicate(true)}
            return OK
        _progress = _empty_profile(0)
    if _bank == Bank.CONFIGS:
        settings = _config_candidate().settings
        return OK
    settings = _progress.settings.duplicate(true)
    if _bank == Bank.SETUP:
        # Only the editable copy gains missing defaults. Stale checks compare
        # against the original validated snapshot until a save succeeds.
        settings.merge(Preferences.DEFAULTS)
    return OK

func _write_new(file_name: String, text: String) -> Error:
    if _dir.is_link(file_name) or _dir.file_exists(file_name) or _dir.dir_exists(file_name):
        return ERR_ALREADY_EXISTS
    var file := FileAccess.open(_dir.get_current_dir().path_join(file_name), FileAccess.WRITE)
    if file == null:
        return FileAccess.get_open_error()
    file.store_string(text)
    file.flush()
    var status := file.get_error()
    file.close()
    return status

func _next_bank() -> String:
    return _prefix + (".b.json" if _current == _prefix + ".a.json" else ".a.json")

# Fail closed if the on-disk profile changed since open. This also catches
# sequential use of stale handles. The host must still serialize writers.
func _check_banks(target: String, require_missing := false) -> Error:
    var state := {}
    if _current == "":
        # The first commit targets A. A restored B can supersede that write
        # on reload, so both banks must still be absent.
        var other := _read(_prefix + ".b.json", state)
        if other != ERR_FILE_NOT_FOUND:
            return ERR_BUSY if other == OK else other
    else:
        var current_status := _read(_current, state)
        if current_status != OK:
            return current_status
        if state != _progress:
            return ERR_BUSY
        state.clear()
    var status := _read(target, state)
    # Once archived, even a corrupt file here is a different recovery candidate.
    if require_missing and status in [OK, ERR_FILE_CORRUPT]:
        return ERR_BUSY
    if status == ERR_FILE_NOT_FOUND or (status == ERR_FILE_CORRUPT and target == _damaged):
        return OK
    if status != OK:
        return status
    # An older bank may have been restored after selection. Reload before
    # replacing a different identity or a different history of wins.
    if _bank == Bank.PROFILE and state != _profile_backup:
        return ERR_BUSY
    if target == _damaged or state.generation > _progress.generation:
        return ERR_BUSY
    if state.generation == _progress.generation and state != _progress:
        return ERR_BUSY
    return OK

# A player can move the corrupt bank aside while a result awaits retry.
# Recheck after writing the scratch file. Never archive a repaired bank.
func _preserve_damaged(target: String) -> Error:
    var status := _read(target, {})
    if status == ERR_FILE_NOT_FOUND:
        return OK
    if status != ERR_FILE_CORRUPT:
        return ERR_BUSY if status == OK else status
    var backup := target + ".damaged-" + str(Time.get_ticks_usec())
    if _dir.is_link(backup) or _dir.file_exists(backup) or _dir.dir_exists(backup):
        return ERR_ALREADY_EXISTS
    return _dir.rename(target, backup)

# Older previews require the exact v1 bank shape. Keep one advisory record per
# bank. Bind the rank to the complete canonical bank, including its identity,
# generation, stage and skill. A missing or stale hint never changes progress.
func _attempt_text(rank: int, progress: Dictionary) -> String:
    var tag := ATTEMPT_HEADER + "%02d " % rank
    return tag + (tag + _encode(progress)).sha256_text()

func _attempt_line(name: String) -> String:
    if _dir.is_link(name) or _dir.dir_exists(name) or not _dir.file_exists(name): return ""
    var file := FileAccess.open(_dir.get_current_dir().path_join(name), FileAccess.READ)
    if file == null: return ""
    var length := ATTEMPT_HEADER.length() + 3 + 64
    var bytes := file.get_buffer(length + 1)
    file.close()
    if bytes.size() != length: return ""
    var line := bytes.get_string_from_ascii()
    if not line.begins_with(ATTEMPT_HEADER) or not line.right(64).is_valid_hex_number(): return ""
    var rank := line.substr(ATTEMPT_HEADER.length(), 2).to_int()
    if rank < 1 or rank > 64 or not line.begins_with(ATTEMPT_HEADER + "%02d " % rank): return ""
    return line

func _read_attempt(bank: String, progress: Dictionary) -> int:
    var line := _attempt_line(bank + ".attempt")
    if line.is_empty(): return 0
    var rank := line.substr(ATTEMPT_HEADER.length(), 2).to_int()
    var row: Array = progress.rows[_index(progress.last_stage, progress.last_skill)]
    if row.is_empty() or rank < row[0] or rank > 64: return 0
    return rank if line == _attempt_text(rank, progress) else 0

func _write_attempt() -> bool:
    var name := _current + ".attempt"
    if _dir.is_link(name) or _dir.dir_exists(name): return false
    # Do not replace an unrecognized file or newer metadata format.
    var previous := _attempt_line(name)
    if _dir.file_exists(name) and previous.is_empty(): return false
    var expected := _attempt_text(_last_rank, _progress)
    # A recovered replay can recreate the exact bank and placement.
    # Its verified hint already survives reload, even on a read-only file.
    if previous == expected: return true
    var scratch := name + ".tmp-" + str(Time.get_ticks_usec())
    # A short write would lose this retry and block future hints on this bank.
    if _write_new(scratch, expected) != OK or _attempt_line(scratch) != expected: return false
    # A backup can arrive while the hint is staged. The match is already
    # committed, so preserve the restored file without retrying its awards.
    # Restoring just the bank can make the previous hint valid again.
    var published := {}
    if _read(_current, published) != OK or published != _progress: return false
    if _dir.is_link(name) or _dir.dir_exists(name): return false
    if _dir.file_exists(name):
        if previous.is_empty() or _attempt_line(name) != previous: return false
    elif not previous.is_empty():
        return false
    return _dir.rename(scratch, name) == OK

# A restored rank hint can match the new bank byte for byte even if the
# replay result differs. A failed hint write must never revive that rank.
func _conflicting_attempt(target: String, next: Dictionary, attempt: int) -> bool:
    if _career_slot < 0: return false
    var rank := _read_attempt(target, next)
    return rank != 0 and rank != attempt

# Only publish validated bytes. A same-directory rename replaces the inactive
# bank. Interruption leaves the active bank intact. Preserve corrupt files.
func _commit(next: Dictionary, attempt := 0) -> Error:
    var valid := false
    match _bank:
        Bank.PROFILE: valid = _valid_settings(settings)
        Bank.SETUP: valid = Preferences.valid(settings)
        Bank.DISPLAY: valid = Display.valid(settings)
        Bank.DLSS: valid = valid_dlss(settings)
        Bank.AUDIO: valid = _valid_audio(settings)
        Bank.APPEARANCE: valid = _valid_appearance(settings)
        Bank.CONFIGS: valid = _valid_configs(next.settings, false)
        Bank.BINDINGS:
            valid = settings.size() == 1 and settings.get("keys") is Array and Bindings.valid(settings["keys"])
    if not valid or next.generation >= LIMIT:
        return ERR_INVALID_DATA
    if _bank != Bank.CONFIGS:
        next.settings = settings.duplicate(true)
    next.generation += 1
    var target := _next_bank()
    var status := _check_banks(target)
    if status != OK:
        return status
    if _conflicting_attempt(target, next, attempt):
        if next.generation >= LIMIT: return ERR_INVALID_DATA
        next.generation += 1
    var scratch := target + ".tmp-" + str(Time.get_ticks_usec())
    status = _write_new(scratch, _encode(next))
    if status != OK:
        return status
    var check := {}
    status = _read(scratch, check)
    if status != OK or check != next:
        return ERR_FILE_CANT_WRITE
    var archive := _damaged == target
    if archive:
        # A restore during the scratch write must stop archival.
        status = _check_banks(target)
        if status != OK:
            return status
        status = _preserve_damaged(target)
        if status != OK:
            return status
    # A missing bank's loss hint can return independently during the write
    # or archival. Retry skips its generation without overwriting the hint.
    if _conflicting_attempt(target, next, attempt):
        return ERR_BUSY
    # Recheck both banks after the last hint read. A restore during that
    # read can replace either bank, including a newly archived target.
    # The host must still serialize writers.
    status = _check_banks(target, archive)
    if status != OK:
        return status
    status = _dir.rename(scratch, target)
    if status == OK:
        _damaged = ""
        if _bank == Bank.PROFILE and _current != "": _profile_backup = _progress
        _current = target
        _progress = next
        if _career_slot >= 0:
            _last_rank = attempt
            # The award is already committed. Retrying it would double-count.
            # Best rank already selects the right stage except after a
            # repeat loss on a previously won difficulty.
            _retry_unconfirmed = attempt > 1 and best_rank(last_stage, last_skill) == 1 and not _write_attempt()
            if _retry_unconfirmed:
                push_warning("Progress saved. Retry selection may not survive reopening.")
        if _bank == Bank.CONFIGS:
            settings = _progress.settings.duplicate(true)
    return status

func save() -> Error:
    if _dir == null:
        return ERR_UNCONFIGURED
    if _bank == Bank.CONFIGS:
        return ERR_UNAVAILABLE
    return _commit(_progress.duplicate(), _last_rank)

# Expand verified snapshots on a detached copy for display or a new write.
# Stale checks still compare the original fields until the commit succeeds.
func _config_candidate() -> Dictionary:
    var next := _progress.duplicate(true)
    for snapshot in next.settings.values():
        snapshot.merge(Preferences.DEFAULTS)
    return next

func put_config(label: String, values: Dictionary, overwrite: bool = false) -> Error:
    if _dir == null:
        return ERR_UNCONFIGURED
    if _bank != Bank.CONFIGS or not valid_config_name(label):
        return ERR_INVALID_PARAMETER
    if _progress.settings.has(label):
        if not overwrite:
            return ERR_ALREADY_EXISTS
    elif _progress.settings.size() >= MAX_CONFIGS:
        return ERR_OUT_OF_MEMORY
    if not Preferences.valid(values):
        return ERR_INVALID_DATA
    var next := _config_candidate()
    next.settings[label] = values.duplicate(true)
    return _commit(next)

func remove_config(label: String) -> Error:
    if _dir == null:
        return ERR_UNCONFIGURED
    if _bank != Bank.CONFIGS or not valid_config_name(label):
        return ERR_INVALID_PARAMETER
    if not _progress.settings.has(label):
        return ERR_DOES_NOT_EXIST
    var next := _config_candidate()
    next.settings.erase(label)
    return _commit(next)

# Keep the active bank for recovery. Only a successful commit advances the
# generation and publishes empty results with the current player settings.
func reset_career() -> Error:
    if _dir == null:
        return ERR_UNCONFIGURED
    if _career_slot < 0:
        return ERR_INVALID_PARAMETER
    if not has_career_results():
        return ERR_DOES_NOT_EXIST
    return _commit(_empty_profile(_progress.generation))

# Submit each completed match once. Progress changes only on a successful save.
func record(stage: int, skill: int, rank: int, awards: Array) -> Error:
    if _dir == null:
        return ERR_UNCONFIGURED
    if not is_unlocked(stage) or skill < 1 or skill > SKILLS or rank < 1 or rank > 64 or awards.size() != 6:
        return ERR_INVALID_PARAMETER
    var next := _progress.duplicate(true)
    var row: Array = next.rows[_index(stage, skill)]
    var first := row.is_empty()
    if first:
        row.append(rank)
        row.append_array(EMPTY)
    row[0] = mini(row[0], rank)
    for i in EMPTY.size():
        if not awards[i] is int or not _valid_award(i, awards[i]):
            return ERR_INVALID_PARAMETER
        # Both operands fit in 32 bits. Check the 64-bit sum before saving.
        var total: int = next.medals[i] + awards[i]
        if not _valid_award(i, total):
            return ERR_INVALID_PARAMETER
        row[i + 1] = awards[i] if first else maxi(row[i + 1], awards[i])
        next.medals[i] = total
    next.last_stage = stage
    next.last_skill = skill
    return _commit(next, rank)

# The caller supplies and disposes of a dedicated empty temporary directory.
static func self_test(folder: String) -> Error:
    if not _valid_root(folder):
        return ERR_INVALID_PARAMETER
    var directory := DirAccess.open(folder)
    if directory == null:
        return DirAccess.get_open_error()
    directory.include_hidden = true
    if not directory.get_files().is_empty() or not directory.get_directories().is_empty():
        return ERR_ALREADY_IN_USE
    var trial = new()
    if trial.open_profile(folder, "../free", 0) == OK or trial.open_profile(folder, "classic", 8) == OK:
        return FAILED
    if trial.open_profile(folder, "classic", 0) != OK or trial.settings != DEFAULTS:
        return FAILED
    if not trial.is_unlocked(0) or trial.is_unlocked(1) or trial.record(1, 1, 1, EMPTY) == OK:
        return FAILED
    if trial.record(0, 0, 1, EMPTY) == OK or trial.record(0, 1, 1, [1, 2, 3, 4, 5, -1]) == OK:
        return FAILED
    trial.settings.name = "bad;name"
    if trial.record(0, 1, 1, EMPTY) == OK or trial.best_rank(0, 1) != 0:
        return FAILED
    trial.settings = {"name": "Player 2", "preset": "enhanced"}
    if trial.record(0, 1, 2, [1, 0, 0, 0, 0, 1]) != OK or trial.is_unlocked(1):
        return FAILED
    if trial.record(0, 5, 1, EMPTY) != OK or trial.record(0, 1, 4, [2, 3, 0, 0, 0, 0]) != OK:
        return FAILED
    for tier in 6:
        var first := 1 + tier * 4
        for offset in [2, 1, 3, 0]:
            var stage: int = first + offset
            if not trial.is_unlocked(stage) or trial.is_unlocked(first + 4):
                return FAILED
            if trial.record(stage, 1 + stage % SKILLS, 1, EMPTY) != OK:
                return FAILED
    if trial.is_complete() or trial.record(25, 3, 1, EMPTY) != OK:
        return FAILED
    for mode in ["live", "free", "classic"]:
        var slot := 7 if mode == "classic" else 0
        if trial.open_profile(folder, mode, slot) != OK or trial.is_unlocked(1) or trial.settings != DEFAULTS:
            return FAILED
        if trial.save() != OK:
            return FAILED
    if trial.open_profile(folder, "classic", 0) != OK or not trial.is_complete():
        return FAILED
    if trial.best_rank(0, 1) != 2 or trial.best_rank(0, 5) != 1 or trial.best_rank(0, 2) != 0:
        return FAILED
    if trial.best_awards(0, 1) != [2, 3, 0, 0, 0, 1] or trial.medal_totals() != [3, 3, 0, 0, 0, 1]:
        return FAILED
    if trial.last_stage != 25 or trial.last_skill != 3 or trial.settings.preset != "enhanced":
        return FAILED
    var stale = new()
    if stale.open_profile(folder, "classic", 0) != OK:
        return FAILED
    # Simulate an interrupted write and a truncated newest bank.
    trial.settings.preset = "rt"
    if trial.save() != OK or trial._write_new(trial._current + ".tmp-0", "{") != OK:
        return FAILED
    if stale.save() != ERR_BUSY:
        return FAILED
    var newest: String = trial._current
    if directory.rename(newest, newest + ".original") != OK or trial._write_new(newest, "{") != OK:
        return FAILED
    if trial.open_profile(folder, "classic", 0) != OK or not trial.recovered or not trial.is_complete():
        return FAILED
    if trial.settings.preset != "enhanced" or trial.save() != OK or trial.recovered:
        return FAILED
    if directory.rename(newest, newest + ".saved") != OK or trial._write_new(newest, '{"version":2}') != OK:
        return FAILED
    if trial.open_profile(folder, "classic", 0) != ERR_FILE_UNRECOGNIZED or trial.save() == OK:
        return FAILED
    if trial.open_profile(folder, "free", 4) != OK or trial._write_new("profile-free-4.a.json", "{}") != OK:
        return FAILED
    if trial.open_profile(folder, "free", 4) != ERR_FILE_CORRUPT or trial.save() == OK:
        return FAILED
    if _test_signed_frags(folder) != OK or _test_configs(folder) != OK:
        return FAILED
    return _test_version_keys(folder)

static func _test_configs(folder: String) -> Error:
    var trial = new()
    var stale = new()
    var defaults := Preferences.DEFAULTS
    var draft := defaults.duplicate()
    if trial.open_setup(folder, "classic", 0) != OK or trial.put_config("a", draft) != ERR_INVALID_PARAMETER:
        return FAILED
    if trial.open_configs(folder, "classic", 0) != OK or not trial.settings.is_empty():
        return FAILED
    for label in ["", "_", "0a", "A", "a.b", "a/b", "a b", "a\n", "a\u00e9", "a".repeat(25)]:
        if trial.put_config(label, draft) != ERR_INVALID_PARAMETER or trial.remove_config(label) != ERR_INVALID_PARAMETER:
            return FAILED
    var legacy := {}
    for key in Preferences.BASE_FIELDS:
        legacy[key] = defaults[key]
    if trial.put_config("a", legacy) != ERR_INVALID_DATA:
        return FAILED
    for value in [true, 90.0, 90.5, "90", 131]:
        if trial.put_config("a", defaults.merged({"fov": value}, true)) != ERR_INVALID_DATA:
            return FAILED
    if trial.put_config("a", draft) != OK or trial._current != "configs-classic-0.a.json":
        return FAILED
    draft.rail_rings = 7
    if trial.settings.a != defaults or trial.put_config("a", draft) != ERR_ALREADY_EXISTS:
        return FAILED
    trial.settings.a.fov = 110
    if trial.save() != ERR_UNAVAILABLE or trial._progress.settings.a != defaults:
        return FAILED
    if stale.open_configs(folder, "classic", 0) != OK or not Preferences.valid(stale.settings.a):
        return FAILED
    if trial.put_config("a", draft, true) != OK or trial.settings.a != draft:
        return FAILED
    if (stale.remove_config("a") != ERR_BUSY or stale.put_config("b", draft) != ERR_BUSY
            or stale.settings != {"a": defaults}):
        return FAILED
    for sample in [["live", 0], ["free", 0], ["classic", 1]]:
        if trial.open_configs(folder, sample[0], sample[1]) != OK or not trial.settings.is_empty():
            return FAILED
    if trial.open_setup(folder, "classic", 0) != OK or trial.settings != defaults:
        return FAILED
    if trial.open_configs(folder, "classic", 0) != OK or trial.settings != {"a": draft}:
        return FAILED
    # A legacy snapshot with a matching digest still invalidates the entire bank.
    var newest: String = trial._current
    var damaged: String = trial._encode({"generation": 2, "settings": {"a": draft, "b": legacy}})
    if trial._dir.rename(newest, newest + ".original") != OK or trial._write_new(newest, damaged) != OK:
        return FAILED
    if trial.open_configs(folder, "classic", 0) != OK or not trial.recovered or trial.settings != {"a": defaults}:
        return FAILED
    if trial.remove_config("a") != OK or trial.recovered or trial.remove_config("a") != ERR_DOES_NOT_EXIST:
        return FAILED
    if trial.open_configs(folder, "classic", 0) != OK or not trial.settings.is_empty():
        return FAILED
    var longest := "x_0".repeat(8)
    if trial.put_config(longest, defaults) != OK:
        return FAILED
    for i in range(MAX_CONFIGS - 1):
        if trial.put_config("name_%d" % i, defaults) != OK:
            return FAILED
    if trial.put_config("extra", defaults) != ERR_OUT_OF_MEMORY or trial.put_config(longest, draft, true) != OK:
        return FAILED
    if (trial.open_configs(folder, "classic", 0) != OK or trial.settings.size() != MAX_CONFIGS
            or trial.settings[longest] != draft):
        return FAILED
    var excess: Dictionary = trial.settings.merged({"extra": defaults})
    var invalid := [excess, {"Upper": defaults}, {"a": []}, {"a": defaults.merged({"fov": 90.5}, true)},
            {"a": defaults.merged({"volume": true}, true)}, {"a": defaults.merged({"rail_rings": 8}, true)}]
    for slot in invalid.size():
        if trial.open_configs(folder, "free", slot) != OK:
            return FAILED
        var raw: String = trial._encode({"generation": 1, "settings": invalid[slot]})
        if trial._write_new("configs-free-%d.a.json" % slot, raw) != OK:
            return FAILED
        if (trial.open_configs(folder, "free", slot) != ERR_FILE_CORRUPT
                or trial.put_config("a", draft) != ERR_UNCONFIGURED):
            return FAILED
    if stale.open_configs(folder, "live", 6) != OK:
        return FAILED
    var restored: String = stale._encode({"generation": 2, "settings": {"duel": defaults}})
    if stale._write_new("configs-live-6.b.json", restored) != OK or stale.put_config("new", draft) != ERR_BUSY:
        return FAILED
    if stale._dir.file_exists("configs-live-6.a.json") or not stale.settings.is_empty():
        return FAILED
    if trial.open_configs(folder, "live", 6) != OK or trial.settings != {"duel": defaults}:
        return FAILED
    if trial.open_configs(folder, "free", 7) != OK or trial._write_new("configs-free-7.a.json", " ".repeat(32769)) != OK:
        return FAILED
    if trial.open_configs(folder, "free", 7) != ERR_FILE_UNRECOGNIZED:
        return FAILED
    return OK

static func _test_version_keys(folder: String) -> Error:
    var trial = new()
    var stem := "0123456789abcdef".repeat(4).left(63)
    var keys := [stem + "0", stem + "f", ""]
    for i in keys.size():
        if trial.open_profile(folder, "live", 2, keys[i]) != OK or trial.best_rank(0, 1) != 0:
            return FAILED
        if trial.record(0, 1, i + 1, EMPTY) != OK:
            return FAILED
        var suffix: String = "" if keys[i] == "" else "-" + keys[i]
        if trial._current != "profile-live-2" + suffix + ".a.json":
            return FAILED
    for invalid in [stem, stem + "00", stem + "F", stem + "g", "/" + stem, stem + " "]:
        if trial.open_profile(folder, "live", 2, invalid) != ERR_INVALID_PARAMETER or trial.save() != ERR_UNCONFIGURED:
            return FAILED
    for i in keys.size():
        if trial.open_profile(folder, "live", 2, keys[i]) != OK or trial.best_rank(0, 1) != i + 1:
            return FAILED
    if trial.open_profile(folder, "live", 2) != OK or trial.best_rank(0, 1) != 3:
        return FAILED
    return OK

static func _test_signed_frags(folder: String) -> Error:
    var trial = new()
    if trial.open_profile(folder, "free", 1) != OK:
        return FAILED
    # Each entry gives the match result, expected best and expected lifetime sum.
    for sample in [[-3, -3, -3], [-7, -3, -10], [-1, -1, -11], [12, 12, 1]]:
        if trial.record(0, 2, 2, [0, 0, 0, 0, sample[0], 0]) != OK:
            return FAILED
        if trial.open_profile(folder, "free", 1) != OK or trial.recovered:
            return FAILED
        if trial.best_awards(0, 2)[FRAGS] != sample[1] or trial.medal_totals()[FRAGS] != sample[2]:
            return FAILED
    for i in EMPTY.size():
        if i != FRAGS:
            var negative := EMPTY.duplicate()
            negative[i] = -1
            if trial.record(0, 2, 1, negative) != ERR_INVALID_PARAMETER:
                return FAILED
    # A match must fit even when adding it would bring the total into range.
    for value in [MIN_FRAGS - 1, LIMIT]:
        if trial.record(0, 2, 1, [0, 0, 0, 0, value, 0]) != ERR_INVALID_PARAMETER:
            return FAILED
    if trial.record(0, 2, 2, [LIMIT, 0, 0, 0, MIN_FRAGS, 0]) != OK:
        return FAILED
    if trial.record(0, 2, 2, [0, 0, 0, 0, -1, 0]) != OK:
        return FAILED
    for invalid in [[1, 0, 0, 0, 0, 0], [0, 0, 0, 0, -1, 0], [0, 0, 0, 0, LIMIT + 1, 0]]:
        if trial.record(0, 2, 1, invalid) != ERR_INVALID_PARAMETER:
            return FAILED
    if trial.open_profile(folder, "free", 1) != OK or trial.best_rank(0, 2) != 2:
        return FAILED
    if trial.medal_totals() != [LIMIT, 0, 0, 0, MIN_FRAGS, 0] or trial.best_awards(0, 2)[FRAGS] != 12:
        return FAILED
    return OK
