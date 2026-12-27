# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# The real desktop owns menu selection, process polling and retirement.
# No engine, input, content or persistent profile is needed for this fixture.
class Player:
    extends "res://match.gd"
    func _ready() -> void:
        set_process(false)
        frames = 1
        camera_epoch = 7
    func release_cursor() -> void:
        pass
    func capture() -> void:
        pass
    func retire() -> void:
        pass

class Host:
    extends "res://desktop.gd"
    var commands: Array[String] = []
    var round_reply := "PLAYING"
    var lan_reply := "CHECKING"
    var observation := "ACTIVE 7 0 0 0 0 0 0 0 0 0"
    var failure := ""
    var stopping := false
    var stop_reply := "IDLE"
    var closed := false
    func finish_shutdown() -> void:
        closed = true
    func _ready() -> void:
        set_process(false)
        loaded = true
        add_child(menu)
        add_child(skirmish)
        selecting_roster = true
        arenas = [{"title": "North", "modes": 1, "map": "north"},
                  {"title": "Other", "modes": 8, "map": "other"},
                  {"title": "South", "modes": 1, "map": "south"}]
        bots = ["Alpha"]
        skirmish.play.connect(play_skirmish)
        skirmish.lan_check.connect(check_lan_files)
        attach_peer()
        show_skirmish()
    func control(request: String) -> String:
        commands.append(request)
        if request == "LAN_FILES 1 0 0": return "CHECKING"
        if request.begins_with("LAN_PEER "): return "CHECKING"
        if request == "LAN_STATUS" and checking_lan: return lan_reply
        if request == "LAN_STATUS_TIMED" and peer_busy: return lan_reply
        if request in ["PATH 0", "PATH 1"]: return "READY"
        if request.begins_with("MATCH "): return "CHECKING"
        if request == "STATUS": return observation
        if request == "ACCEPT": return "READY"
        if request == "SOUND_STATUS": return "DEFAULT"
        if request == "ROUND_STATUS": return round_reply
        if request == "STOP": return "STOPPING" if stopping else stop_reply
        push_error("Unexpected rotation command")
        return "INVALID"
    func fault(code: String, _already_stopped := false) -> void:
        failure = code
    func accept() -> void:
        # Exercise the actual ACCEPT path without touching any profile.
        observation = "ACTIVE 7 0 0 0 0 0 0 0 0 0"
        testing = true
        active = Player.new()
        add_child(active)
        _process(0.0)
        testing = false

var host: Host

func _initialize() -> void:
    _run.call_deferred()

func _step() -> void:
    await process_frame
    # The headless renderer has no present. Supply the frame boundary that
    # the real match retirement coroutine awaits, once per synthetic tick.
    if DisplayServer.get_name() == "headless":
        RenderingServer.frame_post_draw.emit()

func _drain() -> bool:
    for i in 12:
        if not host.retiring: return true
        await _step()
    return not host.retiring

func _run() -> void:
    host = Host.new()
    root.add_child(host)
    var error := await _test()
    host.free()
    if error.is_empty():
        print("QR_ROTATION_OK")
        quit(0)
    else:
        print("QR_ROTATION_FAILED ", error)
        quit(2)

func _check_direct() -> String:
    for mode in ["free", "live"]:
        host.menu.show_home(mode, "faithful")
        host.menu.show()
        host.skirmish.hide()
        host.menu._activate("direct")
        if not host.lan.visible or not host.commands.is_empty(): return "peer_implicit"
        host.lan.check_peer.emit("host", "127.0.0.1", "127.0.0.2", 27980)
        var code := 2 if mode == "free" else 3
        if host.commands != ["LAN_PEER %d 0 0 host 127.0.0.1 127.0.0.2 27980" % code]:
            return "peer_profile"
        host.lan_reply = "LAN_WAIT"
        host._process(0.0)
        if not host.peer_waiting or not host.peer_busy: return "peer_wait"
        host.lan_reply = "LAN_PROFILE"
        host._process(0.0)
        if host.peer_busy or "profiles" not in host.lan._lines[0]: return "peer_mismatch"
        host.lan.hide()
        host.commands.clear()
    host.selected = "classic"
    host.show_skirmish()
    for state in ["preflight", "waiting", "cancel", "success"]:
        host.skirmish._activate("direct")
        if not host.lan.visible or host.skirmish.visible or not host.commands.is_empty(): return "peer_open"
        host.lan.check_peer.emit("spectate", "127.0.0.1", "127.0.0.2", 27980)
        if host.commands != ["LAN_PEER 1 0 0 spectate 127.0.0.1 127.0.0.2 27980"]: return "peer_start"
        host.lan_reply = "CHECKING" if state == "preflight" else "LAN_WAIT"
        host._process(0.0)
        if state == "success":
            host.lan_reply = "LAN_MATCH"
            host._process(0.0)
            if host.peer_busy or "game type match" not in host.lan._lines[0]: return "peer_success"
        elif state != "cancel":
            host.deadline = 0
            host.stopping = true
            host._process(0.0)
            if not host.retiring or host.lan.visible: return "peer_timeout_visible"
            host.lan._activate("back")
            host.stopping = false
            if not await _drain() or not host.lan.visible or host.lan._actions.is_empty():
                return "peer_timeout_recovery"
            if ("Local verification" in host.lan._lines[0]) != (state == "preflight"):
                return "peer_timeout_message"
        host.lan._activate("back")
        if not await _drain() or host.lan.visible or not host.skirmish.visible: return "peer_back"
        if host.peer_busy or not host.peer_query.is_empty() or not host.lan._values.is_empty():
            return "peer_clear"
        if ("STOP" in host.commands) != (state != "success"): return "peer_stop"
        host.commands.clear()
    return ""

func _test() -> String:
    var direct_issue := await _check_direct()
    if not direct_issue.is_empty(): return direct_issue
    for status in ["LAN_VERIFIED", "LAN_ARENA", "INPUT_CHANGED", "CANCELLED"]:
        host.lan_reply = "CHECKING"
        host.skirmish._activate("lan")
        host.check_lan_files(0, 0)
        host._process(0.0)
        if host.commands != ["LAN_FILES 1 0 0", "LAN_STATUS"] or host.skirmish.visible: return "lan_busy"
        if status == "CANCELLED":
            host.stopping = true
            host.cancel_loading()
            if host.skirmish.visible or not host.retiring: return "lan_retire"
            host.stopping = false
            if not await _drain(): return "lan_stop"
        else:
            host.lan_reply = status
            host._process(0.0)
        if host.reading_catalog or host.checking_lan or not host.skirmish.visible: return "lan_return"
        if host.skirmish._lan_result.is_empty(): return "lan_message"
        if status == "INPUT_CHANGED" and host.skirmish._lan_result != (
                "Files changed. Check the originals, then select the folder again in Content."): return "lan_recovery"
        if ("verified locally" in host.skirmish._lan_result) != (status == "LAN_VERIFIED"): return "lan_result"
        if not host.failure.is_empty() or host.active: return "lan_side_effect"
        host.commands.clear()
    const SETTINGS := " 0 20 10 0 0 0 0 0 1 0 3 0"
    host.skirmish._activate("rotation")
    host.skirmish._activate("play")
    if host.commands != ["PATH 0", "MATCH 0" + SETTINGS] or host.poll_rotation(): return "before_accept"
    host.accept()
    if not host.ready_for_play or host.rotation_start != 7: return "accept"
    host.observation = "ACTIVE 8 1 0 0 0 0 0 0 0 0"
    host.active.camera_epoch = 8
    host._process(0.0)
    if host.retiring or host.commands.count("ROUND_STATUS") != 1: return "premature"
    host.round_reply = "FINISHED 8"
    host.pause_requested = true
    if host.poll_rotation(): return "pause"
    host.pause_requested = false
    host.active.suspended = true
    if host.poll_rotation(): return "suspended"
    host.active.suspended = false
    host.menu.show()
    if host.poll_rotation(): return "menu"
    host.menu.hide()
    host.stopping = true
    host.observation = "CONNECTING"
    host._process(0.0)
    if not host.retiring or host.poll_rotation(): return "duplicate"
    for i in 5: await _step()
    if not host.retiring or host.commands.back() != "STOP": return "old_child"
    host.stopping = false
    host.menu.path_supported = true
    host.preset = "path"
    if not await _drain(): return "drain"
    if host.commands[-2] != "PATH 1": return "next_renderer"
    if host.commands.back() != "MATCH 2" + SETTINGS or host.rotation_next != 0: return "advance"
    if host.commands.count("MATCH 2" + SETTINGS) != 1 or host.active: return "overlap"
    host.accept()
    host.restart()
    if not await _drain() or host.commands.count("MATCH 2" + SETTINGS) != 2: return "restart"
    if host.commands[-2] != "PATH 1": return "restart_renderer"
    host.accept()
    host.round_reply = "FINISHED 7"
    host._process(0.0)
    if not await _drain() or host.commands.count("MATCH 0" + SETTINGS) != 2: return "wrap"
    host.accept()
    for bad in ["FINISHED 6", "FINISHED 07", "FINISHED 7 extra", "FINISHED 2147483648", "BUSY"]:
        host.failure = ""
        host.round_reply = bad
        if not host.poll_rotation() or host.failure != "SKIRMISH_INVALID": return "bad_exit"
    host.failure = ""
    host.leave()
    if not await _drain() or not host.skirmish.visible: return "leave"
    host.skirmish._activate("rotation")
    host.skirmish._activate("play")
    host.accept()
    host.round_reply = "FINISHED 7"
    if host.poll_rotation() or host.commands.back() == "ROUND_STATUS": return "off"
    host.leave()
    if not await _drain(): return "final_drain"
    if not host.failure.is_empty(): return host.failure
    host.skirmish._activate("rotation")
    for result in ["DEMO_WRITE", "STOP_FAILED"]:
        host.failure = ""
        host.skirmish._activate("play")
        host.accept()
        host.stop_reply = result
        host._process(0.0)
        if not await _drain() or host.commands.back() != "STOP": return "fault_relaunch"
        if host.failure != result or host.active or host.connecting: return "fault_result"
        if not host.demo_save_failed.has("classic"): return "missing_save_warning"
        host.show_skirmish()
    host.failure = ""
    host.skirmish._activate("play")
    host.accept()
    host.stop_reply = "IDLE"
    host.stopping = true
    host._process(0.0)
    for i in 5: await _step()
    if not host.retiring or host.commands.back() != "STOP": return "closing"
    host.shutdown()
    if host.closed or not host.now_closing: return "early_close"
    host.stopping = false
    if not await _drain() or not host.closed or host.commands.back() != "STOP": return "relaunch"
    return host.failure
