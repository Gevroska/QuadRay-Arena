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
var _cadence := false
var _closed := false
var _poll_limit := 0

func setup(control: Callable, enable: bool) -> void:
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

func _limit_poll(limit: int) -> void:
    # A display change supersedes a temporary limit. Never replace a
    # nonzero player cap or restore a limit we no longer own.
    if Engine.max_fps != _poll_limit: _poll_limit = 0
    if Engine.max_fps == _poll_limit and limit != _poll_limit:
        Engine.max_fps = limit
        _poll_limit = limit

func _restore() -> void:
    if _cadence:
        RenderingServer.render_loop_enabled = true
        _cadence = false
    _limit_poll(0)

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
            RenderingServer.render_loop_enabled = true
            _cadence = false
            _limit_poll(60)
        _armed = false
        _awaiting = true
        _since = -1
        return
    if _since < 0: _since = now
    if fields[1] != "1" or (fields[2] == "1") != requested:
        _awaiting = true
    elif fresh and _armed:
        _awaiting = false
        _since = now
    var previous := status
    if frames < 100 and not _armed:
        _show_state("Warming up", frames)
        _since = now
    elif now - _since >= STALE_MS:
        _awaiting = true
        _show_state("Tracking lost" if receipts else "Waiting for driver", frames)
    elif _awaiting:
        _show_state("Waiting", frames)
    else:
        _show_state("On" if requested else "Off", frames)
    # Poll the simulation between presents. Leave the user's cap, VSync
    # and simulation clock alone. Limit only the otherwise uncapped poll.
    if frames >= 45:
        _limit_poll(1000)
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
    elif result != "SKIP":
        _unavailable(frames)
