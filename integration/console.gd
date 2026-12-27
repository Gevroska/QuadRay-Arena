# SPDX-License-Identifier: GPL-2.0-or-later
extends "res://front.gd"

# Main thread only. The host shows this panel for one Setup draft and hides
# it on either signal. Only Setup can change active settings. Named copies
# use a separate store supplied by the host for this visit.
signal back()
signal accept(values: Dictionary)

const Commands := preload("res://commands.gd")
const Preferences := preload("res://preferences.gd")
const INPUT_LIMIT := 96
const HISTORY_LIMIT := 32
const OUTPUT_LIMIT := 160
const ROWS := 11
const ENTRY_WIDTH := 776

var _commands := Commands.new()
var _entry := ""
var _caret := 0
var _history: Array[String] = []
var _index := 0
var _scratch := ""
var _matches := PackedStringArray()
var _choice := 0
var _problem := ""

func _init() -> void:
    _begin(Page.HOME)

func show_console(mode: String, values: Dictionary, keys: Array, configs: Callable = Callable(),
        save_keys: Callable = Callable(), recovered_keys := false) -> void:
    _close()
    _add("cancel", 674, 420, 110, 46)
    if mode not in PROFILES or not _commands.open(values, keys, configs, save_keys):
        _lines.append("Settings unavailable. Cancel to return to Setup.")
        return
    _profile = mode
    _add("done", 794, 420, 114, 46)
    _lines.append("Type help for commands, list for settings or bindlist for controls.")
    _lines.append("Try cg_fov to check your view or cg_fov 103 to change it.")
    if recovered_keys:
        _lines.append("Using earlier controls after a damaged save. Check bindlist before editing.")
    if save_keys.is_valid() and not keys.is_empty():
        _lines.append("Try bind J +attack for a second fire key. Use savebinds to keep changes.")
    if configs.is_valid():
        _lines.append("writeconfig duel saves a copy now. Use configs to list copies or exec duel to load one.")

func _close() -> void:
    _commands.close()
    _profile = ""
    _history.clear()
    _reset_entry()
    _begin(Page.HOME)

# The base connects this to both visibility changes and window focus loss.
func _reset_input() -> void:
    if is_visible_in_tree():
        _release()
    else:
        _close()

func _activate(action: String) -> void:
    if action not in _actions or not is_visible_in_tree():
        return
    if action == "cancel":
        _close()
        back.emit()
    elif action == "done":
        if _commands.has_binding_edits():
            _append("Error: Use savebinds or discardbinds before leaving with Done.")
            return
        var values := _commands.draft()
        if not Preferences.valid(values):
            _append("Error: Invalid settings. Cancel to return to Setup.")
            return
        _close()
        accept.emit(values)

func _capacity() -> int:
    return ROWS

func _width(value: String) -> float:
    return ThemeDB.fallback_font.get_string_size(value, HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x

func _append(value: String) -> void:
    # A full 96-character command can be wider than one output row.
    while not value.is_empty():
        var count := value.length()
        while count > 1 and _width(value.left(count)) > 808:
            count -= 1
        _lines.append(value.left(count))
        value = value.substr(count)
        if _lines.size() > OUTPUT_LIMIT:
            _lines.pop_front()
    _scroll_by(OUTPUT_LIMIT)

func _reset_entry() -> void:
    _index = _history.size()
    _scratch = ""
    _entry = ""
    _caret = 0
    _problem = ""
    _matches.clear()

func _submit() -> void:
    # Never execute a prefix after refusing an unsupported or excess character.
    if not _problem.is_empty():
        _append("Error: " + _problem)
        _reset_entry()
        return
    var line := _entry.strip_edges()
    _reset_entry()
    if line.is_empty():
        return
    var action := line.to_lower()
    if action[0] in ["/", "\\"]:
        action = action.substr(1).strip_edges()
    if action in ["cancel", "done"]:
        _activate(action)
        return
    if action == "clear":
        _lines.clear()
        _scroll_by(0)
        return
    var output := _commands.execute(line)
    # Rejections contain a fixed diagnostic. Never echo or recall rejected text.
    if not output.is_empty() and not output[0].begins_with("Error: "):
        _append("> " + line)
        if _history.is_empty() or _history.back() != line:
            _history.append(line)
            if _history.size() > HISTORY_LIMIT:
                _history.pop_front()
        _index = _history.size()
    for row in output:
        _append(row)

func _recall(step: int) -> void:
    if _history.is_empty() or (_index == _history.size() and step > 0):
        return
    if _index == _history.size():
        _scratch = _entry
    _index = clampi(_index + step, 0, _history.size())
    _entry = _scratch if _index == _history.size() else _history[_index]
    _caret = _entry.length()

func _complete(reverse: bool) -> void:
    if _matches.is_empty():
        _matches = _commands.complete(_entry)
        if _matches.is_empty():
            return
        _choice = _matches.size() - 1 if reverse else 0
    else:
        _choice = posmod(_choice + (-1 if reverse else 1), _matches.size())
    _entry = _matches[_choice]
    _caret = _entry.length()
    _index = _history.size()

func _edit(key: Key, code: int) -> void:
    # Reject the entire attempt until Enter, even after more editing keys.
    if not _problem.is_empty():
        return
    if key == KEY_BACKSPACE and _caret > 0:
        _caret -= 1
        _entry = _entry.erase(_caret, 1)
    elif key == KEY_DELETE and _caret < _entry.length():
        _entry = _entry.erase(_caret, 1)
    elif key in [KEY_BACKSPACE, KEY_DELETE]:
        return
    elif code >= 32 and code <= 126:
        if _entry.length() >= INPUT_LIMIT:
            _problem = "Limit each command to 96 characters."
            return
        _entry = _entry.insert(_caret, String.chr(code))
        _caret += 1
    else:
        if code != 0:
            _problem = "Use printable ASCII characters only."
        return
    _index = _history.size()

func _input(event: InputEvent) -> void:
    if not is_visible_in_tree() or _actions.is_empty() or not event is InputEventKey:
        return
    get_viewport().set_input_as_handled()
    if not event.pressed or event.ctrl_pressed or event.meta_pressed or event.alt_pressed:
        return
    _release()
    var key: Key = event.keycode
    if key == KEY_ESCAPE:
        if not event.echo:
            _activate("cancel")
        return
    if "done" not in _actions:
        return
    if key == KEY_SHIFT:
        return
    if key != KEY_TAB:
        _matches.clear()
    match key:
        KEY_ENTER, KEY_KP_ENTER:
            if not event.echo:
                _submit()
        KEY_TAB:
            if not event.echo and _problem.is_empty():
                _complete(event.shift_pressed)
        KEY_UP, KEY_DOWN:
            if _problem.is_empty():
                _recall(-1 if key == KEY_UP else 1)
        KEY_PAGEUP, KEY_PAGEDOWN:
            _scroll_by(-ROWS if key == KEY_PAGEUP else ROWS)
        KEY_HOME: _caret = 0
        KEY_END: _caret = _entry.length()
        KEY_LEFT: _caret = maxi(0, _caret - 1)
        KEY_RIGHT: _caret = mini(_entry.length(), _caret + 1)
        KEY_INSERT: return
        _: _edit(key, event.unicode)

func _draw_entry() -> void:
    var box := Rect2(52, 354, 856, 46)
    draw_rect(box, Color("202129"))
    draw_rect(box, FIRE, false, 1)
    _text(Vector2(68, 383), ">", 18, FIRE, 20, false, true)
    var start := 0
    while _width(_entry.substr(start, _caret - start)) > ENTRY_WIDTH:
        start += 1
    var visible_text := _entry.substr(start)
    while _width(visible_text) > ENTRY_WIDTH:
        visible_text = visible_text.left(-1)
    if start > 0:
        _text(Vector2(84, 383), "‹", 16, STEEL, 10)
    if start + visible_text.length() < _entry.length():
        _text(Vector2(886, 383), "›", 16, STEEL, 10)
    _text(Vector2(98, 383), visible_text, 16, BONE, ENTRY_WIDTH)
    var x := 98 + _width(_entry.substr(start, _caret - start))
    draw_rect(Rect2(x, 366, 2, 22), FIRE)

func _draw() -> void:
    _gradient(Rect2(Vector2.ZERO, size), Color("191920"), INK)
    draw_set_transform(_origin(), 0, Vector2.ONE * _zoom())
    _text(Vector2(52, 50), "LOCAL CONSOLE", 30, BONE, 510, false, true)
    var label := "SETUP DRAFT" if _profile.is_empty() else "SETUP DRAFT    /    " + _profile.to_upper()
    _text(Vector2(52, 78), label, 14, FIRE, 540, false, true)
    _gradient(Rect2(52, 90, 856, 250), Color("202129"), INK)
    if _lines.size() > ROWS:
        var span := "%d–%d of %d" % [_scroll + 1, _scroll + ROWS, _lines.size()]
        _text(Vector2(772, 78), span, 14, STEEL, 136, true)
        var height := 250.0 * ROWS / _lines.size()
        draw_rect(Rect2(904, 90 + height * _scroll / ROWS, 4, height), FIRE)
    for i in mini(ROWS, _lines.size()):
        var row := _lines[_scroll + i]
        var accent := row.begins_with("> ") or row.begins_with("Error: ")
        _text(Vector2(70, 111 + i * 22), row, 16, FIRE if accent else BONE, 810)
    if "done" in _actions:
        _draw_entry()
        var status := "Done returns changes to Setup. Choose Apply there to save."
        if _commands.has_binding_edits():
            status = "Unsaved controls. Use savebinds or discardbinds before Done."
        if _matches.size() > 1:
            status = "Match %d of %d    /    Tab for next, Shift + Tab for previous" % [
                    _choice + 1, _matches.size()]
        if not _problem.is_empty():
            status = _problem + " Press Enter to discard this line."
        _text(Vector2(52, 449), status, 16,
                STEEL if _problem.is_empty() else FIRE, 610)
    for action in _actions:
        var box := _bounds[action]
        var primary := action == "done"
        var high := FIRE if primary else Color("35333a")
        var low := Color("f25224") if primary else Color("18191e")
        _gradient(box, low if _held == action else high, low)
        draw_rect(box, BONE if _focus == action else Color("585961"), false, 2)
        _text(Vector2(box.position.x, 449), action.capitalize(), 17, INK if primary else BONE,
                box.size.x, true, true)
    draw_line(Vector2(52, 484), Vector2(908, 484), Color("4a3836"), 1)
    draw_line(Vector2(52, 484), Vector2(133, 484), RED, 3)
    var hint := "ENTER    Run       TAB    Complete       Up / Down    History       PgUp / PgDn    Scroll       ESC    Cancel"
    _text(Vector2(52, 516), hint, 15, STEEL, 856)
