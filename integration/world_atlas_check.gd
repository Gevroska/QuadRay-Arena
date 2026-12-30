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
        and result.actors.is_empty() and result.materials.is_empty() and result.uv.is_empty() and result.atlas == null)

func _reject(packet: PackedByteArray, generation: int = 7) -> bool:
    calls.clear()
    return not result.build(packet, generation, _fetch) and _cleared()

func _layers(packet: PackedByteArray) -> String:
    var layered := packet.duplicate()
    layered.encode_u32(36, 1 | (8191 << 2) | (960 << 16))
    layered.encode_u32(52, 1 | (3 << 2))
    layered.encode_u32(68, 1 | (5 << 2))
    layered.encode_float(72, 0.0)
    if not _reject(layered) or calls != [3, 8191] or result.last_error != "texture_data":
        return "missing_overlay"
    sources[8191] = _texture(2, 1, PackedByteArray([31, 32, 33, 64, 34, 35, 36, 192]))
    calls.clear()
    if not result.build_pair(layered, packet, 7, _fetch) or calls != [3, 8191, 5]:
        return "overlay_dedup"
    # The regular actor slots share base tiles with the layered world.
    # The overlay-only image starts on a new shelf after the 1x2 and 2x1 tiles.
    var m := result.materials
    var base := [_rect(m, 4), _rect(m, 5), _rect(m, 6)]
    var top := [Rect2i(0, 2, 2, 1), base[0], base[1]]
    if (result.atlas.get_region(top[0]).get_data() != sources[8191].slice(16)
            or m.decode_float(16) != 7.5 or m.decode_u32(4 * 48 + 40) != 0x80000002):
        return "overlay_payload"
    for i in 3:
        var p := 48 * i + 32
        var below: Rect2i = base[i]
        var above: Rect2i = top[i]
        var width_flags := 0x40000000 if i == 1 else 0xc0000000
        var height_flags := 0 if i == 2 else 0x40000000
        if (m.decode_u32(p) != (below.position.x | (above.position.x << 16))
                or m.decode_u32(p + 4) != (below.position.y | (above.position.y << 16))
                or m.decode_u32(p + 8) != (below.size.x | (above.size.x << 16) | width_flags)
                or m.decode_u32(p + 12) != (below.size.y | (above.size.y << 16) | height_flags)):
            return "overlay_rect"
    calls.clear()
    if result.build_pair(packet, layered, 7, _fetch) or not _cleared() or not calls.is_empty():
        return "moving_overlay"
    # Reject missing approximation, sky, reserved bit, absent base and cutout.
    for pair in [[36, 5 << 2], [36, 3 | (5 << 2)], [36, 1 | (8192 << 2)],
            [32, 0], [40, 0x3f000000]]:
        var bad := layered.duplicate()
        bad.encode_u32(pair[0], pair[1])
        if not _reject(bad) or not calls.is_empty() or result.last_error != "world_material":
            return "overlay_flags"
    sources.erase(8191)
    return ""

static func _static_packet(packet: PackedByteArray) -> PackedByteArray:
    var world := packet.slice(0, PREFIX)
    world.encode_u32(4, Atlas.STATIC_VERSION)
    var records := PackedByteArray()
    records.resize(8192 * 32)
    records.fill(0)
    world.append_array(records)
    world.append_array(packet.slice(PREFIX))
    return world

# Synthetic vertical strip with optional extra collinear top vertex.
static func _panel(data: PackedByteArray, y: float, width: float, u: float,
        v := 0.0, split := false) -> void:
    var corners := [0, 1, 2, 0, 2, 3, 0, 3, 4] if split else [0, 1, 3, 0, 3, 4]
    for i: int in corners:
        var p := data.size()
        data.resize(p + 40)
        var across := width * float([0.0, 0.0, 0.5, 1.0, 1.0][i])
        var up := float(i != 0 and i != 4)
        data.encode_float(p, 0.0)
        data.encode_float(p + 4, (y + across) * 64.0)
        data.encode_float(p + 8, up * 64.0)
        data.encode_float(p + 12, u + across)
        data.encode_float(p + 16, v - up)
        data.encode_u32(p + 20, 0)
        data.encode_u32(p + 24, 0xffffffff)
        data.encode_float(p + 28, -1.0)
        data.encode_float(p + 32, 0.0)
        data.encode_float(p + 36, 0.0)

static func _strip(wide: float, u: float, v := 0.0) -> PackedByteArray:
    var data := _static_packet(_packet()).slice(0, Atlas.STATIC_PREFIX)
    data.encode_u32(12, 4)
    data.encode_u32(16, 1)
    data.encode_u32(32, 11)
    _panel(data, 0.0, wide, 0.0)
    _panel(data, wide, 0.5, u, v)
    return data

func _walls() -> String:
    var image := PackedByteArray()
    image.resize(64 * 64 * 4)
    image.fill(255)
    sources[11] = _texture(64, 64, image)
    sources[11].encode_u32(8, 0)
    var packet := _strip(1.0, 1.25).slice(0, Atlas.STATIC_PREFIX)
    packet.encode_u32(12, 12)
    # Out of order. Both outer strips already meet a neighbor at an integer wrap.
    _panel(packet, 0.75, 1.0, 0.0)
    _panel(packet, 1.75, 0.5, 1.375, 1.0 / 64.0, true)
    _panel(packet, 0.0, 0.25, -1.5)
    _panel(packet, 2.25, 0.25, 2.875, 1.0 / 64.0)
    _panel(packet, 0.25, 0.5, -0.25, 0.0, true)
    var expected := PackedByteArray()
    _panel(expected, 0.75, 1.0, 0.0)
    _panel(expected, 1.75, 0.5, 1.0, 0.0, true)
    _panel(expected, 0.0, 0.25, -1.75)
    _panel(expected, 2.25, 0.25, 2.5)
    _panel(expected, 0.25, 0.5, -0.5, 0.0, true)
    var original := packet.duplicate()
    if not result.build(packet, 7, _fetch) or packet != original or result.world != expected:
        return "wall_run"
    var tagged := packet.duplicate()
    tagged.encode_u32(32, 0x0001a00b)
    var source := func(_epoch, _slot, _id, _size, _use_id): return image.slice(0, 64 * 64)
    if (not result.build_pair(tagged, PackedByteArray(), 7, _fetch, null, Callable(), source)
            or result.world != expected or not result.packed_tiles.has_roughness):
        return "wall_use"
    # The actor material cache reuses the already aligned static world.
    var rebuild := packet.slice(0, Atlas.STATIC_PREFIX)
    rebuild.append_array(result.world)
    if not result.build_pair(rebuild, _packet(), 7, _fetch) or result.world != expected:
        return "wall_rebuild"
    # Reverse the winding and perturb V slightly across the diagonal and
    # beyond one texel. The wide panel stays untouched on either side.
    var flipped := _strip(1.0, 1.25, 1.0 / 64.0 + 0.00000012)
    var reverse := flipped.slice(0, Atlas.STATIC_PREFIX)
    var boundary := Atlas.STATIC_PREFIX + 240
    flipped.encode_float(boundary + 120 + 16, 1.0 / 64.0 + 0.00000024)
    for p in range(Atlas.STATIC_PREFIX, flipped.size(), 120):
        reverse.append_array(flipped.slice(p + 80, p + 120))
        reverse.append_array(flipped.slice(p + 40, p + 80))
        reverse.append_array(flipped.slice(p, p + 40))
    if not result.build(reverse, 7, _fetch): return "wall_float_build"
    for p in range(0, result.world.size(), 40):
        var target := result.world.decode_float(p + 4) / 64.0
        var height := result.world.decode_float(p + 8) / 64.0
        if (result.world.decode_float(p + 12) != target
                or absf(result.world.decode_float(p + 16) + height) > 0.000002):
            return "wall_float_run"
    for test in ["wrap", "small", "short", "narrow", "v_phase", "tilt", "scale", "skew",
            "point", "height", "normal", "material", "diagonal", "cutout", "clamp",
            "approximate", "transform", "legacy", "ambiguous", "equal", "zero_normal",
            "stacked", "split_stacked"]:
        var sample := _strip(1.0, 1.25)
        var right := Atlas.STATIC_PREFIX + 240
        match test:
            "wrap": sample = _strip(1.0, 2.0, 1.0 / 64.0)
            "equal":
                sample.resize(right)
                _panel(sample, 1.0, 1.0, 1.25)
            "small": sample = _strip(1.0, 1.03125)
            "narrow": sample = _strip(0.75, 1.0)
            "v_phase": sample = _strip(1.0, 1.25, 0.03125)
            "cutout": sample.encode_float(40, 0.5)
            "clamp": sources[11].encode_u32(8, 1)
            "approximate": sample.encode_u32(36, 1)
            "transform":
                sample.encode_u32(36, Atlas.BASE_UV | 1)
                sample.encode_float(PREFIX, 0.25)
            "material":
                sample.encode_u32(16, 2)
                sample.encode_u32(48, 11)
            "legacy":
                sample = sample.slice(0, PREFIX)
                sample.encode_u32(4, Atlas.VERSION)
                sample.append_array(_strip(1.0, 1.25).slice(Atlas.STATIC_PREFIX))
            "ambiguous":
                sample.append_array(sample.slice(right))
                sample.encode_u32(12, 6)
            "stacked", "split_stacked":
                if test == "split_stacked":
                    sample.resize(right)
                    _panel(sample, 1.0, 0.5, 1.25, 0.0, true)
                var above := sample.size()
                _panel(sample, 1.0, 0.5, 1.25, -1.0)
                sample.encode_u32(12, 7 if test == "split_stacked" else 6)
                for p in range(above, sample.size(), 40):
                    var up := sample.decode_float(p + 8) / 64.0
                    sample.encode_float(p + 8, 64.0 + up * 32.0)
                    sample.encode_float(p + 16, -1.0 - 0.5 * up)
            "diagonal": sample.encode_float(right + 120 + 12, 1.0)
        for p in range(Atlas.STATIC_PREFIX, sample.size(), 40):
            var z := sample.decode_float(p + 8)
            if test == "short": sample.encode_float(p + 16, -z / 128.0)
            if test == "zero_normal": sample.encode_float(p + 28, 0.0)
            if p < right: continue
            var y := sample.decode_float(p + 4) - 64.0
            match test:
                "material": sample.encode_u32(p + 20, 1)
                "tilt": sample.encode_float(p, y)
                "normal": sample.encode_float(p + 28, 1.0)
                "scale": sample.encode_float(p + 12, 1.25 + y / 128.0)
                "skew": sample.encode_float(p + 12, sample.decode_float(p + 12) + z / 256.0)
                "point": sample.encode_float(p + 8, z + 64.0)
                "height": sample.encode_float(p + 8, 2.0 * z)
        if not result.build(sample, 7, _fetch) or result.world != sample.slice(Atlas.prefix(sample)):
            return "wall_exclude_" + test
        sources[11].encode_u32(8, 0)
    return ""

func _absorber(packet: PackedByteArray) -> String:
    var black := PackedByteArray([0, 0, 0, 255, 0, 0, 0, 255])
    # A nonblack texel in the last partial chunk must prevent classification.
    var tile := PackedByteArray()
    tile.resize(16 + 65536 + 4)
    for pos in range(19, tile.size(), 4): tile[pos] = 255
    if not Atlas._opaque_black(tile): return "absorber_chunks"
    tile[-2] = 1
    if Atlas._opaque_black(tile): return "absorber_tail"
    sources[7] = _texture(2, 1, black)
    black[6] = 1
    sources[8] = _texture(2, 1, black)
    black[6] = 0
    black[7] = 254
    sources[9] = _texture(2, 1, black)

    # Share the exact black tile across different uses, including a moving
    # surface with the same flags and cutoff as the eligible static surface.
    var world := _static_packet(packet)
    world.encode_u32(16, 8)
    for i in 6:
        world.encode_u32(32 + i * 16, 7)
    world.encode_u32(52, 1 | (5 << 2))
    # Slot 2 already has a 0.5 cutoff and slot 3 has approximation flag 1.
    world.encode_u32(36 + 4 * 16, 1 | (960 << 16))
    world.encode_u32(36 + 5 * 16, 0x8001)
    world.encode_float(PREFIX + 5 * 32, 0.125)
    world.encode_u32(32 + 6 * 16, 8)
    world.encode_u32(32 + 7 * 16, 9)
    var moving := packet.duplicate()
    moving.encode_u32(4, Atlas.ACTOR_VERSION)
    moving.encode_u32(32, 7)
    moving.encode_u32(64, 7)
    calls.clear()
    if not result.build_pair(world, moving, 7, _fetch) or calls != [7, 5, 8, 9]:
        return "absorber_build"
    # The taller overlay occupies x=0. Preserve the shared tile's x=1.
    var m := result.materials
    if m.size() != 12 * 48 or m.decode_u32(32) != 0x8001 or m.decode_u32(8 * 48 + 32) != 1:
        return "absorber_origin"
    var excluded := ["overlay", "mask", "approximate", "emissive", "animated",
            "near_black", "alpha", "moving", "colored", "moving_mask", "fallback"]
    for i in excluded.size():
        if m.decode_u32((i + 1) * 48 + 32) & 0x8000:
            return "absorber_" + excluded[i]
    for id in [7, 8, 9]:
        sources.erase(id)
    return ""

func _base_uv(packet: PackedByteArray) -> String:
    var world := _static_packet(packet)
    # Force the first tile onto the second shelf. Include a stationary cover
    # and an emissive cutout sharing its texture with an actor.
    sources[7] = sources[3]
    world.encode_u32(32, 7)
    world.encode_u32(52, 1 | (3 << 2))
    world.encode_u32(68, 1 | (960 << 16))
    world.encode_u32(84, 3)
    world.encode_float(92, 1.0)
    var moving := packet.duplicate()
    moving.encode_u32(4, Atlas.ACTOR_VERSION)
    if not result.build_pair(world, moving, 7, _fetch): return "base_uv_baseline"
    var expected := result.materials.duplicate()
    expected.encode_u32(36, 0x40000002)
    expected.encode_u32(2 * 48 + 36, 0x40000000)
    expected.encode_u32(4 * 48 + 32, 0x80000001)
    moving.encode_u32(36, 0x8001) # The same bit means visibility in actor v3.
    world.encode_u32(36, 0x8001)
    world.encode_float(PREFIX + 28, -4096.0)
    world.encode_float(PREFIX + 32, 0.125) # A layered transform needs no new flag.
    world.encode_u32(68, 0x8001 | (960 << 16))
    world.encode_float(PREFIX + 64, 0.25)
    world.encode_float(PREFIX + 72, 1.0)
    world.encode_float(PREFIX + 76, 1.0)
    calls.clear()
    if (not result.build_pair(world, moving, 7, _fetch) or calls != [7, 5, 3]
            or result.materials != expected or result.uv != world.slice(PREFIX, PREFIX + 8 * 32)
            or result.world != packet.slice(PREFIX)):
        return "base_uv_pack"
    var spin := world.duplicate()
    spin.encode_u32(52, 0x8001 | (3 << 2))
    spin.encode_float(PREFIX + 40, 0.5)
    spin.encode_float(PREFIX + 44, -0.375)
    expected.encode_u32(48 + 36, expected.decode_u32(48 + 36) | 0x8000)
    if (not result.build_pair(spin, moving, 7, _fetch) or result.materials != expected
            or result.uv != spin.slice(PREFIX, PREFIX + 8 * 32)): return "spin_pack"
    for pair in [[52, 0x8001 | (5 << 2)], [52, 0x18001 | (3 << 2)],
            [PREFIX + 40, 0x3effffff], [PREFIX + 44, 0x7f800000]]:
        var bad := spin.duplicate()
        bad.encode_u32(pair[0], pair[1])
        if not _reject(bad) or not calls.is_empty(): return "spin_invalid"
    sources.erase(7)
    var sky := world.duplicate()
    sky.encode_u32(84, 0x8003)
    sky.encode_float(PREFIX + 96, 1.0)
    if not _reject(sky) or not calls.is_empty() or result.last_error != "world_material":
        return "base_uv_sky"
    for pair in [[32, 0], [36, 0x8000], [36, 0x8003]]:
        var bad := world.duplicate()
        bad.encode_u32(pair[0], pair[1])
        if not _reject(bad) or not calls.is_empty() or result.last_error != "world_material":
            return "base_uv_flags"
    for pair in [[36, 1], [36, 0x8001 | (3 << 2)], [PREFIX + 28, 0], [PREFIX + 28, 0x80000000],
            [PREFIX, 0x7fc00000], [PREFIX + 92, 0x7f800000], [PREFIX + 92, 0x45800800]]:
        var bad := world.duplicate()
        bad.encode_u32(pair[0], pair[1])
        if not _reject(bad) or not calls.is_empty() or result.last_error != "world_uv":
            return "base_uv_record"
    var legacy := packet.duplicate()
    legacy.encode_u32(36, 0x8001)
    if (not _reject(legacy) or not calls.is_empty()
            or result.build_pair(packet, legacy, 7, _fetch) or not _cleared() or not calls.is_empty()):
        return "base_uv_legacy"
    return ""

func _actor_unlit(packet: PackedByteArray) -> String:
    var actor := packet.duplicate()
    actor.encode_u32(4, Atlas.ACTOR_VERSION)
    if not result.build_pair(packet, actor, 7, _fetch): return "actor_unlit_setup"
    var expected := result.materials.duplicate()
    var off := 4 * 48 + 32
    var x := expected.decode_u32(off)
    for visibility in [0, 0x4000, 0x8000, 0xc000]:
        actor.encode_u32(36, visibility | 7)
        expected.encode_u32(off, x | 0x4000 | (visibility << 16))
        if not result.build_pair(packet, actor, 7, _fetch) or result.materials != expected:
            return "actor_unlit_pack"
    for pair in [[32, 0], [36, 0x10007], [36, 0xc00f], [40, 0x3f000000], [4, Atlas.VERSION]]:
        var bad := actor.duplicate()
        bad.encode_u32(pair[0], pair[1])
        calls.clear()
        if result.build_pair(packet, bad, 7, _fetch) or not _cleared() or not calls.is_empty():
            return "actor_unlit_invalid"
    var world := _static_packet(packet)
    world.encode_u32(36, 7)
    if not _reject(world): return "actor_unlit_static"
    return ""

func _separate_emission(packet: PackedByteArray) -> String:
    const POWER := 960 << 16
    var world := _static_packet(packet)
    sources[7] = sources[3]
    world.encode_u32(32, 7)
    world.encode_u32(36, POWER | 1)
    world.encode_u32(84, 3)
    world.encode_float(92, 1.0)
    var moving := packet.duplicate()
    moving.encode_u32(4, Atlas.ACTOR_VERSION)
    moving.encode_u32(36, POWER | 0xc001)
    if not result.build_pair(world, moving, 7, _fetch): return "emission_baseline"
    # An ordinary emitter uses the original scale. A separate glow changes
    # only the background marker and the radiance of that area source.
    var expected := result.materials.duplicate()
    for channel in 3:
        var pos := 16 + channel * 4
        if (expected.decode_float(pos) != 7.5 or expected.decode_float(3 * 48 + pos) != 0.0
                or expected.decode_float(4 * 48 + pos) != 7.5): return "emission_baseline_rgb"
        expected.encode_float(pos, 7.5 / PI)
    expected.encode_u32(36, 0x80000002)
    world.encode_u32(36, POWER | 3)
    calls.clear()
    if (not result.build_pair(world, moving, 7, _fetch) or calls != [7, 5, 3]
            or result.materials != expected or result.materials.decode_u32(3 * 48 + 44) != 0x80000001
            or result.materials.decode_u32(4 * 48 + 32) != 0xc0000001
            or result.materials.decode_u32(4 * 48 + 36) != 0):
        return "emission_pack"
    # A light-only triangle keeps the same tile and radiance, replacing the
    # background marker with bit 14 alone. The actor and sky stay unchanged.
    expected.encode_u32(36, 0x4002)
    world.encode_u32(36, POWER | 0x8003)
    calls.clear()
    if (not result.build_pair(world, moving, 7, _fetch) or calls != [7, 5, 3]
            or result.materials != expected or result.uv != world.slice(PREFIX, PREFIX + 8 * 32)):
        return "light_only_pack"
    sources.erase(7)
    for pair in [[32, 0], [36, 0x8003], [36, POWER | 0x8002], [36, POWER | 0x8003 | (5 << 2)],
            [40, 0x3f000000], [84, POWER | 0x8003]]:
        var bad := world.duplicate()
        bad.encode_u32(pair[0], pair[1])
        if not _reject(bad) or not calls.is_empty(): return "light_only_flags"
    world.encode_u32(36, POWER | 3)
    for pair in [[32, 0], [32, 8192], [36, 3], [36, POWER | 2], [36, POWER | 3 | (5 << 2)],
            [40, 0x3f000000], [44, 0x7fc00000], [84, POWER | 3]]:
        var bad := world.duplicate()
        bad.encode_u32(pair[0], pair[1])
        if not _reject(bad) or not calls.is_empty() or result.last_error != "world_material":
            return "emission_flags"
    world.encode_float(PREFIX + 28, 1.0)
    if not _reject(world) or not calls.is_empty() or result.last_error != "world_uv":
        return "emission_uv"
    world.encode_u32(36, POWER | 0x8003)
    if not _reject(world) or not calls.is_empty() or result.last_error != "world_uv":
        return "emission_base_uv"
    world.encode_u32(PREFIX + 28, 0x80000000)
    if not _reject(world) or not calls.is_empty() or result.last_error != "world_uv":
        return "light_only_signed_zero"
    var legacy := packet.duplicate()
    for low in [3, 0x8003, 0xc003]:
        legacy.encode_u32(36, POWER | low)
        if not _reject(legacy) or not calls.is_empty(): return "emission_legacy"
        moving.encode_u32(36, POWER | low)
        for actor in [legacy, moving]:
            if result.build_pair(packet, actor, 7, _fetch) or not _cleared() or not calls.is_empty():
                return "emission_actor"
    return ""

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
    raw.encode_u32(140, 1)
    if Probe.valid_frame(raw, 64, 7): return "legacy_sun"
    raw.encode_u32(64, 0x51524604)
    if not Probe.valid_frame(raw, 64, 7): return "sun_only"
    raw.encode_u32(140, 0)
    if Probe.valid_frame(raw, 64, 7): return "missing_sun"
    raw.encode_u32(64, 0x51524603)
    raw.encode_u32(88, (4064 << 16) | 32)
    raw.encode_u32(92, 0xffffffff)
    raw.resize(64 + 48 + 4096 * 32)
    raw.encode_u32(raw.size()-4, 0)
    if not Probe.valid_frame(raw, 64, 7): return "lamp_capacity"
    var max_sun := raw.duplicate()
    max_sun.resize(raw.size()+32)
    max_sun.encode_u32(64, 0x51524604)
    max_sun.encode_u32(88, (4065 << 16) | 32)
    max_sun.encode_u32(max_sun.size()-4, 1)
    if not Probe.valid_frame(max_sun, 64, 7): return "sun_capacity"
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
    var layer_error := _layers(packet)
    if not layer_error.is_empty(): return layer_error
    var uv_error := _base_uv(packet)
    if not uv_error.is_empty(): return uv_error
    var unlit_error := _actor_unlit(packet)
    if not unlit_error.is_empty(): return unlit_error
    var emission_error := _separate_emission(packet)
    if not emission_error.is_empty(): return emission_error
    var reflector := _static_packet(packet)
    reflector.encode_u32(32, 0)
    reflector.encode_u32(36, Atlas.PLANAR_MIRROR)
    reflector.encode_float(40, 0.0)
    reflector.encode_float(44, 0.0)
    if (not result.build(reflector, 7, _fetch) or result.materials.decode_u32(40) != 0x4001
            or result.materials.decode_u32(44) != 1):
        return "mirror_record"
    for pair in [[32, 1], [36, 65538], [40, 1], [44, 1], [4, Atlas.VERSION]]:
        var bad_mirror := reflector.duplicate()
        bad_mirror.encode_u32(pair[0], pair[1])
        if Atlas._valid_material(bad_mirror, 32): return "mirror_fields"
    if Atlas._valid_material(reflector, 32, true): return "mirror_actor"
    var absorber_error := _absorber(packet)
    if not absorber_error.is_empty(): return absorber_error
    var wall_error := _walls()
    if not wall_error.is_empty(): return wall_error
    if not _success(packet):
        return "decode"
    var sky := packet.duplicate()
    sky.encode_u32(84, 3)
    sky.encode_float(92, 1.0)
    if (not result.build(sky, 7, _fetch)
            or result.materials.decode_u32(3 * 48 + 44) != 0x80000001): return "sky_material"
    if result.build_pair(packet, sky, 7, _fetch): return "moving_sky"
    sky.encode_u32(80, 5)
    if not _reject(sky): return "sky_texture"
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
