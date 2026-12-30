# SPDX-License-Identifier: GPL-2.0-or-later
extends "res://front.gd"

# Main thread. The host owns validation, persistence and device changes.
# A policy result describes a request. Only host readback can confirm a preset.
signal back()
signal apply(values: Dictionary)

const MODES := ["off", "sr", "rr"]
const NAMES := {"off": "Off", "sr": "Super Resolution", "rr": "Ray Reconstruction"}
const TARGETS := ["1440p", "4k"]
const OUTPUTS := {"1440p": Vector2i(2560, 1440), "4k": Vector2i(3840, 2160)}
const INPUT := Vector2i(1280, 720)
const ROWS := ["mode", "target", "model", "letter"]
const TITLES := {"mode": "DLSS", "target": "Scaling target", "model": "DLSS Model",
        "letter": "Preset", "back": "Cancel", "apply": "Apply"}

const FPS_TARGETS := preload("res://profile.gd").FPS_TARGETS
const RT_DEFAULTS := preload("res://profile.gd").RT_DEFAULTS
const SCALES := ["dlaa", "ultra_quality", "quality", "balanced", "performance", "ultra_performance", "custom"]
const LABELS := ["DLAA", "Ultra Quality", "Quality", "Balanced", "Performance", "Ultra Performance", "Custom"]
const OUTPUT_KEYS := ["auto", "720p", "1080p", "1440p", "4k"]
const OUTPUT_LABELS := ["Match display", "1280 x 720", "1920 x 1080", "2560 x 1440", "3840 x 2160"]
const TRACE_KEYS := ["720p", "1080p", "1440p", "output"]
const TRACE_LABELS := ["1280 x 720", "1920 x 1080", "2560 x 1440", "Match output"]
var auto_size := INPUT
var raster_route := false

static func upgrade(values: Dictionary) -> Dictionary:
    var v := values.duplicate()
    if not v.has("upscale"):
        v.upscale = v.mode != "off"
        v.quality = "ultra_performance" if v.target == "4k" else "performance"
        v.percent = 50
        v.bounces = 3
        if not v.upscale: v.target = "auto"
    if not v.has("target_fps"): v.target_fps = 0
    if not v.has("samples"): v.samples = 1
    if not v.has("trace"): v.trace = "720p"
    # Upgrade legacy snapshots only. Never fill gaps in a damaged effects group.
    if preload("res://profile.gd").valid_dlss(v):
        v.merge(RT_DEFAULTS)
    return v

# Provider routes have their own negotiated input. Keep their safe fallback.
# Raw bypasses the provider without replacing the saved SR or RR preference.
static func trace_limit(v: Dictionary, raw_path := false) -> Vector2i:
    if not raw_path and v.mode != "off": return INPUT
    match v.get("trace", "720p"):
        "1080p": return Vector2i(1920, 1080)
        "1440p": return OUTPUTS["1440p"]
        "output": return OUTPUTS["4k"]
    return INPUT

static func output_size(v: Dictionary, display_size: Vector2i) -> Vector2i:
    if v.target == "auto":
        if display_size == Vector2i.ZERO: return display_size
        # The scene, HUD and camera share an integer 16:9 viewport. Round
        # once so the advertised resolution matches the requested allocation.
        var units := roundi(display_size.x * v.get("output_percent", 100) / 1600.0)
        return Vector2i(16, 9) * clampi(units, 60, 480)
    if v.target == "720p": return INPUT
    if v.target == "1080p": return Vector2i(1920, 1080)
    return OUTPUTS[v.target]

static func request_quality(v: Dictionary) -> String:
    if not v.has("upscale"): return "ultra_performance" if v.target == "4k" else "performance"
    # Native-size RR ignores the dormant upscaling preference.
    return v.quality if v.upscale else "dlaa"

# Query the nearest pixel first. Only the two integers bracketing each
# fractional axis can represent the same request. Never round an exact axis.
static func render_candidates(v: Dictionary, output: Vector2i) -> Array[Vector2i]:
    if not v.has("upscale"): return [INPUT]
    if not v.upscale: return [output]
    var ratio: Vector2i = [Vector2i(1, 1), Vector2i(77, 100), Vector2i(2, 3),
            Vector2i(58, 100), Vector2i(1, 2), Vector2i(1, 3),
            Vector2i(v.percent, 100)][SCALES.find(v.quality)]
    var numerator := output * ratio.x
    var nearest := Vector2i(roundi(float(numerator.x) / ratio.y), roundi(float(numerator.y) / ratio.y))
    var result: Array[Vector2i] = [nearest]
    var other := nearest + (numerator - nearest * ratio.y).sign()
    if other == nearest: return result
    for candidate: Vector2i in [Vector2i(other.x, nearest.y), Vector2i(nearest.x, other.y), other]:
        # Match the scene and manifest validators even when rounding up.
        if (candidate not in result and candidate.x >= roundi(output.x / 3.0)
                and candidate.y >= roundi(output.y / 3.0)
                and absi(9 * candidate.x - 16 * candidate.y) <= 12):
            result.append(candidate)
    return result

# Without an explicit approval this is a preview only. Callers must still
# check feature support and configure the provider for the exact result.
static func render_size(v: Dictionary, output: Vector2i, context: Dictionary = {}) -> Vector2i:
    var candidates := render_candidates(v, output)
    if candidates.size() > 1:
        var profiles: Variant = context.get(v.mode + "_profiles")
        if profiles is Dictionary:
            for size: Vector2i in candidates:
                var pair := Vector4i(size.x, size.y, output.x, output.y)
                if _profile_presets(profiles, request_quality(v), pair) is PackedStringArray:
                    return size
    return candidates[0]

# Main thread. Build a detached launch snapshot from the saved bank, not a
# menu draft. The host supplies one fresh device snapshot and confirms raster
# camera transport separately. An empty plan means invalid settings or display.
# Empty supported means keep the native route. A candidate still requires
# render-thread configuration and never identifies an active mode or preset.
static func launch_plan(values: Dictionary, display_size: Vector2i, renderer: String,
        raw_path: bool, context: Dictionary = {}, raster_supported := false) -> Dictionary:
    if (display_size.x <= 0 or display_size.y <= 0 or renderer not in ["path", "faithful", "enhanced", "rt"]
            or not preload("res://profile.gd").valid_dlss(values)): return {}
    var settings := upgrade(values)
    var dst := output_size(settings, display_size)
    var request := settings.duplicate()
    if renderer != "path":
        request.mode = "sr" if settings.upscale else "off"
    elif raw_path:
        request.mode = "off"
    var feature: String = request.mode
    var raw := renderer == "path" and raw_path
    var plan := {"settings": settings, "renderer": renderer, "raw_path": raw,
            "trace_limit": trace_limit(settings, raw), "output": dst, "requested": feature,
            "quality": "", "requested_input": Vector2i.ZERO, "supported": {}}
    if feature == "off": return plan
    var quality := request_quality(request)
    plan.quality = quality
    plan.requested_input = render_size(request, dst)
    if renderer != "path" and not raster_supported: return plan

    context = _query(context, request, dst)
    # Legacy letter lists and old active readback cannot authorize a launch.
    var runtime: Variant = context.get(feature + "_runtime")
    var available: Variant = context.get(feature + "_available")
    if (not available is bool or not available or not runtime is String
            or runtime.strip_edges().is_empty()): return plan
    var src := render_size(request, dst, context)
    var pair := Vector4i(src.x, src.y, dst.x, dst.y)
    var profiles: Variant = context.get(feature + "_profiles")
    var presets: Variant = _profile_presets(profiles, quality, pair)
    if not presets is PackedStringArray: return plan
    var gpu: Variant = context.get("gpu")
    var model := preload("res://dlss_model.gd").evaluate(feature, gpu if gpu is String else "",
            src, dst, runtime, presets, settings[feature + "_manual"], settings[feature + "_preferred"])
    var levels: Array[Vector2i] = [src]
    if feature == "sr" and src != dst and settings.target_fps > 0:
        var approved := _sr_levels(context, quality, src, dst)
        if src in approved: levels = bounded_levels(settings, approved, src, dst)
    plan.supported = {"feature": feature, "quality": quality, "input": src, "output": dst,
            "runtime": runtime, "preset": model.requested, "reason": model.reason,
            "levels": levels, "target_fps": settings.target_fps if levels.size() > 1 else 0}
    return plan

func output_pixels() -> Vector2i:
    return output_size(_draft, auto_size)

func output_percent() -> int:
    if _draft.target == "auto": return _draft.get("output_percent", 100)
    return roundi(100.0 * output_pixels().x / maxi(1, auto_size.x))

func set_output_percent(value: int) -> void:
    if not _writable: return
    _draft.target = "auto"
    _draft.erase("output_percent")
    if value != 100: _draft.output_percent = clampi(value, 50, 200)
    _layout("mode")

func input_pixels() -> Vector2i:
    return render_size(_draft, output_pixels(), _context if _feature_available() else {})

func options() -> PackedStringArray:
    var result := PackedStringArray(["upscale"])
    if _draft.upscale:
        result.append("quality")
        if _draft.quality == "custom": result.append("percent")
        result.append("target_fps")
        if (_draft.target_fps and _draft.mode == "sr" and _draft.quality != "dlaa"
                and _approved_levels().size() > 1):
            result.append_array(PackedStringArray(["scale_floor", "scale_ceiling"]))
    result.append("reconstruction")
    if _draft.mode == "off": result.append("trace")
    if "model" in _actions: result.append("model")
    if "letter" in _actions: result.append("letter")
    return result

# Custom below 100% uses one scaling profile. Native resolution has a
# separate DLAA query, so its tighter bounds must never trap the slider.
func custom_minimum() -> int:
    if (_draft.mode not in ["sr", "rr"] or not _draft.upscale or _draft.quality != "custom"
            or _draft.percent == 100 or not _available()): return 34
    var key: String = _draft.mode + "_profiles"
    if not _context.has(key): return 34
    var dst := output_pixels()
    var src := input_pixels()
    var entry: Dictionary = _context[key]["custom"][Vector4i(src.x, src.y, dst.x, dst.y)]
    var trial := _draft.duplicate()
    for percent in range(34, _draft.percent):
        trial.percent = percent
        for size in render_candidates(trial, dst):
            if _inside(size, entry.minimum, entry.maximum): return percent
    return _draft.percent

func adjust(row: String, step: int) -> void:
    match row:
        "upscale":
            _draft.upscale = not _draft.upscale
            if _draft.mode != "rr": _draft.mode = "sr" if _draft.upscale else "off"
        "reconstruction":
            _draft.mode = ("sr" if _draft.upscale else "off") if _draft.mode == "rr" else "rr"
        "scale_floor", "scale_ceiling": _change_bound(row, step)
        "target_fps":
            _draft.target_fps = FPS_TARGETS[posmod(FPS_TARGETS.find(_draft.target_fps) + step, FPS_TARGETS.size())]
        "quality": _draft.quality = SCALES[posmod(SCALES.find(_draft.quality) + step, SCALES.size())]
        "trace": _draft.trace = TRACE_KEYS[posmod(TRACE_KEYS.find(_draft.trace) + step, TRACE_KEYS.size())]
        "samples", "shadow_samples", "dynamic_samples", "emissive_samples", "direct_samples":
            _draft[row] = [1, 2, 4][posmod([1, 2, 4].find(_draft[row]) + step, 3)]
        "reflection_rt", "shadow_rt", "gi_rt", "dynamic_rt", "emissive_rt", "direct_rt":
            _draft[row] = not _draft[row]
        "reflection_depth": _draft.reflection_depth = 1 + posmod(_draft.reflection_depth - 1 + step, 4)
        "gi_depth": _draft.gi_depth = 1 + posmod(_draft.gi_depth - 1 + step, 3)
        "rt_defaults": _draft.merge(RT_DEFAULTS, true)
        "bounces": _draft.bounces = posmod(_draft.bounces + step, 4)
        "percent": _draft.percent = clampi(_draft.percent + step, custom_minimum(), 100)
        "output_scale":
            set_output_percent(output_percent() + step)
            return
        "output":
            if _draft.has("output_percent"):
                set_output_percent(100)
                return
            _draft.target = OUTPUT_KEYS[posmod(OUTPUT_KEYS.find(_draft.target) + step, OUTPUT_KEYS.size())]
        _:
            _change(row, step)
            return
    _layout("mode")

# Only validated input sizes can be selected. Percentages survive display
# changes. The selected quality always supplies the starting resolution.
static func scale_percent(size: Vector2i, dst: Vector2i) -> int:
    return roundi(100.0 * size.x / maxi(1, dst.x))

# Confirm every additional size before offering it. The original SR profile
# still limits the whole session, even if a probe reports a wider interval.
static func resize_levels(start: Vector2i, dst: Vector2i, low: Vector2i,
        high: Vector2i, probe: Callable) -> Array[Vector2i]:
    var levels: Array[Vector2i] = [start]
    if (start == dst or low == high or not probe.is_valid() or not _inside(start, low, high)
            or high.x > dst.x or high.y > dst.y): return levels
    # Include non-grid limits and the last subnative percentage. An exact
    # native input requires a different session and cannot be a resize.
    var candidates: Array[Vector2i] = [low, high]
    for percent in range(35, 100, 5) + [99]:
        candidates.append(Vector2i(roundi(dst.x * percent / 100.0), roundi(dst.y * percent / 100.0)))
    var seen: Array[Vector2i] = []
    var ratios := [scale_percent(start, dst)]
    for size in candidates:
        var ratio := scale_percent(size, dst)
        if (ratio in ratios or ratio >= 100 or size in seen or not _inside(size, low, high)
                or size.x < roundi(dst.x / 3.0) or size.y < roundi(dst.y / 3.0)
                or absi(9 * size.x - 16 * size.y) > 12): continue
        if size != low and size != high and absi(size.x - start.x) < dst.x * 0.02: continue
        seen.append(size)
        var reply: Variant = probe.call(size)
        if not reply is PackedInt32Array or reply.size() != 6: continue
        var minimum := Vector2i(reply[0], reply[1])
        var maximum := Vector2i(reply[4], reply[5])
        if (maximum.x > dst.x or maximum.y > dst.y or not _inside(size, minimum, maximum)
                or not _inside(Vector2i(reply[2], reply[3]), minimum, maximum)): continue
        ratios.append(ratio)
        levels.append(size)
    levels.sort()
    return levels

static func bounded_levels(values: Dictionary, levels: Array, start: Vector2i,
        dst: Vector2i) -> Array[Vector2i]:
    var result: Array[Vector2i] = []
    if start not in levels or dst.x <= 0 or dst.y <= 0 or start == dst: return result
    # A new starting quality can lie outside the saved interval. Keep every
    # approved step between the start and the old range without rewriting it.
    var initial := scale_percent(start, dst)
    var low := mini(initial, values.get("scale_floor", 33))
    var high := maxi(initial, values.get("scale_ceiling", 100))
    for size: Vector2i in levels:
        # DLAA uses a different profile. A native endpoint in the driver's
        # reported bounds is not by itself a validated SR transition.
        if size == dst: continue
        var ratio := scale_percent(size, dst)
        if low <= ratio and ratio <= high:
            result.append(size)
    return result

func _approved_levels() -> Array[Vector2i]:
    if _draft.mode != "sr" or not _available(): return []
    return _sr_levels(_context, request_quality(_draft), input_pixels(), output_pixels())

# Call only after verifying the starting profile. Adaptive levels are the
# host's individual resize approvals, never inferred from the min/max pair.
static func _sr_levels(context: Dictionary, quality: String, src: Vector2i, dst: Vector2i) -> Array[Vector2i]:
    var pair := Vector4i(src.x, src.y, dst.x, dst.y)
    if (context.get("adaptive_pair") != pair or context.get("adaptive_quality") != quality
            or not context.get("adaptive_levels") is Array): return []
    var previous := 0
    for size: Variant in context.adaptive_levels:
        if (not size is Vector2i or size.x < roundi(dst.x / 3.0) or size.y < roundi(dst.y / 3.0)
                or size.x > dst.x or size.y > dst.y or absi(9 * size.x - 16 * size.y) > 12
                or scale_percent(size, dst) <= previous): return []
        previous = scale_percent(size, dst)
    var approved := bounded_levels({}, context.adaptive_levels, src, dst)
    if not context.has("sr_profiles"): return approved
    # The SR session retains the starting profile's bounds for the whole lease.
    # A separate query for another size does not expand that lease.
    var profile: Dictionary = context.sr_profiles[quality][pair]
    var permitted: Array[Vector2i] = []
    for size in approved:
        if _inside(size, profile.minimum, profile.maximum): permitted.append(size)
    return permitted

func _active_levels() -> Array[Vector2i]:
    return bounded_levels(_draft, _approved_levels(), input_pixels(), output_pixels())

func _change_bound(row: String, step: int) -> void:
    var start := input_pixels()
    var dst := output_pixels()
    var lower := row == "scale_floor"
    var choices: Array[int] = [0]
    var available := _approved_levels()
    if start not in available: return
    for size: Vector2i in available:
        if (lower and size.x > start.x) or (not lower and size.x < start.x): continue
        if size == (available.front() if lower else available.back()): continue
        var pct := scale_percent(size, dst)
        if pct not in choices: choices.append(pct)
    var index := choices.find(_draft.get(row, 0))
    if index < 0:
        # A new output can remove the saved percentage. Step from the
        # displayed bound and keep Auto reachable even at a clamped endpoint.
        var active := bounded_levels(_draft, available, start, dst)
        var current := scale_percent(active.front() if lower else active.back(), dst)
        if current not in choices:
            choices.insert(1 if lower else choices.size(), current)
        index = choices.find(current)
    var selected := choices[posmod(index + step, choices.size())]
    if selected == 0:
        _draft.erase(row)
    else:
        _draft[row] = selected
        # A dormant limit from a different quality can cross the new bound.
        if _draft.get("scale_floor", 33) > _draft.get("scale_ceiling", 100):
            _draft.erase("scale_ceiling" if lower else "scale_floor")

func adaptive_available() -> bool:
    return (_draft.mode == "sr" and _draft.quality != "dlaa"
            and _active_levels().size() > 1)

# The player queries individual resize candidates only after a target is
# chosen. An absent list alone says nothing about the driver's range.
func fixed_sr_input() -> bool:
    if _draft.mode != "sr" or not _available(): return false
    var src := input_pixels()
    var dst := output_pixels()
    if src == dst or _draft.quality == "dlaa": return true
    if _context.has("sr_profiles"):
        var pair := Vector4i(src.x, src.y, dst.x, dst.y)
        var entry: Dictionary = _context.sr_profiles[request_quality(_draft)][pair]
        # A nonempty range can yield no additional verified sizes.
        return entry.minimum == entry.maximum
    return _approved_levels().size() == 1

func target_help(cap := 0) -> String:
    if _draft.mode == "rr": return "Ray Reconstruction uses a fixed input. Turn it off to use adaptive Super Resolution."
    if _draft.quality == "dlaa": return "DLAA uses full resolution. Select a scaling quality to allow automatic changes."
    if _draft.quality == "custom" and _draft.percent == 100:
        return "100% uses a fixed input. Lower Render scale to allow automatic changes."
    if not _available():
        return "DLSS is unavailable at this size. Try a different quality or output resolution."
    if fixed_sr_input():
        return "Only a fixed input is available for this profile. Try a different quality or output resolution."
    if not _draft.target_fps:
        return "Choose a GPU frame rate goal to check the available input range. Output and frame limit stay unchanged."
    if not adaptive_available():
        if _approved_levels().size() > 1:
            return "Your bounds leave one size. Widen Minimum input or Maximum input."
        return "No adjustable range has been verified. This profile will keep its starting size."
    if cap > 0 and cap < 4:
        return "Auto scaling pauses below 4 FPS. Raise the frame limit to resume with your saved target."
    if cap > 0 and cap < _draft.target_fps:
        return "Auto scaling uses the current %d FPS limit until it is raised. Your target stays at %d FPS." % [cap, _draft.target_fps]
    var sizes := _active_levels()
    return "Auto adjusts DLSS input from %d to %d pixels high using GPU time. Output stays fixed. The target is not guaranteed." % [sizes.front().y, sizes.back().y]

func option_text(row: String) -> String:
    match row:
        "upscale": return "On" if _draft.upscale else "Off"
        "scale_floor", "scale_ceiling":
            var sizes := _active_levels()
            if sizes.is_empty(): return "Unavailable"
            var size: Vector2i = sizes.front() if row == "scale_floor" else sizes.back()
            var label := "%d%%" % scale_percent(size, output_pixels()) if _draft.has(row) else "Auto"
            return "%s (%dp)" % [label, size.y]
        "target_fps":
            if not _draft.target_fps: return "Off"
            return "%d FPS" % _draft.target_fps + (" (fixed)" if not adaptive_available() else "")
        "quality": return LABELS[SCALES.find(_draft.quality)]
        "trace": return TRACE_LABELS[TRACE_KEYS.find(_draft.trace)]
        "samples": return str(_draft.samples)
        "reflection_rt", "shadow_rt", "gi_rt", "dynamic_rt", "emissive_rt", "direct_rt":
            return "On" if _draft[row] else "Off"
        "reflection_depth", "gi_depth": return str(_draft[row])
        "shadow_samples", "dynamic_samples", "emissive_samples", "direct_samples": return "%d×" % _draft[row]
        "bounces": return "Direct only" if _draft.bounces == 0 else str(_draft.bounces)
        "percent": return "%d%%" % _draft.percent
        "reconstruction": return "On" if _draft.mode == "rr" else "Off"
        "output_scale": return "%d%%" % output_percent()
        "output":
            if _draft.has("output_percent"): return "Custom"
            return OUTPUT_LABELS[OUTPUT_KEYS.find(_draft.target)]
    return _value(row)

var _saved: Dictionary = {}
var _draft: Dictionary = {}
var _context: Dictionary = {}
var _evaluate: Callable
var _result: Dictionary = {}
var _choices := PackedStringArray()
var _message := ""
var _pending := false
var _writable := true

func _init() -> void:
    _begin(Page.HOME)

func show_dlss(values: Dictionary, context: Dictionary, evaluate: Callable, message: String = "",
        writable := true) -> void:
    raster_route = false
    _writable = writable
    _saved = values.duplicate()
    _draft = _saved.duplicate()
    _context = context.duplicate(true)
    _evaluate = evaluate
    _message = message
    _pending = false
    _layout("mode")

# Replace a complete runtime snapshot without discarding unsaved preferences.
func refresh_context(context: Dictionary) -> void:
    # Repeated polling must not cancel a press between mouse down and up.
    # Changes during Apply still invalidate readback if saving fails.
    if _draft.is_empty() or _context == context: return
    _context = context.duplicate(true)
    _layout(_focus)

# Retain the last accepted snapshot when persistence rejects an edit.
func save_failed(message: String) -> void:
    _pending = false
    _message = message
    _layout("apply")

func _reported_text(key: String) -> String:
    var value: Variant = _context.get(key)
    return value if value is String else ""

static func _presets(value: Variant) -> Variant:
    if not value is PackedStringArray: return null
    for letter: String in value:
        if letter.length() != 1 or letter < "A" or letter > "Z": return null
    return value

static func _inside(size: Vector2i, low: Vector2i, high: Vector2i) -> bool:
    return (low.x > 0 and low.y > 0 and low.x <= size.x and size.x <= high.x
            and low.y <= size.y and size.y <= high.y)

# A complete feature snapshot reports only explicitly approved pairs.
# <feature>_profiles[quality][Vector4i(in_w, in_h, out_w, out_h)] contains
# minimum, optimal and maximum input sizes (Vector2i) and presets (PackedStringArray).
# An empty list means runtime default only. Never infer support from bounds.
static func _profile_presets(profiles: Variant, quality: String, pair: Vector4i) -> Variant:
    if not profiles is Dictionary or quality not in SCALES: return null
    if (pair.z < 960 or pair.z > 3840 or pair.w < 540 or pair.w > 2160
            or 9 * pair.z != 16 * pair.w): return null
    var routes: Variant = profiles.get(quality)
    if not routes is Dictionary: return null
    var entry: Variant = routes.get(pair)
    if not entry is Dictionary: return null
    var low: Variant = entry.get("minimum")
    var best: Variant = entry.get("optimal")
    var high: Variant = entry.get("maximum")
    if not (low is Vector2i and best is Vector2i and high is Vector2i): return null
    if high.x > pair.z or high.y > pair.w: return null
    if not _inside(best, low, high) or not _inside(Vector2i(pair.x, pair.y), low, high): return null
    return _presets(entry.get("presets"))

func _reported_presets() -> Variant:
    var feature: String = _draft.mode
    if feature not in ["sr", "rr"]: return null
    var quality := request_quality(_draft)
    var src := input_pixels()
    var dst := output_pixels()
    var pair := Vector4i(src.x, src.y, dst.x, dst.y)
    if _context.has(feature + "_profiles"):
        return _profile_presets(_context[feature + "_profiles"], quality, pair)
    # Older snapshots cannot distinguish Custom 50% from Performance.
    if src != INPUT or dst not in OUTPUTS.values(): return null
    if quality != ("performance" if dst == OUTPUTS["1440p"] else "ultra_performance"): return null
    if _context.has(feature + "_routes"):
        var routes: Variant = _context[feature + "_routes"]
        return _presets(routes.get(pair)) if routes is Dictionary else null
    if _context.has(feature + "_targets"):
        var targets: Variant = _context[feature + "_targets"]
        return _presets(targets.get(OUTPUTS.find_key(dst))) if targets is Dictionary else null
    return _presets(_context.get(feature + "_supported"))

func _feature_available() -> bool:
    var available: Variant = _context.get(_draft.mode + "_available")
    return (_evaluate.is_valid() and available is bool and available
            and not _reported_text(_draft.mode + "_runtime").strip_edges().is_empty())

func _available() -> bool:
    return _feature_available() and _reported_presets() is PackedStringArray

# Actual player readback belongs to a single feature, quality and pair of extents.
# The menu may preview other targets. Do not reuse the previous letter.
func _has_live_sizes() -> bool:
    var source: Variant = _context.get("active_input")
    var output: Variant = _context.get("active_output")
    return (_feature_available() and _reported_text("active_feature") == _draft.mode
            and source is Vector2i and output is Vector2i
            and source.x > 0 and source.y > 0 and output.x > 0 and output.y > 0)

func _matches_live() -> bool:
    if _context.has(_draft.mode + "_profiles") or _context.has("active_quality"):
        if _reported_text("active_quality") != request_quality(_draft): return false
    return (_has_live_sizes() and _available() and _context.active_input == input_pixels()
            and _context.active_output == output_pixels())

func _scale_detail() -> String:
    if _matches_live(): return "Active render and display sizes verified."
    if _has_live_sizes():
        var source: Vector2i = _context.active_input
        var output: Vector2i = _context.active_output
        return "Preview only. Active %d × %d → %d × %d" % [source.x, source.y, output.x, output.y]
    return "Preview only. Active scale unconfirmed."

# Main thread. A live provider answers for just this feature and quality.
# Never reuse the previous approval when a query fails or disappears.
static func _query(context: Dictionary, request: Dictionary, dst: Vector2i) -> Dictionary:
    var feature: String = request.mode
    if not context.has("query_profiles") or feature not in ["sr", "rr"]: return context
    var query: Variant = context.query_profiles
    var fresh := context.duplicate(true)
    var keys := [feature + "_available", feature + "_runtime", feature + "_profiles",
            "adaptive_pair", "adaptive_quality", "adaptive_levels"]
    for key: String in keys: fresh.erase(key)
    if not query is Callable or not query.is_valid(): return fresh
    var response: Variant = query.call(feature, request_quality(request), render_candidates(request, dst),
            dst, feature == "sr" and request.get("target_fps", 0) > 0)
    if response is Dictionary and response.has(feature + "_profiles"):
        if response.get(feature + "_runtime") != context.get(feature + "_runtime"):
            fresh.erase(feature + "_effective")
            if fresh.get("active_feature") == feature: fresh.erase("active_feature")
        for key: String in keys:
            if response.has(key): fresh[key] = response[key]
    return fresh

func _layout(focus: String) -> void:
    _context = _query(_context, _draft, output_pixels())
    _begin(Page.HOME)
    _result = {}
    _choices = PackedStringArray()
    _add("mode", 52, 94, 448, 44)
    var feature: String = _draft.mode
    if feature != "off":
        _add("target", 52, 149, 448, 44)
        var manual: bool = _draft[feature + "_manual"]
        var runtime := _reported_text(feature + "_runtime")
        var available := _available()
        var supported: PackedStringArray = _reported_presets() if available else PackedStringArray()
        var effective := ""
        # RR is a saved path preference. A raster match always requests
        # SR when upscaling is enabled. Still require a matching live result.
        var saved_mode: String = _saved.mode
        if raster_route and saved_mode == "rr":
            saved_mode = "sr" if _saved.get("upscale", true) else "off"
        var unchanged: bool = (_draft.mode == saved_mode and _draft.target == _saved.target
                and request_quality(_draft) == request_quality(_saved)
                and output_pixels() == output_size(_saved, auto_size)
                and render_size(_draft, output_pixels()) == render_size(_saved, output_pixels())
                and manual == _saved[feature + "_manual"]
                and (not manual or _draft[feature + "_preferred"] == _saved[feature + "_preferred"]))
        # A saved choice may not have reached the provider yet. Require the
        # active request as well as a matching feature and pair of dimensions.
        if (unchanged and _matches_live() and _context.get("active_manual") is bool
                and _context.active_manual == manual
                and (not manual or _reported_text("active_preferred") == _draft[feature + "_preferred"])):
            var reported := _reported_text(feature + "_effective")
            if reported in supported: effective = reported
        if _evaluate.is_valid():
            _result = _evaluate.call(feature, _reported_text("gpu"), input_pixels(), output_pixels(),
                    runtime, supported, manual, _draft[feature + "_preferred"], effective)
            if available:
                _choices = _result.choices
        if not _choices.is_empty() or manual:
            _add("model", 52, 204, 448, 44)
        if manual and not _choices.is_empty():
            _add("letter", 52, 259, 448, 44)
    _add("back", 576, 420, 160, 46)
    if _writable: _add("apply", 748, 420, 160, 46)
    _focus = focus if focus in _actions else "target"

func _change(row: String, step: int) -> void:
    if row in ["model", "letter"] and row not in _actions: return
    var preferred: String = _draft.mode + "_preferred"
    var manual: String = _draft.mode + "_manual"
    match row:
        "mode": _draft.mode = MODES[posmod(MODES.find(_draft.mode) + step, MODES.size())]
        "target": _draft.target = TARGETS[posmod(TARGETS.find(_draft.target) + step, TARGETS.size())]
        "model":
            _draft[manual] = not _draft[manual]
            if _draft[manual] and _draft[preferred].is_empty():
                _draft[preferred] = _result.requested if _result.requested in _choices else _choices[0]
        "letter":
            var index := _choices.find(_draft[preferred])
            if index < 0 and step < 0: index = 0
            _draft[preferred] = _choices[posmod(index + step, _choices.size())]
    if _writable: _message = ""
    _layout(row)

func _activate(action: String) -> void:
    if _pending or action not in _actions: return
    if action in ROWS:
        _change(action, 1)
        return
    _pending = true
    _release()
    if action == "apply": apply.emit(_draft.duplicate())
    else: back.emit()

func _input(event: InputEvent) -> void:
    if not is_visible_in_tree() or not event is InputEventKey or not event.pressed:
        return
    if event.alt_pressed or event.ctrl_pressed or event.meta_pressed:
        return
    var key: Key = event.keycode
    if key not in [KEY_ESCAPE, KEY_ENTER, KEY_KP_ENTER, KEY_SPACE, KEY_TAB,
            KEY_UP, KEY_DOWN, KEY_LEFT, KEY_RIGHT]:
        return
    get_viewport().set_input_as_handled()
    if _pending or _actions.is_empty() or event.echo: return
    _release()
    if key == KEY_ESCAPE:
        _activate("back")
    elif key in [KEY_ENTER, KEY_KP_ENTER, KEY_SPACE]:
        _activate(_focus)
    elif key in [KEY_LEFT, KEY_RIGHT] and _focus in ROWS:
        _change(_focus, -1 if key == KEY_LEFT else 1)
    else:
        var reverse: bool = key in [KEY_UP, KEY_LEFT] or (key == KEY_TAB and event.shift_pressed)
        _focus = _actions[posmod(_actions.find(_focus) + (-1 if reverse else 1), _actions.size())]

func _gui_input(event: InputEvent) -> void:
    if _pending or not event is InputEventMouse: return
    var point: Vector2 = (event.position - _origin()) / _zoom()
    var row := ""
    var hit := ""
    var step := 1
    for action in _actions:
        var box := _bounds[action]
        if not box.has_point(point): continue
        row = action
        hit = row
        if row in ROWS:
            if point.x >= box.end.x - 308 and point.x < box.end.x - 264: step = -1
            hit += "-" if step < 0 else "+"
        break
    mouse_default_cursor_shape = CURSOR_ARROW if hit.is_empty() else CURSOR_POINTING_HAND
    if event is InputEventMouseMotion and not row.is_empty() and _focus != row:
        _focus = row
        queue_redraw()
    if not event is InputEventMouseButton: return
    if event.button_index == MOUSE_BUTTON_LEFT:
        if event.pressed:
            _held = "" if event.double_click and row not in ROWS else hit
            queue_redraw()
            return
        var accepted := not hit.is_empty() and _held == hit
        _release()
        if accepted:
            if row in ROWS: _change(row, step)
            else: _activate(row)
    elif event.pressed and row in ROWS and event.button_index in [
            MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN]:
        _change(row, 1 if event.button_index == MOUSE_BUTTON_WHEEL_UP else -1)

func _value(row: String) -> String:
    match row:
        "mode": return NAMES[_draft.mode]
        "target":
            if _draft.has("upscale"): return option_text("output")
            return "1440p Performance" if _draft.target == "1440p" else "4K Ultra Performance"
        "model": return "Manual" if _draft[_draft.mode + "_manual"] else "Auto (recommended)"
        "letter":
            var preferred: String = _draft[_draft.mode + "_preferred"]
            if preferred.is_empty(): return "Choose a preset"
            return preferred if preferred in _choices else preferred + " (unavailable)"
    return ""

func _draw_row(row: String, y: int) -> void:
    var box := Rect2(52, y, 448, 44)
    var enabled := row in _actions
    var focused := row == _focus
    draw_rect(box, Color("35333a") if focused else Color("202129"))
    _text(Vector2(66, y + 28), TITLES[row], 16, BONE if enabled else STEEL, 124)
    _text(Vector2(236, y + 28), _value(row), 17, FIRE if enabled else STEEL, 220, true, true)
    if enabled:
        for side in [-1, 1]:
            var center := Vector2(346 + 132 * side, y + 22)
            var held := _held == row + ("-" if side < 0 else "+")
            draw_rect(Rect2(center - Vector2(22, 22), Vector2(44, 44)), INK if held else Color("30313a"))
            var point := center + Vector2(side * 4, 0)
            draw_polyline(PackedVector2Array([center + Vector2(-4 * side, -7), point,
                    center + Vector2(-4 * side, 7)]), FIRE if held else BONE, 2, true)
    if focused:
        draw_rect(box, BONE, false, 2)
        draw_line(box.position, box.position + Vector2(0, 44), FIRE, 4)

func _draw_button(action: String) -> void:
    var box := _bounds[action]
    var primary := action == "apply"
    var focused := _focus == action
    var top := FIRE if primary else Color("35333a")
    var bottom := Color("f25224") if primary else Color("18191e")
    _gradient(box, bottom if _held == action else top, bottom)
    draw_rect(box, BONE if focused else Color("585961"), false, 2 if focused else 1)
    _text(Vector2(box.position.x, box.get_center().y + 6), TITLES[action], 17,
            INK if primary else BONE, box.size.x, true, true)

func _status() -> String:
    if not _message.is_empty(): return _message
    if _draft.mode == "off": return "Path tracing uses native spatial and temporal denoising."
    if _draft.mode == "rr": return "Ray Reconstruction denoises and upscales in one pass."
    return "Super Resolution upscales the image after native denoising."

func _description() -> String:
    var preferred: String = _draft[_draft.mode + "_preferred"]
    if _draft[_draft.mode + "_manual"] and preferred in _choices:
        return _result.descriptions.get(preferred, "")
    return ""

func _draw_details() -> void:
    _gradient(Rect2(520, 94, 388, 282), Color("30232a"), Color("191920"))
    if _draft.mode == "off":
        _text(Vector2(536, 128), "Native denoising", 21, BONE, 356, false, true)
        draw_multiline_string(ThemeDB.fallback_font, Vector2(536, 165),
                "Choose Super Resolution or Ray Reconstruction to set a scaling target and review model options.",
                HORIZONTAL_ALIGNMENT_LEFT, 356, 16, 4, STEEL)
        return
    var available := _available()
    var requested: String = _result.get("requested", "")
    if requested.is_empty(): requested = "Runtime default" if available else "None"
    var effective: String = _result.get("effective", "unconfirmed")
    _text(Vector2(536, 126), "Preset request" if available else "Unavailable", 20, FIRE, 356, false, true)
    _text(Vector2(536, 155), "Requested", 16, STEEL, 104)
    _text(Vector2(640, 155), requested, 16, BONE, 252)
    _text(Vector2(536, 180), "Effective", 16, STEEL, 104)
    _text(Vector2(640, 180), effective, 16, BONE, 252)
    draw_line(Vector2(536, 198), Vector2(892, 198), Color("584148"), 1)
    draw_multiline_string(ThemeDB.fallback_font, Vector2(536, 223),
            _result.get("reason", "No model information is available."),
            HORIZONTAL_ALIGNMENT_LEFT, 356, 15, 4, BONE)
    draw_multiline_string(ThemeDB.fallback_font, Vector2(536, 310), _description(),
            HORIZONTAL_ALIGNMENT_LEFT, 356, 15, 3, STEEL)

func _draw() -> void:
    _gradient(Rect2(Vector2.ZERO, size), Color("191920"), INK)
    draw_set_transform(_origin(), 0, Vector2.ONE * _zoom())
    _text(Vector2(52, 50), "SETUP    /    DLSS", 30, BONE, 856, false, true)
    if _draft.is_empty(): return
    _text(Vector2(52, 80), "PREFERENCES", 14, FIRE, 448, false, true)
    _text(Vector2(520, 80), "PATH TRACING", 14, FIRE, 388, false, true)
    _draw_row("mode", 94)
    if _draft.mode != "off":
        _draw_row("target", 149)
        _draw_row("model", 204)
        if _draft[_draft.mode + "_manual"]: _draw_row("letter", 259)
        var source := input_pixels()
        var output := output_pixels()
        _text(Vector2(52, 338), "Target    %d × %d → %d × %d" % [
                source.x, source.y, output.x, output.y], 17, BONE, 448)
        _text(Vector2(52, 363), _scale_detail(), 16, STEEL, 448)
    _draw_details()
    _text(Vector2(52, 400), _status(), 16, BONE, 856)
    if _writable and _draft.mode != "off" and not _available():
        _text(Vector2(52, 448), "DLSS unavailable. Apply saves preferences only.", 16, FIRE, 512)
    _draw_button("back")
    if _writable: _draw_button("apply")
    draw_line(Vector2(52, 484), Vector2(908, 484), Color("4a3836"), 1)
    draw_line(Vector2(52, 484), Vector2(133, 484), RED, 3)
    _text(Vector2(52, 516), "ESC    Cancel       TAB    Navigate       ENTER    Select       Left / Right or wheel    Adjust",
            15, STEEL, 856)
