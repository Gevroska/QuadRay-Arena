# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

const Display := preload("res://display.gd")
const Session := preload("res://video_session.gd")
const Platform := preload("res://video_platform.gd")
const Profile := preload("res://profile.gd")
const SMALL := {"primary": false, "size": Vector2i(1280, 720), "usable": Vector2i(1280, 680), "hz": 60}
const BIG := {"primary": true, "size": Vector2i(2560, 1440), "usable": Vector2i(2560, 1400), "hz": 144}
const ODD := {"primary": true, "size": Vector2i(1919, 1079), "usable": Vector2i(1880, 1040), "hz": 75}
const REQUEST := {"monitor": 1, "mode": 2, "width": 1280, "height": 720, "fps": 137, "sync": 0}
var failed := false

class Adapter:
    extends RefCounted
    var live := [SMALL, BIG]
    var launch_sync := 1

    func initial_sync() -> int:
        return launch_sync

    var shown := Display.DEFAULTS.duplicate()
    var rejected := false
    var calls := 0

    func screens() -> Array:
        return live.duplicate(true)

    func apply(values: Dictionary) -> bool:
        calls += 1
        shown = values.duplicate()
        return not rejected or values == Display.DEFAULTS

    func matches(values: Dictionary) -> bool:
        return shown == values

# Exercise the real protocol and lease code without a window or OS calls.
class TimingAdapter extends "res://video_platform.gd":
    func initial_sync() -> int:
        return 1

    var original := [Vector3i(1280, 720, 60), Vector3i(2560, 1440, 144)]
    var live := original.duplicate()
    var commands: Array[String] = []
    var deny_restore := false
    var deny_set := false
    var ignore_set := false
    var shown := Display.DEFAULTS.duplicate()

    func _init() -> void:
        transport = command

    func command(text: String) -> String:
        if text == "DISPLAY_RELEASE":
            commands.append(text)
            if deny_restore: return "DISPLAY_RESTORE"
            live = original.duplicate()
            return "READY"
        var args := text.split(" ")
        var i := 0 if args[1] == "0" else 1
        var mode: Vector3i = live[i]
        if args[3].to_int() != mode.x or args[4].to_int() != mode.y:
            return "DISPLAY_UNAVAILABLE"
        if args[0] == "DISPLAY_MODES":
            return "MODES %d 1280 720 60 1280 720 120 2560 1440 144" % mode.z
        commands.append(text)
        if deny_set: return "DISPLAY_UNAVAILABLE"
        if not ignore_set:
            live[i] = Vector3i(args[5].to_int(), args[6].to_int(), args[7].to_int())
        return "READY"

    func screens() -> Array:
        var result := []
        for i in live.size():
            var mode: Vector3i = live[i]
            var size := Vector2i(mode.x, mode.y)
            result.append(_describe({"size": size, "usable": size - Vector2i(0, 40),
                    "position": Vector2i(1280 * i, 0), "hz": mode.z, "primary": i == 1}, i))
        return result

    func apply(values: Dictionary) -> bool:
        var i := Display.index(values, screens())
        if i < 0 or not _switch(values, i):
            release()
            return false
        shown = values.duplicate()
        return true

    func matches(values: Dictionary) -> bool:
        var current := screens()
        var i := Display.index(values, current)
        return i >= 0 and shown == values and _timing_matches(values, i, current[i])

func check(condition: bool, label: String) -> void:
    if not condition:
        failed = true
        push_error("Display check failed: " + label)

class StageProbe:
    extends Platform
    var moves: Array = []

    func _finish_move(monitor: int, rect: Rect2i) -> void:
        moves.append([monitor, rect])

func _window_choices() -> void:
    for screen: Dictionary in [SMALL, BIG, ODD]:
        var choices := Display.window_sizes(screen)
        check(choices.back() == screen.size and choices.count(screen.size) == 1, "one native size")
        for size: Vector2i in choices:
            check(size == screen.size or (size in Display.SIZES and size.x + 32 <= screen.usable.x
                    and size.y + 64 <= screen.usable.y), "smaller windows leave room for decorations")
    check(Display.window_sizes({}).is_empty()
            and Display.window_sizes({"size": Vector2i(640, 360), "usable": Vector2i(641, 360)}).is_empty(),
            "exclude impossible screen geometry")
    var screen := Rect2i(Vector2i(-1919, 12), ODD.size)
    var usable := Rect2i(screen.position + Vector2i(39, 39), ODD.usable)
    var offset := Rect2i(screen.position + Vector2i.ONE, screen.size)
    var probe := StageProbe.new()
    probe._stage_move(0, screen, 10)
    probe.settle_window(13)
    check(probe.moves.is_empty(), "wait for style and size notifications")
    probe._stage_move(1, usable, 13)
    probe.settle_window(14)
    check(probe.moves.is_empty(), "superseded move cannot run after revert")
    probe.settle_window(17)
    probe.settle_window(18)
    check(probe.moves == [[1, usable]], "one final move for the current placement")
    probe._stage_move(0, screen, 20)
    probe.release()
    probe.settle_window(50)
    check(probe.moves.size() == 1, "shutdown cancels pending placement")
    check(Platform.window_fits(ODD.size, true, screen, screen, usable)
            and not Platform.window_fits(ODD.size, false, screen, screen, usable)
            and not Platform.window_fits(ODD.size, true, offset, screen, usable),
            "native window must be frameless and aligned to the monitor")
    var client := Vector2i(1280, 720)
    var frame := Rect2i(usable.position, client + Vector2i(32, 64))
    check(Platform.window_fits(client, false, frame, screen, usable)
            and not Platform.window_fits(client, true, frame, screen, usable), "restore decorations")
    frame.position.y -= 1
    check(not Platform.window_fits(client, false, frame, screen, usable), "clipped title bar")

func _native_restore(dir: String) -> void:
    var adapter := Adapter.new()
    adapter.live = [SMALL, ODD]
    var full := REQUEST.duplicate()
    full.width = ODD.size.x
    full.height = ODD.size.y
    var session := Session.new(adapter)
    session.open(dir, false, 0)
    session.begin(full, 100)
    adapter.shown.mode = 1
    session.keep(200)
    check(adapter.shown == Display.DEFAULTS and session.trial.is_empty()
            and DirAccess.get_files_at(dir).is_empty(), "reject promotion to exclusive fullscreen")
    session.begin(full, 300)
    session.keep(400)
    var restored := Session.new(adapter)
    restored.open(dir, false, 500)
    check(restored.current == full and adapter.shown == full, "restore odd monitor size from disk")
    restored.begin(REQUEST, 3000)
    restored.cancel(3100)
    check(adapter.shown == full, "revert smaller window to full-size window")
    adapter.live = [SMALL, BIG]
    var moved := Session.new(adapter)
    moved.open(dir, false, 4000)
    check(moved.current == Display.safe(adapter.live) and moved.writable,
            "unsupported saved native size falls back without invalidating the bank")
    adapter.live = [SMALL, ODD]
    var reconnected := Session.new(adapter)
    reconnected.open(dir, false, 5000)
    check(reconnected.current == full, "reconnect retains the original native size")

func _exclusive(dir: String) -> void:
    var backend := TimingAdapter.new()
    var choice := REQUEST.duplicate()
    choice.mode = 1
    choice.hz = 120
    for bad in [true, -1, 1, 1001, 120.0, "120", 1 << 32]:
        var invalid := choice.duplicate()
        invalid.hz = bad
        check(not Display.valid(invalid), "strict optional timing")
    for reply in ["", "DISPLAY_UNAVAILABLE", "MODES 60", "MODES 60 1280 720",
            "MODES 60 1280 720 120", "MODES 60 1280 720 60 1280 720 60",
            "MODES 60 1280 720 120 1280 720 60", "MODES 60 1280 720 +60",
            "MODES 60 1280 720 60 4294968576 720 120"]:
        check(Platform.timings(reply, SMALL.size).is_empty(), "invalid timing table")
    check(not Display.supports(choice, [SMALL, BIG]), "no transport cannot request timings")
    var system := choice.duplicate()
    system.hz = 0
    check(backend.apply(system) and backend.commands.is_empty(), "system timing leaves desktop alone")
    var session := Session.new(backend)
    session.open(dir, false, 0)
    session.begin(choice, 100)
    var screen: Dictionary = backend.screens()[1]
    check(screen.active_mode == Vector3i(1280, 720, 120) and screen.size == BIG.size
            and screen.hz == BIG.hz and not session.poll(2100), "verify new timing against live mode")
    session.keep(2200)
    check(session.current == choice and backend.commands.size() == 1, "keep explicit refresh")
    var next := choice.duplicate()
    next.hz = 60
    session.begin(next, 3000)
    check(backend.commands.back() == "DISPLAY_SET 1280 0 1280 720 1280 720 60",
            "same monitor uses new live dimensions")
    check(session.poll(18000) and backend.matches(choice), "timeout restores old exclusive timing")
    next.monitor = 0
    session.begin(next, 19000)
    check(backend.commands[-2] == "DISPLAY_RELEASE" and backend.matches(next), "release before move")
    session.focus_changed(false, 19500)
    check(session.poll(19500) and session.trial.is_empty() and backend.live == backend.original,
            "focus loss releases trial without reapplying in background")
    session.focus_changed(true, 20000)
    session.poll(20000)
    check(session.poll(22000) and session.available() and backend.matches(choice),
            "resume confirmed timing after focus returns")
    backend.deny_restore = true
    session.focus_changed(false, 23000)
    session.poll(23000)
    session.focus_changed(true, 23100)
    session.poll(23100)
    check(not session.available() and backend.commands.back() == "DISPLAY_RELEASE",
            "failed restore blocks new sets")
    backend.deny_restore = false
    session.poll(24100)
    session.poll(26100)
    check(backend.matches(choice) and session.shutdown() and backend.live == backend.original,
            "release kept lease at shutdown")
    _failed_handoff(dir, choice)
    var reopened := Session.new(backend)
    reopened.open(dir, false, 27000)
    check(reopened.current == choice and backend.matches(choice), "reopen explicit timing")
    reopened.begin(system, 30000)
    check(backend.live == backend.original and backend.matches(system), "return to desktop timing")
    reopened.cancel(31000)
    check(backend.matches(choice) and reopened.shutdown(), "cancel system timing")
    backend.ignore_set = true
    check(not backend.apply(choice) and backend.commands.back() == "DISPLAY_RELEASE",
            "reject false successful set")
    backend.ignore_set = false
    backend.deny_set = true
    check(not backend.apply(choice) and backend.commands.back() == "DISPLAY_RELEASE",
            "release after a failed set")
    backend.deny_set = false
    var changed := Session.new(backend)
    changed.open(dir, false, 32000)
    changed.focus_changed(false, 32100)
    changed.poll(32100)
    backend.live[1] = Vector3i(1280, 720, 60)
    changed.focus_changed(true, 33000)
    changed.poll(33000)
    check(changed.current == Display.safe(backend.screens()) and backend.commands.back() == "DISPLAY_RELEASE",
            "do not override a changed desktop on focus regain")

func _failed_handoff(dir: String, choice: Dictionary) -> void:
    var backend := TimingAdapter.new()
    var session := Session.new(backend)
    session.open(dir, false, 0)
    check(backend.matches(choice), "campaign starts with the saved timing")
    backend.commands.clear()
    backend.deny_restore = true
    check(not session.prepare_handoff() and not session.available(), "failed release keeps the window open")
    session.focus_changed(false, 100)
    session.poll(100)
    session.begin(choice, 200)
    session.poll(1099)
    check(backend.commands == ["DISPLAY_RELEASE", "DISPLAY_RELEASE"] and session.trial.is_empty(),
            "limit release retries and block new previews")
    backend.deny_restore = false
    session.poll(1100)
    check(backend.live == backend.original and not session.available() and backend.shown == choice
            and not session.prepare_handoff(),
            "release in the background without placing the window")
    session.focus_changed(true, 1200)
    session.poll(1200)
    check(not session.available() and backend.matches(Display.safe(backend.screens()))
            and not session.prepare_handoff(),
            "require readback of a safe window after a rejected handoff")
    check(session.poll(3200) and session.available() and backend.commands.size() == 3,
            "resume display polling without a new exclusive request")
    var stored := Profile.new()
    check(stored.open_display(dir) == OK and stored.settings == choice and session.prepare_handoff(),
            "a later handoff succeeds without replacing the saved timing")

func _check_polling() -> void:
    var saved := Engine.max_fps
    var display := Platform.new()
    var host := preload("res://desktop_latency.gd").new()
    var report := {"count": 0, "suspensions": 0, "resumes": 0}
    var transport := func(command: String) -> String:
        if command == "REFLEX RESUME":
            report.resumes += 1
            return "OK"
        if command == "REFLEX SUSPEND":
            report.suspensions += 1
            return "OK" if report.suspensions == 1 else "SKIP"
        return "%d 1 1 1" % report.count if command == "REFLEX POLL" else "OK"
    host.setup(transport, true, display)
    display.apply_cap(0)
    host.poll(46, false, 100)
    check(not display.logical_cap() and Engine.max_fps == 1000, "uncapped during polling")
    display.apply_cap(1000)
    display.limit_poll(0)
    check(display.logical_cap() == 1000, "explicit cap takes over identical poll rate")
    display.apply_cap(30)
    host.poll(47, false, 101)
    check(display.logical_cap() == 30 and Engine.max_fps == 1000 and host.draw_due(100000),
            "draw rate independent of polling")
    host.acquired(106000)
    check(not host.draw_due(120000) and host.draw_due(134000), "polls do not trigger extra draws")
    host.acquired(200000)
    check(not host.draw_due(201000), "no catch-up after a stall")
    host.poll(48, true, 201)
    check(Engine.max_fps == 30 and host.draw_due(201001), "pause restores the display cap")
    display.apply_cap(100)
    host.poll(49, false, 202)
    check(host.draw_due(202000), "resume resets deadline")
    host.acquired(207000)
    check(host.draw_due(212000), "learned acquisition delay")
    host.acquired(222000)
    check(not host.draw_due(222001) and host.draw_due(227000), "no burst after late packet")
    display.apply_cap(0)
    host.poll(50, true, 223)
    check(not display.logical_cap() and Engine.max_fps == 60, "temporary pause rate")
    display.apply_cap(60)
    check(display.logical_cap() == 60, "explicit pause cap")
    display.apply_cap(1)
    host.poll(100, false, 230)
    var packet := PackedByteArray()
    packet.resize(64)
    host.submitted(100, true, packet, true)
    report.count = 1
    host.poll(101, false, 240)
    host.poll(101, false, 990)
    check(host.status == "On" and not RenderingServer.render_loop_enabled, "allow a slow capped frame")
    host.poll(101, false, 1990)
    check(host.status == "Tracking lost", "still detect a stalled driver")
    report.count = 2
    host.poll(102, false, 2000)
    check(host.status == "On", "fresh receipt recovers tracking")
    check(report.suspensions == 0, "no active grant during warm-up pauses")
    for cycle in [1, 2]:
        var start: int = 2000 + cycle * 100
        host.poll(102, true, start)
        host.poll(102, true, start + 1)
        check(report.suspensions == cycle and Engine.max_fps == 1, "one suspension per menu")
        report.count += 1
        host.poll(102, false, start + 2)
        check(report.resumes == 1, "resume only an acknowledged withdrawal")
        check(host.status == "Waiting", "late pre-pause receipt cannot resume tracking")
        host.submitted(102, true, packet, true)
        host.poll(103, false, start + 3)
        check(host.status == "Waiting", "resume needs a fresh presentation")
        report.count += 1
        host.poll(104, false, start + 4)
        check(host.status == "On", "resume also works with a legacy host")
    host.close()
    host.free()
    check(Engine.max_fps == 1, "shutdown restores cap")
    for failure in ["REFLEX POLL", "REFLEX RESUME"]:
        var test := preload("res://desktop_latency.gd").new()
        var state := {"paused": false}
        var unavailable := func(command: String) -> String:
            if command == "REFLEX SUSPEND": state.paused = true
            if state.paused and command == failure: return "FAULT"
            return "0 0 0 1" if command == "REFLEX POLL" else "OK"
        test.setup(unavailable, true, display)
        test.poll(100, false, 100)
        test.poll(100, true, 200)
        test.poll(100, false, 300)
        check(test.status == "Unavailable" and test.draw_due(300000) and
                RenderingServer.render_loop_enabled and Engine.max_fps == 1,
                "failed suspension transport restores ordinary rendering")
        test.free()
    display.apply_cap(saved)

func _first_edit(dir: String) -> void:
    var adapter := Adapter.new()
    for initial in [1, 0]:
        adapter.launch_sync = initial
        var session := Session.new(adapter)
        session.open(dir, false, 0)
        check(session.current.sync == initial and not adapter.calls, "preserve launch sync without applying defaults")
        if initial: continue
        var draft := session.current.duplicate()
        draft.fps = 30
        session.begin(draft, 1)
        check(adapter.shown.sync == 0, "editing FPS leaves startup VSync off")
        session.cancel(2)
        check(adapter.shown.sync == 0 and not adapter.shown.fps, "cancel restores launch state")
        session.begin(draft, 3)
        session.keep(3000)
        adapter.launch_sync = 1
        var reopened := Session.new(adapter)
        reopened.open(dir, false, 4000)
        check(reopened.current == draft and adapter.shown == draft, "saved settings override launch state")
        adapter.launch_sync = 0
        var safe := Session.new(adapter)
        safe.open(dir, true, 5000)
        check(safe.current == Display.safe(adapter.live) and safe.current.sync == 1, "safe start takes precedence")

func _initialize() -> void:
    var dir := OS.get_environment("QR_SLOT_TEST").path_join("display-check")
    if not Profile._valid_root(dir) or DirAccess.make_dir_absolute(dir) != OK:
        quit(2)
        return
    var first := dir.path_join("first")
    if DirAccess.make_dir_absolute(first) != OK:
        quit(2)
        return
    _check_polling()
    _first_edit(first)
    _window_choices()
    var native_dir := dir.path_join("native")
    if DirAccess.make_dir_absolute(native_dir) != OK:
        quit(2)
        return
    _native_restore(native_dir)
    var timing_dir := dir.path_join("timing")
    if DirAccess.make_dir_absolute(timing_dir) != OK:
        quit(2)
        return
    _exclusive(timing_dir)
    check(Platform.window_mode(Display.DEFAULTS.mode) == DisplayServer.WINDOW_MODE_FULLSCREEN
            and Platform.window_mode(1) == DisplayServer.WINDOW_MODE_EXCLUSIVE_FULLSCREEN
            and Platform.window_mode(2) == DisplayServer.WINDOW_MODE_WINDOWED,
            "borderless desktop, exclusive fullscreen and windowed use separate platform modes")
    var backend := Platform.new()
    if DisplayServer.get_name() == "headless":
        check(backend.screens().is_empty() and not backend.apply(REQUEST) and not backend.matches(REQUEST),
                "headless adapter must not change the desktop")
    var adapter := Adapter.new()
    check(Display.index(Display.DEFAULTS, adapter.live) == 1, "primary is not necessarily screen zero")
    check(Display.supports(REQUEST, adapter.live), "window fits")
    check(not Display.valid_screens([SMALL]) and not Display.valid_screens([BIG, BIG])
            and not Display.valid_screens([{}]) and not Display.valid_screens([]), "bad enumeration")
    var invalid := REQUEST.duplicate()
    invalid.monitor = 0
    check(Display.supports(invalid, adapter.live), "full-size window on a standard monitor")
    invalid.height = 719
    check(not Display.supports(invalid, adapter.live), "reject unlisted size short of native")
    invalid.height = 800
    check(not Display.supports(invalid, adapter.live), "reject oversized preset")
    for value in [-1, 0, 2147483648]:
        invalid.width = value
        check(not Display.valid(invalid), "reject invalid dimensions before Vector2i conversion")
    for field in REQUEST:
        invalid = REQUEST.duplicate()
        invalid[field] = float(invalid[field])
        check(not Display.valid(invalid), "strict integer " + field)
        invalid[field] = REQUEST[field] + (1 << 32)
        check(not Display.valid(invalid), "wide input " + field)
    for limit in [0, 1, 23, 30, 59, 137, 144, 239, 481, 999, 1000]:
        var custom := REQUEST.duplicate()
        custom.fps = limit
        check(Display.supports(custom, adapter.live), "accept custom frame cap %d" % limit)
    for limit in [-1, 1001, 2147483647, true, 137.0, "137"]:
        var bad_cap := REQUEST.duplicate()
        bad_cap.fps = limit
        check(not Display.valid(bad_cap), "invalid frame cap")
    var session := Session.new(adapter)
    session.open(dir, false, 0)
    check(session.writable and adapter.calls == 0, "default launch does not touch the window")
    session.begin(invalid, 100)
    check(adapter.calls == 0 and session.trial.is_empty(), "invalid preview")
    var draft := REQUEST.duplicate()
    session.begin(draft, 200)
    draft.width = 640
    session.begin(Display.DEFAULTS, 201)
    check(adapter.shown == REQUEST and session.seconds(200) == 15 and session.seconds(15199) == 1,
            "one isolated preview")
    check(not session.poll(15199), "before deadline")
    session.keep(15200)
    check(session.trial.is_empty() and adapter.shown == Display.DEFAULTS
            and DirAccess.get_files_at(dir).is_empty(), "keep exactly at deadline reverts without writing")
    session.begin(REQUEST, 20000)
    adapter.shown.width = 1216
    check(not session.poll(21999) and session.poll(22000) and adapter.shown == Display.DEFAULTS,
            "reject a silently adjusted window after settling")
    session.begin(REQUEST, 25000)
    adapter.shown.fps = 60
    session.keep(25001)
    check(adapter.shown == Display.DEFAULTS and session.trial.is_empty(), "no early unverified keep")
    session.begin(REQUEST, 30000)
    adapter.live = [BIG]
    session.keep(31000)
    check(adapter.shown == Display.DEFAULTS and session.trial.is_empty(), "unplug before keep")
    adapter.live = [SMALL, BIG]
    adapter.rejected = true
    session.begin(REQUEST, 35000)
    check(adapter.shown == Display.DEFAULTS and session.trial.is_empty(), "partially applied failure")
    adapter.rejected = false
    session.begin(REQUEST, 40000)
    session.keep(41000)
    var restored := Session.new(adapter)
    restored.open(dir, false, 42000)
    check(restored.current == REQUEST and adapter.shown == REQUEST, "reopen committed display")
    restored.begin(Display.DEFAULTS, 43000)
    check(restored.poll(58000) and adapter.shown == REQUEST, "timeout restores nondefault state")
    var safe := Session.new(adapter)
    safe.open(dir, true, 60000)
    check(safe.current == Display.safe(adapter.live) and safe.current.mode == 2, "forced safe launch")
    var another := Session.new(adapter)
    another.open(dir, false, 64000)
    check(another.current == REQUEST, "safe restart did not replace the bank")
    another.begin(Display.DEFAULTS, 65000)
    session.begin(Display.DEFAULTS, 66000)
    session.keep(67000)
    another.keep(68000)
    check(another.current == REQUEST and adapter.shown == REQUEST and another.message.contains("save"),
            "stale bank cannot commit a preview")
    var latest := Profile.new()
    check(latest.open_display(dir) == OK and latest.settings == Display.DEFAULTS, "stale writer preserved bank")
    adapter.live = [BIG]
    restored.begin(Display.DEFAULTS, 70000)
    restored.cancel(71000)
    check(adapter.shown == Display.safe(adapter.live), "rollback target disconnected")
    adapter.live = [SMALL, BIG]
    var hot := Session.new(adapter)
    hot.open(dir, false, 80000)
    hot.begin(REQUEST, 83000)
    adapter.live = []
    hot.cancel(83500)
    check(hot.trial.is_empty() and not hot.available(), "no monitor during rollback")
    hot.keep(83600)
    adapter.live = [SMALL, BIG]
    hot.poll(85000)
    hot.begin(REQUEST, 85100)
    check(hot.trial.is_empty() and not hot.available() and adapter.shown == Display.DEFAULTS,
            "restore automatically before new previews")
    check(hot.poll(87000) and hot.available(), "resume only after readback")
    hot.begin(REQUEST, 88000)
    hot.keep(88500)
    adapter.live = [BIG]
    check(hot.poll(92000) and adapter.shown == Display.safe(adapter.live), "idle disconnect")
    var unplugged := Session.new(adapter)
    adapter.live = []
    unplugged.open(dir, true, 95000)
    check(not unplugged.available(), "safe launch while disconnected")
    adapter.live = [BIG]
    unplugged.poll(97000)
    check(unplugged.poll(99000) and unplugged.available() and adapter.shown.mode == 2,
            "safe launch remains windowed after reconnect")
    if not failed: print("QR_DISPLAY_OK")
    quit(1 if failed else 0)
