# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# Optional GPU probe in a disposable standalone Godot project. The render
# thread owns every RID. Readbacks are explicit test synchronization only.
const Scene := preload("res://path_scene.gd")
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
# The 4/512 patch under two bright and three dark 100 ms meter updates.
# Exposure goes from +6 stops to +5.7, +5.4, +5.6, +5.8 and back to +6.
const RESPONSE_CODES := [146, 136, 143, 150, 156]
var scene := Scene.new()
var flow := Motion.new()
var resolver := Resolve.new()
var presenter := Present.new()
var attachments: Array[RID] = []
var framebuffer: RID
var response: Array[int] = []
var resolved_energy: Array[float] = []
var static_means: Array[float] = []
var rd: RenderingDevice
var atlas: RID
var first := 0.0
var shadow := 0.0
var restored := 0.0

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
        base.append_array(source)
        var world := _quad(8, 0, 2.1)
        if split > 0: world.append_array(emitter.slice(0, split))
        if not scene.start(generation, SIZE, world, 4 if dynamic else 2, base, atlas):
            _finish("emitter_" + scene.last_error)
            return
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 1,1]).to_byte_array()
    # Prefix two non-emissive moving faces, then move them clear of the light.
    # Keep their slots for the unblocked draw to test nonzero local indices.
    var moving := PackedByteArray()
    if frame == 2: moving = _quad(-1, 0, 16)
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
    # With no moving geometry, only the mixed case retains a static triangle.
    # Reflection across the diagonal gives it exactly half the direct mean.
    var dark := frame == 2 or (frame == 4 and not mixed)
    if (dark and red != 0.0) or (not dark and lit < 240):
        _finish("emitter_shadow")
        return
    # Allow sampling noise and a small positive contribution from extra bounces.
    var expected := EMITTER_SMALL_MEAN if small else EMITTER_LARGE_MEAN
    if distant: expected = FAR_SMALL_MEAN if small else FAR_LARGE_MEAN
    if frame == 4 and mixed: expected *= 0.5
    if not dark and (mean < 0.80 * expected or mean > 1.25 * expected):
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
    _present_sample(0)

func _present_inputs(jitter: Vector2, bright: bool, distance_units: float) -> Array[RID]:
    # A dark field pins the initial meter at +6 stops. Only the surrounding
    # field changes during the flash. Rays sample at pixel center minus jitter.
    var gray := 0.5 if bright else 1.0 / 1024.0
    var hdr := Image.create_empty(SIZE.x, SIZE.y, false, Image.FORMAT_RGBAH)
    hdr.fill(Color(gray, gray, gray))
    for i in 8:
        var a := (i + 1 - jitter.x) / 512.0
        var b := (i + 1 - jitter.y) / 512.0
        hdr.fill_rect(Rect2i(16 + i, 16, 1, 8), Color(a, a, a))
        hdr.fill_rect(Rect2i(40, 40 + i, 8, 1), Color(b, b, b))
    var fmt := RDTextureFormat.new()
    fmt.width = SIZE.x
    fmt.height = SIZE.y
    fmt.format = RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT
    fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
    var inputs: Array[RID] = [rd.texture_create(fmt, RDTextureView.new(), [hdr.get_data()])]
    fmt.format = RenderingDevice.DATA_FORMAT_R32_SFLOAT
    var guide := Image.create_empty(SIZE.x, SIZE.y, false, Image.FORMAT_RF)
    for value: float in [distance_units, 1.0 - 1.0 / distance_units]:
        guide.fill(Color(0, 0, 0))
        guide.set_pixel(19, 20, Color(value, 0, 0))
        inputs.append(rd.texture_create(fmt, RDTextureView.new(), [guide.get_data()]))
    return inputs

func _present_draw(inputs: Array[RID], jitter: Vector2) -> String:
    if not presenter.start(rd, framebuffer, inputs[0], inputs[1], inputs[2]):
        return "present_" + presenter.last_error
    if not presenter.meter(): return "present_meter"
    var list := rd.draw_list_begin(framebuffer, RenderingDevice.DRAW_CLEAR_ALL,
            PackedColorArray([Color.BLACK, Color.BLACK]), 1.0, 0)
    if list == RenderingDevice.INVALID_ID: return "present_list"
    presenter.draw(list, jitter)
    rd.draw_list_end()
    return presenter.last_error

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
        for i in RAMP_CODES.size():
            for pixel: int in [20 * SIZE.x + 17 + i, (41 + i) * SIZE.x + 44]:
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
            _finish("ok")
            return
    _next_present.call_deferred(frame + 1)

func _next_present(frame: int) -> void:
    # Reach the meter's 100 ms clamp without sleeping on the render thread.
    var delay := 100000 if frame >= PHASES.size() else 0
    var deadline := Time.get_ticks_usec() + delay
    await process_frame
    while Time.get_ticks_usec() < deadline:
        await process_frame
    RenderingServer.call_on_render_thread(_present_sample.bind(frame))
