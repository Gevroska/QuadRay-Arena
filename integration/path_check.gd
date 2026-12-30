# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# Optional GPU probe in a disposable standalone Godot project. The render
# thread owns every RID. Readbacks are explicit test synchronization only.
const Scene := preload("res://path_scene.gd")
const Camera := preload("res://path_camera.gd")
const Motion := preload("res://motion_pass.gd")
const Resolve := preload("res://path_resolve.gd")
const Present := preload("res://path_present.gd")
const SIZE := Vector2i(64, 64)
# Direct red means from the independent area integral in test_path_trace.py.
const EMITTER_SMALL_MEAN := 0.19089
const EMITTER_LARGE_MEAN := 6.9480
# Same integral with the source translated from x = -2 to x = -22.
const FAR_SMALL_MEAN := 0.0224594
const FAR_LARGE_MEAN := 1.31495
# Native Halton phases 1..8 in sixteenths of a pixel right and eighteenths down.
const PHASES := [
    Vector2(0, -3), Vector2(-4, 3), Vector2(4, -7), Vector2(-6, -1),
    Vector2(2, 5), Vector2(-2, -5), Vector2(6, 1), Vector2(-7, 7)]
# Interior gray ramp samples (2..7)/512 at +6 stops after Reinhard and sRGB.
const RAMP_CODES := [124, 143, 156, 167, 175, 182]
# The single deeper texel at (19, 20) must retain its own jittered
# (4 - jitter.x)/512 sample under the same exposure and transfer.
const ISOLATED_CODES := [156, 159, 153, 160, 155, 158, 152, 161]
# The 4/512 patch under two bright and three dark 100 ms meter updates.
# Exposure goes from +6 stops to +5.7, +5.4, +5.6, +5.8 and back to +6.
const RESPONSE_CODES := [146, 136, 143, 150, 156]
# Empty sky at unit gain, first valid surface, bright sky, sparse hold,
# then one 100 ms darkening step after sufficient coverage returns.
const METER_CODES := [94, 57, 57, 57, 51]
# Reconstructed color stays aligned while the guide footprint moves.
# These phases select 96, 0, 128, 0 and 128 valid surface samples.
const MIXED_JITTER := [Vector2(0, -0.375), Vector2(0.375, -0.125),
        Vector2(0.375, -0.375), Vector2(0.375, -0.125), Vector2(0.375, -0.375)]
const MIXED_CODES := [13, 13, 57, 57, 51]
const SUN_CASES := ["no_sun", "miss", "open", "opaque", "recovered", "cutout",
        "solid_mask", "behind", "primary", "primary_raster"]
const ACTOR_MASKS := [0, 0x40000000, 0x80000000, 0xc0000000]
const ACTOR_CASES := [0, 0x40000000, 0x80000000, 0xc0000000,
        0x4000, 0x40004000, 0x80004000, 0xc0004000]
const SPOT_CASES := ["point", "cone", "shadow", "away", "bounce", "folded", "selection"]
# White diffuse plus dielectric GGX at normal incidence, (0.96 + 0.01 / 0.7^4) / pi.
const SUN_RED := 0.31883488
# Hidden wall, two surface vertices. Independent quadrature in test_path_trace.py.
const GI_REFERENCE := Vector3(0.230690471, 0.059854880, 0.014298722)
const GI_FRAMES := 8
const GI_LONG_FRAMES := 48
var gi_means: Array[Vector3] = []
var forward_means: Array[Vector3] = []
var scene := Scene.new()
var flow := Motion.new()
var resolver := Resolve.new()
var presenter := Present.new()
var attachments: Array[RID] = []
var framebuffer: RID
var response: Array[int] = []
var meter_codes: Array[int] = []
var resolved_energy: Array[float] = []
var static_means: Array[float] = []
var rd: RenderingDevice
var atlas: RID
var repacked: RID
var first := 0.0
var shadow := 0.0
var restored := 0.0
var point_reference := Vector2.ZERO

func _initialize() -> void:
    RenderingServer.call_on_render_thread(_start)

func _finish(reason: String) -> void:
    presenter.close()
    if framebuffer.is_valid(): rd.free_rid(framebuffer)
    for image in attachments:
        if image.is_valid(): rd.free_rid(image)
    resolver.close()
    flow.close()
    scene.close()
    if scene.last_error == "release_hit_range": reason = scene.last_error
    if repacked.is_valid(): rd.free_rid(repacked)
    if atlas.is_valid(): rd.free_rid(atlas)
    _report.call_deferred(reason, first, shadow, restored)

func _report(reason: String, lit: float, blocked: float, recovered: float) -> void:
    print("QR_PATH_CHECK ", reason, " lit=", lit, " blocked=", blocked, " recovered=", recovered)
    quit(0 if reason == "ok" else 2)

func _quad(x: float, y: float, width: float, z: float = 0.0) -> PackedByteArray:
    var geometry := PackedByteArray()
    for uv: Vector2 in [Vector2.ZERO, Vector2.DOWN, Vector2.ONE,
            Vector2.ZERO, Vector2.ONE, Vector2.RIGHT]:
        var v := PackedFloat32Array([x, y + width * (2 * uv.x - 1), z + width * (2 * uv.y - 1),
                uv.x, uv.y, 0, 0, -1, 0, 0]).to_byte_array()
        v.encode_u32(24, 0xffffffff)
        geometry.append_array(v)
    return geometry

func _start() -> void:
    rd = RenderingServer.get_rendering_device()
    if not Scene.supported(rd):
        _finish("unsupported")
        return
    var issue := ContrastScene.check_roughness(self)
    if not issue.is_empty():
        _finish("roughness_" + issue)
        return
    var fmt := RDTextureFormat.new()
    fmt.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
    fmt.width = 1
    fmt.height = 1
    fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
    atlas = rd.texture_create(fmt, RDTextureView.new(), [PackedByteArray([255, 255, 255, 255])])
    if "--split" in OS.get_cmdline_user_args():
        _finish(ContrastScene.check_split(self))
        return
    var material := PackedFloat32Array([1, 1, 1, 0, 0, 0, 0, 0.7, 0, 0, 0, 0]).to_byte_array()
    material.encode_u32(40, 1)
    material.encode_u32(44, 1)
    if not scene.start(1, SIZE, _quad(8, 0, 10), 1, material, atlas):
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

# Replace the atlas between two live dispatches. Poison the original tile
# so using the repacked texture without the new rectangle loses the light.
func _check_growth() -> String:
    var fmt := RDTextureFormat.new()
    fmt.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
    fmt.width = 2
    fmt.height = 1
    fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
    repacked = rd.texture_create(fmt, RDTextureView.new(),
            [PackedByteArray([0, 0, 0, 255, 255, 255, 255, 255])])
    if not repacked.is_valid(): return "growth_atlas"
    var world := _quad(8, 0, 10)
    var table := scene._material_snapshot.duplicate()
    table.encode_u32(32, 1)
    table.append_array(table.duplicate())
    var uv := PackedByteArray()
    uv.resize(64)
    uv.fill(0)
    var changed := table.duplicate()
    changed.encode_float(16, 1.0)
    var before := scene._bindings
    var image := scene.primary
    var blas := scene._world_blas
    if (scene.extend_materials(2, world, table, repacked, uv)
            or scene.extend_materials(1, _quad(9, 0, 10), table, repacked, uv)
            or scene.extend_materials(1, world, changed, repacked, uv)
            or scene.extend_materials(1, world, table, atlas, uv)
            or scene._bindings != before or scene.frame_id() != 1
            or not rd.uniform_set_is_valid(before)): return "growth_reject"
    if (not scene.extend_materials(1, world, table, repacked, uv)
            or scene._bindings == before or not rd.uniform_set_is_valid(scene._bindings)
            or scene.primary != image or scene._world_blas != blas
            or scene.frame_id() != 0 or scene._last_frame != 1): return "growth_commit"
    var vertices := scene.moving_vertices
    var vectors := flow.motion
    var poses := flow._poses
    var resources := scene._resources.size()
    before = scene._bindings
    var reject := func(_scene, _buffer, _capacity): return false
    if (scene.grow_actors(2, 4, flow.grow_actors) or scene.grow_actors(1, 1, flow.grow_actors)
            or scene.grow_actors(1, Scene.MAX_TRIANGLES + 1, flow.grow_actors)
            or scene.grow_actors(1, 4, reject) or scene._bindings != before
            or scene.moving_vertices != vertices or not flow.is_bound_to(scene)
            or scene.capacity() != 1 or flow._poses != poses
            or not rd.uniform_set_is_valid(before)): return "actors_reject"
    # Grow alongside the atlas, then dispatch two triangles into the new
    # storage. The next frame drops both and must leave no stale hit.
    if (not scene.grow_actors(1, 4, flow.grow_actors) or scene.capacity() != 4
            or scene._bindings == before or scene.moving_vertices == vertices
            or scene._resources.size() != resources or not flow.is_bound_to(scene)
            or flow._poses == poses or flow.motion != vectors or scene.primary != image
            or scene._world_blas != blas or scene.frame_id() != 0
            or scene._last_frame != 1): return "actors_commit"
    # Retire the prior atlas exactly as the live view does. A stale sampler
    # would invalidate the new set. Keep a separate white tile for later tests.
    rd.free_rid(atlas)
    atlas = RID()
    if not rd.uniform_set_is_valid(scene._bindings): return "growth_sampler"
    fmt.width = 1
    atlas = rd.texture_create(fmt, RDTextureView.new(), [PackedByteArray([255, 255, 255, 255])])
    if not atlas.is_valid(): return "growth_restore"
    return ""

func _draw_sample(frame: int) -> void:
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 1,1]).to_byte_array()
    var lights := PackedFloat32Array([-12,8,0,0, 256,256,256,0]).to_byte_array()
    var moving := PackedByteArray()
    # The second sample's occluder is completely behind the camera.
    if frame == 2:
        var growth := _check_growth()
        if not growth.is_empty():
            _finish(growth)
            return
        camera.encode_float(4, 1.0)
        moving = _quad(-2, 4, 1)
        for p in range(20, moving.size(), 40):
            moving.encode_u32(p, 1)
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
    var failure := _brush_motion(false)
    if failure.is_empty(): failure = _brush_motion(true)
    if failure.is_empty(): failure = _pickup_turn()
    if failure.is_empty(): failure = _wave_motion()
    resolver.close()
    if not failure.is_empty():
        _finish(failure)
        return
    flow.close()
    scene.close()
    if scene.last_error == "release_hit_range":
        _finish(scene.last_error)
        return
    rd.free_rid(repacked)
    repacked = RID()
    _emitter_sample(2, 1)

# At x=4, one unit along +Y or +Z moves the previous sample eight pixels
# right or down relative to the current hit. Jitter must cancel out.
func _brush_motion(pickup: bool) -> String:
    var view := Camera.new()
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 1,1]).to_byte_array()
    var planes := Vector2(1, 32)
    var centers: Array[Vector2] = [Vector2(-0.5, 0.25), Vector2.ZERO, Vector2(0.25, -0.25), Vector2.ZERO]
    var expected: Array[Vector2] = [Vector2.ZERO, Vector2(4, -2), Vector2.ZERO, Vector2(-2, 2)]
    if pickup: expected[2] = Vector2(2, -2)
    for i in centers.size():
        var frame := scene.frame_id() + 1
        # Insert an unrelated triangle ahead of the brush. Reuse brush 7
        # in a new snapshot, then require recovery on the next frame.
        var first_triangle := int(i != 0)
        var moving := PackedByteArray()
        if first_triangle != 0: moving = _quad(-2, 0, 1).slice(0, Scene.TRIANGLE_BYTES)
        moving.append_array(_quad(4, centers[i].x, 1, centers[i].y))
        var snapshot := 41 if i < 2 else 42
        var brushes := PackedInt32Array([0x51525002 if pickup else 0x51525001,
                71 + i, snapshot, 1, 256 if pickup else 7, first_triangle, 2]).to_byte_array()
        if (not view.prepare(1, frame, frame * 16, camera, planes, scene.world_count,
                first_triangle + 2, SIZE, SIZE, 1, moving, brushes) or view.reset != (i == 0)):
            return "brush_camera_%d" % i
        if not scene.cast_frame(1, frame, camera, moving, PackedByteArray(), Vector3.ZERO,
                view.jitter, planes, frame * 16):
            return "brush_cast_" + scene.last_error
        if not flow.dispatch(1, frame, view.params, view.poses) or not view.commit(frame):
            return "brush_motion_%d" % i
        var vectors := rd.texture_get_data(flow.motion, 0)
        var mask := rd.texture_get_data(flow.validity, 0)
        var depth := rd.texture_get_data(scene.depth, 0)
        var previous := rd.texture_get_data(flow.previous_depth, 0)
        if (mask.size() != SIZE.x * SIZE.y or vectors.size() != mask.size() * 4
                or depth.size() != vectors.size() or previous.size() != vectors.size()):
            return "brush_readback_%d" % i
        # Probe both triangles and the static wall. A new brush snapshot
        # invalidates only the brush, even when the camera history survives.
        for point: Vector2i in [Vector2i(29, 34), Vector2i(35, 28), Vector2i(8, 8)]:
            var wall := point.x == 8
            var pixel := point.y * SIZE.x + point.x
            var offset := pixel * 4
            var delta := Vector2(vectors.decode_half(offset), vectors.decode_half(offset + 2))
            var valid := i > 0 and (wall or pickup or i != 2)
            var distance_units := 8.0 if wall else 4.0
            var z := depth.decode_float(offset)
            var old_z := previous.decode_float(offset)
            if (not delta.is_finite() or delta.distance_to(Vector2.ZERO if wall else expected[i]) > 0.01
                    or mask[pixel] != (255 if valid else 0)
                    or not is_finite(z) or absf(z - distance_units) > 0.001
                    or not is_finite(old_z) or absf(old_z - (distance_units if valid else 0.0)) > 0.001):
                return "brush_correspondence_%d_%d" % [i, pixel]
    print("QR_PATH_PICKUP_FLOW frames=" if pickup else "QR_PATH_BRUSH frames=", centers.size())
    return ""

# A quad at x=4 turns around +Z once per 2048 ms. At 512 ms it projects
# to a vertical line. Start there, then repeat from the opposite side.
func _pickup_turn() -> String:
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 1,1]).to_byte_array()
    var planes := Vector2(1, 32)
    for seed_ms: int in [512, 472]:
        var view := Camera.new()
        for i in 3:
            var frame := scene.frame_id() + 1
            var time_ms := seed_ms if i == 0 else 512 + 40 * i
            var angle := (time_ms - 512) * TAU / 2048.0
            var moving := _quad(4, 0, 1)
            for p in range(0, moving.size(), 40):
                var t := moving.decode_float(p + 4)
                moving.encode_float(p, 4.0 - t * cos(angle))
                moving.encode_float(p + 4, -t * sin(angle))
                moving.encode_float(p + 28, sin(angle))
                moving.encode_float(p + 32, -cos(angle))
            var ranges := PackedInt32Array([0x51525002, 71+i, 41+i, 1, 256, 0, 2]).to_byte_array()
            if (not view.prepare(1, frame, time_ms, camera, planes, scene.world_count,
                    2, SIZE, SIZE, 1, moving, ranges) or view.reset != (i == 0)):
                return "turn_camera_%d" % i
            if not scene.cast_frame(1, frame, camera, moving, PackedByteArray(), Vector3.ZERO,
                    view.jitter, planes, time_ms):
                return "turn_cast_" + scene.last_error
            if not flow.dispatch(1, frame, view.params, view.poses) or not view.commit(frame):
                return "turn_motion_%d" % i
            if i == 0: continue
            var mask := rd.texture_get_data(flow.validity, 0)
            var depth := rd.texture_get_data(scene.depth, 0)
            var previous := rd.texture_get_data(flow.previous_depth, 0)
            var vectors := rd.texture_get_data(flow.motion, 0)
            if (mask.size() != SIZE.x * SIZE.y or depth.size() != mask.size() * 4
                    or previous.size() != depth.size() or vectors.size() != depth.size()):
                return "turn_readback"
            var pixel := 32 * SIZE.x + 32
            var z := depth.decode_float(pixel * 4)
            var old_z := previous.decode_float(pixel * 4)
            # The current ray hits the near half of the quad, never the
            # wall at x=8. Same-side rotation recovers on the third sample.
            if not (z > 3.0 and z < 4.0): return "turn_hit_%d" % i
            if i == 1:
                # The ray is 0.75 pixels right of center. The previous
                # point lay on the center line or mirrored across it.
                var expected := -0.75 if seed_ms == 512 else -1.5
                var dx := vectors.decode_half(pixel * 4)
                if (mask[pixel] != 0 or old_z != 0.0 or not is_finite(dx)
                        or absf(dx - expected) > 0.01):
                    return "turn_invalid_%d" % seed_ms
            elif mask[pixel] != 255 or not (old_z > 3.0 and old_z < 4.0):
                return "turn_recovery_%d" % seed_ms
    print("QR_PATH_PICKUP_TURN frames=6")
    return ""

# A stationary +X view of the wall at x=8. Opposed one-degree FOV waves
# preserve history until both axes narrow abruptly on the final sample.
func _wave_motion() -> String:
    var view := Camera.new()
    var planes := Vector2(1, 32)
    var previous_tan := Vector2.ZERO
    var max_error := 0.0
    for i in 4:
        var frame := scene.frame_id() + 1
        var time_ms := 300 + 16 * i
        var wave := deg_to_rad(sin(time_ms * 0.4 * TAU / 1000.0))
        var tangents := Vector2(tan(PI / 4.0 + wave * 0.5), tan(atan(9.0 / 16.0) - wave * 0.5))
        if i == 3: tangents = Vector2(0.5, 9.0 / 32.0)
        var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1,
                tangents.x, tangents.y]).to_byte_array()
        var cut := i == 0 or i == 3
        var jitter: Vector2 = PHASES[0 if cut else i] / Vector2(16, 18)
        if (not view.prepare(1, frame, time_ms, camera, planes, scene.world_count, 0, SIZE, SIZE, 1)
                or view.reset != cut or not view.jitter.is_equal_approx(jitter)):
            return "wave_camera_%d" % time_ms
        if not scene.cast_frame(1, frame, camera, PackedByteArray(), PackedByteArray(),
                Vector3.ZERO, view.jitter, planes, time_ms):
            return "wave_cast_" + scene.last_error
        if (not flow.dispatch(1, frame, view.params, view.poses)
                or not resolver.resolve(1, frame, view.jitter, view.reset) or not view.commit(frame)):
            return "wave_motion_%d" % time_ms
        var history := rd.texture_get_data(resolver.history_for_check(), 0)
        if history.size() != SIZE.x * SIZE.y * 8: return "wave_history_readback"
        var vectors := rd.texture_get_data(flow.motion, 0)
        var mask := rd.texture_get_data(flow.validity, 0)
        var depth := rd.texture_get_data(scene.depth, 0)
        var previous := rd.texture_get_data(flow.previous_depth, 0)
        if (mask.size() != SIZE.x * SIZE.y or vectors.size() != mask.size() * 4
                or depth.size() != vectors.size() or previous.size() != vectors.size()):
            return "wave_readback_%d" % time_ms
        # Project the same ray with the previous half-angle tangents. Motion
        # excludes jitter, but the current ray starts at the jittered sample.
        for point: Vector2i in [Vector2i(8, 13), Vector2i(55, 50)]:
            var pixel := point.y * SIZE.x + point.x
            var offset := pixel * 4
            var z := depth.decode_float(offset)
            var old_z := previous.decode_float(offset)
            if (mask[pixel] != (0 if cut else 255) or not is_finite(z) or absf(z - 8.0) > 0.001
                    or not is_finite(old_z) or absf(old_z - (0.0 if cut else 8.0)) > 0.001):
                return "wave_depth_%d_%d" % [time_ms, pixel]
            var age := history.decode_half(pixel * 8 + 6)
            if age != (1.0 if cut else float(i + 1)):
                return "wave_history_%d_%d_%s" % [time_ms, pixel, age]
            var ray := Vector2(point) + Vector2(0.5, 0.5) - jitter - Vector2(SIZE) * 0.5
            var expected := Vector2.ZERO if cut else ray * (tangents / previous_tan - Vector2.ONE)
            var delta := Vector2(vectors.decode_half(offset), vectors.decode_half(offset + 2))
            # At ~0.011 px per axis, one half-float step is under 0.000008 px.
            if not delta.is_finite() or delta.distance_to(expected) > 0.00005:
                return "wave_delta_%d_%d_%s" % [time_ms, pixel, delta]
            max_error = maxf(max_error, delta.distance_to(expected))
        previous_tan = tangents
    print("QR_PATH_WAVE frames=4 max_error_px=", max_error)
    return ""

# Look directly at the panel, then light its base with a green point.
# Both ordinary and composited panels must keep their diffuse response.
func _panel_face(direct: Scene, camera: PackedByteArray, composited: bool) -> String:
    var reverse := camera.duplicate()
    reverse.encode_float(12, -1.0)
    reverse.encode_float(28, -1.0)
    var center := (32 * SIZE.x + 32) * 8
    for frame in [9, 10]:
        var lights := PackedByteArray()
        if frame == 10:
            lights = PackedFloat32Array([0,0,0,0, 0,4,0,0]).to_byte_array()
        if not direct.cast_frame(1, frame, reverse, PackedByteArray(), lights,
                Vector3.ZERO, Vector2(0.5, 0.5), Vector2(1, 32)):
            return "panel_cast_" + direct.last_error
        var image := rd.texture_get_data(direct.radiance, 0)
        var guide := rd.texture_get_data(direct.diffuse, 0)
        if image.size() != SIZE.x * SIZE.y * 8 or guide.size() != image.size():
            return "panel_readback"
        var red := image.decode_half(center)
        var green := image.decode_half(center + 2)
        var filterable := guide.decode_half(center + 6)
        if (red != (0.0 if composited else 16.0) or filterable != float(composited)
                or not is_finite(green) or (green != 0.0 if frame == 9 else green <= 0.0)
                or image.decode_half(center + 4) != 0.0):
            return "panel_face_%d_%f_%f_%f" % [frame,red,green,filterable]
    return ""

# At a one-vertex limit the sampled light has no competing BSDF path.
# Reuse the large static panel and compare with its direct area integral.
func _terminal_emitter(world: PackedByteArray, materials: PackedByteArray,
        composited := false) -> String:
    var direct := Scene.new()
    var problem := ""
    var red := 0.0
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 1,1]).to_byte_array()
    if not direct.start(1, SIZE, world, 0, materials, atlas, PackedByteArray(), 1):
        return "terminal_start_" + direct.last_error
    for frame in range(1, 9):
        if not direct.cast_frame(1, frame, camera, PackedByteArray(), PackedByteArray(),
                Vector3.ZERO, Vector2.ZERO, Vector2(1, 32)):
            problem = "terminal_cast_" + direct.last_error
            break
        var pixels := rd.texture_get_data(direct.radiance, 0)
        if pixels.size() != SIZE.x * SIZE.y * 8:
            problem = "terminal_readback"
            break
        for y in range(24, 40):
            for x in range(24, 40):
                red += pixels.decode_half((y * SIZE.x + x) * 8)
    if problem.is_empty(): problem = _panel_face(direct, camera, composited)
    direct.close()
    if direct.last_error == "release_hit_range": return direct.last_error
    if not problem.is_empty(): return problem
    var mean := red / (8 * 256)
    print("QR_PATH_PANEL mean=" if composited else "QR_PATH_TERMINAL mean=", mean)
    if not is_finite(mean) or absf(mean - EMITTER_LARGE_MEAN) > 0.08 * EMITTER_LARGE_MEAN:
        return "terminal_weight"
    return ""

# Split the near square into red and blue light-only halves at 3:1 power.
# The far green square has a static half and a moving half three times as
# bright. One vertex isolates the two direct samples from indirect returns.
func _mixed_emitters(world: PackedByteArray, materials: PackedByteArray,
        far_panel: PackedByteArray, camera: PackedByteArray) -> String:
    var table := materials.duplicate()
    table.encode_float(Scene.MATERIAL_BYTES + 16, 48.0)
    var green := table.slice(0, Scene.MATERIAL_BYTES)
    green.encode_float(20, 16.0)
    table.append_array(green)
    green.encode_float(20, 48.0)
    table.append_array(green)
    var geometry := world.duplicate()
    geometry.append_array(far_panel.slice(0, Scene.TRIANGLE_BYTES))
    var moving := _quad(-1, 48, 8)
    moving.append_array(far_panel.slice(Scene.TRIANGLE_BYTES))
    for corner in 3:
        var p := corner * Scene.VERTEX_BYTES + 20
        geometry.encode_u32(3 * Scene.TRIANGLE_BYTES + p, 2)
        geometry.encode_u32(4 * Scene.TRIANGLE_BYTES + p, 3)
        moving.encode_u32(2 * Scene.TRIANGLE_BYTES + p, 4)
    # 7/8 power and 1/8 uniform give red 23/32 of the tickets.
    const RED_MASS := 23.0 / 32.0
    var expected := PackedInt32Array([1, 2, 2, 23 << 19, 3, 1 << 24, 4])
    if Scene._emitters(geometry, table) != expected.to_byte_array(): return "mixed_table"
    if not scene.start(3, SIZE, geometry, 3, table, atlas, PackedByteArray(), 1):
        return "mixed_start_" + scene.last_error
    var red_hits := 0
    var sums := Vector2.ZERO
    for frame in range(1, 5):
        var full := frame % 2 == 1
        if not scene.cast_frame(3, frame, camera, moving if full else PackedByteArray(),
                PackedByteArray(), Vector3.ZERO, Vector2.ZERO, Vector2(1, 32)):
            return "mixed_cast_" + scene.last_error
        var pixels := rd.texture_get_data(scene.radiance, 0)
        if pixels.size() != SIZE.x * SIZE.y * 8: return "mixed_readback"
        var ordinary := 0.0
        for y in range(24, 40):
            for x in range(24, 40):
                var p := (y * SIZE.x + x) * 8
                var pair := Vector2(pixels.decode_half(p), pixels.decode_half(p + 4))
                if not pair.is_finite() or (pair.x > 0) == (pair.y > 0): return "mixed_additive"
                if pair.x > 0: red_hits += 1
                sums += pair
                ordinary += pixels.decode_half(p + 2)
        var reference := FAR_LARGE_MEAN * (2.0 if full else 0.5)
        if not is_finite(ordinary) or absf(ordinary / 256 - reference) > 0.08 * reference:
            return "mixed_tail_%d_%f" % [frame, ordinary / 256]
    scene.close()
    if scene.last_error == "release_hit_range": return scene.last_error
    # Condition on the observed sample counts to test inverse probability
    # independently of selection noise. Symmetry gives each half equal area integral.
    if absf(red_hits / 1024.0 - RED_MASS) > 0.05: return "mixed_frequency_%d" % red_hits
    var red := sums.x * RED_MASS / red_hits
    var blue := sums.y * (1.0 - RED_MASS) / (1024 - red_hits)
    if (absf(red / (1.5 * EMITTER_LARGE_MEAN) - 1.0) > 0.08
            or absf(blue / (0.5 * EMITTER_LARGE_MEAN) - 1.0) > 0.08):
        return "mixed_weight_%f_%f" % [red, blue]
    print("QR_PATH_MIXED red_hits=", red_hits, " red=", red, " blue=", blue)
    return ""

# Two light-only squares share the ordinary panel's area integrals. Rays to
# the far blue panel and green point must pass through the near red panel.
func _light_only(world: PackedByteArray, materials: PackedByteArray) -> String:
    var table := materials.slice(0, 2 * Scene.MATERIAL_BYTES)
    var offset := Scene.MATERIAL_BYTES
    table.encode_u32(offset + 36, 0x4000)
    var fmt := rd.texture_get_format(atlas)
    # Reject alpha cutoff, zero emission, actor flags, UV and panel flags.
    for edit in [[12, 0x3f000000], [16, 0], [32, 0x80000000],
            [36, 0x40004000], [36, 0x80004000]]:
        var invalid := table.duplicate()
        invalid.encode_u32(offset + edit[0], edit[1])
        if Scene._valid_materials(invalid, fmt): return "light_only_material_%s" % [edit]
    var transforms := PackedByteArray()
    transforms.resize(2 * Scene.UV_BYTES)
    transforms.fill(0)
    transforms.encode_float(Scene.UV_BYTES, 1.0)
    if Scene._valid_uv(table, transforms): return "light_only_transform"
    var blue := table.slice(offset)
    blue.encode_float(16, 0.0)
    blue.encode_float(24, 16.0)
    table.append_array(blue)
    var far_panel := _quad(-22, 0, 8)
    for corner in 6: far_panel.encode_u32(corner * Scene.VERTEX_BYTES + 20, 2)
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 1,1]).to_byte_array()
    var problem := _mixed_emitters(world, table, far_panel, camera)
    if not problem.is_empty(): return problem
    var geometry := world.duplicate()
    geometry.append_array(far_panel)
    if not scene.start(3, SIZE, geometry, 2, table, atlas):
        return "light_only_start_" + scene.last_error
    var point := PackedFloat32Array([-24,0,0,0, 0,1024,0,0]).to_byte_array()
    var planes := Vector2(1, 32)
    var mean := Vector2.ZERO
    for frame in range(1, 6):
        var blocked := frame == 5
        var moving := _quad(-1, 0, 16) if blocked else PackedByteArray()
        if not scene.cast_frame(3, frame, camera, moving, point, Vector3.ZERO, Vector2.ZERO, planes):
            return "light_only_cast_" + scene.last_error
        var pixels := rd.texture_get_data(scene.radiance, 0)
        if pixels.size() != SIZE.x * SIZE.y * 8: return "light_only_readback"
        for y in range(24, 40):
            for x in range(24, 40):
                var p := (y * SIZE.x + x) * 8
                var rgb := Vector3(pixels.decode_half(p), pixels.decode_half(p + 2),
                        pixels.decode_half(p + 4))
                if not rgb.is_finite() or (rgb != Vector3.ZERO if blocked else rgb.y <= 0.0):
                    return "light_only_shadow_%d" % frame
                # Only one panel can be sampled. A continuation must see neither.
                if rgb.x > 0.0 and rgb.z > 0.0: return "light_only_continuation"
                mean += Vector2(rgb.x, rgb.z)
        if frame == 1:
            var reflected := rd.texture_get_data(scene.hit_distance, 0)
            if (reflected.size() != SIZE.x * SIZE.y * 4
                    or reflected.decode_float((32 * SIZE.x + 32) * 4) != 0.0):
                return "light_only_reflection"
    mean /= 4 * 256
    if (absf(mean.x - EMITTER_LARGE_MEAN) > 0.08 * EMITTER_LARGE_MEAN
            or absf(mean.y - FAR_LARGE_MEAN) > 0.08 * FAR_LARGE_MEAN):
        return "light_only_energy_%f_%f" % [mean.x, mean.y]
    # Looking back through both panels must leave the primary ray on the sky.
    camera.encode_float(12, -1.0)
    camera.encode_float(28, -1.0)
    if not scene.cast_frame(3, 6, camera, PackedByteArray(), point, Vector3.ZERO, Vector2.ZERO, planes):
        return "light_only_reverse_" + scene.last_error
    var depth := rd.texture_get_data(scene.depth, 0)
    if depth.size() != SIZE.x * SIZE.y * 4 or depth.decode_float((32 * SIZE.x + 32) * 4) != 0.0:
        return "light_only_primary"
    if (scene.cast_frame(3, 7, camera, far_panel, point, Vector3.ZERO, Vector2.ZERO, planes)
            or scene.last_error != "moving"):
        return "light_only_actor"
    scene.close()
    if scene.last_error == "release_hit_range": return scene.last_error
    print("QR_PATH_LIGHT_ONLY red=", mean.x, " blue=", mean.y)
    return ""

# Each pair repeats the small and large off-camera red emitter. Generations
# 2/3 are static, 4/5 move both triangles, 6/7 split them across the BLASes.
# The receiver barely covers the central 16x16, limiting indirect returns.
func _emitter_sample(generation: int, frame: int) -> void:
    var small := generation % 2 == 0
    var half_width := 1.0 if small else 8.0
    var dynamic := generation >= 4
    var mixed := generation >= 6
    var distant := dynamic and not mixed and frame == 5
    var emitter := _quad(-22 if distant else -2, 0, half_width)
    for corner in 6: emitter.encode_u32(corner * Scene.VERTEX_BYTES + 20, 1)
    var split := Scene.TRIANGLE_BYTES if mixed else (0 if dynamic else emitter.size())
    if frame == 1:
        var base := PackedFloat32Array([1, 1, 1, 0, 0, 0, 0, 0.7, 0, 0, 0, 0]).to_byte_array()
        base.encode_u32(40, 1)
        base.encode_u32(44, 1)
        var source := base.duplicate()
        source.encode_float(16, 16.0)
        var blocker := base.duplicate()
        blocker.encode_float(12, 0.5)
        blocker.encode_u32(32, 0x80000000)
        base.append_array(source)
        if generation == 3: base.append_array(blocker)
        var world := _quad(8, 0, 2.1)
        if split > 0: world.append_array(emitter.slice(0, split))
        if generation == 3:
            var problem := _terminal_emitter(world, base)
            if problem.is_empty():
                var panel := base.duplicate()
                panel.encode_u32(Scene.MATERIAL_BYTES + 36, 0x80000000)
                problem = _terminal_emitter(world, panel, true)
            if problem.is_empty(): problem = _light_only(world, base)
            if not problem.is_empty():
                _finish(problem)
                return
        var capacity := 1 if mixed else (4 if dynamic else 2)
        if not scene.start(generation, SIZE, world, capacity, base, atlas):
            _finish("emitter_" + scene.last_error)
            return
    if mixed and frame == 2:
        # Keep a nonempty static emitter prefix across a live BLAS swap.
        # This radiance-only fixture has no dependent motion buffers.
        var accept := func(_scene, _buffer, _capacity): return true
        if not scene.grow_actors(generation, 4, accept):
            _finish("emitter_growth")
            return
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 1,1]).to_byte_array()
    # Prefix two non-emissive moving faces, then move them clear of the light.
    # Keep their slots for the unblocked draw to test nonzero local indices.
    var moving := PackedByteArray()
    if frame == 2: moving = _quad(-1, 0, 16)
    # A black blocker covers the large static panel. Only frame 5 prevents
    # the BSDF path from reaching a panel still visible to direct samples.
    # In 6 the cutout rejects it, and in 7 it is behind the sampled panel.
    var panel_test := generation == 3 and frame >= 4
    if panel_test:
        moving = _quad(-3 if frame == 7 else -1, 0, 16)
        for p in range(0, moving.size(), Scene.VERTEX_BYTES):
            moving.encode_u32(p + 20, 0 if frame == 4 else 2)
            moving.encode_u32(p + 24, 0 if frame == 6 else 0xff000000)
    if dynamic and frame == 3: moving = _quad(-1, 48, 16)
    if dynamic and frame != 4: moving.append_array(emitter.slice(split))
    if not scene.cast_frame(generation, frame, camera, moving, PackedByteArray(), Vector3.ZERO,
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
    print("QR_PATH_EMITTER frame=", frame, " lit=", lit, " half_width=", half_width,
            " mean=", mean, " generation=", generation)
    # Frame 4 blocks the static panel or removes the moving emitters.
    # Only the mixed case retains a visible half of the source.
    var dark := frame == 2 or (frame == 4 and not mixed)
    if (dark and red != 0.0) or (not dark and lit < 240):
        _finish("emitter_shadow")
        return
    # Allow sampling noise and a small positive contribution from extra bounces.
    var expected := EMITTER_SMALL_MEAN if small else EMITTER_LARGE_MEAN
    if distant: expected = FAR_SMALL_MEAN if small else FAR_LARGE_MEAN
    if frame == 4 and mixed: expected *= 0.5
    if panel_test and not dark:
        # Compare with the unblocked area integral. Missing continuation
        # energy biases this scene about 30% low, double counting about 30% high.
        if absf(mean - EMITTER_LARGE_MEAN) > 0.15 * EMITTER_LARGE_MEAN:
            _finish("emitter_mis_%d" % frame)
            return
        if frame == 7:
            print("QR_PATH_EMITTER_MIS ordinary=dark no_shadow=lit cutout=lit behind=lit")
    elif not dark and (mean < 0.80 * expected or mean > 1.25 * expected):
        _finish("emitter_energy")
        return
    # Frame 1 keeps the random seed, geometry and emitter ordering identical.
    # The BLAS split alone must not change either sampling strategy's weight.
    if frame == 1:
        if not dynamic:
            static_means.append(mean)
        else:
            var reference := static_means[0 if small else 1]
            if absf(mean - reference) > 0.03 * reference:
                _finish("emitter_split_%d" % generation)
                return
    var last_frame := 5 if mixed else (6 if dynamic else 3)
    if generation == 3: last_frame = 7
    if frame < last_frame:
        _next_emitter.call_deferred(generation, frame + 1)
        return
    scene.close()
    if scene.last_error == "release_hit_range":
        _finish(scene.last_error)
        return
    if generation < 7:
        _next_emitter.call_deferred(generation + 1, 1)
    else:
        _start_present()

func _next_emitter(generation: int, frame: int) -> void:
    await process_frame
    RenderingServer.call_on_render_thread(_emitter_sample.bind(generation, frame))

func _start_present() -> void:
    # Match the desktop color, distance and device depth attachments.
    var fmt := RDTextureFormat.new()
    fmt.width = SIZE.x
    fmt.height = SIZE.y
    for kind: RenderingDevice.DataFormat in [RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM,
            RenderingDevice.DATA_FORMAT_R32_SFLOAT, RenderingDevice.DATA_FORMAT_D32_SFLOAT]:
        fmt.format = kind
        fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
        if kind == RenderingDevice.DATA_FORMAT_D32_SFLOAT:
            fmt.usage_bits |= RenderingDevice.TEXTURE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT
        else:
            fmt.usage_bits |= RenderingDevice.TEXTURE_USAGE_COLOR_ATTACHMENT_BIT
        var image := rd.texture_create(fmt, RDTextureView.new())
        if not image.is_valid():
            _finish("present_attachment")
            return
        attachments.append(image)
    framebuffer = rd.framebuffer_create(attachments)
    if not framebuffer.is_valid():
        _finish("present_framebuffer")
        return
    # The first uniform midtone meters to 0.021 before the display curve.
    var inputs := _present_inputs(Vector2.ZERO, false, 8.0, true)
    var reason := _present_draw(inputs, Vector2.ZERO)
    var color := PackedByteArray()
    if reason.is_empty(): color = rd.texture_get_data(attachments[0], 0)
    presenter.close()
    for image in inputs:
        if image.is_valid(): rd.free_rid(image)
    if color.size() != SIZE.x * SIZE.y * 4 or absi(color[0] - 39) > 1:
        _finish("present_midtone")
        return
    print("QR_PATH_MIDTONE code=", color[0])
    for larger: bool in [false, true]:
        for bright: bool in [false, true]:
            reason = _identity_sample(larger, bright)
            if not reason.is_empty():
                _finish("identity_%s_%s_%s" % [larger, bright, reason])
                return
    print("QR_PATH_IDENTITY exposures=2 scales=2")
    reason = ContrastScene.check_edge(self)
    if reason.is_empty(): reason = ContrastScene.check_pickup(self)
    if not reason.is_empty():
        _finish(reason)
        return
    for value: float in [0.0, 1.0]:
        reason = _identity_meter(value)
        if not reason.is_empty():
            _finish("identity_meter_" + reason)
            return
    print("QR_PATH_IDENTITY_METER cases=2")
    _meter_sample(0)

func _identity_meter(value: float) -> String:
    # The left half is a normal midtone. The right half is an actor
    # label alternating between black and white. Both use valid depth.
    var hdr := Image.create_empty(SIZE.x, SIZE.y, false, Image.FORMAT_RGBAH)
    var depth := Image.create_empty(SIZE.x, SIZE.y, false, Image.FORMAT_RF)
    var device := Image.create_empty(SIZE.x, SIZE.y, false, Image.FORMAT_RF)
    hdr.fill(Color(0.0625, 0.0625, 0.0625))
    depth.fill(Color(4, 0, 0))
    device.fill(Color(0.5, 0, 0))
    var primary := PackedByteArray()
    primary.resize(SIZE.x * SIZE.y * 16)
    primary.fill(0)
    for y in SIZE.y:
        for x in range(SIZE.x >> 1, SIZE.x):
            hdr.set_pixel(x, y, Color(value, value, value))
            primary.encode_u32((y * SIZE.x + x) * 16 + 12, 1)
    var inputs := _present_images(hdr, depth, device, primary, hdr)
    var issue := _present_draw(inputs, Vector2.ZERO)
    if issue.is_empty():
        var pixels := rd.texture_get_data(attachments[0], 0)
        if pixels.size() != SIZE.x * SIZE.y * 4 or absi(pixels[0] - 39) > 1:
            issue = "wall"
    presenter.close()
    for image in inputs:
        if image.is_valid(): rd.free_rid(image)
    return issue

func _meter_inputs(frame: int) -> Array[RID]:
    # The 64 x 32 grid selects odd rows. Keep intervening rows at sky
    # depth to catch filtering of the proxy environment into surface taps.
    var hdr := Image.create_empty(SIZE.x, SIZE.y, false, Image.FORMAT_RGBAH)
    var depth := Image.create_empty(SIZE.x, SIZE.y, false, Image.FORMAT_RF)
    var device := Image.create_empty(SIZE.x, SIZE.y, false, Image.FORMAT_RF)
    var sky := 0.125 if frame == 0 else (0.0 if frame == 1 else 2.0)
    hdr.fill(Color(sky, sky, sky))
    depth.fill(Color.BLACK)
    device.fill(Color.WHITE)
    if frame > 0:
        # 128 equal-weight hits. The geometric mean of 1/256 and 1/1024
        # is 1/512, so the fixed patch at (0,1) reaches 2 * 0.021.
        for y in range(1, SIZE.y, 2):
            for x in 4:
                if frame == 3 and x == 3 and y == 63: continue
                var gray := 1.0 / 256.0 if x < 2 else 1.0 / 1024.0
                if frame >= 3 and (x != 0 or y != 1): gray = 0.5
                hdr.set_pixel(x, y, Color(gray, gray, gray))
                depth.set_pixel(x, y, Color(2, 0, 0))
                device.set_pixel(x, y, Color(0.5, 0, 0))
    return _present_images(hdr, depth, device)

func _mixed_inputs(frame: int) -> Array[RID]:
    # The meter selects (2x+1, 4y+2) in the 128-square color texture.
    # Its texel center maps to (x+0.75, 2y+1.25) before guide jitter.
    var hdr := Image.create_empty(SIZE.x * 2, SIZE.y * 2, false, Image.FORMAT_RGBAH)
    var depth := Image.create_empty(SIZE.x, SIZE.y, false, Image.FORMAT_RF)
    var device := Image.create_empty(SIZE.x, SIZE.y, false, Image.FORMAT_RF)
    hdr.fill(Color(1.0 / 256, 1.0 / 256, 1.0 / 256))
    depth.fill(Color.BLACK)
    device.fill(Color.WHITE)
    var gray := 1.0 / 512 if frame < 3 else 0.5
    for y in 32:
        # A right shift makes both of the last two columns hit guide
        # column 63 after clamping, reaching the 128-sample threshold.
        for x in range(61, 64):
            depth.set_pixel(x, 2 * y, Color(2, 0, 0))
            device.set_pixel(x, 2 * y, Color(0.5, 0, 0))
        for x in range(60, 64):
            hdr.set_pixel(2 * x + 1, 4 * y + 2, Color(gray, gray, gray))
    return _present_images(hdr, depth, device)

func _meter_sample(frame: int, mixed := false) -> void:
    var inputs := _mixed_inputs(frame) if mixed else _meter_inputs(frame)
    var jitter: Vector2 = MIXED_JITTER[frame] if mixed else Vector2.ZERO
    var expected := MIXED_CODES if mixed else METER_CODES
    var reason := _present_draw(inputs, jitter)
    var color := PackedByteArray()
    if reason.is_empty(): color = rd.texture_get_data(attachments[0], 0)
    presenter.release_inputs()
    for image in inputs:
        if image.is_valid(): rd.free_rid(image)
    if not reason.is_empty():
        _finish(reason)
        return
    if color.size() != SIZE.x * SIZE.y * 4:
        _finish("meter_readback")
        return
    var code := color[SIZE.x * 4]
    meter_codes.append(code)
    if absi(code - expected[frame]) > 1:
        _finish("meter_%s_%d_%d" % ["mixed" if mixed else "response", frame, code])
        return
    if frame + 1 == expected.size():
        print("QR_PATH_METER_MIXED codes=" if mixed else "QR_PATH_METER codes=", meter_codes)
        meter_codes.clear()
        presenter.close()
        if mixed: _present_sample(0)
        else: _meter_sample(0, true)
        return
    _next_present.call_deferred(_meter_sample.bind(frame + 1, mixed), 100000)

func _present_inputs(jitter: Vector2, bright: bool, distance_units: float, uniform_gray := false) -> Array[RID]:
    # A dark field pins the initial meter at +6 stops. Only the surrounding
    # field changes during the flash. Rays sample at pixel center minus jitter.
    var gray := 0.5 if bright else 1.0 / 4096.0
    var hdr := Image.create_empty(SIZE.x, SIZE.y, false, Image.FORMAT_RGBAH)
    hdr.fill(Color(gray, gray, gray))
    # A one-pixel vertical surface between bright sky samples. Its ramp must
    # still interpolate vertically when the horizontal sky taps are dropped.
    hdr.fill_rect(Rect2i(31, 28, 3, 8), Color(2, 2, 2))
    for i in 8:
        var a := (i + 1 - jitter.x) / 512.0
        var b := (i + 1 - jitter.y) / 512.0
        hdr.fill_rect(Rect2i(16 + i, 16, 1, 8), Color(a, a, a))
        hdr.fill_rect(Rect2i(40, 40 + i, 8, 1), Color(b, b, b))
        hdr.set_pixel(32, 28 + i, Color(b, b, b))
    if uniform_gray: hdr.fill(Color(0.0625, 0.0625, 0.0625))
    var depth := Image.create_empty(SIZE.x, SIZE.y, false, Image.FORMAT_RF)
    var device := Image.create_empty(SIZE.x, SIZE.y, false, Image.FORMAT_RF)
    # The flashing field is a real surface. Only the two sky strips
    # bordering the one-pixel ramp have miss guides.
    depth.fill(Color(2, 0, 0))
    device.fill(Color(0.5, 0, 0))
    if not uniform_gray:
        for x in [31, 33]:
            depth.fill_rect(Rect2i(x, 28, 1, 8), Color.BLACK)
            device.fill_rect(Rect2i(x, 28, 1, 8), Color.WHITE)
    depth.set_pixel(19, 20, Color(distance_units, 0, 0))
    device.set_pixel(19, 20, Color(1.0 - 1.0 / distance_units, 0, 0))
    return _present_images(hdr, depth, device)

func _present_images(hdr: Image, depth: Image, device: Image,
        primary: PackedByteArray = PackedByteArray(), radiance: Image = null) -> Array[RID]:
    var fmt := RDTextureFormat.new()
    fmt.width = hdr.get_width()
    fmt.height = hdr.get_height()
    fmt.format = RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT
    fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
    var inputs: Array[RID] = [rd.texture_create(fmt, RDTextureView.new(), [hdr.get_data()])]
    fmt.width = depth.get_width()
    fmt.height = depth.get_height()
    fmt.format = Scene.SCALAR
    for guide: Image in [depth, device]:
        inputs.append(rd.texture_create(fmt, RDTextureView.new(), [guide.get_data()]))
    if primary.is_empty():
        primary.resize(fmt.width * fmt.height * 16)
        primary.fill(0)
    fmt.format = Scene.IDS
    inputs.append(rd.texture_create(fmt, RDTextureView.new(), [primary]))
    if radiance == null:
        radiance = Image.create_empty(fmt.width, fmt.height, false, Image.FORMAT_RGBAH)
        radiance.fill(Color.BLACK)
    fmt.format = Scene.HDR
    inputs.append(rd.texture_create(fmt, RDTextureView.new(), [radiance.get_data()]))
    return inputs

func _present_draw(inputs: Array[RID], jitter: Vector2, world_count := 0, opaque_sky := false) -> String:
    var sr := inputs.size() == 7
    if not presenter.start(rd, framebuffer, inputs[0], inputs[1], inputs[2], inputs[3], inputs[4],
            5 if sr else 0, inputs[5] if sr else RID(), inputs[6] if sr else RID()):
        return "present_" + presenter.last_error
    presenter.framebuffer_extent = SIZE
    presenter.opaque_sky = opaque_sky
    if not presenter.meter(jitter): return "present_meter"
    var list := rd.draw_list_begin(framebuffer, RenderingDevice.DRAW_CLEAR_ALL,
            PackedColorArray([Color.BLACK, Color.BLACK]), 1.0, 0)
    if list == RenderingDevice.INVALID_ID: return "present_list"
    presenter.draw(list, jitter, world_count)
    rd.draw_list_end()
    return presenter.last_error

# The 64-square display receives either native or reconstructed color.
# Shift the 32-square guide by -3/8 so output column 34 hits the actor
# and 32 hits the wall. Omitting jitter would exchange those assignments.
func _identity_sample(larger: bool, bright: bool) -> String:
    var side := 32 if larger else 64
    var center := side >> 1
    var jitter := Vector2(-0.375, 0.0 if larger else 0.25)
    var row := 33 if larger else 32
    var actor := 34 if larger else 32
    var wall := 32 if larger else 33
    # Fresh meters clamp to -2.5 or +6 stops. Only the wall should respond.
    var field := 0.5 if bright else 1.0 / 4096.0
    var hdr := Image.create_empty(SIZE.x, SIZE.y, false, Image.FORMAT_RGBAH)
    hdr.fill(Color(field, field, field))
    hdr.fill_rect(Rect2i(wall, row, 1, 2), Color(0.0625, 0.0625, 0.0625))
    hdr.fill_rect(Rect2i(actor, row, 1, 2), Color(2, 0, 2))
    var depth := Image.create_empty(side, side, false, Image.FORMAT_RF)
    var device := Image.create_empty(side, side, false, Image.FORMAT_RF)
    depth.fill(Color(2, 0, 0))
    device.fill(Color(0.5, 0, 0))
    var primary := PackedByteArray()
    primary.resize(side * side * 16)
    primary.fill(0)
    var raw := Image.create_empty(side, side, false, Image.FORMAT_RGBAH)
    raw.fill(Color(0, 1, 1))
    # A one-pixel column surrounded by unrelated colors. Only vertical
    # interpolation is valid. Both probes land 1/4 of a row below center.
    for y: int in [center, center + 1]:
        primary.encode_u32((y * side + center) * 16 + 12, 1)
        raw.set_pixel(center, y, Color(0.5, 0.0625 if y == center else 0.3125, 0.03125))
        depth.set_pixel(center, y, Color(4, 0, 0))
        device.set_pixel(center, y, Color(0.75, 0, 0))
    var inputs := _present_images(hdr, depth, device, primary, raw)
    var reason := ""
    if RID() in inputs:
        reason = "inputs"
    elif not larger and not bright:
        # Reject absent and wrongly typed guides before recording a draw.
        for bad: RID in [RID(), inputs[1]]:
            if presenter.start(rd, framebuffer, inputs[0], inputs[1], inputs[2], bad, inputs[4]):
                reason = "accepted_primary"
                break
            if presenter.start(rd, framebuffer, inputs[0], inputs[1], inputs[2], inputs[3], bad):
                reason = "accepted_radiance"
                break
    if reason.is_empty(): reason = _present_draw(inputs, jitter)
    if reason.is_empty(): reason = _identity_readback(row, actor, wall, bright)
    presenter.close()
    for image in inputs:
        if image.is_valid(): rd.free_rid(image)
    return reason

func _identity_readback(row: int, actor: int, wall: int, bright: bool) -> String:
    var color := rd.texture_get_data(attachments[0], 0)
    var distance_map := rd.texture_get_data(attachments[1], 0)
    var device := rd.texture_get_data(attachments[2], 0)
    var bytes := SIZE.x * SIZE.y * 4
    if color.size() != bytes or distance_map.size() != bytes or device.size() != bytes:
        return "readback"
    # Linear (0.5, 0.125, 0.03125) encoded once to sRGB. The wall is
    # 1/16 at the meter limit, then Reinhard mapped and sRGB encoded.
    var gray := 27 if bright else 231
    for x: int in [actor, wall]:
        var offset := (row * SIZE.x + x) * 4
        var expected := Vector3i(188, 99, 49) if x == actor else Vector3i(gray, gray, gray)
        for channel in 3:
            if absi(color[offset + channel] - expected[channel]) > 1:
                return "color_%d_%d_%d" % [x, channel, color[offset + channel]]
        if (color[offset + 3] != 255 or distance_map.decode_float(offset) != (4.0 if x == actor else 2.0)
                or device.decode_float(offset) != (0.75 if x == actor else 0.5)):
            return "depth_%d" % x
    return ""

func _present_sample(frame: int) -> void:
    var step := frame - PHASES.size()
    var jitter: Vector2 = PHASES[frame] / Vector2(16, 18) if step < 0 else Vector2.ZERO
    var distance_units := 8.0 if frame % 2 == 0 else 4.0
    var inputs := _present_inputs(jitter, step in [0, 1], distance_units)
    var reason := _present_draw(inputs, jitter)
    var color := PackedByteArray()
    var distance_map := PackedByteArray()
    var z := PackedByteArray()
    if reason.is_empty():
        color = rd.texture_get_data(attachments[0], 0)
        distance_map = rd.texture_get_data(attachments[1], 0)
        z = rd.texture_get_data(attachments[2], 0)
    presenter.release_inputs()
    for image in inputs:
        if image.is_valid(): rd.free_rid(image)
    if not reason.is_empty():
        _finish(reason)
        return
    var bytes := SIZE.x * SIZE.y * 4
    if color.size() != bytes or distance_map.size() != bytes or z.size() != bytes:
        _finish("present_readback")
        return
    var patch := (20 * SIZE.x + 19) * 4
    if (distance_map.decode_float(patch) != distance_units
            or z.decode_float(patch) != 1.0 - 1.0 / distance_units):
        _finish("present_guides_%d" % frame)
        return
    if step < 0:
        if (absi(color[patch] - ISOLATED_CODES[frame]) > 1 or color[patch] != color[patch+1]
                or color[patch] != color[patch+2] or color[patch+3] != 255):
            _finish("present_isolated_%d_%d" % [frame, color[patch]])
            return
        for i in RAMP_CODES.size():
            var edge := ((29 + i) * SIZE.x + 32) * 4
            if (absi(color[edge] - RAMP_CODES[i]) > 1
                    or distance_map.decode_float(edge) != 2.0 or z.decode_float(edge) != 0.5
                    or distance_map.decode_float(edge + 4) != 0.0 or z.decode_float(edge + 4) != 1.0):
                _finish("present_sky_edge_%d_%d" % [frame, i])
                return
            # Keep the horizontal interpolation ramp clear of the isolated depth step.
            for pixel: int in [18 * SIZE.x + 17 + i, (41 + i) * SIZE.x + 44]:
                var p := pixel * 4
                if (absi(color[p] - RAMP_CODES[i]) > 1 or color[p] != color[p + 1]
                        or color[p] != color[p + 2] or color[p + 3] != 255):
                    _finish("present_alignment_%d" % frame)
                    return
    else:
        response.append(color[patch])
        if absi(color[patch] - RESPONSE_CODES[step]) > 1:
            _finish("present_response_%d_%d" % [step, color[patch]])
            return
        if step + 1 == RESPONSE_CODES.size():
            print("QR_PATH_PRESENT phases=", PHASES.size(), " response=", response)
            _next_sun.call_deferred(1)
            return
    var delay_us := 100000 if frame + 1 >= PHASES.size() else 0
    _next_present.call_deferred(_present_sample.bind(frame + 1), delay_us)

func _next_present(sample: Callable, delay_us: int) -> void:
    # Reach the meter's 100 ms clamp without sleeping on the render thread.
    var deadline := Time.get_ticks_usec() + delay_us
    await process_frame
    while Time.get_ticks_usec() < deadline:
        await process_frame
    RenderingServer.call_on_render_thread(sample)

func _next_sun(frame: int) -> void:
    await process_frame
    RenderingServer.call_on_render_thread(_sun_sample.bind(frame))

func _start_sun(scrolling := false) -> bool:
    var white := PackedFloat32Array([1, 1, 1, 0, 0, 0, 0, 0.7, 0, 0, 0, 0]).to_byte_array()
    white.encode_u32(40, 1)
    white.encode_u32(44, 1)
    var aperture := white.duplicate()
    aperture.encode_u32(44, 0x80000001)
    var mask := white.duplicate()
    mask.encode_float(12, 0.5)
    var actor := white.duplicate()
    white.append_array(aperture)
    white.append_array(mask)
    for flags: int in ACTOR_CASES:
        if flags & 0x4000:
            actor.encode_float(0, 0.125)
            actor.encode_float(4, 0.5)
            actor.encode_float(8, 0.0)
        actor.encode_u32(32, flags)
        white.append_array(actor)
    # Receiver in front of the camera, marked sky behind it. The sun travels
    # along +X and only reaches points that see the opening along -X.
    var world := _quad(8, 0, 10)
    var opening := _quad(-2, 0, 2)
    for p in range(0, opening.size(), Scene.VERTEX_BYTES): opening.encode_u32(p + 20, 1)
    world.append_array(opening)
    if scrolling:
        var blocker := _quad(-1, 0, 16)
        for p in range(0, blocker.size(), Scene.VERTEX_BYTES): blocker.encode_u32(p + 20, 2)
        world.append_array(blocker)
        white.encode_u32(2 * Scene.MATERIAL_BYTES + 32, 1)
        white.encode_u32(2 * Scene.MATERIAL_BYTES + 36, 0x40000000)
        white.encode_u32(2 * Scene.MATERIAL_BYTES + 40, 2)
        var uv := PackedByteArray()
        uv.resize((3 + ACTOR_CASES.size()) * Scene.UV_BYTES)
        uv.fill(0)
        uv.encode_float(2 * Scene.UV_BYTES, 0.25)
        uv.encode_float(2 * Scene.UV_BYTES + 8, 1.0)
        uv.encode_float(2 * Scene.UV_BYTES + 12, 1.0)
        return scene.start(8, SIZE, world, 0, white, atlas, uv)
    return scene.start(8, SIZE, world, 2, white, atlas)

func _sun_sample(frame: int) -> void:
    if frame == 1 and not _start_sun():
        _finish("sun_" + scene.last_error)
        return
    var test: String = SUN_CASES[frame - 1]
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 1,1]).to_byte_array()
    if test == "miss": camera.encode_float(4, 6.0)
    if test.begins_with("primary"):
        camera.encode_float(12, -1.0)
        camera.encode_float(28, -1.0)
    var lights := PackedByteArray()
    if test != "no_sun":
        lights = PackedFloat32Array([-1,0,0,0, 1,0,0,0]).to_byte_array()
        lights.encode_u32(28, 1)
    var moving := PackedByteArray()
    if test == "opaque": moving = _quad(-1, 0, 16)
    if test == "behind": moving = _quad(-3, 0, 1)
    if test in ["cutout", "solid_mask"]:
        moving = _quad(-1, 0, 16)
        for p in range(0, moving.size(), Scene.VERTEX_BYTES):
            moving.encode_u32(p + 20, 2)
            if test == "cutout": moving.encode_u32(p + 24, 0x00ffffff)
    # Pixel (32, 32) now samples the view axis exactly.
    var sky := Vector3(1, 0, 0) if test.begins_with("primary") else Vector3.ZERO
    if not scene.cast_frame(8, frame, camera, moving, lights, sky,
            Vector2(0.5, 0.5), Vector2(1, 32), 0, false, 0, false, test == "primary_raster"):
        _finish("sun_" + test + "_" + scene.last_error)
        return
    var pixels := rd.texture_get_data(scene.radiance, 0)
    var z := rd.texture_get_data(scene.depth, 0)
    var ids := rd.texture_get_data(scene.primary, 0)
    var reflected := rd.texture_get_data(scene.hit_distance, 0)
    var count := SIZE.x * SIZE.y
    if (pixels.size() != count * 8 or z.size() != count * 4
            or ids.size() != count * 16 or reflected.size() != count * 4):
        _finish("sun_readback")
        return
    var center := 32 * SIZE.x + 32
    # Reflections through marked sky are misses. A solid blocker is 9 units
    # from the receiver, less the secondary ray origin bias.
    var expected := 9.0 - 1.0 / 64.0 if test in ["opaque", "solid_mask"] else 0.0
    var distance_units := reflected.decode_float(center * 4)
    if not is_finite(distance_units) or absf(distance_units - expected) > 0.001:
        _finish("sun_reflection_" + test)
        return
    if test.begins_with("primary"):
        for guide: RID in [scene.normals, scene.diffuse, scene.specular]:
            var data := rd.texture_get_data(guide, 0)
            if data.size() != count * 8 or data.decode_u64(center * 8) != 0:
                _finish("sun_sky_material")
                return
    var lit := test in ["open", "recovered", "cutout", "behind"]
    var mean := 0.0
    for y in range(30, 34):
        for x in range(30, 34):
            var pixel := y * SIZE.x + x
            var depth := z.decode_float(pixel * 4)
            var id := ids.decode_u32(pixel * 16)
            if test.begins_with("primary"):
                if depth != 0.0 or id != 0xffffffff:
                    _finish("sun_sky_guides")
                    return
            elif not is_finite(depth) or absf(depth - 8.0) > 0.001 or id > 1:
                _finish("sun_receiver_" + test)
                return
            # Allow the small variation in view angle and half-float rounding.
            var red := pixels.decode_half(pixel * 8)
            if (not is_finite(red) or pixels.decode_half(pixel * 8 + 2) != 0.0
                    or pixels.decode_half(pixel * 8 + 4) != 0.0
                    or (lit and absf(red - SUN_RED) > 0.001)
                    or (not lit and red != (1.0 if test == "primary" else 0.0))):
                _finish("sun_response_" + test)
                return
            mean += red / 16.0
    print("QR_PATH_SUN case=", test, " mean=", mean)
    if frame < SUN_CASES.size():
        _next_sun.call_deferred(frame + 1)
    else:
        _next_visibility.call_deferred(0)

func _next_visibility(index: int) -> void:
    await process_frame
    RenderingServer.call_on_render_thread(_visibility_sample.bind(index))

func _visibility_sample(index: int) -> void:
    # Keep generation 8 and its white receiver. Remove the actor after all
    # masks for both lit and unlit surfaces to catch stale moving instances.
    var present := index < ACTOR_CASES.size()
    var flags: int = ACTOR_CASES[index] if present else 0
    var moving := PackedByteArray()
    if present:
        moving = _quad(4, 1.5, 0.5)
        for p in range(0, moving.size(), Scene.VERTEX_BYTES):
            moving.encode_u32(p + 20, 3 + index)
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 1,1]).to_byte_array()
    # Green point light and red sun both travel along +X to (8,1.5,0).
    var lights := PackedFloat32Array([0,1.5,0,0, 0,64,0,0, -1,0,0,0, 1,0,0,0]).to_byte_array()
    lights.encode_u32(60, 1)
    if not scene.cast_frame(8, SUN_CASES.size() + index + 1, camera, moving, lights,
            Vector3.ZERO, Vector2(0.5, 0.5), Vector2(1, 32)):
        _finish("visibility_" + scene.last_error)
        return
    var pixels := rd.texture_get_data(scene.radiance, 0)
    var z := rd.texture_get_data(scene.depth, 0)
    var ids := rd.texture_get_data(scene.primary, 0)
    var reflected := rd.texture_get_data(scene.hit_distance, 0)
    var count := SIZE.x * SIZE.y
    if (pixels.size() != count * 8 or z.size() != count * 4
            or ids.size() != count * 16 or reflected.size() != count * 4):
        _finish("visibility_readback")
        return
    # Column 20 sees the actor center or the receiver directly behind it.
    var visible := present and not (flags & 0x40000000)
    var pixel := 32 * SIZE.x + 20
    var depth := z.decode_float(pixel * 4)
    var id := ids.decode_u32(pixel * 16)
    var first_id := scene.world_count if visible else 0
    if (not is_finite(depth) or absf(depth - (4.0 if visible else 8.0)) > 0.001
            or id < first_id or id > first_id + 1):
        _finish("visibility_primary_%d" % index)
        return
    var unlit := visible and (flags & 0x4000) != 0
    if (ids.decode_u32(pixel * 16 + 12) & 1) != int(unlit):
        _finish("unlit_marker_%d" % index)
        return
    if unlit:
        var guide := rd.texture_get_data(scene.diffuse, 0)
        if (guide.size() != count * 8 or guide.decode_half(pixel * 8 + 6) != 0.0
                or pixels.decode_half(pixel * 8) != 0.125 or pixels.decode_half(pixel * 8 + 2) != 0.5
                or pixels.decode_half(pixel * 8 + 4) != 0.0):
            _finish("unlit_primary_%d" % index)
            return
    # Column 28 reaches the receiver at y=1, then reflects toward the actor
    # with dy/dx = -1/8. Neither visibility bit may remove this secondary hit.
    var distance_units := reflected.decode_float((32 * SIZE.x + 28) * 4)
    var expected := (4.0 - 1.0 / 64.0) * sqrt(1.0 + 1.0 / 64.0) if present else 0.0
    if not is_finite(distance_units) or absf(distance_units - expected) > 0.001:
        _finish("visibility_reflection_%d" % index)
        return
    # Column 26 misses the actor but lands within its projected shadow.
    # Take minima over three rays to allow occasional positive indirect light.
    var lit := not present or (flags & 0x80000000) != 0
    for channel in 2:
        var minimum := INF
        for row in range(31, 34):
            pixel = row * SIZE.x + 26
            var value := pixels.decode_half(pixel * 8 + channel * 2)
            if not is_finite(value) or value < 0.0 or ids.decode_u32(pixel * 16) > 1:
                _finish("visibility_receiver_%d" % index)
                return
            minimum = minf(minimum, value)
        if (lit and minimum < 0.3) or (not lit and minimum != 0.0):
            _finish("visibility_shadow_%d_%d_%f" % [index, channel, minimum])
            return
    if present:
        _next_visibility.call_deferred(index + 1)
    else:
        print("QR_PATH_UNLIT masks=", ACTOR_CASES.size() - ACTOR_MASKS.size())
        print("QR_PATH_VISIBILITY masks=", ACTOR_MASKS.size(), " removed=1")
        _next_unlit_wall.call_deferred()

func _next_unlit_wall() -> void:
    await process_frame
    RenderingServer.call_on_render_thread(_unlit_wall)

func _unlit_wall() -> void:
    # A camera-hidden identity panel covers almost the entire reflected
    # hemisphere. With no lights it must not illuminate the white receiver.
    var moving := _quad(-1, 0, 512)
    for p in range(0, moving.size(), Scene.VERTEX_BYTES):
        moving.encode_u32(p + 20, 3 + ACTOR_CASES.find(0x40004000))
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 1,1]).to_byte_array()
    var frame := SUN_CASES.size() + ACTOR_CASES.size() + 2
    if not scene.cast_frame(8, frame, camera, moving, PackedByteArray(), Vector3.ZERO,
            Vector2(0.5, 0.5), Vector2(1, 32)):
        _finish("unlit_wall_" + scene.last_error)
        return
    var colors := rd.texture_get_data(scene.radiance, 0)
    var reflected := rd.texture_get_data(scene.hit_distance, 0)
    var count := SIZE.x * SIZE.y
    if colors.size() != count * 8 or reflected.size() != count * 4:
        _finish("unlit_wall_size")
        return
    for i in count:
        var hit := reflected.decode_float(i * 4)
        if not is_finite(hit) or hit < 8.0:
            _finish("unlit_wall_missed")
            return
        for c in 3:
            if colors.decode_half(i * 8 + c * 2) != 0.0:
                _finish("unlit_wall_radiance")
                return
    print("QR_PATH_UNLIT_WALL dark=", count)
    _next_eye.call_deferred(false)

func _next_eye(eye_light: bool) -> void:
    await process_frame
    RenderingServer.call_on_render_thread(_eye_sample.bind(eye_light))

func _eye_sample(eye_light: bool) -> void:
    # The same point source at the camera must shadow normally unless
    # explicitly marked as the eye light. Material 4 hides only primary hits.
    var moving := _quad(4, 0, 0.75)
    for p in range(0, moving.size(), Scene.VERTEX_BYTES):
        moving.encode_u32(p + 20, 4)
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 1,1]).to_byte_array()
    var lights := PackedFloat32Array([0,0,0,0, 64,0,0,0]).to_byte_array()
    var frame := SUN_CASES.size() + ACTOR_CASES.size() + 3 + int(eye_light)
    if not scene.cast_frame(8, frame, camera, moving, lights, Vector3.ZERO,
            Vector2(0.5, 0.5), Vector2(1, 32), 0, eye_light):
        _finish("eye_" + scene.last_error)
        return
    var pixels := rd.texture_get_data(scene.radiance, 0)
    var z := rd.texture_get_data(scene.depth, 0)
    var count := SIZE.x * SIZE.y
    if pixels.size() != count * 8 or z.size() != count * 4:
        _finish("eye_readback")
        return
    var minimum := INF
    for row in range(31, 34):
        var pixel := row * SIZE.x + 32
        var depth := z.decode_float(pixel * 4)
        var red := pixels.decode_half(pixel * 8)
        if not is_finite(depth) or absf(depth - 8.0) > 0.001 or not is_finite(red) or red < 0.0:
            _finish("eye_receiver")
            return
        minimum = minf(minimum, red)
    if (eye_light and minimum < 0.3) or (not eye_light and minimum != 0.0):
        _finish("eye_response_%d_%f" % [int(eye_light), minimum])
        return
    if eye_light:
        print("QR_PATH_EYE_LIGHT ordinary=dark eye=", minimum)
        _next_spot.call_deferred(0)
    else:
        _next_eye.call_deferred(true)

func _next_spot(index: int) -> void:
    await process_frame
    RenderingServer.call_on_render_thread(_spot_sample.bind(index))

func _spot_sample(index: int) -> void:
    # Keep the white receiver at x=8. Column 28 lands at y=1, exactly
    # halfway through the penumbra after the 1/64 surface origin offset.
    var test: String = SPOT_CASES[index]
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 1,1]).to_byte_array()
    var moving := PackedByteArray()
    var lights := PackedFloat32Array([0,0,0,0, 64,0,0,0]).to_byte_array()
    var distance_x := 8.0 - 1.0 / 64.0
    if test != "point":
        lights.encode_u32(28, 0x40000000 | 16382 | (8191 << 14)) # +X
        lights.encode_float(12, 1.0 / (0.95 * distance_x))
    if test == "shadow":
        # Hidden from the camera only. Block the entire cone at x=4.
        moving = _quad(4, 0, 0.75)
        for p in range(0, moving.size(), Scene.VERTEX_BYTES):
            moving.encode_u32(p + 20, 4)
    if test in ["away", "bounce", "selection"]:
        lights.encode_u32(28, 0x40000000 | (8191 << 14)) # -X
        lights.encode_float(12, 8.0)
        # The rear wall alone can return light to the receiver.
        if test == "bounce": moving = _quad(-1, 0, 4)
        if test == "selection":
            # A very bright reversed spot must have zero importance. Only
            # the sampler's uniform 1/128 safety slot should select it.
            lights.encode_float(16, 1.0e8)
            lights.append_array(PackedFloat32Array([0,0,0,0, 64,0,0,0]).to_byte_array())
    if test == "folded":
        # Quantized lower-hemisphere axis (2,1,-1) in a narrow cone.
        lights.encode_u32(28, 0x40000000 | 14334 | (12287 << 14))
        lights.encode_float(4, -distance_x * 0.5)
        lights.encode_float(8, distance_x * 0.5)
        lights.encode_float(12, 0.001)
    var frame := SUN_CASES.size() + ACTOR_CASES.size() + 5 + index
    if not scene.cast_frame(8, frame, camera, moving, lights, Vector3.ZERO,
            Vector2(0.5, 0.5), Vector2(1, 32)):
        _finish("spot_" + test + "_" + scene.last_error)
        return
    var pixels := rd.texture_get_data(scene.radiance, 0)
    var z := rd.texture_get_data(scene.depth, 0)
    if pixels.size() != SIZE.x * SIZE.y * 8 or z.size() != SIZE.x * SIZE.y * 4:
        _finish("spot_readback")
        return
    var hits := 0
    for i in SIZE.x * SIZE.y:
        var red := pixels.decode_half(i * 8)
        var depth := z.decode_float(i * 4)
        if not is_finite(red) or red < 0.0 or not is_finite(depth) or absf(depth - 8.0) > 0.001:
            _finish("spot_receiver_" + test)
            return
        if red > 0.0: hits += 1
    var center := (32 * SIZE.x + 32) * 8
    var axis := pixels.decode_half(center)
    var edge := pixels.decode_half(center - 4 * 8)
    var outside := pixels.decode_half(center - 5 * 8)
    var valid := false
    match test:
        "point":
            point_reference = Vector2(axis, edge)
            valid = absf(axis - SUN_RED * 64.0 / (distance_x * distance_x)) < 0.001 and edge > 0.25
        "cone":
            valid = axis == point_reference.x and absf(edge - 0.5 * point_reference.y) < 0.001 and outside == 0.0
        "shadow", "away": valid = hits == 0
        "bounce": valid = hits > 32
        "folded": valid = axis > 0.15 and hits == 1
        "selection": valid = hits > SIZE.x * SIZE.y * 0.95
    if not valid:
        _finish("spot_%s_%f_%f_%f_%d" % [test, axis, edge, outside, hits])
        return
    print("QR_PATH_SPOT case=", test, " axis=", axis, " edge=", edge, " lit=", hits)
    if index + 1 < SPOT_CASES.size():
        _next_spot.call_deferred(index + 1)
    else:
        if not _moving_light():
            _finish("moving_light")
            return
        for phase: String in ["off", "on", "shadow", "clear", "moved", "bounded", "gone", "restored", "away", "bounce"]:
            var failure := _flash_sample(phase)
            if not failure.is_empty():
                _finish("flash_" + phase + "_" + failure)
                return
        var issue := _flash_history()
        resolver.close()
        flow.close()
        if not issue.is_empty():
            _finish("flash_history_" + issue)
            return
        _next_gi.call_deferred(1)

func _moving_light() -> bool:
    # Two equal point sources. Four independent draws should miss red
    # about 1/16 of the time and preserve the one-source expectation.
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 0.001,0.001]).to_byte_array()
    var lights := PackedFloat32Array([0,0,0,0, 49,0,0,0, 0,0,0,0, 0,49,0,0]).to_byte_array()
    if not scene.cast_frame(8, scene.frame_id() + 1, camera, _quad(7, 0, 1), lights,
            Vector3.ZERO, Vector2.ZERO, Vector2(1, 32)): return false
    var pixels := rd.texture_get_data(scene.radiance, 0)
    var count := SIZE.x * SIZE.y
    if pixels.size() != count * 8: return false
    var total := 0.0
    var missing := 0
    for i in count:
        var red := pixels.decode_half(i * 8)
        total += red
        if red == 0.0: missing += 1
    var expected := SUN_RED * 49.0 / pow(7.0 - 1.0 / 64.0, 2)
    print("QR_PATH_MOVING red=", total / count, " missing=", missing)
    return absf(total / count - expected) < 0.012 and missing > 160 and missing < 360

# Warm the actual motion and temporal resolve, then switch the red group
# without a camera cut. The blue channel must survive both transitions.
func _flash_history() -> String:
    if not flow.start(scene) or not resolver.start(scene, flow): return "start"
    var view := Camera.new()
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 0.001,0.001]).to_byte_array()
    var planes := Vector2(1, 32)
    var counts := [0, 0, 0, 1, 32, 0]
    var ages := [1, 2, 3, 1, 2, 1]
    var origin_x := 8.0 - 1.0 / 64.0
    var blue := SUN_RED * 4.0 / pow(origin_x - 6.0, 2)
    for i in counts.size():
        var frame := scene.frame_id() + 1
        var n: int = counts[i]
        var lights := PackedByteArray()
        for j in n:
            lights.append_array(PackedFloat32Array([0,0,0,0, 64.0/n,0,0,0]).to_byte_array())
        lights.append_array(_blue_bank())
        if (not view.prepare(8, frame, frame * 16, camera, planes, scene.world_count, 0, SIZE, SIZE, 1)
                or view.reset != (i == 0)
                or not scene.cast_frame(8, frame, camera, PackedByteArray(), lights, Vector3.ZERO,
                        view.jitter, planes, frame * 16, false, n)
                or not flow.dispatch(8, frame, view.params, view.poses)
                or not resolver.resolve(8, frame, view.jitter, view.reset) or not view.commit(frame)):
            return "dispatch_%d" % i
        var pixels := rd.texture_get_data(resolver.color, 0)
        var history := rd.texture_get_data(resolver.history_for_check(), 0)
        if pixels.size() != SIZE.x * SIZE.y * 8 or history.size() != pixels.size(): return "readback"
        var red := SUN_RED * 64.0 / (origin_x * origin_x) if n else 0.0
        for y in range(16, 48):
            for x in range(16, 48):
                var p := (y * SIZE.x + x) * 8
                var color := Vector3(pixels.decode_half(p), pixels.decode_half(p+2), pixels.decode_half(p+4))
                if (not color.is_finite() or color.distance_to(Vector3(red, 0, blue)) > 0.002
                        or history.decode_half(p+6) != ages[i]):
                    return "response_%d_%s_%s" % [i, color, history.decode_half(p+6)]
    print("QR_PATH_FLASH_HISTORY frames=6 samples=6144")
    return ""

func _blue_bank() -> PackedByteArray:
    var lights := PackedByteArray()
    var blue := PackedFloat32Array([6,0,0,0, 0,0,4.0/256.0,0]).to_byte_array()
    for i in 256: lights.append_array(blue)
    return lights

func _flash_sample(test: String) -> String:
    # All 4096 rays land within 0.008 units per axis of normal incidence.
    # Equal power-of-two strata give the same total blue power on every draw.
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 0.001,0.001]).to_byte_array()
    var lights := PackedByteArray()
    var active := test not in ["off", "gone"]
    var indirect := test in ["away", "bounce"]
    var light_x := 7.0 if test == "bounded" else (2.0 if test == "moved" else 0.0)
    if active:
        # Behind and beyond the receiver edge, only the rear wall sees red.
        if indirect: lights = PackedFloat32Array([9,16,0,0, 64,0,0,0]).to_byte_array()
        else: lights = PackedFloat32Array([light_x,0,0,0, 64,0,0,0]).to_byte_array()
    lights.append_array(_blue_bank())
    var moving := PackedByteArray()
    if test in ["shadow", "clear"]:
        # The camera-hidden actor passes between the flash and the blue lights.
        moving = _quad(4, 0.0 if test == "shadow" else 1.0, 0.02)
        for p in range(0, moving.size(), Scene.VERTEX_BYTES): moving.encode_u32(p + 20, 4)
    if test == "bounce": moving = _quad(-1, 0, 4)
    if not scene.cast_frame(8, scene.frame_id() + 1, camera, moving, lights, Vector3.ZERO,
            Vector2.ZERO, Vector2(1, 32), 0, false, int(active), test == "bounded"):
        return scene.last_error
    var pixels := rd.texture_get_data(scene.radiance, 0)
    var z := rd.texture_get_data(scene.depth, 0)
    var count := SIZE.x * SIZE.y
    if pixels.size() != count * 8 or z.size() != count * 4: return "readback"
    var origin_x := 8.0 - 1.0 / 64.0
    var expected_blue := SUN_RED * 4.0 / pow(origin_x - 6.0, 2)
    var expected_red := 0.0
    if active and not indirect and test != "shadow":
        expected_red = SUN_RED * 64.0 / (pow(origin_x - light_x, 2) + (64.0 if test == "bounded" else 0.0))
    var extra := 0
    var hits := 0
    var minimum := Vector2(INF, INF)
    for pixel in count:
        var depth := z.decode_float(pixel * 4)
        var red := pixels.decode_half(pixel * 8)
        var blue_value := pixels.decode_half(pixel * 8 + 4)
        if (not is_finite(depth) or absf(depth - 8.0) > 0.001 or not is_finite(red)
                or not is_finite(blue_value) or pixels.decode_half(pixel * 8 + 2) != 0.0
                or red < 0.0 or red < expected_red - 0.0005 or blue_value < expected_blue - 0.0005):
            return "receiver_%d_%f_%f" % [pixel, red, blue_value]
        # Allow half-float rounding and rare positive returns off the tiny actor.
        minimum = minimum.min(Vector2(red, blue_value))
        if red > expected_red + 0.0005 or blue_value > expected_blue + 0.0005: extra += 1
        if red > 0.0: hits += 1
    if test == "bounce":
        if hits < 128 or hits > count / 2: return "indirect_%d" % hits
    elif maxi(extra, hits if expected_red == 0.0 else 0) > (4 if not moving.is_empty() else 0):
        return "response_%d_%d" % [hits, extra]
    print("QR_PATH_FLASH case=", test, " lit=", hits, " min_rb=", minimum)
    return ""

func _next_gi(vertices: int) -> void:
    await process_frame
    RenderingServer.call_on_render_thread(_gi_sample.bind(vertices))

func _gi_sample(vertices: int) -> void:
    scene.close()
    if scene.last_error == "release_hit_range":
        _finish(scene.last_error)
        return
    # The spotlight faces away from the white receiver. Its entire cone
    # contribution must arrive via the tinted wall behind the camera.
    var world := _quad(8, 0, 24)
    var rear := _quad(-8, 0, 24)
    for p in range(0, rear.size(), Scene.VERTEX_BYTES): rear.encode_u32(p + 20, 1)
    world.append_array(rear)
    var materials := PackedFloat32Array([1,1,1,0, 0,0,0,1, 0,0,0,0]).to_byte_array()
    materials.encode_u32(40, 1)
    materials.encode_u32(44, 1)
    var tint := materials.duplicate()
    tint.encode_float(4, 0.25)
    tint.encode_float(8, 0.05)
    materials.append_array(tint)
    var generation := 8 + vertices
    if vertices == 1:
        for invalid: int in [0, 5]:
            if (scene.start(generation, SIZE, world, 0, materials, atlas, PackedByteArray(), invalid)
                    or scene.last_error != "path_vertices"):
                _finish("gi_limit_%d" % invalid)
                return
    # The final case uses the ordinary player's default path length.
    var started := (scene.start(generation, SIZE, world, 0, materials, atlas) if vertices == 4
            else scene.start(generation, SIZE, world, 0, materials, atlas, PackedByteArray(), vertices))
    if not started:
        _finish("gi_start_%d_" % vertices + scene.last_error)
        return
    # Frame IDs seed the sampler. Restart at 1 for every path length,
    # then continue without overlap for the long run and light toggle.
    var failure := _gi_batch(GI_FRAMES)
    if failure.is_empty(): failure = _gi_batch(1, true, true)
    if failure.is_empty() and vertices < 4:
        _next_gi.call_deferred(vertices + 1)
        return
    if failure.is_empty(): failure = _gi_batch(GI_LONG_FRAMES)
    if failure.is_empty(): failure = _gi_batch(1, false)
    if failure.is_empty(): failure = _gi_batch(1)
    if failure.is_empty(): failure = _gi_response()
    if not failure.is_empty():
        _finish("gi_%d_" % vertices + failure)
        return
    _next_layered.call_deferred()

func _gi_batch(frames: int, lit := true, forward := false) -> String:
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 0.001,0.001]).to_byte_array()
    var lights := PackedByteArray()
    if lit:
        lights = PackedFloat32Array([0,0,0,6, 256,256,256,0]).to_byte_array()
        lights.encode_u32(28, 0x40000000 | (8191 << 14) | (16382 if forward else 0))
    var count := SIZE.x * SIZE.y
    var sum := Vector3.ZERO
    for i in frames:
        var frame := scene.frame_id() + 1
        if not scene.cast_frame(scene.generation(), frame, camera, PackedByteArray(), lights,
                Vector3.ZERO, Vector2.ZERO, Vector2(1, 32)):
            return "cast_%d_" % frame + scene.last_error
        var hdr := rd.texture_get_data(scene.radiance, 0)
        var z := rd.texture_get_data(scene.depth, 0)
        if hdr.size() != count * 8 or z.size() != count * 4: return "readback_%d" % frame
        var total := Vector3.ZERO
        for pixel in count:
            var p := pixel * 8
            var rgb := Vector3(hdr.decode_half(p), hdr.decode_half(p + 2), hdr.decode_half(p + 4))
            var depth := z.decode_float(pixel * 4)
            if (not rgb.is_finite() or rgb[rgb.min_axis_index()] < 0.0 or hdr.decode_half(p + 6) != 1.0
                    or not is_finite(depth) or absf(depth - 8.0) > 0.001):
                return "receiver_%d_%d" % [frame, pixel]
            total += rgb
        sum += total / count
    var mean := sum / frames
    if forward: forward_means.append(mean)
    else: gi_means.append(mean)
    print("QR_PATH_GI vertices=", scene.generation() - 8, " forward=", forward, " last_frame=", scene.frame_id(),
            " samples=", frames * count, " lit=", lit, " mean=", mean)
    return ""

func _gi_response() -> String:
    var two := gi_means[1]
    var four := gi_means[3]
    var reference := gi_means[4]
    if gi_means[0] != Vector3.ZERO: return "direct_leak"
    if gi_means[5] != Vector3.ZERO: return "source_removed"
    for c in 3:
        if absf(two[c] - GI_REFERENCE[c]) > 0.04 * GI_REFERENCE[c]: return "quadrature_%d" % c
        # The third vertex returns to the unlit receiver with identical seeds.
        if absf(gi_means[2][c] - two[c]) > 0.001 * two[c]: return "third_%d" % c
        if absf(four[c] - reference[c]) > 0.05 * reference[c]: return "convergence_%d" % c
        if absf(gi_means[6][c] - reference[c]) > 0.10 * reference[c]: return "recovery_%d" % c
    # Reversing the spot lights only odd interactions. This distinguishes
    # a real third interaction from a second pipeline capped at two.
    for odd: int in [0, 2]:
        for c in 3:
            var expected := forward_means[odd][c]
            if absf(forward_means[odd + 1][c] - expected) > 0.001 * expected:
                return "forward_pair_%d_%d" % [odd, c]
    if forward_means[0].x < 1.0 or forward_means[2].x < 1.05 * forward_means[0].x:
        return "forward_response"
    # The next illuminated vertex adds a second pass through the tint.
    var gain := (four - two) / two
    if gain.x < 0.15 or gain.x > 0.35 or gain.y < 0.04 or gain.y > 0.10 or gain.z <= 0.0 or gain.z > 0.03:
        return "fourth_%s" % gain
    return ""

func _next_layered() -> void:
    await process_frame
    RenderingServer.call_on_render_thread(_layered_sample)

func _layered_sample() -> void:
    scene.close()
    if scene.last_error == "release_hit_range":
        _finish(scene.last_error)
        return
    rd.free_rid(atlas)
    # A 1x1 base at (1,0) and 3x1 overlay at (2,1). Magenta marks unused
    # texels. Base alpha is zero to expose accidental use as overlay coverage.
    var texels := PackedByteArray([
        255,255,255,255, 192,96,32,0, 255,0,255,255, 255,0,255,255, 255,0,255,255,
        255,0,255,255, 255,0,255,255, 32,144,224,0, 32,144,224,128, 32,144,224,255])
    var fmt := RDTextureFormat.new()
    fmt.width = 5
    fmt.height = 2
    fmt.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
    fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
    atlas = rd.texture_create(fmt, RDTextureView.new(), [texels])
    if not atlas.is_valid():
        _finish("layered_atlas")
        return
    var layers := PackedFloat32Array([0.75,0.5,0.875,0, 0,0,0,0.7, 0,0,0,0]).to_byte_array()
    layers.encode_u32(32, 1 | (2 << 16))
    layers.encode_u32(36, 1 << 16)
    layers.encode_u32(40, 1 | (3 << 16) | 0x40000000) # Repeat base, enable overlay.
    layers.encode_u32(44, 1 | (1 << 16) | 0x40000000) # Clamp overlay independently.
    var sky := PackedFloat32Array([1,1,1,0, 0,0,0,0.7, 0,0,0,0]).to_byte_array()
    sky.encode_u32(40, 1)
    sky.encode_u32(44, 0x80000001)
    layers.append_array(sky)
    var world := _quad(8, 0, 0.75)
    for p in range(0, world.size(), Scene.VERTEX_BYTES): world.encode_u32(p + 24, 0xffd0a080)
    var opening := _quad(-2, 0, 2)
    for p in range(0, opening.size(), Scene.VERTEX_BYTES): opening.encode_u32(p + 20, 1)
    world.append_array(opening)
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 0.125,0.125]).to_byte_array()
    var lights := PackedFloat32Array([-1,0,0,0, 1,1,1,0]).to_byte_array()
    lights.encode_u32(28, 1)
    if (not scene.start(13, SIZE, world, 0, layers, atlas)
            or not scene.cast_frame(13, 1, camera, PackedByteArray(), lights, Vector3.ZERO,
                    Vector2(0.5, 0.5), Vector2(1, 32))):
        _finish("layered_" + scene.last_error)
        return
    var diffuse := rd.texture_get_data(scene.diffuse, 0)
    var hdr := rd.texture_get_data(scene.radiance, 0)
    var specular := rd.texture_get_data(scene.specular, 0)
    if (diffuse.size() != SIZE.x * SIZE.y * 8 or hdr.size() != diffuse.size()
            or specular.size() != diffuse.size()):
        _finish("layered_readback")
        return
    # At row 32, u = (56 - x) / 48. The middle three samples land on texel
    # centers. The endpoints require clamping instead of wrapping across the tile.
    var columns: Array[int] = [55, 48, 32, 16, 9]
    var coverage: Array[float] = [0.0, 0.0, 128.0 / 255.0, 1.0, 1.0]
    var base := Color8(192, 96, 32).srgb_to_linear()
    var overlay := Color8(32, 144, 224).srgb_to_linear()
    var tint := Color8(128, 160, 208) * Color(0.75, 0.5, 0.875)
    for i in columns.size():
        var pixel := (32 * SIZE.x + columns[i]) * 8
        var expected := base.lerp(overlay, coverage[i]) * tint
        var visibility := 0.3 + 0.7 * smoothstep(0.0, 0.18, expected.get_luminance())
        for channel in 3:
            var guide := diffuse.decode_half(pixel + channel * 2)
            var lit := hdr.decode_half(pixel + channel * 2)
            # At this narrow FOV the GGX term differs from normal incidence
            # by at most 0.000121. Include half-float storage error as well.
            var albedo: float = expected[channel] * 0.96
            var radiance := albedo / PI + visibility * (SUN_RED - 0.96 / PI)
            var spec := specular.decode_half(pixel + channel * 2)
            if (not is_finite(guide) or not is_finite(lit)
                    or not is_finite(spec) or absf(spec - 0.04 * visibility) > 0.00005
                    or absf(guide - albedo) > 0.0005 or absf(lit - radiance) > 0.0005):
                _finish("layered_color_%d_%d" % [columns[i], channel])
                return
        if diffuse.decode_half(pixel + 6) != 1.0 or hdr.decode_half(pixel + 6) != 1.0:
            _finish("layered_alpha")
            return
    print("QR_PATH_LAYERED samples=", columns.size())
    _animated_sample(camera, true)

# A 2x2 red/green ramp repeats under a fixed three-texel blue alpha strip.
# Widen the quad so the two endpoints have different turbulence phases.
func _animated_sample(camera: PackedByteArray, covered: bool) -> void:
    scene.close()
    rd.free_rid(atlas)
    var texels := PackedByteArray([
        0,0,0,255, 255,0,0,255, 0,0,255,0, 0,0,255,128, 0,0,255,255,
        0,255,0,255, 255,255,0,255, 0,0,0,0, 0,0,0,0, 0,0,0,0])
    var fmt := RDTextureFormat.new()
    fmt.width = 5
    fmt.height = 2
    fmt.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
    fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
    atlas = rd.texture_create(fmt, RDTextureView.new(), [texels])
    if not atlas.is_valid():
        _finish("animated_atlas")
        return
    var layer := PackedFloat32Array([1,1,1,0, 0,0,0,0.7, 0,0,0,0]).to_byte_array()
    if covered:
        layer.encode_u32(32, 2 << 16)
        layer.encode_u32(40, 2 | (3 << 16) | 0x40000000)
        layer.encode_u32(44, 2 | (1 << 16) | 0x40000000)
    else:
        layer.encode_u32(36, 0x40000000)
        layer.encode_u32(40, 2)
        layer.encode_u32(44, 2)
    var world := _quad(2048, 0, 192)
    var uv := PackedFloat32Array([-0.1,-0.25,0.5,1.5, 0.25,1279.0/2048,0.5,2]).to_byte_array()
    if not scene.start(14, SIZE, world, 0, layer, atlas, uv):
        _finish("animated_" + scene.last_error)
        return
    # After the two-second offset the last frame lands just below
    # minus one repeat. Wrapping a float product instead loses a tile.
    var times := [750, 750, 1250, 2750, 12000]
    var columns := [48, 32, 16]
    for i in times.size():
        if not scene.cast_frame(14, i+1, camera, PackedByteArray(), PackedByteArray(),
                Vector3.ZERO, Vector2(0.5,0.5), Vector2(1,4096), times[i]):
            _finish("animated_" + scene.last_error)
            return
        var diffuse := rd.texture_get_data(scene.diffuse, 0)
        if diffuse.size() != SIZE.x * SIZE.y * 8:
            _finish("animated_readback")
            return
        var seconds: float = times[i] * 0.001 - 2.0
        var phase := 639.5 + 512.0 * seconds
        var left := sin(float(int(phase-192.0) & 1023) * TAU / 1023.0)
        var right := sin(float(int(phase+192.0) & 1023) * TAU / 1023.0)
        var low := sin(float(int(phase+2048.0-192.0) & 1023) * TAU / 1023.0)
        var high := sin(float(int(phase+2048.0+192.0) & 1023) * TAU / 1023.0)
        for k in columns.size():
            var u: float = (56.0 - columns[k]) / 48.0
            var s := (u + fposmod(uv.decode_float(0)*seconds,1.0) + 0.125*(low+high))*0.5
            var t := (0.5 + fposmod(-0.25*seconds,1.0) + 0.25*lerpf(left,right,u))*1.5
            var ramp := Vector3(1-absf(fposmod(s*2-0.5,2)-1),1-absf(fposmod(t*2-0.5,2)-1),0)
            var color := 0.96 * ramp
            if covered: color = 0.96 * ramp.lerp(Vector3(0,0,1), [0.0,128.0/255,1.0][k])
            var pixel: int = (32 * SIZE.x + columns[k]) * 8
            for channel in 3:
                var actual := diffuse.decode_half(pixel + channel*2)
                if not is_finite(actual) or absf(actual - color[channel]) > 0.0007:
                    _finish("animated_%d_%d_%d_%f_%f" % [i,k,channel,actual,color[channel]])
                    return
    if covered:
        print("QR_PATH_ANIMATED samples=15")
        _animated_sample(camera, false)
        return
    print("QR_PATH_BASE_UV samples=15")
    _paired_rotation(camera)

# Two adjacent 2x2 ramps. The base encodes (u,v,0), the cover (v,0,u)
# with straight alpha rising from 64 to 192 down the rows.
func _paired_rotation(camera: PackedByteArray) -> void:
    scene.close()
    if scene.last_error == "release_hit_range":
        _finish(scene.last_error)
        return
    rd.free_rid(atlas)
    var texels := PackedByteArray([
        0,0,0,255, 255,0,0,255, 0,0,0,64, 0,0,255,64,
        0,255,0,255, 255,255,0,255, 255,0,0,192, 255,0,255,192])
    var fmt := RDTextureFormat.new()
    fmt.width = 4
    fmt.height = 2
    fmt.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
    fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
    atlas = rd.texture_create(fmt, RDTextureView.new(), [texels])
    if not atlas.is_valid():
        _finish("paired_atlas")
        return
    var layer := PackedFloat32Array([1,1,1,0, 0,0,0,0.7, 0,0,0,0]).to_byte_array()
    layer.encode_u32(32, 2 << 16)
    layer.encode_u32(36, 0x8000)
    layer.encode_u32(40, 2 | (2 << 16) | 0x40000000)
    layer.encode_u32(44, 2 | (2 << 16))
    var uv := PackedFloat32Array([90,-90,1.5,0.5, 0.75,0.25,0.5,2]).to_byte_array()
    if not scene.start(16, SIZE, _quad(8, 0, 0.75), 0, layer, atlas, uv):
        _finish("paired_start_" + scene.last_error)
        return
    # Pixel (20,44) has UV (0.75,0.25), the stationary blue texel.
    # At elapsed 1 s the base turns -90 degrees and stretches by 2,
    # the inner turns +90 with unit stretch. At 3 s they exchange UVs.
    # UV (0.375,0.375) is a quarter of the way along each texel ramp.
    var times := [3000, 5000]
    var base := [Vector3(0.25,0.25,0), Vector3(1,1,0)]
    var inner := [Vector3(1,0,1), Vector3(0.25,0,0.25)]
    var alpha := [192.0/255, 96.0/255]
    for i in times.size():
        if not scene.cast_frame(16, i+1, camera, PackedByteArray(), PackedByteArray(),
                Vector3.ZERO, Vector2(0.5,0.5), Vector2(1,32), times[i]):
            _finish("paired_cast_" + scene.last_error)
            return
        var diffuse := rd.texture_get_data(scene.diffuse, 0)
        if diffuse.size() != SIZE.x * SIZE.y * 8:
            _finish("paired_readback")
            return
        var blended: Vector3 = base[i].lerp(inner[i], alpha[i])
        var expected := 0.96 * blended.lerp(Vector3(0,0,1), 64.0/255)
        for channel in 3:
            var actual := diffuse.decode_half((44 * SIZE.x + 20) * 8 + channel * 2)
            # Allow for the inclusive 1024-entry sine table and half storage.
            if not is_finite(actual) or absf(actual - expected[channel]) > 0.004:
                _finish("paired_%d_%d_%f_%f" % [times[i],channel,actual,expected[channel]])
                return
    print("QR_PATH_PAIRED_ROTATION samples=2")
    _scrolling_mask(camera)

# A two-texel mask crosses the view axis. The forward camera sees a
# receiver, the reverse camera sees the mask or the sky behind it.
func _scrolling_mask(camera: PackedByteArray) -> void:
    scene.close()
    rd.free_rid(atlas)
    var fmt := RDTextureFormat.new()
    fmt.width = 4
    fmt.height = 1
    fmt.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
    fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
    # White receiver, red mask with transparent white padding, black absorber.
    var texels := PackedByteArray([255,255,255,255, 255,0,0,255, 255,255,255,0, 0,0,0,255])
    atlas = rd.texture_create(fmt, RDTextureView.new(), [texels])
    if not atlas.is_valid() or not _start_sun(true):
        _finish("scroll_start_" + scene.last_error)
        return
    var reverse := camera.duplicate()
    reverse.encode_float(12, -1.0)
    reverse.encode_float(28, -1.0)
    var lights := PackedFloat32Array([-1,0,0,0, 1,0,0,0]).to_byte_array()
    lights.encode_u32(28, 1)
    var center := 32 * SIZE.x + 32
    var times := [1000,1000,3500,3500,5000,5000]
    for i in times.size():
        var backward := (i & 1) != 0
        var blocked := i == 2 or i == 3
        if not scene.cast_frame(8, i + 1, reverse if backward else camera, PackedByteArray(),
                lights, Vector3.ZERO, Vector2(0.5,0.5), Vector2(0.5,32), times[i]):
            _finish("scroll_cast_" + scene.last_error)
            return
        var depth := rd.texture_get_data(scene.depth, 0)
        var radiance := rd.texture_get_data(scene.radiance, 0)
        var reflection := rd.texture_get_data(scene.hit_distance, 0)
        if (depth.size() != SIZE.x * SIZE.y * 4 or radiance.size() != depth.size() * 2
                or reflection.size() != depth.size()):
            _finish("scroll_readback")
            return
        var z := depth.decode_float(center * 4)
        var red := radiance.decode_half(center * 8)
        var distance_units := reflection.decode_float(center * 4)
        var expected := (1.0 if blocked else 0.0) if backward else 8.0
        if not is_finite(z) or absf(z - expected) > 0.001:
            _finish("scroll_depth_%d_%f" % [i,z])
            return
        if backward and blocked:
            # At 3500 ms, u = 0.5 + 0.875 wraps to 0.375. Coverage is
            # 75%, but the accepted surface must still be pure red.
            var guide := rd.texture_get_data(scene.diffuse, 0)
            var p := center * 8
            if (guide.size() != radiance.size() or not is_finite(guide.decode_half(p))
                    or absf(guide.decode_half(p) - 0.96) > 0.001
                    or guide.decode_half(p + 2) != 0.0 or guide.decode_half(p + 4) != 0.0):
                _finish("scroll_cutout_color")
                return
        if backward: continue
        if (not is_finite(red) or absf(red - (0.0 if blocked else SUN_RED)) > 0.001
                or not is_finite(distance_units)
                or absf(distance_units - (9.0 - 1.0 / 64.0 if blocked else 0.0)) > 0.001):
            _finish("scroll_light_%d_%f_%f" % [i,red,distance_units])
            return
    print("QR_PATH_SCROLL_MASK frames=6")
    # Same receiver, opaque mask and point light. Only the RR guide
    # should lose the mirror distance on the middle frame.
    var point := PackedFloat32Array([0,0,0,0, 0,64,0,0]).to_byte_array()
    for frame in range(7, 10):
        var skip := frame == 8
        if not scene.cast_frame(8, frame, camera, PackedByteArray(), point, Vector3.ZERO,
                Vector2(0.5,0.5), Vector2(0.5,32), 3500, false, 0, false, false, skip):
            _finish("mirror_cast_" + scene.last_error)
            return
        var distance_data := rd.texture_get_data(scene.hit_distance, 0)
        var depth_data := rd.texture_get_data(scene.depth, 0)
        var light_data := rd.texture_get_data(scene.radiance, 0)
        if (scene.mirror_guide_skipped != skip or distance_data.size() != SIZE.x * SIZE.y * 4
                or depth_data.size() != distance_data.size() or light_data.size() != depth_data.size() * 2):
            _finish("mirror_readback")
            return
        var mirror := distance_data.decode_float(center * 4)
        var green := light_data.decode_half(center * 8 + 2)
        if (not is_finite(mirror) or absf(mirror - (0.0 if skip else 9.0 - 1.0 / 64.0)) > 0.001
                or not is_equal_approx(depth_data.decode_float(center * 4), 8.0) or not is_finite(green) or green < 0.3):
            _finish("mirror_frame_%d" % frame)
            return
    print("QR_PATH_MIRROR_GUIDE enabled=2 skipped=1")
    var issue := ContrastScene.check_inverse_cutout(self, camera, reverse)
    if not issue.is_empty():
        _finish("inverse_cutout_" + issue)
        return
    issue = ContrastScene.check_planar(self, camera)
    if not issue.is_empty():
        _finish("planar_" + issue)
        return
    issue = _absorber(camera)
    if not issue.is_empty():
        _finish("absorber_" + issue)
        return
    issue = _slope_motion()
    if not issue.is_empty():
        _finish("slope_motion_" + issue)
        return
    issue = _contrast_probe()
    _finish("ok" if issue.is_empty() else "contrast_" + issue)

func _absorber(camera: PackedByteArray) -> String:
    scene.close()
    if scene.last_error == "release_hit_range": return scene.last_error
    var materials := PackedFloat32Array([1,1,1,0, 0,0,0,0.7, 0,0,0,0]).to_byte_array()
    materials.encode_u32(40, 1)
    materials.encode_u32(44, 1)
    var black := materials.duplicate()
    black.encode_u32(32, 0x8000 | 3)
    materials.append_array(black)
    var world := _quad(8, 0, 0.75)
    var panels := _quad(4, 0.25, 0.0625)
    # Catch secondary rays behind the eye. Absorbing them must preserve
    # the receiver's direct red light. The bright sky contributes only green.
    panels.append_array(_quad(-1, 0, 512))
    for p in range(0, panels.size(), Scene.VERTEX_BYTES): panels.encode_u32(p + 20, 1)
    world.append_array(panels)
    var lights := PackedFloat32Array([0,0.25,0,0, 64,0,0,0]).to_byte_array()
    if (not scene.start(15, SIZE, world, 0, materials, atlas)
            or not scene.cast_frame(15, 1, camera, PackedByteArray(), lights, Vector3(0,16,0),
                    Vector2(0.5,0.5), Vector2(1,32))):
        return scene.last_error
    var hdr := rd.texture_get_data(scene.radiance, 0)
    var z := rd.texture_get_data(scene.depth, 0)
    var ids := rd.texture_get_data(scene.primary, 0)
    var count := SIZE.x * SIZE.y
    if hdr.size() != count * 8 or z.size() != count * 4 or ids.size() != count * 16:
        return "readback"
    if hdr.decode_half((32 * SIZE.x + 2) * 8 + 2) != 16.0: return "sky"
    # Column 16 sees the panel at y=0.25. Column 24 sees the same y
    # on the receiver, exactly behind the panel from the point light.
    for row in range(31, 34):
        var pixel := row * SIZE.x + 16
        var depth := z.decode_float(pixel * 4)
        if (not is_finite(depth) or absf(depth - 4.0) > 0.001
                or ids.decode_u32(pixel * 16) not in [2, 3] or ids.decode_u32(pixel * 16 + 12) != 1):
            return "primary"
        for channel in 3:
            if hdr.decode_half(pixel * 8 + channel * 2) != 0.0: return "radiance"
        var blocked := row * SIZE.x + 24
        if ids.decode_u32(blocked * 16) > 1 or hdr.decode_half(blocked * 8) != 0.0:
            return "shadow"
        var lit := hdr.decode_half((row * SIZE.x + 32) * 8)
        if not is_finite(lit) or lit < 0.3: return "direct"
    print("QR_PATH_ABSORBER primary=black shadow=dark direct=lit")
    return ""

# X = intercept + Z/2. With unit view tangents, reciprocal forward depth
# changes by 1/(64 * intercept) per row. Use the actual geometric normal.
func _slope_quad(intercept: float, y: float, width: float) -> PackedByteArray:
    var mesh := _quad(intercept, y, width)
    for p in range(0, mesh.size(), Scene.VERTEX_BYTES):
        mesh.encode_float(p, intercept + 0.5 * mesh.decode_float(p + 8))
        mesh.encode_float(p + 28, 0.0)
    return mesh

func _slope_motion() -> String:
    scene.close()
    if scene.last_error == "release_hit_range": return scene.last_error
    var material := PackedFloat32Array([1,1,1,0, 0,0,0,1, 0,0,0,0]).to_byte_array()
    material.encode_u32(40, 1)
    material.encode_u32(44, 1)
    # Direct sun along -X requires a marked sky hit behind the camera.
    # Cover both sample patches and their neighboring reprojection taps.
    var aperture := material.duplicate()
    aperture.encode_u32(44, 0x80000001)
    material.append_array(aperture)
    var world := _slope_quad(8, 0, 10)
    var opening := _quad(-2, 0, 12)
    for p in range(0, opening.size(), Scene.VERTEX_BYTES): opening.encode_u32(p + 20, 1)
    world.append_array(opening)
    # One direct vertex keeps the lighting deterministic across jitter phases.
    if not scene.start(16, SIZE, world, 2, material, atlas, PackedByteArray(), 1):
        return "start_" + scene.last_error
    if not flow.start(scene) or not resolver.start(scene, flow): return "bindings"
    var view := Camera.new()
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 1,1]).to_byte_array()
    var planes := Vector2(1, 32)
    var sun := PackedFloat32Array([-1,0,0,0, 1,0,0,0]).to_byte_array()
    sun.encode_u32(28, 1)
    for frame in range(1, 6):
        # A quarter-pixel camera step near the center, then hold still.
        # Frame three covers only the left patch with a parallel panel
        # 1.5% closer, inside the plane search bound, with the same material.
        if frame == 3: camera.encode_float(4, 0.0625)
        var moving := _slope_quad(7.88, 3, 1.25) if frame == 3 else PackedByteArray()
        var phase: Vector2 = PHASES[frame - 1] / Vector2(16, 18)
        sun.encode_float(16, 0.9 if frame in [1, 3] else 1.0)
        if (not view.prepare(16, frame, frame * 16, camera, planes, scene.world_count,
                moving.size() / Scene.TRIANGLE_BYTES, SIZE, SIZE, 1, moving)
                or view.reset != (frame == 1) or not view.jitter.is_equal_approx(phase)):
            return "camera_%d" % frame
        if not scene.cast_frame(16, frame, camera, moving, sun, Vector3.ZERO, view.jitter, planes):
            return "cast_" + scene.last_error
        if (not flow.dispatch(16, frame, view.params, view.poses)
                or not resolver.resolve(16, frame, view.jitter, view.reset) or not view.commit(frame)):
            return "dispatch_%d_%s" % [frame, resolver.last_error]
        var issue := _slope_readback(frame, phase)
        if not issue.is_empty(): return issue
    print("QR_PATH_TEMPORAL_MOTION frames=5 samples=80 control=1,2,3,4,5 revealed=1,2,1,1,2")
    var result := _actor_reveal(camera, planes, sun, material, opening)
    return _sky_stairs(material) if result.is_empty() else result

# A diagonal edge on each half of a +X view. A marked sky opening hides
# a rear wall on the left. The right has a moving panel and a true miss.
# At one interaction the red lamp is the only possible foreground light.
func _sky_stairs(material: PackedByteArray) -> String:
    resolver.close()
    flow.close()
    scene.close()
    if scene.last_error == "release_hit_range": return scene.last_error
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 1,1]).to_byte_array()
    var planes := Vector2(1, 32)
    var lamp := PackedFloat32Array([0,0,0,0, 16,0,0,0]).to_byte_array()
    var world := _quad(4, 4, 4, -4)
    for p in range(0, world.size(), Scene.VERTEX_BYTES):
        world.encode_float(p + 8, world.decode_float(p + 8) + 0.5 * world.decode_float(p + 4))
    var opening := _quad(8, 8, 8)
    for p in range(0, opening.size(), Scene.VERTEX_BYTES): opening.encode_u32(p + 20, 1)
    world.append_array(opening)
    world.append_array(_quad(16, 16, 16))
    if (not scene.start(19, SIZE, world, 2, material, atlas, PackedByteArray(), 1)
            or not flow.start(scene) or not resolver.start(scene, flow)):
        return "stairs_start_" + scene.last_error
    var view := Camera.new()
    for i in PHASES.size():
        var frame := i + 1
        var rise := i >> 1
        var moving := _quad(2, -2, 2, -2 + rise / 16.0)
        for p in range(0, moving.size(), Scene.VERTEX_BYTES):
            moving.encode_float(p + 8, moving.decode_float(p + 8) + 0.5 * moving.decode_float(p + 4))
        var opaque := i % 2 == 1
        var phase: Vector2 = PHASES[i] / Vector2(16, 18)
        if (not view.prepare(19, frame, frame * 16, camera, planes, scene.world_count,
                2, SIZE, SIZE, 1, moving) or not view.jitter.is_equal_approx(phase)
                or not scene.cast_frame(19, frame, camera, moving, lamp, Vector3.ONE,
                        view.jitter, planes, 0, false, 0, false, opaque)
                or not flow.dispatch(19, frame, view.params, view.poses)
                or not resolver.resolve(19, frame, view.jitter, view.reset) or not view.commit(frame)):
            return "stairs_dispatch_%d" % frame
        var inputs: Array[RID] = [resolver.color, scene.depth, flow.device_depth, scene.primary, scene.radiance]
        var issue := _present_draw(inputs, view.jitter, scene.world_count, opaque)
        if issue.is_empty(): issue = _stairs_readback(phase, rise, opaque)
        presenter.release_inputs()
        if not issue.is_empty(): return "stairs_%d_%s" % [frame, issue]
    print("QR_PATH_SKY_STAIRS phases=8 columns=64 rows=4")
    return ""

func _stairs_readback(phase: Vector2, rise: int, opaque: bool) -> String:
    var raw := rd.texture_get_data(scene.radiance, 0)
    var ids := rd.texture_get_data(scene.primary, 0)
    var z := rd.texture_get_data(scene.depth, 0)
    var color := rd.texture_get_data(attachments[0], 0)
    var device := rd.texture_get_data(attachments[2], 0)
    var count := SIZE.x * SIZE.y
    if (raw.size() != count * 8 or ids.size() != count * 16 or z.size() != count * 4
            or color.size() != count * 4 or device.size() != count * 4):
        return "readback"
    for x in SIZE.x:
        # Project Z = Y/2, plus one world sixteenth per pixel at X = 2.
        # All eight phases avoid ties. The center guide stays at (x, y).
        var actor := x >= 32
        var edge := ceili(31.5 + phase.y + (x - 31.5 - phase.x) * 0.5) - (rise if actor else 0)
        for y in range(edge - 2, edge + 2):
            var pixel := y * SIZE.x + x
            var id := ids.decode_u32(pixel * 16)
            var depth := z.decode_float(pixel * 4)
            var d := device.decode_float(pixel * 4)
            var miss := y < edge
            var first_id := scene.world_count if actor else 0
            var expected := 0.0 if miss else (2.0 if actor else 4.0)
            if (not is_finite(depth) or absf(depth - expected) > 0.001
                    or (id != 0xffffffff if miss else (id < first_id or id > first_id + 1))):
                return "primary_%d_%d" % [x, y]
            for c in 3:
                var value := raw.decode_half(pixel * 8 + c * 2)
                if (not is_finite(value) or (miss and value != (0.0 if opaque else 1.0))
                        or (not miss and (value <= 0.0 if c == 0 else value != 0.0))):
                    return "raw_%d_%d_%d" % [x, y, c]
            if not is_finite(d) or (d != 1.0 if miss else (d <= 0.0 or d >= 1.0)):
                return "device_%d_%d" % [x, y]
            # An opaque raster sky can leave the first miss uncovered.
            if not miss or (opaque and y == edge - 1):
                var p := pixel * 4
                if color[p] == 0 or color[p + 1] != 0 or color[p + 2] != 0 or color[p + 3] != 255:
                    return "present_%d_%d" % [x, y]
    return ""

# The brush and wall have identical guides and differ in depth by only
# 0.25%. A dim first frame makes any leaked brush history measurable.
func _actor_reveal(camera: PackedByteArray, planes: Vector2, sun: PackedByteArray,
        material: PackedByteArray, opening: PackedByteArray) -> String:
    var view := Camera.new()
    camera.encode_float(4, 0.0)
    var wall := _quad(8, 0, 10)
    wall.append_array(opening)
    for frame in range(1, 6):
        var epoch := 17 if frame < 4 else 18
        var restart := frame in [1, 4]
        if restart:
            resolver.close()
            flow.close()
            scene.close()
            if scene.last_error == "release_hit_range": return scene.last_error
            if (not scene.start(epoch, SIZE, wall, 2, material, atlas, PackedByteArray(), 1)
                    or not flow.start(scene) or not resolver.start(scene, flow)):
                return "actor_start_%d" % frame
        var moving := _quad(7.98, 2 if frame == 1 else -2, 1.25)
        var brushes := PackedInt32Array([0x51525001, frame, 41, 1, 7, 0, 2]).to_byte_array()
        sun.encode_float(16, 0.9 if frame == 1 else 1.0)
        if (not view.prepare(epoch, frame, frame * 16, camera, planes, scene.world_count,
                2, SIZE, SIZE, 1, moving, brushes) or view.reset != restart
                or not scene.cast_frame(epoch, frame, camera, moving, sun, Vector3.ZERO, view.jitter, planes)
                or not flow.dispatch(epoch, frame, view.params, view.poses)
                or not resolver.resolve(epoch, frame, view.jitter, view.reset) or not view.commit(frame)):
            return "actor_dispatch_%d" % frame
        var history := rd.texture_get_data(resolver.history_for_check(), 0)
        var raw := rd.texture_get_data(scene.radiance, 0)
        var depth := rd.texture_get_data(scene.depth, 0)
        var mask := rd.texture_get_data(flow.validity, 0)
        if (mask.size() != SIZE.x * SIZE.y or history.size() != mask.size() * 8
                or raw.size() != history.size() or depth.size() != mask.size() * 4):
            return "actor_readback_%d" % frame
        # On frame two the old footprint at x=23 was all brush. At x=18
        # only column 19 was brush. Keep the wall and tracked brush controls.
        for x: int in [23, 18, 8, 40]:
            var p := 32 * SIZE.x + x
            var brush := (frame == 1 and x == 23) or (frame > 1 and x == 40)
            var z := depth.decode_float(p * 4)
            if (mask[p] != (0 if restart else 255) or not is_finite(z)
                    or absf(z - (7.98 if brush else 8.0)) > 0.0002):
                return "actor_guide_%d_%d" % [frame, x]
            var exposed := x == 23 or x == 18
            var ages := [1, 1, 2, 1, 2] if exposed else [1, 2, 3, 1, 2]
            var age := history.decode_half(p * 8 + 6)
            var value := history.decode_half(p * 8)
            var current := raw.decode_half(p * 8)
            var ratio := 1.0 - 0.1 / frame if not exposed and frame in [2, 3] else 1.0
            # At x=18 the third frame samples x=17 and x=18 equally.
            # The first still has 95% red, the second reset to 100%.
            # Age two blends that average equally with the current wall.
            if frame == 3 and x == 18: ratio = 0.9875
            if (age != ages[frame - 1] or not is_finite(current) or current < 0.2
                    or not is_finite(value) or absf(value - current * ratio) > 0.001):
                return "actor_history_%d_%d_%f_%f_%f" % [frame, x, age, value, current]
    print("QR_PATH_ACTOR_REVEAL frames=5 exposed=1,1,2,1,2 control=1,2,3,1,2")
    return ""

func _slope_readback(frame: int, phase: Vector2) -> String:
    var history := rd.texture_get_data(resolver.history_for_check(), 0)
    var raw := rd.texture_get_data(scene.radiance, 0)
    var depth := rd.texture_get_data(scene.depth, 0)
    var previous := rd.texture_get_data(flow.previous_depth, 0)
    var vectors := rd.texture_get_data(flow.motion, 0)
    var mask := rd.texture_get_data(flow.validity, 0)
    var count := SIZE.x * SIZE.y
    if (history.size() != count * 8 or raw.size() != count * 8 or mask.size() != count
            or vectors.size() != count * 4 or depth.size() != count * 4 or previous.size() != count * 4):
        return "readback_%d" % frame
    for y in range(30, 34):
        for x: int in [19, 20, 43, 44]:
            var pixel := y * SIZE.x + x
            var left := x < 32
            var panel := left and frame == 3
            var valid := frame != 1 and not panel
            var expected := (7.88 if panel else 8.0) / (1.0 + (y - 31.5 - phase.y) / 64.0)
            var z := depth.decode_float(pixel * 4)
            var old_z := previous.decode_float(pixel * 4)
            if (mask[pixel] != (255 if valid else 0) or not is_finite(z) or absf(z - expected) > 0.0002
                    or not is_finite(old_z) or absf(old_z - (expected if valid else 0.0)) > 0.0002):
                return "depth_%d_%d_%f_%f_%d" % [frame, pixel, z, old_z, mask[pixel]]
            var delta := Vector2(vectors.decode_half(pixel * 4), vectors.decode_half(pixel * 4 + 2))
            var dx := -2.0 / expected if frame == 3 and valid else 0.0
            # Motion excludes jitter. Allow one half-float step at 0.25 px.
            if (not delta.is_finite() or delta.y != 0.0
                    or absf(delta.x - dx) > (0.00025 if dx != 0.0 else 0.0)):
                return "delta_%d_%d_%s" % [frame, pixel, delta]
            var age := history.decode_half(pixel * 8 + 6)
            var ages := [1, 2, 1, 1, 2] if left else [1, 2, 3, 4, 5]
            if age != ages[frame - 1]: return "age_%d_%d_%f" % [frame, pixel, age]
            # A 10% dimmer prior sample stays inside the clipping radius.
            # Permit RGBA16F rounding and the small angular change in GGX.
            var red := history.decode_half(pixel * 8)
            var current := raw.decode_half(pixel * 8)
            # The control retains both dim frames (1 and 3). The panel
            # and its reveal each start fresh on the left.
            var ratio := 1.0
            if not left:
                var mean := 1.0 - (0.2 if frame >= 3 else 0.1) / age
                ratio = mean / (0.9 if frame in [1, 3] else 1.0)
            elif frame == 2:
                ratio = 0.95
            if (not is_finite(current) or current < 0.2 or not is_finite(red)
                    or absf(red - current * ratio) > 0.001):
                return "radiance_%d_%d_%f_%f" % [frame, pixel, red, current]
    return ""

# Only the producers are synthetic. Drive the actual resolve banks, jitter
# correction and spatial passes with repeatable, noise-free primary guides.
const ContrastScene := preload("res://path_contrast_check.gd")

class ContrastMotion extends "res://motion_pass.gd":
    func is_bound_to(source: Scene) -> bool: return source is ContrastScene
    func is_current(source: Scene, epoch: int, frame: int) -> bool:
        return is_bound_to(source) and epoch == source.generation() and frame == source.frame_id()

func _contrast_input(image: Image, format_id: RenderingDevice.DataFormat) -> RID:
    var fmt := RDTextureFormat.new()
    fmt.width = image.get_width()
    fmt.height = image.get_height()
    fmt.format = format_id
    fmt.usage_bits = (RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
            | RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT)
    return rd.texture_create(fmt, RDTextureView.new(), [image.get_data()])

func _contrast_probe() -> String:
    var source := ContrastScene.new()
    var vectors := ContrastMotion.new()
    var target := Resolve.new()
    var size := source.extent()
    var light := Image.create_empty(size.x, size.y, false, Image.FORMAT_RGBAH)
    var guide := Image.create_empty(size.x, size.y, false, Image.FORMAT_RGBAH)
    # Top tiles have unit illumination. Bottom tiles have the very same
    # radiance variations on a flat gray guide, so the variations are noise.
    for x in 64:
        var width := 1 if x < 32 else 4
        var gray := 0.10 if (x & width) == 0 else 0.12
        light.fill_rect(Rect2i(x, 0, 1, 64), Color(gray, gray, gray))
        guide.fill_rect(Rect2i(x, 0, 1, 32), Color(gray, gray, gray))
    guide.fill_rect(Rect2i(0, 32, 64, 32), Color(0.11, 0.11, 0.11))
    # A legitimate bright texel under uniform 40x illumination.
    light.fill_rect(Rect2i(64, 0, 32, 64), Color(0.04, 0.04, 0.04))
    guide.fill_rect(Rect2i(64, 0, 32, 64), Color(0.001, 0.001, 0.001))
    light.set_pixel(80, 32, Color(2.8, 2.8, 2.8))
    guide.set_pixel(80, 32, Color(0.07, 0.07, 0.07))
    var distance := Image.create_empty(size.x, size.y, false, Image.FORMAT_RF)
    distance.fill(Color(8, 0, 0))
    # Forward depth on a receding plane. Row-to-row changes exceed 0.5%.
    # The four strips exercise row noise, actual texture, a bright glossy
    # reflection and a one-pixel depth break with matching material.
    for y in 64:
        var row := Rect2i(96, y, 32, 1)
        var stripe := 0.10 if (y & 1) == 0 else 0.12
        var diffuse := stripe if y >= 16 and y < 32 else 0.11
        var value := stripe if y < 32 else 0.11
        if y == 40 or y == 56: value = 8.0
        var z := 800.0 / (100.0 + y)
        if y == 56: z *= 1.03
        light.fill_rect(row, Color(value, value, value))
        guide.fill_rect(row, Color(diffuse, diffuse, diffuse))
        distance.fill_rect(row, Color(z, 0, 0))
    # Alternate albedo under correlated 0.7x/1.3x lighting and under
    # uniform lighting on the same slope. Flat controls isolate an albedo
    # jump above 0.08 and a pair straddling the roughness threshold.
    for y in 64:
        var row := Rect2i(128, y, 16, 1)
        var high := (y & 1) == 0
        var diffuse := 0.16 if high else 0.09
        var value := 0.208 if high else 0.063
        if y >= 16 and y < 32: value = diffuse
        if y >= 32 and y < 48 and high: diffuse = 0.18
        light.fill_rect(row, Color(value, value, value))
        guide.fill_rect(row, Color(diffuse, diffuse, diffuse))
        if y < 32: distance.fill_rect(row, Color(800.0 / (100.0 + y), 0, 0))
        # A near-black texture under uniform 40x lighting, first gray
        # and then with a bright red channel masking the green edge.
        row = Rect2i(144, y, 16, 1)
        var dark := 0.010 if high else 0.001
        var red := dark if y < 32 else 0.125
        light.fill_rect(row, Color(40.0 * red, 40.0 * dark, 40.0 * dark))
        guide.fill_rect(row, Color(red, dark, dark))
        distance.fill_rect(row, Color(800.0 / (100.0 + y), 0, 0))
    source.radiance = _contrast_input(light, Scene.HDR)
    source.diffuse = _contrast_input(guide, Scene.HDR)
    guide.fill(Color(0, 0, 1, 0.49))
    guide.fill_rect(Rect2i(96, 32, 32, 16), Color(0, 0, 1, 0.04))
    for y in range(48, 64):
        guide.fill_rect(Rect2i(128, y, 16, 1), Color(0, 0, 1, 0.42 if (y & 1) == 0 else 0.38))
    source.normals = _contrast_input(guide, Scene.HDR)
    source.depth = _contrast_input(distance, Scene.SCALAR)
    # One world triangle. Two actor pixels put the weaker jitter tap on
    # the other side of a world/actor boundary in both directions.
    source.world_count = 1
    var hits := PackedByteArray()
    hits.resize(size.x * size.y * 16)
    hits.fill(0)
    hits.encode_u32((32 * size.x + 124) * 16, 1)
    hits.encode_u32((33 * size.x + 126) * 16, 1)
    var fmt := RDTextureFormat.new()
    fmt.width = size.x
    fmt.height = size.y
    fmt.format = Scene.IDS
    fmt.usage_bits = (RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
            | RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT)
    source.primary = rd.texture_create(fmt, RDTextureView.new(), [hits])
    vectors.previous_depth = _contrast_input(distance, Scene.SCALAR)
    var motion := Image.create_empty(size.x, size.y, false, Image.FORMAT_RGH)
    motion.fill(Color.BLACK)
    vectors.motion = _contrast_input(motion, RenderingDevice.DATA_FORMAT_R16G16_SFLOAT)
    var valid := Image.create_empty(size.x, size.y, false, Image.FORMAT_R8)
    valid.fill(Color.WHITE)
    vectors.validity = _contrast_input(valid, RenderingDevice.DATA_FORMAT_R8_UNORM)
    var inputs: Array[RID] = [source.radiance, source.diffuse, source.normals, source.depth,
            vectors.motion, vectors.validity, vectors.previous_depth, source.primary]
    var issue := "textures"
    if not RID() in inputs:
        if target.start(source, vectors):
            issue = source.check_frames(rd, target)
            if issue.is_empty(): issue = source.check_jitter(rd, vectors, target)
            if issue.is_empty(): issue = source.check_halton(rd, PHASES, vectors, target)
            if issue.is_empty(): issue = source.check_pan(rd, vectors, target)
            if issue.is_empty(): issue = source.check_reveal(rd, vectors, target)
            if issue.is_empty(): issue = source.check_mirror(rd, vectors, target)
        else:
            issue = "start_" + target.last_error
    target.close()
    for handle in inputs:
        if handle.is_valid(): rd.free_rid(handle)
    return issue
