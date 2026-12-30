# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# Main RenderingDevice render thread only, after both passes and before reuse.
# The caller supplies this frame's linear HDR resolve for SR, exposure and a
# writable output. It owns synchronization and keeps all owners alive through
# GPU completion. This adapter only borrows RIDs and describes them to dlss.hpp.
const Scene := preload("res://path_scene.gd")
const Motion := preload("res://motion_pass.gd")
const SR := 1
const RR := 2
const INPUT := Vector2i(1280, 720)
const TARGETS := [Vector2i(2560, 1440), Vector2i(3840, 2160)]
const HEADER := 40
const ENTRY := 24
const MAGIC := 0x51524901

# Slot order and wire values match qr::dlss::Images and Format. Both passes
# use projected device depth from Motion, never Scene's linear hit depth.
enum Format { RGBA16F = 1, RG16F = 2, R8 = 3, DEVICE_R32F = 5, R32F = 7 }
const SLOTS := [Format.RGBA16F, Format.DEVICE_R32F, Format.RG16F, Format.R8,
        Format.R32F, Format.RGBA16F, Format.RGBA16F, Format.RGBA16F, Format.RGBA16F, Format.R32F]
const DEVICE_FORMAT := {
    Format.RGBA16F: RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT,
    Format.RG16F: RenderingDevice.DATA_FORMAT_R16G16_SFLOAT,
    Format.R8: RenderingDevice.DATA_FORMAT_R8_UNORM,
    Format.DEVICE_R32F: RenderingDevice.DATA_FORMAT_R32_SFLOAT,
    Format.R32F: RenderingDevice.DATA_FORMAT_R32_SFLOAT,
}

var textures: Array[RID] = []
var manifest := PackedByteArray()

# Only an extent-aware provider may negotiate a different pair. These bounds
# do not replace the provider's feature-specific runtime limits.
static func valid_extents(input_extent: Vector2i, target: Vector2i, negotiated := false) -> bool:
    if not negotiated: return input_extent == INPUT and target in TARGETS
    if (target.x < 960 or target.x > 3840 or target.y < 540 or target.y > 2160
            or 9 * target.x != 16 * target.y):
        return false
    if (input_extent.x < roundi(target.x / 3.0) or input_extent.y < roundi(target.y / 3.0)
            or input_extent.x > target.x or input_extent.y > target.y):
        return false
    # One common scale rounded independently to the nearest pixel on each
    # axis allows a cross-product error of at most (9 + 16) / 2.
    return absi(9 * input_extent.x - 16 * input_extent.y) <= 12

static func _select(scene: Scene, motion: Motion, generation: int, frame: int,
        mode: int, exposure: RID, output: RID, clean_color: RID,
        input_extent: Vector2i = INPUT) -> Array[RID]:
    if (not scene or not motion or scene.extent() != input_extent
            or not motion.is_current(scene, generation, frame)):
        return []
    # Split lighting is still noisy. Keep every trace attachment intact
    # for the independent fallback, including at a 1:1 reconstruction size.
    var trace_hdr: Array[RID] = [scene.radiance, scene.diffuse, scene.specular, scene.normals,
            scene.diffuse_light, scene.specular_light, scene.emission_light]
    if not output.is_valid() or output in trace_hdr: return []
    if mode == SR:
        if not clean_color.is_valid() or clean_color in trace_hdr:
            return []
    elif mode != RR or clean_color.is_valid() or scene.mirror_guide_skipped:
        return []
    var selected: Array[RID] = [scene.radiance if mode == RR else clean_color,
            motion.device_depth, motion.motion, motion.validity, exposure, output]
    if mode == RR:
        selected.append_array([scene.diffuse, scene.specular, scene.normals, scene.hit_distance])
    return selected

static func _encode(mode: int, target: Vector2i, frame: int, generation: int,
        ids: PackedInt64Array, formats: Array[RDTextureFormat],
        input_extent: Vector2i = INPUT, negotiated := false) -> PackedByteArray:
    if (mode not in [SR, RR] or not valid_extents(input_extent, target, negotiated)
            or frame <= 0 or generation <= 0
            or ids.size() != (10 if mode == RR else 6) or formats.size() != ids.size()):
        return PackedByteArray()
    var data := PackedByteArray()
    data.resize(HEADER + ENTRY * ids.size())
    data.encode_u32(0, MAGIC)
    data.encode_u32(4, mode)
    data.encode_u64(8, frame)
    data.encode_u64(16, generation)
    data.encode_u32(24, input_extent.x)
    data.encode_u32(28, input_extent.y)
    data.encode_u32(32, target.x)
    data.encode_u32(36, target.y)
    for i in ids.size():
        var fmt := formats[i]
        var extent := Vector2i.ONE if i == 4 else (target if i == 5 else input_extent)
        var usage := (RenderingDevice.TEXTURE_USAGE_STORAGE_BIT if i == 5
                else RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT)
        # Preserve all 64 opaque ID bits. Only zero denotes an empty RID.
        if (ids[i] == 0 or ids.find(ids[i]) != i or not fmt
                or fmt.format != DEVICE_FORMAT[SLOTS[i]] or (fmt.usage_bits & usage) == 0
                or fmt.texture_type != RenderingDevice.TEXTURE_TYPE_2D
                or fmt.samples != RenderingDevice.TEXTURE_SAMPLES_1
                or fmt.depth != 1 or fmt.array_layers != 1 or fmt.mipmaps != 1
                or Vector2i(fmt.width, fmt.height) != extent):
            return PackedByteArray()
        var pos := HEADER + ENTRY * i
        data.encode_u64(pos, ids[i])
        data.encode_u32(pos + 8, extent.x)
        data.encode_u32(pos + 12, extent.y)
        data.encode_u32(pos + 16, SLOTS[i])
        data.encode_u32(pos + 20, 0)
    return data

# A failed attempt invalidates both fields. Consume success synchronously
# before the next dispatch, close or collect. No provider evaluation here.
func collect(scene: Scene, motion: Motion, generation: int, frame: int, mode: int,
        target: Vector2i, exposure: RID, output: RID, clean_color: RID = RID(),
        input_extent: Vector2i = INPUT, negotiated := false) -> bool:
    textures.clear()
    manifest.clear()
    if not valid_extents(input_extent, target, negotiated): return false
    var selected := _select(scene, motion, generation, frame, mode, exposure, output, clean_color,
            input_extent)
    if selected.is_empty(): return false
    var rd := RenderingServer.get_rendering_device()
    if not rd: return false
    var ids := PackedInt64Array()
    var formats: Array[RDTextureFormat] = []
    for handle in selected:
        # Distinct RIDs alone do not rule out shared views of one allocation.
        if not handle.is_valid() or not rd.texture_is_valid(handle) or rd.texture_is_shared(handle):
            return false
        ids.append(handle.get_id())
        formats.append(rd.texture_get_format(handle))
    manifest = _encode(mode, target, frame, generation, ids, formats, input_extent, negotiated)
    if manifest.is_empty(): return false
    textures = selected
    return true
