# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# Synthetic policy and input only. These letters do not describe a real runtime.
const Menu := preload("res://dlss_page.gd")
const DEFAULTS := {"mode": "off", "target": "1440p", "sr_manual": false, "sr_preferred": "",
        "rr_manual": false, "rr_preferred": ""}
var viewport := SubViewport.new()
var menu := Menu.new()
var saved: Array[Dictionary] = []
var cancelled := 0
var failed := false
var query := {}

func _initialize() -> void:
    _run.call_deferred()

func _check(condition: bool, label: String) -> void:
    if condition: return
    failed = true
    push_error("DLSS page check failed: " + label)

func _context() -> Dictionary:
    return {"gpu": "synthetic", "runtime": "base", "sr_runtime": "one", "rr_runtime": "two",
            "active_manual": false, "active_feature": "sr", "active_input": Menu.INPUT, "active_output": Menu.OUTPUTS["1440p"],
            "sr_available": true, "rr_available": true, "sr_effective": "A", "rr_effective": "C",
            "sr_supported": PackedStringArray(["A", "B"]), "rr_supported": PackedStringArray(["C", "D"])}

func _evaluate(feature: String, gpu: String, input_size: Vector2i, output_size: Vector2i,
        runtime: String, supported: PackedStringArray, manual: bool, preferred: String,
        effective: String) -> Dictionary:
    query = {"feature": feature, "gpu": gpu, "input": input_size, "output": output_size,
            "runtime": runtime, "supported": supported, "effective": effective}
    var letter := ""
    if not supported.is_empty():
        letter = supported[0] if output_size.y == 1440 else supported[-1]
    if manual and preferred in supported: letter = preferred
    var help := {}
    for item in supported:
        help[item] = "About " + item
    var reason := "Unavailable" if letter.is_empty() else "Suggested " + letter
    if manual and preferred not in supported: reason = "Unsupported preset"
    return {"requested": letter, "preferred": preferred, "choices": supported, "descriptions": help,
            "effective": effective if effective in supported else "unconfirmed", "reason": reason}

func _key(code: Key, shift := false, echo := false) -> void:
    for down in [true, false]:
        var event := InputEventKey.new()
        event.keycode = code
        event.pressed = down
        event.shift_pressed = shift
        event.echo = echo
        viewport.push_input(event, true)

func _mouse(x: int, y: int, down: bool, double := false, button := MOUSE_BUTTON_LEFT) -> void:
    var event := InputEventMouseButton.new()
    event.position = Vector2(x, y)
    event.global_position = event.position
    event.button_index = button
    event.button_mask = MOUSE_BUTTON_MASK_LEFT if down and button == MOUSE_BUTTON_LEFT else 0
    event.pressed = down
    event.double_click = double
    viewport.push_input(event, true)

func _click(x: int, y: int, double := false, button := MOUSE_BUTTON_LEFT) -> void:
    _mouse(x, y, true, double, button)
    _mouse(x, y, false, false, button)

func _keyboard() -> void:
    var context := _context()
    menu.show_dlss(DEFAULTS, context, _evaluate)
    context.sr_runtime = "changed"
    _check(menu._actions == ["mode", "back", "apply"] and "native" in menu._status(), "off")
    _key(KEY_RIGHT)
    _check(menu._draft.mode == "sr" and menu._value("model") == "Auto (recommended)"
            and "letter" not in menu._actions and menu._result.requested == "A"
            and query.gpu == "synthetic" and query.runtime == "one"
            and query.input == Vector2i(1280, 720) and query.output == Vector2i(2560, 1440)
            and query.effective.is_empty(), "SR Auto with isolated runtime and no stale readback")
    _check(menu._bold.get_string_size(menu._value("model"), HORIZONTAL_ALIGNMENT_LEFT, -1, 17).x <= 220,
            "Auto label fits")
    _key(KEY_DOWN)
    _key(KEY_RIGHT)
    _check(menu._draft.target == "4k" and query.output == Vector2i(3840, 2160)
            and menu._result.reason == "Suggested B", "SR recalculates at 4K")
    _key(KEY_TAB)
    _key(KEY_SPACE)
    _check(menu._draft.sr_manual and menu._value("letter") == "B"
            and menu._description() == "About B", "Manual starts on recommendation with help")
    _key(KEY_DOWN)
    _key(KEY_LEFT)
    _key(KEY_LEFT, false, true)
    _check(menu._result.requested == "A" and menu._description() == "About A", "preset and key repeat")
    _key(KEY_TAB, true)
    _key(KEY_ENTER)
    _check("letter" not in menu._actions and menu._draft.sr_preferred == "A"
            and menu._result.requested == "B", "Auto remembers Manual")
    _key(KEY_ENTER)
    _key(KEY_UP)
    _key(KEY_LEFT)
    _check(menu._draft.target == "1440p" and menu._result.requested == "A", "SR manual at 1440p")
    _key(KEY_UP)
    _key(KEY_RIGHT)
    _check(query.feature == "rr" and query.runtime == "two" and menu._result.requested == "C"
            and not menu._draft.rr_manual and "one pass" in menu._status(), "independent RR Auto")
    _key(KEY_DOWN)
    _key(KEY_RIGHT)
    _check(menu._result.requested == "D" and query.output == Vector2i(3840, 2160), "RR Auto at 4K")
    _key(KEY_DOWN)
    _key(KEY_ENTER)
    _check(menu._draft.rr_manual and menu._description() == "About D", "RR Manual at 4K")
    _key(KEY_UP)
    _key(KEY_LEFT)
    _check(menu._result.requested == "D" and query.output.y == 1440, "RR Manual at 1440p")
    _key(KEY_UP)
    _key(KEY_TAB, true)
    _key(KEY_KP_ENTER)
    _key(KEY_ENTER)
    _key(KEY_ESCAPE)
    _check(saved.size() == 1 and saved[0].rr_preferred == "D" and saved[0].sr_preferred == "A"
            and saved[0].mode == "rr" and cancelled == 0, "one submission stores both preferences")
    saved.clear()

func _scales() -> void:
    for feature: String in ["sr", "rr"]:
        for target: String in ["1440p", "4k"]:
            var values := DEFAULTS.duplicate()
            values.mode = feature
            values.target = target
            var context := _context()
            context.active_feature = feature
            context.active_output = Menu.OUTPUTS[target]
            var letter: String = context[feature + "_effective"]
            context[feature + "_targets"] = {target: PackedStringArray([letter])}
            menu.show_dlss(values, context, _evaluate)
            _check(menu._matches_live() and query.effective == letter and menu._choices.size() == 1,
                    "exact feature, scale and letter")
            if feature == "sr":
                menu.raster_route = true
                menu._saved.mode = "rr"
                menu.refresh_context(context)
                _check(query.effective == letter, "raster readback with saved path reconstruction")
                var past := context.duplicate(true)
                past.active_feature = "rr"
                menu.refresh_context(past)
                _check(query.effective.is_empty(), "raster rejects a stale reconstruction letter")
                menu.raster_route = false
                menu._saved.mode = "sr"
            var pending := context.duplicate(true)
            pending.erase("active_manual")
            menu.refresh_context(pending)
            _check(menu._matches_live() and query.effective.is_empty(), "missing active request")
            pending.active_manual = true
            menu.refresh_context(pending)
            _check(query.effective.is_empty(), "saved Auto cannot confirm active Manual")
            var inactive := "rr" if feature == "sr" else "sr"
            menu._draft[inactive + "_manual"] = true
            menu.refresh_context(context)
            _check(query.effective == letter, "inactive settings cannot invalidate a live letter")
            menu._change("model", 1)
            _check(menu._matches_live() and query.effective.is_empty(), "edit preserves scale only")
            menu._change("model", 1)
            _check(query.effective == letter, "return to Auto ignores dormant manual preference")
            for key: String in ["active_feature", "active_input", "active_output"]:
                var other := context.duplicate(true)
                other[key] = "off" if key == "active_feature" else Vector2i(1920, 1080)
                menu.refresh_context(other)
                _check(not menu._matches_live() and query.effective.is_empty(), "reject stale " + key)
            menu.refresh_context(context)
            _click(470, 171)
            _check(not menu._available() and menu._choices.is_empty() and query.effective.is_empty(),
                    "a feature supported at one scale cannot enable the other")

    menu.show_dlss(DEFAULTS, _context(), _evaluate, "Read only", false)
    _key(KEY_RIGHT)
    _click(820, 442)
    menu._activate("apply")
    _check("apply" not in menu._actions and menu._status() == "Read only" and saved.is_empty(),
            "read-only warning and disabled Apply survive changes")

func _profiles() -> void:
    var values := DEFAULTS.duplicate()
    values.mode = "sr"
    values = Menu.upgrade(values)
    values.quality = "dlaa"
    values.percent = 100
    values.sr_manual = true
    values.sr_preferred = "B"
    values.rr_manual = true
    values.rr_preferred = "D"
    var context := _context()
    context.active_input = context.active_output
    context.active_quality = "dlaa"
    context.active_manual = true
    context.active_preferred = "B"
    context.sr_effective = "B"
    var pair := Vector4i(2560, 1440, 2560, 1440)
    for feature: String in ["sr", "rr"]:
        var profiles := {}
        for quality: String in ["dlaa", "custom"]:
            var letter: String = context[feature + "_supported"][1 if quality == "dlaa" else 0]
            profiles[quality] = {pair: {"minimum": Menu.INPUT, "optimal": Menu.INPUT,
                    "maximum": context.active_output, "presets": PackedStringArray([letter])}}
        context[feature + "_profiles"] = profiles
    menu.show_dlss(values, context, _evaluate)
    _check(menu._matches_live() and query.effective == "B" and menu._result.requested == "B",
            "DLAA uses its own profile")
    menu.adjust("quality", -1)
    _check(menu.input_pixels() == menu.output_pixels() and menu._draft.quality == "custom"
            and not menu._matches_live() and query.effective.is_empty()
            and menu._result.requested == "A" and menu._draft.sr_preferred == "B",
            "Custom 100 rejects DLAA readback and retains unsupported Manual")
    context.active_quality = "custom"
    context.sr_effective = "A"
    menu.refresh_context(context)
    _check(menu._matches_live() and query.effective.is_empty(), "unsaved same-size profile edit")
    menu.show_dlss(menu._draft, context, _evaluate)
    _check(query.effective == "A", "saved Custom readback")
    context.erase("active_quality")
    menu.refresh_context(context)
    _check(menu._available() and not menu._matches_live() and query.effective.is_empty(),
            "profile readback requires active quality")
    menu.adjust("reconstruction", 1)
    _check(menu._result.requested == "C" and menu._draft.rr_preferred == "D",
            "RR does not borrow SR presets")
    menu.adjust("upscale", 1)
    _check(Menu.request_quality(menu._draft) == "dlaa" and menu._result.requested == "D",
            "native RR ignores dormant Custom")
    menu.adjust("model", 1)
    menu.adjust("model", 1)
    menu.adjust("upscale", 1)
    menu.adjust("reconstruction", 1)
    menu.adjust("quality", 1)
    _check(menu._draft == values and menu._result.requested == "B", "independent Manual preferences survive")

func _bounds_check() -> void:
    var values := DEFAULTS.duplicate()
    values.mode = "sr"
    values = Menu.upgrade(values)
    var pair := Vector4i(1280, 720, 2560, 1440)
    var context := _context()
    context.sr_routes = {pair: PackedStringArray(["A"])}
    menu.show_dlss(values, context, _evaluate)
    _check(menu._matches_live() and query.effective == "A", "legacy route and readback")
    values.quality = "custom"
    menu.show_dlss(values, context, _evaluate)
    _check(not menu._available(), "legacy route cannot approve Custom 50")
    values.quality = "performance"
    context.sr_routes = null
    menu.show_dlss(values, context, _evaluate)
    _check(not menu._available(), "invalid routes deny legacy fallback")
    context.sr_routes = {pair: PackedStringArray(["A"])}
    context.active_quality = "custom"
    menu.refresh_context(context)
    _check(menu._available() and not menu._matches_live(), "explicit quality overrides legacy inference")
    context.active_quality = "performance"
    var entry := {"minimum": Menu.INPUT, "optimal": Menu.INPUT, "maximum": Menu.OUTPUTS["1440p"],
            "presets": PackedStringArray(["A"])}
    for invalid: Variant in [null, {}, {"custom": {pair: entry}}, {"performance": null},
            {"performance": {Vector4i.ZERO: entry}}, {"performance": {pair: PackedStringArray(["A"])}}]:
        context.sr_profiles = invalid
        menu.refresh_context(context)
        _check(not menu._available() and query.effective.is_empty(), "unknown profile denies fallback")
    for bad: Dictionary in [{"minimum": Vector2i.ZERO}, {"optimal": null}, {"maximum": "unknown"},
            {"optimal": Vector2i(1280, 719)}, {"minimum": Vector2i(1280, 721), "optimal": Vector2i(1920, 1080)},
            {"presets": ["A"]}, {"presets": PackedStringArray(["AB"])}]:
        context.sr_profiles = {"performance": {pair: entry.merged(bad, true)}}
        menu.refresh_context(context)
        menu.adjust("model", 1)
        menu.adjust("letter", 1)
        _check(not menu._available() and menu._draft == values and query.supported.is_empty(),
                "invalid bounds or list disable stale controls")
    context.sr_profiles = {"performance": {pair: entry}}
    menu.refresh_context(context)
    _check(menu._matches_live() and query.effective == "A", "recovered exact profile")
    entry.presets = PackedStringArray()
    menu.refresh_context(context)
    _check(menu._available() and menu._choices.is_empty() and query.effective.is_empty(),
            "explicit default-only route rejects stale letter")

func _rounding() -> void:
    var values := DEFAULTS.duplicate()
    values.mode = "sr"
    values = Menu.upgrade(values)
    values.quality = "ultra_performance"
    var output: Vector2i = Menu.OUTPUTS["1440p"]
    var lower := Vector2i(853, 480)
    var upper := Vector2i(854, 480)
    _check(Menu.render_candidates(values, output) == [lower, upper], "bracket 1440p Ultra Performance")
    for feature: String in ["sr", "rr"]:
        values.mode = feature
        var context := _context()
        context.active_feature = feature
        context.active_input = upper
        context.active_quality = values.quality
        var letter: String = context[feature + "_effective"]
        var routes := {Vector4i(854, 480, 2560, 1440): {"minimum": upper, "optimal": upper,
                "maximum": upper, "presets": PackedStringArray([letter])}}
        context[feature + "_profiles"] = {"ultra_performance": routes}
        menu.show_dlss(values, context, _evaluate)
        _check(menu._available() and menu._matches_live() and query.input == upper
                and query.effective == letter, "explicitly approved upper pixel and readback")
        context.active_input = lower
        menu.refresh_context(context)
        _check(menu.input_pixels() == upper and not menu._matches_live()
                and query.effective.is_empty(), "other rounding is stale")
        routes[Vector4i(853, 480, 2560, 1440)] = {"minimum": lower, "optimal": lower,
                "maximum": upper, "presets": PackedStringArray([letter])}
        menu.refresh_context(context)
        _check(menu.input_pixels() == lower and menu._matches_live(), "nearest approved pixel wins")
        context[feature + "_profiles"] = {"ultra_performance": {
                Vector4i(855, 480, 2560, 1440): {"minimum": lower, "optimal": lower,
                        "maximum": output, "presets": PackedStringArray([letter])}}}
        menu.refresh_context(context)
        _check(not menu._available() and menu.input_pixels() == lower,
                "bounds cannot authorize an unreported candidate")
    values.quality = "custom"
    values.mode = "rr"
    values.percent = 34
    var custom := _context()
    custom.rr_profiles = {"custom": {Vector4i(871, 490, 2560, 1440): {
            "minimum": Vector2i(871, 490), "optimal": Vector2i(871, 490),
            "maximum": Menu.INPUT, "presets": PackedStringArray()}}}
    menu.show_dlss(values, custom, _evaluate)
    _check(menu._available() and menu.input_pixels() == Vector2i(871, 490),
            "approved Custom input can differ from nearest pixel")
    menu.adjust("percent", 1)
    _check(not menu._available() and menu.input_pixels() == Vector2i(896, 504),
            "another percentage requires its own approved pair")
    for units in range(60, 241):
        output = Vector2i(16, 9) * units
        for percent in range(34, 101):
            values.percent = percent
            var nearest := (output * percent + Vector2i(50, 50)) / 100
            if Menu.render_size(values, output) != nearest:
                _check(false, "exact integer percentage")
                return

func _recovery() -> void:
    for feature: String in ["sr", "rr"]:
        for target: String in ["1440p", "4k"]:
            var values := DEFAULTS.duplicate()
            values.mode = feature
            values.target = target
            var context := _context()
            context.active_feature = feature
            context.active_output = Menu.OUTPUTS[target]
            var letter: String = context[feature + "_effective"]
            var other: String = context[feature + "_supported"][1]
            context[feature + "_targets"] = {target: PackedStringArray([letter, other])}
            menu.show_dlss(values, context, _evaluate)
            _check(menu._result.effective == letter, "readback before runtime loss")
            menu._activate("apply")
            var lost := context.duplicate(true)
            lost[feature + "_available"] = false
            menu.refresh_context(lost)
            menu._activate("apply")
            _check(saved.size() == 1 and menu._pending, "context change does not resubmit")
            saved.clear()
            menu.save_failed("Save denied")
            _check(not menu._available() and menu._choices.is_empty() and menu._draft == values
                    and menu._result.effective == "unconfirmed" and menu._result.requested.is_empty(),
                    "save failure retains runtime loss")
            var changed := context.duplicate(true)
            changed.active_input = Vector2i(1280, 719)
            menu.refresh_context(changed)
            _check(not menu._matches_live() and query.effective.is_empty()
                    and "1280 × 719" in menu._scale_detail() and query.input == Menu.INPUT,
                    "show actual render size separately from target preview")
            changed.active_input = Menu.INPUT
            changed.active_output = Vector2i(1920, 1080)
            menu.refresh_context(changed)
            _check("1920 × 1080" in menu._scale_detail() and query.output == Menu.OUTPUTS[target]
                    and menu._result.effective == "unconfirmed", "mismatched active display")
            for bad: Dictionary in [{feature + "_available": 1}, {feature + "_runtime": " "},
                    {feature + "_targets": null}, {feature + "_targets": {target: null}},
                    {feature + "_targets": {target: letter}}]:
                changed = context.duplicate(true)
                changed.merge(bad, true)
                menu.refresh_context(changed)
                _check(not menu._available() and query.supported.is_empty() and query.effective.is_empty(),
                        "partial report cannot resurrect feature-wide fallback")
            changed = context.duplicate(true)
            changed.erase(feature + "_targets")
            changed.erase(feature + "_supported")
            menu.refresh_context(changed)
            _check(not menu._available(), "absent preset list")
            changed[feature + "_supported"] = PackedStringArray()
            menu.refresh_context(changed)
            _check(menu._available() and menu._choices.is_empty(), "runtime default only")
            context[feature + "_effective"] = null
            context[feature + "_targets"][target] = PackedStringArray([other])
            menu.refresh_context(context)
            _check(menu._matches_live() and menu._result.requested == other
                    and menu._result.effective == "unconfirmed", "fresh Auto before new readback")
            _mouse(470, 226, true)
            menu.refresh_context(context.duplicate(true))
            _mouse(470, 226, false)
            _check(menu._draft[feature + "_manual"] and menu._value("letter") == other,
                    "unchanged polling preserves the click")
            menu.refresh_context(lost)
            menu.refresh_context(context)
            _check(menu._value("letter") == other and menu._result.effective == "unconfirmed",
                    "unsaved Manual survives loss and recovery")

func _fallback() -> void:
    var values := DEFAULTS.duplicate()
    values.mode = "sr"
    values.sr_manual = true
    values.sr_preferred = "Z"
    var context := _context()
    context.erase("sr_runtime")
    menu.show_dlss(values, context, _evaluate)
    _check(query.runtime.is_empty() and not menu._available() and query.effective.is_empty(),
            "a generic runtime cannot qualify a feature")
    context.sr_runtime = "one"
    context.active_manual = true
    context.active_preferred = "B"
    menu.refresh_context(context)
    _check(query.effective.is_empty(), "active Manual preference differs from saved Manual")
    context.active_preferred = "Z"
    menu.refresh_context(context)
    _check(query.runtime == "one" and menu._result.requested == "A" and menu._result.effective == "A"
            and menu._result.reason == "Unsupported preset" and menu._value("letter") == "Z (unavailable)"
            and menu._draft.sr_preferred == "Z", "fallback keeps unsupported preference separate")
    _click(470, 171)
    _check(menu._result.requested == "B" and query.effective.is_empty()
            and menu._result.effective == "unconfirmed", "edited target invalidates readback")
    menu._activate("apply")
    menu.save_failed("Save denied")
    _check(menu._saved == values and menu._draft.target != values.target
            and menu._result.effective == "unconfirmed" and menu._status() == "Save denied",
            "rejected draft cannot inherit old preset readback")
    saved.clear()
    _click(210, 281)
    _check(menu._value("letter") == "B" and values.sr_preferred == "Z", "reverse from missing letter")
    var changed := _context()
    changed.gpu = "replacement"
    changed.sr_available = false
    _mouse(470, 281, true)
    menu.refresh_context(changed)
    _mouse(470, 281, false)
    _check(query.gpu == "replacement" and query.output.y == 2160 and menu._draft.sr_preferred == "B"
            and menu._focus in menu._actions and "letter" not in menu._actions,
            "device change removes unsupported controls without losing draft")
    menu.refresh_context(context)
    _check(menu._value("letter") == "B" and menu._result.effective == "unconfirmed"
            and query.gpu == "synthetic", "restored capability keeps unsaved preset unconfirmed")
    _key(KEY_ESCAPE)
    _check(cancelled == 1 and saved.is_empty(), "Escape discards edits")
    context.sr_available = false
    menu.show_dlss(values, context, _evaluate)
    await process_frame
    _check(menu._draft == values and not menu._available() and query.supported.is_empty()
            and query.effective.is_empty() and "letter" not in menu._actions, "unavailable ignores stale capabilities")
    _click(470, 226)
    _check("model" not in menu._actions and menu._focus in menu._actions
            and menu._draft.sr_preferred == "Z", "return to Auto without support")
    _click(470, 116)
    _check(menu._available() and menu._result.requested == "C", "RR availability independent")
    menu.show_dlss(values, {}, Callable(), "No runtime.")
    await process_frame
    _check(not menu._available() and menu._status() == "No runtime."
            and "letter" not in menu._actions, "missing policy and unavailable runtime")
    _click(650, 442)
    _check(cancelled == 2 and saved.is_empty(), "pointer cancel")

func _pointer() -> void:
    menu.show_dlss(DEFAULTS, _context(), _evaluate)
    _mouse(210, 116, true)
    _mouse(470, 116, false)
    _check(menu._draft == DEFAULTS, "drag between arrows cancels")
    _click(210, 116)
    _click(300, 171, false, MOUSE_BUTTON_WHEEL_UP)
    _click(300, 226)
    _click(300, 281, false, MOUSE_BUTTON_WHEEL_DOWN)
    await process_frame
    _check(menu._draft.mode == "rr" and menu._draft.target == "4k" and menu._draft.rr_preferred == "C",
            "mouse arrows and wheel")
    for row in Menu.ROWS:
        _check(ThemeDB.fallback_font.get_string_size(Menu.TITLES[row], HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x <= 124,
                "title fits " + row)
        _check(menu._bold.get_string_size(menu._value(row), HORIZONTAL_ALIGNMENT_LEFT, -1, 17).x <= 220,
                "value fits " + row)
    _click(820, 442, true)
    _mouse(820, 442, true)
    menu.show_dlss(DEFAULTS, _context(), _evaluate)
    _mouse(820, 442, false)
    _check(saved.is_empty(), "double click or stale release cannot accept")
    viewport.size = Vector2i(1600, 720)
    await process_frame
    _click(120, 155)
    _check(menu._draft == DEFAULTS, "letterbox margin")
    _click(787, 155)
    _click(787, 301)
    _click(787, 375)
    _click(1260, 590)
    _check(saved.size() == 1 and saved[0].sr_preferred == "B" and saved[0].mode == "sr",
            "scaled controls and Apply")
    menu.show_dlss(DEFAULTS, _context(), _evaluate)
    menu.hide()
    _key(KEY_ESCAPE)
    _click(1260, 590)
    _check(saved.size() == 1 and cancelled == 2, "hidden menu ignores input")

func _resize_probes() -> void:
    var dst := Vector2i(2560, 1440)
    var start := Menu.INPUT
    var ceiling := Vector2i(1357, 763)
    var floor_size := Vector2i(1024, 576)
    var seen: Array[Vector2i] = []
    var probe := func(size: Vector2i) -> PackedInt32Array:
        seen.append(size)
        return PackedInt32Array([1024, 576, 1280, 720, 2560, 1440])
    _check(Menu.resize_levels(start, dst, start, ceiling, probe) == [start, ceiling]
            and seen == [ceiling], "narrow non-grid range")
    seen.clear()
    _check(Menu.resize_levels(start, dst, floor_size, start, probe) == [floor_size, Vector2i(1152, 648), start]
            and seen.size() == 2, "sub-50 percent only with exact probes")
    seen.clear()
    _check(Menu.resize_levels(start, Vector2i(3840, 2160), start, start, probe) == [start]
            and Menu.resize_levels(dst, dst, start, dst, probe) == [dst]
            and seen.is_empty(), "fixed 4K and native bypass probes")
    var sizes := Menu.resize_levels(start, dst, start, dst, probe)
    _check(sizes.size() == 11 and sizes.back() == Vector2i(2534, 1426)
            and dst not in sizes and seen.size() == 10, "subnative ceiling and unique queries")
    var limits := {"scale_floor": 60, "scale_ceiling": 80}
    _check(Menu.bounded_levels(limits, sizes, start, dst) == sizes.slice(0, 7),
            "a 50 percent start keeps the approved 55 percent step below the old floor")
    _check(Menu.bounded_levels(limits, sizes, sizes[9], dst) == sizes.slice(2, 10),
            "a 95 percent start keeps the 85 and 90 percent steps above the old ceiling")
    _check(Menu.bounded_levels(limits, sizes, sizes[5], dst) == sizes.slice(2, 7),
            "the original range returns when the start moves back inside")
    _check(Menu.bounded_levels(limits, [start, sizes[2], dst], start, dst) == [start, sizes[2]],
            "a wider range never invents missing steps or enables DLAA")
    for reply in [null, PackedInt32Array(), PackedInt32Array([1280, 720, 1280, 720, 1280, 720]),
            PackedInt32Array([1024, 576, 2561, 1440, 2560, 1440])]:
        var reject := func(_size: Vector2i) -> Variant: return reply
        _check(Menu.resize_levels(start, dst, start, ceiling, reject) == [start],
                "missing or contradictory approval retains fixed mode")

func _adaptive_limits() -> void:
    var values := Menu.upgrade(DEFAULTS)
    values.mode = "sr"
    values.upscale = true
    values.target = "1440p"
    values.target_fps = 90
    values.quality = "custom"
    values.percent = 64
    var c := _context()
    var start := Vector2i(1638, 922)
    var steps := [Menu.INPUT, Vector2i(1408, 792), start, Vector2i(1920, 1080), Vector2i(2304, 1296)]
    c.adaptive_levels = steps
    c.adaptive_pair = Vector4i(start.x, start.y, 2560, 1440)
    c.adaptive_quality = "custom"
    menu.show_dlss(values, c, _evaluate)
    _check(not menu.adaptive_available() and "scale_ceiling" not in menu.options(),
            "a level list cannot authorize an unavailable starting profile")
    var entry := {"minimum": Menu.INPUT, "optimal": start, "maximum": Vector2i(2560, 1440),
            "presets": PackedStringArray()}
    var at_limit := values.duplicate()
    at_limit.percent = 50
    var limit_pair := Vector4i(1280, 720, 2560, 1440)
    var limit_context := c.duplicate(true)
    limit_context.sr_profiles = {"custom": {limit_pair: entry}}
    menu.show_dlss(at_limit, limit_context, _evaluate)
    menu.adjust("percent", -1)
    _check(menu._draft.percent == 50 and menu._available(), "stop at the active Custom minimum")
    entry.minimum = Vector2i(1024, 576)
    menu.show_dlss(at_limit, limit_context, _evaluate)
    _check(menu.custom_minimum() == 40, "the current profile determines the floor")
    entry.minimum = Menu.INPUT
    var native := at_limit.duplicate()
    native.percent = 100
    var dst := Vector2i(2560, 1440)
    limit_context.sr_profiles.custom[Vector4i(2560, 1440, 2560, 1440)] = {
            "minimum": dst, "optimal": dst, "maximum": dst, "presets": PackedStringArray()}
    menu.show_dlss(native, limit_context, _evaluate)
    menu.adjust("percent", -1)
    _check(menu._draft.percent == 99, "DLAA bounds cannot trap Custom at 100 percent")
    menu.show_dlss(values, c, _evaluate)
    c.sr_profiles = {"custom": {c.adaptive_pair: entry}}
    menu.refresh_context(c)
    _check(menu._active_levels() == steps and "scale_floor" in menu.options()
            and "scale_ceiling" in menu.options(), "full supported range")
    menu.adjust("scale_floor", 1)
    menu.adjust("scale_ceiling", -1)
    _check(menu._active_levels() == steps.slice(1,4) and menu.option_text("scale_floor") == "55% (792p)"
            and menu.option_text("scale_ceiling") == "75% (1080p)", "limits select approved sizes")
    _check("pauses" in menu.target_help(2), "very low limits cannot keep camera continuity")
    _check("60 FPS" in menu.target_help(60) and "60 FPS" not in menu.target_help(120), "frame cap conflict")
    var stored := menu._draft.duplicate()
    var profile := preload("res://profile.gd")
    _check(profile.valid_dlss(stored), "store bounded size preferences")
    menu.raster_route = true
    _check(menu.adaptive_available() and "scale_floor" in menu.options()
            and "scale_ceiling" in menu.options() and menu._active_levels() == steps.slice(1,4),
            "raster SR respects the same approved profile and player bounds")
    menu.raster_route = false
    var thirty := stored.duplicate()
    thirty.target_fps = 30
    entry.maximum = Vector2i(1792, 1008)
    menu.show_dlss(thirty, c, _evaluate)
    _check(menu._active_levels() == [steps[1], start] and menu._draft.scale_ceiling == 75
            and menu.option_text("scale_ceiling") == "64% (922p)", "keep the requested bound within the active lease")
    entry.maximum = Vector2i(2560, 1440)
    menu.refresh_context(c)
    _check(menu._active_levels() == steps.slice(1, 4)
            and menu.option_text("scale_ceiling") == "75% (1080p)", "restore 75 percent on a capable lease")
    var changed_output := c.duplicate(true)
    var next_start := Vector2i(2458, 1382)
    var next_steps := [Vector2i(1920, 1080), Vector2i(2304, 1296), next_start,
            Vector2i(2688, 1512), Vector2i(3072, 1728)]
    changed_output.adaptive_pair = Vector4i(next_start.x, next_start.y, 3840, 2160)
    changed_output.adaptive_levels = next_steps
    var next_entry := {"minimum": next_steps[0], "optimal": next_start, "maximum": next_steps[4],
            "presets": PackedStringArray()}
    changed_output.sr_profiles = {"custom": {changed_output.adaptive_pair: next_entry}}
    for clipped in [false, true]:
        if clipped:
            next_entry.minimum = next_steps[1]
            next_entry.maximum = next_steps[3]
        for direction in [-1, 1]:
            menu.show_dlss(stored, c, _evaluate)
            menu.adjust("output", 1)
            _check(not menu.adaptive_available(), "wait for the new output's levels")
            menu.refresh_context(changed_output)
            _check(menu._active_levels() == next_steps.slice(1, 4) and menu._draft.scale_floor == 55
                    and menu._draft.scale_ceiling == 75, "preview the new bounds without editing preferences")
            menu.adjust("scale_floor", direction)
            menu.adjust("scale_ceiling", -direction)
            _check(menu._draft.get("scale_floor", 0) == (64 if direction > 0 else 0)
                    and menu._draft.get("scale_ceiling", 0) == (64 if direction > 0 else 0),
                    "step from the displayed bounds after an output change")
    menu.show_dlss(stored, c, _evaluate)
    for bad in [32, 75.5, 76, 101, "55"]:
        var changed := stored.duplicate()
        changed.scale_floor = bad
        _check(not profile.valid_dlss(changed), "reject malformed or inverted range")
    menu.adjust("scale_floor", 1)
    menu.adjust("scale_ceiling", -1)
    _check(not menu.adaptive_available() and "fixed" in menu.option_text("target_fps")
            and menu._active_levels() == [start], "single-level range stays fixed")
    menu.adjust("reconstruction", 1)
    _check("scale_floor" not in menu.options() and not menu.adaptive_available(), "no dynamic RR")
    menu.adjust("reconstruction", 1)
    menu.adjust("scale_floor", 1)
    menu.adjust("scale_ceiling", -1)
    _check(menu._draft == values, "return both bounds to Auto")
    _check(Menu.bounded_levels(stored, [Menu.INPUT], start, menu.output_pixels()).is_empty(),
            "cannot invent an unapproved starting level")
    c.erase("sr_profiles")
    values.quality = "performance"
    c.adaptive_pair = Vector4i(1280, 720, 2560, 1440)
    c.adaptive_quality = "performance"
    c.adaptive_levels = [Menu.INPUT, Vector2i(2560, 1440)]
    menu.show_dlss(values, c, _evaluate)
    _check(not menu.adaptive_available() and "scale_floor" not in menu.options(), "exclude DLAA endpoint")
    c.sr_profiles = {"performance": {c.adaptive_pair: {"minimum": Menu.INPUT, "optimal": Menu.INPUT,
            "maximum": Vector2i(1292, 727), "presets": PackedStringArray()}}}
    menu.refresh_context(c)
    _check(not menu.fixed_sr_input() and not menu.adaptive_available()
            and "No adjustable range" in menu.target_help(), "distinct bounds with only one verified size")
    c.erase("sr_profiles")
    c.adaptive_levels = [Menu.INPUT, Vector2i(1920, 1080)]
    menu.refresh_context(c)
    _check(menu.adaptive_available(), "fresh performance levels")
    values.quality = "ultra_performance"
    values.target = "4k"
    menu.show_dlss(values, c, _evaluate)
    _check(menu.input_pixels() == Menu.INPUT and not menu.adaptive_available()
            and "scale_floor" not in menu.options(), "stale levels at identical input")
    menu.show_dlss(DEFAULTS, _context(), _evaluate)

func _effect_banks() -> void:
    var profile := preload("res://profile.gd")
    var current := Menu.upgrade(DEFAULTS)
    current.reflection_rt = false
    current.shadow_samples = 4
    current.gi_rt = false
    current.gi_depth = 2
    current.dynamic_rt = false
    current.dynamic_samples = 2
    current.emissive_rt = false
    current.emissive_samples = 4
    current.direct_rt = false
    current.direct_samples = 2
    var fields := ["reflection_rt", "reflection_depth", "shadow_rt", "shadow_samples",
            "gi_rt", "gi_depth", "dynamic_rt", "dynamic_samples", "emissive_rt", "emissive_samples",
            "direct_rt", "direct_samples"]
    for mask in (1 << fields.size()):
        var bank := current.duplicate()
        for i in fields.size():
            if not (mask & (1 << i)): bank.erase(fields[i])
        var valid := mask in [0, 15, 63, 255, 1023, 4095]
        var original := bank.duplicate()
        var upgraded := Menu.upgrade(bank)
        _check(profile.valid_dlss(bank) == valid and profile.valid_dlss(upgraded) == valid,
                "effects field mask %d" % mask)
        _check(bank == original, "upgrade leaves source bank unchanged %d" % mask)
        if valid:
            for field in fields:
                _check(upgraded.get(field) == original.get(field, profile.RT_DEFAULTS[field]),
                        "saved choice or default for %s in mask %d" % [field, mask])
        else:
            _check(upgraded == bank, "incomplete effects stay invalid %d" % mask)

func _launch_plans() -> void:
    var dst := Vector2i(2560, 1440)
    var pair := Vector4i(1280, 720, 2560, 1440)
    var v := Menu.upgrade(DEFAULTS)
    v.mode = "rr"
    v.upscale = true
    v.sr_manual = true
    v.sr_preferred = "K"
    v.rr_manual = true
    v.rr_preferred = "D"
    v.target_fps = 90
    v.scale_floor = 50
    v.scale_ceiling = 75
    v.samples = 4
    v.bounces = 2
    v.gi_rt = false
    v.gi_depth = 1
    v.dynamic_rt = false
    v.dynamic_samples = 4
    v.emissive_rt = true
    v.emissive_samples = 2
    v.direct_rt = false
    v.direct_samples = 4
    v.trace = "output"
    var c := _context()
    c.gpu = "NVIDIA GeForce RTX 4090"
    c.sr_runtime = preload("res://dlss_model.gd").RUNTIME
    c.rr_runtime = c.sr_runtime
    c.adaptive_pair = pair
    c.adaptive_quality = "performance"
    c.adaptive_levels = [Menu.INPUT, Vector2i(1536, 864), Vector2i(1920, 1080), Vector2i(2304, 1296)]
    var plan := Menu.launch_plan(v, dst, "path", false, c)
    _check(plan.requested == "rr" and plan.supported.is_empty() and plan.settings == v,
            "legacy support and readback cannot authorize a launch")
    c.sr_profiles = {"performance": {pair: {"minimum": Menu.INPUT, "optimal": Menu.INPUT,
            "maximum": dst, "presets": PackedStringArray(["K", "M"])}}}
    _check(Menu.launch_plan(v, dst, "path", false, c).supported.is_empty(),
            "a supported SR profile cannot authorize RR")
    c.rr_profiles = {"performance": {pair: {"minimum": Menu.INPUT, "optimal": Menu.INPUT,
            "maximum": dst, "presets": PackedStringArray(["D", "F"])}}}
    plan = Menu.launch_plan(v, dst, "path", false, c)
    _check(plan.supported.feature == "rr" and plan.supported.preset == "D"
            and plan.supported.target_fps == 0 and plan.supported.levels == [Menu.INPUT]
            and plan.settings == v, "RR retains effects and dormant SR settings without enabling resizing")
    plan = Menu.launch_plan(v, dst, "path", true, c)
    _check(plan.requested == "off" and plan.raw_path and plan.supported.is_empty()
            and plan.settings == v and plan.trace_limit == Menu.OUTPUTS["4k"],
            "raw bypass keeps the native limit and preserves the RR bank")
    var sr := v.duplicate()
    sr.mode = "sr"
    var saved_size := menu.auto_size
    menu.auto_size = dst
    for maximum: Vector2i in [dst + Vector2i.RIGHT, dst + Vector2i.DOWN]:
        var invalid := c.duplicate(true)
        invalid.sr_profiles.performance[pair].maximum = maximum
        menu.show_dlss(sr, invalid, _evaluate)
        _check(not menu._available() and not menu.adaptive_available() and "scale_floor" not in menu.options()
                and Menu.launch_plan(sr, dst, "path", false, invalid).supported.is_empty(),
                "menu and launch reject a profile exceeding either output dimension")
    menu.show_dlss(sr, c, _evaluate)
    _check(menu._available() and menu.adaptive_available(), "output-sized maximum remains valid")
    menu.auto_size = saved_size
    menu.show_dlss(DEFAULTS, _context(), _evaluate)
    var live := c.duplicate(true)
    live.query_profiles = func(feature: String, quality: String, inputs: Array[Vector2i],
            output: Vector2i, adaptive: bool) -> Dictionary:
        if feature == "sr" and quality == "performance" and inputs == [Menu.INPUT] and output == dst and adaptive:
            return c
        return {}
    _check(Menu.launch_plan(sr, dst, "path", false, live).supported.target_fps == 90
            and Menu.launch_plan(v, dst, "path", false, live).supported.is_empty(),
            "a live query replaces stale profiles separately for each feature")
    live.sr_runtime = "older"
    var updated := Menu._query(live, sr, dst)
    _check(not updated.has("sr_effective") and not updated.has("active_feature")
            and live.has("sr_effective"), "a runtime change invalidates previous model readback")
    live.query_profiles = Callable()
    _check(Menu.launch_plan(sr, dst, "path", false, live).supported.is_empty()
            and c.sr_available, "an expired query cannot reuse cached approvals")
    sr.output_percent = 200
    var raw := Menu.launch_plan(sr, dst, "path", true, c)
    _check(raw.output == Vector2i(5120, 2880) and raw.trace_limit == Menu.OUTPUTS["4k"]
            and raw.supported.is_empty() and raw.requested == "off" and raw.settings == sr
            and Menu.launch_plan(sr, dst, "path", false, c).trace_limit == Menu.INPUT,
            "raw respects the scene limit above 4K while SR keeps its safe fallback")
    plan = Menu.launch_plan(v, dst, "faithful", false, c)
    _check(plan.requested == "sr" and plan.supported.is_empty(), "raster needs camera transport")
    plan = Menu.launch_plan(v, dst, "faithful", false, c, true)
    _check(plan.supported.feature == "sr" and plan.supported.preset == "K"
            and plan.supported.target_fps == 90 and plan.supported.levels == c.adaptive_levels.slice(0, 3)
            and plan.settings == v, "raster uses bounded SR without replacing RR preferences")
    v.upscale = false
    c.rr_profiles.dlaa = {Vector4i(2560, 1440, 2560, 1440): {"minimum": dst,
            "optimal": dst, "maximum": dst, "presets": PackedStringArray()}}
    var native_rr := Menu.launch_plan(v, dst, "path", false, c)
    _check(native_rr.quality == "dlaa" and native_rr.supported.input == dst
            and native_rr.supported.target_fps == 0
            and Menu.launch_plan(v, dst, "rt", false, c, true).requested == "off",
            "native RR stays full resolution and cannot enable raster scaling")
    v.upscale = true
    v.mode = "sr"
    var fixed := v.duplicate()
    fixed.target_fps = 0
    fixed.sr_manual = false
    var manual_off := Menu.launch_plan(fixed, dst, "path", false, c)
    _check(manual_off.supported.target_fps == 0 and manual_off.supported.levels == [Menu.INPUT]
            and manual_off.supported.preset == "M", "Auto and fixed scaling ignore dormant preferences")
    for bad: Dictionary in [{"sr_available": 1}, {"sr_runtime": " "}, {"sr_profiles": null}]:
        _check(Menu.launch_plan(v, dst, "path", false, c.merged(bad, true)).supported.is_empty(),
                "invalid current support cannot borrow old readback")
    c.adaptive_levels.clear()
    _check(plan.settings.mode == "rr" and plan.supported.levels.size() == 3,
            "launch snapshot does not alias bank or runtime arrays")
    for levels in [[Menu.INPUT, null], [Menu.INPUT, Menu.INPUT], [Menu.INPUT, Vector2i(1500, 900)]]:
        c.adaptive_levels = levels
        plan = Menu.launch_plan(v, dst, "path", false, c)
        _check(plan.supported.levels == [Menu.INPUT] and plan.supported.target_fps == 0,
                "malformed adaptive evidence preserves fixed SR")
    c.adaptive_levels = [Menu.INPUT, Vector2i(1536, 864)]
    v.quality = "custom"
    _check(Menu.launch_plan(v, dst, "path", false, c).supported.is_empty(),
            "a 50 percent Custom request cannot borrow Performance support")
    c.sr_profiles.custom = c.sr_profiles.performance
    plan = Menu.launch_plan(v, dst, "path", false, c)
    _check(plan.supported.feature == "sr" and plan.supported.target_fps == 0,
            "identical sizes do not transfer the adaptive approval to Custom")
    v.quality = "ultra_performance"
    var uhd := Vector2i(3840, 2160)
    c.sr_profiles.ultra_performance = {Vector4i(1280, 720, 3840, 2160): {
            "minimum": Menu.INPUT, "optimal": Menu.INPUT, "maximum": Menu.INPUT,
            "presets": PackedStringArray(["L"])}}
    plan = Menu.launch_plan(v, uhd, "path", false, c)
    _check(plan.output == uhd and plan.supported.preset == "L" and plan.settings.sr_preferred == "K"
            and plan.supported.target_fps == 0, "4K fixed profile rechecks Manual without overwriting it")
    c.sr_profiles.ultra_performance[Vector4i(854, 480, 2560, 1440)] = {
            "minimum": Vector2i(854, 480), "optimal": Vector2i(854, 480),
            "maximum": dst, "presets": PackedStringArray()}
    plan = Menu.launch_plan(v, dst, "path", false, c)
    _check(plan.requested_input == Vector2i(853, 480) and plan.supported.input == Vector2i(854, 480)
            and plan.supported.preset.is_empty(), "only the explicitly approved rounded pair can launch")
    for feature: String in ["sr", "rr"]:
        var settings := v.duplicate()
        settings.mode = feature
        var letter: String = settings[feature + "_preferred"]
        for size: Vector2i in [Vector2i(853, 480), Vector2i(854, 480)]:
            var grid := Vector4i(size.x, size.y, dst.x, dst.y)
            c[feature + "_profiles"].ultra_performance = {grid: {"minimum": size, "optimal": size,
                    "maximum": size, "presets": PackedStringArray([letter])}}
            settings[feature + "_manual"] = true
            plan = Menu.launch_plan(settings, dst, "path", false, c)
            _check(plan.supported.input == size and plan.supported.preset == letter,
                    "approved 480p Manual request for " + feature)
            settings[feature + "_manual"] = false
            plan = Menu.launch_plan(settings, dst, "path", false, c)
            _check(plan.supported.preset.is_empty() and plan.settings[feature + "_preferred"] == letter,
                    "480p Auto keeps the saved " + feature + " letter dormant")
    v.mode = "off"
    v.upscale = false
    v.output_percent = 150
    plan = Menu.launch_plan(v, dst, "path", false)
    _check(plan.output == uhd and plan.trace_limit == uhd and plan.settings == v
            and plan.supported.is_empty(), "native supersampling needs no provider")
    _check(Menu.launch_plan({}, dst, "path", false).is_empty()
            and Menu.launch_plan(v, Vector2i.ZERO, "path", false).is_empty(), "reject an invalid launch")

func _run() -> void:
    viewport.size = Vector2i(960, 540)
    viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
    root.add_child(viewport)
    viewport.add_child(menu)
    menu.apply.connect(func(values: Dictionary) -> void: saved.append(values))
    menu.back.connect(func() -> void: cancelled += 1)
    menu.show_dlss(DEFAULTS, _context(), _evaluate)
    await process_frame
    await process_frame
    _keyboard()
    _scales()
    _profiles()
    _bounds_check()
    _rounding()
    _resize_probes()
    _adaptive_limits()
    _effect_banks()
    _launch_plans()
    _recovery()
    await _fallback()
    await _pointer()
    viewport.queue_free()
    await process_frame
    if not failed: print("QR_DLSS_PAGE_OK")
    quit(1 if failed else 0)
