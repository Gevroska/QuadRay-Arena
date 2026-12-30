# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# Standalone headless CPU check with path_materials.gd and world_atlas.gd.
const Cache := preload("res://path_materials.gd")
const PREFIX := Cache.Atlas.PREFIX
var cache := Cache.new()
var empty := PackedByteArray()
var calls: Array[int] = []
var missing := -1

func _fetch(id: int) -> Variant:
    calls.append(id)
    if id == missing:
        return null
    return PackedInt32Array([1, 1, 0, 0, id]).to_byte_array()

static func _packet(generation: int, ids: Array) -> PackedByteArray:
    var n := ids.size()
    var data := PackedByteArray()
    data.resize(PREFIX + 120 * n)
    data.fill(0)
    var header := PackedInt32Array([3, Cache.Atlas.VERSION, generation, n, n, n, 0, 0])
    for i in header.size():
        data.encode_u32(i * 4, header[i])
    for i in n:
        data.encode_u32(32 + 16 * i, ids[i])
        data.encode_float(44 + 16 * i, 0.5)
        for corner in 3:
            var p := PREFIX + i * 120 + corner * 40
            data.encode_float(p, float(ids[i]))
            data.encode_float(p + 4, float(corner == 1))
            data.encode_float(p + 8, float(corner == 2))
            data.encode_u32(p + 20, i)
            data.encode_u32(p + 24, 0xffffffff)
    return data

func _frame(generation: int, world: PackedByteArray, moving: PackedByteArray,
        revision: int, fetches: Array, indices: Array) -> bool:
    var before := cache.pack
    var prior_revision := cache.revision
    var original := moving.duplicate()
    var expected := PackedByteArray()
    if not moving.is_empty():
        expected = moving.slice(PREFIX)
    if expected.size() != indices.size() * 120:
        return false
    for i in indices.size():
        for corner in 3:
            expected.encode_u32(i * 120 + corner * 40 + 20, indices[i])
    calls.clear()
    return (cache.update(generation, world, moving, _fetch)
            and cache.last_error.is_empty() and cache.revision == revision
            and calls == fetches and (before == cache.pack) == (prior_revision == revision)
            and moving == original and cache.actors == expected and cache.pack.actors.is_empty()
            and (world.is_empty() or cache.pack.world == world.slice(Cache.Atlas.prefix(world))))

func _reject(generation: int, world: PackedByteArray, moving: PackedByteArray,
        fetches: Array = []) -> bool:
    var revision := cache.revision
    var before := cache.pack
    calls.clear()
    return (not cache.update(generation, world, moving, _fetch)
            and not cache.last_error.is_empty() and calls == fetches
            and cache.revision == revision and cache.pack == before and cache.actors.is_empty())

static func _static_packet(legacy: PackedByteArray) -> PackedByteArray:
    var world := legacy.slice(0, PREFIX)
    var records := PackedByteArray()
    records.resize(Cache.Atlas.STATIC_PREFIX - PREFIX)
    records.fill(0)
    world.append_array(records)
    world.append_array(legacy.slice(PREFIX))
    world.encode_u32(4, Cache.Atlas.STATIC_VERSION)
    return world

func _run() -> String:
    var world := _static_packet(_packet(7, [1, 2]))
    world.encode_u32(36, 1 | (2 << 2))
    var transform := PackedFloat32Array([-0.5, 0.125, 1.0, 3.0, 0.75, -1.0, 0.5, 0.25])
    for i in transform.size(): world.encode_float(PREFIX + 4*i, transform[i])
    var expected_uv := transform.to_byte_array()
    expected_uv.resize(4 * Cache.Atlas.UV_BYTES)
    for p in range(32, expected_uv.size(), 4): expected_uv.encode_u32(p, 0)
    var first := _packet(7, [2, 3, 2])
    for pair in [[PREFIX, 0x7fc00000], [PREFIX+28, 0x7f800000], [PREFIX+4, 0x45800800],
            [PREFIX+32, 0x3f800000], [4, Cache.Atlas.VERSION]]:
        var bad := world.duplicate()
        bad.encode_u32(pair[0], pair[1])
        if not _reject(7, bad, first): return "uv_invalid"
    if not _reject(7, empty, first) or not _reject(7, world.slice(0, PREFIX), first):
        return "missing_world"
    if not _frame(7, world, first, 1, [1, 2, 3], [2, 3, 2]):
        return "first"
    if cache.pack.uv != expected_uv: return "first_uv"
    var old_pack := cache.pack
    var old_actors := cache.actors
    var snapshot := old_actors.duplicate()
    if snapshot.size() != 360 or not _reject(7, empty, world): return "uv_actor"
    world.fill(0)
    if (not _frame(7, empty, _packet(7, [3, 2]), 1, [], [3, 2])
            or not _frame(7, empty, empty, 1, [], [])
            or not _frame(7, empty, _packet(7, [3]), 1, [], [3])):
        return "reuse"
    if (not _frame(7, empty, _packet(7, [4, 2]), 2, [4], [4, 2])
            or not _frame(7, empty, first, 2, [], [2, 3, 2])
            or cache.pack.world != old_pack.world or old_pack.materials.size() != 4 * 48
            or old_actors != snapshot):
        return "union"

    expected_uv.resize(5 * Cache.Atlas.UV_BYTES)
    for p in range(128, expected_uv.size(), 4): expected_uv.encode_u32(p, 0)
    if cache.pack.uv != expected_uv or old_pack.uv != expected_uv.slice(0,128):
        return "union_uv"

    var variants := _packet(7, [2, 2, 2, 2])
    variants.encode_float(40, 0.25)
    variants.encode_float(60, 0.75)
    variants.encode_u32(68, 1)
    if (not _frame(7, empty, variants, 3, [], [5, 6, 7, 2])
            or cache.pack.materials.decode_float(5 * 48 + 12) != 0.25
            or cache.pack.materials.decode_float(6 * 48 + 28) != 0.75):
        return "material_identity"
    for pair in [[0, 2], [4, 0], [8, 6], [12, 0], [16, 8193], [36, 2],
            [40, 0x7fc00000], [PREFIX + 60, 1], [PREFIX + 100, 4]]:
        var bad := first.duplicate()
        bad.encode_u32(pair[0], pair[1])
        if not _reject(7, empty, bad):
            return "invalid_packet"
    var invalid := first.duplicate()
    for corner in 3:
        invalid.encode_u32(PREFIX + 20 + 40 * corner, 3)
    if (not _reject(7, empty, invalid)
            or not _reject(7, empty, first.slice(0, first.size() - 1))
            or not _reject(7, _packet(7, [2]), empty)
            or not _reject(6, _packet(6, [1]), empty)):
        return "stale_or_invalid"
    missing = 5
    if (not _reject(7, empty, _packet(7, [5, 6]), [5])
            or not _frame(7, empty, first, 3, [], [2, 3, 2])):
        return "failed_growth"
    missing = -1
    if not _frame(7, empty, _packet(7, [5]), 4, [5], [8]):
        return "retry"

    if (not _frame(8, _packet(8, [1]), empty, 5, [1], [])
            or not _reject(8, empty, first)
            or not _frame(8, empty, _packet(8, [3]), 6, [3], [1])):
        return "new_map"
    cache.clear()
    if (cache.pack.atlas != null or not cache.actors.is_empty() or cache.revision != 6
            or not cache.last_error.is_empty() or not _reject(1, empty, empty)):
        return "reset"
    var once := _packet(1, [6])
    missing = 6
    calls.clear()
    if (cache.update(1, once, empty, _fetch) or calls != [6]
            or cache.revision != 6 or cache.pack.atlas != null):
        return "first_fetch"
    once.fill(0)
    missing = -1
    if not _frame(1, empty, empty, 7, [6], []):
        return "one_shot_retry"

    # Fill the union with distinct records sharing a single texture.
    var full := _packet(1, [6])
    full.encode_u32(16, 8192)
    for i in 8192:
        full.encode_u32(32 + 16 * i, 6)
        full.encode_float(44 + 16 * i, float(i) / 8192.0)
    for corner in 3:
        full.encode_u32(PREFIX + 20 + 40 * corner, 8191)
    if (not _frame(1, empty, full, 8, [], [8192])
            or not _reject(1, empty, _packet(1, [7]))
            or cache.last_error != "actor_capacity"
            or not _frame(1, empty, _packet(1, [6]), 8, [], [4097])):
        return "capacity"
    return ""

func _actor_masks() -> String:
    # Flags must participate in persistent keys even for identical textures.
    cache = Cache.new()
    var world := _packet(11, [1])
    var slots := _packet(11, [2,2,2,2])
    slots.encode_u32(4, Cache.Atlas.ACTOR_VERSION)
    for i in 4: slots.encode_u32(36 + 16*i, i << 14)
    var legacy := slots.duplicate()
    legacy.encode_u32(4, Cache.Atlas.VERSION)
    if not _reject(11, slots, empty): return "actor_as_static"
    if not _frame(11, world, slots, 1, [1,2], [1,2,3,4]): return "actor_masks"
    if not _reject(11, empty, legacy): return "legacy_mask"
    for flag in [2, 4, 0x2001, 0xc005]:
        var bad := slots.duplicate()
        bad.encode_u32(36, flag)
        if not _reject(11, empty, bad): return "invalid_actor_mask"
    if not _frame(11, empty, _packet(11, [3]), 2, [3], [5]): return "mask_rebuild"
    if not _frame(11, empty, slots, 2, [], [1,2,3,4]): return "mask_reuse"
    var table := cache.pack.materials
    for i in 4:
        var p := (i+1) * 48
        if (table.decode_u32(p+32) >> 30 != i
                or (table.decode_u32(p+40) & 0x40000000)
                or (table.decode_u32(p+32) & 0x3fff) != table.decode_u32(48+32)):
            return "actor_mask_packing"
    return ""

func _inverse_cutout() -> String:
    cache = Cache.new()
    var legacy := _packet(12, [1])
    legacy.encode_float(40, -0.5)
    if not _reject(12, legacy, empty): return "legacy_inverse_world"
    var world := _static_packet(legacy)
    var slots := _packet(12, [1,1,1])
    slots.encode_u32(4, Cache.Atlas.ACTOR_VERSION)
    slots.encode_float(40, -0.5)
    slots.encode_float(56, 0.5)
    slots.encode_float(72, -0.5)
    slots.encode_u32(68, 0xc000)
    if not _frame(12, world, slots, 1, [1], [1,2,3]): return "inverse_slots"
    if not _reject(12, empty, legacy): return "legacy_inverse_actor"
    for bits in [0xbf000001, 0xbeffffff, 0xbf800000, 0xff800000, 0x7fc00000]:
        var bad := slots.duplicate()
        bad.encode_u32(40, bits)
        if not _reject(12, empty, bad): return "invalid_inverse_cutoff"
    for flags in [1, 3, 7, 0x10001]:
        var bad := slots.duplicate()
        bad.encode_u32(36, flags)
        if not _reject(12, empty, bad): return "invalid_inverse_flags"
    if (not _frame(12, empty, _packet(12, [2]), 2, [2], [4])
            or not _frame(12, empty, slots, 2, [], [1,2,3])):
        return "inverse_rebuild"
    var table := cache.pack.materials
    for i in 4:
        if table.decode_float(i * 48 + 12) != (0.5 if i == 2 else -0.5):
            return "inverse_packing"
    if table.decode_u32(3 * 48 + 32) >> 30 != 3: return "inverse_visibility"
    return ""

func _pixels(id: int) -> Variant:
    calls.append(id)
    if id == missing: return null
    var data := PackedInt32Array([id, id, id % 2, 0]).to_byte_array()
    for i in id * id:
        var pixel := 0xff000000 if id == 2 else 0xff001000 + i
        data.append_array(PackedInt32Array([pixel]).to_byte_array())
    return data

func _repack() -> String:
    # Force different origins for the placeholder, solid black base and
    # clamped cover. Compare their complete records with a fresh build.
    cache = Cache.new()
    var world := _packet(9, [0, 2, 4])
    world.encode_u32(36, 1)
    world.encode_u32(68, 1 | (3 << 2))
    calls.clear()
    if not cache.update(9, world, empty, _pixels) or calls != [2, 4, 3]:
        return "tile_setup"
    var initial := cache.pack
    var snapshot := initial.atlas.get_data()
    var moving := _packet(9, [5, 3, 6])
    missing = 6
    calls.clear()
    if (cache.update(9, empty, moving, _pixels) or calls != [5, 6]
            or cache.pack != initial or initial.atlas.get_data() != snapshot):
        return "tile_rollback"
    missing = -1
    calls.clear()
    if not cache.update(9, empty, moving, _pixels) or calls != [5, 6]:
        return "tile_retry"
    var full := Cache.Atlas.new()
    if (not full.build_pair(world, moving, 9, _pixels)
            or cache.pack.materials != full.materials or cache.pack.uv != full.uv
            or cache.pack.world != full.world or cache.actors != full.actors
            or cache.pack.atlas.get_size() != full.atlas.get_size()
            or cache.pack.atlas.get_data() != full.atlas.get_data()
            or initial.atlas.get_data() != snapshot):
        return "tile_pixels"
    var image := cache.pack.atlas
    moving.encode_float(40, 0.125)
    calls.clear()
    if (not cache.update(9, empty, moving, _pixels) or cache.pack.atlas != image
            or not calls.is_empty() or cache.revision != 3):
        return "tile_shared"
    if (full.build_pair(_packet(10, [2]), empty, 10, _pixels, initial.packed_tiles)
            or full.last_error != "texture_source" or full.packed_tiles != null):
        return "tile_generation"
    return ""

func _roughness() -> String:
    var local := Cache.new()
    var ids: Array[int] = []
    var map := PackedByteArray([64])
    var metal := PackedByteArray([255])
    var xy := PackedByteArray([31,177])
    var world := _packet(7, [1, 1, 1, 1, 1])
    world.encode_float(72, 0.5)
    local.roughness_source = func(epoch, slot, id, size):
        if epoch != 7 or id != 1 or size != Vector2i.ONE: return false
        ids.append(slot)
        if slot == 1: return null
        if slot == 3: return {"metallic": metal, "roughness": map}
        if slot == 4: return {"metallic": metal, "roughness": map, "normal_xy": xy}
        return map if slot == 0 else PackedByteArray([192])
    if not local.update(7, world, empty, _fetch): return "roughness_start"
    var initial := local.pack
    if ids != [0,1,2,3,4]: return "roughness_slots"
    map[0] = 192
    metal[0] = 0
    xy.fill(128)
    if not local.update(7, empty, _packet(7,[5]), _pixels): return "roughness_grow"
    if ids != [0,1,2,3,4] or initial.atlas == local.pack.atlas: return "roughness_retry"
    for pack in [initial, local.pack]:
        var table: PackedByteArray = pack.materials
        for slot in 5:
            var x := table.decode_u32(slot*48 + 32)
            var y := table.decode_u32(slot*48 + 36)
            var w := table.decode_u32(slot*48 + 40)
            var h := table.decode_u32(slot*48 + 44)
            var expected := 1
            if slot >= 3: expected |= Cache.Atlas.METALLIC_TILE
            if slot == 4: expected |= Cache.Atlas.NORMAL_TILE
            if h != expected:
                return "metallic_flag"
            if (w & Cache.Atlas.ROUGHNESS_TILE) != (0 if slot == 1 else Cache.Atlas.ROUGHNESS_TILE):
                return "roughness_flag"
            if pack.atlas.get_pixel(x & 0x3fff, y & 0x3fff).r8 != 1: return "roughness_color"
            if slot == 1: continue
            var sample: Color = pack.atlas.get_pixel(x >> 16, y >> 16)
            if sample.r8 != (192 if slot == 2 else 64): return "roughness_value"
            if sample.g8 != (255 if slot >= 3 else 0): return "metallic_value"
            if slot == 4 and (sample.b8 != 31 or sample.a8 != 177): return "normal_value"
    if (local.pack.materials.decode_u32(5*48 + 40) & Cache.Atlas.ROUGHNESS_TILE
            or local.pack.materials.decode_u32(5*48 + 44) & (Cache.Atlas.METALLIC_TILE | Cache.Atlas.NORMAL_TILE)):
        return "roughness_actor"
    local.roughness_source = func(_epoch, _i, _id, _size): return PackedByteArray([1,2])
    if local.update(8, _packet(8,[1]), empty, _fetch) or local.last_error != "roughness_size":
        return "roughness_invalid"
    var invalid := [
        [{"roughness": map, "normal_xy": xy}, "roughness_size"],
        [{"roughness": map, "metallic": metal, "normal_xy": xy, "extra": 0}, "roughness_size"],
        [{"roughness": map, "metallic": metal, "normal_xy": [0,128]}, "normal_size"],
        [{"roughness": map, "metallic": metal, "normal_xy": metal}, "normal_size"],
        [{"roughness": map, "metallic": metal, "normal_xy": null}, "normal_size"],
        [{"roughness": map}, "roughness_size"],
        [{"metallic": metal}, "roughness_size"],
        [{"roughness": map, "metallic": metal, "extra": 0}, "roughness_size"],
        [{"roughness": null, "metallic": metal}, "roughness_size"],
        [{"roughness": PackedByteArray(), "metallic": metal}, "roughness_size"],
        [{"roughness": map, "metallic": [255]}, "metallic_size"],
        [{"roughness": map, "metallic": PackedByteArray([0,255])}, "metallic_size"]]
    for bad: Array in invalid:
        local.roughness_source = func(_epoch, _i, _id, _size): return bad[0]
        if (local.update(8, empty, empty, _fetch) or local.last_error != bad[1]
                or local.pack.atlas != null or local.pack.packed_tiles != null):
            return "metallic_invalid"
    local.roughness_source = Callable()
    if not local.update(8, empty, empty, _fetch) or local.pack.materials.decode_u32(40) != 1:
        return "roughness_default"
    var cutout := _packet(9, [1])
    cutout.encode_float(40, 0.5)
    local.roughness_source = func(_epoch, _i, _id, _size):
        return {"roughness": map, "metallic": metal}
    if local.update(9, cutout, empty, _fetch) or local.last_error != "roughness_material":
        return "metallic_cutout"
    return ""

func _material_uses() -> String:
    var local := Cache.new()
    var legacy: Array[int] = []
    var seen: Array[int] = []
    local.roughness_source = func(_epoch, slot, _id, _size):
        legacy.append(slot)
        return PackedByteArray([31])
    local.material_use_source = func(epoch, slot, id, size, use_id):
        if epoch != 11 or id != 8191 or size != Vector2i.ONE: return false
        seen.append(slot)
        seen.append(use_id)
        if use_id == 42: return null
        if use_id == 1: return PackedByteArray([71])
        return {"roughness": PackedByteArray([92]), "metallic": PackedByteArray([173])}

    var world := _static_packet(_packet(11, [8191, 8191, 8191, 8191, 8191]))
    world.encode_u32(32, 0x0001bfff)
    world.encode_u32(48, 0xffffbfff)
    world.encode_u32(64, 0x002abfff)
    world.encode_float(104, 0.5) # Untagged cutout.
    # A second triangle of the first use shares its slot and response.
    world.append_array(world.slice(Cache.Atlas.STATIC_PREFIX, Cache.Atlas.STATIC_PREFIX + 120))
    world.encode_u32(12, 6)
    world.encode_u32(20, 6)
    var original := world.duplicate()
    calls.clear()
    if (not local.update(11, world, empty, _fetch) or calls != [8191] or world != original
            or local.pack.world != world.slice(Cache.Atlas.STATIC_PREFIX)):
        return "use_setup"
    var initial := local.pack
    local.material_use_source = Callable()
    calls.clear()
    if (not local.update(11, empty, _packet(11, [3, 8191]), _fetch) or calls != [3]
            or local.pack.atlas == initial.atlas or local.pack.world != initial.world
            or seen != [0, 1, 1, 65535, 2, 42] or not legacy.is_empty()):
        return "use_growth"
    for pack in [initial, local.pack]:
        var table: PackedByteArray = pack.materials
        for i in range(0, table.size(), 48):
            var mapped := (table.decode_u32(i + 40) & Cache.Atlas.ROUGHNESS_TILE) != 0
            if mapped != (i < 96): return "use_mapping"
            if not mapped: continue
            var sample: Color = pack.atlas.get_pixel(table.decode_u32(i + 32) >> 16,
                    table.decode_u32(i + 36) >> 16)
            if (sample.r8 != (71 if i == 0 else 92)
                    or (i == 48 and sample.g8 != 173)):
                return "use_pixels"
    local.clear()
    if (not local.update(11, world, empty, _fetch) or legacy != [3, 4]
            or local.pack.materials.decode_u32(40) & Cache.Atlas.ROUGHNESS_TILE):
        return "use_legacy"
    local.clear()
    local.roughness_source = Callable()
    if not local.update(11, world, empty, _fetch) or local.pack.packed_tiles.has_roughness:
        return "use_unset"
    return ""

func _invalid_uses() -> String:
    var plain := _packet(12, [1])
    var world := _static_packet(plain)
    world.encode_u32(32, 0x0001a001)
    var atlas := Cache.Atlas.new()
    calls.clear()
    for pair in [[32, 0xa001], [32, 0x10001], [32, 0x18001], [32, 0x1e001],
            [32, 0x1a000], [36, 1], [36, 0x10001], [36, 5], [40, 0x3f000000],
            [40, 0xbf000000], [PREFIX, 0x3f800000]]:
        var bad := world.duplicate()
        bad.encode_u32(pair[0], pair[1])
        if atlas.build(bad, 12, _fetch): return "use_invalid"
    var other := plain.duplicate()
    other.encode_u32(32, 0x0001a001)
    if atlas.build(other, 12, _fetch) or atlas.build_pair(plain, other, 12, _fetch):
        return "use_compact"
    other.encode_u32(4, Cache.Atlas.ACTOR_VERSION)
    if atlas.build_pair(plain, other, 12, _fetch) or not calls.is_empty():
        return "use_actor"
    return ""

func _initialize() -> void:
    var failure := _run()
    if failure.is_empty(): failure = _actor_masks()
    if failure.is_empty(): failure = _inverse_cutout()
    if failure.is_empty(): failure = _repack()
    if failure.is_empty(): failure = _roughness()
    if failure.is_empty(): failure = _material_uses()
    if failure.is_empty(): failure = _invalid_uses()
    if failure.is_empty():
        print("QR_PATH_MATERIALS_OK")
        quit(0)
    else:
        print("QR_PATH_MATERIALS_FAILED ", failure, " ", cache.last_error)
        quit(2)
