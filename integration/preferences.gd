# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# Setup v1. The order is part of the numeric host contract. Sensitivity and
# zoom use tenths, the effects volume uses percent, and switches use 0 or 1.
const DEFAULTS := {
    "sensitivity": 30, "invert": 0, "fov": 90, "zoom_fov": 225, "autoswitch": 1,
    "weapon": 1, "simple_items": 0, "crosshair": 1, "crosshair_size": 24,
    "reduce_bob": 0, "marks": 1, "fps": 0, "volume": 18
}
const LIMITS := {
    "sensitivity": [1, 300], "invert": [0, 1], "fov": [75, 130], "zoom_fov": [100, 750],
    "autoswitch": [0, 1], "weapon": [0, 1], "simple_items": [0, 1], "crosshair": [0, 1],
    "crosshair_size": [8, 64], "reduce_bob": [0, 1], "marks": [0, 1], "fps": [0, 1],
    "volume": [0, 100]
}

static func valid(values: Dictionary) -> bool:
    if values.size() != DEFAULTS.size(): return false
    for key in DEFAULTS:
        var value: Variant = values.get(key)
        if not value is int or value < LIMITS[key][0] or value > LIMITS[key][1]: return false
    return true

static func request(values: Dictionary) -> String:
    if not valid(values): return ""
    var fields := PackedStringArray()
    for key in DEFAULTS:
        fields.append(str(values[key]))
    return "SETUP " + " ".join(fields)
