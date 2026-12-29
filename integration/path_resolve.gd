# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# Main RenderingDevice render thread only, outside active lists. Start after
# Motion, close before Motion and Scene. The caller owns GPU synchronization.
# Borrow color only for the current resolved frame, before any input reuse.
const Scene := preload("res://path_scene.gd")
const Motion := preload("res://motion_pass.gd")

# The old and staged passes can overlap. Each owns its own history,
# textures and descriptors, and releases one program reference on close().
class Programs extends RefCounted:
    var _device: RenderingDevice
    var _users := 1
    var temporal_shader: RID
    var spatial_shader: RID
    var temporal: RID
    var spatial: RID
    var sampler: RID

    func _init(device: RenderingDevice) -> void:
        _device = device

    func retain(device: RenderingDevice) -> bool:
        if (_users <= 0 or not is_instance_valid(_device) or _device != device
                or not temporal_shader.is_valid() or not spatial_shader.is_valid()
                or not temporal.is_valid() or not spatial.is_valid() or not sampler.is_valid()
                or not device.compute_pipeline_is_valid(temporal)
                or not device.compute_pipeline_is_valid(spatial)): return false
        _users += 1
        return true

    func release() -> void:
        assert(_users > 0)
        _users -= 1
        if _users: return
        if is_instance_valid(_device) and _device == RenderingServer.get_rendering_device():
            for handle: RID in [sampler, spatial, temporal, spatial_shader, temporal_shader]:
                if handle.is_valid(): _device.free_rid(handle)
        temporal_shader = RID()
        spatial_shader = RID()
        temporal = RID()
        spatial = RID()
        sampler = RID()
        _device = null

var programs: Programs
var last_error := ""
var color: RID:
    get:
        if _valid and _current(_generation, _last):
            return _output
        return RID()

var _rd: RenderingDevice
var _scene: Scene
var _motion: Motion
var _generation := 0
var _extent := Vector2i.ZERO
var _last := 0
var _valid := false
var _jitter := Vector2.ZERO
var _write := 0
var _accumulated: Array[RID] = []
var _inputs: Array[RID] = []
var _owned: Array[RID] = []
var _output: RID
var _temporal_sets: Array[RID] = []
var _spatial_sets: Array[RID] = []

func _fail(reason: String) -> bool:
    _valid = false
    last_error = reason
    return false

func _own(handle: RID) -> RID:
    if handle.is_valid(): _owned.append(handle)
    return handle

func close() -> void:
    # A prematurely retired input may have already invalidated its sets.
    if is_instance_valid(_rd) and _rd == RenderingServer.get_rendering_device():
        for handle: RID in _spatial_sets + _temporal_sets:
            if handle.is_valid() and _rd.uniform_set_is_valid(handle):
                _rd.free_rid(handle)
        _owned.reverse()
        for handle in _owned: _rd.free_rid(handle)
    _spatial_sets.clear()
    _temporal_sets.clear()
    _owned.clear()
    if programs:
        programs.release()
        programs = null
    _inputs.clear()
    _accumulated.clear()
    _output = RID()
    _scene = null
    _motion = null
    _rd = null
    _generation = 0
    _extent = Vector2i.ZERO
    _last = 0
    _valid = false
    _jitter = Vector2.ZERO
    _write = 0

# Read-only diagnostic view. Alpha is the effective history length before
# spatial filtering. Jittered static wall samples can have fractional ages.
func history_for_check() -> RID:
    if _valid and _current(_generation, _last):
        return _accumulated[1 - _write]
    return RID()

func _sources() -> Array[RID]:
    return [_scene.radiance, _scene.depth, _scene.normals, _scene.diffuse,
            _motion.motion, _motion.validity, _motion.previous_depth, _scene.primary]

func _current(generation: int, frame: int) -> bool:
    return (_rd != null and generation == _generation and _motion.is_current(_scene, generation, frame)
            and _scene.extent() == _extent and _sources() == _inputs)

func start(scene: Scene, motion: Motion, warm: Programs = null) -> bool:
    if _rd or programs: return _fail("already_started")
    if not scene or not motion or scene.generation() <= 0 or not motion.is_bound_to(scene):
        return _fail("inputs")
    _rd = RenderingServer.get_rendering_device()
    if not _rd: return _fail("device")
    _scene = scene
    _motion = motion
    _extent = scene.extent()
    _generation = scene.generation()
    _inputs = _sources()
    if not _setup(warm):
        close()
        return false
    last_error = ""
    return true

func _shader(path: String) -> RID:
    var source := RDShaderSource.new()
    source.source_compute = FileAccess.get_file_as_string(path)
    if source.source_compute.is_empty(): return RID()
    var code := _rd.shader_compile_spirv_from_source(source, false)
    if not code or not code.compile_error_compute.is_empty(): return RID()
    return _rd.shader_create_from_spirv(code)

func _texture(format_id: RenderingDevice.DataFormat) -> RID:
    var fmt := RDTextureFormat.new()
    fmt.width = _extent.x
    fmt.height = _extent.y
    fmt.format = format_id
    fmt.usage_bits = Scene.OUTPUT_USAGE
    return _own(_rd.texture_create(fmt, RDTextureView.new()))

func _bank() -> Array[RID]:
    return [_texture(Scene.HDR), _texture(Scene.SCALAR), _texture(Scene.HDR), _texture(Scene.HDR)]

func _bindings(shader: RID, sampled: Array[RID], written: Array[RID]) -> RID:
    var entries: Array[RDUniform] = []
    for texture in sampled:
        var item := RDUniform.new()
        item.binding = entries.size()
        item.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
        item.add_id(programs.sampler)
        item.add_id(texture)
        entries.append(item)
    for texture in written:
        var item := RDUniform.new()
        item.binding = entries.size()
        item.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
        item.add_id(texture)
        entries.append(item)
    return _rd.uniform_set_create(entries, shader, 0)

func _filter(shader: RID, source: RID, target: RID, tagged: RID) -> RID:
    return _bindings(shader, [source, _scene.depth, _scene.normals, tagged], [target])

func _accumulate(shader: RID, previous: Array[RID], current: Array[RID]) -> RID:
    var sampled := _inputs.duplicate()
    sampled.append_array(previous)
    return _bindings(shader, sampled, current)

func _compile() -> bool:
    programs.temporal_shader = _shader("res://path_temporal.glsl")
    if not programs.temporal_shader.is_valid(): return _fail("temporal_shader")
    programs.spatial_shader = _shader("res://path_spatial.glsl")
    if not programs.spatial_shader.is_valid(): return _fail("spatial_shader")
    programs.temporal = _rd.compute_pipeline_create(programs.temporal_shader)
    programs.spatial = _rd.compute_pipeline_create(programs.spatial_shader)
    if not programs.temporal.is_valid() or not programs.spatial.is_valid(): return _fail("pipeline")
    var state := RDSamplerState.new()
    state.min_filter = RenderingDevice.SAMPLER_FILTER_NEAREST
    state.mag_filter = RenderingDevice.SAMPLER_FILTER_NEAREST
    state.mip_filter = RenderingDevice.SAMPLER_FILTER_NEAREST
    state.repeat_u = RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE
    state.repeat_v = RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE
    programs.sampler = _rd.sampler_create(state)
    if not programs.sampler.is_valid(): return _fail("sampler")
    return true

func _setup(warm: Programs) -> bool:
    for handle in _inputs:
        if not handle.is_valid() or not _rd.texture_is_valid(handle): return _fail("inputs")
    if warm:
        if not warm.retain(_rd): return _fail("programs")
        programs = warm
    else:
        programs = Programs.new(_rd)
        if not _compile(): return false
    var temporal := programs.temporal_shader
    var spatial := programs.spatial_shader

    # Each temporal bank holds linear HDR with effective age in alpha, then
    # depth, normal with roughness, and diffuse with the history class in
    # alpha. Spatial writes never feed back.
    var a := _bank()
    var b := _bank()
    _output = _texture(Scene.HDR)
    var scratch := _texture(Scene.HDR)
    if RID() in a or RID() in b or not _output.is_valid() or not scratch.is_valid():
        return _fail("textures")
    _accumulated = [a[0], b[0]]
    _temporal_sets = [_accumulate(temporal, b, a), _accumulate(temporal, a, b)]
    # All three passes read the current bank's tagged diffuse guide.
    # Do not feed spatial output back into either history bank.
    for bank in [a, b]:
        _spatial_sets.append(_filter(spatial, bank[0], _output, bank[3]))
        _spatial_sets.append(_filter(spatial, _output, scratch, bank[3]))
        _spatial_sets.append(_filter(spatial, scratch, _output, bank[3]))
    if RID() in _temporal_sets or RID() in _spatial_sets: return _fail("bindings")
    return true

# Give the RD graph an explicit list boundary for each storage-to-sampler
# transition so it can issue barriers without carrying over the prior set.
func _dispatch(pipeline: RID, bindings: RID, params: PackedByteArray) -> bool:
    if not _rd.uniform_set_is_valid(bindings): return _fail("bindings")
    var commands := _rd.compute_list_begin()
    if commands == RenderingDevice.INVALID_ID: return _fail("compute_list")
    _rd.compute_list_bind_compute_pipeline(commands, pipeline)
    _rd.compute_list_bind_uniform_set(commands, bindings, 0)
    _rd.compute_list_set_push_constant(commands, params, params.size())
    _rd.compute_list_dispatch(commands, (_extent.x + 7) / 8, (_extent.y + 7) / 8, 1)
    _rd.compute_list_end()
    return true

# Use the same input-pixel jitter as cast_frame, positive right and down.
# Pass reset on cuts and restarts. A failure invalidates color and forces a
# fresh history on the next success without lowering the frame watermark.
func resolve(generation: int, frame: int, jitter: Vector2, reset: bool, previous_presented := 0) -> bool:
    if frame <= _last or not _current(generation, frame): return _fail("stale_frame")
    if not jitter.is_finite() or absf(jitter.x) > 1.0 or absf(jitter.y) > 1.0:
        return _fail("jitter")
    var contiguous := frame == _last + 1 or (previous_presented == _last and _last > 0 and frame - _last <= 9)
    var restart := reset or not _valid or not contiguous
    var delta := Vector2.ZERO if restart else _jitter - jitter
    var params := PackedFloat32Array([delta.x, delta.y, 0, 0]).to_byte_array()
    params.encode_u32(8, int(restart))
    params.encode_u32(12, _scene.world_count)
    if not _dispatch(programs.temporal, _temporal_sets[_write], params): return false
    var first := 3 * _write
    if not _dispatch(programs.spatial, _spatial_sets[first], PackedInt32Array([1, 0, 0, 0]).to_byte_array()):
        return false
    if not _dispatch(programs.spatial, _spatial_sets[first + 1], PackedInt32Array([2, 0, 0, 0]).to_byte_array()):
        return false
    if not _dispatch(programs.spatial, _spatial_sets[first + 2], PackedInt32Array([4, 1, 0, 0]).to_byte_array()):
        return false
    _write = 1 - _write
    _last = frame
    _valid = true
    _jitter = jitter
    last_error = ""
    return true
