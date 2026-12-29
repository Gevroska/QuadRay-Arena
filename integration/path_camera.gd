# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# One render-thread owner per view and session. Borrow the outputs read-only
# between prepare and commit. Call discard on any failed pass or explicit cut
# (respawn, teleport, seek, same-size mode change). Never tick the simulation.
const MAX_TRIANGLES := 1048576
const MAX_STEP_MS := 250
const MAX_STEP_UNITS := 128.0
const MAX_SIDE := 16384
const NATIVE_PHASES := 8
const BRUSH_VERSION := 0x51525001
const PICKUP_VERSION := 0x51525002
const TRIANGLE_BYTES := 120
const VERTEX_BYTES := 40

var params := PackedByteArray()
var poses := PackedByteArray()
var jitter := Vector2.ZERO
var reset := true
# First applicable gate, for aggregate diagnostics only. No timing or camera data.
var history_reason: StringName = &"first"

var _generation := 0
var _frame := 0
var _pending := false
var _phase := 0
var _input_extent := Vector2i.ZERO
var _output_extent := Vector2i.ZERO
var _negotiated := false
var _fixed_grid := false
var _continuity := -1
var _time_ms := 0
var _eye := Vector3.ZERO
var _axes := Basis.IDENTITY
var _projection := Vector3.ZERO
var _clip := PackedByteArray()

# Committed history owns rebased vertices of tracked inline models and pickups.
# Borrow the immutable actor packet until commit, with byte ranges [begin, end).
var _brush_meshes: Dictionary[int, PackedByteArray] = {}
var _brush_serial := 0
var _brush_snapshot := 0
var _pending_actors := PackedByteArray()
var _pending_ranges: Dictionary[int, Vector2i] = {}

func discard() -> void:
    # Keep sequence watermarks. A failed submission cannot be replayed.
    _pending = false
    _clip = PackedByteArray()
    _brush_meshes.clear()
    _brush_serial = 0
    _brush_snapshot = 0
    _pending_actors = PackedByteArray()
    _pending_ranges.clear()
    params = PackedByteArray()
    poses = PackedByteArray()
    jitter = Vector2.ZERO
    reset = true
    history_reason = &"discard"

func _reject() -> bool:
    discard()
    return false

func commit(frame: int) -> bool:
    if not _pending or frame != _frame: return _reject()
    _brush_meshes.clear()
    for key in _pending_ranges:
        var span := _pending_ranges[key]
        var mesh := _pending_actors.slice(span.x, span.y)
        if mesh.size() != span.y - span.x: return _reject()
        _brush_meshes[key] = mesh
    _pending_actors = PackedByteArray()
    _pending_ranges.clear()
    _pending = false
    return true

# latency::History uses eight phases times the squared output/input ratio.
# Omit both extents only for native callers that discard on resize themselves.
static func _period(input_extent: Vector2i, output_extent: Vector2i, negotiated := false) -> int:
    const Images := preload("res://reconstruction_images.gd")
    if not negotiated and input_extent == output_extent:
        if input_extent == Vector2i.ZERO: return NATIVE_PHASES
        if (input_extent.x < 1 or input_extent.y < 1
                or input_extent.x > MAX_SIDE or input_extent.y > MAX_SIDE):
            return 0
        return NATIVE_PHASES
    if not Images.valid_extents(input_extent, output_extent, negotiated): return 0
    var ratio := float(output_extent.x) / input_extent.x
    return roundi(NATIVE_PHASES * ratio * ratio)

static func _halton(index: int) -> Vector2:
    var digits := Vector2i(index, index)
    var step := Vector2.ONE
    var sample := Vector2.ZERO
    # Positive raster offsets in input pixels, right and down. Both the
    # primary ray and the sky reprojection subtract this same offset.
    while digits != Vector2i.ZERO:
        step /= Vector2(2, 3)
        sample += step * Vector2(digits.x % 2, digits.y % 3)
        digits /= Vector2i(2, 3)
    return sample - Vector2(0.5, 0.5)

static func _vector(camera: PackedByteArray, offset: int) -> Vector3:
    return Vector3(camera.decode_float(offset), camera.decode_float(offset + 4),
            camera.decode_float(offset + 8))

# QRScene forward, left, up in engine coordinates. As in view_packet.hpp,
# project right, down, forward with positive W and device depth in [0, 1].
static func _matrix(eye: Vector3, axes: Basis, tangents: Vector2, planes: Vector2) -> PackedByteArray:
    var forward := axes.x
    var left := axes.y
    var up := axes.z
    if (not eye.is_finite() or absf(eye.x) > 131072.0 or absf(eye.y) > 131072.0
            or absf(eye.z) > 131072.0
            or not forward.is_normalized() or not left.is_normalized() or not up.is_normalized()
            or absf(forward.dot(left)) > 0.0005 or absf(left.dot(up)) > 0.0005
            or absf(up.dot(forward)) > 0.0005 or not forward.cross(left).is_equal_approx(up)
            or not tangents.is_finite() or tangents.x <= 0.0 or tangents.y <= 0.0
            or tangents.x > 1024.0 or tangents.y > 1024.0
            or not planes.is_finite() or planes.x <= 0.0 or planes.y <= planes.x or planes.y > 524288.0):
        return PackedByteArray()
    var scale := Vector2.ONE / tangents
    var x := Vector4(-left.x, -left.y, -left.z, left.dot(eye)) * scale.x
    var y := Vector4(-up.x, -up.y, -up.z, up.dot(eye)) * scale.y
    var w := Vector4(forward.x, forward.y, forward.z, -forward.dot(eye))
    var depth := Vector2(planes.y / (planes.y - planes.x), -planes.x)
    depth.y *= depth.x
    if depth.y == 0.0 or not Vector2(1.0 / depth.y, -depth.x / depth.y).is_finite():
        return PackedByteArray()
    var z := w * depth.x
    z.w += depth.y
    if not x.is_finite() or not y.is_finite() or not z.is_finite() or not w.is_finite():
        return PackedByteArray()
    return PackedFloat32Array([x.x, y.x, z.x, w.x, x.y, y.y, z.y, w.y,
            x.z, y.z, z.z, w.z, x.w, y.w, z.w, w.w]).to_byte_array()

# A continuous liquid view adds one degree of sine to horizontal FOV
# and subtracts it from vertical FOV. The clock comes from this refdef.
# Classify only the pinned 960 x 540 projection, independently of display
# size. Never change the actual camera, matrices or submitted time.
static func _liquid_sample(x_deg: float, y_deg: float, time_ms: int) -> bool:
    var wave := sin(time_ms * (TAU * 0.4 / 1000.0))
    # Stay conservative around crossings where the dry view is ambiguous.
    if absf(wave) < 0.002: return false
    var base := x_deg - wave
    if base < 1.0 or base > 160.0: return false
    var expected := rad_to_deg(2.0 * atan(tan(deg_to_rad(base) * 0.5) * (9.0 / 16.0)))
    # Allow for single-precision phase arithmetic over long matches.
    return absf(y_deg + wave - expected) <= 0.001

func _continuous_warp(time_ms: int, projection: Vector3) -> bool:
    if _continuity <= 0 or projection.z != _projection.z: return false
    var old_x := rad_to_deg(2.0 * atan(_projection.x))
    var old_y := rad_to_deg(2.0 * atan(_projection.y))
    var x := rad_to_deg(2.0 * atan(projection.x))
    var y := rad_to_deg(2.0 * atan(projection.y))
    var dx := x - old_x
    var dy := y - old_y
    # The sum cancels the warp, so even a small zoom still causes a cut.
    return (dx * dy < 0.0 and maxf(absf(dx), absf(dy)) <= 0.25
            and absf(dx + dy) <= 0.00005
            and _liquid_sample(old_x, old_y, _time_ms)
            and _liquid_sample(x, y, time_ms))

func _motion_reason(time_ms: int, eye: Vector3, axes: Basis, projection: Vector3,
        native_hold: bool) -> StringName:
    # refdef.time is a signed millisecond sample carried as a uint32.
    if _time_ms < 0 or time_ms > 0x7fffffff or time_ms < _time_ms: return &"clock"
    if time_ms - _time_ms > MAX_STEP_MS: return &"time_gap"
    if time_ms == _time_ms:
        # A local pause can freeze the engine clock while new render IDs
        # and stochastic samples continue. Never infer motion on a held tick.
        if (native_hold and time_ms > 0 and eye == _eye and axes == _axes
                and projection == _projection):
            return &"held"
        return &"repeat"
    if projection != _projection and not _continuous_warp(time_ms, projection): return &"projection"
    if eye.distance_squared_to(_eye) > MAX_STEP_UNITS * MAX_STEP_UNITS: return &"position"
    # Trace of the relative rotation is 1 + 2*cos(angle). Include roll cuts.
    if axes.x.dot(_axes.x) + axes.y.dot(_axes.y) + axes.z.dot(_axes.z) <= 2.0: return &"rotation"
    return &"reuse"

# Evaluate the existing grid before a pending SR change can destroy its
# history. Keep this query read-only. Only prepare() advances the camera.
func _history_gate(generation: int, frame: int, continuity: int,
        input_extent: Vector2i, output_extent: Vector2i, previous_presented := 0) -> StringName:
    if _frame == 0: return &"first"
    if generation != _generation: return &"generation"
    if _clip.is_empty(): return &"discard"
    if frame != _frame + 1 and (previous_presented != _frame or frame <= _frame
            or frame - _frame > 9 or continuity <= 0):
        return &"frame_gap"
    if continuity == 0: return &"unknown"
    if continuity != _continuity: return &"identity"
    if input_extent != _input_extent or output_extent != _output_extent: return &"extent"
    return &""

func continues_sr(generation: int, frame: int, time_ms: int, camera: PackedByteArray,
        planes: Vector2, continuity: int, input_extent: Vector2i, output_extent: Vector2i,
        previous_presented := 0) -> bool:
    if (_pending or camera.size() < 56 or continuity <= 0
            or _history_gate(generation, frame, continuity, input_extent, output_extent, previous_presented) != &""):
        return false
    var eye := _vector(camera, 0)
    var axes := Basis(_vector(camera, 12), _vector(camera, 24), _vector(camera, 36))
    var tangents := Vector2(camera.decode_float(48), camera.decode_float(52))
    if _matrix(eye, axes, tangents, planes).is_empty(): return false
    var projection := Vector3(tangents.x, tangents.y, planes.x)
    return _motion_reason(time_ms, eye, axes, projection, false) == &"reuse"

# The producer guarantees complete BSP triangle order within each unique
# inline model. Check the entire range before marking any vertex valid.
func _match_brush(previous: PackedByteArray, actors: PackedByteArray, span: Vector2i) -> void:
    if previous.size() != span.y - span.x: return
    for p in range(0, previous.size(), VERTEX_BYTES):
        # Compare UV, rebased material and tint bitwise. World-space normals
        # can rotate with the brush, just as positions can move.
        if (previous.decode_u64(p + 12) != actors.decode_u64(span.x + p + 12)
                or previous.decode_u64(p + 20) != actors.decode_u64(span.x + p + 20)):
            return
    var dst := span.x / VERTEX_BYTES * 16
    for p in range(0, previous.size(), VERTEX_BYTES):
        poses.encode_u64(dst, previous.decode_u64(p))
        poses.encode_u32(dst + 8, previous.decode_u32(p + 8))
        poses.encode_float(dst + 12, 1.0)
        dst += 16

func _stage_brushes(actors: PackedByteArray, brushes: PackedByteArray,
        moving_count: int, continuity: int, time_delta: int) -> bool:
    if brushes.is_empty():
        return actors.is_empty() or actors.size() == moving_count * TRIANGLE_BYTES
    if (actors.size() != moving_count * TRIANGLE_BYTES or brushes.size() < 16
            or brushes.decode_u32(0) not in [BRUSH_VERSION, PICKUP_VERSION]):
        return false
    var mixed := brushes.decode_u32(0) == PICKUP_VERSION
    var has_pickups := false
    var serial := brushes.decode_u32(4)
    var snapshot := brushes.decode_u32(8)
    var count := brushes.decode_u32(12)
    if (serial < 1 or serial > 0x7fffffff or snapshot < 1 or snapshot > 0x7fffffff
            or count < 1 or count > 255 or brushes.size() != 16 + count * 12):
        return false
    var end := 0
    for p in range(16, brushes.size(), 12):
        var key := brushes.decode_u32(p)
        var first := brushes.decode_u32(p + 4)
        var length := brushes.decode_u32(p + 8)
        if key > 255: has_pickups = true
        if (key < 1 or key > 0x7fffffff or _pending_ranges.has(key) or first < end
                or length < 1 or first + length > moving_count):
            return false
        end = first + length
        _pending_ranges[key] = Vector2i(first, end) * TRIANGLE_BYTES
    if mixed != has_pickups: return false
    if continuity <= 0:
        _pending_ranges.clear()
        return true
    var steps := serial - _brush_serial
    if not reset and time_delta > 0 and _continuity > 0 and steps >= 1 and steps <= 9:
        var native := ClassDB.class_exists(&"QRActorPacketV1")
        var offsets := PackedInt32Array()
        var meshes: Array[PackedByteArray] = []
        for key in _pending_ranges:
            # A pickup token survives only if the producer matched every
            # intervening view. Inline model numbers carry no such proof.
            var paired := steps == 1 and snapshot == _brush_snapshot
            if key > 255:
                paired = (time_delta <= 100 and snapshot >= _brush_snapshot
                        and snapshot - _brush_snapshot <= steps)
            if paired and _brush_meshes.has(key):
                var span := _pending_ranges[key]
                var old := _brush_meshes[key]
                if old.size() != span.y - span.x: continue
                if native:
                    offsets.append(span.x)
                    meshes.append(old)
                else:
                    _match_brush(old, actors, span)
        if not meshes.is_empty():
            var matched: Variant = ClassDB.class_call_static(&"QRActorPacketV1", &"poses",
                    actors, offsets, meshes)
            if not matched is PackedByteArray or matched.size() != poses.size(): return false
            poses = matched
    _pending_actors = actors
    _brush_serial = serial
    _brush_snapshot = snapshot
    return true

# Standalone callers may omit continuity to use only the camera heuristics.
# A transport value of zero never authorizes reuse, even after another zero.
func prepare(generation: int, frame: int, time_ms: int, camera: PackedByteArray,
        planes: Vector2, world_count: int, moving_count: int,
        input_extent: Vector2i = Vector2i.ZERO, output_extent: Vector2i = Vector2i.ZERO,
        continuity: int = -1, actors := PackedByteArray(), brushes := PackedByteArray(),
        fixed_grid := false, negotiated := false, previous_presented := 0) -> bool:
    var period := _period(input_extent, output_extent, negotiated)
    if (period == 0 or _pending or generation <= 0 or generation < _generation or frame <= _frame
            or continuity < -1 or continuity > 0x7fffffff
            or camera.size() < 56 or world_count <= 0 or world_count > MAX_TRIANGLES
            or moving_count < 0 or moving_count > MAX_TRIANGLES):
        return _reject()
    var eye := _vector(camera, 0)
    var axes := Basis(_vector(camera, 12), _vector(camera, 24), _vector(camera, 36))
    var tangents := Vector2(camera.decode_float(48), camera.decode_float(52))
    var current := _matrix(eye, axes, tangents, planes)
    if current.is_empty(): return _reject()
    # Visibility changes zFar during ordinary motion. Retain the exact old
    # matrix instead of rebuilding it with the current clipping range.
    var projection := Vector3(tangents.x, tangents.y, planes.x)
    history_reason = _history_gate(generation, frame, continuity, input_extent, output_extent,
            0 if fixed_grid else previous_presented)
    # DLAA loss changes the sampling route without changing either extent.
    if history_reason == &"" and (negotiated != _negotiated or fixed_grid != _fixed_grid):
        history_reason = &"route"
    if history_reason == &"":
        var native_hold := (time_ms == _time_ms and continuity > 0 and not fixed_grid
                and not negotiated and input_extent != Vector2i.ZERO
                and input_extent == output_extent and current == _clip)
        history_reason = _motion_reason(time_ms, eye, axes, projection, native_hold)
    reset = history_reason != &"reuse" and history_reason != &"held"
    _phase = 1 if reset else _phase % period + 1
    jitter = Vector2.ZERO if fixed_grid else _halton(_phase)

    # latency::PreviousPose. Unsupported meshes and missing ranges stay invalid.
    if poses.resize(moving_count * 48) != OK: return _reject()
    poses.fill(0)
    if not _stage_brushes(actors, brushes, moving_count, continuity, time_ms - _time_ms): return _reject()
    params = current.duplicate()
    params.append_array(current if reset else _clip)
    if params.resize(160) != OK: return _reject()
    params.encode_u32(128, world_count)
    params.encode_u32(132, moving_count)
    params.encode_float(136, jitter.x)
    params.encode_float(140, jitter.y)
    params.encode_u32(144, int(reset))
    params.encode_u32(148, 0)
    params.encode_u64(152, frame)

    # Pending state is inaccessible to the next prepare until commit.
    _generation = generation
    _frame = frame
    _input_extent = input_extent
    _output_extent = output_extent
    _negotiated = negotiated
    _fixed_grid = fixed_grid
    _continuity = continuity
    _time_ms = time_ms
    _eye = eye
    _axes = axes
    _projection = projection
    _clip = current
    _pending = true
    return true
