# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# Render thread only. Start and close outside lists. The caller retains the
# framebuffer until close and the sampled images until release_inputs.
# Rebind on scene growth after the first successful resolve of the new images.
var last_error: String = ""
var _rd: RenderingDevice
var _shader: RID
var _pipeline: RID
var _linear: RID
var _nearest: RID
var _bindings: RID
var _detail_set: RID
var _detail_shader: RID
var _detail_depth: RID
var _meter_shader: RID
var _meter_pipeline: RID
var _meter_set: RID
var _exposure: RID
# The view owns the word and clean input. A zero ticket keeps the
# existing native and synchronously ordered paths independent of the word.
var _completion: RID
var _clean: RID
var _ticket := 0
var _inactive: RID
var _last_us := 0
var _framebuffer: RID
var _sr_world_count := 0
var _raw := false
# Equal-sized SR and RR outputs are already aligned to display pixels.
var reconstructed := false
# Set after binding, before draw. Standalone callers default to color size.
var framebuffer_extent := Vector2i.ZERO
var opaque_sky := false

# Render owner before start(), outside active lists.
func stage_ticket(word: RID, clean: RID, ticket: int) -> bool:
    if (_bindings.is_valid() or not word.is_valid() or not clean.is_valid()
            or ticket <= 0 or ticket > 0xffffffff): return false
    _completion = word
    _clean = clean
    _ticket = ticket
    return true

# A stable descriptor set may serve multiple frames. Both consumers
# receive this frame's ticket in their own snapshotted push constants.
func advance_ticket(word: RID, clean: RID, ticket: int) -> bool:
    if (_ticket <= 0 or ticket <= _ticket or ticket > 0xffffffff
            or word != _completion or clean != _clean): return false
    _ticket = ticket
    return true

func release_inputs() -> void:
    _completion = RID()
    _clean = RID()
    _ticket = 0
    _sr_world_count = 0
    framebuffer_extent = Vector2i.ZERO
    opaque_sky = false
    reconstructed = false
    if not _rd: return
    _release_detail()
    if _bindings.is_valid() and _rd.uniform_set_is_valid(_bindings):
        _rd.free_rid(_bindings)
    if _meter_set.is_valid() and _rd.uniform_set_is_valid(_meter_set):
        _rd.free_rid(_meter_set)
    _bindings = RID()
    _meter_set = RID()

func _release_detail() -> void:
    if _detail_set.is_valid() and _rd.uniform_set_is_valid(_detail_set):
        _rd.free_rid(_detail_set)
    _detail_set = RID()
    _detail_shader = RID()
    _detail_depth = RID()

# Render thread, before the overlay list. The depth image is borrowed for
# this input binding. Failure leaves the existing raster overlay available.
func detail_set(shader: RID, depth: RID) -> RID:
    if not _rd or not _bindings.is_valid() or not depth.is_valid(): return RID()
    if (_detail_shader == shader and _detail_depth == depth and _detail_set.is_valid()
            and _rd.uniform_set_is_valid(_detail_set)):
        return _detail_set
    _release_detail()
    var guide := RDUniform.new()
    guide.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
    guide.binding = 0
    guide.add_id(_nearest)
    guide.add_id(depth)
    _detail_set = _rd.uniform_set_create([guide], shader, 1)
    _detail_shader = shader
    _detail_depth = depth
    return _detail_set

func close() -> void:
    if not _rd: return
    release_inputs()
    for handle: RID in [_meter_pipeline, _meter_shader, _exposure, _inactive, _nearest, _linear, _pipeline, _shader]:
        if handle.is_valid(): _rd.free_rid(handle)
    _framebuffer = RID()
    _meter_shader = RID()
    _meter_pipeline = RID()
    _exposure = RID()
    _inactive = RID()
    _last_us = 0
    _nearest = RID()
    _linear = RID()
    _pipeline = RID()
    _shader = RID()
    _rd = null

func _fail(reason: String) -> bool:
    last_error = reason
    close()
    return false

func _extent(image: RID, format_id: RenderingDevice.DataFormat) -> Vector2i:
    if not image.is_valid() or not _rd.texture_is_valid(image): return Vector2i.ZERO
    var fmt := _rd.texture_get_format(image)
    if (not fmt or fmt.format != format_id or fmt.texture_type != RenderingDevice.TEXTURE_TYPE_2D
            or fmt.samples != RenderingDevice.TEXTURE_SAMPLES_1 or fmt.mipmaps != 1
            or (fmt.usage_bits & RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT) == 0):
        return Vector2i.ZERO
    return Vector2i(fmt.width, fmt.height)

func start(rd: RenderingDevice, framebuffer: RID, color: RID, depth: RID, device_depth: RID,
        primary: RID, radiance: RID, sr_world_count := 0, resolved := RID(), valid := RID()) -> bool:
    if _rd and (_rd != rd or _framebuffer != framebuffer or _bindings.is_valid()):
        last_error = "already_started"
        return false
    _rd = rd
    if not rd or not framebuffer.is_valid() or not rd.framebuffer_is_valid(framebuffer):
        return _fail("framebuffer")
    # Reconstructed color may have a larger extent than the primary guides.
    var size := _extent(depth, RenderingDevice.DATA_FORMAT_R32_SFLOAT)
    if (size == Vector2i.ZERO or depth == device_depth
            or size != _extent(device_depth, RenderingDevice.DATA_FORMAT_R32_SFLOAT)
            or size != _extent(primary, RenderingDevice.DATA_FORMAT_R32G32B32A32_UINT)
            or size != _extent(radiance, RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT)
            or _extent(color, RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT) == Vector2i.ZERO):
        return _fail("inputs")

    if _ticket and (not _completion.is_valid() or _clean == color or _clean == radiance
            or (sr_world_count and _clean != resolved)
            or size != _extent(_clean, RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT)):
        return _fail("deferred_inputs")
    if sr_world_count < 0 or sr_world_count > 0x7fffffff: return _fail("sr_count")
    if sr_world_count:
        if (size != _extent(resolved, RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT)
                or size != _extent(valid, RenderingDevice.DATA_FORMAT_R8_UNORM)
                or resolved == color or resolved == radiance):
            return _fail("sr_guides")
    else:
        # Valid descriptors for the inactive branch. No extra texture allocation.
        resolved = color if size == _extent(color, RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT) else radiance
        valid = depth
    reconstructed = sr_world_count > 0 or size != _extent(color, RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT)
    _raw = color == radiance
    _sr_world_count = sr_world_count
    if not _pipeline.is_valid():
        _framebuffer = framebuffer
        if not _create_pipelines(rd, framebuffer): return false
    return _bind(rd, color, depth, device_depth, primary, radiance, resolved, valid)

func _create_pipelines(rd: RenderingDevice, framebuffer: RID) -> bool:
    var source := RDShaderSource.new()
    source.source_vertex = FileAccess.get_file_as_string("res://path_present.vert")
    source.source_fragment = FileAccess.get_file_as_string("res://path_present.frag")
    if source.source_vertex.is_empty() or source.source_fragment.is_empty():
        return _fail("source")
    var code := rd.shader_compile_spirv_from_source(source, false)
    if not code or not code.compile_error_vertex.is_empty() or not code.compile_error_fragment.is_empty():
        return _fail("compile")
    _shader = rd.shader_create_from_spirv(code)
    if not _shader.is_valid(): return _fail("shader")

    var raster := RDPipelineRasterizationState.new()
    raster.cull_mode = RenderingDevice.POLYGON_CULL_DISABLED
    var z := RDPipelineDepthStencilState.new()
    z.enable_depth_test = true
    z.enable_depth_write = true
    z.depth_compare_operator = RenderingDevice.COMPARE_OP_ALWAYS
    var blend := RDPipelineColorBlendState.new()
    blend.attachments = [RDPipelineColorBlendStateAttachment.new(), RDPipelineColorBlendStateAttachment.new()]
    _pipeline = rd.render_pipeline_create(_shader, rd.framebuffer_get_format(framebuffer),
            RenderingDevice.INVALID_ID, RenderingDevice.RENDER_PRIMITIVE_TRIANGLES, raster,
            RDPipelineMultisampleState.new(), z, blend)
    if not _pipeline.is_valid(): return _fail("pipeline")

    var state := RDSamplerState.new()
    state.repeat_u = RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE
    state.repeat_v = RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE
    state.min_filter = RenderingDevice.SAMPLER_FILTER_NEAREST
    state.mag_filter = RenderingDevice.SAMPLER_FILTER_NEAREST
    state.mip_filter = RenderingDevice.SAMPLER_FILTER_NEAREST
    _nearest = rd.sampler_create(state)
    state.min_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
    state.mag_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
    _linear = rd.sampler_create(state)
    if not _nearest.is_valid() or not _linear.is_valid(): return _fail("sampler")
    var meter := RDShaderSource.new()
    meter.source_compute = FileAccess.get_file_as_string("res://path_exposure.glsl")
    if meter.source_compute.is_empty(): return _fail("meter_source")
    var compiled := rd.shader_compile_spirv_from_source(meter, false)
    if not compiled or not compiled.compile_error_compute.is_empty(): return _fail("meter_compile")
    _meter_shader = rd.shader_create_from_spirv(compiled)
    if not _meter_shader.is_valid(): return _fail("meter_shader")
    _meter_pipeline = rd.compute_pipeline_create(_meter_shader)
    if not _meter_pipeline.is_valid(): return _fail("meter_pipeline")
    _exposure = rd.storage_buffer_create(16, PackedFloat32Array([0,0,0,0]).to_byte_array())
    if not _exposure.is_valid(): return _fail("meter_storage")
    return true

func _bind(rd: RenderingDevice, color: RID, depth: RID, device_depth: RID,
        primary: RID, radiance: RID, resolved: RID, valid: RID) -> bool:
    var entries: Array[RDUniform] = []
    for image: RID in [color, depth, device_depth]:
        var item := RDUniform.new()
        item.binding = entries.size()
        item.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
        item.add_id(_linear if item.binding == 0 else _nearest)
        item.add_id(image)
        entries.append(item)
    var storage := RDUniform.new()
    storage.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
    storage.add_id(_exposure)
    # Meter binding 2 takes linear distance. Draw binding 2 takes device depth.
    var guide := RDUniform.new()
    guide.binding = 2
    guide.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
    guide.add_id(_nearest)
    guide.add_id(depth)
    storage.binding = 3
    entries.append(storage)
    # Both guides belong to the same trace as the depth inputs. Keep the
    # original material color available at the input grid after upscaling.
    for image: RID in [primary, radiance, resolved, valid]:
        var item := RDUniform.new()
        item.binding = entries.size()
        item.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
        item.add_id(_nearest)
        item.add_id(image)
        entries.append(item)
    var meter_storage := RDUniform.new()
    meter_storage.binding = 1
    meter_storage.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
    meter_storage.add_id(_exposure)
    # A deferred RR failure needs the independent native resolve too.
    # Do not replace the ordinary RR sky or SR recovery inputs.
    var fallback := RDUniform.new()
    fallback.binding = 8
    fallback.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
    fallback.add_id(_linear)
    fallback.add_id(_clean if _ticket else color)
    entries.append(fallback)
    if not _ticket and not _inactive.is_valid():
        _inactive = rd.storage_buffer_create(4, PackedInt32Array([0]).to_byte_array())
        if not _inactive.is_valid(): return _fail("meter_inactive")
    var completion := RDUniform.new()
    completion.binding = 9
    completion.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
    completion.add_id(_completion if _ticket else _inactive)
    _meter_set = rd.uniform_set_create([entries[0], meter_storage, guide, entries[4],
            fallback, completion], _meter_shader, 0)
    if not _meter_set.is_valid(): return _fail("meter_set")
    _bindings = rd.uniform_set_create(entries, _shader, 0)
    if not _bindings.is_valid(): return _fail("bindings")
    last_error = ""
    return true

# Render thread only, between resolve and presentation. Reuse exposure on
# motion-history breaks. A new presenter starts fresh on map or target changes.
func meter(jitter: Vector2) -> bool:
    if not _rd or not _rd.uniform_set_is_valid(_meter_set): return false
    if not jitter.is_finite(): return _fail("meter_jitter")
    var now := Time.get_ticks_usec()
    var params := PackedByteArray()
    params.resize(24)
    params.encode_float(0, clampf(float(now - _last_us) * 0.000001, 0.0, 0.1))
    params.encode_u32(4, int(_last_us == 0))
    params.encode_float(8, jitter.x)
    params.encode_float(12, jitter.y)
    params.encode_u32(16, _ticket)
    params.encode_u32(20, 0)
    var list := _rd.compute_list_begin()
    if list == RenderingDevice.INVALID_ID: return false
    _rd.compute_list_bind_compute_pipeline(list, _meter_pipeline)
    _rd.compute_list_bind_uniform_set(list, _meter_set, 0)
    _rd.compute_list_set_push_constant(list, params, params.size())
    _rd.compute_list_dispatch(list, 1, 1, 1)
    _rd.compute_list_end()
    _last_us = now
    return true

# First draw of the caller's full-viewport list on the borrowed framebuffer.
# The caller checks frame freshness and rebinds its own pipeline for overlays.
func draw(list: int, jitter: Vector2, world_count := 0) -> void:
    if not _rd or list == RenderingDevice.INVALID_ID or not _rd.uniform_set_is_valid(_bindings):
        last_error = "draw_inputs"
        return
    _rd.draw_list_bind_render_pipeline(list, _pipeline)
    _rd.draw_list_bind_uniform_set(list, _bindings, 0)
    var offset := PackedFloat32Array([jitter.x, jitter.y, 0.0, 0.0,
            framebuffer_extent.x, framebuffer_extent.y, 0.0, 0.0]).to_byte_array()
    offset.encode_u32(24, _ticket)
    # Native presentation also needs the world/actor split. Only SR has
    # motion validity and an independent clean input bound for recovery.
    offset.encode_u32(8, _sr_world_count if _sr_world_count else world_count)
    offset.encode_u32(12, int(_raw) | (int(reconstructed) << 1) | (int(_sr_world_count > 0) << 2)
            | (int(opaque_sky) << 3))
    _rd.draw_list_set_push_constant(list, offset, offset.size())
    _rd.draw_list_draw(list, false, 1, 3)
    last_error = ""
