# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# Optional GPU probe in a disposable standalone Godot project. The render
# thread owns every RID. Readbacks are explicit test synchronization only.
const Scene := preload("res://path_scene.gd")
const Motion := preload("res://motion_pass.gd")
const Resolve := preload("res://path_resolve.gd")
const SIZE := Vector2i(64, 64)
# Direct red means from the independent area integral in test_path_trace.py.
const EMITTER_SMALL_MEAN := 0.19089
const EMITTER_LARGE_MEAN := 6.9480
var scene := Scene.new()
var flow := Motion.new()
var resolver := Resolve.new()
var resolved_energy: Array[float] = []
var rd: RenderingDevice
var atlas: RID
var first := 0.0
var shadow := 0.0
var restored := 0.0

func _initialize() -> void:
    RenderingServer.call_on_render_thread(_start)

func _finish(reason: String) -> void:
    resolver.close()
    flow.close()
    scene.close()
    if scene.last_error == "release_hit_range": reason = scene.last_error
    if atlas.is_valid(): rd.free_rid(atlas)
    _report.call_deferred(reason, first, shadow, restored)

func _report(reason: String, lit: float, blocked: float, recovered: float) -> void:
    print("QR_PATH_CHECK ", reason, " lit=", lit, " blocked=", blocked, " recovered=", recovered)
    quit(0 if reason == "ok" else 2)

func _quad(x: float, y: float, width: float) -> PackedByteArray:
    var geometry := PackedByteArray()
    for uv: Vector2 in [Vector2.ZERO, Vector2.DOWN, Vector2.ONE,
            Vector2.ZERO, Vector2.ONE, Vector2.RIGHT]:
        var v := PackedFloat32Array([x, y + width * (2 * uv.x - 1), width * (2 * uv.y - 1),
                uv.x, uv.y, 0, 0, -1, 0, 0]).to_byte_array()
        v.encode_u32(24, 0xffffffff)
        geometry.append_array(v)
    return geometry

func _start() -> void:
    rd = RenderingServer.get_rendering_device()
    if not Scene.supported(rd):
        _finish("unsupported")
        return
    var fmt := RDTextureFormat.new()
    fmt.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
    fmt.width = 1
    fmt.height = 1
    fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
    atlas = rd.texture_create(fmt, RDTextureView.new(), [PackedByteArray([255, 255, 255, 255])])
    var material := PackedFloat32Array([1, 1, 1, 0, 0, 0, 0, 0.7, 0, 0, 0, 0]).to_byte_array()
    material.encode_u32(40, 1)
    material.encode_u32(44, 1)
    if not scene.start(1, SIZE, _quad(8, 0, 10), 3, material, atlas):
        _finish(scene.last_error)
        return
    if not flow.start(scene):
        _finish("motion_start")
        return
    if not resolver.start(scene, flow):
        _finish("denoise_start_" + resolver.last_error)
        return
    _draw_sample(1)

func _schedule(frame: int) -> void:
    await process_frame
    RenderingServer.call_on_render_thread(_draw_sample.bind(frame))

func _motion_data(frame: int, jitter: Vector2) -> PackedByteArray:
    # Unjittered view down +X. Near 1, far 32. The previous camera on the
    # third sample has a controlled 1-unit lateral offset from the current.
    var a := 32.0 / 31.0
    var clip := PackedFloat32Array([0,0,a,1, -1,0,0,0, 0,-1,0,0, 0,0,-a,0]).to_byte_array()
    if frame >= 9:
        clip.encode_float(56, -11.0 * a)
        clip.encode_float(60, -10.0)
    var params := clip.duplicate()
    params.append_array(clip)
    params.resize(160)
    if frame == 2: params.encode_float(48, 1.0)
    if frame == 3: params.encode_float(64 + 48, 1.0)
    params.encode_u32(128, scene.world_count)
    params.encode_u32(132, scene.moving_count)
    params.encode_float(136, jitter.x)
    params.encode_float(140, jitter.y)
    params.encode_u32(144, int(frame in [1, 6, 8, 9, 11]))
    params.encode_u32(148, 0)
    params.encode_u64(152, frame)
    return params

func _draw_sample(frame: int) -> void:
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 1,1]).to_byte_array()
    var lights := PackedFloat32Array([-12,8,0,0, 256,256,256,0]).to_byte_array()
    var moving := PackedByteArray()
    # The second sample's occluder is completely behind the camera.
    if frame == 2:
        camera.encode_float(4, 1.0)
        moving = _quad(-2, 4, 1)
    if frame == 4: moving = _quad(4, -0.5, 1)
    if frame == 5: moving = _quad(4, 0, 1)
    if frame == 6: moving = _quad(0.5, 0, 0.1)
    var jitter := Vector2(0.25, -0.25) if frame == 7 else Vector2.ZERO
    # Move beyond the wall. A known sky step distinguishes reprojection
    # from copying the raw source, then an explicit cut must clear history.
    var sky := Vector3.ZERO
    if frame >= 9:
        camera.encode_float(0, 10.0)
        sky = Vector3.ONE * (1.0 if frame == 9 else 1.10)
    if not scene.cast_frame(1, frame, camera, moving, lights, sky, jitter, Vector2(1, 32)):
        _finish(scene.last_error)
        return
    var poses := PackedByteArray()
    for i in scene.moving_count * 3:
        var p := i * 40
        var old := PackedFloat32Array([moving.decode_float(p), moving.decode_float(p+4) - 0.5,
                moving.decode_float(p+8), float(frame == 5)])
        poses.append_array(old.to_byte_array())
    var params := _motion_data(frame, jitter)
    var stale := params.duplicate()
    stale.encode_u64(152, frame - 1)
    if (flow.dispatch(1, frame, stale, poses) or flow.dispatch(2, frame, params, poses)
            or not flow.dispatch(1, frame, params, poses)
            or flow.dispatch(1, frame, params, poses) or not flow.is_current(scene, 1, frame)
            or flow.is_current(scene, 2, frame) or flow.is_current(scene, 1, frame - 1)):
        _finish("motion_sequence")
        return
    if (resolver.color.is_valid()
            or not resolver.resolve(1, frame, jitter, frame in [1, 6, 8, 9, 11])
            or not resolver.color.is_valid() or resolver.color == scene.radiance):
        _finish("denoise_sequence_" + resolver.last_error)
        return
    var history := rd.texture_get_data(resolver.history_for_check(), 0)
    var clean := rd.texture_get_data(resolver.color, 0)
    var old_z := rd.texture_get_data(flow.previous_depth, 0)
    var hdr := rd.texture_get_data(scene.radiance, 0)
    var z := rd.texture_get_data(scene.depth, 0)
    var vectors := rd.texture_get_data(flow.motion, 0)
    var mask := rd.texture_get_data(flow.validity, 0)
    var device_z := rd.texture_get_data(flow.device_depth, 0)
    if (hdr.size() != 32768 or z.size() != 16384 or vectors.size() != 16384
            or mask.size() != 4096 or device_z.size() != 16384
            or clean.size() != 32768 or old_z.size() != 16384 or history.size() != 32768):
        _finish("readback")
        return
    var value := 0.0
    var filtered := 0.0
    var retained := 0
    for pixel in SIZE.x * SIZE.y:
        for channel in 4:
            var sample := clean.decode_half(pixel * 8 + channel * 2)
            if not is_finite(sample) or sample < 0 or (channel == 3 and sample != 1.0):
                _finish("resolved_hdr_%d" % frame)
                return
    for y in range(30, 34):
        for x in range(30, 34):
            var pixel := y * 64 + x
            var distance_units := z.decode_float(pixel * 4)
            if frame >= 9:
                var expected_sky: float = [1.0, 1.05, 1.10][frame - 9]
                if (distance_units != 0.0 or device_z.decode_float(pixel * 4) != 1.0
                        or absf(clean.decode_half(pixel * 8) - expected_sky) > 0.002
                        or history.decode_half(pixel * 8 + 6) != (2.0 if frame == 10 else 1.0)):
                    _finish("denoise_sky_%d" % frame)
                    return
                continue
            var expected := 4.0 if frame in [4, 5] else 8.0
            var device := device_z.decode_float(pixel * 4)
            var vx := vectors.decode_half(pixel * 4)
            var vy := vectors.decode_half(pixel * 4 + 2)
            var dx := -4.0 if frame == 2 else (4.0 if frame in [3, 5] else 0.0)
            var valid := 0 if frame in [1, 4, 6, 8] else 255
            var age := history.decode_half(pixel * 8 + 6)
            if not is_finite(age) or age < 1 or age > 16 or (valid == 0 and age != 1):
                _finish("denoise_history_%d" % frame)
                return
            if age == 2.0: retained += 1
            if (not is_finite(distance_units) or not is_finite(device) or absf(distance_units - expected) > 0.001
                    or absf(device - (1 - 1 / expected) * 32.0 / 31.0) > 0.001):
                _finish("depth_%d" % frame)
                return
            if (not is_finite(vx) or not is_finite(vy) or absf(vx - dx) > 0.01
                    or absf(vy) > 0.01 or mask[pixel] != valid):
                _finish("correspondence_%d" % frame)
                return
            var previous := old_z.decode_float(pixel * 4)
            if not is_finite(previous) or absf(previous - (expected if valid else 0.0)) > 0.001:
                _finish("previous_depth_%d" % frame)
                return
            value += hdr.decode_half(pixel * 8) / 16.0
            filtered += clean.decode_half(pixel * 8) / 16.0
    resolved_energy.append(filtered)
    if not is_finite(value):
        _finish("energy")
        return
    if frame == 1: first = value
    if frame == 2: shadow = value
    if frame == 3: restored = value
    if frame == 7 and retained < 12:
        _finish("denoise_jitter")
        return
    if frame < 11:
        _schedule.call_deferred(frame + 1)
        return
    # A topology change can leave old illumination in the temporal history.
    # Require the shadow to become visible and recover in the filtered signal.
    var lit := resolved_energy[0]
    if (lit <= 0.01 or resolved_energy[1] >= 0.75 * lit or resolved_energy[2] <= 0.6 * lit
            or resolved_energy[5] <= 0.8 * lit):
        _finish("denoise_response")
        return
    if first <= 0.01 or shadow >= first * 0.5 or restored <= first * 0.9:
        _finish("occlusion")
        return
    resolver.close()
    flow.close()
    scene.close()
    if scene.last_error == "release_hit_range":
        _finish(scene.last_error)
        return
    _emitter_sample(2, 1)

# Each generation has one off-camera red emitter and no other light.
# The receiver barely covers the central 16x16, limiting indirect returns.
func _emitter_sample(generation: int, frame: int) -> void:
    var half_width := 1.0 if generation == 2 else 8.0
    if frame == 1:
        var base := PackedFloat32Array([1, 1, 1, 0, 0, 0, 0, 0.7, 0, 0, 0, 0]).to_byte_array()
        base.encode_u32(40, 1)
        base.encode_u32(44, 1)
        var source := base.duplicate()
        source.encode_float(16, 16.0)
        base.append_array(source)
        var world := _quad(8, 0, 2.1)
        var emitter := _quad(-2, 0, half_width)
        for corner in 6: emitter.encode_u32(corner * 40 + 20, 1)
        world.append_array(emitter)
        if not scene.start(generation, SIZE, world, 2, base, atlas):
            _finish("emitter_" + scene.last_error)
            return
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 1,1]).to_byte_array()
    var blocker := _quad(-1, 0, 16) if frame == 2 else PackedByteArray()
    if not scene.cast_frame(generation, frame, camera, blocker, PackedByteArray(), Vector3.ZERO,
            Vector2.ZERO, Vector2(1, 32)):
        _finish("emitter_" + scene.last_error)
        return
    var pixels := rd.texture_get_data(scene.radiance, 0)
    if pixels.size() != SIZE.x * SIZE.y * 8:
        _finish("emitter_readback")
        return
    var lit := 0
    var red := 0.0
    for y in range(24, 40):
        for x in range(24, 40):
            var pos := (y * SIZE.x + x) * 8
            var value := pixels.decode_half(pos)
            if (not is_finite(value) or value < 0.0 or pixels.decode_half(pos + 2) != 0.0
                    or pixels.decode_half(pos + 4) != 0.0):
                _finish("emitter_channels")
                return
            red += value
            if value > 0.001: lit += 1
    var mean := red / 256.0
    print("QR_PATH_EMITTER frame=", frame, " lit=", lit, " half_width=", half_width, " mean=", mean)
    if (frame == 2 and red != 0.0) or (frame != 2 and lit < 240):
        _finish("emitter_shadow")
        return
    # Allow sampling noise and a small positive contribution from extra bounces.
    var expected := EMITTER_SMALL_MEAN if generation == 2 else EMITTER_LARGE_MEAN
    if frame != 2 and (mean < 0.80 * expected or mean > 1.25 * expected):
        _finish("emitter_energy")
        return
    if frame < 3:
        _next_emitter.call_deferred(generation, frame + 1)
    elif generation == 2:
        scene.close()
        if scene.last_error == "release_hit_range":
            _finish(scene.last_error)
            return
        _next_emitter.call_deferred(3, 1)
    else:
        _finish("ok")

func _next_emitter(generation: int, frame: int) -> void:
    await process_frame
    RenderingServer.call_on_render_thread(_emitter_sample.bind(generation, frame))
