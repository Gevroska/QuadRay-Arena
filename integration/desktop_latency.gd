# SPDX-License-Identifier: GPL-2.0-or-later
extends Label
# One instance per embedded match. Poll, draw and stage on the Godot owner.
# The native device and swapchain own activation, recovery and shutdown.
const STALE_MS := 750
var transport: Callable
var requested := false
var status := ""
var receipts := 0
var _awaiting := true
var _since := -1
var _armed := false
var _withdrawn := false
var _cadence := false
var _closed := false
var _platform: RefCounted = preload("res://video_platform.gd").new()
var _rate := 0
var _due := 0
var _earliest := 0
var _start := 0
var _lead := 0

func setup(control: Callable, enable: bool, display: RefCounted = null) -> void:
    if display and display.has_method("limit_poll"): _platform = display
    transport = control
    requested = enable
    mouse_filter = Control.MOUSE_FILTER_IGNORE
    position = Vector2(12, 8)
    add_theme_color_override("font_outline_color", Color.BLACK)
    add_theme_constant_override("outline_size", 4)
    hide()

func _show_state(value: String, frames: int) -> void:
    if status == value: return
    status = value
    text = "Reflex " + value
    if value not in ["On", "Off"]:
        text += "  (requested %s)" % ("On" if requested else "Off")
    print("QR_DESK_MODE ", value, " frames=", frames, " presented=", receipts)

# Waiting for a packet can cost a whole extra frame when polling at the
# display cap. Limit new draws instead and learn the acquisition delay.
func _pace(rate: int) -> void:
    if rate == _rate: return
    _rate = rate
    _earliest = 0
    _due = 0
    _start = 0
    _lead = mini(6000, floori(500000.0 / maxi(1, rate)))

func draw_due(now: int) -> bool:
    if not _cadence or not _rate: return true
    if now < maxi(_earliest, _due - _lead): return false
    if not _start: _start = now
    return true

func acquired(now: int) -> void:
    if not _start: return
    var period := ceili(1000000.0 / _rate)
    var bound := mini(15000, period >> 1)
    var elapsed := clampi(now - _start, 0, bound)
    _lead = clampi((_lead * 7 + elapsed) >> 3, 0, bound)
    if not _due or now > _due + bound: _due = now
    # Do not burst two draws together if a packet arrives near the deadline.
    _earliest = now + (period >> 1)
    _due += period
    _start = 0

func _restore() -> void:
    if _cadence:
        RenderingServer.render_loop_enabled = true
        _cadence = false
    _pace(0)
    _platform.limit_poll(0)

func close() -> void:
    _restore()
    _closed = true
    transport = Callable()

func _unavailable(frames: int) -> void:
    _show_state("Unavailable", frames)
    close()

func poll(frames: int, suspended: bool, now: int) -> void:
    visible = not suspended
    if _closed: return
    var reply: String = transport.call("REFLEX POLL")
    var fields := reply.split(" ", false)
    if (fields.size() != 4 or not fields[0].is_valid_int() or fields[0].to_int() < receipts
            or fields[1] not in ["0","1"] or fields[2] not in ["0","1"] or fields[3] != "1"):
        _unavailable(frames)
        return
    var count := fields[0].to_int()
    var fresh := count > receipts
    receipts = count
    if suspended:
        if _cadence:
            # The menu can keep receiving packets without submitting a draw.
            # Withdraw demand once. Older hosts may decline this optional hint.
            # Only a fresh receipt after resume can restore active status.
            if frames >= 100: _withdrawn = transport.call("REFLEX SUSPEND") == "OK"
            RenderingServer.render_loop_enabled = true
            _cadence = false
            _pace(0)
            _platform.limit_poll(0 if _platform.logical_cap() else 60)
        _armed = false
        _awaiting = true
        _since = -1
        return
    if _withdrawn:
        _withdrawn = false
        if transport.call("REFLEX RESUME") != "OK":
            _unavailable(frames)
            return
    if _since < 0: _since = now
    if fields[1] != "1" or (fields[2] == "1") != requested:
        _awaiting = true
    elif fresh and _armed:
        _awaiting = false
        _since = now
    var previous := status
    if frames >= 45: _pace(_platform.logical_cap())
    # A slow custom cap can intentionally leave a second between receipts.
    var timeout := STALE_MS + (ceili(1000.0 / _rate) if _rate else 0)
    if frames < 100 and not _armed:
        _show_state("Warming up", frames)
        _since = now
    elif now - _since >= timeout:
        _awaiting = true
        _show_state("Tracking lost" if receipts else "Waiting for driver", frames)
    elif _awaiting:
        _show_state("Waiting", frames)
    else:
        _show_state("On" if requested else "Off", frames)
    # The simulation clock and VSync stay independent of host polling.
    if frames >= 45:
        _platform.limit_poll(1000)
        _cadence = true
        # A stalled simulation cannot supply a new scene for the warning.
        # Allow one status-only refresh on loss, then wait for fresh draws.
        RenderingServer.render_loop_enabled = status != previous and status in ["Tracking lost", "Waiting for driver"]

func previous_scene() -> int:
    # Query only for the packet just copied on the main thread. The paired
    # receiver must have accounted for every older packet it discarded.
    if _closed or not _cadence or not transport.is_valid(): return 0
    var reply: String = transport.call("REFLEX PREVIOUS")
    return reply.to_int() if reply.is_valid_int() else 0

func before_draw() -> void:
    if _cadence: RenderingServer.render_loop_enabled = true

func submitted(frames: int, camera: bool, packet: PackedByteArray, recorded: bool) -> void:
    if not _cadence: return
    if not recorded:
        _unavailable(frames)
        return
    if frames < 100 or not camera: return
    var result: String = transport.call("REFLEX %d %d %d" % [
            packet.decode_u32(52), packet.decode_u32(56), int(requested)])
    if result == "OK":
        _armed = true
    elif result == "SKIP":
        # A late receipt may belong to the previous scene. Require another
        # accepted submission without extending the existing stale deadline.
        _armed = false
        _awaiting = true
    else:
        _unavailable(frames)
