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
    _check(menu._screen == 0 and menu._sizes == [Vector2i(640, 360), Vector2i(800, 450)]
            and menu._window_size() == Vector2i(640, 360), "switch to smaller monitor")
    _click(316, 226)
    _check(menu._window_size() == Vector2i(800, 450), "reverse wrap and exact fit")
    _mouse(316, 226, true)
    _mouse(536, 226, false)
    _check(menu._window_size() == Vector2i(800, 450), "drag between steps")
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
    _check(row.encloses(Video.CUSTOM) and row.encloses(Video.SET_CAP)
            and Video.CUSTOM.end.x < row.end.x - 264 and Video.SET_CAP.end.x < row.end.x - 44
            and ThemeDB.fallback_font.get_string_size(Video.TITLES.fps,
                    HORIZONTAL_ALIGNMENT_LEFT, -1, 17).x <= Video.CUSTOM.position.x - row.position.x - 20,
            "custom button clears title and arrows")
    for action: String in ["custom", "cancel_cap", "set_cap"]:
        var box := Video.SET_CAP if action == "set_cap" else Video.CUSTOM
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
    var motion := InputEventMouseMotion.new()
    motion.position = Vector2(825, 441)
    motion.global_position = motion.position
    viewport.push_input(motion, true)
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
    _click(825, 441)
    _check("preview" not in menu._actions and "resolution" not in menu._actions
            and previews.is_empty(), "no size fits")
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
    var motion := InputEventMouseMotion.new()
    motion.position = Vector2(600, 330)
    motion.global_position = motion.position
    viewport.push_input(motion, true)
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
    _choices()
    await _custom_cap()
    _unavailable()
    _confirmation()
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
