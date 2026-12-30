# SPDX-License-Identifier: GPL-2.0-or-later
extends Node

# The main thread owns transitions. A match can only be released after its
# render-thread callbacks have drained. Simulation time stays with the child.
const MODES := ["classic", "free", "live"]
const Play := preload("res://match.gd")
var menu := preload("res://front.gd").new()
const Slots := preload("res://slots.gd")
const Preferences := preload("res://preferences.gd")
var setup := preload("res://setup.gd").new()
var command_panel := preload("res://console.gd").new()
var console_mode := ""
var console_slot := -1
var console_root := ""
const Profile := preload("res://profile.gd")
var console_bank: Profile
var console_keys: Profile
var calibration := preload("res://calibration.gd").new()
var welcoming := false
var sound := preload("res://sound.gd").new()
var audio_bank := preload("res://profile.gd").new()
var audio_effects := 0
var audio_welcome := false
var audio_trial: Dictionary = {}
var match_output := "-"
var video := preload("res://video.gd").new()
const ModelPolicy := preload("res://dlss_model.gd")
var dlss_page := preload("res://dlss_page.gd").new()
var dlss_bank := Profile.new()
var dlss_writable := false
var dlss_root := ""
# Optional main-thread callbacks installed by the rendering host before launch.
# The factory creates a CPU-side adapter only. Device work starts in configure().
var reconstruction_snapshot: Callable
var path_provider_factory: Callable
var raster_provider_factory: Callable
var display_changed := false
var display_session := preload("res://video_session.gd").new(preload("res://video_platform.gd").new())
var video_focus_lost := false
var video_welcome := false
var video_screens: Array = []
var options := preload("res://profile.gd").new()
const Bindings := preload("res://bindings.gd")
var controls := preload("res://controls.gd").new()
var bindings := preload("res://profile.gd").new()
var match_keys := Bindings.defaults()
var match_hud_scale := 1.0
var editing_epoch := -1
var editing_slot := -1
var editing_mode := ""
var players := preload("res://players.gd").new()
var appearance := preload("res://appearance.gd").new()
var look_bank := preload("res://profile.gd").new()
var look_slot := -1
var loading_looks := false
var choices: Array[String] = []
var player_slots := {"classic": 0, "live": 0, "free": 0}
var player_name := "Player"
var campaign_identity := Profile.new()
var reload_identity_slot := -1
var profile := preload("res://profile.gd").new()
var active: Play
var selected := "classic"
var preset := "faithful"
var ready_for_play := false
var connecting := false
var retiring := false
var deadline := 0
var loaded := false
var testing := false
var full_match := false
var ended := false
var expected_passes := 0
var passed := 0
var verified := false
var supported := MODES
# Only enabled by the paired career launcher. The simulation DLL owns
# process-lifetime state. Never start a second simulation in that process.
const CAREER_EXIT := 0x51520000
const CAREER_RAW := 26 * 5 * 8 * 2 * 4
# Both existing banks fit below this bit. Only a temporary Faithful
# fallback may keep a saved Path choice across a fresh device probe.
const CAREER_KEEP_PATH := 0x8000
var host_spent := false
var pending_career := -1
var epoch := 0
var after_epoch := 0
var minimum_frame := 0
var now_closing := false
var state := ""
var queue: Array[String] = []
var picker: FileDialog
var content := preload("res://content.gd").new()
var content_mode := ""
var content_first := false
var content_auto := false
var checking_content := false
var stopping_content := false
var content_timeout := false

# Catalog indices are resolved by the native host. The menu never supplies an engine command.
var campaign := preload("res://campaign.gd").new()
const Preview := preload("res://preview.gd")
var records := []
var stage := -1
var skill := 1
# One retry can restore a validated campaign selection. Never carry it to
# another slot or content generation, or use it to start a match implicitly.
var retry_stage := -1
var retry_faithful := false
var retry_skill := 1
var retry_slot := -1
var retry_key := ""
var reading_catalog := false
var checking_lan := false
var lan := preload("res://lan.gd").new()
var peer_query := ""
var peer_title := ""
var peer_rule := ""
var peer_busy := false
var peer_waiting := false
var result := {}
var saving := false
var test_campaign := false
var quick_campaign := false
var test_first_tier := false
var test_path := false
var path_restarted := false
var preserve_path := false
var stored_graphics := "faithful"
var was_dead := false
var respawn_at := 0
var save_folder := ""
var version_key := ""
var close_after_save := false

var skirmish := preload("res://skirmish.gd").new()
var selecting_roster := false
var match_request := ""
var rotation_next := -1
var rotation_start := 0
var arenas := []
var bots := []
var test_skirmish := false
var pause_requested := false
var loading_pause := false
var loading_until_ms := 0
# -1 outside the menu, 0 awaiting a matching frame, otherwise sampled once.
var panel_epoch := -1
var panel_valid := false
var panel_held := false
enum PauseCheck { START, REQUESTED, HELD, RESUMING, DONE }
var pause_check := PauseCheck.START
var pause_clock := 0
var pause_until := 0
var pause_epoch := 0
var weapon_folder := ""
var weapon_step := 0
var weapon_prompt_count := 0
var weapon_before := 0
var weapon_until := 0

# Only the owner thread may read a completed catalog and create its texture.
# Byte arrays are short-lived. The menu holds just the current preview.
func arena_image(index: int, roster: bool) -> Image:
    if not loaded or selected != "classic" or roster != selecting_roster or active or reading_catalog:
        return null
    var data: Variant = ClassDB.class_call_static("ArenaTransport", "preview", PackedByteArray(), int(roster), index)
    if not data is PackedByteArray: return null
    return Preview.decode(data)

func arena_texture(index: int, roster: bool) -> Texture2D:
    var image := arena_image(index, roster)
    return ImageTexture.create_from_image(image) if image != null else null

func check_previews(count: int) -> bool:
    var decoded := 0
    for index in count:
        if arena_image(index, selecting_roster) != null:
            decoded += 1
    print("QR_DESKTOP_PREVIEWS ", decoded, "/", count)
    var wrong: Variant = ClassDB.class_call_static("ArenaTransport", "preview",
            PackedByteArray(), int(not selecting_roster), 0)
    if (decoded != count or wrong != null or arena_image(-1, selecting_roster) != null
            or arena_image(count, selecting_roster) != null):
        fault("PREVIEW_CHECK")
        return false
    return true

func show_skirmish() -> void:
    menu.hide()
    skirmish.show_roster(arenas, bots)
    skirmish.show()

func attach_peer() -> void:
    add_child(lan)
    lan.hide()
    menu.direct_requested.connect(open_direct)
    skirmish.peer_selected.connect(open_skirmish_peer)
    lan.check_peer.connect(check_peer)
    lan.back.connect(close_peer)

func peer_available() -> bool:
    return not (active or retiring or connecting or reading_catalog or saving or testing or now_closing
            or peer_busy or lan.visible or checking_content or loading_looks or listing_demos)

func open_direct(mode: String, graphics: String) -> void:
    if not peer_available() or not menu.visible or mode not in supported or mode == "classic": return
    selected = mode
    preset = graphics
    peer_query = "%d 0 0" % (MODES.find(mode) + 1)
    menu.hide()
    show_peer_panel("Relay" if mode == "free" else "Campgrounds", "Free For All")

func open_skirmish_peer(index: int, rule: int) -> void:
    if not peer_available() or not skirmish.visible or not selecting_roster or selected != "classic": return
    if index < 0 or index >= arenas.size() or rule not in skirmish.CODES: return
    peer_query = "1 %d %d" % [rule, index]
    skirmish.hide()
    show_peer_panel(arenas[index].title, skirmish.RULES[skirmish.CODES.find(rule)])

func show_peer_panel(title: String, rule: String) -> void:
    peer_title = title
    peer_rule = rule
    lan.show_peer(selected, title, rule)
    lan.show()

func check_peer(role: String, here: String, remote: String, port: int) -> void:
    if not lan.visible or peer_query.is_empty() or retiring or now_closing or peer_busy: return
    peer_busy = true
    peer_waiting = false
    deadline = Time.get_ticks_msec() + 180000
    lan.show_status("Verifying local files before opening the connection…", true)
    # Pass the addresses only to the native owner. Never retain or log the command.
    peer_reply(control("LAN_PEER %s %s %s %s %d" % [peer_query, role, here, remote, port]))

func peer_reply(reply: String) -> void:
    if reply == "CHECKING": return
    if reply == "LAN_WAIT":
        if not peer_waiting:
            peer_waiting = true
            deadline = Time.get_ticks_msec() + 95000
            lan.show_status("Waiting for the selected peer. Start the check on both PCs.", true)
        return
    peer_busy = false
    peer_waiting = false
    if reply.begins_with("LAN_MATCH"):
        lan.show_match(reply)
        return
    var message := "Could not verify local files. Check your installation in Content."
    match reply:
        "LAN_RANDOM", "LAN_CLOCK": message = "Could not start a reliable LAN check. Please try again."
        "LAN_LOCAL_TIMEOUT": message = "Local verification timed out before opening a connection."
        "LAN_MODULES": message = "Missing gameplay modules. Check your installation."
        "LAN_ARENA": message = "Missing arena or bot navigation data. Choose another arena."
        "LAN_INVALID": message = "Check your addresses, port and selected rules."
        "LAN_SOCKET": message = "Could not use that address or port. Check the local adapter and firewall."
        "LAN_TIMEOUT": message = "Peer did not respond. Check both addresses and the host port, then retry."
        "LAN_PROFILE": message = "Different content profiles. Choose the same profile on both PCs."
        "LAN_BUILD", "LAN_PROTOCOL": message = "Different game builds. Use the same version on both PCs."
        "LAN_GAMEPLAY": message = "Gameplay modules differ. Verify both installations."
        "LAN_MAP": message = "Arena data differs. Choose the same arena and verify both installations."
        "LAN_RULES": message = "Rules differ. Choose the same match type on both PCs."
        "INPUT_CHANGED": message = "Files changed. Check the originals, then select the folder again in Content."
    lan.show_status(message, false)

func close_peer() -> void:
    if retiring or not lan.visible: return
    peer_query = ""
    lan.hide()
    if peer_busy:
        menu.show_loading("Closing the LAN check…", false)
        menu.show()
        await release_match()
    if now_closing: return
    if selected == "classic": show_skirmish()
    else: home()

func check_lan_files(index: int, rule: int) -> void:
    if (not skirmish.visible or not selecting_roster or selected != "classic"
            or active or retiring or connecting or reading_catalog or saving or testing or now_closing): return
    reading_catalog = true
    checking_lan = true
    skirmish.hide()
    menu.show_loading("Checking local LAN files…")
    menu.show()
    deadline = Time.get_ticks_msec() + 180000
    finish_lan_check(control("LAN_FILES 1 %d %d" % [rule, index]))

func finish_lan_check(reply: String) -> void:
    if reply == "CHECKING": return
    checking_lan = false
    reading_catalog = false
    var message := "Could not verify local files. Check your installation and try again."
    match reply:
        "LAN_VERIFIED": message = "Arena and gameplay modules verified locally. No network connection opened."
        "LAN_MODULES": message = "Missing gameplay modules. Check your installation."
        "LAN_ARENA": message = "Missing arena or bot navigation data. Choose another arena."
        "INPUT_CHANGED": message = "Files changed. Check the originals, then select the folder again in Content."
        "CANCELLED": message = "Local file check cancelled."
    show_skirmish()
    skirmish.show_lan_result(message)

func read_roster(reply: String) -> void:
    if not reply.begins_with("ROSTER "):
        fault(reply)
        return
    var items: Variant = JSON.parse_string(reply.substr(7))
    if not items is Dictionary or not items.get("arenas") is Array or not items.get("bots") is Array:
        fault("ROSTER_INVALID")
        return
    if not prepare_player(): return
    arenas = items.arenas
    bots = items.bots
    for arena in arenas:
        arena.modes = int(arena.modes)
        arena.make_read_only()
    arenas.make_read_only()
    bots.make_read_only()
    reading_catalog = false
    show_skirmish()
    if test_skirmish:
        if not check_previews(arenas.size()): return
        print("QR_SKIRMISH_ROSTER arenas=", arenas.size(), " bots=", bots.size())
        next_skirmish_check.call_deferred()

func next_skirmish_check() -> void:
    if passed == 4:
        next_test()
        return
    var rule: int = [0, 1, 3, 4][passed]
    for i in arenas.size():
        if int(arenas[i].modes) & (1 << passed):
            var rules: String = [
                "0 10 5 0 0 0 0 2 2 0 3 0 1 2 0",
                "1 10 5 0 0 0 0 0 1 0 3 0",
                "3 10 5 0 0 1 2 0 3 0 3 1 1 2 2 2 4 1",
                "4 0 5 3 0 0 1 0 3 0 3 2 1 2 1 2 4 2"
            ][passed]
            play_skirmish("%d %s" % [i, rules])
            return
    fault("ROSTER_INVALID")

func play_skirmish(request: String) -> void:
    if active or retiring or connecting or reading_catalog or saving or not selecting_roster: return
    if not route_sound(): return
    var order := skirmish.rotation_order()
    if not order.is_empty() and (order.size() < 2 or request.get_slice(" ", 0) != str(order[0])):
        fault("SKIRMISH_INVALID")
        return
    rotation_next = -1 if order.is_empty() else order[1]
    rotation_start = 0
    match_request = request
    epoch = 0
    after_epoch = 0
    minimum_frame = 0
    ended = false
    skirmish.hide()
    menu.show_loading("Loading the skirmish…")
    menu.show()
    var reply := launch_match("MATCH " + request)
    if reply != "CHECKING":
        fault(reply)
        return
    connecting = true
    deadline = Time.get_ticks_msec() + 180000

# Only an accepted child can advance. The VM exit signal survives the
# transition through CONNECTING, a warmup restart alone has no such signal.
func poll_rotation() -> bool:
    if (rotation_next < 0 or rotation_start <= 0 or not selecting_roster
            or selected != "classic" or stage >= 0 or playing_demo or not active
            or not ready_for_play or not connecting or retiring or now_closing
            or saving or pause_requested or active.suspended or menu.visible):
        return false
    var reply := control("ROUND_STATUS")
    if reply == "PLAYING": return false
    var value := reply.trim_prefix("FINISHED ")
    var completed := value.to_int()
    if (completed < rotation_start or completed > 2147483647 or reply != "FINISHED " + str(completed)
            or rotation_next >= arenas.size() or match_request.find(" ") <= 0):
        fault("SKIRMISH_INVALID")
        return true
    start_next_arena(rotation_next, match_request.substr(match_request.find(" ")))
    return true

# Do not launch another child or show the next selection until both the
# match and its recording have retired. A pending result is saved separately.
func match_retired(status: String) -> bool:
    if now_closing: return false
    if status == "IDLE": return true
    fault("DEMO_WRITE" if status == "DEMO_WRITE" else "STOP_FAILED", true)
    return false

func start_next_arena(index: int, settings: String) -> void:
    # Each new map reuses the configured starting lineup and limits. Retire
    # the previous child and any local recording before accessing a new map.
    menu.show_loading("Next arena   /   " + str(arenas[index].title), false)
    menu.show()
    var stopped := await release_match()
    if not match_retired(stopped): return
    if not selecting_roster or not skirmish.select_rotated(index):
        fault("SKIRMISH_INVALID")
        return
    play_skirmish(str(index) + settings)

func request_catalog(graphics: String, folder := "", roster := false) -> void:
    if active or retiring or connecting or reading_catalog: return
    if roster or not menu.retry_catalog: clear_stage_retry()
    if not roster and pending_career >= 0:
        # Even the first catalog request can fail. Retry may restore the
        # launcher's selection only after the new catalog and slot agree.
        retry_stage = pending_career % 26
        retry_skill = floori(pending_career / 26.0) % 5 + 1
        retry_slot = player_slots.classic
        retry_key = OS.get_environment("QR_CAREER_KEY")
    selected = "classic"
    preset = graphics
    menu.show_home(selected, preset)
    campaign.clear_preview()
    skirmish.clear_preview()
    selecting_roster = roster
    skirmish.hide()
    match_request = ""
    menu.show_loading("Reading local arenas and bots…" if roster else "Reading the local campaign…")
    menu.show()
    campaign.hide()
    stage = -1
    records = []
    reading_catalog = true
    var reply := control(("ROSTER " if roster else "CATALOG ") + folder)
    if reply != "CHECKING":
        fault(reply)
        return
    deadline = Time.get_ticks_msec() + 180000

func poll_catalog() -> void:
    if Time.get_ticks_msec() > deadline:
        fault("TIMEOUT")
        return
    var reply := control("ROSTER_STATUS" if selecting_roster else "CATALOG_STATUS")
    if reply == "CHECKING": return
    if selecting_roster:
        read_roster(reply)
        return
    if not reply.begins_with("CATALOG "):
        fault(reply)
        return
    var items: Variant = JSON.parse_string(reply.substr(8))
    if not items is Array or items.size() != 26:
        fault("CATALOG_INVALID")
        return
    version_key = control("CATALOG_KEY")
    if menu.career_only and (version_key.length() != 64 or version_key != OS.get_environment("QR_CAREER_KEY")):
        fault("INPUT_CHANGED")
        return
    if test_first_tier:
        # Fixed, automated map check. No career, unlock, menu selection or result credit.
        if (version_key.length() != 64 or not items[1] is Dictionary or items[1].get("index") != 1
                or control("PLAYER Test Pilot") != "READY"
                or control(Preferences.request(Preferences.DEFAULTS)) != "READY"):
            fault("TIER_SETUP")
            return
        reading_catalog = false
        if not check_previews(items.size()): return
        stage = 1
        skill = 1
        player_name = "Test Pilot"
        if not route_sound(): return
        menu.show_loading("Checking the first Tier 1 arena…")
        var launched := launch_match("STAGE 1 1")
        if launched != "CHECKING":
            fault(launched)
            return
        connecting = true
        deadline = Time.get_ticks_msec() + 180000
        return
    if not prepare_player(): return
    if version_key.length() != 64 or profile.open_profile(save_folder, selected, player_slots[selected], version_key) != OK:
        fault("PROFILE_READ")
        return
    profile.settings.name = player_name
    profile.settings.preset = stored_graphics
    records = items
    for entry in records:
        for field in ["index", "timelimit", "fraglimit"]:
            entry[field] = int(entry[field])
        entry.opponents.make_read_only()
        entry.make_read_only()
    records.make_read_only()
    reading_catalog = false
    menu.hide()
    var next_stage := retry_stage
    var level := retry_skill
    var can_restore: bool = (next_stage >= 0 and next_stage < records.size() and retry_key == version_key
            and retry_slot == player_slots.classic and profile.is_unlocked(next_stage))
    if can_restore:
        campaign.show_catalog(records, profile, next_stage, level)
    else:
        campaign.resume_catalog(records, profile)
    campaign.faithful_fallback = retry_faithful
    clear_stage_retry()
    campaign.show()
    if pending_career >= 0:
        pending_career = -1
        # A backup can still unlock the requested arena despite missing results.
        # Leave its warning visible until the player explicitly chooses Play.
        if (can_restore and not profile.recovered and not now_closing and not retiring and not saving
                and profile.is_unlocked(next_stage)
                and profile.matches_career(save_folder, player_slots.classic, version_key)
                and control("CATALOG_KEY") == version_key):
            play_stage(next_stage, level)
        return
    if test_campaign:
        if not check_previews(records.size()): return
        print("QR_CAMPAIGN_CATALOG ", records.size())
        if test_path or not weapon_folder.is_empty():
            check_campaign_play.call_deferred()
        else:
            play_stage.call_deferred(0, 1 if quick_campaign else 5)

func clear_stage_retry() -> void:
    retry_faithful = false
    retry_stage = -1
    retry_skill = 1
    retry_slot = -1
    retry_key = ""

func show_stages(index: int, difficulty: int) -> void:
    menu.hide()
    campaign.show_catalog(records, profile, index, difficulty)
    campaign.show()

func drop_catalog() -> void:
    campaign.clear_preview()
    skirmish.clear_preview()
    if loaded: control("CLEAR_CATALOG")
    records = []
    arenas = []
    bots = []
    version_key = ""
    stage = -1
    match_request = ""

func home() -> void:
    demo_ids.clear()
    if testing:
        shutdown()
        return
    drop_catalog()
    controls.hide()
    close_console()
    calibration.hide()
    welcoming = false
    if sound.visible: close_sound()
    if video.visible or dlss_page.visible: close_video()
    setup.hide()
    players.hide()
    campaign.hide()
    skirmish.hide()
    selecting_roster = false
    menu.show_home(selected, preset)
    menu.show()

# Invoked synchronously by the catalog confirmation. Recheck the active
# catalog and career before committing a new generation in the open bank.
func reset_campaign() -> void:
    if (not campaign.visible or active or retiring or connecting or reading_catalog or saving
            or selecting_roster or now_closing or testing or checking_content or picker
            or selected != "classic" or records.size() != 26 or not loaded
            or not profile.matches_career(save_folder, player_slots.classic, version_key)
            or control("CATALOG_KEY") != version_key or profile.reset_career() != OK):
        campaign.show_reset_failure()
        return
    stage = -1
    skill = 1
    result.clear()
    campaign.resume_catalog(records, profile)

func play_stage(index: int, difficulty: int) -> void:
    if active or retiring or connecting or reading_catalog or saving or now_closing: return
    if index < 0 or index >= records.size() or not profile.is_unlocked(index) or difficulty not in range(1, 6):
        fault("STAGE_INVALID")
        return
    stage = index
    skill = difficulty
    if not campaign_identity.identity_is_current(save_folder, "classic", player_slots.classic):
        fault("PLAYER_CHANGED")
        return
    if not profile.career_is_current(save_folder, player_slots.classic, version_key):
        fault("CAREER_CHANGED")
        return
    if menu.career_only:
        var renderer: int = menu.PRESETS.find(preset)
        var slot := int(player_slots.classic)
        if renderer < 0 or slot < 0 or slot >= Slots.COUNT or control("CATALOG_KEY") != version_key:
            fault("STAGE_INVALID")
            return
        if host_spent or (preset == "path") != (OS.get_environment("QR_PATH_VIEW") == "1"):
            # Called only after FINALIZE, any pending profile write and STOP.
            # Keep the exclusive writer in the parent across the clean exit.
            var transition := index + 26 * (difficulty - 1 + 5 * (slot + 8 * (
                    int(video.reflex_requested) + 2 * renderer)))
            if video.raw_path: transition += CAREER_RAW
            if preset == "faithful" and preserve_path and stored_graphics == "path":
                transition |= CAREER_KEEP_PATH
            if not display_session.prepare_handoff():
                fault("DISPLAY_RESTORE")
                return
            now_closing = true
            get_tree().quit(CAREER_EXIT + transition)
            return
    if not route_sound(): return
    close_after_save = false
    result.clear()
    after_epoch = 0
    epoch = 0
    minimum_frame = 0
    ended = false
    campaign.hide()
    menu.show_loading("Loading " + str(records[stage].title) + "…")
    menu.show()
    if menu.career_only:
        host_spent = true
        print("QR_CAREER_STAGE ", stage, " skill=", skill, " reflex=", int(video.reflex_requested))
    var reply := launch_match("STAGE %d %d" % [stage, skill])
    if reply != "CHECKING":
        fault(reply)
        return
    connecting = true
    deadline = Time.get_ticks_msec() + 180000

func restart_stage() -> void:
    menu.show_loading("Restarting the match…", false)
    menu.show()
    var stopped := await release_match()
    if not match_retired(stopped): return
    if selecting_roster: play_skirmish(match_request)
    else: play_stage(stage, skill)

# FINALIZE atomically claims an unfinished session for abandonment. A previously
# published result takes priority over Restart, Leave, shutdown and child exit.
func result_pending(finish := false, closing := false) -> bool:
    if saving: return true
    if retiring or not ready_for_play or stage < 0: return false
    var reply := control("FINALIZE" if finish else "RESULT")
    if reply == "PLAYING": return false
    close_after_save = closing
    consume_result(reply)
    return true

func consume_result(reply: String) -> void:
    if not reply.begins_with("RESULT "):
        fault(reply)
        return
    var data: Variant = JSON.parse_string(reply.substr(7))
    if not data is Dictionary or data.index != stage or data.skill != skill:
        fault("RESULT_INVALID")
        return
    result = data
    if test_path:
        result.trace_verified = active.trace_verified()
        print("QR_DESKTOP_TRACE traced=", active.traced_frames, " fallback=", active.fallback_frames,
                " peak=", active.peak_fallback)
    for field in ["index", "skill", "rank", "score"]:
        result[field] = int(result[field])
    for row in result.board:
        for field in ["place", "score", "slot"]:
            row[field] = int(row[field])
    for i in result.awards.size():
        result.awards[i] = int(result.awards[i])
    saving = true
    menu.show_loading("Closing the match…" if quick_campaign else "Saving the result…", false)
    menu.show()
    # The result belongs to the player even if recording or shutdown failed.
    # Retain this outcome through any retries of the independent profile save.
    var stopped := await release_match()
    result.retirement = stopped if stopped in ["IDLE", "DEMO_WRITE"] else "STOP_FAILED"
    if quick_campaign:
        # A quick check must retire the match but never credit an early result.
        saving = false
        close_after_save = false
        fault("EARLY_RESULT" if stopped == "IDLE" else result.retirement, true)
        return
    save_result()

func save_result() -> void:
    if not saving or result.is_empty(): return
    var following := 1 if stage == 0 else 5 + 4 * floori((stage - 1) / 4.0)
    var was_open := profile.is_unlocked(following)
    var was_complete := profile.is_complete()
    var status := profile.record(stage, skill, result.rank, result.awards)
    var saved := status == OK
    result.save_error = status
    result.new_completion = saved and not was_complete and profile.is_complete()
    result.new_tier = 0
    if saved and not was_open and profile.is_unlocked(following):
        result.new_tier = 1 + floori((following - 1) / 4.0)
    saving = not saved
    menu.hide()
    campaign.show_result(result, profile, saved)
    campaign.show()
    if close_after_save:
        close_after_save = false
        if saved:
            shutdown()
            return
    if testing and result.get("retirement", "IDLE") != "IDLE":
        fault(result.retirement, true)
        return
    if test_campaign:
        if not saved or profile.open_profile(save_folder, selected, player_slots[selected], version_key) != OK or profile.best_rank(stage, skill) != result.rank:
            fault("SAVE_REPLAY")
            return
        if not result.get("activity", false):
            fault("INPUT_DELIVERY")
            return
        if profile.settings.name != "Test Pilot" or profile.medal_totals() != result.awards or profile.is_unlocked(1) != (result.rank == 1):
            fault("SAVE_REPLAY")
            return
        if test_path and (profile.settings.preset != "path" or not result.get("trace_verified", false)):
            fault("VIEW_TRACE_RESULT")
            return
        print("QR_CAMPAIGN_RESULT stage=", stage, " skill=", skill, " rank=", result.rank,
                " score=", result.score, " players=", result.board.size(), " saved=true",
                " respawn=", result.respawn, " unlocked=", profile.is_unlocked(1))
        passed += 1
        next_test.call_deferred()

func control(request: String) -> String:
    return ClassDB.class_call_static("ArenaTransport", "control", request)

func _ready() -> void:
    get_tree().auto_accept_quit = false
    menu.path_supported = preload("res://path_scene.gd").supported(RenderingServer.get_rendering_device())
    menu.preset_chosen.connect(func():
        preserve_path = false
        if selected == "classic" and reload_identity_slot == player_slots.classic:
            reload_identity_slot = -1)
    if ProjectSettings.get_setting("quadray/embedded_career", false):
        supported = ["classic"]
        menu.career_only = true
        menu.show_home("classic", preset)
    if ProjectSettings.get_setting("quadray/free_only", false):
        supported = ["free"]
        selected = "free"
        menu.free_only = true
        menu.show_home(selected, preset)
    add_child(menu)
    attach_content()
    add_child(setup)
    setup.hide()
    setup.back.connect(home)
    setup.apply.connect(apply_setup)
    setup.controls_requested.connect(show_controls)
    attach_calibration()
    attach_console()
    attach_video()
    attach_sound()
    add_child(controls)
    controls.hide()
    controls.back.connect(return_to_setup)
    controls.apply.connect(apply_controls)
    menu.setup_requested.connect(show_setup)
    add_child(players)
    players.hide()
    players.back.connect(home)
    players.choose.connect(choose_player)
    attach_appearance()
    menu.players_requested.connect(show_players)
    campaign.preview_source = arena_texture.bind(false)
    skirmish.preview_source = arena_texture.bind(true)
    add_child(campaign)
    campaign.hide()
    campaign.back.connect(home)
    campaign.play.connect(play_stage)
    campaign.retry_save.connect(save_result)
    campaign.exit_after_result.connect(shutdown)
    campaign.reset_requested.connect(reset_campaign)
    campaign.discard_and_quit.connect(func():
        if saving and not retiring:
            saving = false
            shutdown())
    add_child(skirmish)
    skirmish.hide()
    skirmish.back.connect(home)
    skirmish.play.connect(play_skirmish)
    skirmish.lan_check.connect(check_lan_files)
    attach_peer()
    menu.skirmish_requested.connect(func(graphics: String): request_catalog(graphics, "", true))
    menu.single_player.connect(request_catalog)
    menu.launch.connect(start)
    menu.retry_storage.connect(retry_startup)
    menu.demos_requested.connect(browse_demos)
    menu.demo_requested.connect(play_demo)
    menu.demo_back.connect(home)
    menu.record_requested.connect(request_record)
    menu.cancel_loading.connect(cancel_loading)
    menu.exit_game.connect(func(): request_action("quit", true))
    menu.resume.connect(resume_match)
    menu.match_controls_requested.connect(show_match_controls)
    menu.side_requested.connect(request_side)
    menu.order_requested.connect(request_order)
    menu.bot_add_requested.connect(request_bot_add)
    menu.bot_drop_requested.connect(request_bot_drop)
    menu.restart.connect(func(): request_action("restart", true))
    menu.leave.connect(func(): request_action("leave", true))
    menu.locate.connect(locate)
    var args := OS.get_cmdline_user_args()
    testing = args.size() == 2 and args[0] in ["--verify", "--match-test"]
    full_match = testing and args[0] == "--match-test"
    test_path = args.size() == 1 and args[0] in ["--path-quick", "--path-campaign"]
    test_first_tier = args == PackedStringArray(["--campaign-tier-quick"])
    test_campaign = test_first_tier or test_path or (args.size() == 1 and args[0] in ["--campaign-test", "--campaign-quick"])
    quick_campaign = test_campaign and args[0] in ["--campaign-quick", "--campaign-tier-quick", "--path-quick"]
    test_skirmish = args == PackedStringArray(["--skirmish-test"])
    testing = testing or test_campaign or test_skirmish
    state = OS.get_environment("QUADRAY_STATE")
    var startup := initialize_storage()
    if not loaded or control("WINDOW") != "READY":
        print("QR_DESKTOP_FAIL WINDOW_INIT")
        get_tree().quit(1)
        return
    finish_startup(startup, args)

# The window handshake and menu wiring run only once. A failed root
# validation must never enter a match or expose uninitialized save paths.
func retry_startup() -> void:
    if testing or now_closing or not loaded or not save_folder.is_empty(): return
    finish_startup(initialize_storage(), OS.get_cmdline_user_args())

func finish_startup(startup: String, args: PackedStringArray) -> void:
    if startup != "READY":
        if testing:
            fault(startup)
            return
        print("QR_DESKTOP_FAIL ", startup, " stage=storage")
        if args == PackedStringArray(["--menu-test"]):
            get_tree().quit(1)
            return
        menu.show_fault("STORAGE_INIT", "The save folder is unavailable. Check access to your private local folder and retry, or exit and choose another folder on launch.")
        return
    save_folder = state
    menu.show_home(selected, preset)
    if args == PackedStringArray(["--verify", "classic"]):
        # Keep the verified content record at ROOT. Only the test's key bank
        # lives in a new directory, never in the player's active profile.
        weapon_folder = state.path_join("check-keys-%d-%d" % [OS.get_process_id(), Time.get_ticks_usec()])
        if DirAccess.make_dir_absolute(weapon_folder) != OK:
            fault("STATE_WRITE")
            return
    if test_campaign or test_skirmish:
        expected_passes = 4 if test_skirmish else 1
        save_folder = state.path_join("check-%d-%d" % [OS.get_process_id(), Time.get_ticks_usec()])
        if "classic" not in supported or DirAccess.make_dir_absolute(save_folder) != OK:
            get_tree().quit(2)
            return
        if test_first_tier:
            request_catalog.call_deferred("faithful")
            return
        player_slots.classic = 3
        # The single Training check owns a fresh Test Pilot slot. Path checks restart.
        if args == PackedStringArray(["--campaign-quick"]):
            weapon_folder = save_folder
        if test_path and not menu.path_supported:
            fault("VIEW_UNSUPPORTED")
            return
        if Slots.choose(save_folder, "classic", 3, "Test Pilot", "faithful", supported) != OK:
            fault("STATE_WRITE")
            return
        if test_skirmish:
            if options.open_setup(save_folder, "classic", 3) != OK:
                fault("PROFILE_READ")
                return
            options.settings.fov = 103
            options.settings.volume = 7
            if options.save() != OK or bindings.open_bindings(save_folder, "classic", 3) != OK:
                fault("STATE_WRITE")
                return
            bindings.settings["keys"][1] = -MOUSE_BUTTON_XBUTTON1
            bindings.settings["keys"][14] = KEY_J
            if bindings.save() != OK:
                fault("STATE_WRITE")
                return
        if test_path:
            check_path_choice.call_deferred()
        else:
            request_catalog.call_deferred("faithful", "", test_skirmish)
        return
    if not testing:
        if args.is_empty() or args == PackedStringArray(["--safe-video"]):
            display_session.platform.transport = control
            display_session.open(state, not args.is_empty(), Time.get_ticks_msec())
        open_startup(args)
    if testing:
        for mode in args[1].split(","):
            if mode not in supported:
                get_tree().quit(2)
                return
            queue.append(mode)
        expected_passes = queue.size()
    print("QR_DESKTOP_MENU ", OS.has_feature("template"))
    if args == PackedStringArray(["--menu-test"]):
        await RenderingServer.frame_post_draw
        get_tree().quit(0)
    elif testing:
        next_test.call_deferred()

# Desktop campaign checks use only this process's viewport and disposable slot.
# Exercise pointer hit testing at the current display size through the normal UI.
func check_click(panel: Variant, action: String) -> void:
    if (not test_path and weapon_folder.is_empty()) or not panel.is_visible_in_tree() or action not in panel._actions: return
    var centre: Vector2 = panel._bounds[action].get_center()
    var point: Vector2 = panel.get_global_transform_with_canvas() * (panel._origin() + centre * panel._zoom())
    for down: bool in [true, false]:
        var event := InputEventMouseButton.new()
        event.position = point
        event.global_position = point
        event.button_index = MOUSE_BUTTON_LEFT
        event.button_mask = MOUSE_BUTTON_MASK_LEFT if down else 0
        event.pressed = down
        get_viewport().push_input(event, true)

func check_path_choice() -> void:
    menu.show_home("classic", "faithful")
    menu.show()
    await RenderingServer.frame_post_draw
    if now_closing or retiring: return
    check_click(menu, "path")
    check_click(menu, "campaign")
    if preset != "path" or not reading_catalog:
        fault("VIEW_MENU")
        return
    print("QR_PATH_MENU_OK")

func check_campaign_play() -> void:
    await RenderingServer.frame_post_draw
    if now_closing or retiring: return
    var level := 1 if quick_campaign else 5
    check_click(campaign, "skill%d" % level)
    check_click(campaign, "play")
    if stage != 0 or skill != level or not connecting:
        fault("VIEW_CAMPAIGN")
        return
    print("QR_PATH_PLAY_OK" if test_path else "QR_WEAPON_TRAINING_OK")

func _notification(what: int) -> void:
    if what in [NOTIFICATION_APPLICATION_FOCUS_IN, NOTIFICATION_APPLICATION_FOCUS_OUT]:
        display_session.focus_changed(what == NOTIFICATION_APPLICATION_FOCUS_IN, Time.get_ticks_msec())
    if what == NOTIFICATION_WM_CLOSE_REQUEST:
        request_action("quit")

func initialize_storage() -> String:
    if state.is_empty(): return "ROOT_UNSAFE"
    if not loaded:
        if not ClassDB.class_exists("ArenaTransport"):
            GDExtensionManager.load_extension("res://native.gdextension")
        loaded = ClassDB.class_exists("ArenaTransport")
    if not loaded: return "EXTENSION"
    return control("ROOT " + state)

func open_startup(args: PackedStringArray) -> void:
    var returning := restore_selection()
    if testing: return
    if not args.is_empty() and not (menu.career_only and args == PackedStringArray(["--safe-video"])): return
    if menu.career_only:
        # A fresh process rechecks the actual catalog, slot and unlocks.
        # Never resume from disk, including after a crash or a manual launch.
        var encoded := OS.get_environment("QR_CAREER_NEXT")
        if encoded.is_empty(): return
        if not encoded.is_valid_int(): return
        var request := encoded.to_int() & ~CAREER_KEEP_PATH
        if request < 0 or request >= 2 * CAREER_RAW: return
        var transition := request % CAREER_RAW
        var renderer := floori(transition / 2080.0)
        var keep_path := (encoded.to_int() & CAREER_KEEP_PATH) != 0
        if keep_path and renderer != 0: return
        # A validated handoff supersedes the initial Home fallback. Explicit
        # renderer choices still apply when this device cannot trace paths.
        var unavailable := renderer == 3 and not menu.path_supported
        preserve_path = keep_path or unavailable
        player_slots.classic = floori(transition / 130.0) % Slots.COUNT
        video.reflex_requested = (floori(transition / 1040.0) % 2) != 0
        video.raw_path = request >= CAREER_RAW
        pending_career = transition
        if unavailable:
            # Seed the protected retry selection, but never start a match
            # on a different renderer without the player's confirmation.
            request_catalog("faithful")
            pending_career = -1
            if reading_catalog: retry_faithful = true
        else:
            request_catalog(menu.PRESETS[renderer])
        return
    if Slots.is_fresh(state, supported):
        show_content(selected, preset, true)
    elif returning:
        show_content(selected, preset)
        content_auto = true
        check_content(selected)

# Content v1. Only the owner thread changes the active mode. A check
# never saves a path or starts a match. Native code owns the private draft.
func attach_content() -> void:
    add_child(content)
    content.hide()
    menu.content_requested.connect(show_content)
    content.back.connect(close_content)
    content.check.connect(check_content)
    content.browse.connect(browse_content)
    content.cancel_check.connect(cancel_content)
    content.proceed.connect(use_content)

func show_content(mode: String, graphics: String, first_run := false) -> void:
    if active or retiring or connecting or reading_catalog or saving or testing or picker: return
    if mode not in supported or content.visible: return
    selected = mode
    preset = graphics
    content_mode = mode
    content_first = first_run
    content_auto = false
    menu.hide()
    content.show()
    content.show_content(mode, supported, first_run, "choose", "")

func close_content() -> void:
    if not content.visible or checking_content or picker: return
    control("CONTENT_DISCARD")
    content.hide()
    content_auto = false
    home()

func content_failure(code: String) -> void:
    checking_content = false
    content_auto = false
    var explanation := "Could not check the local files. Check your installation and try again."
    var diagnostic := "CONTENT_FAILED"
    match code:
        "INPUT_MISSING":
            explanation = "No saved installation. Choose the folder containing baseq3 or select Free."
        "INPUT_LAYOUT":
            explanation = "The package layout or contents are unsupported. Choose an unmodified installation."
        "INPUT_CHANGED":
            explanation = "Local files changed. Check the original installation before choosing it again."
        "INPUT_RECORD":
            explanation = "The saved installation record is unreadable. Choose the installation again."
        "INPUT_PATH", "ARGUMENT":
            explanation = "This path is unsupported. Choose a shorter local folder."
        "ROOT_UNSAFE", "INPUT_OVERLAP", "FILE_UNSAFE":
            explanation = "Use separate private local folders without links, source control or synchronization."
        "BUILD_VERSION", "FILE_HASH", "RUNTIME_INVALID":
            explanation = "Game components are missing, inaccessible or changed. Restore a clean copy of the player."
        "TIMEOUT":
            explanation = "Checking timed out. Check your storage and try again."
    if code in ["INPUT_MISSING", "INPUT_LAYOUT", "INPUT_CHANGED", "INPUT_RECORD", "INPUT_PATH",
            "ARGUMENT", "ROOT_UNSAFE", "INPUT_OVERLAP", "FILE_UNSAFE", "BUILD_VERSION",
            "FILE_HASH", "FILE_READ", "RUNTIME_INVALID", "TIMEOUT"]:
        diagnostic = code
    print("QR_CONTENT_FAIL ", diagnostic, " stage=preflight")
    content.show_content(content_mode, supported, content_first, "error", explanation)

func check_content(mode: String, folder := "") -> void:
    if not content.visible or checking_content or mode not in supported or picker or now_closing: return
    content_mode = mode
    if save_folder.is_empty() or save_folder != state or initialize_storage() != "READY":
        content_failure("ROOT_UNSAFE")
        return
    var reply := control("CONTENT %d " % (MODES.find(mode) + 1) + folder)
    if reply != "CHECKING":
        content_failure(reply)
        return
    checking_content = true
    stopping_content = false
    content_timeout = false
    deadline = Time.get_ticks_msec() + 180000
    content.show_content(mode, supported, content_first, "checking", "Checking the runtime and local content…")

func cancel_content() -> void:
    if not checking_content or stopping_content: return
    stopping_content = true
    content_auto = false
    content.show_content(content_mode, supported, content_first, "stopping", "Stopping the check…")

func poll_content() -> void:
    if not checking_content or now_closing: return
    if not stopping_content and Time.get_ticks_msec() >= deadline:
        content_timeout = true
        cancel_content()
    if stopping_content:
        var status := control("STOP")
        if status == "STOPPING": return
        checking_content = false
        stopping_content = false
        if status != "IDLE" or content_timeout:
            content_failure("TIMEOUT" if content_timeout else status)
        else:
            content.show_content(content_mode, supported, content_first, "choose", "Check cancelled.")
        return
    var reply := control("CONTENT_STATUS")
    if reply == "CHECKING": return
    checking_content = false
    if reply != "VERIFIED %d" % (MODES.find(content_mode) + 1):
        content_failure(reply)
        return
    if content_auto:
        use_content(content_mode)
    else:
        var note := "Files verified. A new folder is saved only after a successful match launch."
        if content_mode == "free": note = "Free is ready. No other installation is required."
        content.show_content(content_mode, supported, content_first, "verified", note)

func use_content(mode: String) -> void:
    if not content.visible or checking_content or picker or mode != content_mode or now_closing: return
    var reply := control("CONTENT_USE %d" % (MODES.find(mode) + 1))
    if reply != "READY":
        content_failure(reply)
        return
    selected = mode
    content.hide()
    content_auto = false
    menu.show_home(selected, preset)
    if content_first:
        show_setup(selected, preset)
        show_calibration(true)
    else:
        menu.show()

func browse_content(mode: String) -> void:
    if not content.visible or checking_content or mode not in supported or mode == "free" or picker: return
    content_auto = false
    content_mode = mode
    control("CONTENT_DISCARD")
    pick_installation(mode, true)

func restore_selection() -> bool:
    for mode in supported:
        var saved := Slots.latest(state, [mode])
        if not saved.is_empty():
            player_slots[mode] = saved.slot
            menu.player_labels[mode] = saved.name
    var latest := Slots.latest(state, supported)
    if not latest.is_empty():
        selected = latest.mode
        preset = latest.preset
    preserve_path = not menu.path_supported
    menu.show_home(selected, preset)
    preset = menu._preset
    return not latest.is_empty()

# Appearance v2. Keep the player name draft while a read-only worker
# validates the Classic installation. Only this thread can save a selection.
func attach_appearance() -> void:
    add_child(appearance)
    appearance.hide()
    appearance.back.connect(close_appearance)
    appearance.apply.connect(apply_appearance)
    appearance.portrait_source = portrait_texture
    appearance.pose_source = pose_bytes
    players.appearance_requested.connect(request_appearance)

func pose_bytes(index: int, part: int) -> PackedByteArray:
    if (not loaded or selected != "classic" or active or loading_looks or not appearance.visible
            or index < 0 or index >= choices.size() or part < 0 or part > 135):
        return PackedByteArray()
    var data: Variant = ClassDB.class_call_static("ArenaTransport", "preview", PackedByteArray(), 3 + part, index)
    return data if data is PackedByteArray else PackedByteArray()

func portrait_texture(index: int) -> Texture2D:
    if not loaded or selected != "classic" or active or loading_looks or index < 0 or index >= choices.size():
        return null
    var data: Variant = ClassDB.class_call_static("ArenaTransport", "preview", PackedByteArray(), 2, index)
    if not data is PackedByteArray: return null
    var image := Preview.decode(data)
    return ImageTexture.create_from_image(image) if image != null else null

func request_appearance(slot: int) -> void:
    if (not players.visible or selected != "classic" or slot not in range(8) or testing
            or active or retiring or connecting or reading_catalog or loading_looks or now_closing): return
    if (save_folder != state or initialize_storage() != "READY"
            or look_bank.open_appearance(save_folder, slot) != OK):
        players.show_error("Cannot read this slot’s appearance. Restore the save or use another slot.")
        return
    if control("APPEARANCES") != "CHECKING":
        players.show_error("Could not start the model check. Return to Content and check Classic.")
        return
    look_slot = slot
    loading_looks = true
    deadline = Time.get_ticks_msec() + 180000
    players.hide()
    menu.show_loading("Reading Classic models and skins…")
    menu.show()

func cancel_loading() -> void:
    pending_career = -1
    if checking_lan:
        menu.show_loading("Closing the local file check…", false)
        await release_match()
        if not now_closing: finish_lan_check("CANCELLED")
        return
    if playing_demo:
        finish_demo()
        return
    if listing_demos:
        listing_demos = false
        await release_match()
        if not now_closing: home()
        return
    if not loading_looks:
        leave()
        return
    stop_appearance("")

func stop_appearance(message: String) -> void:
    if retiring: return
    loading_looks = false
    menu.show_loading("Closing the model list…", false)
    await release_match()
    if not now_closing: close_appearance(message)

func poll_appearance() -> void:
    if Time.get_ticks_msec() > deadline:
        stop_appearance("Checking models took too long. Check your storage and try again.")
        return
    var reply := control("APPEARANCE_STATUS")
    if reply == "CHECKING": return
    loading_looks = false
    if reply != "APPEARANCES" and (not reply.begins_with("APPEARANCES ") or reply.length() > 12555):
        close_appearance("No verified models. Open Content and check your Classic installation.")
        return
    var list := PackedStringArray() if reply == "APPEARANCES" else reply.substr(12).split(" ")
    if list.size() > 256:
        close_appearance("Could not verify the Classic model list.")
        return
    for item in list:
        if item.is_empty() or not look_bank._valid_appearance({"choice": item}) or item in choices:
            close_appearance("Could not verify the Classic model list.")
            return
        choices.append(item)
    menu.hide()
    appearance.show()
    appearance.show_choices(look_slot, choices, look_bank.settings.choice)
    if look_bank.recovered:
        appearance.show_error("Recovered an earlier appearance. Apply to save a new copy.")

func apply_appearance(index: int) -> void:
    if (not appearance.visible or selected != "classic" or look_slot < 0 or now_closing
            or index < -1 or index >= choices.size() or loading_looks or retiring): return
    if save_folder != state or initialize_storage() != "READY":
        appearance.show_error("This save folder is no longer available. Reopen the game.")
        return
    look_bank.settings.choice = "" if index == -1 else choices[index]
    if look_bank.save() != OK:
        appearance.show_error("Could not save this appearance. Check the folder and reopen the model list.")
        return
    players.appearance_saved(look_slot)
    close_appearance("Appearance saved for this slot. Changes take effect next match.")

func close_appearance(message := "") -> void:
    appearance.hide()
    appearance.clear_choices()
    choices.clear()
    look_slot = -1
    control("CLEAR_APPEARANCES")
    menu.hide()
    players.show()
    players.show_error(message)

func show_players(mode: String, graphics: String) -> void:
    if active or retiring or connecting or reading_catalog or saving or mode not in supported: return
    selected = mode
    preset = graphics
    if save_folder.is_empty() or save_folder != state or initialize_storage() != "READY":
        fault("ROOT_UNSAFE")
        return
    menu.hide()
    players.show()
    players.show_players(mode, player_slots[mode], Slots.entries(save_folder, mode))

func choose_player(slot: int, label: String) -> void:
    if not players.visible or testing or active or retiring or connecting or reading_catalog: return
    if save_folder.is_empty() or save_folder != state or initialize_storage() != "READY":
        players.show_error("This save folder is no longer available. Reopen the game with a private folder.")
        return
    var target := Profile.new()
    if (target.open_profile(save_folder, selected, slot) != OK
            or Slots.choose(save_folder, selected, slot, label,
                preference_for_match(target.settings.preset), supported) != OK):
        players.show_error("Could not save this player. Check the name, free space and folder permissions.")
        return
    player_slots[selected] = slot
    menu.player_labels[selected] = label
    home()

# Local console v1. The panel borrows no engine or storage handles. Only
# returning a validated draft to the original Setup page can change it.
func attach_console() -> void:
    add_child(command_panel)
    command_panel.hide()
    command_panel.back.connect(return_from_console)
    command_panel.accept.connect(return_from_console)
    setup.console_requested.connect(show_console)

func show_console() -> void:
    if (not setup.visible or active or connecting or retiring or testing or saving or reading_catalog
            or selected not in supported or "console" not in setup._actions): return
    var values := setup.calibration_draft()
    if not Preferences.valid(values): return
    var keys := []
    console_mode = selected
    console_slot = player_slots[selected]
    console_root = save_folder
    var bank := Profile.new()
    console_keys = null
    if (not save_folder.is_empty() and save_folder == state and initialize_storage() == "READY"
            and bank.open_bindings(save_folder, selected, console_slot) == OK):
        keys = bank.settings["keys"].duplicate()
        console_keys = bank
    setup.hide()
    command_panel.show_console(selected, values, keys, console_configs, save_console_keys,
            console_keys != null and console_keys.recovered)
    command_panel.show()

func same_console_owner() -> bool:
    return (console_mode == selected and console_slot == player_slots.get(selected, -1)
            and save_folder == console_root and save_folder == state)

# Keep the original generation for each bank until close. A stale
# console must never write through a newly selected player's handle.
func console_storage_ready() -> bool:
    return (command_panel.visible and same_console_owner() and not active and not connecting
            and not retiring and not testing and not saving and not reading_catalog and not now_closing
            and not save_folder.is_empty() and initialize_storage() == "READY")

func save_console_keys(keys: Array) -> bool:
    if console_keys == null or not Bindings.valid(keys) or not console_storage_ready():
        return false
    var previous := console_keys.settings
    console_keys.settings = {"keys": keys.duplicate()}
    if console_keys.save() == OK: return true
    console_keys.settings = previous
    return false

func console_configs() -> RefCounted:
    if not console_storage_ready(): return null
    if console_bank == null:
        var bank := Profile.new()
        if bank.open_configs(console_root, console_mode, console_slot) != OK: return null
        console_bank = bank
    return console_bank

func close_console() -> void:
    command_panel.hide()
    console_bank = null
    console_keys = null
    console_mode = ""
    console_slot = -1
    console_root = ""

func return_from_console(values: Dictionary = {}) -> void:
    if not command_panel.visible: return
    var same := same_console_owner()
    close_console()
    if active or connecting or retiring or testing or saving or reading_catalog or now_closing: return
    if not same:
        home()
        return
    if not values.is_empty(): setup.accept_console(values)
    setup.show()

func show_setup(mode: String, graphics: String) -> void:
    if active or retiring or connecting or reading_catalog or saving or testing or mode not in supported: return
    selected = mode
    preset = graphics
    menu.hide()
    setup.show()
    setup.show_setup(mode, "", {})
    if save_folder.is_empty() or save_folder != state or initialize_storage() != "READY":
        setup.show_error("This save folder is unavailable. Reopen the game with a private folder.")
        return
    var slot: int = player_slots[mode]
    var prefs := preload("res://profile.gd").new()
    if prefs.open_profile(save_folder, mode, slot) != OK:
        setup.show_error("Could not read this player. Choose another slot or restore your backup.")
        return
    if options.open_setup(save_folder, mode, slot) != OK:
        setup.allow_controls()
        setup.show_error("Unreadable settings. Matches use defaults. Restore a backup or choose another slot.")
        return
    setup.show_setup(mode, prefs.settings.name, options.settings)
    if options.recovered:
        setup.show_error("Recovered earlier settings. Apply to save a new copy.")

func apply_setup(values: Dictionary) -> void:
    if not setup.visible or active or retiring or connecting or reading_catalog or testing: return
    if save_folder.is_empty() or save_folder != state or initialize_storage() != "READY":
        setup.show_error("This save folder is no longer available. Reopen the game with a private folder.")
        return
    if not Preferences.valid(values) or control(Preferences.request(values)) != "READY":
        setup.show_error("Check the setting values and try again.")
        return
    options.settings = values.duplicate()
    if options.save() != OK:
        setup.show_error("Could not save your settings. Check the folder and free space, then retry.")
        return
    home()

# Audio v1. A page owns its private draft. Only an explicit test starts
# the short stereo cue. The engine keeps ownership of the gameplay mixer.
func attach_sound() -> void:
    add_child(sound)
    sound.hide()
    setup.audio_requested.connect(show_sound)
    sound.back.connect(finish_audio_review)
    sound.refresh.connect(refresh_sound)
    sound.test.connect(test_sound)
    sound.apply.connect(apply_sound)
    get_window().focus_exited.connect(stop_sound)

func show_sound(first_run := false) -> void:
    if not setup.visible or active or retiring or connecting or reading_catalog or testing: return
    var draft := setup.calibration_draft()
    if not Preferences.valid(draft):
        if not draft.is_empty() or "audio" not in setup._actions: return
        draft = Preferences.DEFAULTS.duplicate()
    audio_effects = draft.volume
    audio_welcome = first_run
    setup.hide()
    sound.show()
    if (save_folder.is_empty() or save_folder != state or initialize_storage() != "READY"
            or audio_bank.open_audio(state) != OK):
        sound.show_sound({}, [], audio_effects, first_run)
        sound.show_message("Audio settings unreadable. Restore a backup before saving. Matches will be muted.")
        return
    list_sound(audio_bank.settings)
    if audio_bank.recovered:
        sound.show_message("Recovered earlier audio settings. Check the output before applying.")

func list_sound(values: Dictionary) -> void:
    var devices := []
    var reply := control("SOUND_LIST")
    var rows := reply.split("\n")
    if rows[0] == "DEVICES":
        for i in range(1, rows.size()):
            var row := rows[i]
            if row.length() > 65 and row[64] == " ":
                devices.append({"key": row.left(64), "label": row.substr(65)})
    sound.show_sound(values, devices, audio_effects, audio_welcome)
    if devices.is_empty():
        sound.show_message("No outputs listed. Check your sound device, then refresh or try System default.")

func refresh_sound() -> void:
    if not sound.visible: return
    stop_sound()
    list_sound(sound.draft())

# Advance only on a deliberate skip or successful save. Shutdown and
# home transitions close the panel directly without starting another step.
func finish_audio_review() -> void:
    if not sound.visible: return
    var first_run := audio_welcome
    close_sound()
    if first_run: show_video(true)

func close_sound() -> void:
    if not sound.visible: return
    audio_welcome = false
    stop_sound()
    sound.hide()
    sound.show_sound({}, [], 0, false)
    setup.show()

func stop_sound() -> void:
    if audio_trial.is_empty(): return
    audio_trial = {}
    control("SOUND_STOP")
    sound.silence()

func sound_token(values: Dictionary) -> String:
    return "-" if values.device.is_empty() else values.device

func sound_level(effects: int, master: int) -> int:
    if effects == 0 or master == 0: return 0
    return maxi(1, roundi(effects * master / 100.0))

func test_sound(values: Dictionary) -> void:
    if not sound.visible or values != sound.draft() or not audio_trial.is_empty(): return
    var level := sound_level(audio_effects, values.master)
    if level <= 0 or not get_window().has_focus():
        sound.silence()
        sound.show_message("Focus the game and turn up both levels to test.")
        return
    var reply := control("SOUND_TEST %d %s" % [level, sound_token(values)])
    if reply == "PLAYING":
        audio_trial = values.duplicate()
    else:
        sound.silence()
        sound.show_message("Could not start playback. Check the device or refresh the list.")

func update_sound() -> void:
    if audio_trial.is_empty(): return
    if not sound.visible or audio_trial != sound.draft():
        stop_sound()
        return
    var reply := control("SOUND_POLL")
    if reply == "PLAYING": return
    audio_trial = {}
    sound.silence()
    if reply != "IDLE": sound.show_message("Playback stopped. Check the output and retry.")

func apply_sound(values: Dictionary) -> void:
    if not sound.visible or values != sound.draft(): return
    stop_sound()
    if save_folder.is_empty() or save_folder != state or initialize_storage() != "READY":
        sound.show_message("This save folder is no longer available. Reopen with a private folder.")
        return
    if control("SOUND_OUTPUT " + sound_token(values)) != "READY":
        sound.show_message("That output is unavailable. Refresh the list or select System default.")
        return
    audio_bank.settings = values.duplicate()
    if audio_bank.save() != OK:
        sound.show_message("Could not save audio. Check the folder or reopen to load newer settings.")
        return
    finish_audio_review()

# Only copy a validated device into the child at match launch. Recheck a
# named output after arena browsing, since a headset can disappear meanwhile.
func route_sound() -> bool:
    if testing or match_output == "-": return true
    if control("SOUND_OUTPUT " + match_output) == "READY": return true
    fault("SOUND_DEVICE")
    return false

func attach_video() -> void:
    add_child(video)
    video.hide()
    setup.video_requested.connect(show_video)
    video.back.connect(close_video)
    add_child(dlss_page)
    dlss_page.hide()
    video.dlss_requested.connect(save_graphics)
    video.preview.connect(preview_video)
    video.keep.connect(keep_video)
    video.revert.connect(revert_video)
    get_window().focus_exited.connect(video_lost_focus)

# Main thread. No support is inferred from the GPU name or a saved letter.
func dlss_context() -> Dictionary:
    var context := {"gpu": RenderingServer.get_video_adapter_name()}
    if reconstruction_snapshot.is_valid():
        var snapshot: Variant = reconstruction_snapshot.call()
        if snapshot is Dictionary: context.merge(snapshot.duplicate(true))
    return context

func load_graphics() -> void:
    dlss_root = save_folder
    dlss_bank = Profile.new()
    dlss_writable = (not dlss_root.is_empty() and dlss_root == state
            and initialize_storage() == "READY" and dlss_bank.open_dlss(dlss_root) == OK)
    var values := dlss_bank.settings if dlss_writable else Profile.DLSS_DEFAULTS
    dlss_page.show_dlss(dlss_page.upgrade(values), dlss_context(), ModelPolicy.evaluate, "", dlss_writable)
    video.graphics = dlss_page
    video.remember_rr = false
    video.raster_supported = selected == "classic" and raster_provider_factory.is_valid()
    video.reflex_available = selected == "classic" and ProjectSettings.get_setting("quadray/latency_session", false)
    video.renderer_choice = preset
    video.path_supported = menu.path_supported

func save_graphics() -> void:
    if not video.visible or not display_session.trial.is_empty(): return
    var values := video.graphics_to_save()
    if (dlss_writable and not active and not connecting and not retiring
            and dlss_root == state and dlss_root == save_folder and Profile.valid_dlss(values)
            and initialize_storage() == "READY"):
        var previous := dlss_bank.settings
        dlss_bank.settings = values.duplicate()
        if dlss_bank.save() == OK:
            dlss_page._saved = values.duplicate()
            # Home can change the session preset before Video opens. Compare
            # with the player's saved choice, preserving automatic fallback.
            var changed_in_video := preset != video.renderer_choice
            var player := Profile.new()
            var session_only := (player.open_profile(save_folder, selected, player_slots[selected]) != OK
                    or player.recovered or player._current.is_empty())
            if not session_only:
                var choice := video.renderer_choice if changed_in_video else preference_for_match(player.settings.preset)
                if choice != player.settings.preset:
                    player.settings.preset = choice
                    if player.save() != OK:
                        video.resume_display("Graphics saved. Could not save the renderer in this profile.")
                        return
            if changed_in_video:
                preset = video.renderer_choice
                menu._preset = preset
                preserve_path = false
            if session_only and (changed_in_video or preset != player.settings.preset):
                video.resume_display("Graphics saved. Renderer selection applies to this session.")
                return
            video.resume_display("Graphics saved. DLSS unavailable for this selection." if
                    dlss_page._draft.mode != "off" and not dlss_page._available() else "Graphics saved for the next match.")
            return
        dlss_bank.settings = previous
    video.resume_display("Could not save graphics. Reopen Video to check the save folder.")

func show_video(first_run := false) -> void:
    if not setup.visible or active or retiring or connecting or reading_catalog or testing: return
    video_welcome = first_run
    load_graphics()
    setup.hide()
    video.show()
    refresh_video()

func refresh_video() -> void:
    video_focus_lost = false
    video_screens = display_session.platform.screens().duplicate(true)
    var draft := display_session.current if display_session.available() else {}
    video.show_video(draft, video_screens, display_session.message, video_welcome)

func preview_video(values: Dictionary) -> void:
    if not video.visible or active or connecting or not display_session.trial.is_empty(): return
    var now := Time.get_ticks_msec()
    if video_screens != display_session.platform.screens():
        display_session.message = "Available displays changed. Review your selection."
        refresh_video()
        return
    display_session.begin(values, now)
    if display_session.trial.is_empty():
        refresh_video()
    else:
        video.show_confirmation_page(display_session.seconds(now))

func video_lost_focus() -> void:
    # Window changes may dispatch focus notifications inside the backend.
    # Roll back on the next host tick and never save after a focus loss.
    if not display_session.trial.is_empty(): video_focus_lost = true

func keep_video() -> void:
    if not video.visible or display_session.trial.is_empty(): return
    var now := Time.get_ticks_msec()
    if video_focus_lost:
        display_session.cancel(now)
    elif save_folder.is_empty() or save_folder != state or initialize_storage() != "READY":
        display_session.cancel(now, "Save folder unavailable. Changes reverted.")
    else:
        display_session.keep(Time.get_ticks_msec())
    refresh_video()

func revert_video() -> void:
    if not video.visible: return
    display_session.cancel(Time.get_ticks_msec())
    refresh_video()

func close_video() -> void:
    if not video.visible: return
    if menu.career_only: print("QR_CAREER_VIDEO reflex=", int(video.reflex_requested))
    display_session.cancel(Time.get_ticks_msec())
    video_focus_lost = false
    video_welcome = false
    video.graphics = null
    dlss_root = ""
    dlss_writable = false
    video.hide()
    setup.show()

func update_video() -> void:
    if video_focus_lost and not display_session.trial.is_empty():
        revert_video()
        return
    var now := Time.get_ticks_msec()
    if display_session.poll(now):
        if video.visible:
            dlss_page.refresh_context(dlss_context())
            refresh_video()
    elif video.visible and not display_session.trial.is_empty():
        video.countdown(display_session.seconds(now))

func attach_calibration() -> void:
    add_child(calibration)
    calibration.hide()
    setup.calibration_requested.connect(show_calibration)
    calibration.back.connect(cancel_calibration)
    calibration.accept.connect(review_calibration)

# Use the same physical bindings as play. Never replace a damaged bank during
# the exercise. Setup and its unsaved draft stay alive underneath the panel.
func show_calibration(welcome := false) -> void:
    if not setup.visible or active or retiring or connecting or reading_catalog or testing: return
    var draft := setup.calibration_draft()
    if not Preferences.valid(draft): return
    if (save_folder.is_empty() or save_folder != state or initialize_storage() != "READY"
            or bindings.open_bindings(save_folder, selected, player_slots[selected]) != OK):
        setup.show_error("Cannot read controls. Check the save folder or choose another slot.")
        return
    welcoming = welcome
    setup.hide()
    calibration.show()
    calibration.show_calibration(selected, draft, bindings.settings["keys"].duplicate(), welcome)

func cancel_calibration() -> void:
    if not calibration.visible: return
    calibration.hide()
    if welcoming: home()
    else: setup.show()

func review_calibration(values: Dictionary) -> void:
    if not calibration.visible: return
    calibration.hide()
    var first_run := welcoming
    welcoming = false
    setup.accept_calibration(values)
    setup.show()
    if first_run: show_sound(true)

func show_controls() -> void:
    if not setup.visible or active or retiring or connecting or reading_catalog or testing: return
    setup.hide()
    controls.show()
    var label: String = menu.player_labels.get(selected, "Player")
    if (save_folder.is_empty() or save_folder != state or initialize_storage() != "READY"
            or bindings.open_bindings(save_folder, selected, player_slots[selected]) != OK):
        controls.show_controls(selected, label, [])
        controls.show_error("Cannot read controls. Matches use defaults. Check your save folder or choose another slot.")
        return
    controls.show_controls(selected, label, bindings.settings["keys"].duplicate())
    if bindings.recovered:
        controls.show_error("Recovered earlier controls. Apply to save a new copy.")

# Match controls v1. The input router was released on Escape. Only a
# confirmed hold for this player and map can publish a replacement.
func show_match_controls() -> void:
    if (not active or not active.suspended or not ready_for_play or not connecting or retiring
            or not menu.visible or menu.is_confirming() or menu.is_ordering() or menu.is_managing_bots()
            or controls.visible or (testing and weapon_folder.is_empty())
            or not pause_requested or epoch <= 0 or active.camera_epoch != epoch
            or not control("PAUSE_STATUS").begins_with("PAUSED ") or result_pending()): return
    editing_epoch = epoch
    editing_slot = player_slots[selected]
    editing_mode = selected
    menu.hide()
    controls.show()
    var access := match_storage()
    if access in ["BUSY", "ENGINE_EXIT"]:
        return_to_setup()
        return
    var bank := weapon_folder if testing else state
    if access != "READY" or bindings.open_bindings(bank, selected, editing_slot) != OK:
        controls.show_controls(selected, player_name, [], true)
        controls.show_error("Cannot read controls. Cancel to keep playing with your current bindings.")
        return
    controls.show_controls(selected, player_name, match_keys, true)
    if bindings.recovered:
        controls.show_error("Recovered earlier controls. Apply to save a new copy.")

func match_storage() -> String:
    if (not active or not active.suspended or not ready_for_play or not pause_requested
            or editing_epoch != epoch or active.camera_epoch != epoch or editing_mode != selected
            or editing_slot != player_slots[selected] or saving or not connecting):
        return "BUSY"
    # Validate the native root and held epoch even when Training uses its own key bank.
    var training_bank := (testing and quick_campaign and not test_path and selected == "classic"
            and stage == 0 and editing_slot == 3 and not weapon_folder.is_empty() and weapon_folder == save_folder)
    if state.is_empty() or (state != save_folder and not training_bank): return "ROOT_UNSAFE"
    return control("MATCH_STORAGE %d " % editing_epoch + state)

func end_match_controls() -> void:
    editing_epoch = -1
    editing_slot = -1
    editing_mode = ""
    controls.hide()

func return_to_setup() -> void:
    if not controls.visible: return
    if editing_epoch >= 0:
        end_match_controls()
        if ready_for_play and not retiring:
            menu.show_pause()
            menu.show()
        return
    controls.hide()
    setup.show()

func apply_controls(values: Array) -> void:
    if not controls.visible or retiring or reading_catalog: return
    if testing and (weapon_folder.is_empty() or editing_epoch < 0): return
    if editing_epoch >= 0:
        if result_pending(): return
        var access := match_storage()
        if access in ["BUSY", "ENGINE_EXIT"]:
            return_to_setup()
            return
        if access != "READY":
            controls.show_error("Cannot save controls for this match. Cancel to keep your current bindings.")
            return
    elif active or connecting:
        return
    elif save_folder.is_empty() or save_folder != state or initialize_storage() != "READY":
        controls.show_error("This save folder is unavailable. Reopen the game with a private folder.")
        return
    if not Bindings.valid(values):
        controls.show_error("Check your controls and try again.")
        return
    bindings.settings = {"keys": values.duplicate()}
    if bindings.save() != OK:
        controls.show_error("Could not save your controls. Check the folder and free space, then retry.")
        return
    if editing_epoch >= 0:
        # configure validates the same snapshot as the bank before replacing
        # any routes. No key presses are synthesized when play resumes.
        if not active.router.configure(values):
            controls.show_error("Controls saved for the next match. Cancel to keep playing.")
            return
        match_keys = values.duplicate()
    return_to_setup()

# Unsupported hardware may force a temporary fallback. Keep a saved path
# choice until the player explicitly chooses another lighting preset.
func preference_for_match(saved: String) -> String:
    if preserve_path and saved == "path": return saved
    return preset

func prepare_player() -> bool:
    var prefs := campaign_identity if reading_catalog and not selecting_roster else Profile.new()
    if prefs.open_profile(save_folder, selected, player_slots[selected]) != OK:
        fault("PROFILE_READ")
        return false
    player_name = prefs.settings.name
    if prefs == campaign_identity:
        menu.player_labels.classic = player_name
        if reload_identity_slot == player_slots.classic:
            reload_identity_slot = -1
            preserve_path = not menu.path_supported and prefs.settings.preset == "path"
            retry_faithful = preserve_path
            preset = "faithful" if preserve_path else prefs.settings.preset
            menu._preset = preset
    stored_graphics = preference_for_match(prefs.settings.preset)
    if (test_campaign or test_skirmish) and player_name != "Test Pilot":
        fault("PLAYER_INVALID")
        return false
    if control("PLAYER " + player_name) != "READY":
        fault("PLAYER_INVALID")
        return false
    if selected == "classic" and not testing and look_bank.open_appearance(save_folder, player_slots.classic) == OK:
        var choice: String = look_bank.settings.choice
        if not choice.is_empty() and control("LOOK " + choice) != "READY":
            fault("APPEARANCE_INVALID")
            return false
    match_keys = Bindings.defaults()
    if (not testing or test_skirmish) and bindings.open_bindings(save_folder, selected, player_slots[selected]) == OK:
        match_keys = bindings.settings["keys"].duplicate()
    var values := Preferences.DEFAULTS.duplicate()
    if not testing or test_skirmish:
        # Keep unreadable setup files intact. Careers remain playable with defaults.
        if options.open_setup(save_folder, selected, player_slots[selected]) == OK:
            values = options.settings
        if test_skirmish and (values.fov != 103 or values.volume != 7):
            fault("SETUP_INVALID")
            return false
    match_output = "-"
    if not testing:
        values = values.duplicate()
        if audio_bank.open_audio(save_folder) == OK:
            match_output = sound_token(audio_bank.settings)
            values.volume = sound_level(values.volume, audio_bank.settings.master)
        else:
            values.volume = 0
    match_hud_scale = float(values.get("hud_scale", 100)) / 100.0
    if control(Preferences.request(values)) != "READY":
        fault("SETUP_INVALID")
        return false
    return true

func next_test() -> void:
    if queue.is_empty():
        verified = expected_passes > 0 and expected_passes == passed
        if verified: print("QR_DESKTOP_OK")
        shutdown()
    else:
        start(queue.pop_front(), "faithful")

# Only the native host touches recordings. The browser holds opaque UTC
# identifiers for the active mode until it returns to the main menu.
var demo_ids: Array[String] = []
var listing_demos := false
var playing_demo := false
var demo_save_failed: Dictionary[String, bool] = {}

var demo_id := ""
var demo_target := -1
var demo_progress := -1
var demo_paused := false
var demo_speed := 2
var demo_pinned := false
var demo_hint: Label
var demo_until := 0
const DEMO_RATES := [1, 2, 4, 8, 16]
const DEMO_LABELS := ["0.25×", "0.5×", "1×", "2×", "4×"]

func demo_rate() -> int:
    return 0 if demo_paused else DEMO_RATES[demo_speed]

func demo_time() -> int:
    var reply := control("DEMO_TIME")
    if not reply.begins_with("TIME ") or not reply.substr(5).is_valid_int(): return -1
    return int(reply.substr(5))

func update_demo_hint() -> void:
    if not playing_demo or not ready_for_play or not active or retiring: return
    if not is_instance_valid(demo_hint):
        demo_hint = Label.new()
        demo_hint.mouse_filter = Control.MOUSE_FILTER_IGNORE
        demo_hint.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
        demo_hint.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
        var style := StyleBoxFlat.new()
        style.bg_color = Color(0.055, 0.06, 0.075, 0.88)
        style.set_content_margin_all(8.0)
        demo_hint.add_theme_stylebox_override("normal", style)
        active.add_child(demo_hint)
        demo_hint.set_anchors_and_offsets_preset(Control.PRESET_TOP_WIDE)
        demo_until = Time.get_ticks_msec() + 4500
    demo_hint.visible = demo_pinned or demo_paused or Time.get_ticks_msec() < demo_until
    if not demo_hint.visible: return
    var ms := demo_time()
    if ms < 0: return
    var speed: String = DEMO_LABELS[demo_speed]
    if demo_paused: speed = "Paused  ·  " + speed
    @warning_ignore("integer_division")
    demo_hint.text = "DEMO   %02d:%02d.%d   %s" % [ms / 60000, (ms / 1000) % 60, (ms / 100) % 10, speed]
    demo_hint.text += "     Space  Pause / resume     ↑ ↓  Speed     ← →  Seek 5 s     Home  Restart     Tab  Controls     Esc  Back"

# Only the replay adapter routes these keys here. Escape and F10 follow
# the normal lifecycle. The native host rejects gameplay input on replay.
func demo_input(event: InputEvent) -> bool:
    if not playing_demo or not ready_for_play or retiring or not active: return false
    if event is not InputEventKey or not event.pressed or event.echo: return false
    match event.keycode:
        KEY_TAB:
            demo_pinned = not demo_pinned
            demo_until = 0
        KEY_HOME, KEY_F5, KEY_LEFT, KEY_RIGHT:
            var ms := demo_time()
            if ms < 0: return true
            var target := 0
            if event.keycode in [KEY_LEFT, KEY_RIGHT]:
                target = clampi(ms + (5000 if event.keycode == KEY_RIGHT else -5000), 0, 2147483647)
            rebuild_demo(target)
            return true
        KEY_SPACE, KEY_UP, KEY_DOWN:
            var paused := demo_paused
            var index := demo_speed
            if event.keycode == KEY_SPACE:
                paused = not paused
            else:
                index = clampi(index + (1 if event.keycode == KEY_UP else -1), 0, DEMO_RATES.size() - 1)
            var rate: int = 0 if paused else DEMO_RATES[index]
            if control("DEMO_RATE %d" % rate) == "READY":
                demo_paused = paused
                demo_speed = index
                demo_until = Time.get_ticks_msec() + 3000
        _: return false
    update_demo_hint()
    return true

func rebuild_demo(target: int) -> void:
    menu.show_loading("Closing playback…", false)
    menu.show()
    await release_match()
    if now_closing: return
    demo_target = target
    start_demo()

func browse_demos() -> void:
    if active or retiring or connecting or testing or listing_demos: return
    selected = menu._profile
    preset = menu._preset
    if selected not in supported: return
    drop_catalog()
    selecting_roster = false
    demo_ids.clear()
    if initialize_storage() != "READY" or control("DEMO_LIST %d" % (MODES.find(selected) + 1)) != "CHECKING":
        menu.show_demos([], "Could not read the private demo folder.")
        return
    listing_demos = true
    deadline = Time.get_ticks_msec() + 30000
    menu.show_loading("Reading private demos…")

func poll_demos() -> void:
    if Time.get_ticks_msec() > deadline:
        cancel_loading()
        return
    var report := control("DEMO_LIST_STATUS")
    if report == "CHECKING": return
    listing_demos = false
    var fields := report.split(" ")
    if fields[0] != "DEMOS" or fields.size() > 257:
        menu.show_demos([], "Could not read the private demo folder.")
        return
    for i in range(1, fields.size()):
        var id := fields[i]
        if id.length() != 31 or id[14] != "-" or not id.left(14).is_valid_int() or not id.right(16).is_valid_hex_number(false):
            demo_ids.clear()
            menu.show_demos([], "Invalid demo list.")
            return
        demo_ids.append(id)
    var message := "A recording could not be saved. Check your storage." if demo_save_failed.has(selected) else ""
    demo_save_failed.erase(selected)
    menu.show_demos(demo_ids, message)

func play_demo(id: String) -> void:
    if (testing or retiring or active or connecting or listing_demos or not menu.is_browsing_demos()
            or id not in demo_ids or selected not in supported): return
    playing_demo = true
    demo_target = -1
    demo_paused = false
    demo_speed = 2
    demo_pinned = false
    demo_id = id
    start_demo()

func start_demo() -> void:
    demo_progress = -1
    if not prepare_player() or not route_sound(): return
    epoch = 0
    ended = false
    after_epoch = 0
    minimum_frame = 0
    menu.show_loading("Checking the demo and local content…")
    var command := "PLAY_DEMO %d %s" % [MODES.find(selected) + 1, demo_id]
    if demo_target >= 0:
        command = "SEEK_DEMO %d %s %d %d" % [MODES.find(selected) + 1, demo_id, demo_target, demo_rate()]
    var answer := launch_match(command)
    if answer != "CHECKING":
        finish_demo(answer)
        return
    connecting = true
    deadline = Time.get_ticks_msec() + 180000

func finish_demo(reason: String = "") -> void:
    if retiring or not playing_demo: return
    var message := ""
    if reason == "DEMO_VERSION" or reason.begins_with("INPUT_") or reason == "BUILD_VERSION":
        message = "This demo needs the original content and a compatible game version."
    elif reason == "DEMO_END":
        message = "Playback complete." if ready_for_play else "This demo ended before a playable frame."
        if demo_target >= 0 and not ready_for_play: message = "The demo ended before the requested position."
    elif reason == "SOUND_DEVICE":
        message = "Choose an available sound device in Setup before playing the demo."
    elif not reason.is_empty():
        message = "Playback failed. Check this recording and the local installation."
    menu.show_loading("Closing playback…", false)
    menu.show()
    await release_match()
    playing_demo = false
    demo_id = ""
    if not now_closing: menu.show_demos(demo_ids, message)

func record_status() -> String:
    if (not active or not active.suspended or not ready_for_play or not connecting or retiring
            or playing_demo or testing or editing_epoch >= 0 or epoch <= 0 or active.camera_epoch != epoch
            or not pause_requested): return ""
    var status := control("RECORD_STATUS %d" % epoch)
    return status

func request_record(start_recording: bool) -> void:
    if not menu.is_visible_in_tree() or menu._page != menu.Page.PAUSE: return
    if record_status() != ("READY" if start_recording else "RECORDING"): return
    var command := "RECORD_START" if start_recording else "RECORD_STOP"
    if control("%s %d" % [command, epoch]) != "QUEUED": return
    if start_recording:
        resume_match()
    else:
        menu.set_demo_recording("SAVING")

func start(mode: String, graphics: String, folder := "") -> void:
    if active or retiring or connecting or mode not in supported: return
    if menu.career_only:
        if initialize_storage() != "READY":
            fault("ROOT_UNSAFE")
            return
        request_catalog(graphics)
        return
    stage = -1
    selecting_roster = false
    selected = mode
    preset = graphics
    menu.show_loading("Checking the runtime and local files for " + mode.capitalize() + ".")
    var answer := initialize_storage()
    if answer != "READY":
        fault(answer)
        return
    if not prepare_player() or not route_sound(): return
    epoch = 0
    ended = false
    after_epoch = 0
    minimum_frame = 0
    answer = launch_match("START %d " % (MODES.find(mode) + 1) + folder)
    if answer != "CHECKING":
        fault(answer)
        return
    connecting = true
    deadline = Time.get_ticks_msec() + 120000
    if testing:
        print("QR_DESKTOP_CHECK ", mode)

func graphics_plan() -> Dictionary:
    var bank := Profile.new()
    if save_folder.is_empty() or bank.open_dlss(save_folder) != OK: return {}
    var pixels := preload("res://native_render.gd").scene_extent(get_window().size)
    var raster := selected == "classic" and raster_provider_factory.is_valid()
    return dlss_page.launch_plan(bank.settings, pixels, preset, video.raw_path, dlss_context(), raster)

# Send the one-shot selection immediately before each launch on the owner thread.
func launch_match(request: String) -> String:
    if menu.career_only and (selected != "classic" or not request.begins_with("STAGE ")):
        return "STAGE_INVALID"
    var want_path: bool = preset == "path" and menu.path_supported
    var route := "PATH 1" if want_path else "PATH 0"
    if (not want_path and selected == "classic" and preset in ["faithful", "enhanced", "rt"]
            and raster_provider_factory.is_valid() and not save_folder.is_empty()
            and OS.get_environment("QR_RASTER_SR") != "1"):
        if graphics_plan().get("requested", "off") == "sr":
            route = "RASTER_SR 1"
    if control(route) != "READY": return "VIEW_ROUTE"
    return control(request)

func open_match() -> void:
    active = Play.new()
    if display_session.platform.has_method("logical_cap"):
        active.frame_cap = Callable(display_session.platform, "logical_cap")
    if not active.router.configure(match_keys):
        active.free()
        active = null
        fault("SETUP_INVALID")
        return
    if playing_demo: active.demo_input = demo_input
    active.renderer.hud_scale = match_hud_scale
    active.raw_path = video.raw_path and preset == "path"
    var plan := graphics_plan()
    if not plan.is_empty():
        active.reconstruction_plan = plan
        active.path_provider_factory = path_provider_factory
        active.raster_provider_factory = raster_provider_factory
        active.output_size = plan.output
        active.bounces = plan.settings.bounces
        active.path_samples = plan.settings.samples
        active.reflection_depth = plan.settings.reflection_depth if plan.settings.reflection_rt else 0
        active.shadow_samples = plan.settings.shadow_samples if plan.settings.shadow_rt else 0
        active.gi_depth = plan.settings.gi_depth if plan.settings.gi_rt else 0
        active.dynamic_samples = plan.settings.dynamic_samples if plan.settings.dynamic_rt else 0
        active.emissive_samples = plan.settings.emissive_samples if plan.settings.emissive_rt else 0
        active.direct_samples = plan.settings.direct_samples if plan.settings.direct_rt else 0
        active.trace_limit = plan.trace_limit
    active.selected = preset
    active.world_attached = preset == "path" and control("PATH_STATUS") == "READY"
    active.suspended = true
    active.menu_requested.connect(open_menu)
    active.restart_requested.connect(func(): request_action("restart"))
    active.quit_requested.connect(func(): request_action("quit"))
    active.close_requested.connect(match_closed)
    add_child(active)
    if (selected == "classic" and stage >= 0 and not playing_demo
            and ProjectSettings.get_setting("quadray/latency_session", false)):
        active.latency = preload("res://desktop_latency.gd").new()
        active.latency.setup(control, video.reflex_requested, display_session.platform)
        active.add_child(active.latency)
    move_child(active, 0)
    if playing_demo and demo_target >= 0:
        menu.show_loading("Rebuilding the demo from the first snapshot…")
    else:
        menu.show_loading("Entering the arena…")

# Only used by the offline training check. A respawn restores the camera
# direction. Restart the walking pattern at that boundary, never the game.
func training_input() -> void:
    var life := control("TRAINING_LIFE")
    if life == "DEAD":
        if not was_dead:
            was_dead = true
            active.suspended = true
            active.emit_packet(3, 0, 0)
            respawn_at = Time.get_ticks_msec() + 1800
        elif Time.get_ticks_msec() >= respawn_at:
            active.emit_packet(1, 8, 0)
            active.emit_packet(1, 8, 1)
            respawn_at = Time.get_ticks_msec() + 400
    elif life == "ALIVE" and was_dead:
        was_dead = false
        active.emit_packet(3, 0, 0)
        active.entered = false
        active.tick = 0
        active.suspended = false

func accept_match() -> bool:
    var career := (stage >= 0 and selected == "classic" and not selecting_roster
            and not playing_demo and not test_first_tier)
    if career and not campaign_identity.identity_is_current(save_folder, selected, player_slots.classic):
        fault("PLAYER_CHANGED")
        return false
    var answer := control("ACCEPT")
    if answer != "READY":
        fault(answer)
        return false
    if (not testing or test_path) and not playing_demo and after_epoch == 0:
        var status := Slots.choose(save_folder, selected, player_slots[selected], player_name, stored_graphics,
                supported, campaign_identity if career else null)
        if status != OK:
            var changed := career and (status == ERR_BUSY or not campaign_identity.identity_is_current(
                    save_folder, selected, player_slots.classic))
            fault("PLAYER_CHANGED" if changed else "STATE_WRITE")
            return false
        if test_path and Slots.latest(save_folder, supported).get("preset") != "path":
            fault("SAVE_REPLAY")
            return false
    return true

func _process(_delta: float) -> void:
    update_video()
    update_sound()
    if retiring: return
    if peer_busy:
        if Time.get_ticks_msec() > deadline:
            var failure := "LAN_TIMEOUT" if peer_waiting else "LAN_LOCAL_TIMEOUT"
            lan.hide()
            menu.show_loading("Closing the LAN check…", false)
            menu.show()
            await release_match()
            if not now_closing:
                menu.hide()
                show_peer_panel(peer_title, peer_rule)
                peer_reply(failure)
        else:
            peer_reply(control("LAN_STATUS_TIMED"))
        return
    if listing_demos:
        poll_demos()
        return
    if loading_looks:
        poll_appearance()
        return
    if checking_content:
        poll_content()
        return
    if checking_lan:
        if Time.get_ticks_msec() > deadline:
            fault("TIMEOUT")
        else:
            finish_lan_check(control("LAN_STATUS"))
        return
    if reading_catalog:
        poll_catalog()
        return
    if not connecting: return
    if pause_requested:
        var held := control("PAUSE_STATUS").begins_with("PAUSED ")
        update_pause_status(held)
        update_sides(held)
        if editing_epoch >= 0 and not held: return_to_setup()
    var status := control("STATUS")
    if playing_demo and status == "DEMO_END":
        finish_demo(status)
        return
    if playing_demo and status == "CONNECTING" and demo_target > 0:
        var ms := demo_time()
        if ms > demo_progress:
            # Long rebuilds may need many minutes. Only a stalled client times out.
            deadline = Time.get_ticks_msec() + 180000
            if demo_progress < 0 or floori(ms / 1000.0) > floori(demo_progress / 1000.0):
                menu.update_loading("Rebuilding the demo…   %.1f / %.1f s" % [ms / 1000.0, demo_target / 1000.0])
            demo_progress = ms
    if result_pending(status == "ENGINE_EXIT"): return
    if (testing or not ready_for_play) and Time.get_ticks_msec() > deadline:
        fault("TIMEOUT")
        return
    if (status == "CONNECTING" or status.begins_with("ACTIVE ")) and poll_rotation(): return
    if status in ["CHECKING", "CONNECTING"]:
        if playing_demo and active: minimum_frame = active.frames
        if editing_epoch >= 0: return_to_setup()
        update_server_panel(0)
    if status == "CHECKING": return
    if status != "CONNECTING" and not status.begins_with("ACTIVE "):
        fault(status)
        return
    if needs_loading_pause():
        # Keep the first tagged camera from reaching the renderer between
        # CONNECTING and the next desktop poll. The server connects independently.
        if status == "CONNECTING": return
        begin_loading_pause()
    if not active:
        open_match()
        return
    if not status.begins_with("ACTIVE ") or active.frames < 1: return
    var fields := status.split(" ")
    if fields.size() != 11:
        fault("STATUS_FORMAT")
        return
    epoch = int(fields[1])
    if editing_epoch >= 0 and (editing_epoch != epoch or active.camera_epoch != epoch):
        return_to_setup()
    if epoch <= after_epoch or active.frames <= minimum_frame or active.camera_epoch != epoch:
        update_server_panel(0)
        return
    update_server_panel(epoch)
    if not ready_for_play:
        # A queued raster camera can have the same epoch. Wait for a traced
        # draw or a real fallback, with a bound if no path packets arrive.
        if loading_pause and active.world_attached and active.path_status == "WAITING":
            var now := Time.get_ticks_msec()
            if loading_until_ms == 0: loading_until_ms = now + 1500
            if now < loading_until_ms: return
        if not accept_match(): return
        if not end_loading_pause():
            fault("ENGINE_EXIT")
            return
        ready_for_play = true
        if selecting_roster and rotation_next >= 0: rotation_start = epoch
        menu.hide()
        active.suspended = false
        if testing:
            print("QR_DESKTOP_AUDIO ", control("SOUND_STATUS"))
            active.training_test = test_campaign and not test_first_tier
            active.training_match = test_campaign and not quick_campaign
            active.binding_test = test_skirmish
            active.live_test = selected == "live"
            active.automated = true
            active.entered = false
            active.tick = 0
            deadline = Time.get_ticks_msec() + (900000 if test_campaign and not quick_campaign else (450000 if full_match else 45000))
        else:
            # A fast launch or restart can finish between the two menu clicks.
            if not playing_demo: active.discard_menu_double = true
            active.capture()
        print("QR_DESKTOP_READY ", selected)
    if preset == "path":
        active.show_path_status()
        if test_path and active.peak_fallback >= 100:
            fault("VIEW_TRACE_FAILED")
            return
    if playing_demo: update_demo_hint()
    if testing:
        if test_campaign and not quick_campaign: training_input()
        if int(fields[9]) or int(fields[10]):
            fault("INPUT_DELIVERY")
        elif active.frames >= 100 and int(fields[3]) > 0 and int(fields[4]) > 0 and int(fields[5]) > 0:
            if test_campaign:
                if not quick_campaign: return
                var roster_status := control("STAGE_ROSTER")
                if roster_status == "PENDING": return
                if roster_status != "READY":
                    fault("STAGE_RULES")
                    return
            if not full_match and not verify_pause(): return
            if test_path:
                if not active.trace_verified(): return
                print("QR_DESKTOP_TRACE traced=", active.traced_frames, " fallback=", active.fallback_frames,
                        " peak=", active.peak_fallback)
                if not path_restarted:
                    path_restarted = true
                    ended = true
                    restart()
                    return
            if full_match and after_epoch == 0:
                if int(fields[2]) == 0: return
                ended = true
                print("QR_DESKTOP_END ", selected, " ", status)
                active.release_cursor()
                active.suspended = true
                open_menu()
                restart()
                return
            if active.frames <= minimum_frame + 95: return
            if test_first_tier:
                print("QR_TIER_PLAY_OK stage=", stage, " skill=", skill, " epoch=", epoch)
            print("QR_DESKTOP_PASS ", selected, " ", status, " frames=", active.frames)
            passed += 1
            leave(true)

# Local server v1. Sample on menu entry and after a new synchronized frame
# following reconnection or an epoch change. Never display raw replies.
func server_rows(reply: String) -> Array[String]:
    if epoch <= 0 or reply.length() > 160: return []
    var data := reply.split(" ")
    var kind := "campaign" if stage >= 0 else ("skirmish" if selecting_roster else "quick")
    if data.size() != 13 or data[0] != "SERVER" or data[1] != "1" or data[2] != str(epoch) or data[3] != kind:
        return []
    var arena := data[4]
    if arena.is_empty() or arena.length() > 48: return []
    if "-" in arena and (kind != "skirmish" or arena.begins_with("-") or arena.ends_with("-") or "--" in arena):
        return []
    for c in arena:
        if c not in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-": return []
    for i in range(5, 13):
        if not data[i].is_valid_int() or data[i] != str(int(data[i])) or int(data[i]) < 0 or int(data[i]) > 9999:
            return []
    var rule := int(data[5])
    var slots := int(data[9])
    var count := int(data[10])
    var level := int(data[11])
    if rule > 4 or slots < 2 or slots > 64 or count >= slots or data[12] not in ["0", "1"]:
        return []
    if (rule == 2) != (kind == "campaign") or (rule != 4 and data[8] != "0") or (rule == 4 and data[6] != "0"):
        return []
    if rule < 3 and data[12] != "0": return []
    if kind == "campaign":
        if level != skill or level < 1 or level > 5 or count < 1 or count > 7: return []
    elif level != 0:
        return []
    if kind == "quick" and (rule != 0 or count != 0): return []
    if kind == "skirmish":
        if count < 1 or count > 11 or slots > 12 or int(data[6]) > 999 or int(data[7]) > 999 or int(data[8]) > 99:
            return []
        if data[6] == "0" and data[7] == "0" and data[8] == "0": return []
    var modes := ["Free for all", "Duel", "Campaign", "Team deathmatch", "Capture the flag"]
    var rows: Array[String] = [
        ("Launch rules" if kind == "quick" else "Game type") + "\t" + modes[rule],
        "Arena\t" + arena,
        ("Capture limit\t" if rule == 4 else "Frag limit\t") + limit_label(data[8 if rule == 4 else 6]),
        "Time limit\t" + limit_label(data[7], " min")
    ]
    if kind == "quick":
        rows.append("Slots\t" + data[9])
    elif kind == "campaign":
        rows.append("Opponents\t" + data[10])
        rows.append("Skill\t" + menu.skill_name(level, true))
    else:
        rows.append("Bots\t" + data[10])
        rows.append("Slots\t" + data[9])
        if rule >= 3: rows.append("Friendly fire\t" + ("On" if data[12] == "1" else "Off"))
    return rows

func limit_label(value: String, units := "") -> String:
    return "None" if value == "0" else value + units

# The server owns the decision. Keep polling while the desktop menu is open,
# including confirmations. Never pause or scale the Godot scene tree.
func update_server_panel(displayed: int) -> void:
    if panel_epoch < 0 or panel_epoch == displayed: return
    panel_epoch = displayed
    var rows: Array[String] = []
    if displayed > 0: rows = server_rows(control("SERVER_INFO"))
    panel_valid = not rows.is_empty()
    menu.set_match_info(rows)
    if testing and panel_valid: print("QR_SERVER_INFO_OK ", selected)

# The local server can already be running while the render thread builds
# its first path pipeline. Keep receiving frames until the camera is accepted.
# This request owns no menu state and never freezes the scene tree.
func needs_loading_pause() -> bool:
    return (not ready_for_play and selected == "classic" and stage >= 0
            and not selecting_roster and not playing_demo and preset == "path")

func begin_loading_pause() -> void:
    if loading_pause or pause_requested or not needs_loading_pause(): return
    loading_pause = control("PAUSE 1") == "READY"

func end_loading_pause() -> bool:
    if not loading_pause: return true
    loading_pause = false
    loading_until_ms = 0
    return control("PAUSE 0") == "READY"

func request_pause() -> void:
    panel_held = false
    panel_epoch = 0
    panel_valid = false
    menu.set_match_info([])
    if active and active.camera_epoch == epoch: update_server_panel(epoch)
    pause_requested = control("PAUSE 1") == "READY"
    var held := pause_requested and control("PAUSE_STATUS").begins_with("PAUSED ")
    update_pause_status(held)
    update_sides(held)

func update_pause_status(held: bool) -> void:
    if active:
        var frozen := (held and pause_requested and active.suspended and ready_for_play
                and selected == "classic" and stage >= 0 and not playing_demo and not retiring
                and epoch > 0 and active.camera_epoch == epoch)
        active.paused_epoch = epoch if frozen else 0
    if held and active and epoch > 0 and active.camera_epoch == epoch:
        menu.set_paused(true, active.scaling_route, active.scaling_sizes)
    else:
        menu.set_paused(held)

# Use the synchronized camera epoch and a fresh authoritative roster.
# A followed player's snapshot does not identify the local spectator.
func side_snapshot() -> Vector2i:
    var unavailable := Vector2i(-1, -1)
    if (not active or not active.suspended or not ready_for_play or not connecting or retiring
            or selected != "classic" or not selecting_roster or stage >= 0 or not pause_requested
            or epoch <= 0 or active.camera_epoch != epoch or not panel_valid or panel_epoch != epoch):
        return unavailable
    var fields := control("SIDE_STATUS %d" % epoch).split(" ")
    if (fields.size() != 4 or fields[0] != "SIDE" or fields[1] != str(epoch)
            or fields[2] not in ["0", "1", "3", "4"] or fields[3] not in ["0", "1", "2", "3"]):
        return unavailable
    var rule := int(fields[2])
    var current := int(fields[3])
    if current != 3 and ((rule < 3) != (current == 0)): return unavailable
    return Vector2i(rule, current)

var order_context := ""
var lineup_context := ""

func available_orders(snapshot: Vector2i) -> String:
    if snapshot.x not in [3, 4] or snapshot.y not in [1, 2]: return ""
    var context := "%d %d %d" % [epoch, snapshot.x, snapshot.y]
    if control("ORDER_STATUS %d" % epoch) != "ORDERS " + context: return ""
    return context

# Keep the complete canonical report for the activation check. Only bounded
# numeric selections cross back to the server. Names stay in the local catalog.
func available_lineup(snapshot: Vector2i) -> String:
    if snapshot.x < 0 or skirmish._bots.is_empty() or skirmish._bots.size() > 1024: return ""
    var report := control("LINEUP_STATUS %d" % epoch)
    if report.length() > 192 or not report.begins_with("LINEUP %d %d %d " % [epoch, snapshot.x, snapshot.y]):
        return ""
    var fields := report.split(" ")
    if fields.size() < 10: return ""
    for i in range(4, fields.size()):
        var field := fields[i]
        if (field.length() > 10 or not field.is_valid_int() or field != str(int(field))
                or int(field) < 0 or int(field) > 2147483647):
            return ""
    var capacity := int(fields[5])
    var count := int(fields[6])
    if (fields[4] == "0" or capacity > 11 or count < 1 or count > capacity
            or fields.size() != 7 + 3 * count): return ""
    for i in range(7, fields.size(), 3):
        if (int(fields[i]) >= skirmish._bots.size() or int(fields[i + 1]) not in range(1, 6)
                or not valid_bot_team(snapshot.x, int(fields[i + 2]))): return ""
    return report

func valid_bot_team(rule: int, team: int) -> bool:
    return team == 0 if rule < 3 else team in [1, 2]

func clear_lineup() -> void:
    if not lineup_context.is_empty():
        lineup_context = ""
        menu.set_lineup([], [], 0)

func update_lineup(snapshot: Vector2i) -> void:
    var report := available_lineup(snapshot)
    if report.is_empty():
        clear_lineup()
        return
    if report == lineup_context and menu.has_lineup(skirmish._bots): return
    lineup_context = report
    var fields := report.split(" ")
    var rows: Array[Vector3i] = []
    for i in range(7, fields.size(), 3):
        rows.append(Vector3i(int(fields[i]), int(fields[i + 1]), int(fields[i + 2])))
    menu.set_lineup(skirmish._bots, rows, int(fields[5]))

func update_sides(held: bool) -> void:
    # A previous edit may have landed between opening the menu and the
    # server acknowledging this hold, without changing the map epoch.
    if held and selecting_roster and active and active.camera_epoch == epoch and epoch > 0:
        if not panel_held or not panel_valid:
            panel_epoch = 0
            update_server_panel(epoch)
    panel_held = held
    menu.set_demo_recording(record_status() if held else "")
    var snapshot := side_snapshot() if held else Vector2i(-1, -1)
    var context := available_orders(snapshot)
    if context != order_context:
        menu.set_orders(false)
        order_context = context
    menu.set_sides(snapshot.x, snapshot.y)
    menu.set_orders(not context.is_empty())
    update_lineup(snapshot)

func checked_lineup() -> PackedStringArray:
    if (testing or editing_epoch >= 0 or not menu.is_visible_in_tree() or not menu.is_managing_bots()
            or lineup_context.is_empty()): return PackedStringArray()
    if (not pause_requested or not control("PAUSE_STATUS").begins_with("PAUSED ")
            or not menu.has_lineup(skirmish._bots) or available_lineup(side_snapshot()) != lineup_context):
        clear_lineup()
        return PackedStringArray()
    return lineup_context.split(" ")

func request_bot_add(index: int, difficulty: int, team: int) -> void:
    var fields := checked_lineup()
    if (fields.is_empty() or int(fields[6]) >= int(fields[5]) or index < 0 or index >= skirmish._bots.size()
            or difficulty < 1 or difficulty > 5 or not valid_bot_team(int(fields[2]), team)): return
    var context := " ".join(fields.slice(1, 5))
    finish_bot_change(control("BOT_ADD %s %d %d %d" % [context, index, difficulty, team]))

func request_bot_drop(slot: int) -> void:
    var fields := checked_lineup()
    if fields.is_empty() or not menu.can_drop_bot(slot): return
    finish_bot_change(control("BOT_DROP %s %d" % [" ".join(fields.slice(1, 5)), slot]))

# A queued change takes effect only after the simulation resumes and
# revalidates the live slots. Leave the launch request intact for Restart.
func finish_bot_change(reply: String) -> void:
    if reply == "QUEUED":
        resume_match()
    else:
        menu.lineup_busy()

# Check the displayed side and epoch again at activation. A queued order
# resumes play so that the local server can process it on a live tick.
func request_order(order: int) -> void:
    if (testing or editing_epoch >= 0 or not menu.visible or not menu.is_ordering()
            or order_context.is_empty() or not pause_requested
            or not control("PAUSE_STATUS").begins_with("PAUSED ")): return
    var snapshot := side_snapshot()
    if available_orders(snapshot) != order_context: return
    if order < 0 or order > 7 or (order == 5 and snapshot.x != 3) or (order >= 6 and snapshot.x != 4): return
    if control("ORDER %s %d" % [order_context, order]) == "QUEUED":
        resume_match()

func request_side(side: int) -> void:
    if (testing or editing_epoch >= 0 or not menu.visible or menu.is_confirming() or menu.is_ordering()
            or menu.is_managing_bots()
            or not pause_requested or not control("PAUSE_STATUS").begins_with("PAUSED ")): return
    var snapshot := side_snapshot()
    if snapshot.x < 0 or side == snapshot.y or side not in [0, 1, 2, 3]: return
    if side != 3 and ((snapshot.x < 3) != (side == 0)): return
    if control("SIDE %d %d" % [epoch, side]) == "QUEUED":
        resume_match()

func clear_pause() -> void:
    end_loading_pause()
    if active: active.paused_epoch = 0
    order_context = ""
    clear_lineup()
    menu.set_orders(false)
    menu.set_sides(-1, -1)
    if editing_epoch >= 0: end_match_controls()
    if pause_requested: control("PAUSE 0")
    pause_requested = false
    menu.set_paused(false)
    panel_epoch = -1
    panel_valid = false
    menu.set_match_info([])

func weapon_key(code: Key, in_play := false) -> void:
    for down: bool in [true, false]:
        var event := InputEventKey.new()
        event.keycode = code
        event.physical_keycode = code
        event.pressed = down
        if in_play: active.route_control(event)
        else: get_viewport().push_input(event, true)

# Keep each real capture prompt open for one menu step. Cancel without changing
# either slot, then return to the Gauntlet row for the actual reassignment.
func verify_weapon_prompts() -> bool:
    const NAMES := ["Gauntlet", "Machinegun", "Shotgun", "Grenade Launcher", "Rocket Launcher",
            "Lightning Gun", "Railgun", "Plasma Gun", "BFG10K"]
    if weapon_prompt_count:
        weapon_key(KEY_ESCAPE)
        if controls._target != -1 or controls._draft != Bindings.defaults():
            fault("WEAPON_CANCEL")
            return false
    if weapon_prompt_count == NAMES.size() * 2:
        check_click(controls, "prev")
        print("QR_WEAPON_PROMPTS_OK count=", weapon_prompt_count, " epoch=", epoch)
        return true
    var slot := 22 + weapon_prompt_count
    if slot in [22, 32]:
        check_click(controls, "next")
    check_click(controls, "set%d" % slot)
    var name_text: String = NAMES[weapon_prompt_count >> 1]
    var label := name_text + ("  /  Primary" if slot % 2 == 0 else "  /  Alternate")
    if (controls._target != slot or Bindings.title((slot >> 1) + 1) != name_text
            or not controls._error.is_empty() or not controls._binding_prompt(slot).begins_with(label)):
        fault("WEAPON_PROMPT")
        return false
    print("QR_WEAPON_PROMPT ", label)
    weapon_prompt_count += 1
    return false

# Advance through the live menu over multiple draws so the prompt and
# rejection are each visible. Both keys use the viewport's capture path.
func verify_weapon_menu() -> bool:
    var now := Time.get_ticks_msec()
    if now < weapon_until: return false
    weapon_until = now + 300
    var label := "Gauntlet  /  Alternate"
    match weapon_step:
        0:
            check_click(menu, "match_controls")
            if not controls.visible or editing_epoch != epoch:
                fault("WEAPON_MENU")
                return false
        1:
            if quick_campaign:
                if not verify_weapon_prompts(): return false
            else:
                check_click(controls, "next")
            check_click(controls, "set23")
            if controls._target != 23 or not controls._binding_prompt(23).begins_with(label):
                fault("WEAPON_PROMPT")
                return false
        2:
            weapon_key(KEY_F6)
            if (controls._target != 23 or controls._draft != Bindings.defaults()
                    or not controls._error.begins_with(label) or "Try" not in controls._error):
                fault("WEAPON_RETRY")
                return false
            print("QR_WEAPON_RETRY ", controls._error)
        3:
            weapon_key(KEY_K)
            var expected := Bindings.defaults()
            expected[23] = KEY_K
            if controls._target != -1 or controls._draft != expected or not controls._error.is_empty():
                fault("WEAPON_ACCEPT")
                return false
            check_click(controls, "apply")
            var saved := Profile.new()
            if (controls.visible or not menu.visible or match_keys != expected
                    or saved.open_bindings(weapon_folder, selected, player_slots[selected]) != OK
                    or saved.settings["keys"] != expected):
                fault("WEAPON_APPLY")
                return false
            return true
    weapon_step += 1
    return false

# The regular exercise sends movement, jump and attack only. Require a
# newly observed Gauntlet after the alternate key, not just a router edge.
func verify_weapon_play() -> bool:
    var reply := control("WEAPON_BITS %d" % pause_epoch)
    if not reply.is_valid_int():
        fault("WEAPON_STATUS")
        return false
    var bits := int(reply)
    if weapon_step == 3:
        if (bits & 4) == 0 or (bits & 2) != 0:
            print("QR_WEAPON_BASELINE bits=", bits)
            fault("WEAPON_BASELINE")
            return false
        weapon_before = bits
        weapon_until = Time.get_ticks_msec() + 4000
        weapon_step += 1
        weapon_key(KEY_K, true)
        return false
    if (bits & 2) == 0:
        if Time.get_ticks_msec() >= weapon_until: fault("WEAPON_SWITCH")
        return false
    print("QR_WEAPON_OK Gauntlet alternate=K epoch=", epoch, " before=", weapon_before, " after=", bits)
    return true

# Automated offline launch checks use the same path as the player's menu.
# Require an acknowledged hold and at least two fresh server ticks on resume.
func verify_pause() -> bool:
    if pause_check == PauseCheck.DONE: return true
    if pause_check == PauseCheck.START:
        pause_check = PauseCheck.REQUESTED
        pause_epoch = epoch
        active.suspended = true
        active.router.reset()
        active.emit_packet(3, 0, 0)
        open_menu()
        if not panel_valid: fault("SERVER_INFO_INVALID")
        return false
    var report := control("PAUSE_STATUS").split(" ")
    if report.size() != 2 or not report[1].is_valid_int() or epoch != pause_epoch:
        fault("PAUSE_STATE")
        return false
    var clock := int(report[1])
    var paused := report[0] == "PAUSED"
    if pause_check == PauseCheck.REQUESTED and paused:
        pause_clock = clock
        pause_until = Time.get_ticks_msec() + 750
        pause_check = PauseCheck.HELD
    elif pause_check == PauseCheck.HELD:
        if not paused or clock != pause_clock or (not menu.visible and (weapon_folder.is_empty() or not controls.visible)):
            fault("PAUSE_DRIFT")
        elif Time.get_ticks_msec() >= pause_until:
            if not weapon_folder.is_empty() and not verify_weapon_menu(): return false
            resume_match()
            pause_check = PauseCheck.RESUMING
    elif pause_check == PauseCheck.RESUMING and not paused and clock >= pause_clock + 100:
        if not weapon_folder.is_empty() and not verify_weapon_play(): return false
        pause_check = PauseCheck.DONE
        print("QR_PAUSE_OK ", selected)
        return true
    return false

func open_menu() -> void:
    if retiring or not ready_for_play: return
    if playing_demo:
        finish_demo()
        return
    if testing and not ended and pause_check != PauseCheck.REQUESTED:
        shutdown()
        return
    request_pause()
    menu.show_pause()
    menu.show()

func request_action(action: String, from_menu := false) -> void:
    if playing_demo:
        if action == "quit": shutdown()
        else: finish_demo()
        return
    if editing_epoch >= 0: end_match_controls()
    if ready_for_play and not testing and not (from_menu and menu.is_confirming()):
        if result_pending(): return
        active.release_cursor()
        active.suspended = true
        request_pause()
        menu.show_confirmation(action)
        menu.show()
        return
    match action:
        "restart": restart()
        "leave": leave()
        "quit": shutdown()

func resume_match() -> void:
    if retiring or not ready_for_play or editing_epoch >= 0: return
    clear_pause()
    menu.hide()
    # The next press may still belong to the double-click that closed the menu.
    active.discard_menu_double = true
    active.suspended = false
    if not testing: active.capture()

func restart() -> void:
    if retiring or not ready_for_play: return
    if testing and not ended:
        fault("EARLY_RESTART")
        return
    if stage >= 0 or selecting_roster:
        if not result_pending(true): restart_stage()
        return
    clear_pause()
    after_epoch = epoch
    minimum_frame = active.frames
    ready_for_play = false
    active.suspended = true
    active.release_cursor()
    active.emit_packet(3, 0, 0)
    active.emit_packet(4, 0, 0)
    deadline = Time.get_ticks_msec() + 60000
    menu.show_loading("Restarting the arena…")
    menu.show()

func locate(mode: String) -> void:
    if menu.career_only: return
    if picker or mode == "free": return
    pick_installation(mode, false)

func pick_installation(mode: String, checking: bool) -> void:
    picker = FileDialog.new()
    picker.access = FileDialog.ACCESS_FILESYSTEM
    picker.file_mode = FileDialog.FILE_MODE_OPEN_DIR
    picker.title = "Select your trusted " + mode.capitalize() + " installation"
    picker.dir_selected.connect(func(folder: String):
        dismiss_picker(checking)
        if checking:
            check_content(mode, folder)
        elif menu.retry_roster: request_catalog(preset, folder, true)
        elif menu.retry_catalog: request_catalog(preset, folder)
        else: start(mode, preset, folder))
    picker.canceled.connect(dismiss_picker.bind(checking))
    if checking: content.hide()
    else: menu.hide()
    add_child(picker)
    picker.popup_centered_ratio(0.85)

func dismiss_picker(checking: bool) -> void:
    picker.queue_free()
    picker = null
    if checking:
        content.show_content(content_mode, supported, content_first, "choose", "")
        content.show()
    else:
        menu.show()

func match_closed(code: int) -> void:
    if retiring: return
    if code == 0: shutdown()
    elif not result_pending(true): fault("VIEW_" + str(code))

func fault(code: String, already_stopped := false) -> void:
    pending_career = -1
    if retiring: return
    if playing_demo:
        finish_demo(code)
        return
    var message := "Check that all player files are present and match this version. Restore a clean copy if needed."
    if code.begins_with("INPUT_") and code != "INPUT_DELIVERY":
        message = "Select your trusted local installation. Check the original files before accepting a new selection."
        if menu.career_only: message = "Check your Classic installation and reopen the campaign launcher."
    elif code == "PROFILE_READ":
        message = "Could not read the selected player or campaign. Choose another player slot, or restore a backup and retry."
    elif code == "PLAYER_CHANGED":
        reload_identity_slot = player_slots.classic
        message = "The player profile changed or could not be read. Retry to reload the player and choose the arena again."
    elif code == "CAREER_CHANGED":
        message = "The campaign save changed or could not be read. Retry to reload progress before choosing an arena."
    elif code in ["STATE_WRITE", "ROOT_UNSAFE"]:
        message = "Check your save directory, free space and write permissions. Preserve any damaged profiles for recovery."
    elif code in ["APPEARANCE_INVALID", "APPEARANCE_MISSING"]:
        message = "This model or skin is unavailable. Open Players, choose Model and skin and select the mode default."
    elif code == "DISPLAY_RESTORE":
        message = "Could not restore the desktop mode. Check the monitor connection and retry the campaign."
    elif code == "SOUND_DEVICE":
        message = "Reconnect your audio output or choose System default in Setup / Audio before playing."
    elif code == "TIMEOUT" and (reading_catalog or not active):
        message = "Checking the local files took too long. Check your storage and retry."
    elif code.begins_with("VIEW_") or code == "TIMEOUT":
        message = "Check Vulkan support and your graphics driver. Try the faithful preset."
    var location := "play" if ready_for_play else ("view" if active else "preflight")
    var was_campaign := (reading_catalog or stage >= 0) and not selecting_roster
    if was_campaign and stage >= 0 and stage < records.size() and selected == "classic":
        retry_stage = stage
        retry_skill = skill
        retry_slot = player_slots.classic
        retry_key = version_key
    elif not was_campaign:
        clear_stage_retry()
    if code == "DEMO_WRITE":
        message = "The recording could not be saved. Check your storage before starting another match."
    if code in ["ROSTER_INVALID", "SKIRMISH_INVALID", "SKIRMISH_RULES"]:
        message = "Arena, bot or rule verification failed. Check your installation and match options."
    if code in ["CATALOG_INVALID", "STAGE_INVALID", "STAGE_RULES", "RESULT_INVALID", "RESULT_UNAVAILABLE"]:
        message = "The local campaign or match result could not be verified. Check your installation before retrying."
    print("QR_DESKTOP_FAIL ", code, " stage=", location)
    var was_roster := selecting_roster
    if not already_stopped:
        var stopped := await release_match()
        if now_closing: return
        if stopped not in ["IDLE", "DEMO_WRITE"]:
            code = "STOP_FAILED"
    if code == "STOP_FAILED":
        message = "Could not confirm the previous match closed. Exit the game before starting another match."
    drop_catalog()
    selecting_roster = false
    if testing:
        get_tree().quit(1)
    else:
        campaign.hide()
        skirmish.hide()
        menu.show_fault(code, message, was_campaign, was_roster)
        menu.show()

func release_match() -> String:
    var stopped := "IDLE"
    retiring = true
    rotation_next = -1
    rotation_start = 0
    clear_pause()
    pause_check = PauseCheck.START
    connecting = false
    reading_catalog = false
    checking_lan = false
    peer_busy = false
    peer_waiting = false
    ready_for_play = false
    if active:
        active.suspended = true
        active.release_cursor()
        if active.latency: active.latency.close()
        active.set_process(false)
        await RenderingServer.frame_post_draw
        active.retire()
        await RenderingServer.frame_post_draw
        active.queue_free()
        demo_hint = null
        active = null
    if loaded:
        stopped = control("STOP")
        while stopped == "STOPPING":
            await get_tree().process_frame
            stopped = control("STOP")
        if stopped == "DEMO_WRITE":
            demo_save_failed[selected] = true
            print("QR_DEMO_WRITE_FAILED")
    retiring = false
    if now_closing: finish_shutdown()
    return stopped

func finish_shutdown() -> void:
    if not display_session.shutdown(): print("QR_DISPLAY_RESTORE_FAILED")
    get_tree().quit(1 if testing and not verified else 0)

func leave(success := false) -> void:
    if retiring or result_pending(true): return
    if testing and not success:
        shutdown()
        return
    menu.show_loading("Leaving the arena…", false)
    menu.show()
    var stopped := await release_match()
    if not match_retired(stopped): return
    if stage >= 0 and not testing:
        show_stages(stage, skill)
    elif selecting_roster and not match_request.is_empty():
        show_skirmish()
        if test_skirmish: next_skirmish_check.call_deferred()
    else:
        if testing: next_test.call_deferred()
        else: home()

func shutdown() -> void:
    close_console()
    if sound.visible: close_sound()
    if video.visible or dlss_page.visible: close_video()
    if saving:
        if retiring: close_after_save = true
        else: campaign.confirm_unsaved_exit()
        return
    if result_pending(true, true): return
    now_closing = true
    if retiring: return
    await release_match()
