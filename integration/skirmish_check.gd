# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# Synthetic input only. No installation, save, extension or match is opened.
const DIFFICULTIES := ["I Can Win", "Bring It On", "Hurt Me Plenty", "Hardcore", "Nightmare!"]

class Skirmish extends "res://skirmish.gd":
    var row_title := ""
    var field_title := ""

    func _draw() -> void:
        row_title = ""
        field_title = ""
        super._draw()

    func _text(at: Vector2, value: String, pixels: int, color: Color, width: float,
            centered := false, bold := false) -> void:
        super._text(at, value, pixels, color, width, centered, bold)
        if not _editing or value not in DIFFICULTIES:
            return
        var font: Font = _bold if bold else ThemeDB.fallback_font
        if font.get_string_size(value, HORIZONTAL_ALIGNMENT_LEFT, -1, pixels).x > width:
            return
        if _bounds["row0"].has_point(at):
            row_title = value
        elif at.x >= _bounds["skill/-1"].end.x and at.x + width <= _bounds["skill/1"].position.x:
            field_title = value

var viewport := SubViewport.new()
var menu := Skirmish.new()
var arenas: Array = []
var bots: Array = []
var events: Array[String] = []
var failed := false

func _initialize() -> void:
    _run.call_deferred()

func _check(condition: bool, label: String) -> void:
    if not condition:
        failed = true
        push_error("Skirmish check failed: " + label)

func _expect(value: String) -> void:
    _check(events.size() == 1 and events[0] == value, value)
    events.clear()

func _key(code: Key, echo := false) -> void:
    for down in [true, false]:
        var event := InputEventKey.new()
        event.keycode = code
        event.pressed = down
        event.echo = echo
        viewport.push_input(event, true)

func _select(action: String) -> void:
    for i in menu._actions.size():
        if menu._focus == action:
            _key(KEY_ENTER)
            return
        _key(KEY_TAB)
    _check(false, "unreachable by keyboard " + action)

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

func _reset_menu() -> void:
    menu.show_roster([], [])
    menu.show_roster(arenas, bots)

func _check_difficulties() -> void:
    # A long name and a team column must leave the entire skill visible.
    menu.show_roster([arenas[0]], ["W".repeat(32)])
    _select("edit")
    for i in 3:
        _click(622, 213)
    for level in range(1, 6):
        var title: String = DIFFICULTIES[level - 1]
        await process_frame
        _check(menu.row_title == title and menu.field_title == title, "row and editor fit " + title)
        _check(menu._request() == "0 4 0 10 5 0 0 1 0 1 0 %d 2" % level, "numeric request " + title)
        _click(840, 213)
    _check(menu._players[0].skill == 5, "upper difficulty limit")
    _key(KEY_ESCAPE)
    _select("play")
    _expect("0 4 0 10 5 0 0 1 0 1 0 5 2")

func _check_lan() -> void:
    _reset_menu()
    _key(KEY_PAGEDOWN)
    _select("row1")
    _click(825, 36)
    _expect("lan 9 0")
    menu.hide()
    menu.show_roster(arenas, bots)
    menu.show()
    var message := "Local LAN files checked."
    menu.show_lan_result(message)
    await process_frame
    _check(menu._focus == "lan" and menu._lan_result == message, "restore file check focus")
    _key(KEY_ENTER, true)
    _select("minutes/1")
    _check(events.is_empty() and menu._lan_result == message, "keep result across match settings")
    _select("row1")
    _check(menu._lan_result.is_empty(), "clear result on arena change")
    _select("rule2")
    _select("row1")
    _select("lan")
    _expect("lan 3 3")
    menu.show_lan_result(message)
    _select("rule3")
    _check(menu._arena == 3 and menu._lan_result.is_empty(), "clear result on rule change alone")
    menu.show_lan_result(message)
    _select("edit")
    _check("lan" not in menu._actions and menu._lan_result.is_empty(), "no file check in editor")
    _key(KEY_ESCAPE)
    menu.show_lan_result(message)
    menu.hide()
    menu.show()
    _check(menu._lan_result.is_empty(), "clear result when leaving skirmish")
    _select("play")
    _expect("3 4 0 11 5 0 0 1 0 1 0 3 2")

func _check_rotation() -> void:
    _reset_menu()
    _check(menu.rotation_order().is_empty() and not menu.select_rotated(4), "rotation off")
    _select("rotation")
    var order := menu.rotation_order()
    _check(order == PackedInt32Array(range(3, 14)), "absolute FFA order")
    order[0] = 2
    _check(menu.rotation_order()[0] == 3, "independent rotation snapshot")
    _check(not menu.select_rotated(2) and not menu.select_rotated(-1), "no incompatible maps")
    _check(menu.select_rotated(13), "last eligible arena")
    menu.show_roster(arenas, bots)
    _check(menu.rotation_order()[1] == 3 and menu._focus == "row4", "wrap and show selection")
    _select("play")
    _expect("13 0 20 10 0 0 0 0 0 1 0 3 0")
    for rule in [1, 2, 3]:
        _select("rule%d" % rule)
        var match_list := menu.rotation_order()
        _check(match_list == PackedInt32Array([[1, 3], [2, 3], [0, 3]][rule-1]), "filtered order")
    _select("rule1")
    _select("edit")
    _select("add")
    _select("add")
    _key(KEY_ESCAPE)
    _check(menu._duel_hint() == "Next map after 3 duels.", "tournament rotation")
    _select("play")
    _expect("1 1 20 10 0 0 0 0 0 3 0 3 0 1 3 0 2 3 0")
    _click(574, 443)
    _check(menu.rotation_order().is_empty(), "pointer toggles cycle off")
    _click(574, 443)
    _check(menu.rotation_order().size() == 2, "pointer toggles cycle on")
    menu.show_roster([arenas[0]], bots)
    _check("rotation" not in menu._actions and menu.rotation_order().is_empty(), "one arena")
    menu.show_roster(arenas, bots)
    _check(menu.rotation_order().is_empty(), "new roster resets cycle")

func _check_previews() -> void:
    var image := Image.create_empty(16, 32, false, Image.FORMAT_RGB8)
    image.fill(Color.BLUE)
    var texture := ImageTexture.create_from_image(image)
    var calls: Array[int] = []
    menu.preview_source = func(index: int) -> Texture2D:
        calls.append(index)
        return null if index == 4 else texture
    _reset_menu()
    await process_frame
    _check(menu._preview == texture and calls == [3], "first filtered arena uses absolute index")
    if menu._preview != null:
        _check(menu._image_rect(Rect2(10, 10, 80, 80)) == Rect2(30, 10, 40, 80), "tall image fit")
    _key(KEY_DOWN)
    _key(KEY_DOWN)
    _check(menu._focus == "row2", "arrow keys stay in the arena list")
    _click(350, 205)
    await process_frame
    _key(KEY_PAGEDOWN)
    _click(800, 444)
    _check(menu._expanded and menu._scroll == 0 and events.is_empty(), "modal blocks menu")
    _click(800, 35)
    _check(not menu._expanded and menu._focus == "preview", "pointer closes preview")
    _key(KEY_P)
    _key(KEY_ESCAPE)
    _check(not menu._expanded and events.is_empty(), "escape closes preview only")
    _select("edit")
    _key(KEY_P)
    _check(menu._editing and not menu._expanded and "preview" not in menu._actions, "no bot preview")
    _key(KEY_ESCAPE)
    _key(KEY_PAGEDOWN)
    _key(KEY_PAGEUP)
    _select("row1")
    _select("row1")
    _key(KEY_P)
    _check(menu._preview == null and not menu._expanded and calls == [3, 4], "cache missing preview")
    _select("rule1")
    _check(menu._preview == texture and calls == [3, 4, 1], "rule change refreshes preview")
    _key(KEY_P)
    menu._reset_input()
    _check(not menu._expanded, "focus loss closes preview")
    _key(KEY_P)
    menu.clear_preview()
    _check(not menu._expanded and menu._preview == null and "preview" not in menu._actions
            and calls == [3, 4, 1], "host release does not reload")
    menu.show_roster(arenas, bots)
    _check(menu._preview == texture and calls == [3, 4, 1, 1], "reload same selection")
    menu.preview_source = Callable()
    menu.show_roster(arenas, bots)
    _check(menu._preview == null and "preview" not in menu._actions, "invalid source clears texture")
    menu.show_roster([], [])

func _run() -> void:
    viewport.size = Vector2i(960, 540)
    viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
    root.add_child(viewport)
    viewport.add_child(menu)
    menu.play.connect(func(value: String) -> void: events.append(value))
    menu.lan_check.connect(func(arena: int, rule: int) -> void: events.append("lan %d %d" % [arena, rule]))
    menu.back.connect(func() -> void: events.append("back"))
    for i in 14:
        var mask := 1
        if i < 4:
            mask = [8, 2, 4, 15][i]
        var row := {"map": "map%d" % i, "title": "Synthetic %d" % i, "modes": mask}
        row.make_read_only()
        arenas.append(row)
        bots.append("Bot %d" % i)
    arenas.make_read_only()
    bots.make_read_only()

    menu.show_roster([], [])
    await process_frame
    await process_frame
    _check(menu.size == Vector2(960, 540) and "play" not in menu._actions, "empty roster")
    _key(KEY_ESCAPE)
    _expect("back")
    menu.show_roster(arenas, [])
    _check("play" not in menu._actions and "edit" not in menu._actions, "no bots")
    menu.show_roster([arenas[0]], bots)
    _select("play")
    _expect("0 4 0 10 5 0 0 1 0 1 0 3 2")
    _select("rule0")
    _click(800, 444)
    _check(events.is_empty() and "play" not in menu._actions, "unsupported rule")
    _click(825, 36)
    _check(events.is_empty() and "lan" not in menu._actions, "no file check without an arena")

    await _check_difficulties()
    await _check_lan()
    _check_rotation()
    await _check_previews()
    menu.show_roster(arenas, bots)
    await process_frame
    _click(800, 444)
    _expect("3 0 20 10 0 0 0 0 0 1 0 3 0")
    _key(KEY_ENTER, true)
    _key(KEY_ESCAPE, true)
    _mouse(800, 444, true)
    _mouse(100, 444, false)
    _mouse(800, 444, true)
    menu.show_roster(arenas, bots)
    _mouse(800, 444, false)
    _check(events.is_empty(), "ignore repeat, drag and stale release")
    _mouse(110, 171, true, MOUSE_BUTTON_WHEEL_DOWN)
    _mouse(110, 171, false, MOUSE_BUTTON_WHEEL_DOWN)
    _check(menu._scroll == 1, "wheel scroll")
    _key(KEY_PAGEDOWN)
    _key(KEY_PAGEDOWN)
    _check(menu._scroll == 6, "last page")
    _click(140, 340)
    _click(800, 444)
    _expect("13 0 20 10 0 0 0 0 0 1 0 3 0")
    menu.show_roster(arenas, bots)
    _check(menu._scroll == 6 and menu._focus == "row4", "restore selection")
    _key(KEY_PAGEUP)
    _click(120, 377)
    _check(menu._scroll == 0, "first page")
    _click(350, 91)
    _click(800, 444)
    _expect("1 1 20 10 0 0 0 0 0 1 0 3 0")
    _click(580, 91)
    _click(775, 338)
    _click(775, 381)
    _check("play" not in menu._actions, "no opposing team")
    _click(300, 444)
    await process_frame
    _check("remove" not in menu._actions, "keep at least one opponent")
    _click(775, 253)
    _click(888, 171)
    _click(840, 213)
    _click(840, 213)
    _click(840, 213)
    _click(120, 444)
    _click(800, 444)
    _expect("2 3 20 10 0 0 1 2 0 1 10 5 1")
    _select("rule3")
    _select("edit")
    _select("add")
    _select("skill/-1")
    _key(KEY_LEFT)
    _key(KEY_LEFT)
    _select("team")
    _key(KEY_ESCAPE)
    _select("play")
    _expect("0 4 0 10 5 0 1 2 0 2 10 5 1 1 1 1")
    _select("rule1")
    _select("play")
    _expect("1 1 20 10 0 0 0 0 0 2 10 5 0 1 1 0")
    _check("friendly" not in menu._actions and "local" not in menu._actions, "solo settings")

    _reset_menu()
    _select("minutes/-10")
    _select("frags/-10")
    _key(KEY_LEFT)
    _check("play" not in menu._actions, "require a time or score limit")
    _key(KEY_RIGHT)
    _select("warmup/1")
    _check(menu._limits.warmup == 5, "first legal warmup")
    _key(KEY_LEFT)
    _check(menu._limits.warmup == 0, "warmup off")
    for field in ["frags", "minutes", "warmup"]:
        _select(field + "/10")
        for i in 100:
            _key(KEY_RIGHT, true)
    _select("open/1")
    for i in 11:
        _key(KEY_RIGHT)
    _select("play")
    _expect("3 0 999 999 0 120 0 0 10 1 0 3 0")
    _select("edit")
    _check("add" not in menu._actions, "open slots reserve capacity")
    _key(KEY_ESCAPE)
    _select("rule3")
    _select("captures/10")
    for i in 10:
        _key(KEY_RIGHT)
    _select("play")
    _expect("3 4 0 999 99 120 0 1 10 1 0 3 2")

    _reset_menu()
    _select("edit")
    for i in 10:
        _click(534, 380)
    await process_frame
    _check("add" not in menu._actions and menu._scroll == 6, "full lineup")
    _click(888, 171)
    _check(menu._players[10].bot == 13, "last bot")
    _key(KEY_PAGEUP)
    _key(KEY_PAGEUP)
    _select("row0")
    _select("remove")
    _key(KEY_ESCAPE)
    _select("open/1")
    _key(KEY_RIGHT)
    _select("play")
    _expect("3 0 20 10 0 0 0 0 1 10 1 3 0 2 3 0 3 3 0 4 3 0 5 3 0 6 3 0 7 3 0 8 3 0 9 3 0 13 3 0")
    menu.hide()
    _key(KEY_ESCAPE)
    _click(800, 444)
    _check(events.is_empty(), "hidden input")
    viewport.size = Vector2i(1600, 720)
    _reset_menu()
    menu.show()
    await process_frame
    _click(62, 592)
    _click(1226, 592)
    _expect("3 0 20 10 0 0 0 0 0 1 0 3 0")
    _click(320, 592)
    _expect("back")
    viewport.queue_free()
    await process_frame
    if not failed:
        print("QR_SKIRMISH_OK")
    quit(1 if failed else 0)
