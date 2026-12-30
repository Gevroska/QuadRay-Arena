# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# Standalone headless contract check. Synthetic IDs never reach a device.
const Images := preload("res://reconstruction_images.gd")
const HD := Vector2i(1280, 720)
const QHD := Vector2i(2560, 1440)
const UHD := Vector2i(3840, 2160)
const WIRE := [1, 5, 2, 3, 7, 1, 1, 1, 1, 7]
const HDR := RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT
const SCALAR := RenderingDevice.DATA_FORMAT_R32_SFLOAT
const FORMATS := [HDR, SCALAR, RenderingDevice.DATA_FORMAT_R16G16_SFLOAT,
        RenderingDevice.DATA_FORMAT_R8_UNORM, SCALAR, HDR, HDR, HDR, HDR, SCALAR]

class MockScene extends "res://path_scene.gd":
    func _init() -> void:
        _extent = Vector2i(1280, 720)

class MockMotion extends "res://motion_pass.gd":
    func is_current(_scene: Scene, generation: int, frame: int) -> bool:
        return generation == 7 and frame == 22

static func _selection() -> bool:
    var scene := MockScene.new()
    var flow := MockMotion.new()
    var clean := rid_from_int64(1)
    flow.device_depth = rid_from_int64(2)
    flow.motion = rid_from_int64(3)
    flow.validity = rid_from_int64(4)
    var exposure := rid_from_int64(5)
    var output := rid_from_int64(6)
    scene.diffuse = rid_from_int64(7)
    scene.specular = rid_from_int64(8)
    scene.normals = rid_from_int64(9)
    scene.hit_distance = rid_from_int64(10)
    scene.radiance = rid_from_int64(11)
    scene.depth = rid_from_int64(12)
    scene.diffuse_light = rid_from_int64(13)
    scene.specular_light = rid_from_int64(14)
    scene.emission_light = rid_from_int64(15)
    var sr := Images._select(scene, flow, 7, 22, 1, exposure, output, clean)
    var rr := Images._select(scene, flow, 7, 22, 2, exposure, output, RID())
    if sr.size() != 6 or rr.size() != 10 or rr[0] != scene.radiance: return false
    scene.mirror_guide_skipped = true
    if (not Images._select(scene, flow, 7, 22, 2, exposure, output, RID()).is_empty()
            or Images._select(scene, flow, 7, 22, 1, exposure, output, clean) != sr):
        return false
    scene.mirror_guide_skipped = false
    for i in 6:
        if sr[i].get_id() != i + 1: return false
    for i in range(1, 10):
        if rr[i].get_id() != i + 1: return false
    for wrong: RID in [RID(), scene.radiance, scene.diffuse, scene.specular, scene.normals,
            scene.diffuse_light, scene.specular_light, scene.emission_light]:
        if (not Images._select(scene, flow, 7, 22, 1, exposure, output, wrong).is_empty()
                or not Images._select(scene, flow, 7, 22, 1, exposure, wrong, clean).is_empty()
                or not Images._select(scene, flow, 7, 22, 2, exposure, wrong, RID()).is_empty()):
            return false
    scene.diffuse_light = RID()
    scene.specular_light = RID()
    scene.emission_light = RID()
    if (Images._select(scene, flow, 7, 22, 1, exposure, output, clean) != sr
            or Images._select(scene, flow, 7, 22, 2, exposure, output, RID()) != rr):
        return false
    var batch := Images.new()
    batch.textures = sr
    batch.manifest = fixture(1, QHD)
    return (Images._select(scene, flow, 7, 22, 2, exposure, output, clean).is_empty()
            and Images._select(scene, flow, 6, 22, 2, exposure, output, RID()).is_empty()
            and not batch.collect(scene, flow, 7, 21, 1, QHD, exposure, output, clean)
            and batch.textures.is_empty() and batch.manifest.is_empty())

static func _extent(slot: int, target: Vector2i, input_extent: Vector2i = HD) -> Vector2i:
    if slot == 4: return Vector2i.ONE
    if slot == 5: return target
    return input_extent

static func _metadata(count: int, target: Vector2i, input_extent: Vector2i = HD) -> Array[RDTextureFormat]:
    var result: Array[RDTextureFormat] = []
    for i in count:
        var fmt := RDTextureFormat.new()
        var size := _extent(i, target, input_extent)
        fmt.width = size.x
        fmt.height = size.y
        fmt.format = FORMATS[i]
        fmt.usage_bits = (RenderingDevice.TEXTURE_USAGE_STORAGE_BIT if i == 5
                else RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT)
        result.append(fmt)
    return result

static func _ids(count: int) -> PackedInt64Array:
    var ids := PackedInt64Array()
    for i in count: ids.append(0x100000001 + i)
    return ids

# For optional native decoder tests. The synthetic resources have no GPU backing.
static func fixture(mode: int, target: Vector2i, frame: int = 1, generation: int = 1) -> PackedByteArray:
    var count := 10 if mode == 2 else 6
    return Images._encode(mode, target, frame, generation, _ids(count), _metadata(count, target))

static func _matches(mode: int, target: Vector2i, input_extent: Vector2i = HD, negotiated := false) -> bool:
    var count := 10 if mode == 2 else 6
    var formats := _metadata(count, target, input_extent)
    var data := Images._encode(mode, target, 0x123456782, 0x200000003, _ids(count), formats,
            input_extent, negotiated)
    if (data.size() != 40 + count * 24 or data.decode_u32(0) != 0x51524901
            or data.decode_u32(4) != mode or data.decode_u64(8) != 0x123456782
            or data.decode_u64(16) != 0x200000003 or data.decode_u32(24) != input_extent.x
            or data.decode_u32(28) != input_extent.y or data.decode_u32(32) != target.x
            or data.decode_u32(36) != target.y):
        return false
    for i in count:
        var pos := 40 + 24 * i
        var size := _extent(i, target, input_extent)
        if (data.decode_u64(pos) != 0x100000001 + i or data.decode_u32(pos + 8) != size.x
                or data.decode_u32(pos + 12) != size.y or data.decode_u32(pos + 16) != WIRE[i]
                or data.decode_u32(pos + 20) != 0):
            return false
    return true

static func _negotiation() -> bool:
    var low := Vector2i(960, 540)
    var full := Vector2i(1920, 1080)
    for pair: Array in [[Vector2i(320, 180), low], [Vector2i(427, 240), HD],
            [Vector2i(853, 480), QHD], [Vector2i(854, 480), QHD],
            [Vector2i(870, 490), QHD], [Vector2i(871, 490), QHD],
            [HD, full], [Vector2i(1651, 929), full],
            [low, low], [UHD, UHD]]:
        var source: Vector2i = pair[0]
        var target: Vector2i = pair[1]
        for mode in [1, 2]:
            var count := 10 if mode == 2 else 6
            var formats := _metadata(count, target, source)
            if not Images._encode(mode, target, 1, 1, _ids(count), formats, source).is_empty():
                return false
            if not _matches(mode, target, source, true): return false
            formats[-1].width += 1
            if not Images._encode(mode, target, 1, 1, _ids(count), formats, source, true).is_empty():
                return false
    for pair: Array in [[Vector2i(319, 180), low], [Vector2i(426, 240), HD],
            [Vector2i(1280, 719), UHD], [Vector2i(1281, 720), HD], [Vector2i.ZERO, full],
            [HD, Vector2i(1919, 1080)], [HD, Vector2i(1920, 1081)],
            [Vector2i(640, 360), Vector2i(944, 531)], [UHD, Vector2i(3856, 2169)]]:
        if Images.valid_extents(pair[0], pair[1], true): return false
    return true

static func _rejects() -> bool:
    if (not fixture(1, HD).is_empty() or not fixture(2, Vector2i(3840, 1440)).is_empty()
            or not fixture(0, QHD).is_empty() or not fixture(3, QHD).is_empty()
            or not fixture(1, QHD, 0, 1).is_empty() or not fixture(2, UHD, 4, -1).is_empty()):
        return false
    var formats := _metadata(10, UHD)
    var ids := _ids(10)
    if not Images._encode(1, UHD, 1, 1, ids, formats).is_empty(): return false
    for i in 10:
        var bad := ids.duplicate()
        bad[i] = 0
        if not Images._encode(2, UHD, 1, 1, bad, formats).is_empty(): return false
        bad[i] = ids[(i + 1) % 10]
        if not Images._encode(2, UHD, 1, 1, bad, formats).is_empty(): return false
        for field in ["width", "format", "usage_bits", "array_layers", "mipmaps", "samples"]:
            var broken := _metadata(10, UHD)
            broken[i].set(field, 0 if field in ["format", "usage_bits"] else 2)
            if not Images._encode(2, UHD, 1, 1, ids, broken).is_empty(): return false
    formats.pop_back()
    return Images._encode(2, UHD, 1, 1, ids, formats).is_empty()

static func self_check() -> bool:
    var ok := _selection() and _rejects() and _negotiation()
    for mode in [1, 2]:
        for target in [QHD, UHD]:
            ok = _matches(mode, target) and ok
    return ok

func _initialize() -> void:
    var ok := self_check()
    print("QR_RECONSTRUCTION_IMAGES_OK" if ok else "QR_RECONSTRUCTION_IMAGES_FAILED")
    quit(0 if ok else 2)
