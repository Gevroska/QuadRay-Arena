# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# Optional GPU probe in a disposable standalone Godot project. The render
# thread owns every RID. Readbacks are explicit test synchronization only.
const Scene := preload("res://path_scene.gd")
const Motion := preload("res://motion_pass.gd")
const SIZE := Vector2i(64, 64)
var scene := Scene.new()
var flow := Motion.new()
var rd: RenderingDevice
var atlas: RID
var first := 0.0
var shadow := 0.0
var restored := 0.0

func _initialize() -> void:
    RenderingServer.call_on_render_thread(_start)

func _finish(reason: String) -> void:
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
    _draw_sample(1)

func _schedule(frame: int) -> void:
    await process_frame
    RenderingServer.call_on_render_thread(_draw_sample.bind(frame))

func _motion_data(frame: int) -> PackedByteArray:
    # Unjittered view down +X. Near 1, far 32. The previous camera on the
    # third sample has a controlled 1-unit lateral offset from the current.
    var a := 32.0 / 31.0
    var clip := PackedFloat32Array([0,0,a,1, -1,0,0,0, 0,-1,0,0, 0,0,-a,0]).to_byte_array()
    var params := clip.duplicate()
    params.append_array(clip)
    params.resize(160)
    if frame == 2: params.encode_float(48, 1.0)
    if frame == 3: params.encode_float(64 + 48, 1.0)
    params.encode_u32(128, scene.world_count)
    params.encode_u32(132, scene.moving_count)
    params.encode_u32(144, int(frame == 1 or frame == 6))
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
    if not scene.cast_frame(1, frame, camera, moving, lights, Vector3.ZERO, Vector2.ZERO, Vector2(1, 32)):
        _finish(scene.last_error)
        return
    var poses := PackedByteArray()
    for i in scene.moving_count * 3:
        var p := i * 40
        var old := PackedFloat32Array([moving.decode_float(p), moving.decode_float(p+4) - 0.5,
                moving.decode_float(p+8), float(frame == 5)])
        poses.append_array(old.to_byte_array())
    var params := _motion_data(frame)
    var stale := params.duplicate()
    stale.encode_u64(152, frame - 1)
    if (flow.dispatch(1, frame, stale, poses) or flow.dispatch(2, frame, params, poses)
            or not flow.dispatch(1, frame, params, poses)
            or flow.dispatch(1, frame, params, poses)):
        _finish("motion_sequence")
        return
    var hdr := rd.texture_get_data(scene.radiance, 0)
    var z := rd.texture_get_data(scene.depth, 0)
    var vectors := rd.texture_get_data(flow.motion, 0)
    var mask := rd.texture_get_data(flow.validity, 0)
    var device_z := rd.texture_get_data(flow.device_depth, 0)
    if (hdr.size() != 32768 or z.size() != 16384 or vectors.size() != 16384
            or mask.size() != 4096 or device_z.size() != 16384):
        _finish("readback")
        return
    var value := 0.0
    for y in range(30, 34):
        for x in range(30, 34):
            var pixel := y * 64 + x
            var distance_units := z.decode_float(pixel * 4)
            var expected := 4.0 if frame in [4, 5] else 8.0
            var device := device_z.decode_float(pixel * 4)
            var vx := vectors.decode_half(pixel * 4)
            var vy := vectors.decode_half(pixel * 4 + 2)
            var dx := -4.0 if frame == 2 else (4.0 if frame in [3, 5] else 0.0)
            var valid := 0 if frame in [1, 4, 6] else 255
            if (not is_finite(distance_units) or not is_finite(device) or absf(distance_units - expected) > 0.001
                    or absf(device - (1 - 1 / expected) * 32.0 / 31.0) > 0.001):
                _finish("depth_%d" % frame)
                return
            if (not is_finite(vx) or not is_finite(vy) or absf(vx - dx) > 0.01
                    or absf(vy) > 0.01 or mask[pixel] != valid):
                _finish("correspondence_%d" % frame)
                return
            value += hdr.decode_half(pixel * 8) / 16.0
    if not is_finite(value):
        _finish("energy")
        return
    if frame == 1: first = value
    if frame == 2: shadow = value
    if frame == 3: restored = value
    if frame < 6:
        _schedule.call_deferred(frame + 1)
        return
    _finish("ok" if first > 0.01 and shadow < first * 0.5 and restored > first * 0.9 else "occlusion")
