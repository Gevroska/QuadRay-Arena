# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# Render thread only. The renderer owns the inputs. It retains this
# presenter until retirement. No reference back to the inputs survives a call.
const Images := preload("res://reconstruction_images.gd")
const Inputs := preload("res://raster_inputs.gd")
var _targets := preload("res://path_targets.gd").new()
var _provider: Variant
var _rd: RenderingDevice
var _owned: Array[RID] = []
var _pipeline: RID
var _shader: RID
var _sampler: RID
var _set: RID
var _word: RID
# Owned for the entire route. Resize invalidates the descriptor, never
# the monotonically increasing ticket or its borrowed GPU allocation.
var _completion: RID
var _ticket := 0
var _checked := 0
var _recorded := false
var _history := 0
var _epoch := 0
var _seq := 0
var submitted := 0

func install(inputs: Inputs, provider: Variant) -> void:
    inputs.presenter = self
    _provider = provider
    inputs.evaluate = evaluate
    inputs.present = draw
    inputs.retire = close
    inputs.accept_resize = _resize_sr

func _can_continue() -> bool:
    if _ticket == 0:
        return not _provider.has_method(&"previous_failed") or not _provider.previous_failed()
    if _ticket >= 0xffffffff: return false
    if _checked != _ticket:
        _checked = _ticket
        _recorded = _provider.recorded_deferred(_completion, _ticket)
    return _recorded

func previous_frame(previous: int) -> int:
    if _ticket and _can_continue() and _provider.has_method(&"accepted_prior"):
        var granted: Variant = _provider.call(&"accepted_prior", previous if previous == _seq else 0)
        if previous == _seq and granted is int and granted == previous: return previous
    return 0

func _own(handle: RID) -> RID:
    if handle.is_valid(): _owned.append(handle)
    return handle

func _unbind() -> void:
    if (is_instance_valid(_rd) and _rd == RenderingServer.get_rendering_device()
            and _set.is_valid() and _rd.uniform_set_is_valid(_set)):
        _rd.free_rid(_set)
    _set = RID()
    _word = RID()

# This is the final step of staging. Only the live provider can authorize
# its current quality's bounds. A completion word may survive a size change
# but its old uniform set still samples the previous guides.
func _resize_sr(inputs: Inputs, size: Vector2i) -> bool:
    if (inputs.presenter != self or _epoch != inputs.epoch or _seq != inputs.seq
            or not _provider or not _provider.has_method("resize_sr") or not _can_continue()
            or not _targets.resize_sr(_rd, inputs.input_size, size, inputs.output_size, _provider.resize_sr)):
        return false
    _unbind()
    return true

func close() -> void:
    if _provider: _provider.retire()
    _provider = null
    _completion = RID()
    _unbind()
    if is_instance_valid(_rd) and _rd == RenderingServer.get_rendering_device():
        _owned.reverse()
        for handle: RID in _owned: _rd.free_rid(handle)
    _owned.clear()
    _targets.close()
    _rd = null

func _start(inputs: Inputs) -> bool:
    _rd = RenderingServer.get_rendering_device()
    if not _rd or not _provider or not inputs.destination.is_valid(): return false
    if not _provider.has_method(&"deferred_contract") or _provider.deferred_contract() != 1:
        return false
    _completion = _own(_rd.storage_buffer_create(4, PackedInt32Array([0]).to_byte_array()))
    if not _completion.is_valid(): return false
    var source := RDShaderSource.new()
    source.source_vertex = FileAccess.get_file_as_string("res://path_present.vert")
    source.source_fragment = FileAccess.get_file_as_string("res://raster_present.frag")
    var code := _rd.shader_compile_spirv_from_source(source, false)
    if not code or not code.compile_error_vertex.is_empty() or not code.compile_error_fragment.is_empty():
        return false
    _shader = _own(_rd.shader_create_from_spirv(code))
    if not _shader.is_valid(): return false
    var raster := RDPipelineRasterizationState.new()
    raster.cull_mode = RenderingDevice.POLYGON_CULL_DISABLED
    var z := RDPipelineDepthStencilState.new()
    z.enable_depth_test = true
    z.enable_depth_write = true
    z.depth_compare_operator = RenderingDevice.COMPARE_OP_ALWAYS
    var blend := RDPipelineColorBlendState.new()
    blend.attachments = [RDPipelineColorBlendStateAttachment.new(), RDPipelineColorBlendStateAttachment.new()]
    _pipeline = _own(_rd.render_pipeline_create(_shader, _rd.framebuffer_get_format(inputs.destination),
            RenderingDevice.INVALID_ID, RenderingDevice.RENDER_PRIMITIVE_TRIANGLES, raster,
            RDPipelineMultisampleState.new(), z, blend))
    _sampler = _own(_rd.sampler_create(RDSamplerState.new()))
    return (_pipeline.is_valid() and _sampler.is_valid()
            and _targets.start(_rd, inputs.output_size, inputs.input_size, true)
            and _provider.configure(_rd, inputs.input_size, inputs.output_size) == Images.SR)

func _bind(inputs: Inputs, word: RID) -> bool:
    if not word.is_valid(): return false
    if _set.is_valid() and _rd.uniform_set_is_valid(_set):
        if word == _word: return true
        _rd.free_rid(_set)
    var uniforms: Array[RDUniform] = []
    for rid: RID in [_targets._output, inputs.clean, inputs.device_depth, inputs.fallback_mask, word]:
        var u := RDUniform.new()
        u.binding = uniforms.size()
        if u.binding == 4:
            u.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
        else:
            u.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
            u.add_id(_sampler)
        u.add_id(rid)
        uniforms.append(u)
    _set = _rd.uniform_set_create(uniforms, _shader, 0)
    _word = word
    return _set.is_valid()

func evaluate(inputs: Inputs) -> bool:
    if not inputs.is_current(inputs.epoch, inputs.seq): return false
    if not _rd and not _start(inputs): return false
    if _rd != RenderingServer.get_rendering_device() or not _can_continue(): return false
    var textures: Array[RID] = [inputs.clean, inputs.device_depth, inputs.motion,
            inputs.validity, _targets._exposure, _targets._output]
    var ids := PackedInt64Array()
    var formats: Array[RDTextureFormat] = []
    for handle: RID in textures:
        if not handle.is_valid() or not _rd.texture_is_valid(handle) or _rd.texture_is_shared(handle):
            return false
        ids.append(handle.get_id())
        formats.append(_rd.texture_get_format(handle))
    var manifest := Images._encode(Images.SR, inputs.output_size, inputs.seq, inputs.epoch,
            ids, formats, inputs.input_size, true)
    var params: PackedByteArray = inputs.camera.params
    if manifest.is_empty() or params.size() != 160 or params.decode_u64(152) != inputs.seq:
        return false
    if inputs.camera.reset: _history += 1
    var expected := _ticket + 1
    if _provider.has_method(&"sources"): _provider.call(&"sources", textures.duplicate())
    var result: Variant = _provider.enqueue_deferred(manifest, textures, params.duplicate(),
            inputs.view.duplicate(), inputs.planes, _history, _completion, expected)
    if (not result or result.color != _targets._output or result.history != _history
            or result.seq != inputs.seq or result.epoch != inputs.epoch
            or result.completion_word != _completion or result.completion_ticket != expected
            or not _bind(inputs, _completion)):
        return false
    _ticket = expected
    _seq = inputs.seq
    _epoch = inputs.epoch
    return true

func draw(list: int, inputs: Inputs) -> bool:
    if (not inputs.is_current(_epoch, _seq) or list == RenderingDevice.INVALID_ID
            or not _rd.uniform_set_is_valid(_set)): return false
    var j: Vector2 = inputs.camera.jitter
    var pc := PackedFloat32Array([j.x, j.y, 0.0, 0.0]).to_byte_array()
    pc.encode_u32(8, _ticket)
    _rd.draw_list_bind_render_pipeline(list, _pipeline)
    _rd.draw_list_bind_uniform_set(list, _set, 0)
    _rd.draw_list_set_push_constant(list, pc, pc.size())
    _rd.draw_list_draw(list, false, 1, 3)
    submitted += 1
    return true
