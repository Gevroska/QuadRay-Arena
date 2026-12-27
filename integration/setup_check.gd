# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# No files or match. Exercise the same viewport input path as the desktop.
const Setup := preload("res://setup.gd")
const Preferences := preload("res://preferences.gd")
var viewport := SubViewport.new()
var menu := Setup.new()
var submissions: Array[Dictionary] = []
var cancelled := 0
var controls := 0
var calibrations := 0
var videos := 0
var audio := 0
var failed := false

func _initialize() -> void:
    _run.call_deferred()

func _check(condition: bool, label: String) -> void:
    if not condition:
        failed = true
        push_error("Setup check failed: " + label)

func _key(code: Key, shift := false, echo := false) -> void:
    for down in [true, false]:
        var event := InputEventKey.new()
        event.keycode = code
        event.pressed = down
        event.shift_pressed = shift
        event.echo = echo
        viewport.push_input(event, true)

func _mouse(x: int, y: int, down: bool, button := MOUSE_BUTTON_LEFT) -> void:
    var event := InputEventMouseButton.new()
    event.position = Vector2(x, y)
    event.global_position = event.position
    event.button_index = button
    event.button_mask = MOUSE_BUTTON_MASK_LEFT if down and button == MOUSE_BUTTON_LEFT else 0
    event.pressed = down
    viewport.push_input(event, true)

func _click(x: int, y: int) -> void:
    _mouse(x, y, true)
    _mouse(x, y, false)

func _keyboard() -> void:
    var original := Preferences.DEFAULTS.duplicate()
    original.make_read_only()
    var changed := original.duplicate()
    menu.show_setup("classic", "Pilot", original)
    _check(menu._display_value("sensitivity") == "3.0" and menu._display_value("zoom_fov") == "22.5°"
            and menu._display_value("fov") == "90°" and menu._display_value("volume") == "18%",
            "units and tenths")
    for field in Setup.LEFT + Setup.RIGHT:
        _check(menu._focus == field, "keyboard focus " + field)
        if Preferences.LIMITS[field][1] == 1:
            _key(KEY_SPACE)
            _key(KEY_SPACE, false, true)
            changed[field] = 1 - original[field]
        else:
            _key(KEY_RIGHT, true)
            _key(KEY_LEFT)
            changed[field] += 9
        _key(KEY_TAB)
    _check(original == Preferences.DEFAULTS and menu._draft == changed, "isolated keyboard draft")
    _key(KEY_DOWN)
    _key(KEY_ENTER)
    _check(controls == 1 and menu._draft == changed, "controls preserves draft")
    _key(KEY_DOWN)
    _key(KEY_ENTER)
    _check(videos == 1 and menu._draft == changed, "video preserves draft")
    _key(KEY_DOWN)
    _key(KEY_ENTER, false, true)
    _key(KEY_ENTER)
    _check(calibrations == 1 and menu._draft == changed, "calibration preserves draft")
    var trial := menu.calibration_draft()
    trial.sensitivity = 40
    trial.invert = 0
    trial.volume = 99
    _check(menu._draft == changed, "trial is independent")
    menu.accept_calibration({"sensitivity": 0})
    _check(menu._draft == changed, "invalid trial")
    menu.accept_calibration(trial)
    changed.sensitivity = 40
    changed.invert = 0
    _check(menu._draft == changed, "only aim choices return")
    _key(KEY_DOWN)
    _key(KEY_ENTER)
    _check(audio == 1 and menu._draft == changed, "audio preserves draft")
    _key(KEY_DOWN)
    _key(KEY_DOWN)
    _key(KEY_ENTER, false, true)
    _check(submissions.is_empty(), "echo cannot apply")
    _key(KEY_KP_ENTER)
    _key(KEY_ESCAPE)
    _click(820, 442)
    _check(submissions == [changed] and cancelled == 0, "single pending submission")
    if not submissions.is_empty():
        submissions[0].volume = 0
    submissions.clear()
    menu.show_error("Could not save settings.")
    _check(not menu._error.is_empty() and menu._draft == changed, "host error preserves draft")
    _key(KEY_ENTER)
    _check(submissions == [changed], "retry independent snapshot")
    submissions.clear()

func _limits() -> void:
    for side in 2:
        var values := {}
        for field in Preferences.LIMITS:
            values[field] = Preferences.LIMITS[field][side]
        menu.show_setup("free", "Pilot", values)
        for field in Setup.LEFT + Setup.RIGHT:
            if Preferences.LIMITS[field][1] != 1:
                _key(KEY_LEFT if side == 0 else KEY_RIGHT, true)
            _key(KEY_DOWN)
        _check(menu._draft == values, "clamp numeric values")
        _key(KEY_ENTER)
        _check(menu._draft == Preferences.DEFAULTS and submissions.is_empty(), "draft defaults")
        _key(KEY_ESCAPE, false, true)
        _key(KEY_ESCAPE)
    _check(cancelled == 2, "escape and echo")

func _pointer() -> void:
    menu.show_setup("live", "Pilot", Preferences.DEFAULTS)
    _click(450, 112)
    _click(315, 238)
    _click(625, 112)
    _mouse(660, 364, true, MOUSE_BUTTON_WHEEL_UP)
    _mouse(660, 364, false, MOUSE_BUTTON_WHEEL_UP)
    _check(menu._draft.sensitivity == 31 and menu._draft.zoom_fov == 224
            and menu._draft.crosshair == 0 and menu._draft.volume == 19, "mouse edits")
    _mouse(315, 112, true)
    _mouse(450, 112, false)
    _check(menu._draft.sensitivity == 31, "drag between steps")
    _mouse(820, 442, true)
    menu.show_setup("classic", "Other", Preferences.DEFAULTS)
    _mouse(820, 442, false)
    _check(menu._draft == Preferences.DEFAULTS and submissions.is_empty(), "stale release on entry")
    _click(390, 442)
    _check(videos == 2, "video button")
    _click(490, 442)
    _check(calibrations == 2, "calibration button")
    _click(618, 442)
    _check(audio == 2, "audio button")
    _click(712, 442)
    _check(cancelled == 3, "cancel button")
    menu.show_setup("classic", "Other", {})
    _click(820, 442)
    _check(cancelled == 4 and submissions.is_empty(), "invalid snapshot cannot apply")
    menu.show_setup("classic", "Other", Preferences.DEFAULTS)
    menu.hide()
    _key(KEY_ESCAPE)
    _click(820, 442)
    _check(cancelled == 4 and submissions.is_empty(), "hidden input")

func _run() -> void:
    viewport.size = Vector2i(960, 540)
    viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
    root.add_child(viewport)
    viewport.add_child(menu)
    menu.apply.connect(func(values: Dictionary) -> void: submissions.append(values))
    menu.back.connect(func() -> void: cancelled += 1)
    menu.controls_requested.connect(func() -> void: controls += 1)
    menu.video_requested.connect(func() -> void: videos += 1)
    menu.audio_requested.connect(func() -> void: audio += 1)
    menu.calibration_requested.connect(func() -> void: calibrations += 1)
    menu.show_setup("classic", "Pilot", Preferences.DEFAULTS)
    await process_frame
    await process_frame
    _check(menu.size == Vector2(960, 540), "fill host")
    _keyboard()
    _limits()
    _pointer()
    viewport.size = Vector2i(1600, 720)
    menu.show()
    await process_frame
    _click(120, 590)
    _click(1347, 485)
    _key(KEY_TAB, true)
    _check(menu._focus == "fps", "reverse navigation")
    _click(1253, 590)
    var expected := Preferences.DEFAULTS.duplicate()
    expected.volume += 1
    _check(submissions == [expected] and cancelled == 4, "scaled hits and side margin")
    viewport.queue_free()
    await process_frame
    if not failed:
        print("QR_SETUP_OK")
    quit(1 if failed else 0)
