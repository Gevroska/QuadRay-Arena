# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# Standalone headless check. Synthetic handles never reach a RenderingDevice.
const Targets := preload("res://path_targets.gd")
const Fixtures := preload("res://reconstruction_images_check.gd")
const Camera := preload("res://path_camera.gd")
const QHD := Vector2i(2560, 1440)
const UHD := Vector2i(3840, 2160)

class Batch extends "res://reconstruction_images.gd":
    func collect(scene: Scene, motion: Motion, generation: int, frame: int, mode: int,
            target: Vector2i, exposure: RID, output: RID, clean_color: RID = RID(),
            input_extent: Vector2i = INPUT, negotiated := false) -> bool:
        textures = _select(scene, motion, generation, frame, mode, exposure, output, clean_color,
                input_extent)
        var ids := PackedInt64Array()
        for handle in textures: ids.append(handle.get_id())
        var formats := Fixtures._metadata(ids.size(), target, input_extent)
        manifest = _encode(mode, target, frame, generation, ids, formats, input_extent, negotiated)
        return not manifest.is_empty()

class Synthetic extends "res://path_targets.gd":
    var connected := true
    var lost: RID
    var fail_at := 0
    var alias_output := false
    var created := 0
    var freed: Array[RID] = []

    func _init() -> void:
        _images = Batch.new()

    func _device_current(_device: RenderingDevice) -> bool:
        return connected

    func _live(handle: RID) -> bool:
        return handle.is_valid() and handle != lost

    func _release(handle: RID) -> void:
        if _live(handle): freed.append(handle)

    func _create(fmt: RDTextureFormat, data: Array[PackedByteArray]) -> RID:
        created += 1
        if created == fail_at: return RID()
        if created == 1:
            if (fmt.width != 1 or fmt.height != 1 or fmt.format != RenderingDevice.DATA_FORMAT_R32_SFLOAT
                    or fmt.usage_bits != RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
                    or data.size() != 1 or data[0].size() != 4 or data[0].decode_float(0) != 1.0):
                return RID()
            return rid_from_int64(5)
        if (Vector2i(fmt.width, fmt.height) != _target or not data.is_empty()
                or fmt.format != RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT
                or fmt.usage_bits != (RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
                    | RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT)):
            return RID()
        return rid_from_int64(5 if alias_output else 6)

static func _empty(owner: Targets) -> bool:
    return owner.textures.is_empty() and owner.manifest.is_empty()

static func _allocation() -> bool:
    var real := Targets.new()
    if real.start(null, QHD) or real.last_error != "device": return false
    if real.prepare(null, null, 1, 1, 2, RID()) or not _empty(real): return false
    for bad in [Vector2i.ZERO, Vector2i(1280, 720), Vector2i(3840, 1440)]:
        if real.start(null, bad) or real.last_error != "target": return false
    for index in [1, 2, 3]:
        var owner := Synthetic.new()
        owner.fail_at = index
        owner.alias_output = index == 3
        if owner.start(null, QHD) or owner.last_error.is_empty() or not _empty(owner): return false
        owner.close()
        if owner.freed.size() != (0 if index == 1 else 1): return false
        if index != 1 and owner.freed[0].get_id() != 5: return false
    return true

static func _route(target: Vector2i, input_extent: Vector2i = Fixtures.HD, negotiated := false) -> bool:
    var owner := Synthetic.new()
    var scene := Fixtures.MockScene.new()
    scene._extent = input_extent
    var flow := Fixtures.MockMotion.new()
    var clean := rid_from_int64(1)
    flow.device_depth = rid_from_int64(2)
    flow.motion = rid_from_int64(3)
    flow.validity = rid_from_int64(4)
    scene.diffuse = rid_from_int64(7)
    scene.specular = rid_from_int64(8)
    scene.normals = rid_from_int64(9)
    scene.hit_distance = rid_from_int64(10)
    scene.radiance = rid_from_int64(11)
    if not owner.start(null, target, input_extent, negotiated): return false
    for mode in [1, 2]:
        var color := clean if mode == 1 else RID()
        if not owner.prepare(scene, flow, 7, 22, mode, color): return false
        var ids := owner.textures
        var data := owner.manifest
        if (ids.size() != (6 if mode == 1 else 10) or ids[4].get_id() != 5 or ids[5].get_id() != 6
                or data.decode_u32(4) != mode or data.decode_u32(24) != input_extent.x
                or data.decode_u32(28) != input_extent.y or data.decode_u32(32) != target.x
                or data.decode_u32(36) != target.y or not owner.last_error.is_empty()):
            return false
        ids.clear()
        data.clear()
        if owner.textures.is_empty() or owner.manifest.is_empty(): return false
        owner.clear()
        if not _empty(owner) or not owner.freed.is_empty(): return false
    for bad in [[7, 21, 1, clean], [6, 22, 1, clean], [7, 22, 0, clean], [7, 22, 2, clean],
            [7, 22, 1, RID()], [7, 22, 1, scene.diffuse], [7, 22, 1, rid_from_int64(6)]]:
        if not owner.prepare(scene, flow, 7, 22, 2, RID()): return false
        if owner.prepare(scene, flow, bad[0], bad[1], bad[2], bad[3]) or not _empty(owner):
            return false
    if not owner.prepare(scene, flow, 7, 22, 1, clean): return false
    scene._extent += Vector2i.ONE
    if not _empty(owner) or owner.last_error != "stale": return false
    if owner.prepare(scene, flow, 7, 22, 1, clean): return false
    scene._extent = input_extent
    if not owner.prepare(scene, flow, 7, 22, 1, clean): return false
    if owner.start(null, target) or not _empty(owner) or owner.created != 2: return false
    if not owner.prepare(scene, flow, 7, 22, 2, RID()): return false
    scene.normals = rid_from_int64(12)
    if not _empty(owner) or owner.last_error != "stale": return false
    if not owner.prepare(scene, flow, 7, 22, 1, clean): return false
    owner.lost = clean
    if not _empty(owner) or owner.last_error != "released": return false
    if not owner.prepare(scene, flow, 7, 22, 2, RID()): return false
    owner.connected = false
    if not _empty(owner) or owner.last_error != "device": return false
    if owner.prepare(scene, flow, 7, 22, 2, RID()): return false
    owner.close()
    if not owner.freed.is_empty(): return false
    owner = Synthetic.new()
    if not owner.start(null, target, input_extent, negotiated): return false
    if not owner.prepare(scene, flow, 7, 22, 1, clean): return false
    owner.close()
    owner.close()
    return _empty(owner) and owner.freed == [rid_from_int64(6), rid_from_int64(5)]

static func _negotiation() -> bool:
    var full := Vector2i(1920, 1080)
    var custom := Vector2i(1651, 929)
    var owner := Synthetic.new()
    if owner.start(null, full) or owner.start(null, QHD, custom): return false
    if owner.start(null, full, Vector2i(640, 359), true) or owner.created != 0: return false
    if Camera._period(Fixtures.HD, full) != 0 or Camera._period(Fixtures.HD, full, true) != 18:
        return false
    if Camera._period(full, full, true) != 8 or Camera._period(custom, full, true) != 11:
        return false
    if Camera._period(Vector2i(853, 480), QHD, true) != 72: return false
    if Camera._period(Vector2i(640, 359), full, true) != 0: return false
    return _route(full, full, true) and _route(full, custom, true) and _route(QHD, Vector2i(853, 480), true)

static func _resize() -> bool:
    var owner := Synthetic.new()
    var scene := Fixtures.MockScene.new()
    var flow := Fixtures.MockMotion.new()
    flow.device_depth = rid_from_int64(2)
    flow.motion = rid_from_int64(3)
    flow.validity = rid_from_int64(4)
    var clean := rid_from_int64(1)
    var large := Vector2i(1920, 1080)
    var seen: Array[Vector2i] = []
    var approve := func(size: Vector2i) -> bool:
        seen.append(size)
        return true
    if not owner.start(null, QHD, Fixtures.HD, true): return false
    if owner.resize_sr(null, Fixtures.HD, large, QHD, func(_size): return false): return false
    if owner.resize_sr(null, Fixtures.HD, large, UHD, approve): return false
    if owner.resize_sr(null, Fixtures.HD, QHD, QHD, approve): return false
    owner.connected = false
    if owner.resize_sr(null, Fixtures.HD, large, QHD, approve): return false
    owner.connected = true
    for size: Vector2i in [Fixtures.HD, large, Fixtures.HD]:
        if not owner.resize_sr(null, scene._extent, size, QHD, approve): return false
        scene._extent = size
        if not owner.prepare(scene, flow, 7, 22, 1, clean): return false
        if owner.resize_sr(null, size, large, QHD, approve): return false
        var data := owner.manifest
        if data.size() < 32 or Vector2i(data.decode_u32(24), data.decode_u32(28)) != size: return false
        if owner.textures.slice(4) != [rid_from_int64(5), rid_from_int64(6)]: return false
        owner.clear()
    owner.close()
    return seen == [large, Fixtures.HD] and owner.created == 2 and owner.freed.size() == 2

static func self_check() -> bool:
    return _allocation() and _resize() and _route(QHD) and _route(UHD) and _negotiation()

func _initialize() -> void:
    var ok := self_check()
    print("QR_PATH_TARGETS_OK" if ok else "QR_PATH_TARGETS_FAILED")
    quit(0 if ok else 2)
