# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# Copy both path_camera scripts to an empty external project and run
# --headless --path . --script path_camera_check.gd. No RenderingDevice.
const Camera := preload("res://path_camera.gd")
const PLANES := Vector2(1, 32)
const FIRST := Vector2(0, -1.0 / 6.0)
const SECOND := Vector2(-0.25, 1.0 / 6.0)
const INPUT_SIZE := Vector2i(1280, 720)
const PERFORMANCE := Vector2i(2560, 1440)
const ULTRA_PERFORMANCE := Vector2i(3840, 2160)
var _failed := false

func _check(ok: bool, label: String) -> void:
    if not ok:
        _failed = true
        push_error("Path camera check failed for " + label)

static func _camera() -> PackedByteArray:
    return PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 2,1]).to_byte_array()

# Multiply exactly the columns consumed by motion.glsl. Test known points
# independently of the routines that generated the projection.
static func _clip(data: PackedByteArray, offset: int, point: Vector4) -> Vector4:
    var result := Vector4.ZERO
    for column in 4:
        for row in 4:
            result[row] += data.decode_float(offset + 16 * column + 4 * row) * point[column]
    return result

func _resize_continuity() -> void:
    var view := Camera.new()
    var camera := _camera()
    _check(view.prepare(1, 1, 100, camera, PLANES, 1, 0, INPUT_SIZE, PERFORMANCE, 9),
            "SR preflight first frame")
    _check(not view.continues_sr(1, 2, 116, camera, PLANES, 9, INPUT_SIZE, PERFORMANCE),
            "pending camera cannot authorize a resize")
    _check(view.commit(1), "SR preflight commit")
    var saved := view.params.duplicate()
    for fields: Array in [[2, 2, 116, 9], [1, 3, 116, 9], [1, 2, 100, 9],
            [1, 2, 351, 9], [1, 2, 116, 0], [1, 2, 116, 10]]:
        _check(not view.continues_sr(fields[0], fields[1], fields[2], camera, PLANES,
                fields[3], INPUT_SIZE, PERFORMANCE), "reject discontinuous SR camera")
    var cut := camera.duplicate()
    cut.encode_float(0, 129.0)
    _check(not view.continues_sr(1, 2, 116, cut, PLANES, 9, INPUT_SIZE, PERFORMANCE)
            and not view.continues_sr(1, 2, 116, camera, PLANES, 9, INPUT_SIZE, ULTRA_PERFORMANCE)
            and not view.continues_sr(1, 2, 116, camera, Vector2.ZERO, 9, INPUT_SIZE, PERFORMANCE),
            "reject teleport, output change and invalid planes")
    _check(view.continues_sr(1, 2, 116, camera, Vector2(1, 48), 9, INPUT_SIZE, PERFORMANCE)
            and view.params == saved and view.jitter.is_equal_approx(FIRST), "read-only SR preflight")
    _check(view.prepare(1, 2, 116, camera, PLANES, 1, 0, INPUT_SIZE, PERFORMANCE, 9)
            and not view.reset and view.jitter.is_equal_approx(SECOND) and view.commit(2),
            "preflight does not consume history or jitter")
    view.discard()
    _check(not view.continues_sr(1, 3, 132, camera, PLANES, 9, INPUT_SIZE, PERFORMANCE),
            "discarded SR history")

func _motion() -> void:
    var view := Camera.new()
    var camera := _camera()
    var frame := 0x100000003
    _check(view.prepare(1, frame, 100, camera, PLANES, 100, 2), "first frame")
    var data := view.params
    _check(data.size() == 160 and view.poses.size() == 96, "buffer sizes")
    if data.size() != 160: return
    _check(view.reset and data.decode_u32(144) == 1 and data.decode_u32(148) == 0
            and data.decode_u64(152) == frame and data.decode_u32(128) == 100
            and data.decode_u32(132) == 2, "motion ABI and real 64-bit ID")
    _check(view.jitter.is_equal_approx(FIRST) and data.decode_float(136) == view.jitter.x
            and data.decode_float(140) == view.jitter.y, "raster jitter sign and units")
    var previous := data.slice(0, 64)
    _check(previous == data.slice(64, 128), "reset self projection")
    _check(_clip(data, 0, Vector4(1,2,1,1)).is_equal_approx(Vector4(-1,-1,0,1)), "near top left")
    _check(_clip(data, 0, Vector4(32,-64,-32,1)).is_equal_approx(Vector4(32,32,32,32)), "far bottom right")
    _check(view.commit(frame), "first commit")

    camera.encode_float(4, 1)
    camera.encode_float(8, -1)
    _check(view.prepare(1, frame + 1, 116, camera, Vector2(1, 96), 100, 2), "translated eye")
    data = view.params
    if data.size() != 160: return
    _check(not view.reset and data.decode_u32(144) == 0 and data.slice(64, 128) == previous
            and data.decode_float(8) != previous.decode_float(8), "carry previous far plane")
    _check(view.jitter.is_equal_approx(SECOND), "second jitter")
    var point := Vector4(10,0,0,1)
    var now := _clip(data, 0, point)
    var old := _clip(data, 64, point)
    var delta := (old / old.w - now / now.w) * Vector4(640,360,0,0)
    _check(delta.is_equal_approx(Vector4(-32,36,0,0)), "unjittered current to previous pixels")
    var sky := Vector4(1,0,0,0)
    _check(_clip(data, 0, sky).x == 0 and _clip(data, 0, sky).y == 0, "sky has no parallax")
    _check(view.poses.size() == 96 and view.poses.count(0) == 96, "no inferred moving identity")
    _check(view.commit(frame + 1), "second commit")

    var turned := PackedFloat32Array([3,1,-2, 0,1,0, -1,0,0, 0,0,1, 2,1]).to_byte_array()
    _check(view.prepare(1, frame + 2, 132, turned, PLANES, 100, 0) and view.reset
            and view.poses.is_empty(), "turn cut and empty pose pool")
    if view.params.size() != 160: return
    var rotated := _clip(view.params, 0, Vector4(5,5,-1,1))
    _check(rotated.is_equal_approx(Vector4(1,-1,96.0 / 31.0,4)), "translated and rotated basis")

func _cuts() -> void:
    var view := Camera.new()
    var camera := _camera()
    for frame in range(1, 10):
        _check(view.prepare(1, frame, frame * 16, camera, PLANES, 10, 0)
                and view.reset == (frame == 1) and view.commit(frame), "contiguous frame %d" % frame)
        _check(view.jitter.is_equal_approx(FIRST) == (frame == 1 or frame == 9), "native jitter cycle")
    _check(view.prepare(1, 11, 176, camera, PLANES, 10, 0) and view.reset
            and view.jitter.is_equal_approx(FIRST) and view.commit(11), "frame gap")
    _check(view.prepare(2, 12, 192, camera, PLANES, 10, 0) and view.reset and view.commit(12), "new map")
    camera.encode_float(0, 512)
    _check(view.prepare(2, 13, 208, camera, PLANES, 10, 0) and view.reset and view.commit(13), "jump")
    camera.encode_float(52, 0.5)
    _check(view.prepare(2, 14, 224, camera, PLANES, 10, 0) and view.reset and view.commit(14), "FOV")
    var planes := Vector2(2, 32)
    _check(view.prepare(2, 15, 240, camera, planes, 10, 0) and view.reset and view.commit(15), "near")
    var frame := 16
    for stamp: int in [240, 100, 900, -1, 916, 0xffffffff, 932]:
        _check(view.prepare(2, frame, stamp, camera, planes, 10, 0) and view.reset
                and view.commit(frame), "time discontinuity %d" % stamp)
        frame += 1
    _check(view.prepare(2, frame, 948, camera, planes, 10, 0) and not view.reset, "time recovery")

# The local client can resubmit a frozen snapshot during a solo pause.
# Render IDs still advance, and each eligible frame needs fresh jitter.
func _sampled_frames() -> void:
    # Only a complete skip record from this same view permits a native
    # gap. Changing time, identity or projection must still cut history.
    for row in [[4, 1, 150, 7, "reuse"], [10, 1, 150, 7, "reuse"],
            [11, 1, 150, 7, "frame_gap"], [4, 2, 150, 7, "frame_gap"],
            [4, 0, 150, 7, "frame_gap"], [4, 1, 150, 8, "identity"],
            [4, 1, 450, 7, "time_gap"], [4, 1, 150, 0, "frame_gap"]]:
        var view := Camera.new()
        var camera := _camera()
        _check(view.prepare(1, 1, 100, camera, PLANES, 10, 0,
                PERFORMANCE, PERFORMANCE, 7) and view.commit(1), "sampled initial")
        var ready := view.prepare(1, row[0], row[2], camera, PLANES, 10, 0,
                PERFORMANCE, PERFORMANCE, row[3], PackedByteArray(), PackedByteArray(),
                false, false, row[1])
        _check(ready and str(view.history_reason) == row[4] and view.reset == (row[4] != "reuse"),
                "sampled " + str(row))

func _held_native() -> void:
    var view := Camera.new()
    var camera := _camera()
    var resets := 0
    var first := Vector2.ZERO
    var stamp := 100
    for frame in range(1, 353):
        if frame > 206: stamp += 16
        var ready := view.prepare(1, frame, stamp, camera, PLANES, 10, 0,
                PERFORMANCE, PERFORMANCE, 7)
        _check(ready, "held camera accepted")
        if not ready: return
        if view.reset: resets += 1
        var expected := &"first" if frame == 1 else (&"held" if frame <= 206 else &"reuse")
        _check(view.history_reason == expected, "held decision")
        if frame == 1: first = view.jitter
        if frame == 2:
            _check(view.jitter.is_equal_approx(SECOND) and view.jitter != first
                    and view.params.decode_u32(144) == 0
                    and view.params.slice(0, 64) == view.params.slice(64, 128),
                    "held native advances sampling")
        _check(view.commit(frame), "held camera commit")
    print("SYNTHETIC_HELD first_and_repeats=206 frames=352 resets=", resets)
    _check(resets == 1, "stable positive identity preserves held native history")

func _held_cuts() -> void:
    var cases := {
        "no_identity": "repeat", "no_size": "repeat", "unknown": "unknown", "changed": "identity",
        "raw": "repeat", "negotiated": "repeat", "upscaled": "repeat", "eye": "repeat",
        "axes": "repeat", "fov": "repeat", "near": "repeat", "far": "repeat", "zero": "repeat",
        "rewind": "clock", "gap": "frame_gap", "pause": "time_gap", "map": "generation",
        "abandon": "discard", "resize": "extent"}
    for kind: String in cases:
        var view := Camera.new()
        var camera := _camera()
        var planes := PLANES
        var extent := Vector2i.ZERO if kind == "no_size" else INPUT_SIZE
        var output := PERFORMANCE if kind == "upscaled" else extent
        var stamp := 0 if kind == "zero" else 100
        var id := -1 if kind == "no_identity" else (0 if kind == "unknown" else 11)
        var fixed := kind == "raw"
        var negotiated := kind == "negotiated"
        _check(view.prepare(1, 1, stamp, camera, planes, 10, 0, extent, output, id,
                PackedByteArray(), PackedByteArray(), fixed, negotiated)
                and view.commit(1), "held seed " + kind)
        match kind:
            "changed": id += 1
            "eye": camera.encode_float(0, 0.001)
            "axes":
                var a := 0.001
                camera.encode_float(12, cos(a))
                camera.encode_float(16, sin(a))
                camera.encode_float(24, -sin(a))
                camera.encode_float(28, cos(a))
            "fov": camera.encode_float(52, 1.001)
            "near": planes.x = 2.0
            "far": planes.y = 48.0
            "rewind": stamp -= 1
            "pause": stamp += 251
            "abandon": view.discard()
            "resize":
                extent = PERFORMANCE
                output = PERFORMANCE
        var frame := 3 if kind == "gap" else 2
        _check(view.prepare(2 if kind == "map" else 1, frame, stamp, camera, planes, 10, 0,
                extent, output, id, PackedByteArray(), PackedByteArray(), fixed, negotiated)
                and view.reset and view.history_reason == cases[kind] and view.params.decode_u32(144) == 1
                and view.commit(frame), "held cut " + kind)

    var pair := Camera.new()
    var door := _triangle(Vector3(8, 0, 0))
    var lifted := _triangle(Vector3(8, 0, 1))
    for frame in range(1, 4):
        _check(pair.prepare(1, frame, 116 if frame == 3 else 100, _camera(), PLANES, 10, 1,
                INPUT_SIZE, INPUT_SIZE, 11, door if frame == 1 else lifted,
                _ranges(frame, 5, [1,0,1])) and pair.reset == (frame == 1) and pair.commit(frame),
                "held native brush")
        _check(pair.poses == _poses(lifted) if frame == 3 else pair.poses.count(0) == 48,
                "no inferred brush velocity on held tick")

func _continuity() -> void:
    var view := Camera.new()
    var camera := _camera()
    var frame := 0
    # Small translations make stale projections visible without a distance cut.
    for pair: Array in [[1, true], [1, false], [0x7fffffff, true], [0x7fffffff, false],
            [0, true], [0, true], [1, true], [1, false], [-1, true], [-1, false], [1, true]]:
        frame += 1
        camera.encode_float(0, frame)
        var cut: bool = pair[1]
        _check(view.prepare(1, frame, frame * 16, camera, PLANES, 10, 0,
                INPUT_SIZE, PERFORMANCE, pair[0]) and view.commit(frame), "view %d" % frame)
        var data := view.params
        _check(data.size() == 160 and data.decode_u32(144) == int(cut) and view.reset == cut
                and (data.slice(0, 64) == data.slice(64, 128)) == cut
                and view.jitter.is_equal_approx(FIRST if cut else SECOND), "view history %d" % frame)
    camera.encode_float(0, 512)
    frame += 1
    _check(view.prepare(1, frame, frame * 16, camera, PLANES, 10, 0, INPUT_SIZE, PERFORMANCE, 1)
            and view.reset and view.commit(frame), "stable identity still allows a distance cut")
    for invalid: int in [-2, 0x80000000, 0xffffffff, 0x100000000]:
        frame += 1
        _check(not view.prepare(1, frame, frame * 16, camera, PLANES, 10, 0,
                INPUT_SIZE, PERFORMANCE, invalid) and view.params.is_empty() and view.reset,
                "reject identity %d" % invalid)
        _check(view.prepare(1, frame, frame * 16, camera, PLANES, 10, 0, INPUT_SIZE, PERFORMANCE, 1)
                and view.reset and view.commit(frame), "recover after identity %d" % invalid)

static func _wave(time_ms: int) -> float:
    return sin(TAU * 0.4 * time_ms / 1000.0)

static func _warped(offset_deg: float, base_deg := 90.0,
        height_over_width := 540.0 / 960.0) -> PackedByteArray:
    var camera := _camera()
    var half_x := deg_to_rad(base_deg) * 0.5
    var half_y := atan(tan(half_x) * height_over_width)
    var offset := deg_to_rad(offset_deg) * 0.5
    camera.encode_float(48, tan(half_x + offset))
    camera.encode_float(52, tan(half_y - offset))
    return camera

func _wave_run(output: Vector2i, period: int, start_ms: int, base_deg: float) -> void:
    var view := Camera.new()
    var previous := PackedByteArray()
    var phases := PackedVector2Array()
    # First step is about 0.243 degrees. Stay on a monotone arc for the
    # remaining samples so every frame exercises a changed projection.
    for frame in range(1, 81):
        var stamp := start_ms if frame == 1 else start_ms + 100 + (frame - 2) * 5
        # Include the single-precision phase a long-running VM can submit.
        var phase32 := PackedFloat32Array([TAU * 0.4 * stamp / 1000.0])[0]
        var offset := sin(phase32) if start_ms >= 1000000 else _wave(stamp)
        var camera := _warped(offset, base_deg)
        var label := "liquid %d phases, frame %d" % [period, frame]
        var ready := view.prepare(1, frame, stamp, camera, PLANES, 10, 0, INPUT_SIZE, output, 9)
        _check(ready and view.params.size() == 160, label)
        if not ready or view.params.size() != 160: return
        var data := view.params
        var current := data.slice(0, 64)
        _check(view.reset == (frame == 1) and data.decode_u32(144) == int(view.reset)
                and data.slice(64, 128) == (current if frame == 1 else previous)
                and current != previous, "projection history " + label)
        var corner := Vector4(1, camera.decode_float(48), camera.decode_float(52), 1)
        _check(_clip(current, 0, corner).is_equal_approx(Vector4(-1, -1, 0, 1)),
                "unjittered warped projection " + label)
        previous = current
        var phase := (frame - 1) % period
        if frame <= period:
            _check(not phases.has(view.jitter), "distinct jitter " + label)
            phases.append(view.jitter)
        _check(view.jitter == phases[phase] and data.decode_float(136) == view.jitter.x
                and data.decode_float(140) == view.jitter.y, "transmitted jitter " + label)
        if phase < 2:
            _check(view.jitter.is_equal_approx(FIRST if phase == 0 else SECOND), "cycle " + label)
        _check(view.commit(frame), "commit " + label)

func _wave_cut(label: String, first: PackedByteArray, second: PackedByteArray,
        times := Vector2i(50, 66), ids := Vector2i(9, 9), planes := PLANES, frame := 2) -> void:
    var view := Camera.new()
    _check(view.prepare(1, 1, times.x, first, PLANES, 10, 0, INPUT_SIZE, PERFORMANCE, ids.x)
            and view.commit(1), "seed " + label)
    _check(view.prepare(1, frame, times.y, second, planes, 10, 0, INPUT_SIZE, PERFORMANCE, ids.y)
            and view.reset and view.jitter.is_equal_approx(FIRST) and view.params.size() == 160
            and view.params.decode_u32(144) == 1 and view.params.slice(0, 64) == view.params.slice(64, 128)
            and view.commit(frame), "liquid cut " + label)

func _wave_cuts() -> void:
    var times := Vector2i(50, 66)
    var first := _warped(_wave(times.x))
    var second := _warped(_wave(times.y))
    _wave_cut("dry to wet", _warped(0.0), second)
    _wave_cut("wet to dry", first, _warped(0.0))
    _wave_cut("subtle zoom", first, _warped(_wave(times.y), 89.98))
    _wave_cut("arbitrary opposing shift", first, _warped(_wave(times.x) + 0.02))
    _wave_cut("wrong clock", first, second, Vector2i(66, 82))
    _wave_cut("wrong aspect", _warped(_wave(times.x), 90.0, 0.75), _warped(_wave(times.y), 90.0, 0.75))
    _wave_cut("outside base range", _warped(_wave(times.x), 161.0), _warped(_wave(times.y), 161.0))
    var crossing := _warped(_wave(1250))
    _wave_cut("enter crossing", _warped(_wave(1234)), crossing, Vector2i(1234, 1250))
    _wave_cut("leave crossing", crossing, _warped(_wave(1266)), Vector2i(1250, 1266))
    _wave_cut("over quarter degree", first, _warped(_wave(160)), Vector2i(50, 160))
    _wave_cut("clock reversal", first, _warped(_wave(34)), Vector2i(50, 34))
    _wave_cut("clock gap", _warped(_wave(455)), _warped(_wave(760)), Vector2i(455, 760))
    for ids: Vector2i in [Vector2i(-1, -1), Vector2i.ZERO, Vector2i(9, 10)]:
        _wave_cut("continuity " + str(ids), first, second, times, ids)
    _wave_cut("near plane", first, second, times, Vector2i(9, 9), Vector2(2, 32))
    _wave_cut("frame gap", first, second, times, Vector2i(9, 9), PLANES, 3)
    var jumped := second.duplicate()
    jumped.encode_float(0, 129)
    _wave_cut("eye jump", first, jumped)
    var turned := PackedFloat32Array([0,0,0, 0,1,0, -1,0,0, 0,0,1]).to_byte_array()
    _wave_cut("quarter turn", first, turned + second.slice(48))

static func _triangle(origin: Vector3, turned := false) -> PackedByteArray:
    # A quarter turn around +Z moves the second vertex and rotates the normal.
    var edge := Vector3.LEFT if turned else Vector3.UP
    var normal := Vector3.UP if turned else Vector3.RIGHT
    var data := PackedByteArray()
    for uv: Vector2 in [Vector2.ZERO, Vector2.RIGHT, Vector2.DOWN]:
        var point := origin + uv.x * edge + uv.y * Vector3.BACK
        data.append_array(PackedFloat32Array([point.x, point.y, point.z, uv.x, uv.y]).to_byte_array())
        data.append_array(PackedInt32Array([7, -1]).to_byte_array())
        data.append_array(PackedFloat32Array([normal.x, normal.y, normal.z]).to_byte_array())
    return data

static func _poses(mesh: PackedByteArray) -> PackedByteArray:
    var data := PackedByteArray()
    for p in range(0, mesh.size(), 40):
        data.append_array(mesh.slice(p, p + 12))
        data.append_array(PackedFloat32Array([1]).to_byte_array())
    return data

static func _ranges(serial: int, snapshot: int, records: Array) -> PackedByteArray:
    return PackedInt32Array([0x51525001, serial, snapshot, records.size() / 3] + records).to_byte_array()

static func _stage(view: Camera, frame: int, actors: PackedByteArray,
        brushes: PackedByteArray, continuity := 11) -> bool:
    return view.prepare(1, frame, frame * 16, _camera(), PLANES, 10, actors.size() / 120,
            INPUT_SIZE, PERFORMANCE, continuity, actors, brushes)

func _brush_motion() -> void:
    var view := Camera.new()
    var door := _triangle(Vector3(8, -3, 0)) + _triangle(Vector3(8, -3, 1))
    var lifted := _triangle(Vector3(8, -3, 4)) + _triangle(Vector3(8, -3, 5))
    var hinge := _triangle(Vector3(6, 1, -2))
    var turned := _triangle(Vector3(6, 1, -2), true)
    var invalid := PackedByteArray()
    invalid.resize(48)
    invalid.fill(0)
    _check(_stage(view, 1, door + hinge, _ranges(40, 5, [1,0,2, 255,2,1]))
            and view.reset and view.poses.count(0) == 144 and view.commit(1), "brush seed")
    # Reorder keys and insert an untracked lookalike. The triangle indices
    # and even the size of the dynamic packet differ between submissions.
    var moved := turned + hinge + lifted
    _check(_stage(view, 2, moved, _ranges(41, 5, [255,0,1, 1,2,2]))
            and not view.reset and view.poses == _poses(hinge) + invalid + _poses(door)
            and view.commit(2), "rotated and translated brushes follow keys")
    _check(_stage(view, 3, moved, _ranges(42, 5, [255,0,1, 1,2,2]))
            and view.poses == _poses(turned) + invalid + _poses(lifted),
            "most recent committed brush poses")
    _check(not view.commit(4) and view.poses.is_empty() and not view.commit(3), "failed brush commit")
    _check(_stage(view, 4, moved, _ranges(43, 5, [255,0,1, 1,2,2]))
            and view.reset and view.poses.count(0) == 192 and view.commit(4), "failed brush cut")

    for attribute: int in [12, 16, 20, 24]:
        var changed := moved.duplicate()
        var last := changed.size() - 40 + attribute
        changed[last] = changed[last] ^ 1
        var pair := Camera.new()
        _check(_stage(pair, 1, moved, _ranges(1, 1, [255,0,1, 1,2,2])) and pair.commit(1)
                and _stage(pair, 2, changed, _ranges(2, 1, [255,0,1, 1,2,2]))
                and pair.poses == _poses(turned) + invalid + invalid + invalid,
                "late attribute change rejects whole brush %d" % attribute)

func _brush_gaps() -> void:
    var triangle := _triangle(Vector3(4, 1, 0))
    var actors := triangle + triangle
    var seed := _ranges(10, 7, [1,0,2])
    var next := _ranges(11, 7, [1,0,2])
    for changed: PackedByteArray in [_ranges(10, 7, [1,0,2]), _ranges(12, 7, [1,0,2]),
            _ranges(11, 8, [1,0,2]), _ranges(11, 7, [1,0,1]), _ranges(11, 7, [2,0,2]),
            PackedByteArray()]:
        var pair := Camera.new()
        _check(_stage(pair, 1, actors, seed) and pair.commit(1) and _stage(pair, 2, actors, changed)
                and not pair.reset and pair.poses.count(0) == 96 and pair.commit(2),
                "serial, snapshot, count, key or metadata gap")
        if changed.is_empty():
            _check(_stage(pair, 3, actors, next) and pair.poses.count(0) == 96,
                    "missing sidecar clears committed brushes")
    for ids: Array in [[0,0], [-1,-1], [1,0], [0,1], [1,2]]:
        var pair := Camera.new()
        _check(_stage(pair, 1, actors, seed, ids[0]) and pair.commit(1)
                and _stage(pair, 2, actors, next, ids[1]) and pair.poses.count(0) == 96,
                "brush continuity " + str(ids))
    var view := Camera.new()
    _check(_stage(view, 1, actors, seed) and view.commit(1) and _stage(view, 3, actors, next)
            and view.reset and view.poses.count(0) == 96, "camera cut overrides brush continuity")

func _pickup_motion() -> void:
    var triangle := _triangle(Vector3(4, 1, 0))
    var turned := _triangle(Vector3(4, 2, 0), true)
    var pair := Camera.new()
    var seed := _ranges(40, 17, [1,0,1, 256,1,1])
    seed.encode_u32(0, 0x51525002)
    var moved := _ranges(41, 18, [256,0,1, 1,1,1])
    moved.encode_u32(0, 0x51525002)
    var invalid := PackedByteArray()
    invalid.resize(48)
    invalid.fill(0)
    _check(_stage(pair, 1, triangle + triangle, seed) and pair.commit(1)
            and _stage(pair, 2, turned + triangle, moved)
            and pair.poses == _poses(triangle) + invalid and pair.commit(2),
            "pickup survives a snapshot boundary while the inline model resets")
    moved.encode_u32(4, 42)
    moved.encode_u32(8, 20)
    _check(_stage(pair, 3, turned + triangle, moved) and pair.poses.count(0) == 96,
            "pickup rejects a skipped snapshot")
    for interval: Array in [[3, 2, 256, 48, true], [3, 0, 256, 100, true],
            [3, 0, 256, 101, false], [3, 0, 257, 48, false], [3, -1, 256, 48, false],
            [3, 4, 256, 48, false], [0, 0, 256, 16, false], [10, 0, 256, 80, false]]:
        var paced := Camera.new()
        var ranges := _ranges(40 + interval[0], 17 + interval[1], [interval[2],0,1, 1,1,1])
        ranges.encode_u32(0, 0x51525002)
        var expected := _poses(triangle) if interval[4] else invalid
        _check(_stage(paced, 1, triangle + triangle, seed) and paced.commit(1)
                and paced.prepare(1, 2, 16 + interval[3], _camera(), PLANES, 10, 2,
                        INPUT_SIZE, PERFORMANCE, 11, turned + triangle, ranges)
                and paced.poses == expected + invalid, "paced pickup and inline brush " + str(interval))

func _invalid_brushes() -> void:
    var view := Camera.new()
    var triangle := _triangle(Vector3(4, 1, 0))
    var actors := triangle + triangle
    var valid := _ranges(1, 1, [1,0,1])
    var bad_version := valid.duplicate()
    bad_version.encode_u32(0, 0x51525002)
    var oversized := valid.duplicate()
    oversized.encode_u32(12, 256)
    oversized.resize(16 + 256 * 12)
    for malformed: PackedByteArray in [bad_version, oversized, valid.slice(0, 15),
            valid.slice(0, 27), valid + PackedByteArray([0]), _ranges(1, 1, []),
            _ranges(0, 1, [1,0,1]), _ranges(-1, 1, [1,0,1]), _ranges(1, 0, [1,0,1]),
            _ranges(1, -1, [1,0,1]), _ranges(1, 1, [0,0,1]), _ranges(1, 1, [256,0,1]),
            _ranges(1, 1, [1,0,0]), _ranges(1, 1, [1,1,2]), _ranges(1, 1, [1,-1,1]),
            _ranges(1, 1, [1,1,-1]), _ranges(1, 1, [1,0,1, 1,1,1]),
            _ranges(1, 1, [1,0,2, 2,1,1]), _ranges(1, 1, [1,1,1, 2,0,1])]:
        _check(not _stage(view, 1, actors, malformed) and view.reset
                and view.poses.is_empty() and view.params.is_empty(), "invalid brush packet")
    _check(not _stage(view, 1, PackedByteArray(), valid)
            and not _stage(view, 1, actors.slice(0, 239), valid), "missing or partial actor bytes")
    _check(_stage(view, 1, actors, valid) and view.reset and view.commit(1),
            "recover from malformed ranges")

func _cycle(output: Vector2i, period: int, last: Vector2) -> void:
    var view := Camera.new()
    var camera := _camera()
    var samples := PackedVector2Array()
    for frame in range(1, period + 3):
        var label := "%d phases, frame %d" % [period, frame]
        _check(view.prepare(1, frame, frame * 16, camera, PLANES, 10, 0,
                INPUT_SIZE, output) and view.commit(frame), label)
        var data := view.params
        _check(data.size() == 160 and data.decode_float(136) == view.jitter.x
                and data.decode_float(140) == view.jitter.y and view.reset == (frame == 1)
                and data.decode_u32(144) == int(view.reset), "motion packet " + label)
        if frame <= period:
            _check(not samples.has(view.jitter) and absf(view.jitter.x) < 0.5
                    and absf(view.jitter.y) < 0.5, "distinct input pixel jitter " + label)
            samples.append(view.jitter)
        if frame == 1 or frame == period + 1:
            _check(view.jitter.is_equal_approx(FIRST), "first jitter " + label)
        elif frame == 2 or frame == period + 2:
            _check(view.jitter.is_equal_approx(SECOND), "second jitter " + label)
        elif frame == period:
            _check(view.jitter.is_equal_approx(last), "final jitter " + label)
    var gap := period + 4
    _check(view.prepare(1, gap, gap * 16, camera, PLANES, 10, 0, INPUT_SIZE, output)
            and view.reset and view.jitter.is_equal_approx(FIRST) and view.commit(gap),
            "gap restarts %d phases" % period)
    _check(view.prepare(1, gap + 1, (gap + 1) * 16, camera, PLANES, 10, 0, INPUT_SIZE, output)
            and not view.reset and view.jitter.is_equal_approx(SECOND), "stage before cut")
    view.discard()
    _check(view.prepare(1, gap + 2, (gap + 2) * 16, camera, PLANES, 10, 0, INPUT_SIZE, output)
            and view.reset and view.jitter.is_equal_approx(FIRST) and view.commit(gap + 2),
            "explicit cut restarts %d phases" % period)

func _resize() -> void:
    var view := Camera.new()
    var camera := _camera()
    var frame := 0
    # Change output alone, then input alone, then resize native and return
    # to the implicit native mode. Translate the eye to expose stale matrices.
    for pair: Array in [[INPUT_SIZE, PERFORMANCE], [INPUT_SIZE, ULTRA_PERFORMANCE],
            [ULTRA_PERFORMANCE, ULTRA_PERFORMANCE], [Vector2i.ONE, Vector2i.ONE],
            [Vector2i(16384, 16384), Vector2i(16384, 16384)], [Vector2i.ZERO, Vector2i.ZERO]]:
        for first: bool in [true, false]:
            frame += 1
            camera.encode_float(0, frame)
            _check(view.prepare(1, frame, frame * 16, camera, PLANES, 10, 0, pair[0], pair[1])
                    and view.commit(frame), "resize frame %d" % frame)
            var data := view.params
            _check(data.size() == 160 and (data.slice(0, 64) == data.slice(64, 128)) == first
                    and view.reset == first and view.jitter.is_equal_approx(FIRST if first else SECOND),
                    "resize history %d" % frame)

func _same_size_routes() -> void:
    var view := Camera.new()
    var camera := _camera()
    var frame := 0
    for route: String in ["dlaa", "native", "raw", "native", "dlaa"]:
        for first: bool in [true, false]:
            frame += 1
            camera.encode_float(0, frame)
            var prepared := view.prepare(1, frame, frame * 16, camera, PLANES, 10, 0,
                    INPUT_SIZE, INPUT_SIZE, 11, PackedByteArray(), PackedByteArray(),
                    route == "raw", route == "dlaa")
            var expected := Vector2.ZERO if route == "raw" else (FIRST if first else SECOND)
            _check(prepared and view.reset == first and view.params.decode_u32(144) == int(first)
                    and (view.params.slice(0, 64) == view.params.slice(64, 128)) == first
                    and view.jitter.is_equal_approx(expected) and view.commit(frame),
                    "same-size %s frame %d" % [route, frame])

func _invalid_sizes() -> void:
    var view := Camera.new()
    var camera := _camera()
    _check(view.prepare(1, 1, 16, camera, PLANES, 10, 1, INPUT_SIZE, PERFORMANCE)
            and view.commit(1), "upscale seed")
    var frame := 2
    for pair: Array in [[INPUT_SIZE, Vector2i.ZERO], [Vector2i.ZERO, PERFORMANCE],
            [PERFORMANCE, INPUT_SIZE], [Vector2i(640, 360), INPUT_SIZE],
            [Vector2i(1279, 720), PERFORMANCE], [Vector2i(1280, 719), ULTRA_PERFORMANCE],
            [INPUT_SIZE, Vector2i(2560, 1441)], [INPUT_SIZE, Vector2i(3841, 2160)],
            [INPUT_SIZE, Vector2i(1920, 1080)], [Vector2i(0, 1), Vector2i(0, 1)],
            [Vector2i(1, 0), Vector2i(1, 0)], [Vector2i(-1, 1), Vector2i(-1, 1)],
            [Vector2i(16385, 1), Vector2i(16385, 1)], [Vector2i(1, 16385), Vector2i(1, 16385)]]:
        _check(not view.prepare(1, frame, frame * 16, camera, PLANES, 10, 1, pair[0], pair[1])
                and view.params.is_empty() and view.poses.is_empty() and view.reset
                and view.jitter == Vector2.ZERO, "reject extents %s" % str(pair))
        _check(view.prepare(1, frame, frame * 16, camera, PLANES, 10, 1, INPUT_SIZE, PERFORMANCE)
                and view.reset and view.jitter.is_equal_approx(FIRST) and view.commit(frame),
                "restart after invalid sizes %d" % frame)
        frame += 1

func _failures() -> void:
    var view := Camera.new()
    var camera := _camera()
    _check(not view.commit(0) and not view.prepare(0, 1, 0, camera, PLANES, 10, 0)
            and not view.prepare(1, 0, 0, camera, PLANES, 10, 0), "no zero IDs")
    _check(view.prepare(2, 1, 1, camera, PLANES, 10, 0) and view.commit(1), "seed")
    _check(not view.prepare(1, 2, 2, camera, PLANES, 10, 0), "older generation")
    _check(view.prepare(2, 2, 2, camera, PLANES, 10, 0) and view.reset, "rejected frame cut")
    _check(not view.commit(3) and not view.commit(2), "wrong commit invalidates pending")
    _check(view.prepare(2, 3, 3, camera, PLANES, 10, 0) and view.reset, "commit failure cut")
    _check(not view.prepare(2, 4, 4, camera, PLANES, 10, 0) and not view.commit(3), "overlap")
    _check(view.prepare(2, 4, 4, camera, PLANES, 10, 0) and view.reset and view.commit(4), "recover")
    _check(view.prepare(2, 5, 5, camera, PLANES, 10, 1) and not view.reset, "stage before failure")
    view.discard()
    _check(view.params.is_empty() and view.poses.is_empty() and view.reset, "discard outputs")
    _check(view.prepare(2, 6, 6, camera, PLANES, 10, 0) and view.reset and view.commit(6), "abandoned cut")
    _check(not view.prepare(2, 6, 7, camera, PLANES, 10, 0), "no duplicate")
    _check(not view.prepare(2, 7, 7, camera.slice(0, 55), PLANES, 10, 0), "short camera")
    _check(not view.prepare(2, 7, 7, camera, Vector2(4, 4), 10, 0), "empty depth range")
    _check(not view.prepare(2, 7, 7, camera, PLANES, 10, -1)
            and not view.prepare(2, 7, 7, camera, PLANES, 10, 1048577), "pose bounds")
    camera.encode_float(44, -1)
    _check(not view.prepare(2, 7, 7, camera, PLANES, 10, 0), "reflected basis")
    camera = _camera()
    camera.encode_float(48, NAN)
    _check(not view.prepare(2, 7, 7, camera, PLANES, 10, 0), "nonfinite projection")

func _initialize() -> void:
    var debug := Camera.new()
    for frame in range(1, 10):
        _check(debug.prepare(1, frame, frame * 16, _camera(), PLANES, 10, 0,
                INPUT_SIZE, INPUT_SIZE, 1, PackedByteArray(), PackedByteArray(), true)
                and debug.jitter == Vector2.ZERO and debug.params.decode_float(136) == 0.0
                and debug.params.decode_float(140) == 0.0 and debug.commit(frame), "raw stable grid")
    _resize_continuity()
    _motion()
    _cuts()
    _continuity()
    _sampled_frames()
    _held_native()
    _held_cuts()
    _wave_run(INPUT_SIZE, 8, 50, 90.0)
    _wave_run(PERFORMANCE, 32, 1300, 90.0)
    _wave_run(ULTRA_PERFORMANCE, 72, 50, 105.0)
    _wave_run(INPUT_SIZE, 8, 1350050, 130.0)
    _wave_cuts()
    _brush_motion()
    _brush_gaps()
    _pickup_motion()
    _invalid_brushes()
    _cycle(INPUT_SIZE, 8, Vector2(1.0 / 16.0, 8.0 / 9.0) - Vector2(0.5, 0.5))
    _cycle(PERFORMANCE, 32, Vector2(1.0 / 64.0, 64.0 / 81.0) - Vector2(0.5, 0.5))
    _cycle(ULTRA_PERFORMANCE, 72, Vector2(9.0 / 128.0, 8.0 / 81.0) - Vector2(0.5, 0.5))
    _resize()
    _same_size_routes()
    _invalid_sizes()
    _failures()
    if not _failed: print("QR_PATH_CAMERA_OK")
    quit(1 if _failed else 0)
