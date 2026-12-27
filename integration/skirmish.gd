# SPDX-License-Identifier: GPL-2.0-or-later
extends "res://arena_menu.gd"

# Main thread only. The host owns the immutable roster and menu visibility.
# It revalidates the decimal selection before creating a local match.
signal back()
signal play(request: String)
signal lan_check(arena: int, rule: int)
signal peer_selected(arena: int, rule: int)

enum Rule { FFA, TOURNAMENT, TEAM, CTF }
const RULES := ["Free For All", "Tournament", "Team Deathmatch", "Capture the Flag"]
const CODES := [0, 1, 3, 4]
const TEAMS := ["Free", "Red", "Blue"]
const ROWS := 5
const MAX_BOTS := 11

var _arenas: Array = []
var _bots: Array = []
var _matches: Array[int] = []
var _rule := Rule.FFA
var _arena := -1
var _lan_result := ""
var _cycle_maps := false
var _limits: Dictionary[String, int] = {}
var _local_team := 1
var _friendly := false
var _players: Array[Dictionary] = []
var _slot := 0
var _editing := false
var _labels: Dictionary[String, String] = {}
var _steps: Dictionary[String, int] = {}

func _init() -> void:
    _begin(Page.HOME)
    hidden.connect(func() -> void: _lan_result = "")

func show_roster(arenas: Array, bots: Array) -> void:
    clear_preview()
    _lan_result = ""
    if _limits.is_empty() or arenas != _arenas or bots != _bots:
        _arenas = arenas
        _bots = bots
        _cycle_maps = false
        _limits = {"frags": 20, "minutes": 10, "captures": 5, "warmup": 0, "open": 0}
        _local_team = 1
        _friendly = false
        _players.clear()
        _slot = 0
        if not bots.is_empty():
            _add_bot()
        _arena = -1
        for i in RULES.size():
            _filter(i)
            if not _matches.is_empty():
                break
    _editing = false
    var selected := _matches.find(_arena)
    var offset := clampi(selected, 0, maxi(0, _count() - ROWS))
    _layout("row%d" % (selected - offset), offset)

# The host restores the roster before supplying a short local file check outcome.
func show_lan_result(message: String) -> void:
    if "lan" not in _actions:
        return
    _lan_result = message
    _focus = "lan"
    _release()

# Return a snapshot of absolute catalog indices for the host's current match.
func rotation_order() -> PackedInt32Array:
    var order := PackedInt32Array()
    if not _cycle_maps or _matches.size() < 2:
        return order
    var first := _matches.find(_arena)
    if first >= 0:
        for i in _matches.size():
            order.append(_matches[(first + i) % _matches.size()])
    return order

# The host advances while this menu is hidden. Defer preview lookup to show_roster.
func select_rotated(index: int) -> bool:
    if not _cycle_maps or _matches.size() < 2 or index not in _matches:
        return false
    if index != _arena:
        clear_preview()
        _lan_result = ""
        _arena = index
    return true

func _filter(index: int) -> void:
    if index != _rule:
        _lan_result = ""
    _rule = index as Rule
    _matches.clear()
    for i in _arenas.size():
        if int(_arenas[i].modes) & (1 << index):
            _matches.append(i)
    if _arena not in _matches:
        _arena = -1 if _matches.is_empty() else _matches[0]

func _team_game() -> bool:
    return _rule in [Rule.TEAM, Rule.CTF]

func _add_bot() -> void:
    _slot = _players.size()
    var side := 3 - _local_team if _slot % 2 == 0 else _local_team
    _players.append({"bot": _slot % _bots.size(), "skill": 3, "team": side})

func _problem() -> String:
    if _arena not in _matches:
        return "No arenas support this rule."
    if _players.is_empty():
        return "No bots available."
    if _limits.minutes == 0 and (_limits.captures if _rule == Rule.CTF else _limits.frags) == 0:
        return "Set a score or time limit."
    if _team_game():
        for player in _players:
            if player.team != _local_team:
                return ""
        return "Assign a bot to the other team."
    return ""

func _request() -> String:
    var teams := _team_game()
    var fields := PackedStringArray()
    for number in [_arena, CODES[_rule], 0 if _rule == Rule.CTF else _limits.frags,
            _limits.minutes, _limits.captures if _rule == Rule.CTF else 0, _limits.warmup,
            int(teams and _friendly), _local_team if teams else 0, _limits.open, _players.size()]:
        fields.append(str(number))
    for player in _players:
        fields.append(str(player.bot))
        fields.append(str(player.skill))
        fields.append(str(player.team if teams else 0))
    return " ".join(fields)

func _capacity() -> int:
    return ROWS

func _count() -> int:
    return _players.size() if _editing else _matches.size()

func _scroll_by(step: int) -> void:
    if _count() > ROWS:
        _layout(_focus, _scroll + step)

func _button(action: String, title: String, x: int, y: int, w: int, h: int) -> void:
    _add(action, x, y, w, h)
    _labels[action] = title

func _spinner(field: String, y: int, large := false) -> void:
    for step in ([-10, -1, 1, 10] if large else [-1, 1]):
        var name_text := field + "/" + str(step)
        var x := 690 if step < 0 else 820
        if field == "skill" and step < 0:
            x = 602
        if absi(step) == 10:
            x = 642 if step < 0 else 868
        var title := "-" if step < 0 else "+"
        if absi(step) == 10:
            title += "10"
        _button(name_text, title, x, y, 40, 35)
        _steps[name_text] = step

func _layout(focus: String, offset: int) -> void:
    _begin(Page.HOME)
    _labels.clear()
    _steps.clear()
    _scroll = clampi(offset, 0, maxi(0, _count() - ROWS))
    if not _editing:
        _select_preview(_arena)
        if _arena in _matches:
            _button("direct", "Direct LAN", 614, 16, 120, 40)
            _button("lan", "Check LAN files", 742, 16, 166, 40)
        for i in RULES.size():
            _button("rule%d" % i, RULES[i], 52 + i * 216, 68, 208, 43)
    var thumbnail := not _editing and _preview != null
    for i in mini(_count(), ROWS):
        var index := _scroll + i
        var title: String = "" if _editing else _arenas[_matches[index]].title
        _button("row%d" % i, title, 52, 154 + i * 42, 208 if thumbnail else 372, 35)
    if _count() > ROWS:
        _button("previous", "Previous", 52, 364, 182, 35)
        _button("next", "Next", 242, 364, 182, 35)
    if _editing:
        _spinner("bot", 154, _bots.size() > 10)
        _spinner("skill", 196)
        if _team_game():
            _button("team", TEAMS[_players[_slot].team], 690, 238, 170, 35)
        if _players.size() + _limits.open < MAX_BOTS:
            _button("add", "Add bot", 460, 364, 216, 35)
        if _players.size() > 1:
            _button("remove", "Remove bot", 692, 364, 216, 35)
        _button("back", "Done", 52, 420, 160, 46)
    else:
        _spinner("captures" if _rule == Rule.CTF else "frags", 154, true)
        _spinner("minutes", 196, true)
        _spinner("warmup", 238, true)
        _spinner("open", 280)
        if _team_game():
            _button("friendly", "On" if _friendly else "Off", 690, 322, 170, 35)
            _button("local", TEAMS[_local_team], 690, 364, 170, 35)
        _button("back", "Back", 52, 420, 160, 46)
        if not _players.is_empty():
            _button("edit", "Bots    /    %d" % _players.size(), 220, 420, 204, 46)
        if _matches.size() >= 2:
            var mode := "Cycle" if _cycle_maps else "Off"
            _button("rotation", "Map rotation    /    " + mode, 460, 420, 228, 46)
        if _problem().is_empty():
            _button("play", "PLAY", 704, 420, 204, 46)
        if thumbnail:
            # Align with the middle row for predictable Up / Down navigation.
            _add("preview", 272, 174, 152, 163)
    _focus = focus if focus in _actions else "back"

func _change(field: String, step: int) -> void:
    match field:
        "bot":
            _players[_slot].bot = clampi(_players[_slot].bot + step, 0, _bots.size() - 1)
        "skill":
            _players[_slot].skill = clampi(_players[_slot].skill + step, 1, 5)
        "warmup":
            var seconds := clampi(_limits.warmup + step, 0, 120)
            if seconds > 0 and seconds < 5:
                seconds = 5 if step > 0 else 0
            _limits.warmup = seconds
        "open":
            _limits.open = clampi(_limits.open + step, 0, MAX_BOTS - _players.size())
        "frags", "minutes", "captures":
            _limits[field] = clampi(_limits[field] + step, 0, 99 if field == "captures" else 999)

func _activate(action: String) -> void:
    if action not in _actions:
        return
    var offset := _scroll
    if action in _steps:
        _change(action.get_slice("/", 0), _steps[action])
    elif action.begins_with("rule"):
        _filter(action.trim_prefix("rule").to_int())
        offset = _matches.find(_arena)
    elif action.begins_with("row"):
        var index := _scroll + action.trim_prefix("row").to_int()
        if _editing:
            _slot = index
        elif _arena != _matches[index]:
            _lan_result = ""
            _arena = _matches[index]
    else:
        match action:
            "direct":
                peer_selected.emit(_arena, CODES[_rule])
                return
            "lan":
                lan_check.emit(_arena, CODES[_rule])
                return
            "preview":
                _toggle_preview()
                return
            "play":
                if _problem().is_empty():
                    play.emit(_request())
                return
            "back":
                if not _editing:
                    back.emit()
                    return
                _editing = false
                _layout("edit", _matches.find(_arena))
                return
            "edit":
                _lan_result = ""
                _editing = true
                _layout("bot/1", _slot)
                return
            "previous", "next":
                _scroll_by(-ROWS if action == "previous" else ROWS)
                return
            "friendly":
                _friendly = not _friendly
            "rotation":
                _cycle_maps = not _cycle_maps
            "local":
                _local_team = 3 - _local_team
            "team":
                _players[_slot].team = 3 - _players[_slot].team
            "add":
                _add_bot()
                offset = _slot - ROWS + 1
            "remove":
                _players.remove_at(_slot)
                _slot = mini(_slot, _players.size() - 1)
                offset = _slot
    _layout(action, offset)

func _menu_input(event: InputEventKey) -> void:
    if event.keycode == KEY_ESCAPE:
        get_viewport().set_input_as_handled()
        _release()
        if not event.echo:
            _activate("back")
        return
    if event.keycode in [KEY_LEFT, KEY_RIGHT] and _focus in _steps:
        get_viewport().set_input_as_handled()
        var step := absi(_steps[_focus])
        _change(_focus.get_slice("/", 0), -step if event.keycode == KEY_LEFT else step)
        _layout(_focus, _scroll)
        return
    super._menu_input(event)

func _draw_button(action: String) -> void:
    var box := _bounds[action]
    var primary := action == "play" or (_editing and action == "back")
    var index := _slot if _editing else _matches.find(_arena)
    var chosen := (action == "rule%d" % _rule or action == "row%d" % (index - _scroll)
            or (action == "rotation" and _cycle_maps))
    var high := FIRE if primary else Color("8c291e" if chosen else "35333a")
    var low := Color("f25224") if primary else Color("47171b" if chosen else "18191e")
    _gradient(box, low if _held == action else high, low)
    var focused := action == _focus
    draw_rect(box, BONE if focused else Color("585961"), false, 2 if focused else 1)
    if chosen:
        draw_line(box.position, box.position + Vector2(0, box.size.y), FIRE, 4)
    if _editing and action.begins_with("row"):
        var slot := _scroll + action.trim_prefix("row").to_int()
        var player := _players[slot]
        _draw_bot_row(box, slot + 1, _bots[player.bot], player.skill, player.team if _team_game() else -1)
        return
    var at := Vector2(box.position.x + 4, box.get_center().y + 6)
    _text(at, _labels[action], 18 if primary else 16, INK if primary else BONE,
            box.size.x - 8, true, true)

func _field(y: int, label: String, value := "") -> void:
    _text(Vector2(460, y + 23), label, 16, BONE, 178)
    _text(Vector2(730, y + 23), value, 16, FIRE, 90, true, true)

func _duel_hint() -> String:
    if not _cycle_maps or _matches.size() < 2:
        return "Extra entrants wait for their turn to duel."
    return "Next map after 1 duel." if _players.size() == 1 else "Next map after %d duels." % _players.size()

func _draw_options() -> void:
    if _preview != null:
        _text(Vector2(272, 26), _arenas[_arena].title, 17, BONE, 330, false, true)
        _text(Vector2(272, 49), _arenas[_arena].map, 15, FIRE, 330)
    elif _arena >= 0:
        _text(Vector2(272, 47), _arenas[_arena].map, 18, FIRE, 330, false, true)
    _text(Vector2(460, 140), "MATCH SETTINGS", 14, FIRE, 168, false, true)
    var issue := _problem()
    if not issue.is_empty():
        _text(Vector2(636, 140), issue, 15, FIRE, 272, false, true)
    else:
        var closed := MAX_BOTS - _players.size() - _limits.open
        var slots := "1 closed slot" if closed == 1 else "%d closed slots" % closed
        _text(Vector2(636, 140), slots, 15, STEEL, 272)
    if _rule == Rule.CTF:
        _field(154, "Capture limit", str(_limits.captures))
    else:
        _field(154, "Frag limit", str(_limits.frags))
    _field(196, "Time limit (min)", str(_limits.minutes))
    _field(238, "Warmup (sec)", str(_limits.warmup) if _limits.warmup else "Off")
    _field(280, "Open slots", str(_limits.open))
    if _team_game():
        _field(322, "Friendly fire")
        _field(364, "Your team")
    elif _rule == Rule.TOURNAMENT:
        _text(Vector2(460, 345), _duel_hint(), 16, STEEL, 448)
    if _matches.size() < 2:
        _text(Vector2(460, 449), "Map rotation needs 2 maps", 15, STEEL, 228, true)

func _draw_editor() -> void:
    var player := _players[_slot]
    _text(Vector2(52, 96), RULES[_rule], 19, BONE, 372)
    _text(Vector2(460, 96), _bots[player.bot], 21, BONE, 448, false, true)
    _text(Vector2(460, 140), "EDIT BOT    /    %d" % (_slot + 1), 14, FIRE, 448, false, true)
    _field(154, "Bot", "%d / %d" % [player.bot + 1, _bots.size()])
    var left := _bounds["skill/-1"].end.x
    var right := _bounds["skill/1"].position.x
    _text(Vector2(460, 219), "Skill", 16, BONE, 134)
    _text(Vector2(left, 219), skill_name(player.skill), 16, FIRE, right - left, true, true)
    if _team_game():
        _field(238, "Team")
        _text(Vector2(460, 305), "Your team    /    " + TEAMS[_local_team], 16, BONE, 448)
    var hint := "Easiest    /    %s        Hardest    /    %s" % [skill_name(1), skill_name(5)]
    _text(Vector2(460, 338), hint, 16, STEEL, 448)
    if "add" not in _actions:
        _text(Vector2(460, 387), "All slots allocated", 16, STEEL, 216)
    _text(Vector2(460, 449), _problem(), 17, FIRE, 448, false, true)

func _draw() -> void:
    _gradient(Rect2(Vector2.ZERO, size), Color("191920"), INK)
    draw_set_transform(_origin(), 0, Vector2.ONE * _zoom())
    if _actions.is_empty():
        return
    if _expanded:
        _draw_expanded(_arenas[_arena].title)
        return
    _text(Vector2(52, 50), "BOTS" if _editing else "SKIRMISH", 30, BONE, 372, false, true)
    var heading := "LINEUP" if _editing else "ARENAS"
    if _count() > 0:
        heading += "    /    %d–%d of %d" % [_scroll + 1, mini(_scroll + ROWS, _count()), _count()]
    _text(Vector2(52, 140), heading, 14, FIRE, 372, false, true)
    if _editing:
        _draw_editor()
    else:
        _draw_options()
    for action in _actions:
        if action == "preview":
            _draw_preview()
        else:
            _draw_button(action)
    if _lan_result.is_empty():
        draw_line(Vector2(52, 484), Vector2(908, 484), Color("4a3836"), 1)
        draw_line(Vector2(52, 484), Vector2(133, 484), RED, 3)
    else:
        _text(Vector2(52, 490), _lan_result, 15, FIRE, 856, true, true)
    _text(Vector2(52, 516), "ESC    Back       TAB    Navigate       ENTER    Select", 15, STEEL, 405)
    if _focus == "rotation":
        var hint := "Cycle plays all %d maps in order from your selection." % _matches.size()
        _text(Vector2(460, 516), hint, 15, STEEL, 448)
    else:
        _text(Vector2(460, 516), "Left / Right    Adjust       Wheel or PgUp / PgDn    Scroll", 15, STEEL, 448)
