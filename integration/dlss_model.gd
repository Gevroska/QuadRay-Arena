# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# NVIDIA's DLSS 4.5 Super Resolution FAQ and Gamescom 2026 RR guidance.
# These are reviewed hints for one runtime, never a capability probe or model IDs.
const RUNTIME := "310.9.16"
const SR: Dictionary[String, String] = {
    "K": "RTX 20/30, 2x or 3x. Lighter processing favors frame rate over fine detail in motion.",
    "L": "RTX 40/50, 3x to 4K. Rebuilds detail from fewer pixels but costs more on RTX 20/30.",
    "M": "RTX 40/50, 2x. Reduces trails in motion but costs more on RTX 20/30.",
}
const RR: Dictionary[String, String] = {
    "D": "Any RTX, 2x or 3x. Older fallback if F causes artifacts. No clear speed advantage.",
    "F": "Any RTX, 2x or 3x. Improves lighting and motion clarity at a similar cost to D.",
}

# Restrict generation hints to recognizable GeForce product names. In particular
# a Quadro RTX 5000 and an RTX 5000 Ada are not GeForce 50 series cards.
static func _series(gpu: String) -> int:
    var pattern := RegEx.create_from_string(
        "\\A(?:NVIDIA +)?(?:GEFORCE +)?RTX *([2-5]0)[5-9]0(?: *TI)?(?: +SUPER| +D)?(?: +LAPTOP GPU)?\\z")
    var product := pattern.search(gpu.strip_edges().to_upper())
    return product.get_string(1).to_int() if product else 0

# Pure snapshot. The caller owns persistence and supplies current feature-specific
# capability data. Clear effective after changes until independent readback.
# An empty requested string means no preset override. Never persist it as preferred.
static func evaluate(feature: String, gpu: String, input_size: Vector2i, output_size: Vector2i,
        runtime: String, supported: PackedStringArray, manual: bool = false,
        preferred: String = "", effective: String = "") -> Dictionary:
    var choices := PackedStringArray()
    var descriptions: Dictionary[String, String] = {}
    var requested := ""
    var reason := ""
    var pass_name := feature.to_lower()
    var series := _series(gpu)
    var ultra := output_size == Vector2i(3840, 2160)
    var rounded_qhd := (output_size == Vector2i(2560, 1440)
            and input_size in [Vector2i(853, 480), Vector2i(854, 480)])
    if pass_name not in ["sr", "rr"]:
        reason = "Unknown DLSS feature."
    elif runtime.is_empty():
        reason = "DLSS runtime unavailable."
    elif runtime != RUNTIME:
        reason = "Preset support is unknown for this DLSS version."
    elif series == 0:
        reason = "No recognized GeForce RTX adapter."
    elif not rounded_qhd and (input_size != Vector2i(1280, 720)
            or (not ultra and output_size != Vector2i(2560, 1440))):
        reason = "No reviewed model presets for these resolutions."
    else:
        var catalog := SR if pass_name == "sr" else RR
        for letter: String in catalog:
            if letter in supported:
                choices.append(letter)
                descriptions[letter] = catalog[letter]
        # A supported letter is not a measured recommendation for 480p.
        if choices.is_empty():
            reason = "No supported presets reported for this feature."
        elif rounded_qhd:
            if manual and preferred in choices:
                requested = preferred
                reason = "Manual preset %s requested. Auto uses the runtime default." % preferred
            elif manual:
                reason = "Manual preset unavailable. Using the runtime default."
            else:
                reason = "Auto uses the runtime default. No verified recommendation at this scale."
        else:
            var best := "F"
            var fallback := "D"
            reason = "F favors clearer lighting in motion at both 2x and 3x on RTX."
            if pass_name == "sr":
                var scaled := "L" if ultra else "M"
                if series < 40:
                    reason = "K keeps processing lighter on RTX 20/30 at both 2x and 3x."
                elif ultra:
                    reason = "L is tuned for 3x to 4K on RTX 40/50."
                else:
                    reason = "M is tuned for 2x to 1440p on RTX 40/50."
                best = scaled if series >= 40 else "K"
                fallback = "K" if series >= 40 else scaled
            requested = best if best in choices else fallback
            if requested not in choices: requested = choices[0]
            if best not in choices:
                reason = "%s is unavailable for this configuration." % best
            if manual and preferred in choices:
                if preferred != requested:
                    reason = "Auto suggests %s. %s" % [requested, reason]
                else:
                    reason = "Matches Auto. " + reason
                requested = preferred
            elif manual:
                var status := "Choose a preset." if preferred.is_empty() else "Manual preset unavailable."
                reason = "%s Using Auto. %s" % [status, reason]
    return {
        "requested": requested, "preferred": preferred,
        "effective": effective if effective in choices else "unconfirmed",
        "reason": reason, "choices": choices, "descriptions": descriptions,
    }
