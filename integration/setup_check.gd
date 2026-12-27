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
var consoles := 0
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

func _mouse(x: int, y: int, down: bool, button := MOUSE_BUTTON_LEFT, double := false) -> void:
    var event := InputEventMouseButton.new()
    event.position = Vector2(x, y)
    event.global_position = event.position
    event.button_index = button
    event.button_mask = MOUSE_BUTTON_MASK_LEFT if down and button == MOUSE_BUTTON_LEFT else 0
    event.pressed = down
    event.double_click = double
    viewport.push_input(event, true)

func _click(x: int, y: int) -> void:
    _mouse(x, y, true)
    _mouse(x, y, false)

func _hud_keyboard(changed: Dictionary) -> void:
    _key(KEY_ENTER)
    _check(menu._actions == Preferences.HUD_FIELDS + ["hud_scale", "done"] and menu._draft == changed,
            "HUD has only draft fields and Done")
    _check(menu._display_value("crosshair_style") == "Mode default"
            and menu._display_value("team_overlay") == "Off"
            and menu._display_value("rail_core") == "Red"
            and menu._display_value("rail_rings") == "Magenta"
            and menu._display_value("hud_scale") == "100%", "HUD default labels")
    _key(KEY_TAB, true)
    _check(menu._focus == "done", "reverse HUD wrap")
    _key(KEY_TAB)
    for field in Preferences.HUD_FIELDS:
        _check(menu._focus == field, "HUD focus " + field)
        if Preferences.LIMITS[field][1] == 1:
            _key(KEY_SPACE)
            _key(KEY_RIGHT, false, true)
            changed[field] = 1 - changed[field]
        else:
            _key(KEY_RIGHT)
            changed[field] += 1
        _key(KEY_DOWN)
    _check(menu._focus == "hud_scale", "HUD scale follows rail colors")
    _key(KEY_LEFT, true)
    _key(KEY_RIGHT)
    changed.hud_scale = 91
    _check(menu._display_value("hud_scale") == "91%", "HUD scale coarse and fine steps")
    _key(KEY_DOWN)
    _check(menu._focus == "done" and menu._draft == changed, "all HUD edits")
    _key(KEY_ESCAPE, false, true)
    menu._activate("apply")
    _check(menu._focus == "done" and submissions.is_empty(), "HUD blocks Apply and echoed Escape")
    _key(KEY_ESCAPE)
    _check(menu._focus == "hud" and menu._draft == changed and cancelled == 0,
            "Escape keeps both pages in Setup")
    _key(KEY_SPACE)
    _key(KEY_UP)
    _key(KEY_KP_ENTER)
    _check(menu._focus == "hud" and menu._draft == changed and submissions.is_empty(),
            "Done returns without submitting")

func _console() -> void:
    menu.show_setup("classic", "Pilot", Preferences.DEFAULTS)
    _key(KEY_QUOTELEFT, false, true)
    _check(consoles == 0, "console shortcut ignores repeat")
    _key(KEY_QUOTELEFT)
    _click(850, 35)
    _check(consoles == 2 and menu._draft == Preferences.DEFAULTS, "console pointer and shortcut")
    var trial := menu.calibration_draft()
    trial.fov = 110
    trial.zoom_sensitivity = 83
    menu.accept_console(trial)
    trial.fov = 300
    trial.zoom_sensitivity = 90
    menu.accept_console(trial)
    _check(menu._draft.fov == 110 and menu._display_value("zoom_sensitivity") == "83%"
            and menu._focus == "console", "validated copy only")
    menu._activate("hud")
    _key(KEY_QUOTELEFT)
    menu._activate("console")
    _check(consoles == 2, "HUD page has no hidden commands")
    menu.show_setup("classic", "Pilot", {})
    menu.allow_controls()
    _key(KEY_QUOTELEFT)
    menu._activate("console")
    _check(consoles == 2, "unreadable setup has no command editor")
    menu.show_setup("classic", "Pilot", Preferences.DEFAULTS)

func _keyboard() -> void:
    var original := Preferences.DEFAULTS.duplicate()
    original.make_read_only()
    var changed := original.duplicate()
    menu.show_setup("classic", "Pilot", original)
    _check(menu._display_value("sensitivity") == "3.0" and menu._display_value("zoom_fov") == "22.5°"
            and menu._display_value("zoom_sensitivity") == "100%"
            and menu._display_value("fov") == "90°" and menu._display_value("volume") == "18%",
            "units and tenths")
    for field in Setup.LEFT + Setup.RIGHT:
        _check(menu._focus == field, "keyboard focus " + field)
        if field == "hud":
            _hud_keyboard(changed)
        elif Preferences.LIMITS[field][1] == 1:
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
    trial.zoom_sensitivity = 55
    trial.volume = 99
    _check(menu._draft == changed, "trial is independent")
    menu.accept_calibration({"sensitivity": 0})
    _check(menu._draft == changed, "invalid trial")
    menu.accept_calibration(trial)
    changed.sensitivity = 40
    changed.invert = 0
    _check(menu._draft == changed and menu._draft.zoom_sensitivity == 109,
            "calibration preserves the keyboard zoom adjustment")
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
    _check(submissions == [changed] and changed.zoom_sensitivity == 109 and cancelled == 0,
            "single pending submission including zoom sensitivity")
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
            if field == "hud":
                _key(KEY_ENTER)
                for setting in Preferences.HUD_FIELDS + ["hud_scale"]:
                    if Preferences.LIMITS[setting][1] != 1:
                        _key(KEY_LEFT if side == 0 else KEY_RIGHT, true)
                    _key(KEY_DOWN)
                _key(KEY_ENTER)
            elif Preferences.LIMITS[field][1] != 1:
                _key(KEY_LEFT if side == 0 else KEY_RIGHT, true)
            _key(KEY_DOWN)
        _check(menu._draft == values and menu._display_value("zoom_sensitivity")
                == ("10%" if side == 0 else "300%"), "clamp numeric values")
        _key(KEY_ENTER)
        _check(menu._draft == Preferences.DEFAULTS and submissions.is_empty(), "draft defaults")
        _key(KEY_ESCAPE, false, true)
        _key(KEY_ESCAPE)
    _check(cancelled == 2, "escape and echo")

func _layout_fit() -> void:
    var screen := Rect2(Vector2.ZERO, menu.size)
    var occupied: Array[Rect2] = []
    for action in menu._actions:
        var box := menu._bounds[action]
        var scaled := Rect2(menu._origin() + box.position * menu._zoom(), box.size * menu._zoom())
        _check(screen.encloses(scaled), "Setup fits viewport " + action)
        for other in occupied:
            _check(not scaled.intersects(other), "Setup targets separate " + action)
        occupied.append(scaled)
        if action not in menu._draft: continue
        var title_width := 180 if menu._hud and not menu._toggle(action) else 230
        _check(ThemeDB.fallback_font.get_string_size(Setup.TITLES[action],
                HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x <= title_width, "Setup title fits " + action)
        if menu._toggle(action): continue
        var available := menu._step_box(action, 1).position.x - menu._step_box(action, -1).end.x
        if action in ["rail_core", "rail_rings"]: available -= 24
        var saved: int = menu._draft[action]
        var bounds: Array = Preferences.LIMITS[action]
        for value in range(bounds[0], bounds[1] + 1):
            menu._draft[action] = value
            _check(menu._bold.get_string_size(menu._display_value(action),
                    HORIZONTAL_ALIGNMENT_LEFT, -1, 17).x <= available, "Setup choice fits " + action)
        menu._draft[action] = saved

func _hud_pointer() -> void:
    _click(890, 322)
    _mouse(890, 322, true, MOUSE_BUTTON_LEFT, true)
    _mouse(890, 322, false)
    _check(menu._focus == "crosshair_style" and menu._draft.rail_core == 4,
            "double click through HUD entry ignored")
    _layout_fit()
    _click(450, 112)
    _click(155, 238)
    _click(890, 112)
    _mouse(620, 112, true, MOUSE_BUTTON_WHEEL_UP)
    _mouse(620, 112, false, MOUSE_BUTTON_WHEEL_UP)
    _click(706, 322)
    _click(890, 364)
    _check(menu._display_value("crosshair_style") == "1" and menu._draft.timer == 1
            and menu._display_value("team_overlay") == "Bottom right"
            and menu._display_value("rail_core") == "Cyan"
            and menu._display_value("rail_rings") == "Yellow", "HUD pointer edits")
    _click(266, 443)
    _check(menu._focus == "hud_scale" and menu._draft.hud_scale == 99, "HUD scale minus")
    _mouse(348, 443, true, MOUSE_BUTTON_WHEEL_DOWN)
    _mouse(348, 443, false, MOUSE_BUTTON_WHEEL_DOWN)
    _check(menu._draft.hud_scale == 98, "HUD scale wheel")
    _click(448, 443)
    _check(menu._draft.hud_scale == 99, "HUD scale plus")
    _click(820, 442)
    _mouse(820, 442, true, MOUSE_BUTTON_LEFT, true)
    _mouse(820, 442, false)
    _check(menu._focus == "hud" and submissions.is_empty(), "Done double click cannot apply")

func _pointer() -> void:
    menu.show_setup("live", "Pilot", Preferences.DEFAULTS)
    _layout_fit()
    _click(450, 272)
    _check(menu._focus == "zoom_sensitivity" and menu._display_value("zoom_sensitivity") == "101%"
            and menu._draft.sensitivity == 30 and menu._draft.zoom_fov == 225,
            "zoom sensitivity increases independently")
    _click(315, 272)
    _check(menu._draft == Preferences.DEFAULTS, "zoom sensitivity minus")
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
    _hud_pointer()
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
    _click(315, 272)
    _check(menu._draft.zoom_sensitivity == 99, "edit before cancel")
    _click(712, 442)
    menu.show_setup("classic", "Other", Preferences.DEFAULTS)
    _check(cancelled == 3 and submissions.is_empty() and menu._draft.zoom_sensitivity == 100,
            "cancel discards zoom edit")
    menu.show_setup("classic", "Other", {})
    _click(820, 442)
    _check(cancelled == 4 and submissions.is_empty(), "invalid snapshot cannot apply")
    menu.show_setup("classic", "Other", Preferences.DEFAULTS)
    menu.hide()
    _key(KEY_ESCAPE)
    _click(820, 442)
    _check(cancelled == 4 and submissions.is_empty(), "hidden input")

func _hud_requests() -> void:
    # Freeze the wire order independently of the encoder, even for equal switches.
    var legacy := "SETUP 30 0 90 225 1 1 0 1 24 0 1 0 18"
    _check(Preferences.request(Preferences.DEFAULTS) == legacy, "legacy defaults")
    var zoom := Preferences.DEFAULTS.duplicate()
    zoom.zoom_sensitivity = 83
    _check(Preferences.request(zoom) == legacy + " 3 0 1 1 0 1 1 1 0 1 1 0 0 4 5 83",
            "zoom sensitivity follows all default HUD fields")
    var scaled := Preferences.DEFAULTS.duplicate()
    for percent in range(75, 101):
        scaled.hud_scale = percent
        _check(Preferences.request(scaled) == legacy, "presentation scale leaves base request intact")
    for invalid in [74, 101, 75.5, true, "90"]:
        scaled.hud_scale = invalid
        _check(Preferences.request(scaled).is_empty(), "invalid scale cannot be applied")
    var fields := ["crosshair_style", "health_color", "target_names", "timer", "rewards",
            "attacker", "ammo_warning", "team_overlay", "friend_marks", "lagometer",
            "reduce_gore", "hide_brass", "rail_core", "rail_rings"]
    var edits := [10, 0, 0, 1, 0, 0, 0, 3, 0, 0, 1, 1, 7, 3]
    for i in fields.size():
        var values := Preferences.DEFAULTS.duplicate()
        values[fields[i]] = edits[i]
        var expected := "0 1 1 0 1 1 1 0 1 1 0 0 4 5".split(" ")
        expected[i] = str(edits[i])
        var wire := legacy + " 2 " + " ".join(expected)
        _check(Preferences.request(values) == wire, "isolated HUD request " + fields[i])
        values.hud_scale = 75
        _check(Preferences.request(values) == wire, "scaled HUD request " + fields[i])
        values.zoom_sensitivity = 300
        _check(Preferences.request(values) == legacy + " 3 " + " ".join(expected) + " 300",
                "zoom preserves HUD order and excludes presentation scale " + fields[i])

func _run() -> void:
    _hud_requests()
    viewport.size = Vector2i(960, 540)
    viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
    root.add_child(viewport)
    viewport.add_child(menu)
    menu.apply.connect(func(values: Dictionary) -> void: submissions.append(values))
    menu.back.connect(func() -> void: cancelled += 1)
    menu.controls_requested.connect(func() -> void: controls += 1)
    menu.console_requested.connect(func() -> void: consoles += 1)
    menu.video_requested.connect(func() -> void: videos += 1)
    menu.audio_requested.connect(func() -> void: audio += 1)
    menu.calibration_requested.connect(func() -> void: calibrations += 1)
    menu.show_setup("classic", "Pilot", Preferences.DEFAULTS)
    await process_frame
    await process_frame
    _check(menu.size == Vector2(960, 540), "fill host")
    _console()
    _keyboard()
    _limits()
    _pointer()
    viewport.size = Vector2i(1600, 720)
    menu.show()
    await process_frame
    _layout_fit()
    _click(120, 590)
    _click(760, 363)
    _click(1347, 485)
    _key(KEY_TAB, true)
    _check(menu._focus == "hud", "reverse navigation to HUD")
    _click(1000, 429)
    await process_frame
    _layout_fit()
    _click(754, 149)
    _click(1040, 205)
    _click(515, 591)
    _click(1253, 590)
    _check(menu._focus == "hud" and submissions.is_empty(), "scaled Done")
    _key(KEY_TAB, true)
    _check(menu._focus == "fps", "reverse navigation")
    _click(1253, 590)
    var expected := Preferences.DEFAULTS.duplicate()
    expected.zoom_sensitivity += 1
    expected.volume += 1
    expected.crosshair_style = 1
    expected.friend_marks = 0
    expected.hud_scale = 99
    _check(submissions == [expected] and cancelled == 4, "scaled hits and side margin")
    viewport.queue_free()
    await process_frame
    if not failed:
        print("QR_SETUP_OK")
    quit(1 if failed else 0)
