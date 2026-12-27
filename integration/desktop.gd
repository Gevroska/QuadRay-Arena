# SPDX-License-Identifier: GPL-2.0-or-later
extends Node

# The main thread owns transitions. A match can only be released after its
# render-thread callbacks have drained. Simulation time stays with the child.
const MODES := ["classic", "free", "live"]
const Play := preload("res://match.gd")
var menu := preload("res://front.gd").new()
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
var epoch := 0
var after_epoch := 0
var minimum_frame := 0
var now_closing := false
var state := ""
var queue: Array[String] = []
var picker: FileDialog

func control(request: String) -> String:
    return ClassDB.class_call_static("ArenaTransport", "control", request)

func _ready() -> void:
    get_tree().auto_accept_quit = false
    if ProjectSettings.get_setting("quadray/free_only", false):
        supported = ["free"]
        selected = "free"
        menu.free_only = true
        menu.show_home(selected, preset)
    add_child(menu)
    menu.launch.connect(start)
    menu.cancel_loading.connect(leave)
    menu.exit_game.connect(shutdown)
    menu.resume.connect(resume_match)
    menu.restart.connect(restart)
    menu.leave.connect(leave)
    menu.locate.connect(locate)
    var args := OS.get_cmdline_user_args()
    testing = args.size() == 2 and args[0] in ["--verify", "--match-test"]
    full_match = testing and args[0] == "--match-test"
    state = OS.get_environment("QUADRAY_STATE")
    var startup := initialize_storage()
    if not loaded or control("WINDOW") != "READY":
        print("QR_DESKTOP_FAIL WINDOW_INIT")
        get_tree().quit(1)
        return
    if startup != "READY":
        fault(startup)
        return
    if not testing:
        restore_selection()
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

func _notification(what: int) -> void:
    if what == NOTIFICATION_WM_CLOSE_REQUEST:
        shutdown()

func initialize_storage() -> String:
    if state.is_empty(): return "ROOT_UNSAFE"
    if not loaded:
        if not ClassDB.class_exists("ArenaTransport"):
            GDExtensionManager.load_extension("res://native.gdextension")
        loaded = ClassDB.class_exists("ArenaTransport")
    if not loaded: return "EXTENSION"
    return control("ROOT " + state)

func restore_selection() -> void:
    var latest := 0
    var directory := DirAccess.open(state)
    for mode in supported:
        for bank in ["a", "b"]:
            var name := "profile-%s-0.%s.json" % [mode, bank]
            if directory == null or directory.is_link(name) or not directory.file_exists(name): continue
            var stamp := FileAccess.get_modified_time(state.path_join(name))
            if stamp > latest and profile.open_profile(state, mode, 0) == OK:
                latest = stamp
                selected = mode
                preset = profile.settings.preset
    menu.show_home(selected, preset)

func next_test() -> void:
    if queue.is_empty():
        verified = expected_passes > 0 and expected_passes == passed
        if verified: print("QR_DESKTOP_OK")
        shutdown()
    else:
        start(queue.pop_front(), "faithful")

func start(mode: String, graphics: String, folder := "") -> void:
    if active or retiring or connecting or mode not in supported: return
    selected = mode
    preset = graphics
    menu.show_loading("Checking the runtime and local files for " + mode.capitalize() + ".")
    var answer := initialize_storage()
    if answer != "READY":
        fault(answer)
        return
    if profile.open_profile(state, mode, 0) != OK:
        fault("PROFILE_READ")
        return
    epoch = 0
    ended = false
    after_epoch = 0
    minimum_frame = 0
    answer = control("START %d " % (MODES.find(mode) + 1) + folder)
    if answer != "CHECKING":
        fault(answer)
        return
    connecting = true
    deadline = Time.get_ticks_msec() + 120000
    if testing:
        print("QR_DESKTOP_CHECK ", mode)

func open_match() -> void:
    active = Play.new()
    active.selected = preset
    active.suspended = true
    active.menu_requested.connect(open_menu)
    active.restart_requested.connect(restart)
    active.close_requested.connect(match_closed)
    add_child(active)
    move_child(active, 0)
    menu.show_loading("Entering the arena…")

func _process(_delta: float) -> void:
    if retiring or not connecting: return
    var status := control("STATUS")
    if (testing or not ready_for_play) and Time.get_ticks_msec() > deadline:
        fault("TIMEOUT")
        return
    if status == "CHECKING": return
    if status != "CONNECTING" and not status.begins_with("ACTIVE "):
        fault(status)
        return
    if not active:
        open_match()
        return
    if not status.begins_with("ACTIVE ") or active.frames < 1: return
    var fields := status.split(" ")
    if fields.size() != 11:
        fault("STATUS_FORMAT")
        return
    epoch = int(fields[1])
    if epoch <= after_epoch or active.frames <= minimum_frame or active.camera_epoch != epoch: return
    if not ready_for_play:
        var answer := control("ACCEPT")
        if answer != "READY":
            fault(answer)
            return
        if not testing and after_epoch == 0:
            profile.settings.preset = active.mode
            if profile.save() != OK:
                fault("STATE_WRITE")
                return
        ready_for_play = true
        menu.hide()
        active.suspended = false
        if testing:
            active.live_test = selected == "live"
            active.automated = true
            active.entered = false
            active.tick = 0
            deadline = Time.get_ticks_msec() + (450000 if full_match else 45000)
        else:
            active.capture()
        print("QR_DESKTOP_READY ", selected)
    if testing:
        if int(fields[9]) or int(fields[10]):
            fault("INPUT_DELIVERY")
        elif active.frames >= 100 and int(fields[3]) > 0 and int(fields[4]) > 0 and int(fields[5]) > 0:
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
            print("QR_DESKTOP_PASS ", selected, " ", status, " frames=", active.frames)
            passed += 1
            leave(true)

func open_menu() -> void:
    if retiring or not ready_for_play: return
    if testing and not ended:
        shutdown()
        return
    menu.show_pause()
    menu.show()

func resume_match() -> void:
    if retiring or not ready_for_play: return
    menu.hide()
    active.suspended = false
    active.capture()

func restart() -> void:
    if retiring or not ready_for_play: return
    if testing and not ended:
        fault("EARLY_RESTART")
        return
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
    if picker or mode == "free": return
    picker = FileDialog.new()
    picker.access = FileDialog.ACCESS_FILESYSTEM
    picker.file_mode = FileDialog.FILE_MODE_OPEN_DIR
    picker.title = "Select your trusted " + mode.capitalize() + " installation"
    picker.dir_selected.connect(func(folder: String):
        dismiss_picker()
        start(mode, preset, folder))
    picker.canceled.connect(dismiss_picker)
    menu.hide()
    add_child(picker)
    picker.popup_centered_ratio(0.85)

func dismiss_picker() -> void:
    picker.queue_free()
    picker = null
    menu.show()

func match_closed(code: int) -> void:
    if retiring: return
    if code == 0: shutdown()
    else: fault("VIEW_" + str(code))

func fault(code: String) -> void:
    if retiring: return
    var message := "Check that all player files are present and match this version. Restore a clean copy if needed."
    if code.begins_with("INPUT_") and code != "INPUT_DELIVERY":
        message = "Select your trusted local installation. Check the original files before accepting a new selection."
    elif code in ["STATE_WRITE", "PROFILE_READ", "ROOT_UNSAFE"]:
        message = "Check your save directory, free space and write permissions. Preserve any damaged profiles for recovery."
    elif code.begins_with("VIEW_") or code == "TIMEOUT":
        message = "Check Vulkan support and your graphics driver. Try the faithful preset."
    var stage := "play" if ready_for_play else ("view" if active else "preflight")
    print("QR_DESKTOP_FAIL ", code, " stage=", stage)
    await release_match()
    if testing:
        get_tree().quit(1)
    else:
        menu.show_fault(code, message)
        menu.show()

func release_match() -> void:
    retiring = true
    connecting = false
    ready_for_play = false
    if active:
        active.suspended = true
        active.release_cursor()
        active.set_process(false)
        await RenderingServer.frame_post_draw
        active.retire()
        await RenderingServer.frame_post_draw
        active.queue_free()
        active = null
    if loaded:
        while control("STOP") == "STOPPING":
            await get_tree().process_frame
    retiring = false
    if now_closing: get_tree().quit(1 if testing and not verified else 0)

func leave(success := false) -> void:
    if retiring: return
    if testing and not success:
        shutdown()
        return
    menu.show_loading("Leaving the arena…", false)
    menu.show()
    await release_match()
    menu.show_home(selected, preset)
    if testing: next_test.call_deferred()

func shutdown() -> void:
    now_closing = true
    if retiring: return
    await release_match()
