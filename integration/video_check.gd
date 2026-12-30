# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# Synthetic screens and viewport input only. Never change the host display.
const Video := preload("res://video.gd")
const Display := preload("res://display.gd")
const SCREENS := [
    {"size": Vector2i(1024, 600), "usable": Vector2i(832, 514), "hz": 60, "primary": false},
    {"size": Vector2i(1920, 1080), "usable": Vector2i(1920, 1040), "hz": 144, "primary": true},
]
var viewport := SubViewport.new()
var menu := Video.new()
var previews: Array[Dictionary] = []
var decisions: Array[String] = []
var failed := false

func _initialize() -> void:
    _run.call_deferred()

func _check(condition: bool, label: String) -> void:
    if not condition:
        failed = true
        push_error("Video check failed: " + label)

func _key(code: Key, shift := false, echo := false, unicode := 0) -> void:
    for down in [true, false]:
        var event := InputEventKey.new()
        event.keycode = code
        event.unicode = unicode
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

func _hover(point: Vector2, delta: Vector2) -> void:
    var motion := InputEventMouseMotion.new()
    motion.position = point
    motion.global_position = point
    motion.relative = delta
    viewport.push_input(motion, true)

func _click(x: int, y: int, double := false) -> void:
    _mouse(x, y, true, double)
    _mouse(x, y, false)

func _welcome() -> void:
    menu.show_video(Display.DEFAULTS, SCREENS, "", true)
    await process_frame
    _check(menu._scene_size() == "1920 × 1080", "scene target follows the primary monitor")
    _check("STEP 3 OF 3" in menu._heading() and menu._button_title("cancel") == "Back to Setup"
            and "Keep" in menu._status(), "welcome video step and save action")
    _check("unsaved" in Video.WELCOME_HINT and "input" in Video.WELCOME_HINT
            and ThemeDB.fallback_font.get_string_size(Video.WELCOME_HINT,
                    HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x <= 856, "welcome guidance fits")
    _click(536, 336)
    _check(menu._draft.sync != Display.DEFAULTS.sync, "welcome edit is local")
    _key(KEY_ESCAPE)
    _check(decisions == ["back"] and previews.is_empty(), "escape leaves edits unsubmitted")
    decisions.clear()
    menu.show_video(Display.DEFAULTS, SCREENS, "", true)
    _check(menu._draft == Display.DEFAULTS, "reopen discards unsaved edits")
    for action in ["revert", "keep"]:
        _click(825, 441)
        _check(previews == [Display.DEFAULTS], "welcome preview")
        previews.clear()
        menu.show_confirmation_page(15)
        _check(menu._focus == "revert" and menu._actions == ["revert", "keep"], "safe welcome default")
        if action == "revert": _key(KEY_ESCAPE)
        else: _click(600, 330)
        _check(decisions == [action], "single welcome decision")
        decisions.clear()
        var reply := "Video settings saved." if action == "keep" else "Restored the previous display settings."
        menu.show_video(Display.DEFAULTS, SCREENS, reply, true)
        _check(not menu.is_confirming() and menu._status() == reply
                and menu._button_title("cancel") == "Back to Setup", "host reply keeps welcome navigation")
    _click(660, 441)
    _check(decisions == ["back"] and previews.is_empty(), "return to Setup by pointer")
    decisions.clear()
    menu.show_video({}, [], "Display unavailable.", true)
    _check(menu._scene_size() == "Unavailable", "no forecast for an unknown monitor")
    _key(KEY_ENTER)
    _check(decisions == ["back"] and previews.is_empty(), "unavailable display can return to Setup")
    decisions.clear()

func _reflex() -> void:
    menu.show_video(Display.DEFAULTS, SCREENS)
    _check("reflex" not in menu._rows, "no Reflex without embedded host")
    menu.reflex_available = true
    menu.show_video(Display.DEFAULTS, SCREENS)
    _check(menu._value("reflex") == "Off" and "reflex" in menu._actions, "Reflex default")
    menu._scroll_rows(1)
    _click(536, 336)
    _check(menu.reflex_requested and "Classic" in menu._status()
            and menu._draft == Display.DEFAULTS, "Reflex is independent of sync and cap")
    menu.show_video(Display.DEFAULTS, SCREENS)
    _check(menu._value("reflex") == "On", "request survives reopening Video")
    menu._scroll_rows(1)
    _click(536, 336)
    _check(not menu.reflex_requested, "Reflex off")
    menu.reflex_available = false

func _debug_path() -> void:
    menu.show_video(Display.DEFAULTS, SCREENS)
    _check(not menu.raw_path and menu._button_title("raw_path").ends_with("Off"), "debug default")
    _click(747, 224)
    _check(menu.raw_path and "denoising" in menu._status() and menu._draft == Display.DEFAULTS
            and not menu._pending and previews.is_empty(), "raw bypass without display edits")
    _key(KEY_ESCAPE)
    _check(decisions == ["back"], "leave debug setup")
    decisions.clear()
    menu.show_video(Display.DEFAULTS, SCREENS)
    _check(menu.raw_path and menu._button_title("raw_path").ends_with("On"), "session diagnostic")
    for i in menu._actions.find("raw_path"): _key(KEY_TAB)
    _key(KEY_ENTER)
    _check(not menu.raw_path and menu._focus == "raw_path" and previews.is_empty(), "keyboard restore")

func _shadow_focus() -> void:
    var page := Video.Graphics.new()
    var prefs := preload("res://profile.gd").DLSS_DEFAULTS
    page.show_dlss(page.upgrade(prefs), {}, preload("res://dlss_model.gd").evaluate)
    menu.graphics = page
    menu.path_supported = true
    menu.renderer_choice = "path"
    menu.show_video(Display.DEFAULTS, SCREENS)
    menu._layout("rt_effects")
    _key(KEY_ENTER)
    menu._layout("monitor")
    for i in menu._actions.size():
        if menu._focus == "shadow_rt": break
        _key(KEY_TAB)
    _check(menu._focus == "shadow_rt", "Tab reaches the shadow switch")
    var offset := menu._offset
    _key(KEY_TAB)
    _check(menu._focus == "shadow_samples" and menu._offset == offset + 1,
            "Tab scrolls to shadow samples")
    var point := menu._bounds.shadow_rt.get_center()
    _hover(point, Vector2.ZERO)
    _check(menu._focus == "shadow_samples", "stationary pointer preserves keyboard focus")
    _key(KEY_RIGHT)
    _check(page._draft.shadow_rt and page._draft.shadow_samples == 2, "Right adjusts shadow samples")
    point.x += 16
    _hover(point, Vector2(16, 0))
    _check(menu._focus == "shadow_rt", "moving the pointer restores hover focus")
    _key(KEY_TAB)
    _click(roundi(point.x), roundi(point.y))
    _check(not page._draft.shadow_rt and page._draft.shadow_samples == 2,
            "click toggles shadows under the pointer and preserves the sample count")
    menu.graphics = null
    menu.renderer_choice = "faithful"
    menu.path_supported = false
    page.free()

func _render_options() -> void:
    var page := Video.Graphics.new()
    var prefs := preload("res://profile.gd").DLSS_DEFAULTS
    page.show_dlss(page.upgrade(prefs), {}, preload("res://dlss_model.gd").evaluate)
    menu.graphics = page
    menu.path_supported = true
    menu.show_video(Display.DEFAULTS, SCREENS)
    _mouse(240, 171, true, false, MOUSE_BUTTON_WHEEL_DOWN)
    _check(menu._offset == 1 and menu._draft == Display.DEFAULTS, "scroll without changes")
    menu._layout("fps")
    _check("Shift + wheel" in menu._status() and not menu._show_graphics(), "scrolled FPS help")
    _check(menu._button_title("defaults") == "Display defaults", "reset scope")
    _key(KEY_PAGEUP)
    _click(302, 441)
    _check(menu._offset > 0 and menu._focus == "renderer", "jump to inline graphics")
    _check(menu._value("output") == "Match display" and menu._value("output_scale") == "100%"
            and page.output_pixels() == Vector2i(1920,1080), "match display on first launch")
    menu._layout("output_scale")
    var track := menu._track(menu._bounds.output_scale)
    var y := roundi(track.get_center().y)
    var x := roundi(track.position.x)
    _mouse(x, y, true)
    _check(page.output_percent() == 50 and page.output_pixels() == Vector2i(960, 540), "scale minimum")
    var drag := InputEventMouseMotion.new()
    drag.position = Vector2(x + 80, y)
    drag.global_position = drag.position
    drag.button_mask = MOUSE_BUTTON_MASK_LEFT
    viewport.push_input(drag, true)
    _check(page.output_percent() == 125 and page.output_pixels() == Vector2i(2400,1350)
            and "2400" in menu._status() and menu._value("output") == "Custom", "live output preview")
    _mouse(x + 185, y, false)
    _check(page.output_percent() == 200 and page.output_pixels() == Vector2i(3840,2160)
            and menu._held.is_empty(), "release beyond slider")
    _key(KEY_LEFT)
    _check(page.output_percent() == 199 and page.output_pixels() == Vector2i(3824,2151), "step and round")
    _key(KEY_RIGHT)
    _key(KEY_RIGHT)
    _check(page.output_percent() == 200 and page._draft.percent == 50
            and page.output_size(page._draft, Vector2i(2560,1440)) == Vector2i(5120,2880)
            and page.output_size(page._draft, Vector2i(3840,2160)) == Vector2i(7680,4320),
            "output scale independent of DLSS and display")
    _check(preload("res://profile.gd").valid_dlss(page._draft), "valid supersampling")
    for bad_value in [49, 201, 88.5, "100"]:
        var bad := page._draft.duplicate()
        bad.output_percent = bad_value
        _check(not preload("res://profile.gd").valid_dlss(bad), "invalid output scale")
    menu._change("output", 1)
    _check(menu._value("output") == "Match display" and not page._draft.has("output_percent"),
            "reset scale in one action")
    menu._change("renderer", -1)
    menu._change("output", -1)
    _check(menu.renderer_choice == "path" and page.output_pixels() == Vector2i(3840, 2160)
            and page._draft.mode == "off", "independent output and path tracing")
    _check("trace" in menu._rows and page._draft.trace == "720p", "legacy trace budget")
    for limit in [1920, 2560, 3840]:
        menu._change("trace", 1)
        _check(page.trace_limit(page._draft).x == limit and menu._render_sizes().begins_with(str(limit))
                and preload("res://profile.gd").valid_dlss(page._draft), "native trace resolution")
    var bad_trace := page._draft.duplicate()
    bad_trace.trace = "8k"
    _check(not preload("res://profile.gd").valid_dlss(bad_trace), "reject invalid limit")
    var before_jump := page._draft.duplicate()
    _click(747, 36)
    _check(menu._focus == "upscale" and menu._bounds.upscale.has_area()
            and page._draft == before_jump and menu._draft == Display.DEFAULTS,
            "target shortcut shows disabled DLSS without enabling it or changing the cap")
    menu._change("upscale", 1)
    _check("target_fps" in menu._rows and page.option_text("target_fps") == "Off", "adaptive starts off")
    _click(747, 36)
    _check(menu._focus == "target_fps" and menu._bounds.target_fps.has_area()
            and menu._bounds.quality.has_area() and menu._bounds.upscale.has_area()
            and "unavailable" in page.target_help() and not page._draft.target_fps,
            "show the target with its prerequisites before changing the budget")
    menu._change("target_fps", 1)
    _check(page._draft.target_fps == 30 and "fixed" in page.option_text("target_fps"), "unknown range locks")
    var invalid_goal := page._draft.duplicate()
    invalid_goal.target_fps = 999
    _check(not preload("res://profile.gd").valid_dlss(invalid_goal), "reject invalid budget")
    menu._change("target_fps", -1)
    _check("trace" not in menu._rows and page.trace_limit(page._draft) == Video.Graphics.INPUT
            and page._draft.trace == "output", "separate provider fallback")
    menu._change("quality", 1)
    _check(page.input_pixels() == Vector2i(1280,720) and page._draft.mode == "sr", "4K 3x")
    var context := {"gpu": "NVIDIA GeForce RTX 4090", "sr_available": true,
            "sr_runtime": preload("res://dlss_model.gd").RUNTIME, "sr_supported": PackedStringArray(["L"]),
            "active_feature": "sr", "active_manual": false, "active_input": Video.Graphics.INPUT,
            "active_output": Vector2i(3840, 2160), "sr_effective": "L"}
    page.refresh_context(context)
    menu._layout("quality")
    _check("Auto scaling target FPS" in menu._scaling_help() and "Enable DLSS" not in menu._scaling_help(),
            "a working SR request already has DLSS enabled")
    _check(menu._render_status() == "Request L / active unconfirmed", "draft cannot claim a live preset")
    page.show_dlss(page._draft, context, preload("res://dlss_model.gd").evaluate)
    menu._layout("quality")
    _check(menu._render_status() == "Request L / active L", "matched readback confirms the preset")
    _check(menu._target_title().ends_with("Off") and "check the available" in page.target_help(),
            "an unqueried range is not reported as fixed")
    var locked := context.duplicate(true)
    locked.sr_profiles = {"ultra_performance": {Vector4i(1280,720,3840,2160): {
            "minimum": Video.Graphics.INPUT, "optimal": Video.Graphics.INPUT,
            "maximum": Video.Graphics.INPUT, "presets": PackedStringArray(["L"])}}}
    page.refresh_context(locked)
    _check("Fixed" in menu._target_title() and "fixed input" in page.target_help(),
            "a fixed SR profile is identified even with the target turned off")
    var fixed := page._draft.duplicate()
    var adaptive := fixed.duplicate()
    adaptive.target = "1440p"
    adaptive.quality = "performance"
    var supported := context.duplicate(true)
    supported.adaptive_pair = Vector4i(1280, 720, 2560, 1440)
    supported.adaptive_quality = "performance"
    supported.adaptive_levels = [Video.Graphics.INPUT, Vector2i(1408, 792), Vector2i(1536, 864)]
    page.show_dlss(adaptive, supported, preload("res://dlss_model.gd").evaluate)
    menu._layout("monitor")
    _click(747, 36)
    _check(menu._target_title().ends_with("Off") and menu._focus == "target_fps",
            "supported target shortcut starts on the budget")
    _key(KEY_RIGHT)
    _check(menu._target_title().ends_with("30") and menu._draft == Display.DEFAULTS
            and menu._bounds.scale_floor.has_area() and menu._bounds.scale_ceiling.has_area()
            and "864" in page.target_help(), "show the effective range without touching the cap")
    _key(KEY_LEFT)
    _check(page._draft == adaptive and "scale_floor" not in menu._actions,
            "restore fixed scaling with no change to the starting profile")
    menu.raster_supported = true
    menu._change("renderer", 1)
    for with_model in [true, false]:
        var raster := supported.duplicate(true)
        if not with_model: raster.sr_supported = PackedStringArray()
        page.show_dlss(adaptive, raster, preload("res://dlss_model.gd").evaluate)
        menu._layout("monitor")
        _click(747, 36)
        _key(KEY_RIGHT)
        _click(747, 36)
        var budget_y := roundi(menu._bounds.target_fps.get_center().y)
        _check(page._draft.target_fps == 30 and menu._bounds.scale_ceiling.has_area(),
                "raster shortcut exposes the adjustable range")
        _click(316, budget_y)
        var replacement := "quality" if with_model else "upscale"
        _check(menu._bounds[replacement].has_point(Vector2(316, budget_y)),
                "removing the bounds moves a different row under the pointer")
        _click(316, budget_y, true)
        _check(page._draft == adaptive, "double click cannot change the replacement row")
    menu._change("renderer", -1)
    menu.raster_supported = false
    page.show_dlss(fixed, context, preload("res://dlss_model.gd").evaluate)
    menu._layout("quality")
    page.refresh_context({})
    menu._change("reconstruction", 1)
    before_jump = page._draft.duplicate()
    _click(747, 36)
    _check(menu._focus == "reconstruction" and menu._bounds.reconstruction.has_area()
            and "Fixed (RR)" in menu._target_title() and page._draft == before_jump,
            "shortcut opens the RR dependency without changing the saved route")
    menu._change("upscale", 1)
    _check(page._draft.mode == "rr" and not page._draft.upscale and page.input_pixels() == page.output_pixels()
            and not page._available(), "native-size RR request has its own support check")
    menu._change("upscale", 1)
    menu._change("quality", 1)
    menu._change("percent", 1)
    var prior := page._draft.duplicate()
    var profile := preload("res://profile.gd")
    var legacy := prior.duplicate()
    for field in profile.RT_DEFAULTS:
        legacy.erase(field)
    _check(profile.valid_dlss(legacy) and page.upgrade(legacy) == prior, "legacy effect defaults")
    legacy.shadow_rt = false
    _check(not profile.valid_dlss(legacy) and not profile.valid_dlss(page.upgrade(legacy)),
            "incomplete effects are not upgraded")
    for pair in [["reflection_rt", 0], ["shadow_rt", "true"], ["reflection_depth", 0],
            ["reflection_depth", 5], ["shadow_samples", 3], ["gi_rt", 1],
            ["gi_depth", 0], ["gi_depth", 4], ["gi_depth", 2.5], ["gi_depth", true],
            ["dynamic_rt", 1], ["dynamic_samples", 0], ["dynamic_samples", 3],
            ["dynamic_samples", 2.5], ["dynamic_samples", true], ["emissive_rt", 1],
            ["emissive_rt", "false"], ["emissive_samples", 0], ["emissive_samples", 3],
            ["emissive_samples", 8], ["emissive_samples", 2.5], ["emissive_samples", true],
            ["direct_rt", 1], ["direct_rt", "false"], ["direct_samples", 0], ["direct_samples", 3],
            ["direct_samples", 8], ["direct_samples", 2.5], ["direct_samples", true]]:
        var malformed := prior.duplicate()
        malformed[pair[0]] = pair[1]
        _check(not profile.valid_dlss(malformed), "invalid " + str(pair[0]))
    menu._layout("rt_effects")
    _check("shadow_rt" not in menu._rows and "gi_rt" not in menu._rows
            and "dynamic_rt" not in menu._rows and "emissive_rt" not in menu._rows
            and "direct_rt" not in menu._rows and "direct_samples" not in menu._rows,
            "effects initially collapsed")
    _key(KEY_ENTER)
    _check(menu._rows.slice(-10) == ["shadow_samples", "gi_rt", "gi_depth",
            "dynamic_rt", "dynamic_samples", "emissive_rt", "emissive_samples",
            "direct_rt", "direct_samples", "rt_defaults"]
            and menu._value("gi_rt") == "On" and menu._value("gi_depth") == "3"
            and menu._value("dynamic_rt") == "On" and menu._value("dynamic_samples") == "1×"
            and menu._value("emissive_rt") == "On" and menu._value("emissive_samples") == "1×"
            and menu._value("direct_rt") == "On" and menu._value("direct_samples") == "1×",
            "dynamic, emissive and direct lighting defaults after GI")
    _key(KEY_DOWN)
    _key(KEY_DOWN)
    _key(KEY_RIGHT)
    _check(menu._focus == "reflection_depth" and page._draft.reflection_depth == 1, "reflection wrap")
    _key(KEY_UP)
    _key(KEY_ENTER)
    _check("reflection_depth" not in menu._rows and "shadow_samples" in menu._rows,
            "reflection toggle is independent")
    menu._change("shadow_samples", -1)
    menu._change("shadow_rt", 1)
    _key(KEY_DOWN)
    _key(KEY_DOWN)
    _key(KEY_RIGHT)
    _check(menu._focus == "gi_depth" and page._draft.gi_depth == 1
            and "1 time" in menu._gi_help(), "diffuse cap wraps independently")
    _key(KEY_RIGHT)
    _key(KEY_UP)
    _key(KEY_ENTER)
    _key(KEY_DOWN)
    _key(KEY_DOWN)
    _check(menu._focus == "dynamic_samples" and menu._bounds.dynamic_samples.has_area(),
            "scroll to dynamic light samples with reflections, shadows and GI off")
    for count in [2, 4, 1, 2]:
        _key(KEY_RIGHT)
        _check(page._draft.dynamic_samples == count and page._draft.shadow_samples == 4
                and page._draft.samples == prior.samples, "independent dynamic sample cycle")
    _key(KEY_UP)
    _key(KEY_ENTER)
    _key(KEY_DOWN)
    _key(KEY_DOWN)
    _check(menu._focus == "emissive_samples" and menu._bounds.emissive_samples.has_area(),
            "emissive samples stay reachable when dynamic lights and shadows are off")
    for count in [2, 4, 1]:
        _key(KEY_RIGHT)
        _check(page._draft.emissive_samples == count and page._draft.dynamic_samples == 2
                and page._draft.shadow_samples == 4 and page._draft.samples == prior.samples,
                "independent emissive sample cycle")
    _key(KEY_LEFT)
    _key(KEY_UP)
    _key(KEY_ENTER)
    _key(KEY_DOWN)
    _key(KEY_DOWN)
    _check(menu._focus == "direct_samples" and menu._bounds.direct_samples.has_area(),
            "direct samples stay reachable with all other effects off")
    for count in [2, 4, 1, 2]:
        _key(KEY_RIGHT)
        _check(page._draft.direct_samples == count and page._draft.emissive_samples == 4
                and page._draft.dynamic_samples == 2 and page._draft.shadow_samples == 4
                and page._draft.samples == prior.samples, "independent direct sample cycle")
    _key(KEY_UP)
    _key(KEY_ENTER)
    _key(KEY_DOWN)
    _check(menu._focus == "rt_defaults" and menu._bounds.rt_defaults.has_area(),
            "reset stays reachable with all effects off")
    _key(KEY_LEFT)
    _check(menu._focus == "direct_rt" and menu._value("direct_rt") == "Off",
            "left leaves reset without activating it")
    var mixed := menu.graphics_to_save()
    _check("shadow_samples" not in menu._rows and not mixed.shadow_rt and mixed.shadow_samples == 4
            and "gi_depth" not in menu._rows and not mixed.gi_rt and mixed.gi_depth == 2
            and "dynamic_samples" not in menu._rows and not mixed.dynamic_rt and mixed.dynamic_samples == 2
            and "emissive_samples" not in menu._rows and not mixed.emissive_rt and mixed.emissive_samples == 4
            and "direct_samples" not in menu._rows and not mixed.direct_rt and mixed.direct_samples == 2
            and not mixed.reflection_rt and mixed.reflection_depth == 1 and profile.valid_dlss(mixed),
            "disabled effects retain quality")
    menu._change("direct_rt", 1)
    menu._change("emissive_rt", 1)
    menu._change("dynamic_rt", 1)
    menu._change("gi_rt", 1)
    menu._change("shadow_rt", 1)
    menu._change("reflection_rt", 1)
    _check(menu._value("shadow_samples") == "4×" and menu._value("reflection_depth") == "1"
            and menu._value("gi_depth") == "2" and menu._value("dynamic_samples") == "2×"
            and menu._value("emissive_samples") == "4×" and menu._value("direct_samples") == "2×",
            "re-enable restores all six values")
    menu._change("bounces", 1)
    _check("Direct only" in menu._gi_help() and page._draft.gi_depth == 2, "direct only suspends GI")
    menu._change("bounces", 1)
    _check("1 time" in menu._gi_help() and page._draft.gi_depth == 2, "global cap preserves GI depth")
    menu._change("bounces", -2)
    menu._change("gi_rt", 1)
    menu._change("dynamic_rt", 1)
    menu._change("emissive_rt", 1)
    menu._change("direct_rt", 1)
    menu._layout("rt_defaults")
    _key(KEY_ENTER)
    _check(page._draft == prior and menu._focus == "rt_defaults"
            and menu._bounds.rt_defaults.has_area(), "reset effects only and keep reset visible")
    page.show_dlss(prior, {}, preload("res://dlss_model.gd").evaluate)
    menu._change("gi_depth", -1)
    menu._change("gi_rt", 1)
    menu._change("dynamic_samples", -1)
    menu._change("dynamic_rt", 1)
    menu._change("emissive_samples", 1)
    menu._change("emissive_rt", 1)
    menu._change("direct_samples", -1)
    menu._change("direct_rt", 1)
    _key(KEY_ESCAPE)
    _check(decisions == ["back"] and page._saved == prior and not page._draft.gi_rt
            and not page._draft.dynamic_rt and page._draft.dynamic_samples == 4
            and not page._draft.emissive_rt and page._draft.emissive_samples == 2
            and not page._draft.direct_rt and page._draft.direct_samples == 4,
            "cancel leaves lighting changes unsaved")
    decisions.clear()
    page.show_dlss(page._saved, {}, preload("res://dlss_model.gd").evaluate)
    menu.show_video(Display.DEFAULTS, SCREENS)
    _check(page._draft == prior and "gi_rt" not in menu._rows and "direct_rt" not in menu._rows,
            "reopen restores saved effects")
    var applied: Array[Dictionary] = []
    menu.dlss_requested.connect(func() -> void: applied.append(menu.graphics_to_save()), CONNECT_ONE_SHOT)
    menu._change("rt_effects", 1)
    menu._change("direct_samples", -1)
    menu._change("direct_rt", 1)
    _click(480, 441)
    _check(applied == [prior.merged({"direct_rt": false, "direct_samples": 4}, true)]
            and page._saved == prior, "Apply graphics submits the retained count and changes only direct lighting")
    page.show_dlss(prior, {}, preload("res://dlss_model.gd").evaluate)
    menu.show_video(Display.DEFAULTS, SCREENS)
    menu._change("bounces", 1)
    for count in [2, 4, 1]:
        menu._change("samples", 1)
        _check(page._draft.samples == count and preload("res://profile.gd").valid_dlss(page._draft),
                "paths per pixel")
    var invalid := page._draft.duplicate()
    invalid.samples = 3
    _check(not preload("res://profile.gd").valid_dlss(invalid), "unsupported path count")
    invalid.erase("samples")
    _check(preload("res://profile.gd").valid_dlss(invalid) and page.upgrade(invalid).samples == 1,
            "old path count default")
    _check(page._draft.percent == 51 and page.input_pixels() == Vector2i(1958,1102)
            and page._draft.bounces == 0 and not menu._editing_cap, "custom scale and direct lighting")
    menu._change("quality", 1)
    _check(page.input_pixels() == page.output_pixels(), "DLAA input")
    _check("Ray Reconstruction is unavailable" in menu._scaling_help(), "unsupported RR has separate advice")
    menu._change("reconstruction", 1)
    _click(747, 36)
    _check(menu._focus == "quality" and "Fixed (100%)" in menu._target_title()
            and menu._bold.get_string_size(menu._target_title(), HORIZONTAL_ALIGNMENT_LEFT, -1, 17).x
            <= menu._bounds.target_jump.size.x - 12, "DLAA shortcut and longest title")
    _check("DLAA is unavailable" in menu._scaling_help() and "Enable DLSS" not in menu._scaling_help(),
            "an unsupported scale explains the fallback even when DLSS is on")
    menu._change("quality", 1)
    _check("Ultra Quality is unavailable" in menu._scaling_help(), "unsupported Ultra Quality")
    menu._change("quality", -1)
    menu._change("reconstruction", 1)
    _check(menu._render_label() == "Native denoising" and menu._render_status() == "DLSS unavailable"
            and menu._render_sizes() == "1280 × 720 → 3840 × 2160"
            and "Requested 3840 × 2160" in menu._status(), "unsupported request and native trace size")
    menu._activate("raw_path")
    _check(menu._render_label() == "Raw samples" and "bypassed" in menu._render_status(),
            "raw takes precedence over unavailable requests")
    _check(menu._render_sizes() == "3840 × 2160 → 3840 × 2160" and page._draft.mode == "rr",
            "raw preview uses the saved native trace limit without changing RR")
    _check("Raw trace limit 3840 × 2160" in menu._status(), "show the native limit while RR is dormant")
    _click(747, 36)
    _check(menu.raw_path and menu._focus == "raw_path", "shortcut preserves debug bypass")
    menu._activate("raw_path")
    _check(menu._render_sizes() == "1280 × 720 → 3840 × 2160", "restore the provider fallback after raw")
    menu._change("renderer", 1)
    _check(menu._render_label() == "Faithful" and "inactive" in menu._render_status()
            and "→" not in menu._render_sizes(), "no trace settings on raster")
    menu.raster_supported = true
    page._draft.mode = "rr"
    menu._layout("renderer")
    _check(page._draft.mode == "sr" and menu.graphics_to_save().mode == "rr"
            and "reconstruction" not in menu._rows and "bounces" not in menu._rows and "rt_effects" not in menu._rows
            and "target_fps" in menu._rows, "raster exposes target FPS and preserves path preferences")
    _check("native rendering" in menu._status(), "unsupported raster profile")
    menu._layout("fps")
    _check("DLSS target FPS" in menu._status(), "frame limit points to automatic scaling")
    for i in menu._actions.size():
        if menu._focus == "target_jump": break
        _key(KEY_TAB, true)
    _check(menu._focus == "target_jump", "keyboard navigation reaches the target shortcut")
    _key(KEY_ENTER)
    _check(page._draft.quality == "dlaa" and menu._focus == "quality"
            and menu._bounds.quality.has_area() and menu.graphics_to_save().mode == "rr",
            "raster DLAA shortcut opens the fixed-size dependency and keeps path RR")
    for quality in ["ultra_quality", "quality", "balanced", "performance"]:
        _key(KEY_RIGHT)
        _check(page._draft.quality == quality, "raster keyboard scale " + quality)
    for i in menu._actions.size():
        if menu._focus == "target_jump": break
        _key(KEY_TAB)
    _check(menu._focus == "target_jump", "performance can return to the target shortcut")
    _key(KEY_ENTER)
    _check(menu._focus == "target_fps" and menu._bounds.target_fps.has_area()
            and menu.graphics_to_save().mode == "rr", "raster keyboard shortcut preserves path preference")
    for choice in ["enhanced", "rt"]:
        menu._change("renderer", 1)
        _check(menu.renderer_choice == choice and page._draft.mode == "sr", "raster SR selection")
    menu._change("renderer", 1)
    _check(menu.renderer_choice == "path" and page._draft.mode == "rr"
            and "target_fps" in menu._rows and "reconstruction" in menu._rows, "restore path request")
    menu._change("renderer", 1)
    menu.raster_supported = false
    menu.remember_rr = false
    var saved := page._draft.duplicate()
    menu._activate("defaults")
    _check(page._draft == saved, "display defaults preserve graphics")
    page.show_dlss(saved, {}, preload("res://dlss_model.gd").evaluate, "", false)
    menu.show_video(Display.DEFAULTS, SCREENS)
    _click(302, 441)
    _check(menu._show_graphics() and "read-only" in menu._status() and "dlss" not in menu._actions
            and "renderer" not in menu._actions and "output" not in menu._actions
            and "target_jump" not in menu._actions, "read-only graphics")
    _key(KEY_PAGEDOWN)
    _click(536, 116)
    menu._change("output", 1)
    _check(page._draft == saved and menu.renderer_choice == "faithful"
            and menu._draft == Display.DEFAULTS and menu._focus == "jump", "no stale or hidden row changes")
    _click(302, 441)
    _check(menu._offset == 0 and "preview" in menu._actions, "return to writable display settings")
    menu.graphics = null
    page.free()
    var desktops := SCREENS.duplicate(true)
    desktops[1].modes = [Vector3i(1280,720,60), Vector3i(1280,720,120), Vector3i(1920,1080,144)]
    menu.show_video(Display.DEFAULTS, desktops)
    menu._change("mode", 1)
    _check("refresh rate" in menu._status(), "exclusive timing guidance")
    menu._change("resolution", 1)
    menu._change("hz", 1)
    _check(menu._draft.hz == 120 and menu._window_size() == Vector2i(1280,720)
            and menu._draft.fps == Display.DEFAULTS.fps, "exclusive timing independent of cap")
    menu._change("mode", -1)
    _check(not menu._draft.has("hz"), "leaving exclusive clears timing")

func _choices() -> void:
    var screens := SCREENS.duplicate(true)
    menu.show_video(Display.DEFAULTS, screens)
    _check(menu._heading() == "SETUP    /    VIDEO" and menu._button_title("cancel") == "Cancel",
            "ordinary video clears welcome labels")
    screens[1].hz = 0
    _check(menu._screen == 1 and menu._screens[1].hz == 144 and menu._focus == "monitor",
            "isolated primary screen")
    _key(KEY_LEFT)
    _check(menu._draft.monitor == 1, "monitor wrap")
    _key(KEY_RIGHT)
    _key(KEY_TAB)
    _key(KEY_RIGHT)
    _click(536, 226)
    _check(menu._value("mode") == "Exclusive" and menu._value("resolution") == "Desktop"
            and menu._focus == "mode" and "resolution" not in menu._actions, "locked desktop size")
    _key(KEY_DOWN)
    _check(menu._focus == "fps", "skip disabled size")
    for i in Display.CAPS.size():
        _check(menu._draft.fps == Display.CAPS[i], "frame limit %d" % i)
        _key(KEY_RIGHT)
    _check(menu._value("fps") == "Unlimited", "frame limit wrap")
    _key(KEY_LEFT)
    _key(KEY_TAB)
    _key(KEY_SPACE)
    _key(KEY_SPACE, false, true)
    _check(menu._draft.sync == 0 and menu._draft.fps == Display.CAPS[-1], "sync and reverse cap")
    _click(536, 171)
    _check(menu._draft.mode == 2 and menu._window_size() == Vector2i(960, 540), "windowed")
    _check(menu._scene_size() == "960 × 540", "windowed target uses the client size")
    _click(536, 116)
    _check(menu._screen == 0 and menu._sizes == [Vector2i(640, 360), Vector2i(800, 450), Vector2i(1024, 600)]
            and menu._window_size() == Vector2i(640, 360), "switch to smaller monitor")
    _click(316, 226)
    _check(menu._window_size() == Vector2i(1024, 600), "reverse wrap to native")
    _mouse(316, 226, true)
    _mouse(536, 226, false)
    _check(menu._window_size() == Vector2i(1024, 600), "drag between steps")
    _mouse(426, 226, true, false, MOUSE_BUTTON_WHEEL_UP)
    _mouse(426, 226, false, false, MOUSE_BUTTON_WHEEL_UP)
    _check(menu._window_size() == Vector2i(640, 360), "wheel cycles fitting sizes")
    _click(145, 441)
    _check(menu._draft == Display.DEFAULTS and previews.is_empty(), "defaults only edit draft")
    _key(KEY_ESCAPE, false, true)
    _click(660, 440)
    _key(KEY_ESCAPE)
    _check(decisions == ["back"], "single cancel")
    decisions.clear()

func _custom_cap() -> void:
    menu.show_video(Display.DEFAULTS, SCREENS)
    var row: Rect2 = menu._bounds.fps
    _check(row.encloses(menu.CUSTOM) and row.encloses(menu.SET_CAP)
            and menu.CUSTOM.end.x < row.end.x - 264 and menu.SET_CAP.end.x < row.end.x - 44
            and ThemeDB.fallback_font.get_string_size(Video.TITLES.fps,
                    HORIZONTAL_ALIGNMENT_LEFT, -1, 17).x <= menu.CUSTOM.position.x - row.position.x - 20,
            "custom button clears title and arrows")
    for action: String in ["custom", "cancel_cap", "set_cap"]:
        var box := menu.SET_CAP if action == "set_cap" else menu.CUSTOM
        _check(menu._bold.get_string_size(menu._button_title(action),
                HORIZONTAL_ALIGNMENT_LEFT, -1, 17).x <= box.size.x - 12, action + " fits")
    _mouse(230, 281, true)
    _mouse(536, 281, false)
    _check(not menu._editing_cap and menu._draft == Display.DEFAULTS, "drag off Custom")
    _click(230, 281)
    _click(230, 281, true)
    await process_frame
    _check(menu._editing_cap and menu._focus == "fps" and menu._cap_text == "0",
            "Custom opens and ignores double click")
    _key(KEY_1)
    _key(KEY_KP_3)
    _key(KEY_KP_8)
    _key(KEY_BACKSPACE)
    _key(KEY_7, false, false, 55)
    _key(KEY_8, false, true)
    _key(KEY_PERIOD)
    _key(KEY_A)
    _hover(Vector2(825, 441), Vector2(16, 0))
    _click(825, 441)
    _mouse(536, 281, true, false, MOUSE_BUTTON_WHEEL_UP)
    _key(KEY_TAB)
    _check(menu._focus == "fps" and menu._cap_text == "137" and menu._draft == Display.DEFAULTS
            and previews.is_empty(), "editor isolates hover, wheel, Tab and Preview")
    _key(KEY_KP_ENTER)
    _check(not menu._editing_cap and menu._value("fps") == "137 FPS" and menu._focus == "fps"
            and previews.is_empty(), "numpad Enter only changes the draft")
    _key(KEY_ENTER)
    _key(KEY_BACKSPACE)
    _check(menu._cap_text == "13", "edit previous limit")
    _key(KEY_ESCAPE)
    _check(menu._draft.fps == 137 and decisions.is_empty() and not menu._editing_cap, "escape cancels edit")
    _key(KEY_RIGHT)
    _check(menu._draft.fps == 144, "next higher preset")
    _key(KEY_1)
    _key(KEY_3)
    _key(KEY_7)
    _click(500, 281)
    _check(menu._draft.fps == 137 and previews.is_empty(), "typing opens editor and Set only edits draft")
    _click(500, 281, true)
    _check(menu._draft.fps == 137 and not menu._editing_cap, "second Set click preserves custom value")
    _click(536, 281)
    _click(536, 281, true)
    _check(menu._draft.fps == 165, "double-clicking the preset arrow advances twice")
    _click(337, 281)
    var lower: int = menu._draft.fps
    _click(338, 281, true)
    _check(lower < 165 and menu._draft.fps == lower, "a repeat cannot reverse direction")
    _key(KEY_1)
    _key(KEY_3)
    _key(KEY_7)
    _key(KEY_ENTER)
    _click(316, 281)
    _check(menu._draft.fps == 125, "next lower preset")
    _key(KEY_SPACE)
    _key(KEY_DELETE)
    _key(KEY_ENTER)
    _check(menu._editing_cap and menu._draft.fps == 125 and "whole number" in menu._status(),
            "empty input cannot clear the limit")
    for code in [KEY_1, KEY_0, KEY_0, KEY_1]: _key(code)
    _click(500, 281)
    _check(menu._editing_cap and menu._draft.fps == 125, "reject above maximum")
    _key(KEY_BACKSPACE)
    _key(KEY_0)
    _key(KEY_0)
    _key(KEY_ENTER)
    _check(menu._editing_cap and menu._cap_text == "10000", "reject excess digit without truncating to maximum")
    _key(KEY_BACKSPACE)
    _key(KEY_ENTER)
    _check(menu._draft.fps == Display.MAX_FPS and menu._value("fps") == "1000 FPS", "maximum")
    _key(KEY_RIGHT)
    _check(menu._value("fps") == "Unlimited", "above last preset wraps")
    _key(KEY_KP_1)
    _key(KEY_ENTER)
    _check(menu._draft.fps == 1, "minimum")
    _mouse(426, 281, true, false, MOUSE_BUTTON_WHEEL_DOWN)
    _check(menu._draft.fps == 0, "wheel below first positive preset returns to Unlimited")
    _key(KEY_KP_1)
    _key(KEY_ENTER)
    _key(KEY_0)
    _click(230, 281)
    _check(menu._draft.fps == 1 and not menu._editing_cap, "pointer cancel")
    _key(KEY_9)
    _mouse(500, 281, true)
    root.focus_exited.emit()
    _mouse(500, 281, false)
    _check(menu._draft.fps == 1 and not menu._editing_cap, "focus loss discards unaccepted input")
    _key(KEY_0)
    _key(KEY_ENTER)
    _check(menu._value("fps") == "Unlimited", "explicit unlimited")
    _key(KEY_8)
    _key(KEY_5)
    _key(KEY_ENTER)
    _click(825, 441)
    var expected := Display.DEFAULTS.duplicate()
    expected.fps = 85
    _check(previews == [expected] and decisions.is_empty(), "only Preview submits the custom limit")
    previews.clear()
    menu.show_confirmation_page(15)
    _key(KEY_ESCAPE)
    menu.show_video(Display.DEFAULTS, SCREENS)
    _check(decisions == ["revert"] and menu._draft == Display.DEFAULTS, "host rollback restores preset")
    decisions.clear()
    menu.show_video(expected, SCREENS, "", true)
    _click(230, 281)
    _key(KEY_9)
    _mouse(500, 281, true)
    menu.show_video(expected, SCREENS)
    _mouse(500, 281, false)
    _check(not menu._editing_cap and menu._value("fps") == "85 FPS" and menu._focus == "monitor",
            "host refresh preserves saved custom limit and cancels pending input")

func _unavailable() -> void:
    menu.show_video({}, SCREENS)
    _check(menu._actions == ["cancel"] and not menu._status().is_empty(), "invalid settings")
    menu.show_video(Display.DEFAULTS, [])
    _check(menu._actions == ["cancel"], "no screens")
    var values := Display.DEFAULTS.duplicate()
    values.monitor = 7
    menu.show_video(values, SCREENS)
    _click(825, 441)
    _check("preview" not in menu._actions and menu._screen == -1, "disconnected monitor")
    _key(KEY_RIGHT)
    _check(menu._draft.monitor == -1 and "preview" in menu._actions, "recover to primary")
    values.monitor = 0
    values.mode = 2
    menu.show_video(values, SCREENS)
    _check("preview" not in menu._actions and menu._draft == values, "preserve unsupported draft")
    _click(536, 226)
    _check("preview" in menu._actions and menu._draft.width == 640, "recover to fitting size")
    var screens := SCREENS.duplicate(true)
    screens[0].usable = Vector2i(672, 423)
    menu.show_video(values, screens)
    _click(536, 226)
    _check("preview" in menu._actions and menu._window_size() == screens[0].size
            and previews.is_empty(), "native still fits a short work area")
    _key(KEY_ESCAPE)
    _check(decisions == ["back"], "escape cancels")
    decisions.clear()

func _confirmation() -> void:
    menu.show_video(Display.DEFAULTS, SCREENS)
    _key(KEY_TAB, true)
    _key(KEY_ENTER, false, true)
    _check(previews.is_empty() and menu._focus == "preview", "echo cannot preview")
    _key(KEY_KP_ENTER)
    _click(825, 441)
    _key(KEY_ESCAPE)
    _check(previews == [Display.DEFAULTS] and decisions.is_empty(), "one pending preview")
    if not previews.is_empty():
        previews[0].sync = 0
    _check(menu._draft == Display.DEFAULTS, "independent submission")
    previews.clear()
    menu.show_confirmation_page(15)
    menu.countdown(9)
    _mouse(600, 330, false)
    _click(600, 330, true)
    _click(825, 441)
    _hover(Vector2(600, 330), Vector2(16, 0))
    _key(KEY_TAB, false, true)
    _key(KEY_ENTER, false, true)
    _key(KEY_ESCAPE, false, true)
    _check(decisions.is_empty() and menu._focus == "revert" and menu._seconds == 9,
            "stale release, double click, hover and echoes are inert")
    _key(KEY_ENTER)
    _click(600, 330)
    _check(decisions == ["revert"], "safe default and single decision")
    menu.show_confirmation_page(15)
    _key(KEY_RIGHT)
    _key(KEY_ENTER, false, true)
    _check(decisions == ["revert"] and menu._focus == "keep", "explicit focus without acceptance")
    _key(KEY_ENTER)
    _key(KEY_ESCAPE)
    _check(decisions == ["revert", "keep"], "deliberate keyboard decision")
    menu.show_confirmation_page(15)
    _mouse(600, 330, true)
    menu.countdown(0)
    _mouse(600, 330, false)
    _click(600, 330)
    _check(decisions.size() == 2 and "keep" not in menu._actions, "expired decision")
    menu.show_confirmation_page(15)
    _click(600, 330)
    menu.show_confirmation_page(15)
    _key(KEY_ESCAPE)
    _check(decisions == ["revert", "keep", "keep", "revert"], "pointer keep and escape revert")
    decisions.clear()
    menu.show_confirmation_page(15)
    _mouse(600, 330, true)
    menu.show_video(Display.DEFAULTS, SCREENS, "Previous settings restored.")
    _mouse(600, 330, false)
    menu.countdown(4)
    _check(decisions.is_empty() and menu._status() == "Previous settings restored."
            and not menu.is_confirming(), "host reply resets pending click and ignores stale timer")
    menu.hide()
    _key(KEY_ESCAPE)
    _click(825, 441)
    _check(decisions.is_empty() and previews.is_empty(), "hidden input")

func _run() -> void:
    viewport.size = Vector2i(960, 540)
    viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
    root.add_child(viewport)
    viewport.add_child(menu)
    menu.preview.connect(func(values: Dictionary) -> void: previews.append(values))
    menu.back.connect(func() -> void: decisions.append("back"))
    menu.keep.connect(func() -> void: decisions.append("keep"))
    menu.revert.connect(func() -> void: decisions.append("revert"))
    menu.show_video(Display.DEFAULTS, SCREENS)
    await process_frame
    await process_frame
    _check(menu.size == Vector2(960, 540), "fill host")
    await _welcome()
    _reflex()
    _debug_path()
    viewport.notify_mouse_entered()
    _shadow_focus()
    _render_options()
    _choices()
    await _custom_cap()
    _unavailable()
    _confirmation()
    viewport.notify_mouse_exited()
    viewport.size = Vector2i(1600, 720)
    menu.show()
    menu.show_video(Display.DEFAULTS, SCREENS)
    await process_frame
    _click(120, 590)
    _click(467, 375)
    _key(KEY_8)
    _key(KEY_5)
    _click(827, 375)
    _check(menu._draft.fps == 85 and previews.is_empty(), "scaled Custom and Set")
    _click(875, 448)
    _click(1260, 590)
    var expected := Display.DEFAULTS.duplicate()
    expected.fps = 85
    expected.sync = 0
    _check(previews == [expected] and decisions.is_empty(), "scaled controls and side margin")
    menu.show_confirmation_page(15)
    await process_frame
    _click(960, 440)
    _check(decisions == ["keep"], "scaled confirmation")
    viewport.queue_free()
    await process_frame
    if not failed:
        print("QR_VIDEO_OK")
    quit(1 if failed else 0)
