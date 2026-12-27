# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

const Display := preload("res://display.gd")
const Session := preload("res://video_session.gd")
const Platform := preload("res://video_platform.gd")
const Profile := preload("res://profile.gd")
const SMALL := {"primary": false, "size": Vector2i(1280, 720), "usable": Vector2i(1280, 680), "hz": 60}
const BIG := {"primary": true, "size": Vector2i(2560, 1440), "usable": Vector2i(2560, 1400), "hz": 144}
const REQUEST := {"monitor": 1, "mode": 2, "width": 1280, "height": 720, "fps": 137, "sync": 0}
var failed := false

class Adapter:
    extends RefCounted
    var live := [SMALL, BIG]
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

func check(condition: bool, label: String) -> void:
    if not condition:
        failed = true
        push_error("Display check failed: " + label)

func _initialize() -> void:
    var dir := OS.get_environment("QR_SLOT_TEST").path_join("display-check")
    if not Profile._valid_root(dir) or DirAccess.make_dir_absolute(dir) != OK:
        quit(2)
        return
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
    check(not Display.supports(invalid, adapter.live), "decorations need space")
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
