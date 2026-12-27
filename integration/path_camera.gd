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

var params := PackedByteArray()
var poses := PackedByteArray()
var jitter := Vector2.ZERO
var reset := true

var _generation := 0
var _frame := 0
var _pending := false
var _phase := 0
var _input_extent := Vector2i.ZERO
var _output_extent := Vector2i.ZERO
var _continuity := -1
var _time_ms := 0
var _eye := Vector3.ZERO
var _axes := Basis.IDENTITY
var _projection := Vector3.ZERO
var _clip := PackedByteArray()

func discard() -> void:
    # Keep sequence watermarks. A failed submission cannot be replayed.
    _pending = false
    _clip = PackedByteArray()
    params = PackedByteArray()
    poses = PackedByteArray()
    jitter = Vector2.ZERO
    reset = true

func _reject() -> bool:
    discard()
    return false

func commit(frame: int) -> bool:
    if not _pending or frame != _frame: return _reject()
    _pending = false
    return true

# latency::History uses eight phases times the squared output/input ratio.
# Omit both extents only for native callers that discard on resize themselves.
static func _period(input_extent: Vector2i, output_extent: Vector2i) -> int:
    if input_extent == output_extent:
        if input_extent == Vector2i.ZERO: return NATIVE_PHASES
        if (input_extent.x < 1 or input_extent.y < 1
                or input_extent.x > MAX_SIDE or input_extent.y > MAX_SIDE):
            return 0
        return NATIVE_PHASES
    if input_extent != Vector2i(1280, 720): return 0
    if output_extent == Vector2i(2560, 1440): return 32
    if output_extent == Vector2i(3840, 2160): return 72
    return 0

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

func _cut(time_ms: int, eye: Vector3, axes: Basis, projection: Vector3) -> bool:
    # refdef.time is a signed millisecond sample carried as a uint32.
    if (_time_ms < 0 or time_ms > 0x7fffffff or time_ms <= _time_ms
            or time_ms - _time_ms > MAX_STEP_MS or projection != _projection
            or eye.distance_squared_to(_eye) > MAX_STEP_UNITS * MAX_STEP_UNITS):
        return true
    # Trace of the relative rotation is 1 + 2*cos(angle). Include roll cuts.
    return axes.x.dot(_axes.x) + axes.y.dot(_axes.y) + axes.z.dot(_axes.z) <= 2.0

# Standalone callers may omit continuity to use only the camera heuristics.
# A transport value of zero never authorizes reuse, even after another zero.
func prepare(generation: int, frame: int, time_ms: int, camera: PackedByteArray,
        planes: Vector2, world_count: int, moving_count: int,
        input_extent: Vector2i = Vector2i.ZERO, output_extent: Vector2i = Vector2i.ZERO,
        continuity: int = -1) -> bool:
    var period := _period(input_extent, output_extent)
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
    reset = (_clip.is_empty() or generation != _generation or frame != _frame + 1
            or continuity == 0 or continuity != _continuity
            or input_extent != _input_extent or output_extent != _output_extent
            or _cut(time_ms, eye, axes, projection))
    _phase = 1 if reset else _phase % period + 1
    jitter = _halton(_phase)

    # latency::PreviousPose. No stable actor/triangle identity is available
    # in this stream, so every dynamic correspondence stays invalid.
    if poses.resize(moving_count * 48) != OK: return _reject()
    poses.fill(0)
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
    _continuity = continuity
    _time_ms = time_ms
    _eye = eye
    _axes = axes
    _projection = projection
    _clip = current
    _pending = true
    return true
