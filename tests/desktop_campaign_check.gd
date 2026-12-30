# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# The normal desktop owns all menu wiring and persistence. Replace only the
# native boundary. No game, renderer or real player bank participates.
class Career extends "res://profile.gd":
    var fail_next := false
    var move_current := false

    func _write_new(file_name: String, text: String) -> Error:
        if fail_next:
            fail_next = false
            return ERR_FILE_CANT_WRITE
        var status := super._write_new(file_name, text)
        if move_current and status == OK:
            move_current = false
            return _dir.rename(_current, _current + ".aside")
        return status

class Host extends "res://desktop.gd":
    var bank := Career.new()
    var launches: Array[String] = []
    var outcome := ""
    var stops := 0
    var finalizes := 0
    var fail_setup := false
    var before_accept: Callable
    var accepts := 0
    var catalog_key := "a".repeat(64)
    var catalog := []

    func initialize_storage() -> String:
        if loaded: return "READY"
        set_process(false)
        loaded = true
        profile = bank
        for index in 26:
            catalog.append({"index": index, "title": "Arena %d" % index, "map": "fixture%d" % index,
                    "opponents": ["Opponent"], "fraglimit": 2, "timelimit": 0})
        return "READY"

    func arena_texture(_index: int, _roster: bool) -> Texture2D:
        return null

    func control(request: String) -> String:
        if fail_setup and request.begins_with("SETUP "):
            fail_setup = false
            return "SETUP_INVALID"
        if player_slots.classic == 6 and request.begins_with("PLAYER "):
            return "READY" if request == "PLAYER Player" else "PLAYER_INVALID"
        if request == "ACCEPT":
            accepts += 1
            if before_accept.is_valid():
                before_accept.call()
                before_accept = Callable()
            return "READY"
        if request in ["WINDOW", "CLEAR_CATALOG", "PLAYER Pilot", "PLAYER NewPilot"] or request.begins_with("SETUP "):
            return "READY"
        if request == "CATALOG ": return "CHECKING"
        if request == "CATALOG_STATUS": return "CATALOG " + JSON.stringify(catalog)
        if request == "CATALOG_KEY": return catalog_key
        if request in ["PATH 0", "PATH 1"] or request.begins_with("STAGE "):
            launches.append(request)
            return "READY" if request.begins_with("PATH ") else "CHECKING"
        if menu.career_only and request == "FINALIZE":
            finalizes += 1
            return "PLAYING"
        if request == "STOP": stops += 1
        if request == "RESULT":
            var reply := outcome
            outcome = ""
            return reply
        if request == "STOP": return "IDLE"
        push_error("Unexpected host request")
        return "UNEXPECTED"

    func finish(arena: int, level: int, rank: int) -> bool:
        if (not connecting or active or campaign.visible
                or launches != ["PATH 0", "STAGE %d %d" % [arena, level]]):
            return false
        launches.clear()
        var score := 3 - rank
        var board := [{"slot": 0, "place": rank, "score": score, "player": true},
                      {"slot": 1, "place": 3 - rank, "score": rank, "player": false}]
        if rank == 2: board.reverse()
        outcome = "RESULT " + JSON.stringify({"index": arena, "skill": level, "rank": rank,
                "score": score, "awards": [0,0,0,0,score,0], "board": board})
        ready_for_play = true
        return result_pending() and campaign.visible and not connecting and outcome.is_empty()

func _initialize() -> void:
    if OS.get_cmdline_user_args() == PackedStringArray(["--synthetic-career"]):
        _check_handoff.call_deferred()
        return
    _run.call_deferred()

func _key(code: Key, repeat_once := false) -> void:
    for phase in 3:
        if phase == 1 and not repeat_once: continue
        var event := InputEventKey.new()
        event.keycode = code
        event.pressed = phase != 2
        event.echo = phase == 1
        root.push_input(event, true)

class FixtureDisplay extends RefCounted:
    func screens() -> Array:
        return [{"size": Vector2i(1920, 1080), "usable": Vector2i(1920, 1040), "hz": 60, "primary": true}]

func _check_video_return(host: Host, folder: String) -> int:
    # The headless backend has no screens. Keep the desktop's real page wiring.
    host.display_session.platform = FixtureDisplay.new()
    host.display_session.open(folder, false, Time.get_ticks_msec())
    if not _select(host.menu, "setup") or host.menu.visible or not host.setup.visible: return 74
    if not _select(host.setup, "video") or host.setup.visible or not host.video.visible: return 75
    if (not _select(host.video, "reflex") or not host.video.reflex_requested
            or not _select(host.video, "raw_path") or not host.video.raw_path): return 76
    if (not _select(host.video, "dlss") or not host.video.visible
            or not host.video._message.begins_with("Graphics saved")): return 77
    # The repeat reaches the newly visible Setup. Only a fresh press may leave it.
    _key(KEY_ESCAPE, true)
    if (host.video.visible or not host.setup.visible or host.setup._focus != "video"
            or host.menu.visible or host.reading_catalog): return 78
    _key(KEY_ESCAPE)
    if (host.setup.visible or host.video.visible or not host.menu.visible or host.menu._focus != "campaign"
            or not host.video.reflex_requested or not host.video.raw_path
            or host.reading_catalog or not host.launches.is_empty()): return 79
    return 0

# A Windows exit code is the entire launch request. Each visit uses a fresh
# host. Only the synthetic state folder is shared between processes.
func _check_handoff() -> void:
    var visit := OS.get_environment("QR_FIXTURE_VISIT")
    var folder := OS.get_environment("QUADRAY_STATE")
    if visit in ["win", "fallback_saved"]:
        var renderer := "path" if visit == "fallback_saved" else "rt"
        if preload("res://slots.gd").choose(folder, "classic", 7, "Pilot", renderer, ["classic"]) != OK:
            quit(31)
            return
    if visit == "path":
        var graphics := preload("res://profile.gd").new()
        if graphics.open_dlss(folder) != OK:
            quit(45)
            return
        var saved := preload("res://dlss_page.gd").upgrade(graphics.settings)
        saved.mode = "rr"
        saved.upscale = true
        saved.target = "4k"
        saved.trace = "1080p"
        saved.bounces = 1
        saved.samples = 4
        saved.reflection_rt = false
        saved.reflection_depth = 2
        saved.shadow_rt = true
        saved.shadow_samples = 4
        # Verify each older effects bank through the on-disk digest check.
        var additions := [{"gi_rt": false, "gi_depth": 2}, {"dynamic_rt": false, "dynamic_samples": 2},
                {"emissive_rt": false, "emissive_samples": 4}, {"direct_rt": false, "direct_samples": 2}]
        for pair: Dictionary in additions:
            for field in pair: saved.erase(field)
        for pair: Dictionary in additions:
            graphics.settings = saved.duplicate()
            if graphics.save() != OK or graphics.open_dlss(folder) != OK or graphics.settings != saved:
                quit(46)
                return
            var upgraded := preload("res://dlss_page.gd").upgrade(graphics.settings)
            if upgraded != saved.merged(preload("res://profile.gd").RT_DEFAULTS):
                quit(46)
                return
            saved.merge(pair)
        graphics.settings = saved
        if graphics.save() != OK:
            quit(46)
            return
    ProjectSettings.set_setting("quadray/embedded_career", true)
    var host := Host.new()
    root.add_child(host)
    await process_frame
    # The synthetic argument skipped hardware configuration. Exercise the
    # real resume decoder, including safe display recovery.
    var args := PackedStringArray()
    if visit in ["restart", "path", "again"]: args.append("--safe-video")
    if visit in ["path", "again", "fallback_received", "invalid_fallback"]: host.menu.path_supported = true
    if visit in ["fallback", "fallback_saved", "fallback_unsupported", "fallback_explicit", "recovery"]:
        host.menu.path_supported = false
    host.open_startup(args)
    var panel := host.campaign
    if visit == "invalid_fallback":
        if (host.reading_catalog or host.pending_career != -1 or host.preserve_path
                or host.video.raw_path or host.video.reflex_requested or not host.launches.is_empty()):
            quit(63)
            return
        print("QR_HANDOFF_OK ", visit)
        quit(0)
        return
    var manual := visit in ["win", "reopen"]
    if (not host.menu.career_only or host.testing or host.host_spent
            or host.reading_catalog == manual or host.player_slots.classic != 7):
        quit(32)
        return
    if manual:
        if host.menu._focus != "campaign" or host.video.reflex_requested or host.video.raw_path:
            quit(33)
            return
        if visit == "win":
            var status := _check_video_return(host, folder)
            if status != 0:
                quit(status)
                return
        _key(KEY_ENTER)
    if not host.reading_catalog:
        quit(34)
        return
    if visit == "timeout":
        # The save would resume at stage one, skill three. The handoff
        # requests stage three, skill four before the catalog is available.
        host.deadline = -1
        host.poll_catalog()
        if (host.menu._code != "TIMEOUT" or host.pending_career != -1 or host.stops != 1
                or host.host_spent or not host.launches.is_empty()):
            quit(54)
            return
        _key(KEY_ENTER)
        if not host.reading_catalog:
            quit(55)
            return
    var reject := visit in ["restart", "retry_slot", "retry_catalog"]
    host.fail_setup = reject
    host.poll_catalog()
    if reject:
        if (host.menu._code != "SETUP_INVALID" or host.pending_career != -1 or host.stops != 1
                or host.retry_stage != 1 or host.retry_skill != 4 or host.retry_slot != 7
                or host.retry_key != "a".repeat(64) or host.host_spent or not host.launches.is_empty()):
            quit(49)
            return
        if visit == "retry_slot":
            # Unlock the same stage so a locked arena cannot mask a stale selection.
            var other := preload("res://profile.gd").new()
            if (other.open_profile(folder, "classic", 6, host.catalog_key) != OK
                    or other.record(0, 2, 1, other.EMPTY) != OK):
                quit(52)
                return
            host.player_slots.classic = 6
        elif visit == "retry_catalog":
            host.catalog_key = "b".repeat(64)
        _key(KEY_ENTER)
        if not host.reading_catalog:
            quit(50)
            return
        host.poll_catalog()
    if visit == "restart":
        # The saved win used skill three. Require confirmation of skill four.
        if (not panel.visible or panel._stage != 1 or panel._skill != 4
                or host.connecting or host.retry_stage != -1 or not host.launches.is_empty()):
            quit(51)
            return
        _key(KEY_ENTER)
    if visit == "retry_slot":
        if (not panel.visible or panel._stage != 1 or panel._skill != 2 or host.retry_stage != -1
                or host.player_name != "Player" or host.pending_career != -1
                or not host.profile.matches_career(folder, 6, host.catalog_key)
                or host.connecting or host.host_spent or not host.launches.is_empty()):
            quit(53)
            return
    elif visit in ["foreign", "retry_catalog"]:
        if (host.menu._code != "INPUT_CHANGED" or host.pending_career != -1 or panel.visible
                or host.stops != (2 if reject else 1) or host.profile.career_slot != -1
                or host.connecting or host.host_spent or not host.launches.is_empty()):
            quit(35)
            return
    elif visit == "recovery":
        # The older Training win still unlocks stage three. Confirm the
        # requested arena and difficulty only after seeing the backup warning.
        if (host.stored_graphics != "rt" or not host.profile.recovered or host.profile.best_rank(0, 3) != 1
                or host.profile.best_rank(1, 4) != 0 or host.profile.medal_totals()[4] != 2
                or not panel.visible or panel._stage != 3 or panel._skill != 4 or panel._focus != "play"
                or host.pending_career != -1 or host.retry_stage != -1 or host.connecting
                or host.host_spent or not host.launches.is_empty()):
            quit(61)
            return
        _key(KEY_ENTER)
        if not host.connecting or host.launches != ["PATH 0", "STAGE 3 4"]:
            quit(62)
            return
    elif visit in ["fallback", "fallback_saved"]:
        if (host.preset != "faithful" or not panel.visible or not panel.faithful_fallback
                or panel._stage != 3 or panel._skill != 4 or panel._focus != "play"
                or not host.video.reflex_requested or host.pending_career != -1
                or host.profile.best_rank(1, 4) != 2 or host.profile.best_rank(3, 4) != 0
                or host.connecting or host.host_spent or not host.launches.is_empty()):
            quit(59)
            return
        _key(KEY_ENTER)
        if not host.now_closing or not host.launches.is_empty():
            quit(60)
            return
    elif visit == "fallback_explicit":
        # The previous window explicitly selected Faithful. This window's
        # missing Path support must not undo the decision made at Home.
        if (host.preserve_path or host.preset != "faithful" or host.stored_graphics != "faithful"
                or host.profile.settings.preset != "faithful" or not host.video.reflex_requested
                or host.video.raw_path or host.launches != ["PATH 0", "STAGE 1 4"] or not host.connecting):
            quit(67)
            return
    elif visit in ["fallback_unsupported", "fallback_received"]:
        # Keep the temporary Faithful route without replacing the saved
        # renderer, whether or not the new device supports Path.
        if (host.preset != "faithful" or host.stored_graphics != "path" or host.profile.settings.preset != "path"
                or not host.video.reflex_requested or host.video.raw_path
                or host.launches != ["PATH 0", "STAGE 3 4"] or not host.connecting):
            quit(64)
            return
        if visit == "fallback_unsupported":
            print("QR_HANDOFF_OK ", visit)
            quit(0)
            return
        host.ready_for_play = true
        await host.leave()
        _key(KEY_ESCAPE)
        host.menu._activate("faithful")
        host.menu._activate("campaign")
        host.poll_catalog()
        if (host.preserve_path or host.stored_graphics != "faithful" or not panel.visible
                or panel._stage != 1 or panel._skill != 4):
            quit(65)
            return
        _key(KEY_ENTER)
        if not host.now_closing:
            quit(66)
            return
    elif visit in ["path", "again"]:
        if (host.preset != "path" or host.launches != ["PATH 1", "STAGE 1 4"]
                or not host.video.raw_path or not host.video.reflex_requested
                or not host.connecting or host.pending_career != -1):
            quit(44)
            return
        # Both processes must read the same saved launch choices. The raw
        # override only lives in the exit code and cannot activate a provider.
        var plan := host.graphics_plan()
        if (plan.is_empty() or not plan.raw_path or plan.requested != "off" or not plan.supported.is_empty()
                or plan.output != Vector2i(3840, 2160) or plan.trace_limit != Vector2i(1920, 1080)
                or plan.settings.mode != "rr" or plan.settings.bounces != 1 or plan.settings.samples != 4
                or plan.settings.reflection_rt or plan.settings.reflection_depth != 2
                or not plan.settings.shadow_rt or plan.settings.shadow_samples != 4
                or plan.settings.gi_rt or plan.settings.gi_depth != 2
                or plan.settings.dynamic_rt or plan.settings.dynamic_samples != 2
                or plan.settings.emissive_rt or plan.settings.emissive_samples != 4
                or plan.settings.direct_rt or plan.settings.direct_samples != 2):
            quit(47)
            return
        if visit == "path":
            host.ready_for_play = true
            host.restart()
            if not host.now_closing or host.finalizes != 1 or host.stops != 1:
                quit(48)
                return
    elif (host.preset != "rt" or host.player_name != "Pilot" or host.profile.recovered
            or not host.profile.matches_career(folder, 7, "a".repeat(64))
            or host.pending_career != -1):
        quit(36)
        return
    if visit == "timeout":
        if (not panel.visible or panel._stage != 3 or panel._skill != 4 or panel._focus != "play"
                or host.retry_stage != -1 or host.connecting or host.host_spent or not host.launches.is_empty()):
            quit(56)
            return
        _key(KEY_ENTER)
        if not host.connecting or host.launches != ["PATH 0", "STAGE 3 4"]:
            quit(57)
            return
        host.ready_for_play = true
        await host.leave()
        if (host.finalizes != 1 or host.stops != 2 or not panel.visible or host.connecting
                or panel._stage != 3 or panel._skill != 4 or host.profile.best_rank(3, 4) != 0):
            quit(58)
            return
    elif visit == "win":
        if (not panel.visible or panel._focus != "play" or not host.launches.is_empty()
                or not _select(panel, "skill3") or panel._skill != 3 or not _select(panel, "play")):
            quit(80)
            return
        host.bank.fail_next = true
        if (not host.finish(0, 3, 1) or not host.saving or not host.host_spent
                or host.profile.is_unlocked(1) or panel._actions != ["retry"]):
            quit(37)
            return
        panel._activate("retry")
        if (host.saving or panel._focus != "next" or host.profile.medal_totals()[4] != 2
                or host.stops != 1 or not host.profile.is_unlocked(1)):
            quit(38)
            return
        panel._activate("next")
        panel._activate("skill4")
        panel._activate("play")
        if not host.now_closing or not host.launches.is_empty():
            quit(39)
            return
    elif visit in ["restart", "loss"]:
        if (host.launches != ["PATH 0", "STAGE 1 4"] or not host.connecting
                or not host.video.reflex_requested or not host.video.raw_path or not host.host_spent
                or host.profile.best_rank(0, 3) != 1 or host.profile.best_rank(1, 4) != 0
                or host.profile.medal_totals()[4] != 2):
            quit(40)
            return
        if visit == "restart":
            host.ready_for_play = true
            host.restart()
            # One STOP for the failed preflight and one for the played match.
            if (not host.now_closing or host.finalizes != 1 or host.stops != 2
                    or host.launches != ["PATH 0", "STAGE 1 4"]):
                quit(41)
                return
        elif not host.finish(1, 4, 2) or host.saving or host.stops != 1 or panel._focus != "play":
            quit(42)
            return
    elif visit in ["reopen", "locked"]:
        if (host.host_spent or host.connecting or not host.launches.is_empty()
                or not panel.visible or panel._stage != 1 or panel._skill != 4
                or host.profile.best_rank(0, 3) != 1 or host.profile.best_rank(1, 4) != 2
                or host.profile.medal_totals()[4] != 3 or host.profile.is_unlocked(5)):
            quit(43)
            return
    print("QR_HANDOFF_OK ", visit)
    if visit not in ["win", "restart", "fallback", "fallback_saved", "fallback_received", "path"]: quit(0)

# Exercise the generated player without a GPU, using the normal pause grant.
func _check_retention(host: Host) -> bool:
    var play := preload("res://match.gd").new()
    host.active = play
    host.stage = 0
    host.epoch = 7
    host.pause_requested = true
    play.suspended = true
    play.camera_epoch = 7
    play.selected = "path"
    play.path_status = "TRACED"
    var packet := {"epoch": 7, "time_ms": 1000, "continuity": 3, "camera": PackedByteArray([1]),
            "planes": Vector2(1, 100), "revision": 4}
    host.update_pause_status(true)
    var ok := play.paused_epoch == 0
    host.ready_for_play = true
    host.update_pause_status(false)
    ok = ok and play.paused_epoch == 0
    host.update_pause_status(true)
    ok = ok and play.paused_epoch == 7 and not play.retain_paused_view(packet, false)
    ok = ok and play.retain_paused_view(packet.duplicate(true), false)
    packet.camera = PackedByteArray([2])
    ok = ok and not play.retain_paused_view(packet, false)
    packet.time_ms += 1
    ok = ok and not play.retain_paused_view(packet, false)
    packet.revision += 1
    ok = ok and not play.retain_paused_view(packet, false)
    ok = ok and not play.retain_paused_view(packet, true)
    ok = ok and not play.retain_paused_view(packet, false) and play.retain_paused_view(packet, false)
    host.update_pause_status(false)
    host.update_pause_status(true)
    ok = ok and not play.retain_paused_view(packet, false)
    ok = ok and not play.retain_paused_view({"epoch": 7, "error": "packet"}, false)
    for field in ["raw_path", "suspended", "selected", "path_status", "camera_epoch"]:
        var original: Variant = play.get(field)
        play.set(field, {"raw_path": true, "suspended": false, "selected": "faithful",
                "path_status": "FALLBACK", "camera_epoch": 8}[field])
        ok = ok and not play.retain_paused_view(packet, false) and not play.retain_paused_view(packet, false)
        play.set(field, original)
    host.stage = -1
    host.update_pause_status(true)
    ok = ok and play.paused_epoch == 0
    host.active = null
    play.free()
    host.epoch = 0
    host.pause_requested = false
    host.ready_for_play = false
    host.update_pause_status(false)
    return ok

class LoadingPlayer extends "res://match.gd":
    var captured := false

    func capture() -> void:
        captured = true

class LoadingHost:
    extends Host
    var commands: Array[String] = []
    var pause_reply := "READY"
    var match_status := "CONNECTING"
    var failure := ""

    func control(request: String) -> String:
        if request == "STATUS": return match_status
        if request in ["PAUSE 1", "PAUSE 0"]:
            commands.append(request)
            return pause_reply
        return super.control(request)

    func open_match() -> void:
        commands.append("OPEN")

    # Keep camera acceptance observable without touching a career save.
    func accept_match() -> bool:
        commands.append("ACCEPT")
        return true

    func fault(code: String, _already_stopped := false) -> void:
        failure = code

    func check_loading(sample: LoadingPlayer, outcome_kind: String) -> int:
        stage = 0
        connecting = true
        active = sample
        sample.suspended = true
        ready_for_play = false
        preset = "path"
        deadline = Time.get_ticks_msec() + 10000
        var exclusions := {"ready_for_play": true, "selected": "free", "stage": -1,
                "selecting_roster": true, "playing_demo": true, "preset": "faithful"}
        for field in exclusions:
            var previous: Variant = get(field)
            set(field, exclusions[field])
            begin_loading_pause()
            if loading_pause or not commands.is_empty(): return 236
            set(field, previous)
        pause_requested = true
        begin_loading_pause()
        if not end_loading_pause() or not pause_requested or not commands.is_empty(): return 237
        clear_pause()
        if pause_requested or commands != ["PAUSE 0"]: return 238
        commands.clear()
        begin_loading_pause()
        clear_pause()
        clear_pause()
        if loading_pause or commands != ["PAUSE 1", "PAUSE 0"]: return 239
        commands.clear()
        active = null
        _process(0.0)
        if not commands.is_empty(): return 240
        active = sample
        match_status = "ACTIVE 7 0 0 0 0 0 0 0 0 0"
        pause_reply = "BUSY"
        _process(0.0)
        if loading_pause or not end_loading_pause() or commands != ["PAUSE 1"]: return 241
        pause_reply = "READY"
        _process(0.0)
        sample.frames = 1
        sample.camera_epoch = 6
        _process(0.0)
        if (not loading_pause or pause_requested or ready_for_play or not sample.suspended
                or commands != ["PAUSE 1", "PAUSE 1"]): return 242
        sample.camera_epoch = 7
        sample.frames += 1
        sample.world_attached = true
        if loading_until_ms != 0: return 247
        _process(0.0)
        if ready_for_play or not loading_pause or commands.size() != 2 or loading_until_ms == 0: return 246
        if outcome_kind == "TIMEOUT":
            loading_until_ms = Time.get_ticks_msec() - 1
        else:
            sample.path_status = "FALLBACK" if outcome_kind == "RELEASE_ERROR" else outcome_kind
        if outcome_kind == "RELEASE_ERROR": pause_reply = "BUSY"
        _process(0.0)
        if (loading_pause or pause_requested or not end_loading_pause()
                or commands != ["PAUSE 1", "PAUSE 1", "ACCEPT", "PAUSE 0"]): return 243
        if outcome_kind == "RELEASE_ERROR":
            if failure != "ENGINE_EXIT" or ready_for_play or not sample.suspended or sample.captured: return 244
        elif failure != "" or not ready_for_play or sample.suspended or not sample.captured: return 245
        return 0

func _run() -> void:
    for outcome_kind in ["TRACED", "FALLBACK", "TIMEOUT", "RELEASE_ERROR"]:
        var loader := LoadingHost.new()
        root.add_child(loader)
        var waiting := LoadingPlayer.new()
        var loading_error := loader.check_loading(waiting, outcome_kind)
        loader.active = null
        waiting.free()
        loader.free()
        if loading_error:
            quit(loading_error)
            return
    var folder := OS.get_environment("QUADRAY_STATE")
    var seed := preload("res://profile.gd").new()
    if (preload("res://slots.gd").choose(folder, "classic", 3, "Pilot", "faithful") != OK
            or seed.open_profile(folder, "classic", 3, "a".repeat(64)) != OK):
        quit(2)
        return
    for arena in 24:
        if seed.record(arena, 4, 1, seed.EMPTY) != OK:
            quit(3)
            return
    # Recreate the desktop at each launch to require disk-backed selection.
    for visit in 4:
        var host := Host.new()
        root.add_child(host)
        await process_frame
        if visit == 0 and not _check_retention(host):
            quit(41)
            return
        if host.testing or host.menu._focus != "play" or host.player_slots.classic != 3:
            quit(4)
            return
        _key(KEY_TAB)
        _key(KEY_ENTER)
        if not host.reading_catalog:
            quit(5)
            return
        host.poll_catalog()
        var panel := host.campaign
        if (not panel.visible or panel._focus != "play" or not host.launches.is_empty()
                or panel._stage != (24 if visit == 0 else 25) or panel._skill != (5 if visit >= 2 else 4)
                or host.profile.is_complete() != (visit > 0) or host.profile.recovered):
            quit(6)
            return
        if visit == 0:
            _key(KEY_ENTER)
            if (not host.finish(24, 4, 1) or panel._focus != "next" or panel._unlock_notice() != "Final unlocked"):
                quit(7)
                return
            _key(KEY_ENTER)
            if panel._stage != 25 or not host.launches.is_empty():
                quit(8)
                return
            _key(KEY_ENTER)
            if not host.finish(25, 4, 2) or panel._focus != "play" or host.profile.is_complete():
                quit(9)
                return
            _key(KEY_ENTER)
            host.bank.fail_next = true
            if (not host.finish(25, 4, 1) or panel._actions != ["retry"] or not host.saving
                    or not panel._save_notice().is_empty()
                    or host.profile.is_complete() or host.profile.medal_totals()[4] != 3):
                quit(10)
                return
            # A close request may arrive with the pointer still over Retry save.
            var retry_area: Rect2 = panel._bounds["retry"]
            host.shutdown()
            var hover := InputEventMouseMotion.new()
            hover.position = panel._origin() + Vector2(320, 445) * panel._zoom()
            panel._gui_input(hover)
            if (panel._focus != "keep" or not panel._bounds["keep"].encloses(retry_area)
                    or panel._bounds["discard"].intersects(retry_area)):
                quit(28)
                return
            _key(KEY_ENTER)
            if (not host.saving or panel._actions != ["retry"] or panel._result.index != 25
                    or panel._result.rank != 1 or host.profile.is_complete() or host.profile.medal_totals()[4] != 3):
                quit(29)
                return
            _key(KEY_ENTER)
            if (host.saving or panel._save_notice() != "Campaign complete"
                    or not host.profile.is_complete() or host.profile.medal_totals()[4] != 5
                    or panel._focus != "back" or "next" in panel._actions or not panel._unlock_notice().is_empty()):
                quit(11)
                return
            _key(KEY_ENTER)
            if not panel._result.is_empty() or panel._stage != 25 or panel._skill != 4:
                quit(12)
                return
        elif visit == 1:
            # From Play, move up to difficulty four, then right to five.
            _key(KEY_UP)
            _key(KEY_RIGHT)
            _key(KEY_ENTER)
            if panel._skill != 5 or host.profile.best_rank(25, 5) != 0 or not host.launches.is_empty():
                quit(13)
                return
            _key(KEY_TAB)
            _key(KEY_ENTER)
            if (not host.finish(25, 5, 2) or panel._focus != "play" or "next" in panel._actions
                    or panel._save_notice() != "Progress saved"):
                quit(14)
                return
            _key(KEY_ESCAPE)
        elif visit == 2:
            if (host.profile.best_rank(25, 4) != 1 or host.profile.best_rank(25, 5) != 2
                    or host.profile.medal_totals()[4] != 6):
                quit(15)
                return
            # A win on another skill improves its own rank without completing the career again.
            _key(KEY_ENTER)
            if (not host.finish(25, 5, 1) or panel._focus != "back" or "next" in panel._actions
                    or panel._save_notice() != "Progress saved" or not panel._unlock_notice().is_empty()):
                quit(17)
                return
            _key(KEY_ENTER)
        elif (host.profile.best_rank(25, 4) != 1 or host.profile.best_rank(25, 5) != 1
                or host.profile.best_awards(25, 4)[4] != 2 or host.profile.best_awards(25, 5)[4] != 2
                or host.profile.medal_totals()[4] != 8):
            quit(18)
            return
        _key(KEY_ESCAPE)
        if panel.visible or not host.menu.visible or host.connecting or not host.launches.is_empty():
            quit(16)
            return
        host.free()
    var status := await _check_careers()
    if status == 0: status = await _check_stale_selection(folder)
    if status == 0: status = _check_restored_identity_backup(folder)
    if status == 0: status = await _check_identity_move(folder)
    for phase in ["browsing", "loading", "accept", "safe"]:
        if status == 0: status = await _check_identity_restore(folder, phase)
    if status == 0: status = await _check_renderer_save(folder)
    if status != 0:
        quit(status)
        return
    print("QR_FINAL_OK")
    quit(0)

# Apply graphics before starting any match. The next desktop must distinguish
# an explicit Home choice from an unsupported path tracing fallback.
func _check_renderer_save(folder: String) -> int:
    var screens := [{"size": Vector2i(1920, 1080), "usable": Vector2i(1920, 1040), "hz": 60, "primary": true}]
    for action in ["enhanced", "", "faithful"]:
        var saved := "rt" if action == "enhanced" else "path"
        if preload("res://slots.gd").choose(folder, "classic", 3, "Pilot", saved) != OK: return 68
        var host := Host.new()
        root.add_child(host)
        await process_frame
        host.menu.path_supported = false
        if not host.restore_selection() or host.player_slots.classic != 3: return 69
        if not action.is_empty(): host.menu._activate(action)
        host.menu._activate("setup")
        host.setup._activate("video")
        if not host.video.visible or not host.dlss_writable: return 70
        host.video.show_video(preload("res://display.gd").DEFAULTS, screens)
        host.video._activate("dlss")
        if (not host.video._message.begins_with("Graphics saved") or not host.launches.is_empty()
                or host.preset != ("enhanced" if action == "enhanced" else "faithful")):
            return 71
        host.free()
        var reopened := Host.new()
        root.add_child(reopened)
        await process_frame
        reopened.menu.path_supported = true
        if (not reopened.restore_selection() or reopened.player_slots.classic != 3
                or reopened.menu._preset != ("path" if action.is_empty() else action)):
            return 72
        reopened.menu._activate("campaign")
        reopened.poll_catalog()
        if (not reopened.campaign.visible or not reopened.profile.is_complete()
                or reopened.profile.best_rank(25, 5) != 1 or reopened.profile.medal_totals()[4] != 8):
            return 73
        reopened.free()
    return 0

# A restored reset can relock Tier 1 while the menu still offers Play.
func _check_stale_selection(folder: String) -> int:
    var other := preload("res://profile.gd").new()
    if (preload("res://slots.gd").choose(folder, "classic", 7, "Pilot", "faithful") != OK
            or other.open_profile(folder, "classic", 7, "a".repeat(64)) != OK
            or other.record(0, 3, 1, other.EMPTY) != OK):
        return 60
    var first := folder.path_join(other._current)
    var host := Host.new()
    root.add_child(host)
    await process_frame
    _key(KEY_TAB)
    _key(KEY_ENTER)
    if not host.reading_catalog or host.player_slots.classic != 7: return 61
    host.poll_catalog()
    var panel := host.campaign
    if not panel.visible or panel._stage != 1 or panel._focus != "play" or other.reset_career() != OK:
        return 62
    var second := folder.path_join(other._current)
    var before := FileAccess.get_file_as_bytes(first)
    var reset := FileAccess.get_file_as_bytes(second)
    _key(KEY_ENTER)
    if (host.menu._code != "CAREER_CHANGED" or not host.menu.retry_catalog or panel.visible
            or host.connecting or host.now_closing or not host.launches.is_empty()):
        return 63
    _key(KEY_ENTER)
    if not host.reading_catalog: return 64
    host.poll_catalog()
    if (not panel.visible or panel._stage != 0 or panel._skill != 1 or host.profile.is_unlocked(1)
            or host.connecting or not host.launches.is_empty() or first == second or before.is_empty()
            or reset.is_empty() or FileAccess.get_file_as_bytes(first) != before
            or FileAccess.get_file_as_bytes(second) != reset):
        return 65
    _key(KEY_ENTER)
    if not host.connecting or host.launches != ["PATH 0", "STAGE 0 1"]: return 66
    host.free()
    return 0

# A valid backup remains if the selected bank is moved during the write.
func _check_identity_move(folder: String) -> int:
    var slots := preload("res://slots.gd")
    if (slots.choose(folder, "classic", 7, "NewPilot", "path") != OK
            or slots.choose(folder, "classic", 7, "Pilot", "faithful") != OK):
        return 99
    var host := Host.new()
    var identity := Career.new()
    host.campaign_identity = identity
    root.add_child(host)
    await process_frame
    host.menu.path_supported = true
    host.menu._activate("campaign")
    host.poll_catalog()
    if not host.campaign.visible or host.player_name != "Pilot": return 100
    _key(KEY_ENTER)
    if not host.connecting: return 101
    identity.move_current = true
    if host.accept_match() or identity.move_current or host.menu._code != "PLAYER_CHANGED": return 102
    _key(KEY_ENTER)
    if not host.reading_catalog: return 103
    host.poll_catalog()
    if not host.campaign.visible or host.player_name != "NewPilot" or host.stored_graphics != "path":
        return 104
    host.free()
    return 0

# An older backup can be restored without changing the displayed identity.
func _check_restored_identity_backup(folder: String) -> int:
    var slots := preload("res://slots.gd")
    var snapshot := preload("res://profile.gd").new()
    var isolated := folder.path_join("identity")
    if DirAccess.make_dir_absolute(isolated) != OK: return 94
    if slots.choose(isolated, "classic", 0, "First", "faithful") != OK: return 95
    var first := FileAccess.get_file_as_bytes(isolated.path_join("profile-classic-0.a.json"))
    if (first.is_empty() or slots.choose(isolated, "classic", 0, "Second", "enhanced") != OK
            or slots.choose(isolated, "classic", 0, "Third", "path") != OK
            or snapshot.open_profile(isolated, "classic", 0) != OK):
        return 96
    var backup := isolated.path_join("profile-classic-0.b.json")
    var file := FileAccess.open(backup, FileAccess.WRITE)
    if not file: return 97
    file.store_buffer(first)
    file.close()
    if (slots.choose(isolated, "classic", 0, "Third", "path", ["classic"], snapshot) != ERR_BUSY
            or FileAccess.get_file_as_bytes(backup) != first):
        return 98
    return 0

# Restoring only the menu profile must not copy a stale name or renderer
# into either bank, even when the arena was already selected.
func _check_identity_restore(folder: String, phase: String) -> int:
    var slots := preload("res://slots.gd")
    if slots.choose(folder, "classic", 7, "Pilot", "faithful") != OK: return 80
    var host := Host.new()
    root.add_child(host)
    await process_frame
    host.menu.path_supported = true
    host.menu._activate("campaign")
    host.poll_catalog()
    if not host.campaign.visible or host.player_name != "Pilot" or host.player_slots.classic != 7:
        return 81
    if phase != "browsing":
        _key(KEY_ENTER)
        if not host.connecting or host.launches != ["PATH 0", "STAGE 0 1"]: return 82
    var banks := {}
    var restore := func():
        if slots.choose(folder, "classic", 7, "NewPilot", "path") != OK: return
        for bank in ["a", "b"]:
            var path := folder.path_join("profile-classic-7." + bank + ".json")
            banks[path] = FileAccess.get_file_as_bytes(path)
    if phase == "accept":
        host.before_accept = restore
    else:
        restore.call()
    if phase != "browsing":
        if host.accept_match(): return 85
    else:
        _key(KEY_ENTER)
        if not host.launches.is_empty(): return 86
    if banks.size() != 2 or host.accepts != (1 if phase == "accept" else 0): return 83
    if (host.menu._code != "PLAYER_CHANGED" or not host.menu.retry_catalog or host.connecting
            or host.ready_for_play or host.campaign.visible):
        return 87
    host.launches.clear()
    if phase == "safe":
        host.menu._activate("safe")
    else:
        _key(KEY_ENTER)
    if phase == "loading":
        host.fault("TIMEOUT")
        _key(KEY_ENTER)
    if not host.reading_catalog: return 88
    host.poll_catalog()
    var preset := "faithful" if phase == "safe" else "path"
    var route := "PATH 0" if phase == "safe" else "PATH 1"
    if (not host.campaign.visible or host.player_name != "NewPilot" or host.stored_graphics != preset
            or host.connecting or not host.launches.is_empty()):
        return 89
    for path in banks:
        if banks[path].is_empty() or FileAccess.get_file_as_bytes(path) != banks[path]: return 90
    _key(KEY_ENTER)
    if not host.connecting or host.launches != [route, "STAGE 0 1"] or not host.accept_match():
        return 91
    host.restart_stage()
    if not host.connecting or not host.accept_match(): return 92
    var current := slots.latest(folder, ["classic"])
    if current.name != "NewPilot" or current.preset != preset or current.slot != 7: return 93
    host.free()
    return 0

func _select(panel, action: String) -> bool:
    for step in panel._actions.size():
        if panel._focus == action:
            _key(KEY_ENTER)
            return true
        _key(KEY_TAB)
    return false

# Exercise all stage and difficulty pairs through the same desktop controls.
# Slot three holds the separate final replay career.
func _check_careers() -> int:
    var folder := OS.get_environment("QUADRAY_STATE")
    var verified := 0
    for level in range(1, 6):
        var slot := level - 1 if level <= 3 else level
        if preload("res://slots.gd").choose(folder, "classic", slot, "Pilot", "faithful") != OK:
            return 20
        var host := Host.new()
        root.add_child(host)
        await process_frame
        _key(KEY_TAB)
        _key(KEY_ENTER)
        if not host.reading_catalog or host.player_slots.classic != slot:
            return 21
        host.poll_catalog()
        var panel := host.campaign
        if not panel.visible or not _select(panel, "skill%d" % level) or panel._skill != level:
            return 22
        for arena in 26:
            if (panel._stage != arena or panel._skill != level or not _select(panel, "play")
                    or not host.finish(arena, level, 2) or panel._focus != "play" or "next" in panel._actions
                    or panel._save_notice() != "Progress saved" or not panel._unlock_notice().is_empty()
                    or host.profile.best_rank(arena, level) != 2 or host.profile.is_complete()):
                return 23
            _key(KEY_ENTER)
            host.bank.fail_next = true
            if (not host.finish(arena, level, 1) or panel._actions != ["retry"] or not host.saving
                    or not panel._save_notice().is_empty() or not panel._unlock_notice().is_empty()
                    or panel._result.save_error != ERR_FILE_CANT_WRITE
                    or host.profile.best_rank(arena, level) != 2 or host.profile.medal_totals()[4] != arena * 3 + 1):
                return 24
            if arena == 0:
                # A second handle publishes a different result between retries.
                # Preserve it until the test moves that synthetic bank aside.
                var other := preload("res://profile.gd").new()
                if (other.open_profile(folder, "classic", slot, "a".repeat(64)) != OK
                        or other.record(0, level, 2, [0,0,0,0,7,0]) != OK):
                    return 28
                var bank := folder.path_join(other._current)
                var before := FileAccess.get_file_as_bytes(bank)
                # Even a stale Play callback must leave an unsaved win available for Retry.
                host.play_stage(0, level)
                if not host.saving or not panel.visible or not host.launches.is_empty(): return 67
                _key(KEY_ENTER)
                if (not host.saving or panel._result.save_error != ERR_BUSY or panel._actions != ["retry"]
                        or panel._result.rank != 1 or host.profile.is_unlocked(1) or before.is_empty()
                        or FileAccess.get_file_as_bytes(bank) != before
                        or DirAccess.rename_absolute(bank, bank + ".held") != OK):
                    return 29
            _key(KEY_ENTER)
            var unlock := ""
            if arena == 24: unlock = "Final unlocked"
            elif arena % 4 == 0: unlock = "Tier %d unlocked" % (1 + floori(arena / 4.0))
            var complete := arena == 25
            if (host.saving or panel._result.save_error != OK or panel._unlock_notice() != unlock
                    or panel._focus != ("back" if complete else "next")
                    or panel._save_notice() != ("Campaign complete" if complete else "Progress saved")
                    or host.profile.is_complete() != complete or host.profile.best_rank(arena, level) != 1):
                return 25
            var disk := preload("res://profile.gd").new()
            if (disk.open_profile(folder, "classic", slot, "a".repeat(64)) != OK or disk.recovered
                    or disk.last_stage != arena or disk.last_skill != level or disk.best_rank(arena, level) != 1
                    or disk.best_rank(arena, level % 5 + 1) != 0 or disk.is_complete() != complete
                    or disk.medal_totals()[4] != 3 * (arena + 1) or disk.best_awards(arena, level)[4] != 2):
                return 26
            _key(KEY_ENTER)
            if (not panel._result.is_empty() or panel._stage != mini(arena + 1, 25) or panel._skill != level
                    or not host.launches.is_empty()):
                return 27
            verified += 1
        host.free()
    print("QR_MATRIX_OK ", verified)
    return 0
