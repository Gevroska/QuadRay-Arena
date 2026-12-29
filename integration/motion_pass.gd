# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# Render-thread only. The scene and its hit IDs outlive all bindings here.
# Close this pass before retiring the scene. The caller owns GPU completion
# and may borrow outputs only after dispatch succeeds for this exact frame.
const Scene := preload("res://path_scene.gd")
const USAGE := (RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
    | RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
    | RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT)
const PARAM_BYTES := 160
const POSE_BYTES := 48

# Only immutable objects cross an input resize. Each started pass holds
# one explicit reference until close(), including a staged replacement.
class Programs extends RefCounted:
    var _device: RenderingDevice
    var _users := 1
    var shader: RID
    var pipeline: RID

    func _init(device: RenderingDevice) -> void:
        _device = device

    func retain(device: RenderingDevice) -> bool:
        if (_users <= 0 or not is_instance_valid(_device) or _device != device
                or not shader.is_valid() or not pipeline.is_valid()
                or not device.compute_pipeline_is_valid(pipeline)): return false
        _users += 1
        return true

    func release() -> void:
        assert(_users > 0)
        _users -= 1
        if _users: return
        if is_instance_valid(_device) and _device == RenderingServer.get_rendering_device():
            if pipeline.is_valid(): _device.free_rid(pipeline)
            if shader.is_valid(): _device.free_rid(shader)
        pipeline = RID()
        shader = RID()
        _device = null

var programs: Programs
var motion: RID
var validity: RID
var device_depth: RID
var previous_depth: RID
var _source: Scene
var _rd: RenderingDevice
var _generation := 0
var _last := 0
var _owned: Array[RID] = []
var _set: RID
var _poses: RID
var _params: RID
var _primary: RID

func _own(handle: RID) -> RID:
    if handle.is_valid(): _owned.append(handle)
    return handle

func close() -> void:
    if is_instance_valid(_rd) and _rd == RenderingServer.get_rendering_device():
        if _set.is_valid() and _rd.uniform_set_is_valid(_set): _rd.free_rid(_set)
        _owned.reverse()
        for handle in _owned: _rd.free_rid(handle)
    _owned.clear()
    if programs:
        programs.release()
        programs = null
    _source = null
    _rd = null
    _last = 0
    _generation = 0
    _primary = RID()
    _set = RID()
    _poses = RID()
    _params = RID()
    motion = RID()
    validity = RID()
    device_depth = RID()
    previous_depth = RID()

func _target(format_id: RenderingDevice.DataFormat) -> RID:
    if not _rd.texture_is_format_supported_for_usage(format_id, USAGE): return RID()
    var fmt := RDTextureFormat.new()
    fmt.format = format_id
    fmt.width = _source.extent().x
    fmt.height = _source.extent().y
    fmt.usage_bits = USAGE
    return _own(_rd.texture_create(fmt, RDTextureView.new()))

func start(scene: Scene, warm: Programs = null) -> bool:
    if _rd or programs or not scene or scene.generation() <= 0 or not scene.primary.is_valid(): return false
    _rd = RenderingServer.get_rendering_device()
    if not _rd: return false
    _source = scene
    _primary = scene.primary
    _generation = scene.generation()
    if _setup(warm): return true
    close()
    return false

func _compile() -> bool:
    var source := RDShaderSource.new()
    source.source_compute = FileAccess.get_file_as_string("res://motion.glsl")
    if source.source_compute.is_empty(): return false
    var binary := _rd.shader_compile_spirv_from_source(source, false)
    if not binary or not binary.compile_error_compute.is_empty(): return false
    programs.shader = _rd.shader_create_from_spirv(binary)
    if not programs.shader.is_valid(): return false
    programs.pipeline = _rd.compute_pipeline_create(programs.shader)
    return programs.pipeline.is_valid()

func _setup(warm: Programs) -> bool:
    if warm:
        if not warm.retain(_rd): return false
        programs = warm
    else:
        programs = Programs.new(_rd)
        if not _compile(): return false
    _params = _own(_rd.storage_buffer_create(PARAM_BYTES))
    _poses = _own(_rd.storage_buffer_create(maxi(1, _source.capacity()) * POSE_BYTES))
    motion = _target(RenderingDevice.DATA_FORMAT_R16G16_SFLOAT)
    validity = _target(RenderingDevice.DATA_FORMAT_R8_UNORM)
    device_depth = _target(RenderingDevice.DATA_FORMAT_R32_SFLOAT)
    previous_depth = _target(RenderingDevice.DATA_FORMAT_R32_SFLOAT)
    _set = _bind(_source.moving_vertices, _poses)
    return _set.is_valid()

func _bind(vertices: RID, poses: RID) -> RID:
    var entries: Array[RDUniform] = []
    for rid: RID in [_primary, _source.world_vertices, vertices,
            poses, _params, motion, validity, device_depth, previous_depth]:
        if not rid.is_valid(): return RID()
        var item := RDUniform.new()
        item.binding = entries.size()
        item.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE if item.binding == 0 or item.binding >= 5 else RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
        item.add_id(rid)
        entries.append(item)
    return _rd.uniform_set_create(entries, programs.shader, 0)

# Render owner only. Scene keeps the old vertices alive until this set
# and its pose buffer have been replaced. Output image identities survive.
func grow_actors(scene: Scene, vertices: RID, capacity: int) -> bool:
    if (not is_bound_to(scene) or _rd != RenderingServer.get_rendering_device()
            or capacity <= scene.capacity() or capacity > Scene.MAX_TRIANGLES
            or not vertices.is_valid() or vertices == scene.moving_vertices): return false
    var slot := _owned.find(_poses)
    if slot < 0: return false
    var poses := _rd.storage_buffer_create(capacity * POSE_BYTES)
    if not poses.is_valid(): return false
    var bindings := _bind(vertices, poses)
    if not bindings.is_valid():
        _rd.free_rid(poses)
        return false
    _rd.free_rid(_set)
    _rd.free_rid(_poses)
    _set = bindings
    _poses = poses
    _owned[slot] = poses
    return true

func is_bound_to(scene: Scene) -> bool:
    return (_rd != null and scene != null and scene == _source and scene.primary == _primary
            and scene.generation() == _generation and _set.is_valid() and _rd.uniform_set_is_valid(_set))

# Only the exact dispatched frame may lend guides for reconstruction.
func is_current(scene: Scene, generation: int, frame: int) -> bool:
    return (is_bound_to(scene) and frame > 0 and frame == _last and generation == _generation
            and scene.frame_id() == frame)

# Parameters and previous positions use latency::MotionParams and PreviousPose.
# An unexplained gap or an earlier failed evaluation needs a history reset.
func dispatch(generation: int, frame: int, params: PackedByteArray, poses: PackedByteArray,
        previous_presented := 0) -> bool:
    if (not _rd or generation != _generation or generation != _source.generation()
            or _primary != _source.primary or frame <= _last or frame != _source.frame_id()
            or params.size() != PARAM_BYTES or params.decode_u64(152) != frame
            or params.decode_u32(128) != _source.world_count
            or params.decode_u32(132) != _source.moving_count or params.decode_u32(144) > 1
            or poses.size() != _source.moving_count * POSE_BYTES): return false
    var adjacent := frame == _last + 1 or (previous_presented == _last and frame - _last <= 9)
    if (_last == 0 or not adjacent) and params.decode_u32(144) == 0: return false
    if _rd.buffer_update(_params, 0, PARAM_BYTES, params) != OK: return false
    if not poses.is_empty() and _rd.buffer_update(_poses, 0, poses.size(), poses) != OK: return false
    var grid := _source.extent()
    var commands := _rd.compute_list_begin()
    if commands == RenderingDevice.INVALID_ID: return false
    _rd.compute_list_bind_compute_pipeline(commands, programs.pipeline)
    _rd.compute_list_bind_uniform_set(commands, _set, 0)
    _rd.compute_list_dispatch(commands, (grid.x + 7) / 8, (grid.y + 7) / 8, 1)
    _rd.compute_list_end()
    _last = frame
    return true
