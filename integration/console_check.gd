# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# Synthetic input only. Capture the signals without a host or persistent store.
const Console := preload("res://console.gd")
const Preferences := preload("res://preferences.gd")
const Bindings := preload("res://bindings.gd")
var viewport := SubViewport.new()
var panel := Console.new()
var accepted: Array[Dictionary] = []
var cancelled := 0
var failed := false

func _initialize() -> void:
    _run.call_deferred()

func _check(condition: bool, label: String) -> void:
    if not condition:
        failed = true
        push_error("Console check failed: " + label)

func _key(code: Key, unicode := 0, shift := false, echo := false, ctrl := false) -> void:
    for down in [true, false]:
        var event := InputEventKey.new()
        event.keycode = code
        event.unicode = unicode
        event.pressed = down
        event.shift_pressed = shift
        event.echo = echo
        event.ctrl_pressed = ctrl
        viewport.push_input(event, true)

func _type(value: String) -> void:
    for i in value.length():
        _key(KEY_NONE, value.unicode_at(i))

func _run_line(value: String) -> void:
    _type(value)
    _key(KEY_ENTER)

func _mouse(x: int, y: int, down: bool, double := false, button := MOUSE_BUTTON_LEFT) -> void:
    var event := InputEventMouseButton.new()
    event.position = Vector2(x, y)
    event.global_position = event.position
    event.button_index = button
    event.button_mask = MOUSE_BUTTON_MASK_LEFT if down and button == MOUSE_BUTTON_LEFT else 0
    event.pressed = down
    event.double_click = double
    viewport.push_input(event, true)

func _open(mode := "classic") -> void:
    panel.show_console(mode, Preferences.DEFAULTS, Bindings.defaults())
    panel.show()

func _empty() -> bool:
    return panel._commands.draft().is_empty() and panel._history.is_empty() and panel._lines.is_empty() \
            and panel._entry.is_empty() and panel._scratch.is_empty() and panel._matches.is_empty() \
            and panel._actions.is_empty() and panel._held.is_empty()

func _keyboard() -> void:
    _type("g_fov 13x")
    _key(KEY_HOME)
    _type("c")
    _key(KEY_END)
    _key(KEY_BACKSPACE)
    _key(KEY_LEFT)
    _type("00")
    _key(KEY_LEFT)
    _key(KEY_DELETE)
    _key(KEY_RIGHT)
    _check(panel._entry == "cg_fov 103" and panel._caret == 10, "horizontal editing")
    _key(KEY_ENTER, 0, false, true)
    _check(panel._history.is_empty(), "ignore repeat Enter")
    _key(KEY_KP_ENTER)
    _check(panel._commands.draft().fov == 103 and Preferences.DEFAULTS.fov == 90,
            "edit only the local copy")
    _type("cg_")
    _key(KEY_TAB)
    var first := panel._entry
    _key(KEY_TAB)
    _check(first.begins_with("cg_") and panel._entry != first, "cycle completions")
    _key(KEY_SHIFT, 0, true)
    _key(KEY_TAB, 0, true)
    _check(panel._entry == first, "reverse completion")
    _key(KEY_UP)
    _check(panel._entry == "cg_fov 103", "recall command")
    _key(KEY_DOWN)
    _check(panel._entry == first, "restore unfinished line")
    _key(KEY_UP)
    _key(KEY_BACKSPACE)
    _type("4")
    _key(KEY_ENTER)
    _check(panel._history == ["cg_fov 103", "cg_fov 104"], "history remains independent")
    _run_line("/ClEaR")
    _check(panel._lines.is_empty() and panel._history.size() == 2, "clear output only")
    _run_line("//done")
    _run_line("done;cancel")
    _check(accepted.is_empty() and cancelled == 0 and panel._history.size() == 2
            and ";cancel" not in " ".join(panel._lines), "no actions or echo on rejected text")
    _run_line("\\DoNe")
    _key(KEY_ESCAPE)
    _check(accepted.size() == 1 and accepted[0].fov == 104 and cancelled == 0 and _empty(),
            "one copied result, closed before next input")
    panel.hide()
    _open("live")
    _key(KEY_UP)
    _check(panel._entry.is_empty() and panel._commands.draft().fov == 90, "new session")
    _run_line("cg_fov 101")
    _key(KEY_ESCAPE, 0, false, true)
    _check(cancelled == 0, "ignore repeat Escape")
    _key(KEY_ESCAPE)
    _check(cancelled == 1 and accepted.size() == 1 and _empty(), "Escape discards edits")
    _open()
    _run_line("/CaNcEl")
    _check(cancelled == 2 and _empty(), "cancel command")

func _limits() -> void:
    _open()
    _key(KEY_V, 118, false, false, true)
    _key(KEY_INSERT, 0, true)
    _check(panel._entry.is_empty(), "ignore paste shortcuts")
    _run_line("done" + " ".repeat(92) + "extra")
    _run_line("doéne")
    _run_line("cg_fov 1é03")
    for code in range(1, 32):
        _run_line("cg_fov 1" + String.chr(code) + "03")
    _run_line("cg_fov 103" + " ".repeat(86) + "extra")
    _type("cg_fov 103é")
    _key(KEY_LEFT)
    _key(KEY_BACKSPACE)
    _key(KEY_DELETE)
    _key(KEY_END)
    _key(KEY_ENTER)
    _check(accepted.size() == 1 and cancelled == 2 and panel._history.is_empty()
            and panel._commands.draft() == Preferences.DEFAULTS and panel._entry.is_empty(),
            "unsupported or excess characters invalidate the whole attempt")
    _run_line("cg_fov 103")
    _check(panel._commands.draft().fov == 103 and panel._history == ["cg_fov 103"],
            "fresh input works after rejection")
    for i in Console.HISTORY_LIMIT + 2:
        _run_line("cg_fov " + str(80 + i))
    _check(panel._history.size() == Console.HISTORY_LIMIT and panel._history[0] == "cg_fov 82",
            "bounded history")
    for i in 7:
        _run_line("list")
    var bottom := Console.OUTPUT_LIMIT - Console.ROWS
    _check(panel._lines.size() == Console.OUTPUT_LIMIT and panel._scroll == bottom,
            "bounded scrollback follows output")
    _key(KEY_PAGEUP)
    _check(panel._scroll == bottom - Console.ROWS, "page up")
    _mouse(120, 180, true, false, MOUSE_BUTTON_WHEEL_UP)
    _mouse(120, 180, false, false, MOUSE_BUTTON_WHEEL_UP)
    _check(panel._scroll == bottom - Console.ROWS - 1, "wheel up")
    _key(KEY_PAGEDOWN)
    _key(KEY_PAGEDOWN)
    _check(panel._scroll == bottom, "page down clamps")
    _type("W".repeat(96))
    await process_frame
    _check(panel._caret == 96, "full width input")
    _key(KEY_HOME)
    await process_frame
    _key(KEY_UP)
    _type(" ")
    _key(KEY_UP)
    panel.hide()
    _key(KEY_ESCAPE)
    _check(_empty() and cancelled == 2, "hide forgets edits, history, scratch and output")

func _pointer() -> void:
    _open()
    _run_line("cg_fov 108")
    _type("he")
    _key(KEY_TAB)
    _mouse(840, 440, false)
    _mouse(840, 440, true, true)
    _mouse(840, 440, false)
    _mouse(840, 440, true)
    _mouse(705, 440, false)
    _mouse(840, 440, true)
    panel.get_window().focus_exited.emit()
    _mouse(840, 440, false)
    _check(accepted.size() == 1 and cancelled == 2 and panel._entry == "help"
            and panel._commands.draft().fov == 108 and panel._history.size() == 1,
            "ignore stale, double and crossed clicks, preserve draft on focus loss")
    _mouse(840, 440, true)
    _open("free")
    _mouse(840, 440, false)
    _check(accepted.size() == 1 and panel._entry.is_empty() and panel._matches.is_empty()
            and panel._history.is_empty(), "new profile cannot inherit a press or input")
    _mouse(705, 440, true)
    _mouse(705, 440, false)
    _check(cancelled == 3 and _empty(), "cancel button")
    panel.show_console("classic", {}, [])
    _run_line("done")
    _mouse(840, 440, true)
    _mouse(840, 440, false)
    _check(accepted.size() == 1 and panel._actions == ["cancel"], "invalid draft cannot return")
    _key(KEY_ESCAPE)
    _check(cancelled == 4, "exit invalid draft")

func _bindings() -> void:
    var saves: Array[Array] = []
    var persist := func(keys: Array) -> bool:
        saves.append(keys.duplicate())
        return true
    panel.show_console("classic", Preferences.DEFAULTS, Bindings.defaults(), Callable(), persist, true)
    _check(" ".join(panel._lines).contains("earlier controls"), "recovery warning")
    _run_line("bind J +attack")
    _run_line("done")
    _mouse(840, 440, true)
    _mouse(840, 440, false)
    _check(panel._commands.has_binding_edits() and accepted.size() == 1 and saves.is_empty(),
            "typed and clicked Done keep pending controls")
    _run_line("discardbinds")
    _check(not panel._commands.has_binding_edits() and saves.is_empty(), "discard without saving")
    _run_line("bind J +attack")
    _run_line("savebinds")
    _run_line("unbind J")
    _key(KEY_ESCAPE)
    _check(saves.size() == 1 and saves[0][15] == KEY_J and cancelled == 5 and _empty(),
            "save only confirmed changes across Escape")

func _run() -> void:
    viewport.size = Vector2i(960, 540)
    viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
    root.add_child(viewport)
    viewport.add_child(panel)
    panel.hide()
    panel.accept.connect(func(values: Dictionary) -> void: accepted.append(values))
    panel.back.connect(func() -> void: cancelled += 1)
    _open()
    await process_frame
    await process_frame
    _check(panel.size == Vector2(960, 540), "fill host")
    _keyboard()
    await _limits()
    _pointer()
    _bindings()
    viewport.size = Vector2i(1600, 720)
    panel.show_console("free", Preferences.DEFAULTS, [])
    panel.show()
    await process_frame
    _run_line("cg_fov 109")
    _mouse(1280, 590, true)
    _mouse(1280, 590, false)
    _check(accepted.size() == 2 and accepted[1].fov == 109 and _empty(),
            "scaled Done with unavailable controls")
    viewport.queue_free()
    await process_frame
    if not failed:
        print("QR_CONSOLE_OK")
    quit(1 if failed else 0)
