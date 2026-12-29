# SPDX-License-Identifier: GPL-2.0-or-later
extends "res://arena_menu.gd"

# Main thread only. The host owns the immutable catalog, the loaded profile,
# visibility and the pending write. It calls show_result after each save attempt.
signal play(stage: int, skill: int)
signal back()
signal retry_save()
signal exit_after_result()
signal discard_and_quit()
# The host replies with resume_catalog on success or show_reset_failure on error.
signal reset_requested()

const Profile := preload("res://profile.gd")
const TIERS := [0, 1, 5, 9, 13, 17, 21, 25, 26]
const AWARDS := ["Accuracy", "Impressive", "Excellent", "Gauntlet", "Frags", "Perfect"]

var _records: Array = []
var _progress: Profile
var _stage := 0
var _skill := 1
var _tier := 0
var _tier_stages: Dictionary[int, int] = {}
var _next_stage := -1
var _result: Dictionary = {}
var _pending := false
var _reset_pending := false
var _reset_failed := false

func _init() -> void:
    _begin(Page.HOME)

# Only automatic entry follows progress. Explicit selections include replays
# and locked previews, and Escape from results keeps the arena just played.
func resume_catalog(records: Array, progress: RefCounted) -> void:
    if _pending:
        return
    _reset_pending = false
    var career := progress as Profile
    if career == null:
        show_catalog(records, null, 0, 1)
        return
    var stage := career.last_stage
    # Keep a lost replay selected even after a personal best. Older saves
    # only report a best rank for the selected stage and difficulty.
    var rank := career.last_rank
    if not rank: rank = career.best_rank(stage, career.last_skill)
    if rank == 1:
        var upcoming := _first_unwon(career)
        if upcoming >= 0:
            stage = upcoming
    show_catalog(records, career, stage, career.last_skill)

var faithful_fallback := false

func show_catalog(records: Array, progress: RefCounted, stage: int, skill: int) -> void:
    if _pending or _reset_pending:
        return
    faithful_fallback = false
    clear_preview()
    _records = records
    _progress = progress as Profile
    _result = {}
    _stage = clampi(stage, 0, Profile.STAGES - 1)
    _skill = clampi(skill, 1, Profile.SKILLS)
    # Browsing history belongs to this visit, never to another slot or result.
    _tier_stages.clear()
    _tier = TIERS.bsearch(_stage, false) - 1
    _catalog()

func _catalog() -> void:
    _begin(Page.HOME)
    _reset_failed = false
    if _progress == null or _records.size() != Profile.STAGES:
        _add("back", 52, 420, 160, 46)
        _focus = "back"
        return
    for i in TIERS.size() - 1:
        _add("tier%d" % i, 52 + i * 108, 70, 100, 54)
    for i in range(TIERS[_tier], TIERS[_tier + 1]):
        _add("stage%d" % i, 52, 144 + (i - TIERS[_tier]) * 48, 372, 41)
    _add("skill1", 52, 338, 104, 31)
    _add("skill2", 164, 338, 108, 31)
    _add("skill3", 280, 338, 144, 31)
    _add("skill4", 52, 375, 182, 31)
    _add("skill5", 242, 375, 182, 31)
    _wrap(",  ".join(_records[_stage].opponents))
    if _progress.is_unlocked(_stage):
        _add("play", 52, 420, 204, 46)
        _focus = "play"
    else:
        _focus = "tier%d" % _tier
    _add("back", 264, 420, 160, 46)
    if _progress.has_career_results():
        _add("reset", 260, 14, 164, 42)
    _select_preview(_stage)
    if _preview != null:
        # Match the second row's center so vertical navigation stays in the list.
        _add("preview", 730, 144, 178, 137)

func show_result(result: Dictionary, progress: RefCounted, saved: bool) -> void:
    if _reset_pending:
        return
    clear_preview()
    _begin(Page.HOME)
    _result = result.duplicate(true)
    _progress = progress as Profile
    _stage = _result.index
    _skill = _result.skill
    _next_stage = -1
    _pending = not saved
    if _pending:
        _add("retry", 52, 420, 372, 46)
        _focus = "retry"
        return
    # Native control rejects all new sessions after an uncertain child exit.
    if _result.get("retirement", "") == "STOP_FAILED":
        _add("exit_game", 52, 420, 372, 46)
        _focus = "exit_game"
        return
    if _progress.is_unlocked(_stage):
        _add("play", 52, 420, 204, 46)
    _add("back", 264, 420, 160, 46)
    _focus = "play" if _result.rank != 1 and "play" in _actions else "back"
    if _result.rank == 1 and _records.size() == Profile.STAGES:
        _next_stage = _first_unwon(_progress)
        if _next_stage >= 0:
            # This area has no catalog controls under a second click.
            _add("next", 704, 420, 204, 46)
            _focus = "next"

func confirm_unsaved_exit() -> void:
    if not _pending or "retry" not in _actions: return
    _begin(Page.HOME)
    # A click intended for Retry save must never land on Discard and quit.
    _add("keep", 52, 420, 372, 46)
    _add("discard", 704, 420, 204, 46)
    _focus = "keep"

func _confirm_reset() -> void:
    _begin(Page.HOME)
    # Neither button overlaps any catalog action, even after a synchronous reply.
    _add("keep", 458, 420, 206, 46)
    _add("confirm_reset", 680, 420, 228, 46)
    _focus = "keep"

func _return_from_reset() -> void:
    _catalog()
    if "reset" in _actions:
        _focus = "reset"

func show_reset_failure() -> void:
    if not _reset_pending:
        return
    # The bank on disk may have advanced. Leave the old career read-only
    # until the owner loads the current catalog and slot again.
    _reset_pending = false
    _reset_failed = true
    clear_preview()
    _begin(Page.HOME)
    _add("back", 52, 420, 204, 46)
    _focus = "back"

func _reset_input() -> void:
    if "keep" in _actions:
        _focus = "keep"
    super._reset_input()

func _gui_input(event: InputEvent) -> void:
    # A canceled release can still hit the held button. Drop it before activation.
    if event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT and event.canceled:
        _release()
        return
    # Hover and canceled clicks must not arm Enter to erase a career or result.
    # A matching release still activates the button in the base menu.
    var keep_default: bool = _focus == "keep" or (event is InputEventMouseButton
            and event.pressed and event.button_index == MOUSE_BUTTON_LEFT)
    super._gui_input(event)
    if keep_default and "keep" in _actions:
        _focus = "keep"

func _activate(action: String) -> void:
    if _expanded or action not in _actions:
        return
    if _pending:
        if action == "keep":
            show_result(_result, _progress, false)
        elif action == "discard":
            _actions.clear()
            _bounds.clear()
            _release()
            discard_and_quit.emit()
        elif action == "retry":
            # Hold until the host reports success or reopens the retry action.
            _actions.clear()
            _bounds.clear()
            _focus = ""
            _release()
            retry_save.emit()
        return
    if action == "exit_game":
        _release()
        exit_after_result.emit()
    elif action == "reset":
        _confirm_reset()
    elif action == "keep":
        _return_from_reset()
    elif action == "confirm_reset":
        _begin(Page.HOME)
        _reset_pending = true
        reset_requested.emit()
    elif action == "preview":
        _toggle_preview()
    elif action == "back":
        if _result.is_empty() or _records.is_empty():
            back.emit()
        else:
            show_catalog(_records, _progress, _stage, _skill)
    elif action == "next":
        show_catalog(_records, _progress, _next_stage, _skill)
    elif action == "play":
        if _progress.is_unlocked(_stage):
            play.emit(_stage, _skill)
    elif action.begins_with("tier"):
        # A detour through another tier must not replace the retry or next arena.
        var tier := action.trim_prefix("tier").to_int()
        if tier != _tier:
            _tier_stages[_tier] = _stage
            _tier = tier
            _stage = _tier_stages.get(_tier, TIERS[_tier])
            _catalog()
        _focus = action
    elif action.begins_with("stage"):
        _stage = action.trim_prefix("stage").to_int()
        _catalog()
        _focus = action
    elif action.begins_with("skill"):
        _skill = action.trim_prefix("skill").to_int()
        queue_redraw()

func _move_row(direction: int) -> void:
    # In Training and Final the preview sits between the only arena and the
    # first difficulty row. Keep vertical movement in the left column.
    if "preview" in _actions and TIERS[_tier + 1] - TIERS[_tier] == 1:
        var arena := "stage%d" % TIERS[_tier]
        if direction > 0 and _focus == arena and "skill3" in _actions:
            _focus = "skill3"
            return
        if direction < 0 and _focus in ["skill1", "skill2", "skill3"] and arena in _actions:
            _focus = arena
            return
    # Keep Down from the final arena on the middle difficulty after wrapping.
    var from_stage := _focus.begins_with("stage")
    super._move_row(direction)
    if from_stage and direction > 0 and _focus.begins_with("skill"):
        _focus = "skill3"

func _menu_input(event: InputEventKey) -> void:
    if event.echo and "keep" in _actions:
        get_viewport().set_input_as_handled()
        return
    if event.keycode == KEY_ESCAPE:
        get_viewport().set_input_as_handled()
        _release()
        if not event.echo:
            _activate("keep" if "keep" in _actions else "back")
        return
    super._menu_input(event)

func _capacity() -> int:
    return 2 if _result.is_empty() else 8

func _count() -> int:
    return _lines.size() if _result.is_empty() else _result.board.size()

func _scroll_by(step: int) -> void:
    _scroll = clampi(_scroll + step, 0, maxi(0, _count() - _capacity()))
    queue_redraw()

static func _won(career: Profile, stage: int) -> bool:
    for skill in range(1, Profile.SKILLS + 1):
        if career.best_rank(stage, skill) == 1:
            return true
    return false

# A replay or out-of-order victory can leave earlier arenas unfinished.
static func _first_unwon(career: Profile) -> int:
    for stage in Profile.STAGES:
        if career.is_unlocked(stage) and not _won(career, stage):
            return stage
    return -1

func _save_notice() -> String:
    if _pending or _result.is_empty(): return ""
    # Only the save that completes the career earns this notice.
    return "Campaign complete" if _result.get("new_completion", false) else "Progress saved"

func _unlock_notice() -> String:
    if _pending or _result.is_empty() or _result.rank != 1:
        return ""
    # Only the host sees the before-save state. An open tier alone is not new.
    var tier := int(_result.get("new_tier", 0))
    if tier < 1 or tier >= TIERS.size() - 1 or not _progress.is_unlocked(TIERS[tier]):
        return ""
    return "Final unlocked" if tier == 7 else "Tier %d unlocked" % tier

func _button(action: String, title: String, chosen := false, detail := "") -> void:
    var box := _bounds[action]
    var primary := action == "next" or action == "retry" or (action == "play" and "next" not in _actions)
    var high := FIRE if primary else Color("8c291e" if chosen else "35333a")
    var low := Color("f25224") if primary else Color("47171b" if chosen else "18191e")
    _gradient(box, low if _held == action else high, low)
    var focused := action == _focus
    draw_rect(box, BONE if focused else Color("585961"), false, 2 if focused else 1)
    if chosen:
        draw_line(box.position, box.position + Vector2(0, box.size.y), FIRE, 4)
    var at := Vector2(box.position.x + 5, box.get_center().y + (6 if detail.is_empty() else -3))
    _text(at, title, 18 if primary else 16, INK if primary else BONE, box.size.x - 10, true, true)
    if not detail.is_empty():
        _text(at + Vector2(0, 19), detail, 13, BONE if chosen else STEEL, box.size.x - 10, true)

func _draw_catalog() -> void:
    _text(Vector2(52, 50), "CAMPAIGN", 30, BONE, 372, false, true)
    if _progress == null or _records.size() != Profile.STAGES:
        _text(Vector2(52, 144), "Campaign unavailable.", 19, BONE, 600)
        _button("back", "Back")
        return
    if "reset" in _actions:
        _button("reset", "Reset progress")
    var wins := 0
    for i in TIERS.size() - 1:
        var count := 0
        for stage in range(TIERS[i], TIERS[i + 1]):
            if _won(_progress, stage):
                count += 1
        wins += count
        var name_text := "Tier %d" % i
        if i == 0 or i == 7:
            name_text = "Training" if i == 0 else "Final"
        var tag := "%d / %d won" % [count, TIERS[i + 1] - TIERS[i]]
        if not _progress.is_unlocked(TIERS[i]):
            tag = "Locked"
        _button("tier%d" % i, name_text, i == _tier, tag)
    var status := "Campaign complete" if _progress.is_complete() else "%d / 26 arenas won" % wins
    _text(Vector2(458, 25), _progress.settings.name, 14, BONE, 450)
    _text(Vector2(458, 51), status, 19, FIRE, 450, false, true)
    for i in range(TIERS[_tier], TIERS[_tier + 1]):
        var action := "stage%d" % i
        _button(action, "", i == _stage)
        var at := _bounds[action].position + Vector2(14, 26)
        _arena_title(at, _records[i].title, 268, BONE, 16)
        var tag := "Won" if _won(_progress, i) else "Available"
        if not _progress.is_unlocked(i):
            tag = "Locked"
        _text(at + Vector2(276, 0), tag, 15, FIRE, 76, true)
    for i in range(1, Profile.SKILLS + 1):
        _button("skill%d" % i, skill_name(i, true), i == _skill)
    if "play" in _actions:
        _button("play", "PLAY")
    else:
        _text(Vector2(52, 449), "LOCKED", 18, STEEL, 204, true, true)
    _button("back", "Back")
    _draw_details()

# Fit against the same bold font used for drawing. Keep the preview,
# catalog hit areas and the baselines of the map and rules fixed.
func _arena_title(at: Vector2, title: String, width: float, color: Color, pixels := 21) -> void:
    for size_px in range(pixels, 15, -1):
        if _bold.get_string_size(title, HORIZONTAL_ALIGNMENT_LEFT, -1, size_px).x <= width:
            _text(at, title, size_px, color, width, false, true)
            return
    for length in range(title.length() - 1, -1, -1):
        var shortened := title.left(length) + "…"
        if _bold.get_string_size(shortened, HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x <= width:
            _text(at, shortened, 16, color, width, false, true)
            return

func _draw_details() -> void:
    var record: Dictionary = _records[_stage]
    var width := 260 if _preview != null else 450
    if _preview != null:
        _draw_preview()
    _arena_title(Vector2(458, 164), record.title, width, BONE)
    _text(Vector2(458, 188), record.map, 15, STEEL, width)
    var frags := "%d frags" % record.fraglimit if record.fraglimit > 0 else "No frag limit"
    var time := "%d min" % record.timelimit if record.timelimit > 0 else "No time limit"
    _text(Vector2(458, 212), frags + "   /   " + time, 16, BONE, width)
    var gap := 36 if _preview != null else 0
    _text(Vector2(458, 238 + gap), "OPPONENTS     /     %d" % record.opponents.size(), 14, FIRE, width, false, true)
    for i in mini(_lines.size(), _capacity()):
        _text(Vector2(458, 260 + gap + 21 * i), _lines[_scroll + i], 16, BONE, 450)
    var best := _progress.best_rank(_stage, _skill)
    var rank_text := "Best rank #%d" % best if best else "No result"
    var heading := "DIFFICULTY    /    %s    /    %s" % [skill_name(_skill, true), rank_text]
    _text(Vector2(458, 311 + gap), heading, 15, FIRE, 450, false, true)
    var awards := _progress.best_awards(_stage, _skill)
    for i in AWARDS.size():
        var at := Vector2(458 + 230 * (i % 2), 338 + gap + 26 * floori(i / 2.0))
        _text(at, AWARDS[i], 15, STEEL, 108)
        _text(at + Vector2(110, 0), str(awards[i]) if best else "—", 15, BONE, 110)
    var tip := "Win every arena in a tier to advance."
    if not _progress.is_unlocked(_stage):
        tip = "Win training first." if _tier == 1 else "Win every arena in the previous tier."
    elif (best == 1 and _progress.last_rank > 1 and _stage == _progress.last_stage
            and _skill == _progress.last_skill):
        tip = "You placed #%d on your last replay. Play to try again." % _progress.last_rank
    elif best == 1:
        tip = "You won on this difficulty. Replay to improve your bests."
    elif _won(_progress, _stage):
        tip = "Won on another difficulty. " + ("Play to try again." if best else "Try this one.")
    elif _stage == 0:
        tip = "Win training to unlock the first tier."
    elif _stage == 25:
        tip = "Win the final to complete the campaign."
    _text(Vector2(458, 448), tip, 15, STEEL, 450)
    if _progress.recovered:
        _text(Vector2(458, 472), "Recovered a backup. Recent progress may be missing.", 15, FIRE, 450)

func _draw_reset() -> void:
    _text(Vector2(52, 50), "RESET CAMPAIGN PROGRESS?", 30, BONE, 856, false, true)
    _text(Vector2(52, 128), "CLASSIC     /     SLOT %02d" % (_progress.career_slot + 1), 15, FIRE, 856, false, true)
    _text(Vector2(52, 164), _progress.settings.name, 24, BONE, 856, false, true)
    _text(Vector2(52, 225), "This clears all stage results, unlocks and awards across all five skill levels.", 18, BONE, 856)
    _text(Vector2(52, 258), "Only this player on this content version will start over at Training.", 18, BONE, 856)
    _text(Vector2(52, 291), "Your settings will stay the same.", 18, STEEL, 856)
    _text(Vector2(52, 356), "There is no undo in the campaign menu.", 18, FIRE, 856, false, true)
    _button("keep", "Keep progress")
    _button("confirm_reset", "Reset progress")

func _draw_result() -> void:
    var heading := "VICTORY" if _result.rank == 1 else "DEFEAT"
    _text(Vector2(52, 50), heading, 30, BONE, 372, false, true)
    if _stage < _records.size():
        _arena_title(Vector2(458, 47), _records[_stage].title, 450, FIRE)
    var difficulty := skill_name(_skill, true)
    var summary := "Rank #%d      /      Score %d" % [_result.rank, _result.score]
    _text(Vector2(52, 80), summary, 18, BONE, 382, false, true)
    _text(Vector2(52, 104), "Difficulty    /    " + difficulty, 16, BONE, 382, false, true)
    if _result.get("retirement", "") == "DEMO_WRITE":
        _text(Vector2(458, 70), "Recording not saved. Check free disk space.", 15, FIRE, 450)
    _text(Vector2(458, 92), _progress.settings.name, 14, BONE, 450)
    _text(Vector2(52, 135), "PLACE", 14, FIRE, 80, false, true)
    _text(Vector2(144, 135), "PLAYER", 14, FIRE, 160, false, true)
    _text(Vector2(314, 135), "SCORE", 14, FIRE, 110, false, true)
    for i in mini(_count(), _capacity()):
        var row: Dictionary = _result.board[_scroll + i]
        var y := 164 + i * 31
        if row.player:
            draw_rect(Rect2(48, y - 21, 376, 28), Color("62201b"))
        # Standings arrive in score order. Only the host can identify a bot.
        var who: String = "You" if row.player else row.get("opponent", "")
        if who.is_empty():
            who = "Slot %d" % row.slot
        _text(Vector2(52, y), "#%d" % row.place, 16, BONE, 80)
        _text(Vector2(144, y), _fit_field(who, 160), 16, BONE, 160)
        _text(Vector2(314, y), str(row.score), 16, BONE, 110)
    var totals := _progress.medal_totals()
    _text(Vector2(458, 135), "AWARDS", 14, FIRE, 150, false, true)
    _text(Vector2(628, 135), "MATCH", 14, FIRE, 110, false, true)
    # A restore can change the bank while the match is running. Until the
    # write succeeds, only the totals loaded before play are known.
    _text(Vector2(768, 135), "BEFORE MATCH" if _pending else "SAVED TOTAL", 14, FIRE, 140, false, true)
    for i in AWARDS.size():
        var y := 164 + i * 31
        _text(Vector2(458, y), AWARDS[i], 16, STEEL, 150)
        _text(Vector2(628, y), str(_result.awards[i]), 16, BONE, 110)
        _text(Vector2(768, y), str(totals[i]), 16, BONE, 140)
    if _pending:
        if "keep" in _actions:
            _button("keep", "Keep result")
            _button("discard", "Discard and quit")
            _text(Vector2(458, 380), "QUIT WITHOUT SAVING?", 18, FIRE, 450, false, true)
            _text(Vector2(458, 410), "You will lose this result and its awards.", 16, BONE, 450)
        elif "retry" in _actions:
            _button("retry", "Retry save")
            _text(Vector2(458, 380), "PROGRESS NOT SAVED", 18, FIRE, 450, false, true)
            var hint := "Check disk space and permissions, then retry."
            match _result.get("save_error", OK):
                ERR_BUSY:
                    hint = "Save changed on disk. Check backups before retrying."
                ERR_FILE_UNRECOGNIZED:
                    hint = "Unknown save format. Keep the file and check versions."
                ERR_FILE_NOT_FOUND, ERR_FILE_CORRUPT:
                    hint = "Check for missing or damaged saves before retrying."
            _text(Vector2(458, 410), hint, 16, BONE, 450)
    else:
        if _progress.retry_unconfirmed:
            _text(Vector2(458, 351), "You may need to select this arena again on return.", 16, FIRE, 450)
        if "exit_game" in _actions:
            _text(Vector2(458, 380), "Could not confirm the match closed.", 17, FIRE, 450)
            _text(Vector2(458, 405), "Restart the game before playing again.", 16, BONE, 450)
            _button("exit_game", "Exit game")
        else:
            if "play" in _actions:
                _button("play", "Replay" if _result.rank == 1 else "Retry arena")
            _button("back", "Campaign" if not _records.is_empty() else "Back")
        if "next" in _actions:
            _text(Vector2(458, 361), _unlock_notice(), 19, FIRE, 450, false, true)
            var upcoming := _fit_field("Next     /     " + _records[_next_stage].title, 450)
            _text(Vector2(458, 390), upcoming, 16, BONE, 450)
            _button("next", "Next arena")
        elif _result.rank != 1 and "play" in _actions:
            _text(Vector2(458, 380), "Retry on " + difficulty, 16, BONE, 450)
            _text(Vector2(458, 405), "Change difficulty in Campaign.", 16, STEEL, 450)
        _text(Vector2(458, 449), _save_notice(), 18, FIRE, 238, false, true)

func _draw() -> void:
    _gradient(Rect2(Vector2.ZERO, size), Color("191920"), INK)
    draw_set_transform(_origin(), 0, Vector2.ONE * _zoom())
    if _reset_failed:
        _text(Vector2(52, 50), "PROGRESS NOT RESET", 30, FIRE, 856, false, true)
        _text(Vector2(52, 165), "The save may have changed or could not be written.", 18, BONE, 856)
        _text(Vector2(52, 202), "Reopen Campaign to load the latest progress before playing.", 18, BONE, 856)
        _button("back", "Back to menu")
        return
    if _reset_pending:
        _text(Vector2(52, 270), "Resetting campaign progress…", 20, BONE, 856, true)
        return
    if _actions.is_empty() and not _pending:
        return
    if _expanded:
        _draw_expanded(_records[_stage].title)
        return
    if "confirm_reset" in _actions:
        _draw_reset()
    elif _result.is_empty():
        _draw_catalog()
    else:
        _draw_result()
    draw_line(Vector2(52, 484), Vector2(908, 484), Color("4a3836"), 1)
    draw_line(Vector2(52, 484), Vector2(133, 484), RED, 3)
    var hint := "ENTER    Retry save" if _pending else "ESC    Back       TAB    Navigate       ENTER    Select"
    if "exit_game" in _actions: hint = "ENTER    Exit game"
    elif "confirm_reset" in _actions: hint = "ESC    Keep progress      TAB    Navigate"
    elif "keep" in _actions: hint = "ESC    Keep result      TAB    Navigate"
    elif _pending: hint = "ENTER    Retry save      Alt+F4    Quit options"
    elif faithful_fallback and _result.is_empty(): hint = "Path tracing unavailable. Play uses Faithful."
    _text(Vector2(52, 516), hint, 15, STEEL, 405)
    if _count() > _capacity():
        var span := "%d–%d of %d" % [_scroll + 1, _scroll + _capacity(), _count()]
        _text(Vector2(458, 516), "Wheel or PgUp / PgDn      " + span, 15, STEEL, 450)
