# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# Standalone synthetic project. No gameplay, extensions, files or content.
const Front := preload("res://front.gd")
const RUNNING := "Gameplay continues while this menu is open."
const DIFFICULTIES := ["I Can Win", "Bring It On", "Hurt Me Plenty", "Hardcore", "Nightmare!"]

class TestFront extends "res://front.gd":
    var fitted: Dictionary[String, Vector2] = {}

    func _draw() -> void:
        fitted.clear()
        super._draw()

    func _text(at: Vector2, value: String, pixels: int, color: Color, width: float,
            centered := false, bold := false) -> void:
        super._text(at, value, pixels, color, width, centered, bold)
        if not is_managing_bots() and _match_rows.is_empty():
            return
        var font: Font = _bold if bold else ThemeDB.fallback_font
        if font.get_string_size(value, HORIZONTAL_ALIGNMENT_LEFT, -1, pixels).x <= width:
            fitted[" ".join(value.split(" ", false))] = at + Vector2(width * 0.5, 0)

var stage := SubViewport.new()
var menu: TestFront
var events: Array[String] = []
var failed := false

func _initialize() -> void:
    _run.call_deferred()

func _check(condition: bool, label: String) -> void:
    if not condition:
        failed = true
        push_error("Menu check failed: " + label)

func _expect(value: String) -> void:
    _check(events.size() == 1 and events[0] == value, value)
    events.clear()

func _key_edge(code: Key, down: bool, echo := false) -> void:
    var event := InputEventKey.new()
    event.keycode = code
    event.pressed = down
    event.echo = echo
    stage.push_input(event, true)

func _key(code: Key, echo := false) -> void:
    _key_edge(code, true, echo)
    _key_edge(code, false)

func _mouse(point: Vector2, down: bool, twice := false) -> void:
    var event := InputEventMouseButton.new()
    event.position = point
    event.global_position = point
    event.button_index = MOUSE_BUTTON_LEFT
    event.button_mask = MOUSE_BUTTON_MASK_LEFT if down else 0
    event.pressed = down
    event.double_click = twice
    stage.push_input(event, true)

func _click(x: int, y: int) -> void:
    _mouse(Vector2(x, y), true)
    _mouse(Vector2(x, y), false)

func _has_text(image: Image, box: Rect2i) -> bool:
    for y in range(box.position.y, box.end.y):
        for x in range(box.position.x, box.end.x):
            if image.get_pixel(x, y).r > 0.6:
                return true
    return false

func _check_graphics(rendered: bool) -> void:
    menu.show_home("classic", "path")
    _check(menu._preset == "faithful" and "path" not in menu._actions, "unsupported saved preset")
    _check(Front.LABEL.path == "Path Tracing" and Front.LABEL.rt == "RT Shadows", "distinct ray modes")
    for action in ["faithful", "enhanced", "rt", "path"]:
        var box := menu._bounds[action]
        _check(menu._bold.get_string_size(Front.LABEL[action], HORIZONTAL_ALIGNMENT_LEFT, -1,
                Front.PRESET_PIXELS).x <= box.size.x - 12, "graphics label fits " + action)
    _check(ThemeDB.fallback_font.get_string_size(Front.PATH_UNAVAILABLE, HORIZONTAL_ALIGNMENT_LEFT, -1, 15).x
            <= 424, "unavailability notice fits")
    if rendered:
        await process_frame
        await process_frame
        var image := stage.get_texture().get_image()
        _check(image != null and image.get_size() == stage.size
                and _has_text(image, Rect2i(52, 348, 424, 24)), "visible unavailability notice")
    _click(419, 316)
    menu._activate("path")
    _check(menu._focus == "play" and menu._preset == "faithful", "disabled pointer and action")
    _key(KEY_LEFT)
    _check(menu._focus == "rt", "keyboard skips disabled preset")
    _click(220, 413)
    _expect("campaign/faithful")
    menu.path_supported = true
    menu.show_home("classic", "path")
    _key(KEY_ENTER)
    _expect("classic/path")
    menu.show_home("classic", "faithful")
    _key(KEY_LEFT)
    _key(KEY_ENTER)
    _key(KEY_RIGHT)
    _key(KEY_RIGHT)
    _key(KEY_SPACE)
    _expect("campaign/path")
    menu.show_fault("SYNTHETIC", "Check the catalog", true)
    _key(KEY_ENTER)
    _expect("campaign/path")
    _click(120, 415)
    _expect("campaign/faithful")
    _key(KEY_ESCAPE)
    _click(419, 316)
    _click(220, 413)
    _expect("campaign/path")
    menu.show_fault("SYNTHETIC", "Check the catalog", true)
    menu.path_supported = false
    _key(KEY_ENTER)
    _expect("campaign/faithful")
    menu.path_supported = true
    menu.show_home("classic", "unknown")
    _check(menu._preset == "faithful", "invalid stored preset")

func _check_credits(rendered: bool) -> void:
    var credits := menu._bounds["credits"]
    _check(credits.position.y > 137 and credits.end.y <= 188, "Credits clears title and profiles")
    _check(menu._bold.get_string_size("PROFILE", HORIZONTAL_ALIGNMENT_LEFT, -1, 15).x
            <= menu._bounds["demos"].position.x - 52 - 12, "profile heading clears Demos focus")
    _check(menu._bold.get_string_size(Front.LABEL.credits, HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x
            <= credits.size.x - 16, "Credits label fits")
    for action in menu._actions:
        if action != "credits":
            _check(not credits.intersects(menu._bounds[action]), "Credits clears " + action)
    for row in Front.CREDIT_ROWS:
        var font := ThemeDB.fallback_font
        _check(font.get_string_size(row[0], HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x <= 130
                and font.get_string_size(row[1], HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x <= 258,
                "credits row fits " + row[0])
    for i in 4:
        _key(KEY_UP)
    _key(KEY_LEFT)
    _check(menu._focus == "credits", "reach Credits from Play")
    _key(KEY_ENTER)
    _key(KEY_ENTER, true)
    _key(KEY_ESCAPE, true)
    _click(408, 168)
    _check(menu._page == Front.Page.CREDITS and menu._actions == ["back"]
            and menu._focus == "back" and events.is_empty(), "Credits isolates home actions")
    if rendered:
        await process_frame
        await process_frame
        var image := stage.get_texture().get_image()
        if image == null or image.get_size() != stage.size:
            _check(false, "Credits readback")
        else:
            _check(_has_text(image, Rect2i(52, 153, 100, 25)), "Credits heading")
            for i in Front.CREDIT_ROWS.size():
                var y := 192 + i * 33
                _check(_has_text(image, Rect2i(66, y, 130, 25))
                        and _has_text(image, Rect2i(204, y, 258, 25)), "visible credit row %d" % i)
    _key(KEY_SPACE)
    _check(menu._page == Front.Page.HOME and menu._focus == "credits"
            and events.is_empty(), "keyboard Back restores Credits focus")

func _check_demo_bounds() -> void:
    for action in menu._bounds:
        var box := menu._bounds[action]
        _check(box.has_area() and Rect2(52, 16, 868, 448).encloses(box), "visible " + action)
        for other in menu._bounds:
            if other != action:
                _check(not box.intersects(menu._bounds[other]), action + " clears " + other)
        if action in ["demos", "demo_prev", "demo_next", "back", "play_demo", "record"]:
            var title: String = Front.RECORD_LABEL[menu._record_status] if action == "record" else Front.LABEL[action]
            var pixels := 19 if action == "play_demo" else 16
            _check(menu._bold.get_string_size(title, HORIZONTAL_ALIGNMENT_LEFT, -1, pixels).x
                    <= box.size.x - (90 if action == "play_demo" else 16), "label fits " + action)

func _check_demos(rendered: bool) -> void:
    for profile in ["classic", "live", "free"]:
        menu.show_home(profile, "enhanced")
        _check_demo_bounds()
        _click(205, 168)
        _expect("demos")
        menu.show_demos([])
        _key(KEY_ESCAPE, true)
        menu._activate("play_demo")
        _check(menu.is_browsing_demos() and menu._actions == ["back"] and not menu._lines.is_empty()
                and menu._profile == profile and menu._preset == "enhanced" and events.is_empty(),
                "empty browser for " + profile)
        _key(KEY_ESCAPE)
        _expect("demo_back")
    var ids: Array[String] = []
    for i in 256:
        ids.append("20260101123456-%016d" % (255 - i))
    menu.show_demos(ids)
    var last := ids[255]
    ids.clear()
    _check(menu._demo_ids.size() == 256 and menu._demo_stamp(0) == "2026-01-01    12:34:56 UTC"
            and menu._focus == "demo0" and "demo_prev" not in menu._bounds,
            "copy the list and show only the UTC prefix")
    _check_demo_bounds()
    if rendered:
        await process_frame
        await process_frame
        var image := stage.get_texture().get_image()
        if image == null or image.get_size() != stage.size:
            _check(false, "Demos readback")
        else:
            for i in Front.DEMO_ROWS:
                var y := 70 + 42 * i
                _check(_has_text(image, Rect2i(524, y, 56, 24))
                        and _has_text(image, Rect2i(600, y, 304, 24)), "visible demo row %d" % i)
    _key(KEY_PAGEUP)
    _click(820, 430)
    menu._activate("demo0")
    _check(menu._focus == "demo8" and menu._demo_index == 8 and events.is_empty(),
            "Next retires previous page rows")
    _check_demo_bounds()
    _click(612, 430)
    _check(menu._focus == "demo0", "Previous returns to the first row")
    for i in 32:
        _key(KEY_PAGEDOWN)
    _check("demo_next" not in menu._bounds and menu._focus == "demo248", "last full page")
    _key(KEY_DOWN)
    _key(KEY_ENTER)
    _key(KEY_ENTER, true)
    _check(menu._demo_index == 249 and menu._focus == "play_demo" and events.is_empty(),
            "selection requires explicit playback")
    _click(716, 376)
    _key(KEY_SPACE)
    _check(events == [last], "play the last ID even when timestamps match")
    events.clear()
    var play := menu._bounds["play_demo"].get_center()
    _mouse(play, true)
    menu.show_demos([last], "This demo is incompatible.")
    _mouse(play, false)
    _mouse(play, true, true)
    _mouse(play, false)
    menu._activate("demo255")
    _check(menu._demo_index == 0 and menu._lines == ["This demo is incompatible."]
            and "demo1" not in menu._actions and events.is_empty(), "refresh cancels a held play request")
    _mouse(play, true)
    menu.hide()
    menu._activate("play_demo")
    menu.show()
    _mouse(play, false)
    menu.show_demos([], "Checking demos…")
    _click(372, 430)
    _check(menu._actions == ["back"] and menu._lines == ["Checking demos…"] and events.is_empty(),
            "hidden and checking states retire playback")
    _click(150, 430)
    _expect("demo_back")
    menu.show_home("classic", "faithful")
    _check(not menu.is_browsing_demos() and menu._demo_ids.is_empty(), "home drops browser snapshot")

func _check_recording(rendered: bool) -> void:
    var point := Vector2(372, 166)
    menu.show_pause()
    menu.set_demo_recording("READY")
    menu.set_paused(true)
    menu._activate("record")
    _check("record" not in menu._bounds and events.is_empty(), "record needs a fresh held pause report")
    menu.set_sides(3, 1)
    menu.set_orders(true)
    menu.set_lineup(["Scout"], [Vector3i(0, 3, 2)], 2)
    menu.set_demo_recording("READY")
    _check_demo_bounds()
    _key(KEY_UP)
    _key(KEY_ENTER)
    _key(KEY_ENTER, true)
    _expect("record")
    _mouse(point, true)
    menu.set_demo_recording("RECORDING")
    _mouse(point, false)
    _mouse(point, true, true)
    _mouse(point, false)
    _check(events.is_empty(), "changing record action retires the held press and second click")
    _mouse(point, true)
    menu.set_demo_recording("RECORDING")
    _mouse(point, false)
    _expect("stop")
    _check(menu._paused and menu._page == Front.Page.PAUSE, "host decides whether to resume")
    for status in ["SAVING", "SAVED", "FAILED"]:
        menu.set_demo_recording(status)
        _check_demo_bounds()
        _click(372, 166)
        menu._activate("record")
        _check("record" in menu._bounds and "record" not in menu._actions and events.is_empty(),
                "disabled recording status " + status)
        if rendered:
            await process_frame
            await process_frame
            var image := stage.get_texture().get_image()
            _check(image != null and _has_text(image, Rect2i(280, 154, 184, 24)), "visible " + status)
    menu.set_demo_recording("UNKNOWN")
    _check("record" not in menu._bounds, "unknown status hides recording")
    menu.set_demo_recording("READY")
    _mouse(point, true)
    menu.set_paused(false)
    menu.set_paused(true)
    _mouse(point, false)
    menu._activate("record")
    _check("record" not in menu._bounds and menu._focus == "resume" and events.is_empty(),
            "pause loss retires recording")
    menu.set_demo_recording("READY")
    menu.show_confirmation("leave")
    menu._activate("record")
    menu.show_loading("Preparing match")
    menu.show_pause()
    menu._activate("record")
    _check("record" not in menu._bounds and events.is_empty(), "confirmation and new match block recording")
    menu.set_paused(false)

func _check_match_controls() -> void:
    var point := Vector2(372, 312)
    menu.show_pause()
    menu._activate("match_controls")
    _check("match_controls" not in menu._actions and events.is_empty(), "wait for applied pause")
    menu.set_paused(true)
    _check(menu._bounds["match_controls"].has_point(point)
            and not menu._bounds["restart"].has_point(point), "separate Controls and Restart")
    _key(KEY_DOWN)
    _key(KEY_RIGHT)
    _key(KEY_ENTER)
    _key(KEY_ENTER, true)
    _expect("match_controls")
    _check(menu._page == Front.Page.PAUSE and menu._paused, "host owns match controls")
    _mouse(point, true)
    menu.set_paused(false)
    _check(menu._focus == "resume" and menu._held.is_empty() and "match_controls" not in menu._bounds
            and menu._bounds["restart"].has_point(point), "pause loss retires Controls safely")
    _mouse(point, false)
    menu._activate("match_controls")
    _check(events.is_empty(), "pause loss discards Controls press and stale action")
    _mouse(point, true)
    menu.set_paused(true)
    _mouse(point, false)
    _check(events.is_empty(), "pause acknowledgement discards overlapping Restart press")
    menu.show_pause()
    _click(372, 312)
    _expect("match_controls")
    menu.show_confirmation("restart")
    menu._activate("match_controls")
    _check(menu._focus == "resume" and "match_controls" not in menu._actions
            and events.is_empty(), "confirmation excludes Controls even while paused")
    menu.set_paused(false)

func _check_sides(rendered: bool) -> void:
    var left := Vector2(264, 430)
    var right := Vector2(408, 430)
    menu.set_sides(3, 3)
    menu.show_pause()
    menu._activate("join_red")
    _click(408, 430)
    _check("join_red" not in menu._actions and events.is_empty(), "side change waits for pause")
    menu.set_paused(true)
    _check(ThemeDB.fallback_font.get_string_size(Front.SIDE_HINT, HORIZONTAL_ALIGNMENT_LEFT,
            -1, 14).x <= 408, "side hint fits below the profile")
    for status in Front.SIDE_STATUS:
        _check(menu._bold.get_string_size(status, HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x <= 136,
                "current side fits " + status)
    if rendered:
        await process_frame
        await process_frame
        var image := stage.get_texture().get_image()
        if image == null or image.get_size() != stage.size:
            _check(false, "side row readback")
        else:
            _check(_has_text(image, Rect2i(52, 412, 136, 34)), "current side visible")
            _check(_has_text(image, Rect2i(512, 439, 408, 23)), "side hint visible")
    _check(menu._focus == "resume", "safe default with side actions")
    for i in 3:
        _key(KEY_DOWN)
    _check(menu._focus == "join_red", "reach first side by row")
    _key(KEY_TAB)
    _key(KEY_ENTER)
    _key(KEY_ENTER, true)
    _expect("side/2")
    _mouse(left, true)
    menu.set_sides(3, 3)
    _mouse(left, false)
    _mouse(left, true, true)
    _mouse(left, false)
    _expect("side/1")
    _mouse(left, true)
    menu.set_sides(3, 1)
    _mouse(left, false)
    menu._activate("join_red")
    _check(menu._focus == "resume" and menu._held.is_empty() and events.is_empty(),
            "new side retires held and stale actions")
    _mouse(right, true)
    menu.set_paused(false)
    menu._activate("spectate")
    _check(menu._focus == "resume" and "spectate" not in menu._bounds and events.is_empty(),
            "pause loss retires side actions")
    menu.set_paused(true)
    _mouse(right, false)
    _check(menu._focus == "resume" and "spectate" in menu._bounds and events.is_empty(),
            "pause restoration discards previous press")
    _click(408, 430)
    _expect("side/3")
    _mouse(right, true)
    menu.hide()
    menu._activate("spectate")
    menu.show()
    _mouse(right, false)
    _check(menu._focus == "resume" and events.is_empty(), "hidden side press is discarded")
    menu.show_confirmation("leave")
    menu.set_sides(4, 3)
    menu._activate("join_blue")
    _mouse(right, true, true)
    _mouse(right, false)
    _check(menu._actions == ["resume", "leave"] and menu._focus == "resume" and events.is_empty(),
            "confirmation rejects side requests and second click")
    menu.show_pause()
    _mouse(right, true, true)
    _mouse(right, false)
    _check(menu._focus == "resume" and events.is_empty(), "second click cannot join a side")
    for rule in [0, 1, 3, 4]:
        var allowed := [0, 3] if rule < 3 else [1, 2, 3]
        for current in allowed:
            menu.set_sides(rule, current)
            _check(menu._current_side == current, "current side follows the host")
            for side in 4:
                var action: String = Front.SIDE_ACTIONS[side]
                if side == current or side not in allowed:
                    menu._activate(action)
                    _check(action not in menu._actions and events.is_empty(), "exclude " + action)
                    continue
                _check(action in menu._bounds, "offer " + action)
                if action not in menu._bounds: continue
                var box := menu._bounds[action]
                _check(Rect2(196, 405, 280, 49).encloses(box) and menu._bold.get_string_size(
                        Front.LABEL[action], HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x <= box.size.x - 16,
                        "side button fits " + action)
                for other in menu._actions:
                    if action != other:
                        _check(not box.intersects(menu._bounds[other]), "side clears " + other)
    menu.set_sides(1, 3)
    _click(264, 430)
    _expect("side/0")
    for invalid in [[-1, -1], [2, 3], [5, 1], [0, 1], [1, 2], [3, 0], [4, -1], [4, 4]]:
        menu.set_sides(0, 3)
        _mouse(left, true)
        menu.set_sides(invalid[0], invalid[1])
        _mouse(left, false)
        menu._activate("join_play")
        _check(menu._current_side == -1 and menu._focus == "resume" and events.is_empty()
                and menu._actions.size() == 5, "invalid or disabled snapshot clears sides")
    menu.set_sides(4, 1)
    menu.show_loading("Preparing match")
    menu.show_pause()
    _check(menu._current_side == -1, "new match discards old side")
    for profile in ["free", "live"]:
        menu.show_home(profile, menu._preset)
        menu.set_sides(3, 3)
        menu.show_pause()
        _click(408, 430)
        _check(menu._current_side == -1 and events.is_empty(), "no Classic sides in " + profile)
    menu.show_home("classic", menu._preset)
    menu.set_paused(false)

func _check_order_box(action: String) -> void:
    var box := menu._bounds[action]
    _check(Rect2(52, 214, 424, 240).encloses(box) and menu._bold.get_string_size(
            Front.LABEL[action], HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x <= box.size.x - 16,
            "order button fits " + action)
    for other in menu._actions:
        if other != action:
            _check(not box.intersects(menu._bounds[other]), action + " clears " + other)

func _check_orders(rendered: bool) -> void:
    var entry := Vector2(408, 245)
    for profile in ["free", "live", "classic"]:
        menu.show_home(profile, "faithful")
        menu.set_paused(profile != "classic")
        menu.set_sides(3, 1)
        menu.set_orders(true)
        menu.show_pause()
        menu._activate("orders")
        _check(not menu.is_ordering() and "orders" not in menu._actions and events.is_empty(),
                "orders require paused Classic " + profile)
    menu.set_paused(true)
    _check("orders" not in menu._actions, "pause needs a fresh bot report")
    for pair in [[0, 0], [1, 3], [3, 3], [4, 3], [4, 0], [-1, -1]]:
        menu.set_sides(pair[0], pair[1])
        menu.set_orders(true)
        _check("orders" not in menu._actions, "orders require a team player")
    menu.set_sides(3, 1)
    menu.set_orders(false)
    _check("orders" not in menu._actions, "no friendly bots")
    _mouse(entry, true)
    menu.set_orders(true)
    _mouse(entry, false)
    _check(menu._focus == "resume" and not menu.is_ordering() and events.is_empty(),
            "bot arrival discards overlapping Resume press")
    _check_order_box("orders")
    _key(KEY_TAB)
    _key(KEY_ENTER)
    _key(KEY_ENTER, true)
    _key(KEY_ESCAPE, true)
    _mouse(entry, true, true)
    _mouse(entry, false)
    _check(menu.is_ordering() and menu._focus == "back" and events.is_empty(),
            "safe default ignores repeats and second click")
    _key(KEY_TAB)
    _key(KEY_RIGHT)
    _key(KEY_DOWN)
    menu.set_paused(true)
    menu.set_sides(3, 1)
    menu.set_orders(true)
    _check(menu._focus == "order3", "stable keyboard order across host polls")
    _key(KEY_SPACE)
    _key(KEY_SPACE, true)
    _expect("order/3")
    _check(menu.is_ordering() and menu._paused, "host decides whether to resume")
    _key(KEY_ESCAPE)
    _check(menu._page == Front.Page.PAUSE and menu._focus == "orders" and events.is_empty(),
            "Escape returns to Team orders without resuming")
    for team in [Vector2i(3, 1), Vector2i(4, 2)]:
        menu.set_sides(team.x, team.y)
        menu.set_orders(true)
        _click(408, 245)
        var allowed := [0, 1, 2, 3, 4, 5] if team.x == 3 else [0, 1, 2, 3, 4, 6, 7]
        _check(menu.is_ordering() and menu._actions.size() == allowed.size() + 1,
                "order page has only applicable requests and Back")
        for action in menu._actions:
            _check_order_box(action)
        if rendered:
            await process_frame
            await process_frame
            var image := stage.get_texture().get_image()
            if image == null or image.get_size() != stage.size:
                _check(false, "order page readback")
            else:
                _check(_has_text(image, Rect2i(52, 150, 128, 28))
                        and _has_text(image, Rect2i(165, 179, 200, 26)), "order heading and audience")
                for action in menu._actions:
                    _check(_has_text(image, Rect2i(menu._bounds[action].grow(-8))), "visible " + action)
        for stale in ["order", "order01", "order-1", "order8", "resume", "quit", "spectate"]:
            menu._activate(stale)
        for order in 8:
            var action := "order%d" % order
            if order not in allowed:
                menu._activate(action)
                _check(action not in menu._actions and events.is_empty(), "exclude " + action)
                continue
            _check(action in menu._bounds, "offer " + action)
            if action not in menu._bounds: continue
            var point := menu._bounds[action].get_center()
            _mouse(point, true)
            menu.set_sides(team.x, team.y)
            menu.set_orders(true)
            _mouse(point, false)
            _mouse(point, true, true)
            _mouse(point, false)
            _expect("order/%d" % order)
        _click(372, 418)
        _mouse(Vector2(372, 418), true, true)
        _mouse(Vector2(372, 418), false)
        _check(menu._page == Front.Page.PAUSE and menu._focus == "orders" and events.is_empty(),
                "mouse Back returns to pause")
    for change in ["pause", "bots", "side", "rule", "epoch", "hidden"]:
        menu.set_sides(4, 1)
        menu.set_orders(true)
        _click(408, 245)
        _mouse(entry, true)
        _check(menu.is_ordering() and menu._held == "order1", "hold order before " + change)
        match change:
            "pause": menu.set_paused(false)
            "bots": menu.set_orders(false)
            "side": menu.set_sides(4, 2)
            "rule": menu.set_sides(3, 1)
            "epoch": menu.set_sides(-1, -1)
            "hidden": menu.hide()
        menu._activate("order1")
        _check(not menu.is_ordering() and menu._held.is_empty() and menu._focus == "resume"
                and (change == "hidden" or "orders" not in menu._actions), "retire order on " + change)
        menu.show()
        menu.set_paused(true)
        menu.set_sides(4, 1)
        menu.set_orders(true)
        _mouse(entry, false)
        _check(not menu.is_ordering() and events.is_empty(), "no leaked release after " + change)
    menu.show_confirmation("leave")
    menu._activate("orders")
    _check(menu.is_confirming() and events.is_empty(), "confirmation excludes orders")
    menu.show_loading("Preparing match")
    menu.set_sides(4, 1)
    menu.show_pause()
    _check("orders" not in menu._actions, "new match discards old bot report")
    menu.set_paused(false)

func _check_bot_bounds() -> void:
    for action in menu._actions:
        var box := menu._bounds[action]
        var right := action.begins_with("slot") or action == "bot_drop"
        var panel := Rect2(512, 64, 408, 390) if right else Rect2(52, 214, 424, 240)
        _check(box.has_area() and panel.encloses(box), "bot control fits " + action)
        for other in menu._actions:
            if other != action:
                _check(not box.intersects(menu._bounds[other]), action + " clears " + other)

func _check_bots() -> void:
    var catalog := ["Scout", "W".repeat(32), "Drone"]
    var rows: Array[Vector3i] = [Vector3i(0, 4, 2), Vector3i(1, 3, 1)]
    menu.show_home("classic", "faithful")
    menu.set_paused(false)
    menu.show_pause()
    menu.set_sides(3, 1)
    menu.set_lineup(catalog, rows, 3)
    menu.set_paused(true)
    menu._activate("bots")
    _check("bots" not in menu._actions and not menu.is_managing_bots(), "pause needs a fresh lineup")
    menu.set_sides(3, 1)
    menu.set_orders(true)
    menu.set_lineup(catalog, rows, 3)
    _check_order_box("bots")
    _check_order_box("orders")
    menu._activate("bots")
    _check(menu.is_managing_bots() and menu._focus == "back", "safe bot editor default")
    menu._activate("bot_drop")
    _check("bot_drop" not in menu._actions and events.is_empty(), "keep the last opponent")
    menu._activate("bot_next")
    for i in 3:
        _click(75, 280)
    for level in range(1, 6):
        var title: String = DIFFICULTIES[level - 1]
        await process_frame
        _check(menu._bot_new.y == level and "Skill / " + title in menu.fitted,
                "add bot selector fits " + title)
        _check("Hurt Me Plenty" in menu.fitted and menu._bounds["slot1"].has_point(
                menu.fitted["Hurt Me Plenty"]), "lineup shows full skill beside long name")
        _click(453, 280)
    menu._activate("team_next")
    menu._activate("bot_add")
    _expect("add/1/5/1")
    _click(650, 107)
    _check_bot_bounds()
    _click(650, 430)
    _expect("drop/1")
    _key(KEY_ESCAPE)
    _check(menu._page == Front.Page.PAUSE and menu._focus == "bots" and events.is_empty(),
            "Escape restores Bots focus without resuming")
    for change in ["pause", "side", "lineup"]:
        menu.set_paused(true)
        menu.set_sides(4, 1)
        menu.set_lineup(catalog, rows, 3)
        menu._activate("bots")
        var point := Vector2(372, 430)
        _mouse(point, true)
        _check(menu._held == "bot_add", "hold addition before " + change)
        match change:
            "pause": menu.set_paused(false)
            "side": menu.set_sides(4, 2)
            "lineup": menu.set_lineup([], [], 0)
        _mouse(point, false)
        menu._activate("bot_add")
        _check(menu._focus == "resume" and "bots" not in menu._actions and events.is_empty(),
                "discard stale bot request on " + change)
    var solo: Array[Vector3i] = [Vector3i(1, 2, 0)]
    for rule in [0, 1]:
        menu.set_sides(rule, 0)
        menu.set_lineup(catalog, solo, 2)
        menu._activate("bots")
        _check("team_next" not in menu._actions and "team_prev" not in menu._actions
                and "bot_drop" not in menu._actions, "solo bot cannot leave or choose a team")
        menu._activate("bot_prev")
        menu._activate("bot_add")
        _expect("add/2/3/0")
        _key(KEY_ESCAPE)
    var full: Array[Vector3i] = []
    for i in 11:
        full.append(Vector3i(i % 3, 3, 0))
    menu.set_lineup(catalog, full, 11)
    menu._activate("bots")
    menu._activate("bot_add")
    _check("slot10" in menu._actions and "bot_add" not in menu._actions and events.is_empty(),
            "full lineup offers all eleven slots without addition")
    _check_bot_bounds()
    menu.set_paused(false)
    menu.set_sides(-1, -1)

func _check_server_panel(rendered: bool) -> void:
    var rows: Array[String] = [
        "Map\t" + "W".repeat(48), "Mode\tPractice", "Players\t4 / 8",
        "Time limit\t10 minutes", "Score limit\t20", "Bots\t3", "Skill\tHurt Me Plenty",
    ]
    for action in ["", "restart"]:
        menu.set_match_info(rows)
        if action.is_empty():
            menu.show_pause()
        else:
            menu.show_confirmation(action)
        await process_frame
        await process_frame
        _click(716, 220)
        _check(events.is_empty() and menu._focus == "resume", "server panel is read-only")
        _check(menu._match_rows.size() == 7 and menu._pause_status() == RUNNING,
                "server panel preserves live status")
        _check("Hurt Me Plenty" in menu.fitted, "server skill fits without truncation")
        if rendered:
            var image := stage.get_texture().get_image()
            if image == null or image.get_size() != stage.size:
                _check(false, "server panel readback")
            else:
                _check(_has_text(image, Rect2i(532, 68, 160, 32)), "server heading")
                _check(_has_text(image, Rect2i(682, 114, 218, 34)), "server first value")
                _check(not _has_text(image, Rect2i(904, 114, 50, 34)), "server value margin")
                _check(_has_text(image, Rect2i(682, 342, 218, 34)), "server last value")
                _check(_has_text(image, Rect2i(512, 404, 408, 32)), "profile caption")
    rows.clear()
    if menu._match_rows.size() == 7:
        var value := menu._match_rows[0][1]
        _check(value.ends_with("…") and ThemeDB.fallback_font.get_string_size(value,
                HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x <= 218, "long map fits with ellipsis")
    else:
        _check(false, "server snapshot ownership")
    menu.set_match_info([])
    _check(menu._match_rows.is_empty(), "empty snapshot clears panel")
    menu.set_match_info(["Mode\tPractice"])
    menu.show_loading("Preparing match")
    menu.show_pause()
    _check(menu._match_rows.is_empty(), "new match discards old server")
    menu.set_match_info(["Mode\tPractice"])
    menu.show_home("classic", "enhanced")
    _check(menu._match_rows.is_empty(), "home discards old server")

func _run() -> void:
    stage.size = Vector2i(960, 540)
    stage.render_target_update_mode = SubViewport.UPDATE_ALWAYS
    root.add_child(stage)
    var host := Node.new()
    stage.add_child(host)
    menu = TestFront.new()
    host.add_child(menu)
    menu.launch.connect(func(profile: String, preset: String) -> void:
        events.append(profile + "/" + preset))
    menu.content_requested.connect(func(profile: String, preset: String) -> void:
        events.append("content/" + profile + "/" + preset))
    menu.setup_requested.connect(func(profile: String, preset: String) -> void:
        events.append("setup/" + profile + "/" + preset))
    menu.players_requested.connect(func(profile: String, preset: String) -> void:
        events.append("players/" + profile + "/" + preset))
    menu.single_player.connect(func(preset: String) -> void: events.append("campaign/" + preset))
    menu.skirmish_requested.connect(func(preset: String) -> void: events.append("skirmish/" + preset))
    menu.demos_requested.connect(func() -> void: events.append("demos"))
    menu.demo_requested.connect(func(id: String) -> void: events.append(id))
    menu.demo_back.connect(func() -> void: events.append("demo_back"))
    menu.record_requested.connect(func(start: bool) -> void: events.append("record" if start else "stop"))
    menu.locate.connect(func(profile: String) -> void: events.append("locate/" + profile))
    menu.cancel_loading.connect(func() -> void: events.append("cancel"))
    menu.resume.connect(func() -> void: events.append("resume"))
    menu.match_controls_requested.connect(func() -> void: events.append("match_controls"))
    menu.side_requested.connect(func(side: int) -> void: events.append("side/%d" % side))
    menu.order_requested.connect(func(order: int) -> void: events.append("order/%d" % order))
    menu.bot_add_requested.connect(func(index: int, skill: int, team: int) -> void:
        events.append("add/%d/%d/%d" % [index, skill, team]))
    menu.bot_drop_requested.connect(func(slot: int) -> void: events.append("drop/%d" % slot))
    menu.restart.connect(func() -> void: events.append("restart"))
    menu.leave.connect(func() -> void: events.append("leave"))
    menu.exit_game.connect(func() -> void: events.append("quit"))
    await process_frame
    await process_frame
    _check(menu.size == Vector2(960, 540), "fill host")
    var content := menu._bounds["content"]
    _check(content.position.y > 137 and content.end.y <= 188, "Content clears title and profiles")
    _check(menu._bold.get_string_size(Front.LABEL.content, HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x
            <= content.size.x - 16, "Content label fits")
    for action in menu._actions:
        if action != "content":
            _check(not content.intersects(menu._bounds[action]), "Content clears " + action)
    var rendered := DisplayServer.get_name() != "headless"
    if rendered:
        var image := stage.get_texture().get_image()
        if image == null or image.get_size() != stage.size:
            _check(false, "viewport readback")
        else:
            _check(image.get_pixel(716, 220).g > 0.6, "seal center")
            # Sample inside the highlighted plate, clear of the dark PLAY lettering.
            var play := menu._bounds["play"]
            var fill := image.get_pixelv(Vector2i(play.position) + Vector2i(12, 13))
            var lower := image.get_pixelv(Vector2i(play.end) - Vector2i(14, 11))
            _check(fill.r > 0.7 and fill.r > fill.g and fill.g > fill.b
                    and lower.r > 0.7 and lower.g < fill.g, "primary action")
            _check(image.get_pixel(20, 20).r < 0.3, "steel background")
            _check(_has_text(image, Rect2i(268, 155, 82, 26)), "Credits button text")
            _check(_has_text(image, Rect2i(166, 155, 78, 26)), "Demos button text")
    _key(KEY_ENTER)
    _expect("classic/faithful")
    _click(338, 413)
    _expect("skirmish/faithful")
    menu.show_fault("SYNTHETIC", "Check the roster", false, true)
    _key(KEY_ENTER)
    _expect("skirmish/faithful")
    _key(KEY_ESCAPE)
    _click(220, 413)
    _expect("campaign/faithful")
    menu.show_fault("SYNTHETIC", "Check the catalog", true)
    _key(KEY_ENTER)
    _expect("campaign/faithful")
    _key(KEY_ESCAPE)
    await _check_graphics(rendered)
    await _check_credits(rendered)
    for i in 3:
        for j in 4:
            var selection: String = ["classic", "free", "live"][i] + "/" + ["faithful", "enhanced", "rt", "path"][j]
            _click(120 + i * 144, 220)
            _click([93, 190, 300, 419][j], 316)
            _click(271, 168)
            _check(menu._page == Front.Page.CREDITS, "open Credits for " + selection)
            _key(KEY_ESCAPE)
            _check(menu._page == Front.Page.HOME and menu._focus == "credits"
                    and menu._profile + "/" + menu._preset == selection and events.is_empty(),
                    "Escape preserves " + selection)
            _click(408, 168)
            _expect("content/" + selection)
            _click(850, 380)
            _expect("setup/" + selection)
            _click(640, 380)
            _expect("players/" + selection)
            _click(112, 413)
            _expect(selection)
    _click(408, 220)
    _key(KEY_UP)
    _key(KEY_ENTER)
    _key(KEY_ENTER, true)
    _expect("content/live/path")
    menu.hide()
    menu.show_home("live", "rt")
    menu.show()
    _mouse(content.get_center(), true, true)
    _mouse(content.get_center(), false)
    _check(events.is_empty() and menu._focus == "play", "ignore second click on return home")
    _mouse(Vector2(400, 413), true)
    _mouse(Vector2(90, 413), false)
    _key(KEY_ENTER, true)
    _check(events.is_empty(), "drag cancellation and key repeat")
    menu.show_loading("Leaving match", false)
    await process_frame
    _click(410, 413)
    _key(KEY_ENTER)
    _key(KEY_ESCAPE)
    _check(events.is_empty() and menu._actions.is_empty(), "mandatory loading")
    menu.show_loading("Preparing match")
    await process_frame
    _key(KEY_ESCAPE, true)
    _check(events.is_empty(), "held escape during loading")
    _key(KEY_ESCAPE)
    _key(KEY_ESCAPE)
    _click(410, 413)
    _expect("cancel")
    _check(menu._page == Front.Page.LOADING, "wait for cancellation by host")
    menu.show_loading("Preparing match")
    _click(410, 413)
    _expect("cancel")
    menu.show_fault("SYNTHETIC", "Check the selected content. ".repeat(18))
    await process_frame
    _key(KEY_PAGEDOWN)
    _check(menu._scroll > 0, "scroll forward")
    _key(KEY_PAGEUP)
    _check(menu._scroll == 0, "scroll back")
    _key(KEY_ENTER)
    _expect("live/rt")
    _key(KEY_RIGHT)
    _key(KEY_SPACE)
    _expect("locate/live")
    _click(120, 415)
    _expect("live/faithful")
    _key(KEY_ESCAPE)
    _key(KEY_ENTER)
    _expect("live/faithful")
    menu.show_home("free", "rt")
    menu.show_fault("SYNTHETIC", "Bundled files missing.")
    await process_frame
    _check(not menu._actions.has("locate"), "Free has no external content")
    _click(370, 352)
    _expect("free/rt")
    _key(KEY_DOWN)
    _key(KEY_ENTER)
    _expect("free/faithful")
    _key(KEY_RIGHT)
    _key(KEY_ENTER)
    _key(KEY_ENTER)
    _expect("free/faithful")
    for mode in ["classic", "free", "live"]:
        menu.show_home(mode, "faithful")
        menu.show_fault("STOP_FAILED", "Exit the game before starting another match.")
        await process_frame
        _key(KEY_ESCAPE)
        _key(KEY_ENTER, true)
        _check(menu._actions == ["quit"] and menu._focus == "quit" and events.is_empty(),
                "uncertain exit blocks retry and implicit quit")
        _key(KEY_ENTER)
        _expect("quit")
        _click(210, 351)
        _expect("quit")
        menu.show_fault("DEMO_WRITE", "Recording not saved.")
        _check(menu._actions == ["back"], "a quick match cannot retry a lost recording")
        _key(KEY_ENTER)
        _check(menu._page == menu.Page.HOME and events.is_empty(), "return after recording failure")
    # A press may change pages before its matching release arrives.
    for code in [KEY_ENTER, KEY_KP_ENTER, KEY_SPACE]:
        menu.show_home("classic", "enhanced")
        _key_edge(code, true)
        _expect("classic/enhanced")
        menu.show_loading("Preparing match")
        _key_edge(code, false)
        _check(events.is_empty(), "action release after launch")
    menu.show_home("classic", "enhanced")
    _mouse(Vector2(410, 413), true)
    menu.show_loading("Preparing match")
    _mouse(Vector2(410, 413), false)
    _check(events.is_empty(), "mouse release after page change")
    await _check_demos(rendered)
    await _check_recording(rendered)
    _check_match_controls()
    await _check_sides(rendered)
    await _check_orders(rendered)
    await _check_bots()
    await _check_server_panel(rendered)
    _mouse(Vector2(410, 390), true)
    menu.show_pause()
    _check(menu._pause_status() == RUNNING, "opening the menu does not imply a pause")
    _mouse(Vector2(410, 390), false)
    _check(events.is_empty() and menu._focus == "resume", "overlapping quit buttons")
    menu.hide()
    _key_edge(KEY_ESCAPE, true)
    menu.show_pause()
    menu.show()
    _key_edge(KEY_ESCAPE, false)
    _mouse(Vector2(410, 370), false)
    _check(events.is_empty() and menu._focus == "resume", "opening input release")
    await process_frame
    _key(KEY_ESCAPE)
    _expect("resume")
    _key(KEY_DOWN)
    menu.set_paused(true)
    await process_frame
    _check(menu._pause_status() == "Match paused." and menu._focus == "restart",
            "pause acknowledgement preserves selection")
    _key(KEY_ENTER)
    _expect("restart")
    menu.show_confirmation("restart")
    await process_frame
    _check(menu._pause_status() == "Match paused." and menu._focus == "resume",
            "confirmation keeps the applied pause")
    _key(KEY_RIGHT)
    menu.set_paused(false)
    await process_frame
    _check(menu._pause_status() == RUNNING and menu._focus == "restart" and menu.is_confirming(),
            "pause withdrawal preserves the pending decision")
    _key(KEY_ENTER)
    _expect("restart")
    menu.set_paused(true)
    menu.show_pause()
    _check(menu._pause_status() == "Match paused.", "pause applied before opening")
    menu.set_paused(true, "DLSS SR", Vector4i(1408, 792, 2560, 1440))
    _check(menu._pause_status() == "Paused  /  DLSS SR  1408x792 to 2560x1440",
            "pause shows actual SR input and output")
    menu.set_paused(true, "DLSS RR", Vector4i(1280, 720, 3840, 2160))
    _check(menu._pause_status() == "Paused  /  DLSS RR  1280x720 to 3840x2160",
            "late completion updates the held menu")
    menu.set_paused(true, "Trace", Vector4i(1792, 1008, 2560, 1440))
    _check(menu._pause_status() == "Paused  /  Trace  1792x1008 to 2560x1440",
            "a known trace size does not assert deferred reconstruction success")
    for feature: String in ["SR", "RR"]:
        var sizes := Vector4i(1280, 720, 3840, 2160)
        menu.set_paused(true, feature + " unconfirmed", sizes)
        _check(menu._pause_status() == "Paused  /  %s unconfirmed  1280×720 → 3840×2160" % feature,
                "fixed deferred trace shows sizes without claiming reconstruction")
        for reason: String in ["unavailable", "size mismatch", "setup failed", "recording failed",
                "frame failed", "binding failed"]:
            menu.set_paused(true, feature + " " + reason, sizes)
            _check(menu._pause_status() == "Paused  /  Native denoising (%s %s)" % [feature, reason],
                    "native fallback replaces the previous request")
        menu.set_paused(true, "DLSS " + feature, sizes)
        _check(menu._pause_status() == "Paused  /  DLSS %s  1280x720 to 3840x2160" % feature,
                "a verified recovery clears the failure")
    menu.set_paused(true, "RR unknown", Vector4i(1280, 720, 3840, 2160))
    _check(menu._pause_status() == "Match paused.", "ignore arbitrary provider text")
    menu.set_paused(true, "DLSS SR", Vector4i.ZERO)
    _check(menu._pause_status() == "Match paused.", "missing input clears the previous result")
    menu.set_paused(false, "DLSS SR", Vector4i(1280, 720, 2560, 1440))
    _check(menu._pause_status() == "Gameplay continues while this menu is open.",
            "unconfirmed pause ignores any previous scaling")
    menu.set_paused(true)
    _check(menu._pause_status() == "Match paused.", "no scaling retained after resume")
    menu.set_paused(false)
    _key(KEY_DOWN)
    _key(KEY_TAB)
    _key(KEY_ENTER)
    _expect("leave")
    _click(410, 370)
    _expect("quit")
    for action in ["restart", "leave", "quit"]:
        menu.show_pause()
        _check(not menu.is_confirming(), "pause is a request")
        menu.show_confirmation(action)
        await process_frame
        _check(menu.is_confirming() and menu._focus == "resume", "safe default")
        _check(menu._pause_status() == RUNNING, "unpaused confirmation")
        _click(150, 310)
        _click(150, 370)
        _click(410, 370)
        _key(KEY_ENTER, true)
        _check(events.is_empty(), "pause double click and held enter")
        _key(KEY_ENTER)
        _expect("resume")
        menu.show_confirmation(action)
        _key(KEY_RIGHT)
        _key(KEY_ESCAPE)
        _expect("resume")
        menu.show_confirmation(action)
        _key(KEY_TAB)
        _key(KEY_ENTER)
        _key(KEY_ENTER)
        _click(390, 430)
        _expect(action)
        _check(menu.is_confirming(), "confirmation identity survives dispatch")
        menu.show_confirmation(action)
        _click(390, 430)
        _click(390, 430)
        _key(KEY_ESCAPE)
        _expect(action)
    # The confirmation overlaps both Cancel on the replacement launch and
    # Back when the previous match could not finish its recording.
    for failed_recording in [false, true]:
        menu.show_confirmation("restart")
        _click(390, 430)
        _expect("restart")
        menu.show_loading("Restarting the match", false)
        if failed_recording:
            menu.show_fault("DEMO_WRITE", "Recording not saved.", true)
        else:
            menu.show_loading("Loading arena")
        _mouse(Vector2(390, 430), true, true)
        _mouse(Vector2(390, 430), false)
        _check(events.is_empty() and menu._focus == ("retry" if failed_recording else "cancel")
                and ("back" if failed_recording else "cancel") in menu._actions,
                "restart does not activate the next page")
        _click(390, 430)
        if failed_recording:
            _check(menu._page == Front.Page.HOME, "intentional Back after restart fault")
        else:
            _expect("cancel")
    menu.show_confirmation("leave")
    _mouse(Vector2(390, 430), true)
    menu.hide()
    menu.show()
    _mouse(Vector2(390, 430), false)
    _check(events.is_empty() and menu._focus == "resume", "discard hidden confirmation press")
    _click(160, 430)
    _expect("resume")
    menu.show_confirmation("invalid")
    _check(not menu.is_confirming(), "invalid confirmation returns to pause")
    menu.hide()
    _key(KEY_ESCAPE)
    _click(410, 370)
    _check(events.is_empty(), "hidden input")
    stage.size = Vector2i(1600, 720)
    menu.show_home("free", "enhanced")
    menu.show()
    await process_frame
    _check(menu.size == Vector2(1600, 720), "wide host")
    _click(60, 550)
    _check(events.is_empty(), "wide margin")
    _click(416, 550)
    _expect("free/enhanced")
    menu.free_only = true
    menu.show_home("classic", "faithful")
    _key(KEY_ENTER)
    _expect("free/faithful")
    _check("classic" not in menu._actions and "live" not in menu._actions, "Free only")
    _click(704, 224)
    _expect("content/free/faithful")
    _key(KEY_LEFT)
    _key(KEY_ENTER)
    _check(menu._page == Front.Page.CREDITS, "Free only Credits")
    _click(368, 573)
    _check(menu._page == Front.Page.HOME and menu._focus == "credits"
            and "classic" not in menu._actions and "live" not in menu._actions
            and events.is_empty(), "wide mouse Back preserves Free only")
    _key(KEY_TAB)
    _key(KEY_SPACE)
    _expect("content/free/faithful")
    stage.queue_free()
    await process_frame
    if not failed:
        print("QR_UI_OK profiles=3 presets=4 readback=", rendered)
    quit(1 if failed else 0)
