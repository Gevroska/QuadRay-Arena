# SPDX-License-Identifier: GPL-2.0-or-later
extends "res://front.gd"

# Main thread only. The host owns the picker, validation and storage. Supply
# player-facing messages only, and refresh even when the picker is dismissed.
signal back()
signal check(mode: String)
signal browse(mode: String)
signal cancel_check()
signal proceed(mode: String)

const SOURCES := {"free": "Included with QuadRay", "classic": "Quake III Arena", "live": "Quake Live"}
const MINT := Color("78e1be")

var _supported: Array[String] = []
var _welcome := false
var _phase := ""
var _pending := false
var _heading := ""

func _init() -> void:
    _begin(Page.HOME)

func show_content(mode: String, supported: Array, first_run: bool, phase: String, message: String) -> void:
    _begin(Page.HOME)
    mouse_default_cursor_shape = CURSOR_ARROW
    _welcome = first_run
    _pending = false
    _supported = []
    for profile in PROFILES:
        if profile in supported:
            _supported.append(profile)
    _profile = mode if mode in _supported else ""
    _phase = phase
    if phase in ["checking", "stopping"]:
        _heading = "Checking content" if phase == "checking" else "Stopping check"
        if phase == "checking":
            _add("cancel", 160, 398, 208, 52)
            _focus = "cancel"
        _wrap(message if message else "Please wait while the local files are checked.")
        return
    if _profile.is_empty() or phase not in ["choose", "error", "verified"]:
        _phase = "error"
        _heading = "Content unavailable"
        _wrap("Return to the menu and choose an available profile.")
        _focus = "back"
    else:
        var stride := floori(432.0 / _supported.size())
        for i in _supported.size():
            _add(_supported[i], 52 + i * stride, 192, stride - 8, 49)
        _heading = SOURCES[_profile]
        var bundled := _profile == "free"
        var detail := "Check the included files to get started. Free requires no purchase or separate installation."
        if not bundled:
            detail = "Choose your trusted local %s installation or check a folder you selected earlier." % _heading
        if phase == "verified":
            _heading = "Content verified"
            detail = "Try your controls before your first match." if first_run else "Continue to the menu with this profile."
        elif phase == "error":
            _heading = "Check failed"
            detail = "Check the included files again." if bundled else "Choose a trusted installation and try again."
        _wrap(message if message else detail)
        _focus = "proceed" if phase == "verified" else "check"
        _add(_focus, 52, 398, 424 if bundled else 208, 52)
        if not bundled:
            _add("browse", 268, 398, 208, 52)
    _add("back", 612, 398, 208, 52)

func _activate(action: String) -> void:
    if _pending or action not in _actions:
        return
    if action in _supported:
        show_content(action, _supported, _welcome, "choose", "")
        _focus = action
        return
    # Latch before emitting. A synchronous host response may already have
    # replaced the page by the time the signal returns.
    _pending = true
    mouse_default_cursor_shape = CURSOR_ARROW
    _release()
    match action:
        "check": check.emit(_profile)
        "browse": browse.emit(_profile)
        "cancel": cancel_check.emit()
        "proceed": proceed.emit(_profile)
        "back": back.emit()

func _input(event: InputEvent) -> void:
    if not is_visible_in_tree() or not event is InputEventKey or not event.pressed:
        return
    if event.alt_pressed or event.ctrl_pressed or event.meta_pressed:
        return
    if _pending or _phase == "stopping":
        get_viewport().set_input_as_handled()
    elif event.keycode == KEY_ESCAPE:
        get_viewport().set_input_as_handled()
        if not event.echo:
            _activate("cancel" if _phase == "checking" else "back")
    else:
        super._input(event)

func _gui_input(event: InputEvent) -> void:
    if _pending:
        return
    if event is InputEventMouseButton and event.pressed and event.double_click:
        _release()
        return
    super._gui_input(event)

func _capacity() -> int:
    return 5

func _caption(action: String) -> String:
    match action:
        "browse": return "Choose folder"
        "cancel": return "Cancel check"
        "proceed": return "Set up controls" if _welcome else "Continue to menu"
        "back": return "Skip to menu" if _welcome else "Back"
        _: return "Check again" if _phase == "error" else "Check content"

func _button(action: String) -> void:
    var box := _bounds[action]
    var primary := action in ["check", "proceed"]
    var focused := _focus == action and not _pending
    var high := FIRE if primary else Color("35333a")
    var low := Color("f25224") if primary else Color("18191e")
    _gradient(box, low if action == _held else high, low)
    draw_rect(box, BONE if focused else Color("585961"), false, 2 if focused else 1)
    _text(Vector2(box.position.x, box.get_center().y + 6), _caption(action),
            17, INK if primary else BONE, box.size.x, true, true)

func _draw() -> void:
    _gradient(Rect2(Vector2.ZERO, size), Color("191920"), INK)
    draw_set_transform(_origin(), 0, Vector2.ONE * _zoom())
    var center := Vector2(716, 208)
    _horizon(center)
    _seal(center)
    _masthead()
    var title := "WELCOME    /    CHOOSE CONTENT" if _welcome else "MANAGE CONTENT"
    _text(Vector2(52, 177), title, 16, FIRE, 424, false, true)
    if _phase in ["checking", "stopping"] and not _profile.is_empty():
        _text(Vector2(52, 229), LABEL[_profile], 28, BONE, 424, false, true)
    for action in _actions:
        if action in PROFILES:
            _plate(action)
        else:
            _button(action)
    var color := MINT if _phase == "verified" else FIRE
    _text(Vector2(52, 273), _heading.to_upper(), 16, color, 424, false, true)
    for i in mini(_lines.size(), _capacity()):
        _text(Vector2(52, 297 + 21 * i), _lines[_scroll + i], 16, BONE, 424)
    draw_rect(Rect2(0, 474, 960, 66), INK)
    draw_line(Vector2(0, 474), Vector2(960, 474), Color("4a3836"), 1)
    draw_line(Vector2(52, 474), Vector2(133, 474), RED, 3)
    var hint := "TAB    Navigate       ENTER    Select       ESC    " + _caption("back")
    if _phase in ["checking", "stopping"]:
        hint = "ESC    Cancel check" if _phase == "checking" else "Waiting for the check to stop…"
    if _lines.size() > _capacity():
        hint += "       PgUp / PgDn    Scroll"
    _text(Vector2(52, 513), hint, 15, STEEL, 650)
    _text(Vector2(716, 513), "NO DOWNLOADS", 15, FIRE, 192, true, true)
