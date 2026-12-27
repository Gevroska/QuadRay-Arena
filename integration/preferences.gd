# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# Setup v3. The order is part of the numeric host contract. Sensitivity and
# zoom use tenths, the effects volume uses percent, and switches use 0 or 1.
const BASE_FIELDS := ["sensitivity", "invert", "fov", "zoom_fov", "autoswitch", "weapon",
    "simple_items", "crosshair", "crosshair_size", "reduce_bob", "marks", "fps", "volume"]
const HUD_FIELDS := ["crosshair_style", "health_color", "target_names", "timer", "rewards",
    "attacker", "ammo_warning", "team_overlay", "friend_marks", "lagometer", "reduce_gore",
    "hide_brass", "rail_core", "rail_rings"]
# HUD scale is a presentation percentage. Keep it out of both SETUP field lists.
const DEFAULTS := {
    "sensitivity": 30, "invert": 0, "fov": 90, "zoom_fov": 225, "autoswitch": 1,
    "weapon": 1, "simple_items": 0, "crosshair": 1, "crosshair_size": 24,
    "reduce_bob": 0, "marks": 1, "fps": 0, "volume": 18,
    "crosshair_style": 0, "health_color": 1, "target_names": 1, "timer": 0, "rewards": 1,
    "attacker": 1, "ammo_warning": 1, "team_overlay": 0, "friend_marks": 1, "lagometer": 1,
    "reduce_gore": 0, "hide_brass": 0, "rail_core": 4, "rail_rings": 5, "hud_scale": 100,
    "zoom_sensitivity": 100
}
const LIMITS := {
    "sensitivity": [1, 300], "invert": [0, 1], "fov": [75, 130], "zoom_fov": [100, 750],
    "autoswitch": [0, 1], "weapon": [0, 1], "simple_items": [0, 1], "crosshair": [0, 1],
    "crosshair_size": [8, 64], "reduce_bob": [0, 1], "marks": [0, 1], "fps": [0, 1],
    "volume": [0, 100], "crosshair_style": [0, 10], "health_color": [0, 1],
    "target_names": [0, 1], "timer": [0, 1], "rewards": [0, 1], "attacker": [0, 1],
    "ammo_warning": [0, 1], "team_overlay": [0, 3], "friend_marks": [0, 1],
    "lagometer": [0, 1], "reduce_gore": [0, 1], "hide_brass": [0, 1],
    "rail_core": [1, 7], "rail_rings": [1, 7], "hud_scale": [75, 100],
    "zoom_sensitivity": [10, 300]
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
    for key in BASE_FIELDS:
        fields.append(str(values[key]))
    # Preserve the existing request and mode defaults for untouched players.
    var custom_zoom: bool = values.zoom_sensitivity != DEFAULTS.zoom_sensitivity
    var extended := custom_zoom
    for key in HUD_FIELDS:
        if values[key] != DEFAULTS[key]: extended = true
    if extended:
        fields.append("3" if custom_zoom else "2")
        for field in HUD_FIELDS:
            fields.append(str(values[field]))
        if custom_zoom: fields.append(str(values.zoom_sensitivity))
    return "SETUP " + " ".join(fields)
