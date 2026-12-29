# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# Synthetic catalog and versioned saves. The runner disposes of QR_SLOT_TEST.
const Profile := preload("res://profile.gd")
const TIER_ENDS := [0, 4, 8, 12, 16, 20, 24, 25]
const DIFFICULTIES := ["I Can Win", "Bring It On", "Hurt Me Plenty", "Hardcore", "NIGHTMARE!"]
const PREVIEW_TITLE := "Windward Observatory Deck"

class RecoveryProfile extends "res://profile.gd":
    var restore_on_write := false
    var restore_after_archive := ""
    var interrupt_after_archive := false
    var staged := ""
    var interrupted := false

    func _write_new(file_name: String, text: String) -> Error:
        var status := super._write_new(file_name, text)
        if status != OK or _damaged.is_empty() or not file_name.begins_with(_damaged + ".tmp-"):
            return status
        staged = file_name
        if restore_on_write:
            restore_on_write = false
            status = _dir.rename(_damaged, _damaged + ".broken")
            if status == OK:
                status = _dir.rename(_damaged + ".saved", _damaged)
        return status

    func _preserve_damaged(target: String) -> Error:
        var status := super._preserve_damaged(target)
        if status == OK and not restore_after_archive.is_empty():
            var kind := restore_after_archive
            restore_after_archive = ""
            if kind == "damaged":
                return _write_new(target, "{")
            if kind == "active":
                status = _dir.rename(_current, _current + ".held")
                if status != OK: return status
                return _dir.rename(target + ".saved", _current)
            return _dir.rename(target + ".saved", target)
        if status == OK and interrupt_after_archive:
            # Move only the verified scratch file so the real final rename fails.
            interrupt_after_archive = false
            status = _dir.rename(staged, staged + ".held")
            interrupted = status == OK
        return status

class RestoreProfile extends "res://profile.gd":
    var backup := ""
    var restore_to := ""
    var during_hint := false
    var during_attempt_write := false
    var staged := false

    func _write_new(file_name: String, text: String) -> Error:
        var status := super._write_new(file_name, text)
        if status == OK and not backup.is_empty():
            if during_attempt_write and ".attempt.tmp-" not in file_name: return status
            staged = true
            if not during_hint: return _restore()
        return status

    func _read_attempt(bank: String, progress: Dictionary) -> int:
        var rank := super._read_attempt(bank, progress)
        if during_hint and staged and not backup.is_empty(): _restore()
        return rank

    func _restore() -> Error:
        var status := _dir.rename(backup, restore_to)
        if status == OK: backup = ""
        return status

# Observe the menu's own font, available width and placement even in headless runs.
class Campaign extends "res://campaign.gd":
    var fitted: Dictionary[String, Vector2] = {}
    var cells: Dictionary[Vector2, String] = {}
    var title_pixels := 0

    func _draw() -> void:
        fitted.clear()
        cells.clear()
        title_pixels = 0
        super._draw()

    func _text(at: Vector2, value: String, pixels: int, color: Color, width: float,
            centered := false, bold := false) -> void:
        super._text(at, value, pixels, color, width, centered, bold)
        var font: Font = _bold if bold else ThemeDB.fallback_font
        if font.get_string_size(value, HORIZONTAL_ALIGNMENT_LEFT, -1, pixels).x <= width:
            fitted[" ".join(value.split(" ", false))] = at + Vector2(width * 0.5, 0)
            cells[at] = value
            if at == Vector2(458, 164) and bold and width <= 260:
                title_pixels = pixels

var viewport := SubViewport.new()
var menu := Campaign.new()
var folder := ""
var progress := Profile.new()
var records: Array = []
var events: Array[String] = []
var failed := false

func _initialize() -> void:
    var parent := OS.get_environment("QR_SLOT_TEST")
    folder = parent.path_join("campaign")
    if not Profile._valid_root(parent) or DirAccess.make_dir_absolute(folder) != OK:
        push_error("Provide a disposable QR_SLOT_TEST directory with no campaign folder.")
        menu.free()
        viewport.free()
        quit(2)
        return
    _run.call_deferred()

func _check(condition: bool, label: String) -> void:
    if not condition:
        failed = true
        push_error("Campaign check failed: " + label)

func _expect(value: String) -> void:
    _check(events.size() == 1 and events[0] == value, value)
    events.clear()

func _win(stage: int, skill: int) -> void:
    _check(progress.record(stage, skill, 1, [0, 0, 0, 0, 1, 0]) == OK, "save victory")

func _selection(stage: int, skill: int, label: String) -> void:
    _check(menu._result.is_empty() and menu._stage == stage and menu._skill == skill
            and menu._records.size() == 26 and menu._records[stage] == records[stage]
            and menu._tier == TIER_ENDS.bsearch(stage) and "stage%d" % stage in menu._actions
            and "skill%d" % skill in menu._actions and "play" in menu._actions
            and menu._focus == "play" and events.is_empty(), label)

func _reopen(stage: int, skill: int, label: String, slot := 0) -> void:
    progress = Profile.new()
    _check(progress.open_profile(folder, "classic", slot, "a".repeat(64)) == OK
            and not progress.recovered, "open career " + label)
    menu.resume_catalog(records, progress)
    _selection(stage, skill, label)

func _career_bests(stage: int, skill: int) -> Array:
    # Accuracy is a single medal even though both matches earned it.
    return [1, skill, skill, 1, stage + 1, 1]

func _check_outcome(stage: int, skill: int, won: bool, totals: Array) -> void:
    var rank := 1 if won else 2
    var label := "stage %d skill %d rank %d" % [stage, skill, rank]
    var awards := [1, skill, 0, 1, stage + 1, 1] if won else [1, 0, skill, 0, -stage - skill, 0]
    var best := _career_bests(stage, skill) if won else awards.duplicate()
    for i in awards.size():
        totals[i] += awards[i]
    _check(progress.record(stage, skill, rank, awards) == OK, "record " + label)
    if failed:
        return

    var advance := won and stage < 25
    var selected := stage + 1 if advance else stage
    var tier := TIER_ENDS.bsearch(selected)
    var unlock := tier if tier > TIER_ENDS.bsearch(stage) else 0
    var notice := ""
    if unlock > 0:
        notice = "Final unlocked" if unlock == 7 else "Tier %d unlocked" % unlock
    menu.show_result({"index": stage, "skill": skill, "rank": rank, "awards": awards,
            "score": awards[4], "board": [], "new_tier": unlock}, progress, true)
    var action := "next" if advance else ("back" if won else "play")
    _check(menu._focus == action and ("next" in menu._actions) == advance
            and menu._unlock_notice() == notice, "result actions " + label)
    _key(KEY_ENTER)
    if won:
        _selection(selected, skill, "continue " + label)
    else:
        _expect("%d/%d" % [stage, skill])

    _reopen(selected, skill, "resume " + label, skill)
    _check(progress.last_stage == stage and progress.last_skill == skill
            and progress.best_rank(stage, skill) == rank and progress.best_awards(stage, skill) == best
            and progress.medal_totals() == totals, "saved result " + label)
    _check(progress.is_complete() == (won and stage == 25), "completion " + label)
    for arena in 26:
        _check(progress.is_unlocked(arena) == (arena <= TIER_ENDS[tier]), "unlock %d after " % arena + label)
    _key(KEY_ENTER)
    _expect("%d/%d" % [selected, skill])

func _check_careers() -> void:
    # Each skill gets a fresh slot so wins at other skills cannot open a tier.
    for skill in range(1, 6):
        _reopen(0, 1, "fresh skill slot %d" % skill, skill)
        menu.show_catalog(records, progress, 0, skill)
        _key(KEY_ENTER)
        _expect("0/%d" % skill)
        var totals := [0, 0, 0, 0, 0, 0]
        for stage in 26:
            for won in [false, true]:
                if failed:
                    return
                _check_outcome(stage, skill, won, totals)
        # Check that later saves preserved earlier wins and left other skills empty.
        for stage in 26:
            for row in range(1, 6):
                var rank := 1 if row == skill else 0
                var best := _career_bests(stage, skill) if rank == 1 else [0, 0, 0, 0, 0, 0]
                _check(progress.best_rank(stage, row) == rank and progress.best_awards(stage, row) == best,
                        "slot %d stage %d skill %d" % [skill, stage, row])

func _key(code: Key, echo := false) -> void:
    for down in [true, false]:
        var event := InputEventKey.new()
        event.keycode = code
        event.pressed = down
        event.echo = echo
        viewport.push_input(event, true)

func _mouse(x: int, y: int, down: bool, double_click := false, canceled := false) -> void:
    var event := InputEventMouseButton.new()
    event.position = Vector2(x, y)
    event.global_position = event.position
    event.button_index = MOUSE_BUTTON_LEFT
    event.button_mask = MOUSE_BUTTON_MASK_LEFT if down else 0
    event.pressed = down
    event.double_click = double_click
    event.canceled = canceled
    viewport.push_input(event, true)

func _click(x: int, y: int) -> void:
    _mouse(x, y, true)
    _mouse(x, y, false)

func _check_keep_default(action: String) -> void:
    var hover := InputEventMouseMotion.new()
    hover.position = menu._origin() + menu._bounds[action].get_center() * menu._zoom()
    hover.global_position = hover.position
    viewport.push_input(hover, true)
    _check(menu._focus == "keep" and events.is_empty(), "hover cannot select " + action)
    _key(KEY_TAB)
    _check(menu._focus == action, "keyboard can still select " + action)
    _mouse(roundi(hover.position.x), roundi(hover.position.y), true)
    _check(menu._held == action and menu._focus == "keep", "press waits for release on " + action)
    _mouse(480, 380, false)
    _check(menu._focus == "keep" and menu._held.is_empty() and events.is_empty(),
            "canceled click restores Keep after selecting " + action)
    _mouse(roundi(hover.position.x), roundi(hover.position.y), true)
    _mouse(roundi(hover.position.x), roundi(hover.position.y), false, false, true)
    _check(menu._focus == "keep" and menu._held.is_empty() and action in menu._actions and events.is_empty(),
            "canceled release over the button cannot approve " + action)
    _key(KEY_ENTER)

func _check_difficulties() -> void:
    # Start on a full tier so all four stage rows compete for space.
    for level in range(1, 6):
        var action := "skill%d" % level
        var box := menu._bounds[action]
        _check(Rect2(52, 144, 372, 276).encloses(box), "visible " + action)
        for other in menu._actions:
            if other != action:
                _check(not box.intersects(menu._bounds[other]), action + " clears " + other)
    _reopen(0, 1, "difficulty selection", 7)
    await process_frame
    for level in range(1, 6):
        var title: String = DIFFICULTIES[level - 1]
        var box := menu._bounds["skill%d" % level]
        _check(title in menu.fitted and box.has_point(menu.fitted[title]), "button fits " + title)
        var point := menu._origin() + box.get_center() * menu._zoom()
        _click(roundi(point.x), roundi(point.y))
        await process_frame
        _check(menu._skill == level and menu._focus == "skill%d" % level
                and "DIFFICULTY / %s / No result" % title in menu.fitted, "select " + title)
        point = menu._origin() + menu._bounds["play"].get_center() * menu._zoom()
        _click(roundi(point.x), roundi(point.y))
        _expect("0/%d" % level)
        _check(progress.record(0, level, 2, Profile.EMPTY) == OK, "save " + title)
        menu.show_result({"index": 0, "skill": level, "rank": 2, "score": -1,
                "awards": Profile.EMPTY, "board": []}, progress, true)
        await process_frame
        _check("Difficulty / " + title in menu.fitted and "Retry on " + title in menu.fitted,
                "result and retry fit " + title)
        _key(KEY_ENTER)
        _expect("0/%d" % level)
        _reopen(0, level, title, 7)
        await process_frame
        _check(progress.best_rank(0, level) == 2 and "DIFFICULTY / %s / Best rank #2" % title in menu.fitted,
                "restore name and rank for " + title)

func _check_standings() -> void:
    # Score order differs from both the slot order and the catalog. Keep the tie.
    var board := [
        {"place": 1, "slot": 6, "score": 12, "player": false, "opponent": "SkyFox"},
        {"place": 2, "slot": 4, "score": 9, "player": false, "opponent": "rED_2"},
        {"place": 2, "slot": 0, "score": 9, "player": true, "opponent": "Ignored"},
        {"place": 4, "slot": 7, "score": 5, "player": false, "opponent": ""},
        {"place": 5, "slot": 1, "score": 4, "player": false},
        {"place": 6, "slot": 3, "score": 1, "player": false, "opponent": "Swift"},
        {"place": 7, "slot": 5, "score": 0, "player": false, "opponent": "Dusk"},
        {"place": 8, "slot": 2, "score": -11, "player": false, "opponent": "W".repeat(48)},
    ]
    menu.show_result({"index": 0, "skill": 5, "rank": 2, "score": 9,
            "awards": [0, 0, 0, 0, 9, 0], "board": board}, progress, true)
    await process_frame
    var last: String = menu.cells.get(Vector2(144, 381), "")
    _check(last.begins_with("W") and last.ends_with("…")
            and ThemeDB.fallback_font.get_string_size(last, HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x <= 160,
            "longest bot identifier fits before the score")
    var labels := ["SkyFox", "rED_2", "You", "Slot 7", "Slot 1", "Swift", "Dusk", last]
    for i in board.size():
        var y := 164 + i * 31
        _check(menu.cells.get(Vector2(52, y)) == "#%d" % board[i].place
                and menu.cells.get(Vector2(144, y)) == labels[i]
                and menu.cells.get(Vector2(314, y)) == str(board[i].score),
                "standing, name and score at row %d" % i)

func _check_replay_retry() -> void:
    # One arena can be a win on one difficulty and an unfinished retry on another.
    var key := "f".repeat(64)
    var career := Profile.new()
    _check(career.open_profile(folder, "classic", 0, key) == OK, "open replay slot")
    _check(career.record(0, 1, 1, Profile.EMPTY) == OK and career.record(1, 2, 1, Profile.EMPTY) == OK,
            "win training and first arena")
    _check(career.record(1, 5, 2, Profile.EMPTY) == OK, "lose first attempt on Nightmare")
    menu.show_result({"index": 1, "skill": 5, "rank": 2, "score": 0, "board": [],
            "awards": Profile.EMPTY}, career, true)
    _check(menu._focus == "play", "defeat offers retry")
    menu._activate("play")
    _expect("1/5")
    _check(career.open_profile(folder, "classic", 1, key) == OK, "switch to another slot")
    menu.resume_catalog(records, career)
    _selection(0, 1, "new slot starts at training")
    _check(career.open_profile(folder, "classic", 0, key) == OK, "restore replay slot")
    menu.resume_catalog(records, career)
    _selection(1, 5, "restore the failed difficulty even after an easier victory")
    await process_frame
    const RETRY := "Won on another difficulty. Play to try again."
    _check(RETRY in menu.fitted and "DIFFICULTY / NIGHTMARE! / Best rank #2" in menu.fitted,
            "the easier win does not mask the restored retry")
    _click(210, 350)
    await process_frame
    _check("You won on this difficulty. Replay to improve your bests." in menu.fitted
            and menu._skill == 2, "select the winning difficulty")
    _click(350, 350)
    await process_frame
    _check("Won on another difficulty. Try this one." in menu.fitted
            and menu._skill == 3, "an unplayed difficulty is not a retry")
    _click(330, 390)
    _mouse(145, 445, true)
    menu.get_window().focus_exited.emit()
    _mouse(145, 445, false)
    await process_frame
    _check(RETRY in menu.fitted and events.is_empty(), "focus loss cancels the press and keeps the retry")
    _click(145, 445)
    _expect("1/5")
    _check(career.best_rank(1, 2) == 1 and career.best_rank(1, 5) == 2 and career.is_unlocked(2),
            "retry retains the earlier victory and unlocked arenas")
    _check(career.record(1, 5, 1, Profile.EMPTY) == OK
            and career.open_profile(folder, "classic", 0, key) == OK, "reopen after winning the retry")
    menu.resume_catalog(records, career)
    _selection(2, 5, "victory still resumes at the first unwon arena")

func _check_same_skill_retry() -> void:
    var key := "f".repeat(64)
    var career := Profile.new()
    var awards := [1, 0, 0, 0, 3, 0]
    _check(career.open_profile(folder, "classic", 2, key) == OK and not career.last_rank,
            "new career has no last attempt")
    _check(career.record(0, 5, 1, Profile.EMPTY) == OK and career.record(0, 5, 2, awards) == OK,
            "win then lose the same difficulty")
    _check(career.open_profile(folder, "classic", 3, key) == OK and not career.last_rank
            and career.open_profile(folder, "classic", 2, "e".repeat(64)) == OK and not career.last_rank,
            "slot and content changes clear the last attempt")
    _check(career.open_profile(folder, "classic", 2, key) == OK and career.last_rank == 2
            and career.best_rank(0, 5) == 1 and career.is_unlocked(1) and career.medal_totals() == awards,
            "last attempt cannot replace bests, awards or unlocks")
    menu.resume_catalog(records, career)
    _selection(0, 5, "same-difficulty loss restores the retry")
    const RETRY := "You placed #2 on your last replay. Play to try again."
    await process_frame
    _check(RETRY in menu.fitted and "DIFFICULTY / NIGHTMARE! / Best rank #1" in menu.fitted,
            "restored loss and personal best both fit")
    _click(145, 390)
    await process_frame
    _check(menu._skill == 4 and RETRY not in menu.fitted, "loss belongs to one difficulty")
    _click(330, 390)
    _click(205, 95)
    await process_frame
    _check(menu._stage == 1 and menu._skill == 5 and RETRY not in menu.fitted,
            "loss belongs to one arena")
    _click(100, 95)
    await process_frame
    _check(RETRY in menu.fitted, "returning to the replay restores its placement")
    _click(145, 445)
    _expect("0/5")
    var bank: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(folder.path_join(career._current)))
    _check(bank.version == 1 and bank.size() == 9 and not bank.has("last_rank"),
            "older previews can still read the v1 career")
    var hint := career._current + ".attempt"
    _check(career._dir.rename(hint, hint + ".held") == OK and career._write_new(hint, "bad") == OK
            and career.open_profile(folder, "classic", 2, key) == OK and not career.last_rank
            and not career.recovered and career.medal_totals() == awards, "invalid hint cannot damage the bank")
    menu.resume_catalog(records, career)
    _selection(1, 5, "a missing attempt falls back to original personal-best behavior")
    _click(100, 95)
    await process_frame
    _check(menu._stage == 0 and RETRY not in menu.fitted, "invalid hint cannot supply a placement")
    _check(career._dir.rename(hint, hint + ".bad") == OK and career._dir.rename(hint + ".held", hint) == OK
            and career.open_profile(folder, "classic", 2, key) == OK and career.last_rank == 2,
            "matching metadata restores the retry")
    var stale := Profile.new()
    _check(stale.open_profile(folder, "classic", 2, key) == OK and career.record(0, 5, 1, Profile.EMPTY) == OK
            and stale.record(0, 5, 3, awards) == ERR_BUSY and stale.last_rank == 2,
            "failed save does not publish an attempt")
    _check(career.open_profile(folder, "classic", 2, key) == OK and not career.last_rank
            and career.best_rank(0, 5) == 1 and career.medal_totals() == awards, "new victory supersedes retry")
    menu.resume_catalog(records, career)
    _selection(1, 5, "fresh win advances")
    _click(100, 95)
    await process_frame
    _check(menu._stage == 0 and RETRY not in menu.fitted, "fresh win clears the previous loss")
    _check(career.reset_career() == OK and not career.last_rank
            and career.open_profile(folder, "classic", 2, key) == OK and not career.last_rank,
            "reset clears the attempt across reopen")
    menu.resume_catalog(records, career)
    _selection(0, 1, "reset restores default selection")

func _check_recovered_win() -> void:
    # Best rank is already one. Matching awards mean either outcome can
    # produce identical bank bytes when the same generation is recreated.
    var key := "f".repeat(64)
    var awards := [1, 0, 0, 0, 3, 0]
    for slot in [4, 5, 6, 7]:
        var career := Profile.new()
        var skill := 1 if slot == 4 else 5
        if (career.open_profile(folder, "classic", slot, key) != OK
                or career.record(0, skill, 1, Profile.EMPTY) != OK
                or career.record(0, skill, 2, Profile.EMPTY if slot == 7 else awards) != OK
                or career.open_profile(folder, "classic", slot, key) != OK or career.last_rank != 2):
            _check(false, "create a repeat defeat and retry hint")
            return
        var target := career._current
        var hint := folder.path_join(target + ".attempt")
        var original := FileAccess.get_file_as_string(hint)
        if (career._dir.rename(target, target + ".held") != OK
                or (slot == 4 and career._write_new(target, "{}") != OK)
                or career.open_profile(folder, "classic", slot, key) != OK or career.recovered != (slot == 4)):
            _check(false, "recover from a missing or damaged loss bank")
            return
        var win := awards if slot != 6 else [1, 0, 0, 0, 4, 0]
        if slot == 7:
            win = Profile.EMPTY
            _check(career.save() == OK and career._current == target, "plain save after recovery")
        else:
            _check(career.record(0, skill, 1, win) == OK and career._current == target,
                    "replace the old defeat with a victory")
        menu.resume_catalog(records, career)
        _selection(1, skill, "victory advances immediately")
        _check(career.open_profile(folder, "classic", slot, key) == OK and not career.recovered
                and not career.last_rank and career.medal_totals() == win
                and career._progress.generation == (2 if slot == 6 else 3)
                and FileAccess.get_file_as_string(hint) == original, "stale defeat cannot revive after recovery")
        menu.resume_catalog(records, career)
        _selection(1, skill, "reopened victory advances on the saved difficulty")

class InterruptedHint extends "res://profile.gd":
    var interrupt := false
    var truncate := false

    func _write_new(file_name: String, text: String) -> Error:
        if interrupt and ".attempt.tmp-" in file_name: return ERR_FILE_CANT_WRITE
        if truncate and ".attempt.tmp-" in file_name: return super._write_new(file_name, text.left(1))
        return super._write_new(file_name, text)

func _check_short_hint() -> void:
    var key := "7a".repeat(32)
    var career := InterruptedHint.new()
    var awards := [0, 0, 0, 0, 3, 0]
    career.truncate = true
    if (career.open_profile(folder, "classic", 0, key) != OK
            or career.record(0, 1, 1, Profile.EMPTY) != OK
            or career.record(0, 5, 2, Profile.EMPTY) != OK or career.retry_unconfirmed):
        _check(false, "a loss on another difficulty needs no retry hint")
        return
    var reopened := Profile.new()
    _check(reopened.open_profile(folder, "classic", 0, key) == OK, "reopen the other difficulty")
    menu.resume_catalog(records, reopened)
    _selection(0, 5, "a first loss resumes from its own rank")
    _check(career.record(0, 1, 2, awards) == OK and career.retry_unconfirmed
            and career.last_rank == 2 and not career._dir.file_exists(career._current + ".attempt"),
            "a short hint must warn without publishing a broken file")
    menu.show_result({"index": 0, "skill": 1, "rank": 2, "score": 3,
            "awards": awards, "board": []}, career, true)
    await process_frame
    _check("You may need to select this arena again on return." in menu.fitted
            and "Progress saved" in menu.fitted and "retry" not in menu._actions,
            "warn about the retry selection without offering to save awards twice")
    _check(reopened.open_profile(folder, "classic", 0, key) == OK and not reopened.last_rank
            and reopened.best_rank(0, 1) == 1 and reopened.medal_totals() == awards,
            "fresh profile keeps the win and credits the replay once")
    menu.resume_catalog(records, reopened)
    _selection(1, 1, "no verified hint falls back to the next arena")
    _check(reopened.record(0, 5, 2, Profile.EMPTY) == OK and reopened.record(0, 1, 2, Profile.EMPTY) == OK
            and not reopened.retry_unconfirmed and reopened.open_profile(folder, "classic", 0, key) == OK
            and reopened.last_rank == 2, "the same bank accepts a later retry")
    menu.resume_catalog(records, reopened)
    _selection(0, 1, "a later successful hint restores the lost replay")

func _check_recovered_rank() -> void:
    # Different defeats after a win can also recreate the same best rank
    # and award totals. An interrupted hint must not revive the older rank.
    var key := "29".repeat(32)
    var awards := [1, 0, 0, 0, 3, 0]
    for slot in [0, 1, 2]:
        var career := InterruptedHint.new()
        if (career.open_profile(folder, "classic", slot, key) != OK
                or career.record(0, 3, 1, Profile.EMPTY) != OK
                or career.record(2, 3, 1, Profile.EMPTY) != OK
                or career.record(2, 3, 3, awards) != OK):
            _check(false, "create a third-place replay")
            return
        var target := career._current
        if (career._dir.rename(target, target + ".held") != OK
                or career.open_profile(folder, "classic", slot, key) != OK):
            _check(false, "recover the earlier first place")
            return
        career.interrupt = slot != 1
        var rank := 3 if slot == 2 else 2
        _check(career.record(2, 3, rank, awards) == OK and career.last_rank == rank,
                "publish the recovered replay once")
        _check(career.retry_unconfirmed == (slot == 0),
                "only an interrupted replacement with a different rank needs a retry warning")
        _check(career.open_profile(folder, "classic", slot, key) == OK
                and career.last_rank == (0 if slot == 0 else rank)
                and career.best_rank(2, 3) == 1 and career.medal_totals() == awards,
                "only a matching replay rank may survive recovery")
        menu.resume_catalog(records, career)
        var selected := 1 if slot == 0 else 2
        _selection(selected, 3, "reopen the first gap or the verified replay in slot %d" % slot)
        _key(KEY_ENTER)
        _expect("%d/3" % selected)

func _check_restored_attempt() -> void:
    # Only the advisory loss file returns while an otherwise identical
    # replacement victory is in flight. Its bank is still missing.
    var key := "7".repeat(64)
    var awards := [1, 0, 0, 0, 3, 0]
    for slot in [0, 1]:
        var career := RestoreProfile.new()
        if (career.open_profile(folder, "classic", slot, key) != OK
                or (slot == 1 and career.save() != OK)
                or career.record(0, 3, 1, Profile.EMPTY) != OK
                or career.record(0, 3, 2, awards) != OK):
            _check(false, "create a repeat defeat before restoring the hint")
            return
        var target := career._current
        var hint := target + ".attempt"
        var original := FileAccess.get_file_as_bytes(folder.path_join(hint))
        if (original.is_empty() or career._dir.rename(target, target + ".held") != OK
                or career._dir.rename(hint, hint + ".held") != OK
                or career.open_profile(folder, "classic", slot, key) != OK):
            _check(false, "open a previous victory without a defeat hint")
            return
        career.backup = hint + ".held"
        career.restore_to = hint
        var outcome := career.record(0, 3, 1, awards)
        _check(outcome == ERR_BUSY and career.backup.is_empty()
                and not career._dir.file_exists(target) and career.medal_totals() == Profile.EMPTY,
                "a late restored hint must not attach to an in-flight victory")
        _check(career.record(0, 3, 1, awards) == OK, "retry the victory once")
        _check(career.open_profile(folder, "classic", slot, key) == OK
                and career.last_rank == 0 and career.medal_totals() == awards
                and FileAccess.get_file_as_bytes(folder.path_join(hint)) == original,
                "preserve the restored hint without reviving the loss")
        menu.resume_catalog(records, career)
        _selection(1, 3, "reopen the victory on the next arena")

func _check_replay_restore() -> void:
    var key := "6".repeat(64)
    var awards := [0, 0, 0, 0, 3, 0]
    for slot in [0, 1]:
        var career := RestoreProfile.new()
        if (career.open_profile(folder, "classic", slot, key) != OK
                or career.record(0, 4, 1, Profile.EMPTY) != OK):
            _check(false, "unlock tier one for the replay restore")
            return
        var hint := career._current + ".attempt"
        if (career.record(4, 4, 1, Profile.EMPTY) != OK
                or (slot == 1 and (career.record(4, 4, 2, Profile.EMPTY) != OK
                or career.record(4, 4, 1, Profile.EMPTY) != OK))):
            _check(false, "prepare a won arena with or without an older retry")
            return
        var restored := "QR_ATTEMPT_2 future" if slot == 0 else career._attempt_text(3, career._progress)
        _check(career._write_new(hint + ".saved", restored) == OK, "stage a separate retry backup")
        career.backup = hint + ".saved"
        career.restore_to = hint
        career.during_attempt_write = true
        _check(career.record(4, 4, 2, awards) == OK and career.backup.is_empty()
                and career.last_rank == 2 and FileAccess.get_file_as_string(folder.path_join(hint)) == restored,
                "preserve a late retry restore without rejecting the saved loss")
        var loss := {"index": 4, "skill": 4, "rank": 2, "score": 3, "awards": awards, "board": []}
        const NOTICE := "You may need to select this arena again on return."
        menu.show_result(loss, career, true)
        await process_frame
        _check(NOTICE in menu.fitted and "Progress saved" in menu.fitted
                and menu._focus == "play" and "retry" not in menu._actions and career.medal_totals() == awards,
                "a failed retry hint warns without offering to save the same awards twice")
        menu.resume_catalog(records, career)
        _selection(4, 4, "keep the immediate replay on the selected arena")
        var reopened := Profile.new()
        _check(reopened.open_profile(folder, "classic", slot, key) == OK and not reopened.last_rank
                and reopened.best_rank(4, 4) == 1 and reopened.medal_totals() == awards,
                "restored metadata cannot supply a stale rank or duplicate awards")
        menu.resume_catalog(records, reopened)
        _selection(1, 4, "without the retry hint, reopen on the first unwon arena")
        _check(career.record(4, 4, 2, awards) == OK, "save a new replay on the other bank")
        menu.show_result(loss, career, true)
        await process_frame
        _check(NOTICE not in menu.fitted and "Progress saved" in menu.fitted
                and career.open_profile(folder, "classic", slot, key) == OK and career.last_rank == 2
                and career.medal_totals()[4] == 6, "a saved retry clears the warning and restores the latest loss")

func _check_bank_restore_during_hint() -> void:
    # The old loss hint stays in place. Its bank returns only after a
    # different replay was committed and its replacement hint staged.
    var key := "6".repeat(64)
    var career := RestoreProfile.new()
    var awards := [0, 0, 0, 0, 3, 0]
    if (career.open_profile(folder, "classic", 2, key) != OK
            or career.record(0, 4, 1, Profile.EMPTY) != OK
            or career.record(0, 4, 3, awards) != OK):
        _check(false, "create a lost replay before restoring its bank")
        return
    var target := career._current
    var hint := folder.path_join(target + ".attempt")
    var original := FileAccess.get_file_as_bytes(hint)
    if (original.is_empty() or career._dir.rename(target, target + ".saved") != OK
            or career.open_profile(folder, "classic", 2, key) != OK):
        _check(false, "recover the earlier victory with a detached loss hint")
        return
    career.backup = target + ".saved"
    career.restore_to = target
    career.during_attempt_write = true
    _check(career.record(0, 4, 2, Profile.EMPTY) == OK and career.backup.is_empty()
            and career.retry_unconfirmed and FileAccess.get_file_as_bytes(hint) == original,
            "preserve the restored bank's hint without offering to save twice")
    _check(career.open_profile(folder, "classic", 2, key) == OK and career.last_rank == 3
            and career.best_rank(0, 4) == 1 and career.medal_totals() == awards,
            "reopen the restored replay with its own rank and awards")
    menu.resume_catalog(records, career)
    _selection(0, 4, "restored loss keeps the retry instead of advancing")

func _check_recovery() -> void:
    # A separate synthetic content version keeps this damaged bank out of other careers.
    const NOTICE := "Recovered a backup. Recent progress may be missing."
    var key := "b".repeat(64)
    var career := Profile.new()
    if (career.open_profile(folder, "classic", 0, key) != OK
            or career.record(0, 3, 2, Profile.EMPTY) != OK
            or career.record(0, 3, 1, Profile.EMPTY) != OK):
        _check(false, "create recovery banks")
        return
    var damaged := FileAccess.open(folder.path_join(career._current), FileAccess.WRITE)
    if damaged == null:
        _check(false, "damage newest mock save")
        return
    damaged.store_string("{}")
    damaged.close()
    if career.open_profile(folder, "classic", 0, key) != OK or not career.recovered:
        _check(false, "recover training loss from older bank")
        return
    menu.resume_catalog(records, career)
    await process_frame
    _selection(0, 3, "recovered difficulty and stage")
    _check(not career.is_unlocked(1) and NOTICE in menu.fitted, "warn about missing progress")
    _check(career.record(0, 3, 1, Profile.EMPTY) == OK, "replace damaged bank after victory")
    menu.resume_catalog(records, career)
    await process_frame
    _selection(1, 3, "advance after recovery")
    _check(not career.recovered and NOTICE not in menu.fitted, "clear warning after repair")

func _check_recovery_retry() -> void:
    var key := "c".repeat(64)
    var awards := [1, 0, 0, 0, 3, 0]
    for skill in range(1, Profile.SKILLS + 1):
        var career := Profile.new()
        if (career.open_profile(folder, "classic", skill, key) != OK
                or career.record(0, skill, 2, Profile.EMPTY) != OK
                or career.record(0, skill, 2, [0, 0, 0, 0, 2, 0]) != OK):
            _check(false, "create retry banks")
            return
        var target := career._current
        var directory := career._dir
        if (directory.rename(target, target + ".saved") != OK or career._write_new(target, "{}") != OK
                or career.open_profile(folder, "classic", skill, key) != OK or not career.recovered):
            _check(false, "recover retry fixture")
            return
        # A restored bank blocks the pending win. Moving it aside lets Retry
        # save the win once without touching either preserved file.
        if (directory.rename(target, target + ".broken") != OK
                or directory.rename(target + ".saved", target) != OK
                or career.record(0, skill, 1, awards) != ERR_BUSY or career.is_unlocked(1)
                or career.medal_totals() != Profile.EMPTY or not career.recovered):
            _check(false, "protect restored bank on retry")
            return
        var restored := Profile.new()
        _check(restored.open_profile(folder, "classic", skill, key) == OK and restored.medal_totals()[4] == 2,
                "restored frags differ from the pre-match snapshot")
        var win := {"index": 0, "skill": skill, "rank": 1, "score": 3, "awards": awards,
                "board": [], "save_error": ERR_BUSY}
        menu.show_result(win, career, false)
        await process_frame
        _check(menu.cells.get(Vector2(768, 135)) == "BEFORE MATCH" and menu.cells.get(Vector2(768, 288)) == "0"
                and menu.cells.get(Vector2(628, 288)) == "3", "pending frags are separate from pre-match totals")
        if (directory.rename(target, target + ".saved") != OK
                or career.record(0, skill, 1, awards) != OK or career.recovered
                or career.open_profile(folder, "classic", skill, key) != OK or career.recovered
                or career.best_rank(0, skill) != 1 or career.medal_totals() != awards
                or FileAccess.get_file_as_string(folder.path_join(target + ".broken")) != "{}"
                or not directory.file_exists(target + ".saved")):
            _check(false, "retry after moving the damaged bank aside")
            return
        win.save_error = OK
        menu.show_result(win, career, true)
        await process_frame
        _check(menu.cells.get(Vector2(768, 135)) == "SAVED TOTAL" and menu.cells.get(Vector2(768, 288)) == "3",
                "successful retry displays the committed frag total")
        menu.resume_catalog(records, career)
        _selection(1, skill, "retry opens tier one at skill %d" % skill)

func _check_recovery_publication() -> void:
    var key := "d".repeat(64)
    var awards := [1, 0, 0, 0, 3, 0]
    for skill in range(1, Profile.SKILLS + 1):
        var career := RecoveryProfile.new()
        if (career.open_profile(folder, "classic", skill, key) != OK
                or career.record(0, skill, 2, Profile.EMPTY) != OK
                or career.record(0, skill, 2, [0, 0, 0, 0, 1, 0]) != OK):
            _check(false, "create publication fixture")
            return
        var target := career._current
        var restored := FileAccess.get_file_as_bytes(folder.path_join(target))
        var directory := career._dir
        if (directory.rename(target, target + ".saved") != OK or career._write_new(target, "{}") != OK
                or career.open_profile(folder, "classic", skill, key) != OK or not career.recovered):
            _check(false, "recover publication fixture")
            return
        var active_path := folder.path_join(career._current)
        var original := FileAccess.get_file_as_bytes(active_path)
        career.restore_on_write = true
        if (career.record(0, skill, 1, awards) != ERR_BUSY or career.restore_on_write
                or FileAccess.get_file_as_bytes(folder.path_join(target)) != restored
                or FileAccess.get_file_as_bytes(active_path) != original or not career.recovered
                or career.medal_totals() != Profile.EMPTY or career.is_unlocked(1)):
            _check(false, "reject a valid bank restored during the scratch write")
            return
        if (directory.rename(target, target + ".saved") != OK
                or directory.rename(target + ".broken", target) != OK):
            _check(false, "restore corrupt fixture before archival")
            return
        for kind in ["backup", "active", "damaged"]:
            career.restore_after_archive = kind
            if (career.record(0, skill, 1, awards) != ERR_BUSY or not career.restore_after_archive.is_empty()
                    or not career.recovered or career.medal_totals() != Profile.EMPTY or career.is_unlocked(1)
                    or FileAccess.get_file_as_bytes(active_path) != (restored if kind == "active" else original)):
                _check(false, "reject a late %s restore during archival" % kind)
                return
            var preserved := false
            if kind == "active":
                preserved = (not directory.file_exists(target)
                        and directory.rename(career._current, target + ".saved") == OK
                        and directory.rename(career._current + ".held", career._current) == OK)
            elif kind == "damaged":
                preserved = (FileAccess.get_file_as_string(folder.path_join(target)) == "{"
                        and directory.rename(target, target + ".second") == OK)
            else:
                preserved = (FileAccess.get_file_as_bytes(folder.path_join(target)) == restored
                        and directory.rename(target, target + ".saved") == OK)
            if not preserved or career._write_new(target, "{}") != OK:
                _check(false, "preserve the restored %s file before retrying" % kind)
                return
        career.interrupt_after_archive = true
        if (career.record(0, skill, 1, awards) == OK or not career.interrupted or not career.recovered
                or directory.file_exists(target) or FileAccess.get_file_as_bytes(active_path) != original
                or career.medal_totals() != Profile.EMPTY or career.is_unlocked(1)):
            _check(false, "failed final rename keeps the recovered career and pending awards")
            return
        var archived := ""
        for file in directory.get_files():
            if file.begins_with(target + ".damaged-"):
                archived = folder.path_join(file)
        if (archived.is_empty() or career.record(0, skill, 1, awards) != OK or career.recovered
                or career.open_profile(folder, "classic", skill, key) != OK or career.recovered
                or career.best_rank(0, skill) != 1 or career.medal_totals() != awards
                or FileAccess.get_file_as_bytes(active_path) != original
                or FileAccess.get_file_as_string(archived) != "{}"):
            _check(false, "retry publishes once and preserves the archived bank")
            return
        menu.resume_catalog(records, career)
        _selection(1, skill, "retry after interrupted publication at skill %d" % skill)

func _check_older_restore() -> void:
    # A different history can have fewer matches but the only victory on
    # another difficulty. Never replace a bank restored after opening.
    var key := "9".repeat(64)
    var awards := [1, 0, 0, 0, 6, 0]
    for slot in [0, 1, 2, 3]:
        var career := RestoreProfile.new()
        var stage: int = slot % 2
        if (career.open_profile(folder, "classic", slot, key) != OK
                or (stage == 1 and career.record(0, 2, 1, Profile.EMPTY) != OK)
                or career.record(stage, 5, 1, awards) != OK):
            _check(false, "create the other difficulty's victory")
            return
        var target := career._current
        var original := FileAccess.get_file_as_bytes(folder.path_join(target))
        if (career._dir.rename(target, target + ".saved") != OK
                or career.open_profile(folder, "classic", slot, key) != OK
                or career.record(stage, 2, 1, Profile.EMPTY) != OK
                or career.record(stage, 2, 2, Profile.EMPTY) != OK
                or career.open_profile(folder, "classic", 7, key) != OK
                or career.open_profile(folder, "classic", slot, key) != OK or career.last_rank != 2):
            _check(false, "reopen the lost replay after a slot switch")
            return
        if slot < 2:
            _check(career._dir.rename(target + ".saved", target) == OK, "restore before saving")
        else:
            career.backup = target + ".saved"
            career.restore_to = target
        var status := career.save() if stage == 1 else career.record(stage, 2, 1, awards)
        if (status != ERR_BUSY or not career.backup.is_empty() or career.last_rank != 2
                or career.medal_totals() != Profile.EMPTY
                or FileAccess.get_file_as_bytes(folder.path_join(target)) != original):
            _check(false, "preserve a different older victory in slot %d" % slot)
            continue
        if (career._dir.rename(target, target + ".held") != OK
                or career.record(stage, 2, 1, awards) != OK or career.save() != OK
                or career.open_profile(folder, "classic", slot, key) != OK
                or career.best_rank(stage, 2) != 1 or career.medal_totals() != awards):
            _check(false, "retry credits the victory once after moving the backup aside")
            return
        menu.resume_catalog(records, career)
        _selection(stage + 1, 2, "resume on the next arena after the retry")

func _check_final_restore() -> void:
    var key := "e".repeat(64)
    var awards := [1, 0, 0, 0, 7, 0]
    for slot in [0, 1, 2, 3]:
        var career := RestoreProfile.new()
        if career.open_profile(folder, "classic", slot, key) != OK:
            _check(false, "open final restore fixture")
            return
        for stage in 25:
            if career.record(stage, 4, 1, Profile.EMPTY) != OK:
                _check(false, "unlock final for restore")
                return
        if career.record(25, 4, 1, awards) != OK:
            _check(false, "complete restore fixture")
            return
        # Restore the final win during the scratch write for a loss or
        # during the last hint read for a win on a different difficulty.
        var target := career._current
        var original := FileAccess.get_file_as_bytes(folder.path_join(target))
        career.backup = target + ".saved"
        if (career._dir.rename(target, career.backup) != OK
                or career.open_profile(folder, "classic", slot, key) != OK
                or career.recovered or not career.is_unlocked(25) or career.is_complete()):
            _check(false, "resume before the final")
            return
        career.restore_to = target if slot % 2 == 0 else career._current
        career.during_hint = slot >= 2
        var skill := 5 if career.during_hint else 4
        var rank := 1 if career.during_hint else 2
        if (career.record(25, skill, rank, Profile.EMPTY) != ERR_BUSY or not career.backup.is_empty()
                or career.last_stage != 24 or career.best_rank(25, skill) != 0
                or FileAccess.get_file_as_bytes(folder.path_join(career.restore_to)) != original):
            _check(false, "stale result must preserve the restored final victory in slot %d" % slot)
            return
        if (career.open_profile(folder, "classic", slot, key) != OK or career.recovered
                or not career.is_complete() or career.medal_totals() != awards):
            _check(false, "restored final win survives reopening")
            return
        menu.resume_catalog(records, career)
        _selection(25, 4, "restored final stage and difficulty")

func _check_reset() -> void:
    _reopen(0, 1, "empty reset slot", 6)
    _click(340, 35)
    _check("reset" not in menu._actions and "confirm_reset" not in menu._actions
            and events.is_empty(), "empty career cannot reset")
    progress.settings.name = "Reset Pilot"
    _win(0, 4)
    menu.resume_catalog([], progress)
    _check(menu._actions == ["back"], "missing catalog cannot reset")

    var texture := ImageTexture.create_from_image(Image.create_empty(32, 16, false, Image.FORMAT_RGB8))
    menu.preview_source = func(_index: int) -> Texture2D: return texture
    menu.resume_catalog(records, progress)
    _key(KEY_P)
    _click(340, 35)
    _key(KEY_TAB)
    _check(menu._expanded and menu._focus == "play" and events.is_empty(), "preview blocks reset")
    _key(KEY_ESCAPE)
    _key(KEY_TAB)
    _key(KEY_TAB)
    _check(menu._focus == "reset", "keyboard reaches reset")
    _key(KEY_ENTER)
    _key(KEY_TAB, true)
    await process_frame
    _check(menu._actions == ["keep", "confirm_reset"] and menu._focus == "keep"
            and events.is_empty(), "keep career by default")
    _check_keep_default("confirm_reset")
    _check(menu._focus == "reset" and events.is_empty(), "keep career after canceling a reset click")
    _key(KEY_ENTER)
    _key(KEY_ENTER)
    _check(menu._focus == "reset" and menu._stage == 1 and menu._skill == 4
            and events.is_empty(), "second Enter keeps career")
    _click(340, 35)
    _click(340, 35)
    _check(menu._focus == "keep" and events.is_empty(), "second reset click cannot approve")
    _key(KEY_TAB)
    _key(KEY_SPACE, true)
    _check(menu._focus == "confirm_reset" and events.is_empty(), "ignore repeated approval key")
    menu.hide()
    menu.show()
    _check(menu._focus == "keep", "visibility change restores safe default")
    _key(KEY_TAB)
    _key(KEY_ESCAPE)
    _check(menu._focus == "reset" and events.is_empty(), "escape cancels reset only")
    _key(KEY_ENTER)
    _key(KEY_TAB)
    _key(KEY_ENTER)
    _key(KEY_ENTER)
    _key(KEY_ESCAPE)
    _click(790, 445)
    _expect("reset")
    menu.show_catalog(records, progress, 0, 1)
    await process_frame
    _check(menu._reset_pending and menu._actions.is_empty() and progress.best_rank(0, 4) == 1,
            "wait for host to reset")

    # Simulate the host declining the write. A retry needs fresh approval.
    menu.show_reset_failure()
    await process_frame
    _check(menu._reset_failed and menu._focus == "back" and menu._actions == ["back"]
            and progress.best_rank(0, 4) == 1, "failure preserves career and blocks stale play")
    _key(KEY_ESCAPE)
    _expect("back")
    _reopen(1, 4, "fresh approval after failure", 6)
    _click(340, 35)
    _mouse(790, 445, true, true)
    _mouse(790, 445, false)
    _check(menu._focus == "keep" and events.is_empty(), "ignore carried double click")
    _click(790, 445)
    _click(790, 445)
    _expect("reset")
    _check(progress.reset_career() == OK, "host commits reset")
    menu.resume_catalog(records, progress)
    _click(790, 445)
    _selection(0, 1, "reset returns to training")
    _check(not menu._reset_failed and "reset" not in menu._actions and not progress.is_unlocked(1),
            "reset clears error and relocks first tier")
    menu.preview_source = Callable()
    _reopen(0, 1, "reset persists", 6)
    _check(not progress.has_career_results() and progress.medal_totals() == Profile.EMPTY
            and progress.settings.name == "Reset Pilot", "reset clears results and retains player")

func _check_single_stage_navigation(texture: Texture2D) -> void:
    menu.preview_source = func(_index: int) -> Texture2D: return texture
    for stage in [0, 25]:
        menu.show_catalog(records, progress, stage, 1)
        var arena := "stage%d" % stage
        _check(menu._bounds.get("preview") == Rect2(730, 144, 178, 137), arena + " preview hit area")
        for level in range(1, 4):
            var center := menu._bounds["skill%d" % level].get_center()
            _click(roundi(center.x), roundi(center.y))
            _key(KEY_UP)
            _check(menu._focus == arena, "%s above skill %d" % [arena, level])
            _key(KEY_DOWN)
            _check(menu._focus == "skill3" and menu._skill == level and events.is_empty(),
                    arena + " arrows keep the selected difficulty")
        for step in menu._actions.size():
            if menu._focus == "preview": break
            _key(KEY_TAB)
        _check(menu._focus == "preview", arena + " Tab reaches preview")
        _key(KEY_RIGHT)
        _check(menu._focus == "tier0", arena + " Right leaves preview")
        _key(KEY_LEFT)
        _key(KEY_ENTER)
        _check(menu._expanded and menu._focus == "preview", arena + " Left returns to preview")
        _key(KEY_P)
        _check(not menu._expanded and events.is_empty(), arena + " P closes preview")

func _check_previews() -> void:
    var image := Image.create_empty(32, 16, false, Image.FORMAT_RGB8)
    image.fill(Color.RED)
    var training := ImageTexture.create_from_image(image)
    image.fill(Color.BLUE)
    var first := ImageTexture.create_from_image(image)
    var calls: Array[int] = []
    menu.preview_source = func(index: int) -> Texture2D:
        calls.append(index)
        return training if index == 0 else (first if index == 1 else null)
    menu.show_catalog(records, progress, 0, 1)
    await process_frame
    _check(menu._preview == training and "preview" in menu._actions, "training thumbnail")
    if menu._preview != null:
        _check(menu._image_rect(Rect2(10, 10, 80, 80)) == Rect2(10, 30, 80, 40), "wide image fit")
    _key(KEY_P, true)
    _check(not menu._expanded, "ignore preview repeat")
    _key(KEY_P)
    await process_frame
    _click(145, 445)
    _key(KEY_TAB)
    _key(KEY_ESCAPE, true)
    _check(menu._expanded and menu._focus == "play" and events.is_empty(), "modal blocks play")
    _key(KEY_ESCAPE)
    _check(not menu._expanded and events.is_empty(), "escape closes preview only")
    _click(385, 383)
    _click(180, 160)
    _click(205, 95)
    _click(180, 160)
    await process_frame
    _check(menu._preview == first and "play" not in menu._actions and calls == [0, 1],
            "locked tier thumbnail and no repeat lookup")
    _check(menu._stage == 1 and menu._focus == "stage1" and menu.cells.get(Vector2(66, 170)) == PREVIEW_TITLE,
            "select the full arena name in the first row")
    _check(menu._bold.get_string_size(PREVIEW_TITLE, HORIZONTAL_ALIGNMENT_LEFT, -1, 21).x > 260
            and menu._bold.get_string_size(PREVIEW_TITLE, HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x <= 260,
            "preview fixture needs a smaller font but no ellipsis")
    _check(menu.cells.get(Vector2(458, 164)) == PREVIEW_TITLE and menu.title_pixels >= 16,
            "full bold arena title fits beside the preview")
    _check(menu._bounds.get("preview") == Rect2(730, 144, 178, 137), "preview keeps its hit area")
    _key(KEY_DOWN)
    _check(menu._focus == "stage2", "Down stays in the four-arena list")
    _key(KEY_UP)
    _check(menu._focus == "stage1", "Up stays in the four-arena list")
    _click(805, 208)
    _check(menu._expanded, "pointer opens preview")
    menu.hide()
    menu.show()
    _check(not menu._expanded, "visibility resets preview input")
    _click(180, 218)
    _key(KEY_P)
    _check(not menu._expanded and menu._preview == null and "preview" not in menu._actions
            and calls == [0, 1, 2], "missing preview clears old texture")
    _check_single_stage_navigation(training)
    menu.show_catalog(records, progress, 0, 1)
    _key(KEY_P)
    menu.preview_source = Callable()
    menu.show_catalog(records, progress, 0, 1)
    _check(not menu._expanded and menu._preview == null and "preview" not in menu._actions,
            "new catalog invalidates the same stage")

func _run() -> void:
    viewport.size = Vector2i(960, 540)
    viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
    root.add_child(viewport)
    viewport.add_child(menu)
    menu.play.connect(func(stage: int, skill: int) -> void: events.append("%d/%d" % [stage, skill]))
    menu.back.connect(func() -> void: events.append("back"))
    menu.retry_save.connect(func() -> void: events.append("retry"))
    menu.exit_after_result.connect(func() -> void: events.append("exit_game"))
    menu.reset_requested.connect(func() -> void: events.append("reset"))
    menu.discard_and_quit.connect(func() -> void: events.append("discard"))
    for i in 26:
        var opponents := ["Opponent"]
        if i == 2:
            for j in 17:
                opponents.append("Opponent %d" % j)
        var title := PREVIEW_TITLE if i == 1 else "Arena %d" % i
        if i == 5: title = "W".repeat(128)
        var record := {"index": i, "title": title, "map": "fixture%d" % i,
                "opponents": opponents, "fraglimit": 1 + i, "timelimit": i}
        opponents.make_read_only()
        record.make_read_only()
        records.append(record)
    records.make_read_only()
    await process_frame
    await process_frame
    _check(menu.size == Vector2(960, 540), "fill host")
    await _check_replay_retry()
    await _check_same_skill_retry()
    await _check_short_hint()
    _check_recovered_win()
    _check_recovered_rank()
    _check_restored_attempt()
    await _check_replay_restore()
    _check_bank_restore_during_hint()
    await _check_recovery()
    await _check_recovery_retry()
    _check_recovery_publication()
    _check_older_restore()
    _check_final_restore()
    await _check_reset()
    _reopen(0, 1, "fresh career begins with training")
    progress.settings.name = "Test Pilot"
    await _check_previews()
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

    await _check_standings()
    var result := {"index": 0, "skill": 5, "rank": 2, "score": -1,
            "awards": [1, 0, 2, 0, -1, 0], "board": []}
    for i in 10:
        result.board.append({"place": i + 1, "score": -i, "player": i == 1, "slot": i})
    menu.show_catalog(records, progress, 0, 5)
    _mouse(145, 445, true)
    menu.show_result(result, progress, false)
    _mouse(145, 445, false)
    await process_frame
    _check("Difficulty / NIGHTMARE!" in menu.fitted, "unsaved result difficulty")
    _check("Check disk space and permissions, then retry." in menu.fitted, "write failure advice")
    result.save_error = ERR_FILE_CORRUPT
    menu.show_result(result, progress, false)
    await process_frame
    _check("Check for missing or damaged saves before retrying." in menu.fitted, "damaged save advice")
    result.save_error = ERR_FILE_UNRECOGNIZED
    menu.show_result(result, progress, false)
    await process_frame
    _check("Unknown save format. Keep the file and check versions." in menu.fitted, "save format advice")
    result.save_error = ERR_BUSY
    menu.show_result(result, progress, false)
    await process_frame
    _check("Save changed on disk. Check backups before retrying." in menu.fitted, "save conflict advice")
    menu.show_catalog(records, progress, 0, 1)
    menu.resume_catalog(records, progress)
    _key(KEY_ESCAPE)
    _key(KEY_SPACE, true)
    _check(events.is_empty() and menu._actions == ["retry"], "unsaved result cannot be discarded")
    menu.confirm_unsaved_exit()
    _check_keep_default("discard")
    _check(menu._actions == ["retry"] and menu._result == result and events.is_empty(),
            "keep unsaved result after canceling a discard click")
    menu.confirm_unsaved_exit()
    _key(KEY_TAB, true)
    _check(menu._focus == "keep", "held navigation cannot select discard")
    _key(KEY_TAB)
    _key(KEY_ENTER, true)
    _check(menu._focus == "discard" and events.is_empty(), "held Enter cannot discard")
    _mouse(800, 445, true)
    _check(menu._held == "discard", "pointer can deliberately select discard")
    menu.get_window().focus_exited.emit()
    _mouse(800, 445, false)
    _check(menu._focus == "keep" and events.is_empty(), "focus loss cancels discard press")
    _key(KEY_ENTER)
    _check(menu._actions == ["retry"], "default retains unsaved result")
    menu.confirm_unsaved_exit()
    _click(320, 445)
    _check(events.is_empty() and menu._result == result and menu._actions == ["retry"],
            "a click at the previous retry position keeps the unsaved result")
    await process_frame
    _check("Save changed on disk. Check backups before retrying." in menu.fitted, "keep conflict advice")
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
    menu.confirm_unsaved_exit()
    _click(800, 445)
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
    result.retirement = "STOP_FAILED"
    menu.show_result(result, progress, false)
    _check(menu._actions == ["retry"], "uncertain exit preserves unsaved result")
    _check(progress.record(0, 5, result.rank, result.awards) == OK, "save loss")
    menu.show_result(result, progress, true)
    await process_frame
    _check(menu._actions == ["exit_game"] and "Could not confirm the match closed." in menu.fitted
            and "Restart the game before playing again." in menu.fitted and "Progress saved" in menu.fitted,
            "saved score and shutdown warning fit together")
    _key(KEY_ESCAPE)
    _key(KEY_ENTER, true)
    _check(events.is_empty() and not menu._result.is_empty(), "no implicit exit or return to catalog")
    _key(KEY_ENTER)
    _expect("exit_game")
    result.retirement = "DEMO_WRITE"
    menu.show_result(result, progress, true)
    await process_frame
    _check("Recording not saved. Check free disk space." in menu.fitted
            and "Progress saved" in menu.fitted and "play" in menu._actions,
            "failed recording does not hide a successful save")
    result.erase("retirement")
    menu.show_result(result, progress, true)
    await process_frame
    _check("next" not in menu._actions and "reset" not in menu._actions, "saved loss actions")
    _key(KEY_KP_ENTER)
    _expect("0/5")
    _key(KEY_ESCAPE)
    _check(menu._result.is_empty() and menu._skill == 5 and not progress.is_unlocked(1),
            "saved loss returns to catalog without unlocking")
    _key(KEY_ESCAPE)
    _expect("back")
    _reopen(0, 5, "loss retains training and difficulty")
    _check("reset" in menu._actions, "a loss alone enables reset")
    _check(progress.settings.name == "Test Pilot" and progress.best_rank(0, 5) == 2
            and progress.best_awards(0, 5) == result.awards, "reopen player and signed bests")

    result.rank = 1
    result.score = 1
    result.awards = [0, 0, 0, 0, 1, 0]
    result.board = [{"place": 1, "score": 1, "player": true, "slot": 0}]
    result.new_tier = 1
    menu.show_result(result, progress, false)
    _click(340, 35)
    _check(menu._actions == ["retry"] and menu._unlock_notice().is_empty(), "unsaved victory cannot advance")
    _win(0, 5)
    menu.show_result(result, progress, true)
    await process_frame
    _check("Difficulty / NIGHTMARE!" in menu.fitted, "victory difficulty")
    _check(menu.cells.get(Vector2(458, 390)) == "Next     /     " + PREVIEW_TITLE,
            "a short next arena title stays intact")
    _check(menu._focus == "next" and menu._unlock_notice() == "Tier 1 unlocked",
            "saved training win unlocks the first tier")
    _key(KEY_ENTER)
    _check(menu._result.is_empty() and events.is_empty() and menu._stage == 1
            and menu._tier == 1 and menu._skill == 5, "training leads to first arena before play")
    _key(KEY_ENTER)
    _expect("1/5")
    _reopen(1, 5, "training victory resumes in the first tier")
    _check(progress.best_awards(0, 5) == [1, 0, 2, 0, 1, 0], "independent personal bests")
    _win(0, 5)
    result.erase("new_tier")
    menu.show_result(result, progress, true)
    _check(menu._unlock_notice().is_empty(), "replaying training cannot unlock a tier again")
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
    _win(2, 3)
    result.index = 2
    result.skill = 3
    menu.show_result(result, progress, true)
    _click(800, 445)
    _click(800, 445)
    _check(events.is_empty() and menu._stage == 1 and menu._skill == 3,
            "out-of-order win finds earlier gap and double click does not play")
    _reopen(1, 3, "out-of-order win resumes at first gap")
    _check(progress.record(4, 2, 2, Profile.EMPTY) == OK, "save loss after skipping arenas")
    _reopen(4, 2, "unfinished last arena takes priority over earlier gaps")
    _key(KEY_ENTER)
    _expect("4/2")
    _click(205, 95)
    _key(KEY_ENTER)
    _check(menu._focus == "tier1" and menu._stage == 4 and menu._skill == 2 and events.is_empty(),
            "reselecting the active tier keeps the restored retry")
    _click(318, 95)
    _click(145, 445)
    _check(menu._stage == 5 and "play" not in menu._actions and events.is_empty(),
            "a locked tier cannot launch while browsing away from a retry")
    _click(205, 95)
    _click(145, 445)
    _expect("4/2")
    _click(100, 95)
    menu.show_catalog(records, progress, 0, 2)
    _click(205, 95)
    _check(menu._stage == 1 and events.is_empty(), "a fresh catalog clears tier selections")
    _win(1, 1)
    _win(4, 5)
    _win(2, 4)
    result.skill = 4
    result.new_tier = 0
    menu.show_result(result, progress, true)
    _check(menu._unlock_notice().is_empty(), "no unlock for replaying a won arena")
    _key(KEY_ENTER)
    _check(menu._stage == 3 and menu._skill == 4, "replay skips wins at other difficulties")
    _click(100, 95)
    _click(385, 383)
    _click(205, 95)
    _click(145, 445)
    _expect("3/5")
    _reopen(3, 4, "reopen skips wins at other difficulties")
    _win(3, 4)
    result.index = 3
    result.new_tier = 2
    menu.show_result(result, progress, true)
    await process_frame
    var upcoming: String = menu.cells.get(Vector2(458, 390), "")
    _check(upcoming.begins_with("Next     /     W") and upcoming.ends_with("…"),
            "a maximum-length next arena title fits with an ellipsis")
    _check(menu._unlock_notice() == "Tier 2 unlocked", "last missing win unlocks second tier")
    _click(800, 445)
    _check(events.is_empty() and menu._tier == 2 and menu._stage == 5, "first tier to second")
    _key(KEY_ENTER)
    _expect("5/4")
    _reopen(5, 4, "second tier persists")
    for i in range(5, 24):
        _win(i, 1 + i % 5)
    menu.show_catalog(records, progress, 25, 4)
    _check("play" not in menu._actions, "final still locked")
    _win(24, 4)
    result.index = 24
    result.new_tier = 7
    menu.show_result(result, progress, true)
    _check(menu._unlock_notice() == "Final unlocked", "final unlock notice")
    _reopen(25, 4, "resume at the final")
    _check(not progress.is_complete(), "unlocking the final is not a victory")
    _key(KEY_ENTER)
    _expect("25/4")
    _win(25, 4)
    result.index = 25
    result.skill = 4
    result.new_tier = 0
    menu.show_result(result, progress, true)
    _check("next" not in menu._actions and menu._focus == "back", "no next arena after completion")
    _click(320, 445)
    _check(progress.is_complete(), "final victory")
    _check(menu._result.is_empty() and menu._tier == 7, "final victory returns to final tier")
    _reopen(25, 4, "completed career keeps last arena")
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
    _win(3, 2)
    _reopen(3, 2, "completed career keeps last replay and skill")
    await _check_difficulties()
    _check_careers()
    viewport.queue_free()
    await process_frame
    if not failed:
        print("QR_CAMPAIGN_OK")
    quit(1 if failed else 0)
