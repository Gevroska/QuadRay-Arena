# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# Main render thread, outside active lists. The caller synchronizes GPU use,
# clears bindings before reusing inputs and closes before device replacement.
# Only exposure and output are owned here. A prepared output is unwritten
# until the caller successfully evaluates a provider for this frame.
const Images := preload("res://reconstruction_images.gd")
const Scene := preload("res://path_scene.gd")
const Motion := preload("res://motion_pass.gd")
const SAMPLE := RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
const WRITE := RenderingDevice.TEXTURE_USAGE_STORAGE_BIT

var last_error: String = ""
var manifest: PackedByteArray:
    get:
        if _current(): return _images.manifest.duplicate()
        return PackedByteArray()
var textures: Array[RID]:
    get:
        if _current(): return _images.textures.duplicate()
        return []

var _images := Images.new()
var _rd: RenderingDevice
var _target := Vector2i.ZERO
var _input_extent := Images.INPUT
var _negotiated := false
var _exposure: RID
var _output: RID
var _scene: Scene
var _motion: Motion
var _generation := 0
var _frame := 0
var _mode := 0
var _clean: RID

# Between SR submissions only. The output and exposure remain live.
# A declined resize keeps the old manifest dimensions usable.
func resize_sr(rd: RenderingDevice, source: Vector2i, next: Vector2i,
        target: Vector2i, accept: Callable) -> bool:
    if (not _negotiated or _rd != rd or not _device_current(rd)
            or _target != target or _input_extent != source or source == target or next == target
            or not Images.valid_extents(next, target, true) or not accept.is_valid()
            or _scene != null or _mode or not _images.textures.is_empty() or not _images.manifest.is_empty()
            or not _live(_output) or not _live(_exposure)): return false
    if next == source: return true
    var approved: Variant = accept.call(next)
    if not approved is bool or not approved: return false
    _input_extent = next
    return true

func clear() -> void:
    _images.manifest.clear()
    _images.textures.clear()
    _scene = null
    _motion = null
    _generation = 0
    _frame = 0
    _mode = 0
    _clean = RID()

func _fail(reason: String) -> bool:
    clear()
    last_error = reason
    return false

func _device_current(rd: RenderingDevice) -> bool:
    return is_instance_valid(rd) and rd == RenderingServer.get_rendering_device()

func _live(handle: RID) -> bool:
    return handle.is_valid() and _rd.texture_is_valid(handle)

func _release(handle: RID) -> void:
    if _live(handle): _rd.free_rid(handle)

func close() -> void:
    clear()
    # Never submit stale RIDs to a replacement device.
    if _target != Vector2i.ZERO and _device_current(_rd):
        _release(_output)
        if _exposure != _output: _release(_exposure)
    _output = RID()
    _exposure = RID()
    _target = Vector2i.ZERO
    _input_extent = Images.INPUT
    _negotiated = false
    _rd = null

func _create(fmt: RDTextureFormat, data: Array[PackedByteArray]) -> RID:
    if not _rd.texture_is_format_supported_for_usage(fmt.format, fmt.usage_bits):
        return RID()
    return _rd.texture_create(fmt, RDTextureView.new(), data)

# The caller confirms provider negotiation for this exact pair before start.
# Only resize_sr can change the input in place. Drain and close for other changes.
func start(rd: RenderingDevice, target: Vector2i, input_extent: Vector2i = Images.INPUT,
        negotiated := false) -> bool:
    if _target != Vector2i.ZERO: return _fail("already_started")
    if not Images.valid_extents(input_extent, target, negotiated): return _fail("target")
    if not _device_current(rd): return _fail("device")
    _rd = rd
    _target = target
    _input_extent = input_extent
    _negotiated = negotiated
    var scalar := RDTextureFormat.new()
    scalar.format = RenderingDevice.DATA_FORMAT_R32_SFLOAT
    scalar.width = 1
    scalar.height = 1
    scalar.usage_bits = SAMPLE
    _exposure = _create(scalar, [PackedFloat32Array([1.0]).to_byte_array()])
    if not _live(_exposure):
        close()
        return _fail("exposure")
    var hdr := RDTextureFormat.new()
    hdr.format = RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT
    hdr.width = target.x
    hdr.height = target.y
    hdr.usage_bits = SAMPLE | WRITE
    _output = _create(hdr, [])
    if _output == _exposure or not _live(_output):
        close()
        return _fail("output")
    last_error = ""
    return true

# SR requires the current successful resolve's color. RR takes RID() instead.
# The caller vouches for the resolve's provenance, which a RID cannot encode.
func prepare(scene: Scene, motion: Motion, generation: int, frame: int,
        mode: int, clean_color: RID) -> bool:
    clear()
    if _target == Vector2i.ZERO or not _device_current(_rd): return _fail("device")
    if not _images.collect(scene, motion, generation, frame, mode, _target,
            _exposure, _output, clean_color, _input_extent, _negotiated):
        return _fail("inputs")
    _scene = scene
    _motion = motion
    _generation = generation
    _frame = frame
    _mode = mode
    _clean = clean_color
    last_error = ""
    return true

# A copied binding list is borrowed only until the next input change, clear,
# prepare or close. Recheck owners before lending either half of the pair.
func _current() -> bool:
    if _images.manifest.is_empty(): return false
    if not _device_current(_rd): return _fail("device")
    if Images._select(_scene, _motion, _generation, _frame, _mode,
            _exposure, _output, _clean, _input_extent) != _images.textures:
        return _fail("stale")
    for handle in _images.textures:
        if not _live(handle): return _fail("released")
    return true
