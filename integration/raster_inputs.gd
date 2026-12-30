# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# A successful split preserves both the original order and all draw indices.
# Render [0, split) at input size. Present once, then render [split, count)
# at output size using the original HudLayout spans and detached sight policy.
# A negative result means use the original unsplit raster frame and invalidate
# SR history. Never use a partial plan. Camera and resource checks stay with
# the caller. This helper consumes the desktop raster camera v1 packet.
static func world_draw_count(packet: PackedByteArray) -> int:
    if packet.size() < 64 or packet.decode_u32(0) != 0x51520004: return -1
    var count := packet.decode_u32(4)
    var length := packet.decode_u32(8)
    var scene := packet.decode_u32(48)
    var start := 64 + length
    var camera := start + count * 144
    if (count < 1 or count > 4096 or length < 96 or length % 96 or length > 16777216
            or packet.decode_u32(12) or packet.decode_u32(16)
            or scene < 80 or camera + scene != packet.size()
            or packet.decode_u32(52) == 0 or packet.decode_u32(56) == 0
            or packet.decode_u32(60) != 0x51520404):
        return -1
    var casters := packet.decode_s32(camera + 56)
    if casters < 0 or casters > 36864 or casters % 3 or 80 + casters * 12 != scene:
        return -1
    var split := count
    var vertex := 0
    var prefix := false
    var main := false
    for i in count:
        var p := start + i * 144
        var kind := packet.decode_u32(p + 92)
        var overlay := packet.decode_u32(p + 136)
        var vertices := packet.decode_u32(p + 112)
        if (kind > 3 or overlay > 2 or not vertices or vertices % 3
                or packet.decode_float(p + 72) != float(vertex)):
            return -1
        vertex += vertices
        if vertex * 32 > length: return -1
        var source := packet.decode_u32(p + 140)
        var full := (packet.decode_s32(p + 116) == 0 and packet.decode_s32(p + 120) == 0
                and packet.decode_s32(p + 124) == 960 and packet.decode_s32(p + 128) == 540)
        # Full-screen background models before a camera are not small HUD
        # views. Keep their order, including secondary geometry. world_push
        # marks both sources as untracked for the current-frame resolve.
        if not main and full and kind != 2 and overlay == 2 and source == 0:
            prefix = true
            continue
        if prefix and not main and full and kind != 2 and overlay != 2 and source == 3:
            continue
        if kind == 2 or overlay == 2:
            if not main: return -1
            if split == count: split = i
        else:
            if split != count or not full or source not in [1, 2]: return -1
            main = true
    return split if main and vertex * 32 == length else -1

# Apply only to the per-draw copy of viewport.xy (push bytes 96, 100).
# scene.vert transforms the legacy viewport and then flips clip-space Y.
static func viewport_shift(jitter: Vector2, input_size: Vector2i) -> Vector2:
    return jitter * Vector2(960, -540) / Vector2(input_size)

const Camera := preload("res://path_camera.gd")
const Images := preload("res://reconstruction_images.gd")
const SAMPLE := RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
const WRITE := RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
# The SR grid has a second distance channel. Its pipelines are separate
# from the single-channel native output and survive grid resizing.
const READBACK := RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
const ATTACH := RenderingDevice.TEXTURE_USAGE_COLOR_ATTACHMENT_BIT | READBACK

# The lead adapter installs these before the first frame. Evaluate outside
# active lists and draw the result in present. The retire callback must drain
# submitted work before input destruction. All callbacks execute on the render thread.
var input_size := Vector2i.ZERO
var output_size := Vector2i.ZERO
# Method callables are weak. Retain the presenter until its render-thread teardown.
var presenter: RefCounted
var controller: RefCounted
var previous_presented := 0
var evaluate: Callable
var present: Callable
var retire: Callable
var accept_resize: Callable
var destination: RID
var clean: RID:
    get: return _grid.clean
var device_depth: RID:
    get: return _grid.device_depth
var motion: RID:
    get: return _grid.motion
var validity: RID:
    get: return _grid.validity
# Presentation only. Sample at the same integer input texel as device_depth:
# floor(output_pixel_center * input_size / output_size + camera.jitter), clamped.
# A value of one selects this frame's linear clean color before HUD drawing.
var fallback_mask: RID:
    get: return _grid.fallback_mask
var camera := Camera.new()
var view := PackedByteArray()
var planes := Vector2.ZERO
var epoch := 0
var seq := 0
var split := -1
var _ready := false
var _committed := false
var _disabled := false
var _mode := ""
var _rd: RenderingDevice
var _resources: Array[RID] = []
var _grid := Grid.new()
const Pipelines := preload("res://native_pipeline.gd")
var _pipelines := Pipelines.new()
var _params: RID
var _pipeline: RID
var _shader: RID
var _sampler: RID

func _own(handle: RID) -> RID:
    if handle.is_valid(): _resources.append(handle)
    return handle

func close() -> void:
    discard()
    if not _disabled and retire.is_valid(): retire.call()
    presenter = null
    controller = null
    _disabled = true
    if is_instance_valid(_rd) and _rd == RenderingServer.get_rendering_device():
        _pipelines.close()
    _grid.close()
    _grid = Grid.new()
    if is_instance_valid(_rd) and _rd == RenderingServer.get_rendering_device():
        _resources.reverse()
        for handle: RID in _resources: _rd.free_rid(handle)
    _resources.clear()
    _rd = null

func discard() -> void:
    _ready = false
    _committed = false
    split = -1
    camera.discard()

func is_current(generation: int, frame: int) -> bool:
    return _ready and generation == epoch and frame == seq and not _disabled

func prepare(data: PackedByteArray, mode: String, paused := false) -> bool:
    _ready = false
    var boundary := world_draw_count(data)
    if (boundary < 1 or mode not in ["faithful", "enhanced", "rt"]
            or not Images.valid_extents(input_size, output_size, true)):
        discard()
        return false
    var end := data.size() - 16
    var offset := data.size() - data.decode_u32(48)
    var next_view := data.slice(offset, offset + 56)
    var next_planes := Vector2(data.decode_float(end), data.decode_float(end + 4))
    var next_epoch := data.decode_u32(56)
    var next_seq := data.decode_u32(52)
    # A resize discards history. Validate against the old grid before
    # consuming delayed timings, then install this packet on the new grid.
    if controller:
        var steady := (not paused and _committed and _mode == mode
                and camera.continues_sr(next_epoch, next_seq, data.decode_u32(end + 8),
                        next_view, next_planes, data.decode_u32(end + 12),
                        input_size, output_size, previous_presented))
        controller.call(&"raster_start", _rd, self, steady)
    _committed = false
    split = boundary
    view = next_view
    planes = next_planes
    epoch = next_epoch
    seq = next_seq
    var last := 64 + data.decode_u32(8) + (split - 1) * 144
    var triangles := (int(data.decode_float(last + 72)) + data.decode_u32(last + 112)) / 3
    if mode != _mode: camera.discard()
    _mode = mode
    if not camera.prepare(epoch, seq, data.decode_u32(end + 8), view, planes, triangles,
            0, input_size, output_size, data.decode_u32(end + 12), PackedByteArray(),
            PackedByteArray(), false, true, previous_presented):
        discard()
        return false
    return true

# All input-sized resources belong to one grid. The guide shader, sampler,
# parameter buffer and compute pipeline survive changes of resolution.
class Grid extends RefCounted:
    var _rd: RenderingDevice
    var _resources: Array[RID] = []
    var _size := Vector2i.ZERO
    var _fb: RID
    var _shadow: RID
    var _distance: RID
    var _set: RID
    var _rt: Variant
    var clean: RID
    var device_depth: RID
    var motion: RID
    var validity: RID
    var fallback_mask: RID

    func _own(handle: RID) -> RID:
        if handle.is_valid(): _resources.append(handle)
        return handle

    func _texture(format: int, usage: int) -> RID:
        var fmt := RDTextureFormat.new()
        fmt.format = format
        fmt.width = _size.x
        fmt.height = _size.y
        fmt.usage_bits = usage | SAMPLE
        if not _rd.texture_is_format_supported_for_usage(fmt.format, fmt.usage_bits): return RID()
        return _own(_rd.texture_create(fmt, RDTextureView.new()))

    func start(rd: RenderingDevice, output_fb: RID, size: Vector2i, shader: RID,
            sampler: RID, _params: RID, shadows: bool) -> bool:
        _rd = rd
        _size = size
        var raw := _texture(RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM, ATTACH)
        _distance = _texture(RenderingDevice.DATA_FORMAT_R32G32_SFLOAT, ATTACH)
        var z := _texture(RenderingDevice.DATA_FORMAT_D32_SFLOAT,
                RenderingDevice.TEXTURE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT | READBACK)
        _shadow = _texture(RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM, WRITE)
        clean = _texture(RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT, WRITE)
        device_depth = _texture(RenderingDevice.DATA_FORMAT_R32_SFLOAT, WRITE)
        motion = _texture(RenderingDevice.DATA_FORMAT_R16G16_SFLOAT, WRITE)
        validity = _texture(RenderingDevice.DATA_FORMAT_R8_UNORM, WRITE)
        fallback_mask = _texture(RenderingDevice.DATA_FORMAT_R8_UNORM, WRITE)
        if _resources.size() != 9: return false
        _fb = _own(rd.framebuffer_create([raw, _distance, z]))
        if not _fb.is_valid() or not rd.framebuffer_is_valid(output_fb):
            return false
        var entries: Array[RDUniform] = []
        for rid: RID in [raw, _distance, z, _shadow, clean, device_depth, motion, validity,
                _params, fallback_mask]:
            var u := RDUniform.new()
            u.binding = entries.size()
            if u.binding < 4:
                u.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
                u.add_id(sampler)
            elif u.binding == 8:
                u.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
            else:
                u.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
            u.add_id(rid)
            entries.append(u)
        _set = _own(rd.uniform_set_create(entries, shader, 0))
        if not _set.is_valid(): return false
        return not shadows or start_shadows()

    func start_shadows() -> bool:
        if _rt: return true
        _rt = preload("res://native_trace.gd").new()
        return _rt.start(_distance, _shadow, _size, true)

    func close() -> void:
        if _rt: _rt.close()
        _rt = null
        if is_instance_valid(_rd) and _rd == RenderingServer.get_rendering_device():
            _resources.reverse()
            for handle: RID in _resources: _rd.free_rid(handle)
        _resources.clear()
        _rd = null

func _allocate(rd: RenderingDevice, output_fb: RID) -> bool:
    _rd = rd
    var source := RDShaderSource.new()
    source.source_compute = FileAccess.get_file_as_string("res://raster_guides.glsl")
    var code := rd.shader_compile_spirv_from_source(source, false)
    if not code or not code.compile_error_compute.is_empty(): return false
    _shader = _own(rd.shader_create_from_spirv(code))
    if not _shader.is_valid(): return false
    _pipeline = _own(rd.compute_pipeline_create(_shader))
    _params = _own(rd.storage_buffer_create(240))
    _sampler = _own(rd.sampler_create(RDSamplerState.new()))
    if not _pipeline.is_valid() or not _params.is_valid() or not _sampler.is_valid(): return false
    return _grid.start(rd, output_fb, input_size, _shader, _sampler, _params, false)

func _can_stage(rd: RenderingDevice) -> bool:
    return (is_instance_valid(rd) and rd == _rd and rd == RenderingServer.get_rendering_device()
            and rd.framebuffer_is_valid(destination))

func _stage(grid: Grid, size: Vector2i) -> bool:
    return grid.start(_rd, destination, size, _shader, _sampler, _params, _mode == "rt")

# Render thread only, after the last output list ends and before prepare.
# The synchronous callback must preserve the old lease on refusal. On success
# it has released presentation bindings and pinned earlier reads through their
# own fences. No allocation or other fallible setup follows its approval.
func resize_sr(rd: RenderingDevice, generation: int, size: Vector2i, output: Vector2i) -> bool:
    if (_disabled or not _committed or _ready or generation != epoch or not _can_stage(rd)
            or not accept_resize.is_valid() or _grid._size != input_size or output != output_size
            or input_size == output or size == output or not Images.valid_extents(size, output, true)):
        return false
    if size == input_size: return true
    var staged := Grid.new()
    if not _stage(staged, size):
        staged.close()
        return false
    var approved: Variant = accept_resize.call(self, size)
    if not approved is bool or not approved:
        staged.close()
        return false
    var previous := _grid
    _grid = staged
    input_size = size
    discard()
    previous.close()
    return true

static func world_push(data: PackedByteArray, p: int, shift: Vector2, enhanced: bool) -> PackedByteArray:
    var pc := data.slice(p, p + 112)
    var unknown := data.decode_u32(p + 140) != 1
    pc.encode_u32(88, int(enhanced) | (4 if unknown else 0))
    pc.encode_float(96, shift.x)
    pc.encode_float(100, shift.y)
    pc.encode_float(104, 960.0)
    pc.encode_float(108, 540.0)
    return pc

func _world(renderer: Variant, data: PackedByteArray) -> bool:
    var format := _rd.framebuffer_get_format(_grid._fb)
    if not _pipelines.shader.is_valid():
        _pipelines.init(_rd, renderer.shader, format)
    elif _pipelines.fb_format != format or _pipelines.shader != renderer.shader:
        return false
    var states: Array[RID] = []
    var first := 64 + data.decode_u32(8)
    for i in split:
        var p := first + i * 144
        var state := data.decode_u32(p + 80)
        var overlay := (state & 0x10100) != 0x100
        var pipeline: RID = _pipelines.pipeline(state, data.decode_u32(p+104),
                data.decode_u32(p+108) != 0, 1, overlay, overlay and data.decode_u32(p+140) != 1)
        if not pipeline.is_valid(): return false
        states.append(pipeline)
    if _mode == "enhanced": renderer.prepare_material_uses(data, first, split)
    var dl := _rd.draw_list_begin(_grid._fb, RenderingDevice.DRAW_CLEAR_ALL,
            PackedColorArray([Color(0.015,0.024,0.033,1), Color(0,0,0,0)]), 1.0, 0)
    if dl == RenderingDevice.INVALID_ID: return false
    var shift := viewport_shift(camera.jitter, input_size)
    var last := RID()
    var reset_draw := Pipelines.main_depth_reset(data, first, split)
    for i in split:
        if i == reset_draw:
            _rd.draw_list_end()
            dl = _rd.draw_list_begin(_grid._fb, RenderingDevice.DRAW_CLEAR_DEPTH, PackedColorArray(), 1.0, 0)
            if dl == RenderingDevice.INVALID_ID: return false
            last = RID()
        var p := first + i * 144
        var a := data.decode_u32(p + 96)
        var b := data.decode_u32(p + 100)
        if not b: b = a
        if states[i] != last:
            _rd.draw_list_bind_render_pipeline(dl, states[i])
            last = states[i]
        var pc := world_push(data, p, shift, _mode != "faithful")
        renderer.material_push(pc, data, p, a, _mode == "enhanced")
        _rd.draw_list_bind_uniform_set(dl, renderer.material_set(pc, data, p, a), 0)
        _rd.draw_list_bind_uniform_set(dl, renderer.images[b][2], 1)
        _rd.draw_list_bind_uniform_set(dl, renderer.mesh_set, 2)
        _rd.draw_list_set_push_constant(dl, pc, 128)
        _rd.draw_list_draw(dl, false, 1, data.decode_u32(p + 112))
    _rd.draw_list_end()
    return true

static func shadow_camera(scene: PackedByteArray, jitter: Vector2, size: Vector2i) -> PackedByteArray:
    # Correct only the RT copy. native_trace reconstructs rays at pixel centers.
    var result := scene.duplicate()
    for i in [12,16,20]:
        var left := scene.decode_float(i + 12) * scene.decode_float(48)
        var up := scene.decode_float(i + 24) * scene.decode_float(52)
        result.encode_float(i, scene.decode_float(i) +
                2.0 * (jitter.x * left / size.x + jitter.y * up / size.y))
    return result

func guide_params(rays: bool) -> PackedByteArray:
    var params := camera.params.duplicate()
    params.append_array(view)
    params.resize(240)
    params.encode_float(216, planes.x)
    params.encode_float(220, planes.y)
    params.encode_u32(224, int(_mode != "faithful"))
    params.encode_u32(228, int(rays))
    return params

func _guides(data: PackedByteArray) -> bool:
    var start := data.size() - data.decode_u32(48)
    var n := data.decode_s32(start + 56)
    var rays := _mode == "rt" and n > 0 and not data.decode_s32(start + 60)
    if rays:
        if not _grid.start_shadows(): return false
        var scene := shadow_camera(data.slice(start, data.size() - 16), camera.jitter, input_size)
        if not _grid._rt.cast_frame(scene, n): return false
    if _rd.buffer_update(_params, 0, 240, guide_params(rays)) != OK: return false
    var commands := _rd.compute_list_begin()
    if commands == RenderingDevice.INVALID_ID: return false
    _rd.compute_list_bind_compute_pipeline(commands, _pipeline)
    _rd.compute_list_bind_uniform_set(commands, _grid._set, 0)
    _rd.compute_list_dispatch(commands, (input_size.x + 7) / 8, (input_size.y + 7) / 8, 1)
    _rd.compute_list_end()
    return true

func begin(renderer: Variant, data: PackedByteArray, mode: String, snapshot: Dictionary = {}) -> bool:
    if (_disabled or not evaluate.is_valid() or not present.is_valid() or not retire.is_valid()
            or renderer.extent != output_size):
        discard()
        return false
    previous_presented = 0
    if presenter and presenter.has_method(&"previous_frame"):
        previous_presented = presenter.call(&"previous_frame", snapshot.get("previous_presented", 0))
    if controller: controller.call(&"frame_limit", snapshot.get("frame_cap", 0))
    if not prepare(data, mode, snapshot.get("adaptive_paused", false)): return false
    if ((not _rd and not _allocate(renderer.rd, renderer.fb)) or _rd != renderer.rd
            or input_size != _grid._size or not _world(renderer, data) or not _guides(data)):
        close()
        return false
    destination = renderer.fb
    _ready = true
    if not evaluate.call(self):
        close()
        return false
    return true

func draw(list: int) -> bool:
    if not _ready or not present.call(list, self):
        discard()
        return false
    _ready = false
    _committed = camera.commit(seq)
    return _committed
