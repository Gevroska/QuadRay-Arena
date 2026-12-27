# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# Preview contract v1. Pure reads on any thread with immutable inputs.
# The caller owns all returned values. Empty dictionaries signal no preview.
const MAX_BYTES := 64 * 1024
const MAX_LINES := 1024
const MAX_FRAMES := 1024
const TORSO_GESTURE := 6
const TORSO_STAND := 11
const LEGS_WALKCR := 13
const LEGS_IDLE := 22

# Preserve record boundaries and replace comments with whitespace, so a comment
# between two numbers cannot join them. Limit both splitting and per-line work.
static func _lines(data: PackedByteArray) -> PackedStringArray:
    var result := PackedStringArray()
    if data.is_empty() or data.size() > MAX_BYTES or data.has(0):
        return result
    var clean := data.duplicate()
    var block := false
    var tail := false
    var pos := 0
    while pos < data.size():
        var ch := data[pos]
        var following := data[pos + 1] if pos + 1 < data.size() else 0
        if ch == 10 or ch == 13:
            tail = false
        elif tail:
            clean[pos] = 32
        elif block:
            clean[pos] = 32
            if ch == 42 and following == 47: # */
                block = false
                pos += 1
                clean[pos] = 32
        elif ch == 47 and (following == 42 or following == 47):
            block = following == 42
            tail = not block
            clean[pos] = 32
            pos += 1
            clean[pos] = 32
        elif ch != 9 and (ch < 32 or ch > 126):
            return result
        pos += 1
    if block:
        return result
    var text := clean.get_string_from_ascii().replace("\r\n", "\n").replace("\r", "\n")
    var lines := text.split("\n", true, MAX_LINES)
    if lines.size() > MAX_LINES:
        return result
    for line: String in lines:
        if line.length() > 1024:
            return PackedStringArray()
        var trimmed := line.strip_edges()
        if not trimmed.is_empty():
            result.append(trimmed)
    return result

# Only rows through LEGS_IDLE affect the preview. The legs model omits the
# torso-only frames between the shared death animations and the first leg row.
static func idle(data: PackedByteArray, lower_frames: int, upper_frames: int) -> Dictionary:
    if lower_frames < 1 or upper_frames < 1 or maxi(lower_frames, upper_frames) > MAX_FRAMES:
        return {}
    var index := 0
    var offset := 0
    var upper := {}
    for line: String in _lines(data):
        var fields := line.replace("\t", " ").split(" ", false, 4)
        if index == 0 and fields[0].to_lower() in [
                "footsteps", "headoffset", "sex", "fixedlegs", "fixedtorso"]:
            continue
        if fields.size() != 4:
            return {}
        for i in 3:
            if fields[i].length() > 8 or not fields[i].is_valid_int():
                return {}
        var first := fields[0].to_int()
        if first < 0 or first >= 2 * MAX_FRAMES:
            return {}
        if index == TORSO_GESTURE:
            offset = -first
        elif index == LEGS_WALKCR:
            offset += first
        if index == TORSO_STAND or index == LEGS_IDLE:
            var count := fields[1].to_int()
            var loop := fields[2].to_int()
            if count == 0 or loop < 0 or loop > absi(count):
                return {}
            if fields[3].length() > 12 or not fields[3].is_valid_float():
                return {}
            var fps := fields[3].to_float()
            if not is_finite(fps) or fps <= 0.0 or fps > 1000.0:
                return {}
            if index == LEGS_IDLE:
                first -= offset
            var frames := lower_frames if index == LEGS_IDLE else upper_frames
            if first < 0 or first + absi(count) > frames:
                return {}
            var clip := {"first": first, "count": absi(count), "loop": loop,
                    "fps": fps, "reverse": count < 0}
            if index == LEGS_IDLE:
                return {"lower": clip, "upper": upper}
            upper = clip
        index += 1
    return {}

# Sample a clip returned by idle() at elapsed preview seconds. The loop covers
# the tail in playback order, even when the frame addresses run backwards.
static func at_time(clip: Dictionary, seconds: float) -> Vector3:
    if clip.is_empty():
        return Vector3.ZERO
    var count: int = clip.count
    var loop: int = clip.loop
    var cursor: float = seconds * clip.fps
    if not is_finite(cursor) or cursor < 0.0:
        cursor = 0.0
    if cursor >= count:
        cursor = count - loop + fmod(cursor - count, loop) if loop > 0 else float(count - 1)
    var current := floori(cursor)
    var following := current + 1
    if following == count:
        following = count - loop if loop > 0 else current
    var blend := cursor - current if current != following else 0.0
    if clip.reverse:
        current = count - 1 - current
        following = count - 1 - following
    return Vector3(clip.first + current, clip.first + following, blend)

static func _component(value: String) -> bool:
    if value.is_empty() or value.length() > 63:
        return false
    for ch in value:
        if ch not in "abcdefghijklmnopqrstuvwxyz0123456789_-":
            return false
    return true

# Only a direct child of the selected model can supply a texture. Return a
# virtual basename for the caller's catalog lookup. First valid mapping wins.
static func skin(data: PackedByteArray, model: String, surfaces: Array = []) -> Dictionary:
    if model.length() > 46 or not _component(model):
        return {}
    var root := "models/players/" + model + "/"
    var grouped := 0
    var result := {}
    for line: String in _lines(data):
        var pair := line.to_lower().split(",", true, 2)
        if pair.size() != 2:
            continue
        var surface := pair[0].strip_edges()
        if surface.begins_with("tag_") or not _component(surface) or result.has(surface):
            continue
        var path := pair[1].strip_edges().replace("\\", "/")
        var file := ""
        if path.begins_with(root):
            file = path.substr(root.length())
        elif path.begins_with("models/players/"):
            # Some skins add a grouping directory before the model. Only
            # resolve the basename against this model's own verified table.
            var group := path.split("/", true, 5)
            if group.size() != 5 or not _component(group[2]) or group[3] != model:
                continue
            file = group[4]
            grouped += 1
        else:
            continue
        var parts := file.split(".", true, 2)
        if parts.is_empty() or parts.size() > 2 or not _component(parts[0]):
            continue
        if parts.size() == 2 and parts[1] not in ["tga", "jpg"]:
            continue
        result[surface] = file
        if result.size() == 64:
            break
    # Some grouped skins add a shared letter suffix to every surface. Only
    # strip it when the whole table then matches the mesh one to one.
    if grouped > 0 and grouped == result.size() and grouped == surfaces.size():
        var suffix := String(result.keys()[0]).right(2)
        if suffix.begins_with("_") and suffix.right(1) in "abcdefghijklmnopqrstuvwxyz":
            var matched := {}
            for surface in surfaces:
                var key: String = surface.name
                if result.has(key) or not result.has(key + suffix): return result
                matched[key] = result[key + suffix]
            if matched.size() == result.size(): return matched
    return result
