# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# Diagnostic only. One offscreen sample per connected world generation.
# The main thread borrows the transport, then hands immutable copies to
# the render thread. No callback into the game or change to its clock.
const Atlas := preload("res://world_atlas.gd")
const Scene := preload("res://path_scene.gd")
const SIZE := Vector2i(160, 90)
var submitted := 0

static func _fetch(id: int) -> Variant:
    return ClassDB.class_call_static("ArenaTransport", "receive", PackedByteArray(), id)

func submit(frame: PackedByteArray, pos: int) -> void:
    var epoch := frame.decode_u32(56)
    if epoch <= submitted or frame.decode_u32(60) != 0x51520402: return
    var count := frame.decode_s32(pos+56)
    if count < 0 or count > 36864 or count % 3 != 0: return
    var tail := pos + 64 + count * 12
    if tail == frame.size(): return
    # Acquire even on a rejected actor extension. The transport acknowledges
    # the static generation so the producer can retire all capture work.
    var data: Variant = _fetch(-epoch)
    if data == null: return
    submitted = epoch
    if not valid_frame(frame, tail, epoch):
        print("QR_WORLD_FAIL frame")
        return
    var counts := frame.decode_u32(tail+24)
    var num_lights := light_count(counts)
    var first_actor := tail + 48 + num_lights * 32
    var lights := frame.slice(tail+48, first_actor)
    var actors := frame.slice(first_actor, first_actor + frame.decode_u32(tail + 32))
    var pack := Atlas.new()
    if not data is PackedByteArray or not pack.build_pair(data, actors, epoch, _fetch):
        print("QR_WORLD_FAIL packet ", pack.last_error)
        return
    var planes := Vector2(frame.decode_float(tail+16), frame.decode_float(tail+20))
    var stats := "generation=%d triangles=%d surfaces=%d omitted=%d approximate=%d" % [
            epoch, data.decode_u32(12), data.decode_u32(20), data.decode_u32(24), data.decode_u32(28)]
    stats += " moving=%d lights=%d skipped=%d actor_omitted=%d actor_approximate=%d" % [
            pack.actors.size() / 120, num_lights, frame.decode_u32(tail+12),
            frame.decode_u32(tail+36), frame.decode_u32(tail+40)]
    RenderingServer.call_on_render_thread(_probe.bind(pack, epoch, frame.decode_u32(52),
            frame.slice(pos, pos+56), planes, lights, stats, frame.decode_u32(tail+8), counts & 0xffff))

# Only call after validating the actor header. v3 sends the static records
# immediately after all dynamic lights. Only dynamic lights have a mask.
static func light_count(counts: int) -> int:
    return (counts & 0xffff) + (counts >> 16)

# Spot v1 uses bit 4 only on versions carrying static lights. Preserve the
# original version numbers and layouts when no targeted light survived.
const SPOTS := 0x10

static func valid_version(version: int) -> bool:
    return ((version >= 0x51524601 and version <= 0x51524606)
            or (version >= 0x51524613 and version <= 0x51524616))

static func has_sun(version: int) -> bool:
    return (version & ~SPOTS) in [0x51524604, 0x51524606]

static func valid_lamp_count(version: int, count: int) -> bool:
    if version < 0x51524603: return count == 0
    var sun := has_sun(version)
    if (version & SPOTS) and count <= int(sun): return false
    return (count > 0 or version == 0x51524605) and count <= 4064 + int(sun)

static func valid_frame(frame: PackedByteArray, tail: int, epoch: int) -> bool:
    if tail < 0 or tail + 48 > frame.size() or epoch <= 0: return false
    var version := frame.decode_u32(tail)
    var continuity := frame.decode_u32(tail+44)
    # The reserved zero in v1 is also the unknown view identity in v2.
    if version == 0x51524601:
        if continuity != 0: return false
    elif not valid_version(version) or continuity > 0x7fffffff:
        return false
    # The producer reserves this tag for a failed snapshot only.
    if (frame.decode_u32(tail+36) & 0xffff0000) == 0x51520000: return false
    var counts := frame.decode_u32(tail+24)
    var moving := counts & 0xffff
    var lamps := counts >> 16
    var sun := has_sun(version)
    if not valid_lamp_count(version, lamps): return false
    var size := frame.decode_u32(tail+32)
    var end := tail + 48 + light_count(counts) * 32
    if (frame.decode_u32(tail+4) != epoch or moving > 32
            or (frame.decode_u32(tail+28) >> moving) != 0
            or end + size > frame.size()): return false
    var extra := end + size
    if (version & ~SPOTS) >= 0x51524605:
        # A v5/6 trailer follows a compact actor packet. Check its envelope
        # before fetching the world. The camera checks each range against
        # validated, rebased geometry before authorizing correspondence.
        if (size < Atlas.PREFIX + 120 or frame.decode_u32(end + 4) != Atlas.ACTOR_VERSION
                or extra + 16 > frame.size() or frame.decode_u32(extra) not in [0x51525001, 0x51525002]):
            return false
        var entries := frame.decode_u32(extra + 12)
        if entries < 1 or entries > 255 or extra + 16 + 12 * entries != frame.size(): return false
    elif extra != frame.size(): return false
    # The scene checks numeric fields. Enforce the packet-specific order
    # here, including dynamic-only mask ownership and a single terminal sun.
    if sun and frame.decode_u32(end-4) != 1: return false
    var spots := false
    var start := tail + 48
    for p in range(start, end - 32 * int(sun), 32):
        var tag := frame.decode_u32(p + 28)
        if not tag: continue
        if p < start + moving * 32 or not Scene._spot_tag(tag): return false
        spots = true
    return spots == bool(version & SPOTS)

# Insert the diagnostic point after the local records, never after the sun.
# Keep the original packet immutable and prefer real sources at full capacity.
static func with_eye_light(camera: PackedByteArray, lights: PackedByteArray) -> PackedByteArray:
    var end := lights.size() - Scene._sun_count(lights) * Scene.LIGHT_BYTES
    if end >= Scene.MAX_LIGHTS * Scene.LIGHT_BYTES: return lights
    var result := lights.slice(0, end)
    result.append_array(camera.slice(0, 12))
    result.append_array(PackedFloat32Array([0, 32768, 32768, 32768, 0]).to_byte_array())
    if end < lights.size(): result.append_array(lights.slice(end))
    return result

static func _probe(pack: Atlas, epoch: int, sequence: int, camera: PackedByteArray,
        planes: Vector2, lights: PackedByteArray, stats: String, time_ms: int, dynamic_count: int) -> void:
    var rd := RenderingServer.get_rendering_device()
    if not Scene.supported(rd):
        print("QR_WORLD_FAIL unsupported")
        return
    var fmt := RDTextureFormat.new()
    fmt.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
    fmt.width = pack.atlas.get_width()
    fmt.height = pack.atlas.get_height()
    fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
    var image := rd.texture_create(fmt, RDTextureView.new(), [pack.atlas.get_data()])
    if not image.is_valid():
        print("QR_WORLD_FAIL texture")
        return
    var scene := Scene.new()
    var result := ""
    if scene.start(epoch, SIZE, pack.world, pack.actors.size() / 120, pack.materials, image, pack.uv):
        # A controlled point source at the eye exposes geometry even in
        # closed rooms. It is not intended to represent arena lighting.
        var exposed := with_eye_light(camera, lights)
        if scene.cast_frame(epoch, sequence, camera, pack.actors, exposed,
                Vector3(0.1, 0.1, 0.1), Vector2.ZERO, planes, time_ms,
                exposed.size() > lights.size(), dynamic_count, true):
            result = _read(rd, scene, planes)
    scene.close()
    rd.free_rid(image)
    if result.is_empty() or not scene.last_error.is_empty():
        print("QR_WORLD_FAIL cast ", scene.last_error)
    else:
        print("QR_WORLD_CAST ", stats, " ", result)

static func _read(rd: RenderingDevice, scene: Scene, planes: Vector2) -> String:
    var z := rd.texture_get_data(scene.depth, 0)
    var hdr := rd.texture_get_data(scene.radiance, 0)
    var pixels := SIZE.x * SIZE.y
    if z.size() != pixels * 4 or hdr.size() != pixels * 8: return ""
    var hits := 0
    var lit := 0
    for i in pixels:
        var depth := z.decode_float(i * 4)
        if not is_finite(depth) or depth < 0.0: return ""
        var energy := 0.0
        for c in 3:
            var sample := hdr.decode_half(i * 8 + c * 2)
            if not is_finite(sample) or sample < 0.0: return ""
            energy += sample
        if depth == 0.0: continue
        if depth < planes.x - 0.01 or depth > planes.y + 0.01: return ""
        hits += 1
        if energy > 0.0001: lit += 1
    if hits < 100 or lit < 100: return ""
    return "hits=%d lit=%d" % [hits, lit]
