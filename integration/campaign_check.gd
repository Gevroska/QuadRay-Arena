# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# Disposable synthetic catalog and progress. No disk, game or extension access.
const Campaign := preload("res://campaign.gd")

class Fixture:
    extends "res://profile.gd"

    func _init() -> void:
        _progress = {"rows": [], "medals": EMPTY.duplicate()}
        for i in STAGES * SKILLS:
            _progress.rows.append([])

    # Keep the real tier rules and statistics without opening a save directory.
    func is_unlocked(stage: int) -> bool:
        return stage >= 0 and stage < STAGES and _unlocked(_progress.rows, stage)

    func is_complete() -> bool:
        return _won(_progress.rows, STAGES - 1)

    func win(stage: int, skill: int) -> void:
        _progress.rows[_index(stage, skill)] = [1, 0, 0, 0, 0, 0, 0]

var viewport := SubViewport.new()
var menu := Campaign.new()
var progress := Fixture.new()
var records: Array = []
var events: Array[String] = []
var failed := false

func _initialize() -> void:
    _run.call_deferred()

func _check(condition: bool, label: String) -> void:
    if not condition:
        failed = true
        push_error("Campaign check failed: " + label)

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

func _mouse(x: int, y: int, down: bool) -> void:
    var event := InputEventMouseButton.new()
    event.position = Vector2(x, y)
    event.global_position = event.position
    event.button_index = MOUSE_BUTTON_LEFT
    event.button_mask = MOUSE_BUTTON_MASK_LEFT if down else 0
    event.pressed = down
    viewport.push_input(event, true)

func _click(x: int, y: int) -> void:
    _mouse(x, y, true)
    _mouse(x, y, false)

func _run() -> void:
    viewport.size = Vector2i(960, 540)
    viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
    root.add_child(viewport)
    viewport.add_child(menu)
    menu.play.connect(func(stage: int, skill: int) -> void: events.append("%d/%d" % [stage, skill]))
    menu.back.connect(func() -> void: events.append("back"))
    menu.retry_save.connect(func() -> void: events.append("retry"))
    menu.discard_and_quit.connect(func() -> void: events.append("discard"))
    for i in 26:
        var opponents := ["Opponent"]
        if i == 2:
            for j in 17:
                opponents.append("Opponent %d" % j)
        var record := {"index": i, "title": "Arena %d" % i, "map": "fixture%d" % i,
                "opponents": opponents, "fraglimit": 1 + i, "timelimit": i}
        opponents.make_read_only()
        record.make_read_only()
        records.append(record)
    records.make_read_only()
    menu.show_catalog(records, progress, 0, 1)
    await process_frame
    await process_frame
    _check(menu.size == Vector2(960, 540), "fill host")
    _key(KEY_ENTER)
    _expect("0/1")
    _click(385, 383)
    _click(145, 445)
    _expect("0/5")
    _click(205, 95)
    await process_frame
    _check(menu._stage == 1 and "play" not in menu._actions, "tier preview stays locked")
    _click(145, 445)
    _key(KEY_ENTER)
    _check(events.is_empty(), "locked confirmation")
    _key(KEY_ESCAPE)
    _expect("back")

    var result := {"index": 0, "skill": 5, "rank": 2, "score": -1,
            "awards": [1, 0, 2, 0, -1, 0], "board": []}
    for i in 10:
        result.board.append({"place": i + 1, "score": -i, "player": i == 1, "slot": i})
    menu.show_catalog(records, progress, 0, 5)
    _mouse(145, 445, true)
    menu.show_result(result, progress, false)
    _mouse(145, 445, false)
    await process_frame
    menu.show_catalog(records, progress, 0, 1)
    _key(KEY_ESCAPE)
    _key(KEY_SPACE, true)
    _check(events.is_empty() and menu._actions == ["retry"], "unsaved result cannot be discarded")
    menu.confirm_unsaved_exit()
    _key(KEY_ENTER)
    _check(menu._actions == ["retry"], "default retains unsaved result")
    menu.confirm_unsaved_exit()
    _key(KEY_TAB)
    _key(KEY_ESCAPE)
    _check(menu._result == result and menu._actions == ["retry"], "cancel retains result")
    menu.confirm_unsaved_exit()
    _key(KEY_TAB)
    _key(KEY_ENTER)
    _key(KEY_ENTER)
    _expect("discard")
    menu.show_result(result, progress, false)
    _key(KEY_PAGEDOWN)
    _check(menu._scroll == 2, "last scoreboard rows")
    _key(KEY_PAGEUP)
    _check(menu._scroll == 0, "first scoreboard rows")
    _key(KEY_ENTER)
    _key(KEY_ENTER)
    _click(145, 445)
    _expect("retry")
    _check(menu._result == result and menu._actions.is_empty(), "wait for save response")
    menu.show_result(result, progress, false)
    _click(320, 445)
    _expect("retry")
    menu.show_result(result, progress, true)
    await process_frame
    _check("next" not in menu._actions, "no next arena after a loss")
    _key(KEY_KP_ENTER)
    _expect("0/5")
    _key(KEY_ESCAPE)
    _check(menu._result.is_empty() and menu._skill == 5 and not progress.is_unlocked(1),
            "saved loss returns to catalog without unlocking")
    _key(KEY_ESCAPE)
    _expect("back")

    result.rank = 1
    result.score = 1
    result.awards = [0, 0, 0, 0, 1, 0]
    result.board = [{"place": 1, "score": 1, "player": true, "slot": 0}]
    menu.show_result(result, progress, false)
    _check(menu._actions == ["retry"], "unsaved victory cannot advance")
    progress.win(0, 5)
    menu.show_result(result, progress, true)
    await process_frame
    _check(menu._focus == "next", "saved training win offers next arena")
    _key(KEY_ENTER)
    _check(menu._result.is_empty() and events.is_empty() and menu._stage == 1
            and menu._tier == 1 and menu._skill == 5, "training leads to first arena before play")
    _key(KEY_ENTER)
    _expect("1/5")
    menu.show_result(result, progress, true)
    _click(145, 445)
    _expect("0/5")
    _key(KEY_ESCAPE)
    _check(menu._result.is_empty() and menu._stage == 0, "escape keeps the completed arena")
    _click(205, 95)
    _click(180, 218)
    _key(KEY_PAGEDOWN)
    _check(menu._stage == 2 and menu._scroll > 0, "opponent list scroll")
    _key(KEY_DOWN)
    _key(KEY_DOWN)
    _key(KEY_DOWN)
    _key(KEY_SPACE)
    _click(145, 445)
    _expect("2/3")
    progress.win(2, 3)
    result.index = 2
    result.skill = 3
    menu.show_result(result, progress, true)
    _click(800, 445)
    _click(800, 445)
    _check(events.is_empty() and menu._stage == 1 and menu._skill == 3,
            "out-of-order win finds earlier gap and double click does not play")
    progress.win(1, 1)
    progress.win(4, 5)
    progress.win(2, 4)
    result.skill = 4
    menu.show_result(result, progress, true)
    _key(KEY_ENTER)
    _check(menu._stage == 3 and menu._skill == 4, "replay skips wins at other difficulties")
    progress.win(3, 4)
    result.index = 3
    menu.show_result(result, progress, true)
    _click(800, 445)
    _check(events.is_empty() and menu._tier == 2 and menu._stage == 5, "first tier to second")
    _key(KEY_ENTER)
    _expect("5/4")
    for i in range(5, 24):
        progress.win(i, 1 + i % 5)
    menu.show_catalog(records, progress, 25, 4)
    _check("play" not in menu._actions, "final still locked")
    progress.win(24, 4)
    menu.show_catalog(records, progress, 25, 4)
    _check(not progress.is_complete(), "unlocking the final is not a victory")
    _key(KEY_ENTER)
    _expect("25/4")
    progress.win(25, 4)
    result.index = 25
    result.skill = 4
    menu.show_result(result, progress, true)
    _check("next" not in menu._actions and menu._focus == "back", "no next arena after completion")
    _click(320, 445)
    _check(progress.is_complete(), "final victory")
    _check(menu._result.is_empty() and menu._tier == 7, "final victory returns to final tier")
    menu.hide()
    _key(KEY_ESCAPE)
    _click(145, 445)
    _check(events.is_empty(), "hidden input")
    viewport.size = Vector2i(1600, 720)
    menu.show()
    await process_frame
    _click(60, 593)
    _click(352, 593)
    _expect("25/4")
    viewport.queue_free()
    await process_frame
    if not failed:
        print("QR_CAMPAIGN_OK")
    quit(1 if failed else 0)
