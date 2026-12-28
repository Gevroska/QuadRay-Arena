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
    await _fallback()
    await _pointer()
    viewport.queue_free()
    await process_frame
    if not failed: print("QR_DLSS_PAGE_OK")
    quit(1 if failed else 0)
