# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# Synthetic packet and offscreen framebuffer. Exercise the production trace,
# resolve and draw paths with a compute shader standing in for reconstruction.
const View := preload("res://path_view.gd")
const Atlas := preload("res://world_atlas.gd")
const HD := Vector2i(1280, 720)
const OUTPUTS := [Vector2i(2560, 1440), Vector2i(3840, 2160)]
const EPOCH := 7

class Provider extends View.ReconstructionProvider:
    # Read the production slot 0, write the entire production slot 5. A
    # non-sky or invalid sample gives blue instead of the red/green split.
    const CODE := """#version 450
layout(local_size_x=8, local_size_y=8) in;
layout(set=0, binding=0) uniform sampler2D hdr;
layout(set=0, binding=1, rgba16f) uniform writeonly image2D destination;
layout(push_constant, std430) uniform State { uint swap_colors; } pc;
void main() {
    ivec2 p = ivec2(gl_GlobalInvocationID.xy);
    ivec2 size = imageSize(destination);
    if (any(greaterThanEqual(p, size))) return;
    vec3 input_rgb = texelFetch(hdr, p * textureSize(hdr, 0) / size, 0).rgb;
    bool sky = all(lessThan(abs(input_rgb - vec3(0.1)), vec3(0.001)));
    vec3 mark = p.x < size.x/2 ? vec3(1,0,0) : vec3(0,1,0);
    if (pc.swap_colors != 0u) mark = mark.grb;
    imageStore(destination, p, vec4(sky ? mark : vec3(0,0,1), 1));
}
"""
    var mode: int
    var target: Vector2i
    var expected_seq: int
    var configured := 0
    var evaluated := 0
    var retired := 0
    var history := 0
    var injected := false
    var drains := 0
    var slots := PackedInt64Array()
    var recorded: RID

    # All reads are tracked on the same Godot device. No uniform set
    # or borrowed RID survives the dispatch.
    func release_inputs() -> bool:
        drains += 1
        return true

    var error := ""
    var rd: RenderingDevice
    var shader: RID
    var pipeline: RID
    var nearest: RID

    func configure(device: RenderingDevice, input: Vector2i, output: Vector2i) -> int:
        configured += 1
        if input != HD or output != target or configured != 1: return 0
        rd = device
        var source := RDShaderSource.new()
        source.source_compute = CODE
        var code := rd.shader_compile_spirv_from_source(source, false)
        if not code or not code.compile_error_compute.is_empty(): return 0
        shader = rd.shader_create_from_spirv(code)
        if not shader.is_valid(): return 0
        pipeline = rd.compute_pipeline_create(shader)
        nearest = rd.sampler_create(RDSamplerState.new())
        return mode if pipeline.is_valid() and nearest.is_valid() else 0

    func evaluate(manifest: PackedByteArray, textures: Array[RID], params: PackedByteArray,
            camera: PackedByteArray, planes: Vector2, history_epoch: int) -> View.Submission:
        evaluated += 1
        error = "manifest"
        var count := 6 if mode == View.Images.SR else 10
        if (textures.size() != count or manifest.size() != 40 + count * 24
                or manifest.decode_u32(0) != 0x51524901 or manifest.decode_u32(4) != mode
                or manifest.decode_u64(8) != expected_seq or manifest.decode_u64(16) != EPOCH
                or manifest.decode_u32(24) != HD.x or manifest.decode_u32(28) != HD.y
                or manifest.decode_u32(32) != target.x or manifest.decode_u32(36) != target.y):
            return null
        for i in count:
            if (not rd.texture_is_valid(textures[i])
                    or textures[i].get_id() != manifest.decode_u64(40 + 24 * i)): return null
        error = "camera"
        if (params.size() != 160 or params.decode_u64(152) != expected_seq
                or params.decode_u32(144) != int(evaluated <= 2) or camera.size() != 56
                or planes != Vector2(1, 32) or history_epoch < 1): return null
        if evaluated == 2:
            if history_epoch <= history or drains != 1: return null
            for i in count:
                # The output and exposure survive. Scene and motion inputs do not.
                if (slots[i] == textures[i].get_id()) != (i in [4, 5]): return null
        if evaluated == 3 and history == history_epoch:
            # No write. The last success is still in the reused allocation.
            # The next draw must not show it, even for this one frame.
            injected = true
            error = ""
            # RR supplies a matching receipt without a recorded write.
            # SR exercises rejection without a receipt.
            if mode == View.Images.RR:
                return View.Submission.new(textures[5], expected_seq, EPOCH, history)
            return null
        if evaluated > 2: return null
        slots.clear()
        for texture in textures: slots.append(texture.get_id())
        history = history_epoch
        error = "dispatch"
        var src := RDUniform.new()
        src.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
        src.binding = 0
        src.add_id(nearest)
        src.add_id(textures[0])
        var dst := RDUniform.new()
        dst.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
        dst.binding = 1
        dst.add_id(textures[5])
        var bindings := rd.uniform_set_create([src, dst], shader, 0)
        if not bindings.is_valid(): return null
        var list := rd.compute_list_begin()
        if list != RenderingDevice.INVALID_ID:
            rd.compute_list_bind_compute_pipeline(list, pipeline)
            rd.compute_list_bind_uniform_set(list, bindings, 0)
            var state := PackedInt32Array([evaluated - 1]).to_byte_array()
            rd.compute_list_set_push_constant(list, state, state.size())
            rd.compute_list_dispatch(list, target.x >> 3, target.y >> 3, 1)
            rd.compute_list_end()
        rd.free_rid(bindings)
        if list == RenderingDevice.INVALID_ID: return null
        error = ""
        recorded = textures[5]
        return View.Submission.new(textures[5], expected_seq, EPOCH, history)

    func order_for_sampling(device: RenderingDevice, output: RID, seq: int,
            epoch: int, reset_id: int) -> bool:
        # Godot tracks the completed compute list's storage image dependency.
        var ordered := (device == rd and recorded.is_valid() and output == recorded
                and seq == expected_seq and epoch == EPOCH and reset_id == history)
        recorded = RID()
        return ordered

    func retire() -> void:
        recorded = RID()
        retired += 1
        for handle: RID in [nearest, pipeline, shader]:
            if handle.is_valid(): rd.free_rid(handle)
        nearest = RID()
        pipeline = RID()
        shader = RID()
        rd = null

var view := View.new()
var provider: Provider
var rd: RenderingDevice
var fb := RID()
var attachments: Array[RID] = []
var strip := RID()
var bound := RID()

# The main thread prepares one immutable packet at a time. A nondegenerate
# triangle behind the eye keeps the scene valid and the reference analytic.
func _fetch(id: int) -> Variant:
    if id != -EPOCH: return null
    var world := PackedByteArray()
    world.resize(Atlas.PREFIX)
    world.fill(0)
    var words := [3, Atlas.VERSION, EPOCH, 1, 1, 1, 0, 1, 0, 1]
    for i in words.size(): world.encode_u32(i * 4, words[i])
    world.encode_float(44, 0.7)
    for yz: Vector2 in [Vector2.ZERO, Vector2.RIGHT, Vector2.DOWN]:
        var v := PackedFloat32Array([-8, yz.x, yz.y, 0, 0, 0, 0, 1, 0, 0]).to_byte_array()
        v.encode_u32(24, 0xffffffff)
        world.append_array(v)
    return world

func _initialize() -> void:
    view.desktop = true
    _submit(0)

func _submit(index: int) -> void:
    var raw := PackedByteArray()
    raw.resize(64)
    raw.fill(0)
    raw.encode_u32(52, index + 1)
    raw.encode_u32(56, EPOCH)
    raw.encode_u32(60, 0x51520403)
    raw.append_array(PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 1,0.5625]).to_byte_array())
    var tail := PackedByteArray()
    tail.resize(56)
    tail.fill(0)
    tail.encode_u32(8, 0x51524602)
    tail.encode_u32(12, EPOCH)
    tail.encode_u32(16, 1000 + 16 * index)
    tail.encode_float(24, 1.0)
    tail.encode_float(28, 32.0)
    tail.encode_u32(52, 1)
    raw.append_array(tail)
    var packet := view.prepare(raw, 64, _fetch)
    RenderingServer.call_on_render_thread(_render.bind(index, packet))

func _next(index: int) -> void:
    await process_frame
    _submit(index)

func _report(index: int, reason: String) -> void:
    print("QR_PROVIDER_GPU ", reason, " frame=", index + 1)
    quit(0 if reason == "ok" else 2)

# Render thread only. Hold both framebuffers until the view has released
# its inputs. Copy only six displayed pixels per frame back to the CPU.
var framebuffers: Array[RID] = []
var display := RID()

func _allocate(size: Vector2i) -> bool:
    var fmt := RDTextureFormat.new()
    fmt.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
    if not strip.is_valid():
        fmt.width = 6
        fmt.height = 1
        fmt.usage_bits = (RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT
                | RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT | RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT)
        strip = rd.texture_create(fmt, RDTextureView.new())
        if not strip.is_valid(): return false
    fmt.width = size.x
    fmt.height = size.y
    var colors: Array[RID] = []
    for kind: RenderingDevice.DataFormat in [RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM,
            RenderingDevice.DATA_FORMAT_R32_SFLOAT, RenderingDevice.DATA_FORMAT_D32_SFLOAT]:
        fmt.format = kind
        fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_COLOR_ATTACHMENT_BIT
        if kind == RenderingDevice.DATA_FORMAT_D32_SFLOAT:
            fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT
        elif kind == RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM:
            fmt.usage_bits |= RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
        var image := rd.texture_create(fmt, RDTextureView.new())
        if not image.is_valid(): return false
        colors.append(image)
        attachments.append(image)
    display = colors[0]
    fb = rd.framebuffer_create(colors)
    if not fb.is_valid(): return false
    framebuffers.append(fb)
    return true

func _pixels(size: Vector2i, phase: int) -> String:
    # Top left, center across the exact split, bottom right. The meter
    # ignores misses. Linear 1.0 and 0.1 map to sRGB 188 and 85 at zero EV.
    var starts := [Vector3.ZERO, Vector3(size.x / 2 - 1, size.y / 2, 0),
            Vector3(size.x - 2, size.y - 1, 0)]
    for i in starts.size():
        if rd.texture_copy(display, strip, starts[i], Vector3(i * 2, 0, 0),
                Vector3(2, 1, 1), 0, 0, 0, 0) != OK: return "copy"
    var bytes := rd.texture_get_data(strip, 0)
    if bytes.size() != 24: return "readback"
    for i in 6:
        if bytes[4 * i + 3] != 255: return "alpha"
        for c in 3:
            var expected := 85
            if phase < 2: expected = 188 if c == (int(i >= 3) ^ phase) else 0
            var value := bytes[4 * i + c]
            if absi(value - expected) > 1:
                return "pixel_%d_channel_%d_got_%d_expected_%d" % [i, c, value, expected]
    return ""

func _step(index: int, packet: Dictionary) -> String:
    if packet.is_empty() or packet.has("error"): return "packet"
    var size: Vector2i = OUTPUTS[index / 8]
    var phase := index % 4
    if index % 8 == 0 and not _allocate(size): return "framebuffer"
    # Advance only the atlas revision to force the production rebuild path.
    packet.revision += (index + 3) / 4
    if phase == 0:
        provider = Provider.new()
        provider.target = size
        provider.mode = View.Images.SR if index % 8 == 0 else View.Images.RR
        view.set_provider(provider)
    provider.expected_seq = index + 1
    if not view.begin(rd, fb, size, packet): return "begin"
    var list := rd.draw_list_begin(fb, RenderingDevice.DRAW_CLEAR_ALL,
            PackedColorArray([Color.BLACK, Color.BLACK]), 1.0, 0)
    if list == RenderingDevice.INVALID_ID: return "draw_list"
    var drawn := view.draw(list, packet)
    rd.draw_list_end()
    if not drawn or view.desktop_status() != "TRACED": return "draw"
    var pixels := _pixels(size, phase)
    if not provider.error.is_empty(): return provider.error
    if (provider.configured != 1 or provider.evaluated != mini(phase + 1, 3)
            or provider.retired != int(phase > 1) or provider.injected != (phase > 1)
            or provider.drains != int(phase > 0)):
        return "lifecycle"
    if (view._scene.extent() != HD or view._camera.reset != (phase != 2)
            or view._camera._output_extent != (HD if phase == 3 else size)): return "history"
    if (not view._targets.manifest.is_empty() or not view._targets.textures.is_empty()
            or not rd.uniform_set_is_valid(view._present._bindings)): return "bindings"
    if phase < 2:
        var scene := view._scene
        var motion := view._motion
        var rr := provider.mode == View.Images.RR
        var expected: Array[RID] = [scene.radiance if rr else view._resolve.color,
                motion.device_depth, motion.motion, motion.validity,
                view._targets._exposure, view._targets._output]
        if rr: expected.append_array([scene.diffuse, scene.specular, scene.normals, scene.hit_distance])
        for i in expected.size():
            if expected[i].get_id() != provider.slots[i]: return "slot_" + str(i)
        if view._bound_color != view._targets._output: return "output"
        bound = view._present._bindings
    else:
        if (view._bound_color != view._resolve.color or view._targets._output.is_valid()
                or view._present._bindings == bound): return "clean_rebind"
    if not pixels.is_empty(): return pixels
    if phase == 3:
        print("QR_PROVIDER_CASE mode=", provider.mode, " input=1280x720 output=", size.x, "x", size.y,
                " write=ok growth=ok readback=ok rebind=ok reset=ok")
    return ""

func _render(index: int, packet: Dictionary) -> void:
    if index == 0: rd = RenderingServer.get_rendering_device()
    var reason := _step(index, packet) if view.available(rd) else "unsupported"
    if reason.is_empty() and index + 1 < 8 * OUTPUTS.size():
        _next.call_deferred(index + 1)
        return
    view.close()
    for handle in framebuffers: rd.free_rid(handle)
    for image in attachments: rd.free_rid(image)
    if strip.is_valid(): rd.free_rid(strip)
    _report.call_deferred(index, "ok" if reason.is_empty() else reason)
