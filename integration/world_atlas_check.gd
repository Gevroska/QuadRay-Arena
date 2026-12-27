# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# Standalone CPU check. Copy the four scripts listed in docs/scene.md.
const Probe := preload("res://world_trace.gd")
const Atlas := preload("res://world_atlas.gd")
const PREFIX := 32 + 8192 * 16
var result := Atlas.new()
var calls: Array[int] = []
var sources: Dictionary = {}

func _fetch(id: int) -> Variant:
    calls.append(id)
    return sources.get(id)

static func _texture(w: int, h: int, pixels: PackedByteArray) -> PackedByteArray:
    var data := PackedInt32Array([w, h, 1, 0]).to_byte_array()
    data.append_array(pixels)
    return data

static func _packet() -> PackedByteArray:
    var packet := PackedByteArray()
    packet.resize(PREFIX + 4 * 120)
    packet.fill(0)
    var header := PackedInt32Array([3, 0x51525701, 7, 4, 4, 5, 1, 1])
    for i in header.size():
        packet.encode_u32(i * 4, header[i])
    for i in 4:
        var pos := 32 + i * 16
        packet.encode_u32(pos, [3, 5, 3, 0][i])
        packet.encode_u32(pos + 4, int(i == 3))
        packet.encode_float(pos + 8, 0.5 if i == 2 else 0.0)
        packet.encode_float(pos + 12, i * 0.25)
        for corner in 3:
            var v := PREFIX + i * 120 + corner * 40
            packet.encode_float(v, float(i))
            packet.encode_float(v + 4, float(corner == 1))
            packet.encode_float(v + 8, float(corner == 2))
            packet.encode_u32(v + 20, i)
            packet.encode_u32(v + 24, 0xffffffff)
    return packet

static func _rect(data: PackedByteArray, i: int) -> Rect2i:
    var p := 48 * i + 32
    return Rect2i(data.decode_u32(p), data.decode_u32(p + 4),
            data.decode_u32(p + 8) & 0x7fffffff, data.decode_u32(p + 12))

func _success(packet: PackedByteArray) -> bool:
    calls.clear()
    if not result.build(packet, 7, _fetch) or not result.last_error.is_empty() or calls != [3, 5]:
        return false
    var m := result.materials
    var image := result.atlas
    if (result.world != packet.slice(PREFIX) or not result.actors.is_empty()
            or m.size() != 4 * 48 or image == null
            or image.has_mipmaps() or image.get_format() != Image.FORMAT_RGBA8):
        return false
    var bounds := Rect2i(Vector2i.ZERO, image.get_size())
    for i in 4:
        var p := i * 48
        for c in 3:
            if m.decode_float(p + 4 * c) != 1.0 or m.decode_float(p + 16 + 4 * c) != 0.0:
                return false
        if (m.decode_float(p + 12) != packet.decode_float(40 + i * 16)
                or m.decode_float(p + 28) != i * 0.25):
            return false
        if (m.decode_u32(p + 40) >> 31) != int(i == 0 or i == 2): return false
        var rect := _rect(m, i)
        if not bounds.encloses(rect) or rect.size != [Vector2i(2, 1), Vector2i(1, 2),
                Vector2i(2, 1), Vector2i.ONE][i]:
            return false
        var pixels := image.get_region(rect).get_data()
        var id := packet.decode_u32(32 + i * 16)
        if id == 0:
            if pixels != PackedByteArray([255, 255, 255, 255]):
                return false
        elif pixels != sources[id].slice(16):
            return false
    return _rect(m, 0) == _rect(m, 2)

func _cleared() -> bool:
    return (not result.last_error.is_empty() and result.world.is_empty()
        and result.actors.is_empty() and result.materials.is_empty() and result.atlas == null)

func _reject(packet: PackedByteArray, generation: int = 7) -> bool:
    calls.clear()
    return not result.build(packet, generation, _fetch) and _cleared()

func _pair(packet: PackedByteArray) -> String:
    var moving := packet.slice(0, PREFIX + 240)
    moving.encode_u32(12, 2)
    moving.encode_u32(16, 2)
    moving.encode_u32(20, 2)
    moving.encode_u32(24, 0)
    moving.encode_u32(28, 0)
    moving.encode_u32(48, 9)
    moving.encode_float(56, 0.75)
    var original := moving.duplicate()
    var expected := moving.slice(PREFIX)
    for corner in 3:
        expected.encode_u32(20 + corner * 40, 4)
        expected.encode_u32(140 + corner * 40, 5)
    sources[9] = _texture(1, 1, PackedByteArray([31, 32, 33, 34]))
    calls.clear()
    if (not result.build_pair(packet, moving, 7, _fetch) or calls != [3, 5, 9]
            or moving != original or result.actors != expected or result.world != packet.slice(PREFIX)):
        return "actor_vertices"
    var m := result.materials
    if (m.size() != 6 * 48 or _rect(m, 0) != _rect(m, 4) or m.decode_float(5 * 48 + 12) != 0.75
            or result.atlas.get_region(_rect(m, 5)).get_data() != sources[9].slice(16)):
        return "actor_materials"
    var stale := moving.duplicate()
    stale.encode_u32(8, 8)
    var invalid := moving.duplicate()
    for corner in 3:
        invalid.encode_u32(PREFIX + 20 + corner * 40, 2) # In combined range but invalid locally.
    for bad in [stale, invalid, moving.slice(0, moving.size() - 1)]:
        calls.clear()
        if result.build_pair(packet, bad, 7, _fetch) or not _cleared() or not calls.is_empty():
            return "actor_packet"
    if not result.build_pair(packet, moving, 7, _fetch):
        return "actor_recovery"
    sources.erase(9)
    if result.build_pair(packet, moving, 7, _fetch) or not _cleared():
        return "actor_missing_texture"

    # Exercise both full tables with the same single supplied image.
    var full := packet.duplicate()
    full.encode_u32(16, 8192)
    for i in 8192:
        full.encode_u32(32 + i * 16, 3)
    for corner in 3:
        full.encode_u32(PREFIX + 20 + corner * 40, 8191)
    calls.clear()
    if (not result.build_pair(full, full, 7, _fetch) or calls != [3]
            or result.materials.size() != 16384 * 48 or result.actors.decode_u32(20) != 16383
            or result.world.decode_u32(20) != 8191):
        return "actor_capacity"
    calls.clear()
    if (not result.build_pair(packet, PackedByteArray(), 7, _fetch) or calls != [3, 5]
            or not result.actors.is_empty() or result.materials.size() != 4 * 48):
        return "actor_empty"
    return ""

func _run() -> String:
    var raw := PackedByteArray()
    raw.resize(64 + 48 + 32)
    raw.fill(0)
    raw.encode_u32(64, 0x51524601)
    raw.encode_u32(68, 7)
    raw.encode_u32(88, 1)
    raw.encode_u32(92, 1)
    if not Probe.valid_frame(raw, 64, 7): return "frame_valid"
    if Probe.valid_frame(raw, 64, 8) or Probe.valid_frame(raw.slice(0, 100), 64, 7):
        return "frame_generation"
    for pair in [[64, 0], [64, 0x51524603], [88, 33], [92, 2], [96, 1], [108, 1]]:
        var corrupt := raw.duplicate()
        corrupt.encode_u32(pair[0], pair[1])
        if Probe.valid_frame(corrupt, 64, 7): return "frame_bad"
    raw.encode_u32(64, 0x51524602)
    for identity: int in [0, 1, 0x7fffffff, 0x80000000, 0xffffffff]:
        raw.encode_u32(108, identity)
        if Probe.valid_frame(raw, 64, 7) != (identity <= 0x7fffffff): return "frame_identity"
    raw.encode_u32(64, 0x51524603)
    raw.encode_u32(108, 12)
    raw.encode_u32(88, 65536)
    if Probe.valid_frame(raw, 64, 7): return "static_mask"
    raw.encode_u32(92, 0)
    if not Probe.valid_frame(raw, 64, 7): return "static_only"
    raw.encode_u32(88, (4064 << 16) | 32)
    raw.encode_u32(92, 0xffffffff)
    raw.resize(64 + 48 + 4096 * 32)
    if not Probe.valid_frame(raw, 64, 7): return "lamp_capacity"
    raw.encode_u32(92, 0)
    for counts in [(4065 << 16) | 31, (4063 << 16) | 33, 65537]:
        raw.encode_u32(88, counts)
        if Probe.valid_frame(raw, 64, 7): return "lamp_bounds"
    var packet := _packet()
    var first := _texture(2, 1, PackedByteArray([4, 5, 6, 0, 7, 8, 9, 255]))
    sources[3] = first
    sources[5] = _texture(1, 2, PackedByteArray([80, 90, 100, 1, 20, 30, 40, 128]))
    var pair_error := _pair(packet)
    if not pair_error.is_empty():
        return pair_error
    sources[5].encode_u32(8, 0)
    if not _success(packet):
        return "decode"
    var lamp := packet.duplicate()
    lamp.encode_u32(36, 1 | (960 << 16))
    if not result.build(lamp, 7, _fetch): return "emission"
    for channel in 3:
        if result.materials.decode_float(16 + channel * 4) != 7.5: return "intensity"
    if not _success(packet): return "lamp_reset"
    var original := result.materials
    var texels := result.atlas.get_data()
    if not _reject(packet, 8) or not calls.is_empty():
        return "generation"
    if not _success(packet) or result.materials != original or result.atlas.get_data() != texels:
        return "rebuild"
    if not _reject(packet.slice(0, 31)) or not _reject(packet.slice(0, packet.size() - 1)):
        return "truncation"
    for pair in [[0, 2], [4, 0], [8, 0], [12, 0], [12, 1048577], [16, 0], [16, 8193],
            [20, 0], [24, 5], [28, 5], [32, 8192], [32, 0], [36, 2], [40, 0x7fc00000],
            [44, 0x40000000], [84, 0], [88, 0x3f000000], [PREFIX + 60, 1], [PREFIX + 100, 4]]:
        var bad := packet.duplicate()
        bad.encode_u32(pair[0], pair[1])
        if not _reject(bad) or not calls.is_empty():
            return "packet_bounds"
    for invalid in [null, 1, first.slice(0, 15), first.slice(0, 23), _texture(0, 2, first),
            _texture(8193, 1, first), _texture(1, 1, first)]:
        sources[3] = invalid
        if not _reject(packet) or calls != [3]:
            return "texture_bounds"
    for offset in [8, 12]:
        var bad := first.duplicate()
        bad.encode_u32(offset, 2)
        sources[3] = bad
        if not _reject(packet):
            return "sampler"
    # Two thin, perpendicular strips cannot coexist without overlap in 8192 squared.
    var strip := PackedByteArray()
    strip.resize(8192 * 4)
    sources[3] = _texture(8192, 1, strip)
    sources[5] = _texture(1, 8192, strip)
    if not _reject(packet) or result.last_error != "atlas_size":
        return "atlas_bounds"
    return ""

func _initialize() -> void:
    var failure := _run()
    if failure.is_empty():
        print("QR_WORLD_ATLAS_OK")
        quit(0)
    else:
        print("QR_WORLD_ATLAS_FAILED ", failure)
        quit(2)
