# SPDX-License-Identifier: GPL-2.0-or-later
extends Control

# Main thread only. The host owns visibility, pointer capture and the simulation.
# Pass player-facing messages here, never paths, logs or raw exception strings.
signal preset_chosen
signal launch(profile: String, preset: String)
signal retry_storage()
signal content_requested(profile: String, preset: String)
signal setup_requested(profile: String, preset: String)
signal players_requested(profile: String, preset: String)
signal single_player(preset: String)
signal skirmish_requested(preset: String)
signal direct_requested(profile: String, preset: String)
signal demos_requested()
signal demo_requested(id: String)
signal demo_back()
signal record_requested(start: bool)
signal cancel_loading()
signal exit_game()
signal resume()
signal match_controls_requested()
signal side_requested(side: int)
signal order_requested(order: int)
signal bot_add_requested(index: int, difficulty: int, team: int)
signal bot_drop_requested(slot: int)
signal restart()
signal leave()
signal locate(profile: String)

enum Page { HOME, LOADING, FAULT, PAUSE, CONFIRM, CREDITS, ORDERS, BOTS, DEMOS }

const DESIGN := Vector2(960, 540)
const PROFILES := ["classic", "free", "live"]
const PRESETS := ["faithful", "enhanced", "rt", "path"]
const PRESET_WIDTHS := [82, 96, 108, 114]
const PRESET_PIXELS := 15
const PATH_UNAVAILABLE := "Path Tracing is unavailable on this device."
const SIDE_ACTIONS := ["join_play", "join_red", "join_blue", "spectate"]
const SIDE_STATUS := ["Playing", "Red team", "Blue team", "Spectating"]
const BOT_TEAMS := ["Free", "Red", "Blue"]
const SKILL_NAMES := ["I Can Win", "Bring It On", "Hurt Me Plenty", "Hardcore", "Nightmare!"]
const SIDE_HINT := "Requests resume play. Match rules may block a change."
const DEMO_ROWS := 8
const RECORD_LABEL := {
    "READY": "Record", "RECORDING": "Stop recording", "SAVING": "Saving demo…",
    "SAVED": "Demo saved", "FAILED": "Recording failed",
}
const LABEL := {
    "classic": "Classic", "free": "Free", "live": "Live",
    "faithful": "Faithful", "enhanced": "Enhanced", "rt": "RT Shadows", "path": "Path Tracing",
    "credits": "Credits", "content": "Content", "players": "Players", "setup": "Setup",
    "demos": "Demos", "play_demo": "Play demo", "demo_prev": "Previous", "demo_next": "Next",
    "play": "PLAY", "campaign": "Campaign", "skirmish": "Skirmish", "direct": "Direct LAN", "quit": "Quit", "retry": "Retry", "locate": "Locate content",
    "safe": "Try Faithful", "back": "Back", "resume": "Resume", "retry_storage": "Retry save folder",
    "restart": "Restart match", "match_controls": "Controls",
    "bots": "Bots", "bot_add": "Add bot", "bot_drop": "Remove bot",
    "bot_prev": "−", "bot_next": "+", "skill_prev": "−", "skill_next": "+",
    "team_prev": "−", "team_next": "+",
    "orders": "Team orders", "order0": "Claim leadership", "order1": "Follow me",
    "order2": "Camp here", "order3": "Report status", "order4": "Step down as leader",
    "order5": "Roam", "order6": "Defend our base", "order7": "Get the enemy flag",
    "join_play": "Play", "join_red": "Join Red", "join_blue": "Join Blue", "spectate": "Spectate",
    "leave": "Return to menu", "cancel": "Cancel loading",
}
const CREDIT_ROWS := [
    ["Integration", "Gevroska"],
    ["Original game", "Quake III Arena by id Software"],
    ["Engine updates", "ioquake3 contributors"],
    ["Presentation", "Godot Engine"],
    ["Libraries", "SDL and zlib"],
    ["Licenses", "NOTICE.md and COPYING"],
]
const BONE := Color("fff3dc")
const STEEL := Color("b8b9bc")
const FIRE := Color("ff9c51")
const RED := Color("ed3e29")
const INK := Color("0d0e13")

var player_labels := {}
var _page := Page.HOME
var free_only := false
var career_only := false
var path_supported := false:
    set(enabled):
        if path_supported == enabled:
            return
        path_supported = enabled
        # A device change also invalidates a held click or a pending retry.
        if not enabled and _preset == "path":
            _preset = "faithful"
        if _page == Page.HOME:
            show_home(_profile, _preset)
        else:
            _release()
var retry_catalog := false
var retry_roster := false
var _profile := "classic"
var _preset := "faithful"
var _actions: Array[String] = []
var _bounds: Dictionary[String, Rect2] = {}
var _focus := ""
var _held := ""
var _confirmation := ""
var _paused := false
var _paused_scaling := ""
var _record_status := ""
var _demo_ids: Array = []
var _demo_index := 0
var _side_rule := -1
var _current_side := -1
var _orders_available := false
var _bot_catalog: Array = []
var _lineup: Array[Vector3i] = []
var _bot_capacity := 0
var _bot_new := Vector3i.ZERO
var _bot_target := 0
var _bot_busy := false
var _match_rows: Array[PackedStringArray] = []
var _code := ""
var _lines: Array[String] = []
var _scroll := 0
var _bold := FontVariation.new()

func _init() -> void:
    process_mode = Node.PROCESS_MODE_ALWAYS
    mouse_filter = Control.MOUSE_FILTER_STOP
    _bold.base_font = ThemeDB.fallback_font
    _bold.variation_embolden = 0.7
    show_home("classic", "faithful")

func _ready() -> void:
    set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
    visibility_changed.connect(_reset_input)
    get_window().focus_exited.connect(_reset_input)

func _reset_input() -> void:
    if is_ordering() or is_managing_bots():
        show_pause()
    if (is_confirming() or _focus in SIDE_ACTIONS or _focus in ["orders", "bots", "record"]) and "resume" in _actions:
        _focus = "resume"
    _release()

func _release() -> void:
    _held = ""
    queue_redraw()

func _begin(page: Page) -> void:
    _page = page
    _demo_ids.clear()
    _demo_index = 0
    if page not in [Page.PAUSE, Page.CONFIRM, Page.ORDERS, Page.BOTS]:
        _record_status = ""
        _match_rows.clear()
        set_sides(-1, -1)
    _confirmation = ""
    _actions.clear()
    _bounds.clear()
    _lines.clear()
    _focus = ""
    _scroll = 0
    _release()

func _add(action: String, x: int, y: int, w: int, h: int) -> void:
    _actions.append(action)
    _bounds[action] = Rect2(x, y, w, h)

func show_home(profile: String, preset: String) -> void:
    _begin(Page.HOME)
    retry_catalog = false
    retry_roster = false
    _profile = profile if profile in PROFILES else "classic"
    _preset = preset if preset in PRESETS and (preset != "path" or path_supported) else "faithful"
    if career_only:
        _profile = "classic"
        _add("credits", 366, 149, 110, 39)
        _add("classic", 52, 196, 424, 49)
        var left := 52
        for i in PRESETS.size():
            _add(PRESETS[i], left, 292, PRESET_WIDTHS[i], 49)
            left += PRESET_WIDTHS[i] + 8
        if not path_supported: _actions.erase("path")
        _add("campaign", 52, 382, 312, 62)
        _add("quit", 372, 382, 104, 62)
        _add("players", 510, 354, 290, 44)
        _add("setup", 808, 354, 110, 44)
        _focus = "campaign"
        return
    _add("demos", 158, 149, 94, 39)
    _add("credits", 260, 149, 98, 39)
    _add("content", 366, 149, 110, 39)
    if free_only:
        _profile = "free"
        _add("free", 52, 196, 424, 49)
    else:
        for i in 3:
            _add(PROFILES[i], 52 + i * 144, 196, 136, 49)
    var x := 52
    for i in PRESETS.size():
        _add(PRESETS[i], x, 292, PRESET_WIDTHS[i], 49)
        x += PRESET_WIDTHS[i] + 8
    if not path_supported:
        # Keep the plate visible but out of both keyboard and pointer navigation.
        _actions.erase("path")
    if _profile == "classic":
        _add("play", 52, 382, 108, 62)
        _add("campaign", 168, 382, 108, 62)
        _add("skirmish", 284, 382, 104, 62)
        _add("quit", 396, 382, 80, 62)
    else:
        _add("play", 52, 382, 156, 62)
        _add("direct", 216, 382, 116, 62)
        _add("quit", 340, 382, 136, 62)
    _add("players", 510, 354, 290, 44)
    _add("setup", 808, 354, 110, 44)
    _focus = "play"

func is_browsing_demos() -> bool:
    return _page == Page.DEMOS

# Copy the host's validated, newest-first snapshot. Only the UTC prefix is drawn.
func show_demos(ids: Array, message: String = "") -> void:
    _begin(Page.DEMOS)
    _demo_ids = ids.slice(0, 256)
    if not message.is_empty():
        _wrap(message)
    elif _demo_ids.is_empty():
        _wrap("No demos yet. Pause a match and choose Record to save your first demo.")
    _demo_actions()

func _demo_stamp(index: int) -> String:
    var id: String = _demo_ids[index]
    return "%s-%s-%s    %s:%s:%s UTC" % [id.left(4), id.substr(4, 2), id.substr(6, 2),
            id.substr(8, 2), id.substr(10, 2), id.substr(12, 2)]

func _demo_first() -> int:
    return _demo_index - _demo_index % DEMO_ROWS

func _demo_actions() -> void:
    _actions.clear()
    _bounds.clear()
    _add("back", 52, 405, 208, 49)
    _focus = "back"
    if not _demo_ids.is_empty():
        _add("play_demo", 268, 405, 208, 49)
        var first := _demo_first()
        for i in mini(DEMO_ROWS, _demo_ids.size() - first):
            _add("demo%d" % (first + i), 512, 64 + 42 * i, 408, 36)
        if first > 0:
            _add("demo_prev", 512, 405, 200, 49)
        if first + DEMO_ROWS < _demo_ids.size():
            _add("demo_next", 720, 405, 200, 49)
        _focus = "demo%d" % _demo_index
    _release()

func _demo_page(step: int) -> void:
    var first := _demo_first() + step * DEMO_ROWS
    if first >= 0 and first < _demo_ids.size():
        _demo_index = first
        _demo_actions()

func _activate_demo(action: String) -> void:
    if not is_visible_in_tree():
        return
    match action:
        "back": demo_back.emit()
        "demo_prev": _demo_page(-1)
        "demo_next": _demo_page(1)
        "play_demo": demo_requested.emit(_demo_ids[_demo_index])
        _:
            _demo_index = action.trim_prefix("demo").to_int()
            _focus = "play_demo"
            _release()

func show_loading(message: String, cancellable: bool = true) -> void:
    _begin(Page.LOADING)
    _wrap(message)
    if cancellable:
        _add("cancel", 268, 394, 208, 49)
        _focus = "cancel"

# Preserve focus and any held Cancel press while the decoder advances.
func update_loading(message: String) -> void:
    if _page != Page.LOADING: return
    _lines.clear()
    _scroll = 0
    _wrap(message)
    queue_redraw()

func show_fault(code: String, message: String, catalog := false, roster := false) -> void:
    retry_roster = roster
    retry_catalog = catalog
    _begin(Page.FAULT)
    _code = code.left(24).replace("\n", " ")
    _wrap(message)
    if _code == "STORAGE_INIT":
        _add("retry_storage", 52, 334, 424, 49)
        _add("quit", 52, 394, 424, 49)
        _focus = "retry_storage"
        return
    if _code == "PROFILE_READ":
        _add("players", 52, 334, 424, 49)
        _add("retry", 52, 394, 208, 49)
        _add("back", 268, 394, 208, 49)
        _focus = "players"
        return
    # A failed child exit is latched until the player process exits. Changing
    # renderer or content cannot recover it. A recording cannot be resubmitted.
    if _code == "STOP_FAILED":
        _add("quit", 52, 334, 424, 49)
        _focus = "quit"
        return
    if _code == "DEMO_WRITE":
        if catalog or roster: _add("retry", 52, 334, 424, 49)
        _add("back", 52, 394, 424, 49)
        _focus = "retry" if catalog or roster else "back"
        return
    if _profile == "free":
        _add("retry", 52, 334, 424, 49)
    else:
        _add("retry", 52, 334, 208, 49)
        if not career_only: _add("locate", 268, 334, 208, 49)
    _add("safe", 52, 394, 208, 49)
    _add("back", 268, 394, 208, 49)
    _focus = "retry"

# Only the host can report an applied pause. Changing pages never implies one.
func set_paused(applied: bool, route := "", sizes := Vector4i.ZERO) -> void:
    var scaling := ""
    if applied and sizes.x > 0 and sizes.y > 0 and sizes.z >= sizes.x and sizes.w >= sizes.y:
        if route in ["DLSS SR", "DLSS RR", "Trace", "SR requested"]:
            scaling = "%s  %dx%d to %dx%d" % [route, sizes.x, sizes.y, sizes.z, sizes.w]
        elif route in ["SR unconfirmed", "RR unconfirmed"]:
            scaling = "%s  %d×%d → %d×%d" % [route, sizes.x, sizes.y, sizes.z, sizes.w]
        elif (route.left(3) in ["SR ", "RR "] and route.substr(3) in ["unavailable", "size mismatch",
                "setup failed", "recording failed", "frame failed", "binding failed"]):
            scaling = "Native denoising (%s)" % route
    if scaling != _paused_scaling:
        _paused_scaling = scaling
        queue_redraw()
    if _paused != applied:
        _paused = applied
        if not applied:
            _record_status = ""
            _orders_available = false
            _forget_lineup()
        if is_ordering() or is_managing_bots():
            show_pause()
        elif _page == Page.PAUSE:
            _pause_actions()
        queue_redraw()

func _pause_status() -> String:
    if not _paused: return "Gameplay continues while this menu is open."
    if _paused_scaling.is_empty(): return "Match paused."
    return "Paused  /  " + _paused_scaling

# A fresh host report is required for every confirmed pause.
func set_demo_recording(status: String) -> void:
    if not _paused or status not in RECORD_LABEL:
        status = ""
    if status != _record_status:
        _record_status = status
        if _page == Page.PAUSE:
            _pause_actions()

# The host supplies the local player's actual side. Keep the snapshot through
# temporary pause loss, but never offer a change until the pause is applied.
func set_sides(rule: int, current: int) -> void:
    if _profile != "classic" or not ((rule in [0, 1] and current in [0, 3])
            or (rule in [3, 4] and current in [1, 2, 3])):
        rule = -1
        current = -1
    if rule == _side_rule and current == _current_side:
        return
    _side_rule = rule
    _current_side = current
    _orders_available = false
    _forget_lineup()
    if is_ordering() or is_managing_bots():
        show_pause()
    elif _page == Page.PAUSE and _paused:
        if _focus in SIDE_ACTIONS:
            _focus = "resume"
        _pause_actions()

# The host reports friendly bots after set_sides and withdraws access on epoch loss.
func set_orders(available: bool) -> void:
    available = (available and _paused and _profile == "classic"
            and _side_rule in [3, 4] and _current_side in [1, 2])
    if available == _orders_available:
        return
    _orders_available = available
    if is_ordering():
        show_pause()
    elif _page == Page.PAUSE:
        _pause_actions()

# Copy the host's display snapshot before opening a match page.
# An empty snapshot restores the seal. Ignore malformed or excess rows.
func set_match_info(rows: Array[String]) -> void:
    _match_rows.clear()
    for i in mini(7, rows.size()):
        var fields := rows[i].split("\t")
        if fields.size() != 2 or fields[0].is_empty() or fields[1].is_empty():
            continue
        if "\n" in rows[i] or "\r" in rows[i]:
            continue
        fields[0] = _fit_field(fields[0].left(14), 132)
        fields[1] = _fit_field(fields[1].left(48), 218)
        _match_rows.append(fields)
    queue_redraw()

# Only campaign screens use the original all-caps fifth difficulty.
func skill_name(level: int, campaign := false) -> String:
    if level < 1 or level > SKILL_NAMES.size():
        return ""
    return "NIGHTMARE!" if campaign and level == 5 else SKILL_NAMES[level - 1]

func _fit_field(value: String, width: float) -> String:
    var font := ThemeDB.fallback_font
    if font.get_string_size(value, HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x <= width:
        return value
    for length in range(value.length() - 1, -1, -1):
        var shortened := value.left(length) + "…"
        if font.get_string_size(shortened, HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x <= width:
            return shortened
    return ""

func show_pause() -> void:
    _begin(Page.PAUSE)
    _pause_actions()

func _pause_actions() -> void:
    _actions.clear()
    _bounds.clear()
    if _paused and not _record_status.is_empty():
        _bounds["record"] = Rect2(268, 149, 208, 34)
        if _record_status in ["READY", "RECORDING"]:
            _actions.append("record")
    var extra := int(_orders_available) + int(not _lineup.is_empty())
    _add("resume", 52, 214, 424 - 144 * extra, 62)
    if not _lineup.is_empty():
        _add("bots", 196 if _orders_available else 340, 214, 136, 62)
    if _orders_available:
        _add("orders", 340, 214, 136, 62)
    _add("restart", 52, 287, 208 if _paused else 424, 49)
    if _paused:
        _add("match_controls", 268, 287, 208, 49)
    _add("leave", 52, 347, 280, 49)
    _add("quit", 340, 347, 136, 49)
    if _paused and _current_side >= 0:
        var choices := [1, 2, 3] if _side_rule >= 3 else [0, 3]
        choices.erase(_current_side)
        for i in choices.size():
            _add(SIDE_ACTIONS[choices[i]], 196 + i * 144, 405, 280 if choices.size() == 1 else 136, 49)
    if _focus not in _actions:
        _focus = "resume"
    # A release over a reshaped row must not trigger the replacement action.
    _release()

func is_ordering() -> bool:
    return _page == Page.ORDERS

func _show_orders() -> void:
    _begin(Page.ORDERS)
    var orders := [0, 1, 2, 3, 4, 5] if _side_rule == 3 else [0, 1, 2, 3, 4, 6, 7]
    for i in orders.size():
        _add("order%d" % orders[i], 52 + (i % 2) * 216, 214 + (i >> 1) * 60, 208, 49)
    if _side_rule == 3:
        _add("back", 52, 394, 424, 49)
    else:
        _add("back", 268, 394, 208, 49)
    _focus = "back"

func is_managing_bots() -> bool:
    return _page == Page.BOTS

func _forget_lineup() -> void:
    _bot_catalog = []
    _lineup = []
    _bot_capacity = 0

# The host replaces this snapshot on any revision or context change. Borrow
# the immutable catalog only for this pause. Each row is index, skill, team.
func has_lineup(catalog: Array) -> bool:
    return not _lineup.is_empty() and is_same(catalog, _bot_catalog)

func set_lineup(catalog: Array, rows: Array[Vector3i], capacity: int) -> void:
    _forget_lineup()
    if _paused and _current_side >= 0 and not rows.is_empty():
        _bot_catalog = catalog
        _lineup = rows
        _bot_capacity = capacity
    if is_managing_bots():
        show_pause()
    elif _page == Page.PAUSE:
        _pause_actions()

func can_drop_bot(slot: int) -> bool:
    if slot < 0 or slot >= _lineup.size() or _lineup.size() <= 1:
        return false
    if _current_side not in [1, 2]:
        return true
    for i in _lineup.size():
        if i != slot and _lineup[i].z != _current_side:
            return true
    return false

func _show_bots() -> void:
    _begin(Page.BOTS)
    var team := 0 if _side_rule < 3 else (2 if _current_side == 1 else 1)
    _bot_new = Vector3i(0, 3, team)
    _bot_target = 0
    _bot_busy = false
    _focus = "back"
    _bot_actions()

func _bot_actions() -> void:
    _actions.clear()
    _bounds.clear()
    if _lineup.size() < _bot_capacity:
        for i in (3 if _side_rule >= 3 else 2):
            var field: String = ["bot", "skill", "team"][i]
            _add(field + "_prev", 52, 214 + 47 * i, 46, 38)
            _add(field + "_next", 430, 214 + 47 * i, 46, 38)
        _add("bot_add", 268, 405, 208, 49)
    for i in _lineup.size():
        _add("slot%d" % i, 512, 64 + 30 * i, 408, 26)
    if can_drop_bot(_bot_target):
        _add("bot_drop", 512, 405, 408, 49)
    _add("back", 52, 405, 208 if "bot_add" in _actions else 424, 49)
    _release()

func lineup_busy() -> void:
    _bot_busy = true
    _focus = "back"
    _release()

func _activate_bot(action: String) -> void:
    if not is_visible_in_tree() or _lineup.is_empty():
        return
    _bot_busy = false
    _release()
    var step := -1 if action.ends_with("_prev") else 1
    match action:
        "back":
            show_pause()
            _focus = "bots"
        "bot_prev", "bot_next":
            _bot_new.x = posmod(_bot_new.x + step, _bot_catalog.size())
        "skill_prev", "skill_next":
            _bot_new.y = clampi(_bot_new.y + step, 1, 5)
        "team_prev", "team_next":
            _bot_new.z = 3 - _bot_new.z
        "bot_add":
            bot_add_requested.emit(_bot_new.x, _bot_new.y, _bot_new.z)
        "bot_drop":
            bot_drop_requested.emit(_bot_target)
        _:
            _bot_target = action.trim_prefix("slot").to_int()
            _bot_actions()

func is_confirming() -> bool:
    return _page == Page.CONFIRM

func show_confirmation(action: String) -> void:
    if action not in ["restart", "leave", "quit"]:
        show_pause()
        return
    _begin(Page.CONFIRM)
    _confirmation = action
    # Keep both buttons clear of the actions that open this page.
    _add("resume", 52, 405, 244, 49)
    _add(action, 304, 405, 172, 49)
    _focus = "resume"

func _wrap(message: String) -> void:
    var font := ThemeDB.fallback_font
    for paragraph in message.split("\n"):
        var line := ""
        for word in paragraph.split(" ", false):
            var candidate: String = word if line.is_empty() else line + " " + word
            if font.get_string_size(candidate, HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x <= 416:
                line = candidate
                continue
            if not line.is_empty():
                _lines.append(line)
            line = ""
            for letter in word:
                if font.get_string_size(line + letter, HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x > 416:
                    _lines.append(line)
                    line = ""
                line += letter
        _lines.append(line)

func _capacity() -> int:
    return 4 if _page in [Page.FAULT, Page.DEMOS] else 7

func _scroll_by(step: int) -> void:
    _scroll = clampi(_scroll + step, 0, maxi(0, _lines.size() - _capacity()))
    queue_redraw()

func _activate(action: String) -> void:
    if action not in _actions:
        return
    if is_browsing_demos():
        _activate_demo(action)
        return
    if is_managing_bots():
        _activate_bot(action)
        return
    if is_ordering():
        if not is_visible_in_tree() or not _orders_available:
            return
        if action == "back":
            show_pause()
            _focus = "orders"
        else:
            # Only the host may resume after it accepts a request.
            order_requested.emit(action.trim_prefix("order").to_int())
        return
    if is_confirming():
        # Consume this decision once. Signal handlers still need the page identity.
        _actions.clear()
        _bounds.clear()
        _focus = ""
        _release()
    if action in PROFILES:
        show_home(action, _preset)
        _focus = action
    elif action == "credits" and _page == Page.HOME:
        _begin(Page.CREDITS)
        _add("back", 52, 405, 208, 49)
        _focus = "back"
    elif action == "content":
        content_requested.emit(_profile, _preset)
    elif action == "setup":
        setup_requested.emit(_profile, _preset)
    elif action == "players":
        players_requested.emit(_profile, _preset)
    elif action == "demos" and is_visible_in_tree():
        demos_requested.emit()
    elif action == "direct" and _page == Page.HOME:
        direct_requested.emit(_profile, _preset)
    elif action == "skirmish":
        skirmish_requested.emit(_preset)
    elif action == "campaign":
        single_player.emit(_preset)
    elif action in PRESETS:
        _preset = action
        preset_chosen.emit()
    elif action == "back":
        var from_credits := _page == Page.CREDITS
        show_home(_profile, _preset)
        if from_credits:
            _focus = "credits"
    elif action == "cancel":
        # Send one request. The host decides when it is safe to leave this page.
        _actions.clear()
        _bounds.clear()
        _focus = ""
        _release()
        cancel_loading.emit()
    elif action == "retry_storage":
        retry_storage.emit()
    elif action in ["play", "retry", "safe"]:
        if action == "safe":
            _preset = "faithful"
            if retry_catalog: preset_chosen.emit()
        if retry_roster: skirmish_requested.emit(_preset)
        elif retry_catalog: single_player.emit(_preset)
        else: launch.emit(_profile, _preset)
    elif action == "locate":
        locate.emit(_profile)
    elif action == "resume":
        resume.emit()
    elif action == "record" and _page == Page.PAUSE and _paused and is_visible_in_tree():
        record_requested.emit(_record_status == "READY")
    elif action == "match_controls" and _page == Page.PAUSE and _paused:
        match_controls_requested.emit()
    elif action == "orders" and _orders_available and is_visible_in_tree():
        _show_orders()
    elif action == "bots" and not _lineup.is_empty() and is_visible_in_tree():
        _show_bots()
    elif action in SIDE_ACTIONS and _page == Page.PAUSE and _paused and is_visible_in_tree():
        side_requested.emit(SIDE_ACTIONS.find(action))
    elif action == "restart":
        restart.emit()
    elif action == "leave":
        leave.emit()
    elif action == "quit":
        exit_game.emit()

func _move_row(direction: int) -> void:
    var start := _bounds[_focus].get_center()
    var best := INF
    for action in _actions:
        var target := _bounds[action].get_center()
        # The editor and the lineup use different row heights.
        if is_managing_bots() and (target.x < 512) != (start.x < 512):
            continue
        var offset := target - start
        if offset.y * direction <= 0:
            continue
        var distance := absf(offset.y) * DESIGN.x + absf(offset.x)
        if distance < best:
            _focus = action
            best = distance

func _input(event: InputEvent) -> void:
    if not is_visible_in_tree() or not event is InputEventKey or not event.pressed:
        return
    if event.alt_pressed or event.ctrl_pressed or event.meta_pressed:
        return
    var key: Key = event.keycode
    if key not in [KEY_ESCAPE, KEY_PAGEUP, KEY_PAGEDOWN, KEY_ENTER, KEY_KP_ENTER,
            KEY_SPACE, KEY_TAB, KEY_LEFT, KEY_RIGHT, KEY_UP, KEY_DOWN]:
        return
    get_viewport().set_input_as_handled()
    if key in [KEY_PAGEUP, KEY_PAGEDOWN]:
        if is_browsing_demos() and not _demo_ids.is_empty():
            _demo_page(-1 if key == KEY_PAGEUP else 1)
            return
        if is_managing_bots() and "bot_add" in _actions:
            _release()
            _bot_busy = false
            _bot_new.x = clampi(_bot_new.x + (-10 if key == KEY_PAGEUP else 10), 0, _bot_catalog.size() - 1)
            return
        _scroll_by(-_capacity() if key == KEY_PAGEUP else _capacity())
        return
    if _actions.is_empty():
        return
    _release()
    match key:
        KEY_ESCAPE:
            if not event.echo and _page == Page.PAUSE:
                resume.emit()
            elif not event.echo and is_confirming():
                _activate("resume")
            elif not event.echo and _page == Page.LOADING:
                _activate("cancel")
            elif not event.echo and _page in [Page.FAULT, Page.CREDITS, Page.ORDERS, Page.BOTS, Page.DEMOS]:
                _activate("back")
        KEY_ENTER, KEY_KP_ENTER, KEY_SPACE:
            if not event.echo:
                _activate(_focus)
        KEY_UP, KEY_DOWN:
            _move_row(-1 if key == KEY_UP else 1)
        KEY_TAB, KEY_LEFT, KEY_RIGHT:
            var back: bool = key == KEY_LEFT or (key == KEY_TAB and event.shift_pressed)
            var next := _actions.find(_focus) + (-1 if back else 1)
            _focus = _actions[posmod(next, _actions.size())]

func _zoom() -> float:
    return maxf(0.001, minf(size.x / DESIGN.x, size.y / DESIGN.y))

func _origin() -> Vector2:
    return (size - DESIGN * _zoom()) * 0.5

func _gui_input(event: InputEvent) -> void:
    if not event is InputEventMouse:
        return
    # A second click can land on an unrelated action after a page change.
    # Confirm Restart overlaps Cancel while loading and Back on a recording failure.
    if (_page in [Page.HOME, Page.LOADING, Page.FAULT, Page.PAUSE, Page.CONFIRM, Page.ORDERS, Page.BOTS, Page.DEMOS]
            and event is InputEventMouseButton and event.double_click and event.pressed
            and event.button_index == MOUSE_BUTTON_LEFT):
        _release()
        return
    var point: Vector2 = (event.position - _origin()) / _zoom()
    var hit := ""
    for action in _actions:
        if _bounds[action].has_point(point):
            hit = action
            break
    # A release carried over from a previous page cannot change focus or confirm.
    if event is InputEventMouseButton and not event.pressed:
        if event.button_index == MOUSE_BUTTON_LEFT and not _held.is_empty():
            var activate: bool = _held == hit
            _release()
            if activate:
                _focus = hit
                _activate(hit)
        return
    mouse_default_cursor_shape = CURSOR_ARROW if hit.is_empty() else CURSOR_POINTING_HAND
    if not hit.is_empty() and _focus != hit:
        _focus = hit
        queue_redraw()
    if event is InputEventMouseButton:
        if event.button_index == MOUSE_BUTTON_LEFT:
            _held = hit
            queue_redraw()
        elif event.button_index in [MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN]:
            var step := -1 if event.button_index == MOUSE_BUTTON_WHEEL_UP else 1
            if is_browsing_demos() and point.x >= 512:
                _demo_page(step)
            else:
                _scroll_by(step)

func _text(at: Vector2, value: String, pixels: int, color: Color, width: float,
        centered := false, bold := false) -> void:
    var font: Font = _bold if bold else ThemeDB.fallback_font
    var align := HORIZONTAL_ALIGNMENT_CENTER if centered else HORIZONTAL_ALIGNMENT_LEFT
    draw_string(font, at, value, align, width, pixels, color)

func _gradient(box: Rect2, top: Color, bottom: Color) -> void:
    var p := box.position
    var e := box.end
    draw_polygon(PackedVector2Array([p, Vector2(e.x, p.y), e, Vector2(p.x, e.y)]),
            PackedColorArray([top, top, bottom, bottom]))

# Reserve the difficulty and team columns before fitting a variable-length bot name.
func _draw_bot_row(box: Rect2, number: int, bot: String, level: int, team: int) -> void:
    var y := box.get_center().y + 6
    var name_x := box.position.x + 40
    var skill_x := box.end.x - (196 if team >= 0 else 144)
    var name_width := skill_x - name_x - 8
    _text(Vector2(box.position.x + 8, y), str(number), 16, FIRE, 24, true, true)
    _text(Vector2(name_x, y), _fit_field(bot, name_width), 16, BONE, name_width)
    _text(Vector2(skill_x, y), skill_name(level), 16, BONE, 136)
    if team >= 0:
        _text(Vector2(box.end.x - 52, y), BOT_TEAMS[team], 16, BONE, 44)

func _plate(action: String) -> void:
    var box := _bounds[action]
    var p := box.position
    var e := box.end
    var primary := action in ["play", "resume", "retry", "retry_storage", "play_demo"]
    var chosen := action == _profile or action == _preset
    if is_managing_bots():
        chosen = action == "slot%d" % _bot_target
    elif is_browsing_demos():
        chosen = action == "demo%d" % _demo_index
    var focused := action == _focus
    var high := Color("35333a") if focused else Color("26272e")
    var low := Color("18191e")
    if chosen:
        high = Color("8c291e")
        low = Color("47171b")
    if primary:
        high = Color("ffb260") if focused else FIRE
        low = Color("f25224")
    if action == _held:
        high = low
    var shape := PackedVector2Array([p + Vector2(8, 0), Vector2(e.x, p.y),
        e - Vector2(0, 8), e - Vector2(8, 0), Vector2(p.x, e.y), p + Vector2(0, 8)])
    draw_polygon(shape, PackedColorArray([high, high, low, low, low, high]))
    shape.append(shape[0])
    draw_polyline(shape, FIRE if chosen or primary else Color("585961"), 1.0, true)
    if focused:
        draw_polyline(shape, BONE, 2.0, true)
        draw_line(p + Vector2(-4, 10), Vector2(p.x - 4, e.y - 7), FIRE, 3)
    if action == "record":
        var color := BONE if action in _actions else STEEL
        if _record_status == "FAILED":
            color = FIRE
        _text(Vector2(p.x, p.y + 23), RECORD_LABEL[_record_status], 16, color, box.size.x, true, true)
        return
    if is_browsing_demos() and action.begins_with("demo") and not action.begins_with("demo_"):
        var index := action.trim_prefix("demo").to_int()
        _text(Vector2(524, p.y + 24), "#%d" % (index + 1), 16, FIRE, 56, true, true)
        _text(Vector2(600, p.y + 24), _demo_stamp(index), 16, BONE, 304)
        return
    if is_managing_bots() and action.begins_with("slot"):
        var index := action.trim_prefix("slot").to_int()
        var row := _lineup[index]
        _draw_bot_row(box, index + 1, _bot_catalog[row.x], row.y, row.z)
        return
    if chosen:
        var mark := Vector2(box.get_center().x, e.y - 3)
        draw_line(mark - Vector2(14, 0), mark + Vector2(14, 0), FIRE, 3)
    var pixels := 24 if action == "play" else (19 if primary else 16)
    if action in PRESETS:
        pixels = PRESET_PIXELS
    var pos := Vector2(p.x, box.get_center().y + pixels * 0.35)
    var title: String = "Keep playing" if is_confirming() and action == "resume" else LABEL[action]
    if _page == Page.FAULT and action == "quit": title = "Exit game"
    if _page == Page.FAULT and action == "retry" and _code == "DEMO_WRITE":
        title = "Return to Skirmish" if retry_roster else "Return to Campaign"
    if action == "bot_drop":
        title += " #%d" % (_bot_target + 1)
    if action == "players":
        var label: String = player_labels.get(_profile, "Player")
        title = "Choose player" if _page == Page.FAULT else "Players    /    " + (label if label.length() <= 12 else label.left(11) + "…")
    var ink := INK if primary else BONE
    _text(pos, title, pixels, ink if action in _actions else STEEL, box.size.x, true, true)
    if primary and box.size.x >= 140:
        for i in 3:
            var tip := Vector2(e.x - 40 + i * 8, box.get_center().y)
            draw_polyline(PackedVector2Array([tip - Vector2(5, 7), tip, tip + Vector2(-5, 7)]),
                    Color(INK, 0.45 + i * 0.25), 3.0, true)

# The skyline, buttresses and radial seal are drawn in the same 960 x 540
# coordinate space as hit testing. Static pages redraw only when UI state changes.
func _spire(base: Vector2, height: float, half_width: float, lit: bool) -> void:
    var apex := base - Vector2(0, height)
    var ledge := apex + Vector2(0, height * 0.38)
    var side := Vector2(half_width, 0)
    var wall := Color("1a161e") if lit else Color("100f16")
    draw_colored_polygon(PackedVector2Array([base - side, ledge - side,
            apex, ledge + side, base + side]), wall)
    draw_colored_polygon(PackedVector2Array([base, ledge, apex, ledge + side,
            base + side]), Color("321920") if lit else Color("20151c"))
    draw_line(ledge - side, ledge + side, INK, 5)
    draw_line(ledge - side, apex, Color("9b3327") if lit else Color("45242c"), 1, true)
    if lit:
        for i in range(-1, 2):
            var window := ledge + Vector2(i * half_width * 0.5, 12 + absi(i) * 7)
            draw_line(window, window + Vector2(0, height * 0.18), Color("a83221"), 2)

func _horizon(center: Vector2) -> void:
    for i in range(36, 0, -1):
        draw_circle(center, 90 + 6 * i, Color(0.94, 0.11, 0.045, 0.036))
    for i in 23:
        var x := 486 + 21 * i
        _spire(Vector2(x, 427), 84 + (i * 73) % 126, 14, false)
    for side in [-1, 1]:
        for i in 3:
            var edge := center.x + float(side) * (161 + 31 * i)
            _spire(Vector2(edge, 464), 226 + 77 * i, 19, true)
        var pillar := center + Vector2(float(side) * 213, 250)
        _spire(pillar, 304, 24, false)
        for i in 3:
            var from := pillar - Vector2(0, 164 - 16 * i)
            var to := from + Vector2(-float(side) * 117, 114)
            draw_line(from, to, Color("110f15"), 10, true)
            draw_line(from, to, Color("58242a"), 1, true)
    _gradient(Rect2(464, 342, 496, 130), Color(INK, 0), INK)
    for i in 74:
        var spark := Vector2(503 + (i * 67) % 451, 34 + (i * i * 13) % 361)
        draw_line(spark, spark + Vector2(1, -2 - i % 4), Color(FIRE, 0.26), 1, true)

func _seal(c: Vector2) -> void:
    draw_circle(c, 158, Color("260e14"))
    draw_circle(c, 155, RED, false, 2, true)
    draw_circle(c, 150, Color("09090e"))
    draw_circle(c, 147, Color("51212a"), false, 1, true)
    for i in 96:
        var v := Vector2.from_angle(i * TAU / 96.0)
        var major := i % 4 == 0
        draw_line(c + v * (130 if major else 137), c + v * 144,
                FIRE if major else Color("a05342"), 2 if major else 1, true)
    for i in 12:
        var angle := i * TAU / 12.0
        draw_arc(c, 124, angle + 0.025, angle + 0.5, 16, Color("55212b"), 7, true)
        draw_arc(c, 127, angle + 0.025, angle + 0.5, 16, RED, 1.5, true)
    draw_circle(c, 116, Color("210e16"))
    for i in range(18, 0, -1):
        draw_circle(c, 25 + i * 5, Color(0.98, 0.18, 0.04, 0.08))
    for i in 4:
        var axis := Vector2.from_angle(i * TAU / 4.0)
        var tangent := axis.orthogonal()
        var tip := c + axis * 174
        var foot := c + axis * 32
        var shoulder := foot + tangent * 38 + axis * 24
        var heel := foot + tangent * 25
        draw_colored_polygon(PackedVector2Array([tip, shoulder, heel, foot]), INK)
        draw_polygon(PackedVector2Array([tip, shoulder, foot]),
                PackedColorArray([BONE, FIRE, RED]))
        draw_colored_polygon(PackedVector2Array([tip, foot, foot - tangent * 16]),
                Color("90221c"))
        draw_line(tip, foot, BONE, 2, true)
        var bar := c + axis * 82 - tangent * 19
        draw_line(bar, bar + tangent * 37 - axis * 11, INK, 5, true)
        var facet := (axis + tangent).normalized()
        draw_line(c + facet * 66, c + facet * 110, Color("df572c"), 2, true)
    for i in 3:
        var r := float(27 - i * 9)
        var x := Vector2(r, 0)
        var y := Vector2(0, r)
        draw_colored_polygon(PackedVector2Array([c + x, c + y, c - x, c - y]),
                [FIRE, INK, BONE][i])

func _masthead() -> void:
    # A cut-metal wordmark built from a shared 44 by 46 stroke grid.
    var glyphs := {
        "Q": [0, 8, 8, 0, 36, 0, 44, 8, 44, 38, 36, 46, 8, 46, 0, 38, 0, 8],
        "U": [0, -5, 0, 38, 8, 46, 36, 46, 44, 38, 44, -5],
        "A": [0, 51, 0, 9, 9, 0, 35, 0, 44, 9, 44, 51],
        "D": [0, -5, 0, 46, 34, 46, 44, 36, 44, 10, 34, 0, 0, 0],
        "R": [0, 51, 0, 0, 35, 0, 44, 8, 44, 17, 35, 25, 0, 25],
        "Y": [-1, -3, 22, 23, 45, -3],
    }
    for i in 7:
        var glyph := "QUADRAY"[i]
        var origin := Vector2(58 + i * 61, 54)
        var points := PackedVector2Array()
        var coords: Array = glyphs[glyph]
        for j in range(0, coords.size(), 2):
            points.append(origin + Vector2(coords[j], coords[j + 1]))
        var color := BONE if i < 4 else FIRE
        draw_polyline(points, color, 10, true)
        if glyph == "A":
            draw_line(origin + Vector2(0, 27), origin + Vector2(44, 27), color, 9)
        elif glyph == "Q":
            draw_line(origin + Vector2(25, 29), origin + Vector2(48, 52), color, 8, true)
        elif glyph == "R":
            draw_line(origin + Vector2(22, 24), origin + Vector2(44, 48), color, 10, true)
        elif glyph == "Y":
            draw_line(origin + Vector2(22, 20), origin + Vector2(22, 51), color, 10)
    draw_line(Vector2(52, 130), Vector2(177, 130), RED, 2)
    draw_line(Vector2(351, 130), Vector2(476, 130), RED, 2)
    for i in 5:
        _text(Vector2(194 + i * 30, 137), "ARENA"[i], 18, BONE, 20, true, true)

func _server_panel() -> void:
    var height := 70 + 38 * _match_rows.size()
    var top := 224 - height * 0.5
    _gradient(Rect2(512, top, 408, height), Color("26272e"), Color("13141a"))
    draw_rect(Rect2(512, top, 408, height), Color("585961"), false, 1)
    draw_rect(Rect2(512, top, 81, 3), RED)
    _text(Vector2(532, top + 36), "Local server", 22, FIRE, 320, false, true)
    for i in 3:
        var y := top + 19 + i * 8
        draw_rect(Rect2(878, y, 22, 5), STEEL)
        draw_rect(Rect2(881, y + 1, 3, 3), INK)
    for i in _match_rows.size():
        var y := top + 56 + i * 38
        draw_line(Vector2(532, y), Vector2(900, y), Color("45454d"), 1)
        _text(Vector2(532, y + 25), _match_rows[i][0], 16, STEEL, 132)
        _text(Vector2(682, y + 25), _match_rows[i][1], 16, BONE, 218)

func _bots_panel() -> void:
    _text(Vector2(512, 46), "CURRENT BOTS    /    Select a bot to remove", 16, FIRE, 408, false, true)
    var status := "BOTS    /    %d of %d slots used" % [_lineup.size(), _bot_capacity]
    _text(Vector2(52, 171), status, 18, FIRE, 424, false, true)
    _text(Vector2(52, 197), SIDE_STATUS[_current_side] + "    /    Changes resume play.", 16, BONE, 424)
    if "bot_add" in _actions:
        var name_text := _fit_field("%d / %d    %s" % [
                _bot_new.x + 1, _bot_catalog.size(), _bot_catalog[_bot_new.x]], 308)
        _text(Vector2(106, 239), name_text, 16, BONE, 316, true)
        _text(Vector2(106, 286), "Skill    /    " + skill_name(_bot_new.y), 16, BONE, 316, true)
        if _side_rule >= 3:
            _text(Vector2(106, 333), BOT_TEAMS[_bot_new.z] + " team", 16, BONE, 316, true)
    else:
        _text(Vector2(52, 260), "All bot slots are full.", 18, BONE, 424, true, true)
    if "bot_drop" not in _actions:
        var reason := "Keep at least one bot." if _lineup.size() == 1 else "Keep at least one opponent."
        _text(Vector2(512, 435), reason, 16, STEEL, 408, true)
    var note := "Request busy. Try again." if _bot_busy else "Restart restores the original lineup."
    _text(Vector2(52, 380), note, 16, FIRE if _bot_busy else STEEL, 424)

func _demos_panel() -> void:
    _text(Vector2(52, 174), "DEMOS    /    " + LABEL[_profile].to_upper(), 18, FIRE, 424, false, true)
    _text(Vector2(52, 201), "Private recordings for this profile only.", 16, STEEL, 424)
    for i in mini(_lines.size(), _capacity()):
        _text(Vector2(52, 235 + 23 * i), _lines[_scroll + i], 16, BONE, 424)
    if _lines.size() > _capacity():
        _text(Vector2(52, 328), "Scroll here to read more", 14, STEEL, 424)
    if _demo_ids.is_empty():
        return
    var first := _demo_first()
    var span := "%d–%d of %d" % [first + 1, mini(first + DEMO_ROWS, _demo_ids.size()), _demo_ids.size()]
    _text(Vector2(512, 46), "NEWEST FIRST    /    " + span, 16, FIRE, 408, false, true)
    _text(Vector2(52, 358), "DEMO #%d" % (_demo_index + 1), 16, FIRE, 424, false, true)
    _text(Vector2(52, 384), _demo_stamp(_demo_index), 18, BONE, 424)

func _credits_panel() -> void:
    _text(Vector2(52, 174), "CREDITS", 18, FIRE, 424, false, true)
    var panel := Rect2(52, 188, 424, 33 * CREDIT_ROWS.size())
    _gradient(panel, Color("26272e"), Color("13141a"))
    draw_rect(panel, Color("585961"), false, 1)
    draw_rect(Rect2(52, 188, 81, 3), RED)
    for i in CREDIT_ROWS.size():
        var y := 188 + i * 33
        if i > 0:
            draw_line(Vector2(66, y), Vector2(462, y), Color("45454d"), 1)
        _text(Vector2(66, y + 22), CREDIT_ROWS[i][0], 16, STEEL, 130)
        _text(Vector2(204, y + 22), CREDIT_ROWS[i][1], 16, BONE, 258)

func _draw() -> void:
    _gradient(Rect2(Vector2.ZERO, size), Color("191920"), INK)
    draw_set_transform(_origin(), 0, Vector2.ONE * _zoom())
    if is_managing_bots():
        _bots_panel()
    elif is_browsing_demos() and not _demo_ids.is_empty():
        _gradient(Rect2(496, 16, 440, 452), Color("17181e"), INK)
    elif _page in [Page.PAUSE, Page.CONFIRM, Page.ORDERS] and not _match_rows.is_empty():
        _server_panel()
    else:
        var center := Vector2(716, 220)
        _horizon(center)
        _seal(center)
    _masthead()
    if not is_managing_bots() and not (is_browsing_demos() and not _demo_ids.is_empty()):
        _text(Vector2(512, 427), LABEL[_profile].to_upper() + "   /   " + LABEL[_preset].to_upper(),
                16, BONE, 408, true, true)
    var hint := "WASD    Move         SPACE    Jump         LMB    Fire         ESC    Match menu"
    match _page:
        Page.HOME:
            _text(Vector2(52, 174), "PROFILE", 15, FIRE, 94, false, true)
            _text(Vector2(52, 279), "GRAPHICS", 15, FIRE, 424, false, true)
            if not path_supported:
                _plate("path")
                _text(Vector2(52, 366), PATH_UNAVAILABLE, 15, STEEL, 424)
        Page.DEMOS:
            _demos_panel()
            hint = "ESC    Back to main menu"
            if not _demo_ids.is_empty():
                hint += "         ENTER    Select or play         PgUp / PgDn    Change page"
        Page.CREDITS:
            _credits_panel()
            hint = "ESC or ENTER    Back to main menu"
        Page.PAUSE:
            _text(Vector2(52, 171), "MATCH MENU", 18, FIRE, 424, false, true)
            _text(Vector2(52, 197), _pause_status(), 16, BONE, 424)
            if _paused and _current_side >= 0:
                _text(Vector2(52, 435), SIDE_STATUS[_current_side], 16, FIRE, 136, true, true)
                _text(Vector2(512, 454), SIDE_HINT, 14, STEEL, 408, true)
            hint = "ESC    Resume         TAB    Navigate         ENTER    Select"
            if "record" in _bounds:
                hint += "         One private demo per match"
                if "record" not in _actions:
                    _plate("record")
        Page.ORDERS:
            _text(Vector2(52, 171), "TEAM ORDERS", 18, FIRE, 424, false, true)
            _text(Vector2(52, 197), SIDE_STATUS[_current_side] + "    /    All friendly bots", 16, BONE, 424)
            hint = "ESC    Back to match menu         TAB    Navigate         ENTER    Select"
        Page.BOTS:
            hint = "ESC    Back to match menu         TAB    Navigate         ENTER    Select"
            if "bot_add" in _actions:
                hint += "         PgUp / PgDn    Skip 10 bots"
        Page.CONFIRM:
            _text(Vector2(52, 242), LABEL[_confirmation].to_upper() + "?", 20, FIRE, 424, false, true)
            _text(Vector2(52, 280), "You will lose your progress in this match.", 16, BONE, 424)
            _text(Vector2(52, 305), _pause_status(), 16, BONE, 424)
            hint = "ESC    Keep playing         TAB    Navigate         ENTER    Select"
        Page.FAULT, Page.LOADING:
            var fault := _page == Page.FAULT
            var heading := "LAUNCH FAILED    /    " + _code if fault else "LOADING"
            if fault and _code == "STOP_FAILED": heading = "MATCH SHUTDOWN FAILED"
            if fault and _code == "DEMO_WRITE": heading = "RECORDING NOT SAVED"
            _text(Vector2(52, 186), heading, 17, FIRE, 424, false, true)
            for i in mini(_lines.size(), _capacity()):
                _text(Vector2(52, 217 + i * 23), _lines[_scroll + i], 16, BONE, 424)
            if _lines.size() > _capacity():
                var span := "%d–%d of %d" % [_scroll + 1, _scroll + _capacity(), _lines.size()]
                _text(Vector2(52, 223 + _capacity() * 23), span + "     Wheel or PgUp / PgDn",
                        14, STEEL, 424)
            hint = "ESC    Back         TAB    Navigate         ENTER    Select" if fault else ""
            if fault and _code == "STOP_FAILED":
                hint = "ENTER    Exit game"
            elif fault and _code == "STORAGE_INIT":
                hint = "TAB    Navigate         ENTER    Retry or exit"
            elif fault and _profile == "free" and _code not in ["DEMO_WRITE", "PROFILE_READ"]:
                hint = "ESC    Back         TAB    Navigate         Repair the Free runtime if files are missing."
            elif "cancel" in _actions:
                hint = "ESC    Cancel loading"
    for action in _actions:
        _plate(action)
    draw_rect(Rect2(0, 474, 960, 66), INK)
    draw_line(Vector2(0, 474), Vector2(960, 474), Color("4a3836"), 1)
    draw_line(Vector2(52, 474), Vector2(133, 474), RED, 3)
    _text(Vector2(52, 513), hint, 15, STEEL, 856)
