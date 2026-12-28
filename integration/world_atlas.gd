# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# Main thread. Borrow immutable packets and the synchronous transport callback
# only during build() or build_pair(). Retain the successful outputs as
# immutable values through upload. Failure discards all previous outputs.
const VERSION := 0x51525701
const STATIC_VERSION := 0x51525702
const ACTOR_VERSION := 0x51525703
const ACTOR_UNLIT := 7
const ACTOR_MASK := 0xc000 # Actor v3 only. Bit 14 is a cover ID bit in static snapshots.
const UV_BYTES := 32
const MAX_TRIANGLES := 1048576
const MAX_MATERIALS := 8192
const PREFIX := 32 + MAX_MATERIALS * 16
const STATIC_PREFIX := PREFIX + MAX_MATERIALS * UV_BYTES
const TEXTURE_SLOTS := 8192
const OVERLAY_MASK := 0x7ffc # Static material bits 2..14 hold a second texture ID.
const BASE_UV := 0x8000 # With a cover, select paired rotation v1.
const LIGHT_ONLY := 0x8003 # Static v2 additive area source with no visible surface.
const POOL_BYTES := 256 * 1024 * 1024
const MAX_SIDE := 8192

var world := PackedByteArray()
var actors := PackedByteArray()
var materials := PackedByteArray()
var uv := PackedByteArray()
var atlas: Image
var last_error := ""

class Tile:
    var id: int
    var image: Image
    var edge_clamp := false
    var solid_black := false
    var size: Vector2i
    var origin: Vector2i

func _fail(reason: String) -> bool:
    world = PackedByteArray()
    actors = PackedByteArray()
    materials = PackedByteArray()
    uv = PackedByteArray()
    atlas = null
    last_error = reason
    return false

# Static v2 reuses the sky low word only with positive emission. The
# background still lights the scene when its visible glow is drawn separately.
static func _separate_emission(flags: int) -> bool:
    return (flags & 0xffff) == 3 and (flags >> 16) > 0

static func _light_only(flags: int) -> bool:
    return (flags & 0xffff) == LIGHT_ONLY and (flags >> 16) > 0

static func _valid_material(packet: PackedByteArray, pos: int, moving := false) -> bool:
    var id := packet.decode_u32(pos)
    var flags := packet.decode_u32(pos + 4)
    var cutoff := packet.decode_float(pos + 8)
    var roughness := packet.decode_float(pos + 12)
    if id >= TEXTURE_SLOTS or not (roughness >= 0.0 and roughness <= 1.0):
        return false
    if moving and packet.decode_u32(4) == ACTOR_VERSION:
        flags &= ~ACTOR_MASK
        if flags == ACTOR_UNLIT: return id > 0 and cutoff == 0.0
    if flags == 3:
        return not moving and id == 0 and cutoff == 0.0 and roughness == 1.0
    if flags & 2:
        return (not moving and packet.decode_u32(4) == STATIC_VERSION and id > 0 and cutoff == 0.0
            and (_separate_emission(flags) or _light_only(flags)))
    if (flags & BASE_UV) and (moving or packet.decode_u32(4) != STATIC_VERSION
            or id == 0 or ((flags & OVERLAY_MASK) and
                ((flags >> 16) != 0 or ((flags & OVERLAY_MASK) >> 2) == id))):
        return false
    if (flags & OVERLAY_MASK) and (moving or id == 0 or cutoff != 0.0):
        return false
    return ((flags == 0 or (flags & 1) == 1)
        and (id != 0 or ((flags & 1) == 1 and cutoff == 0.0))
        and cutoff >= 0.0 and cutoff <= 1.0)

static func _decode(data: PackedByteArray) -> Image:
    if data.size() < 20:
        return null
    var w := data.decode_u32(0)
    var h := data.decode_u32(4)
    if (w < 1 or w > MAX_SIDE or h < 1 or h > MAX_SIDE
            or data.size() != 16 + w * h * 4
            or data.decode_u32(8) > 1 or data.decode_u32(12) > 1):
        return null
    return Image.create_from_data(w, h, false, Image.FORMAT_RGBA8, data.slice(16))

# Some voids use solid black geometry. Inspect the entire decoded tile
# once in bounded chunks. No threshold or filtered samples are involved.
static func _opaque_black(data: PackedByteArray) -> bool:
    const BLACK := -16777216 # Signed little-endian RGBA (0, 0, 0, 255).
    const CHUNK := 65536
    if data.decode_s32(16) != BLACK: return false
    for start in range(16, data.size(), CHUNK):
        var end := mini(start + CHUNK, data.size())
        var pixels := data.slice(start, end).to_int32_array()
        if pixels.count(BLACK) != ((end - start) >> 2): return false
    return true

static func _before(a: Tile, b: Tile) -> bool:
    if a.size.y != b.size.y:
        return a.size.y > b.size.y
    if a.size.x != b.size.x:
        return a.size.x > b.size.x
    return a.id < b.id

# Descending height makes the first image on each shelf its tallest.
# Retry at wider row limits if needed. Never resize or crop an image.
static func _layout(tiles: Array[Tile], width: int) -> Vector2i:
    var x := 0
    var y := 0
    var extent := Vector2i.ZERO
    for tile in tiles:
        if x + tile.size.x > width:
            x = 0
            y = extent.y
        if y + tile.size.y > MAX_SIDE:
            return Vector2i.ZERO
        tile.origin = Vector2i(x, y)
        x += tile.size.x
        extent.x = maxi(extent.x, x)
        extent.y = maxi(extent.y, y + tile.size.y)
    return extent

# Only call on a complete header. Actors and legacy snapshots share the compact prefix.
static func prefix(packet: PackedByteArray) -> int:
    return STATIC_PREFIX if packet.decode_u32(4) == STATIC_VERSION else PREFIX

static func _valid_uv(packet: PackedByteArray, index: int) -> bool:
    var start := PREFIX + index * UV_BYTES
    var flags := packet.decode_u32(36 + index * 16)
    if _light_only(flags):
        # Bit 15 belongs to the material class. Require an all-zero record.
        for p in range(start, start + UV_BYTES, 4):
            if packet.decode_u32(p) != 0: return false
        return true
    var active := false
    for p in range(start, start + UV_BYTES, 4):
        var value := packet.decode_float(p)
        if not is_finite(value) or absf(value) > 4096.0:
            return false
        active = active or value != 0.0
    if (flags & BASE_UV) and (flags & OVERLAY_MASK):
        # Both layers share one sine envelope. Bound its reciprocal.
        return packet.decode_float(start + 8) - absf(packet.decode_float(start + 12)) >= 0.125
    # A cover may have a stationary or animated base. Otherwise require an exact match.
    return (flags & OVERLAY_MASK) != 0 or active == ((flags & BASE_UV) != 0)

func _validate(packet: PackedByteArray, generation: int, moving := false) -> bool:
    if packet.size() < PREFIX: return _fail("world_header")
    var start := prefix(packet)
    var version := packet.decode_u32(4)
    if (packet.decode_u32(0) != 3 or (version != VERSION and version != (ACTOR_VERSION if moving else STATIC_VERSION))
            or generation <= 0 or packet.decode_u32(8) != generation):
        return _fail("world_header")
    var triangles := packet.decode_u32(12)
    var count := packet.decode_u32(16)
    var surfaces := packet.decode_u32(20)
    if (triangles < 1 or triangles > MAX_TRIANGLES or packet.size() != start + triangles * 120
            or count < 1 or count > MAX_MATERIALS or surfaces < 1
            or packet.decode_u32(24) + packet.decode_u32(28) > surfaces):
        return _fail("world_counts")
    for i in count:
        if start == STATIC_PREFIX and not _valid_uv(packet, i):
            return _fail("world_uv")
        if not _valid_material(packet, 32 + i * 16, moving):
            return _fail("world_material")
    # Validate local indices before rebasing. PathScene checks numeric ranges before upload.
    for p in range(start + 20, packet.size(), 120):
        var index := packet.decode_u32(p)
        if index >= count or packet.decode_u32(p + 40) != index or packet.decode_u32(p + 80) != index:
            return _fail("world_index")
    return true

func build(packet: PackedByteArray, generation: int, fetch: Callable) -> bool:
    return build_pair(packet, PackedByteArray(), generation, fetch)

# Both packets address the same texture slots but have independent material
# tables. Only actor material indices change. Empty moving bytes mean no actors.
func build_pair(packet: PackedByteArray, moving: PackedByteArray, generation: int,
        fetch: Callable) -> bool:
    if not _validate(packet, generation):
        return false
    var base := packet.decode_u32(16)
    var count := base
    var table := packet.slice(32, 32 + base * 16)
    if not moving.is_empty():
        if not _validate(moving, generation, true):
            return false
        var extra := moving.decode_u32(16)
        table.append_array(moving.slice(32, 32 + extra * 16))
        count += extra
    if table.size() != count * 16:
        return _fail("material_table")
    if not _build_atlas(table, count, base, fetch):
        return false

    var start := prefix(packet)
    uv = packet.slice(PREFIX, PREFIX + base * UV_BYTES) if start == STATIC_PREFIX else PackedByteArray()
    if uv.resize(count * UV_BYTES) != OK: return _fail("world_uv_size")
    # Newly allocated bytes must not animate actors or legacy materials.
    for p in range(base * UV_BYTES if start == STATIC_PREFIX else 0, uv.size(), 4):
        uv.encode_u32(p, 0)
    world = packet.slice(start)
    if world.size() != packet.size() - start:
        return _fail("world_size")
    actors = PackedByteArray()
    if not moving.is_empty():
        actors = moving.slice(PREFIX)
        if actors.size() != moving.size() - PREFIX:
            return _fail("actor_size")
        for p in range(20, actors.size(), 40):
            actors.encode_u32(p, base + actors.decode_u32(p))
    last_error = ""
    return true

func _build_atlas(table: PackedByteArray, count: int, base: int, fetch: Callable) -> bool:
    var tiles: Array[Tile] = []
    var lookup: Dictionary[int, Tile] = {}
    var remaining := POOL_BYTES
    var area := 0
    var widest := 1
    for i in count:
        var overlay := (table.decode_u32(i * 16 + 4) & OVERLAY_MASK) >> 2 if i < base else 0
        for layer in (2 if overlay else 1):
            var id := overlay if layer else table.decode_u32(i * 16)
            if lookup.has(id):
                continue
            var tile := Tile.new()
            tile.id = id
            if id == 0:
                # Approximate opaque surface without a diffuse source.
                tile.image = Image.create_from_data(1, 1, false, Image.FORMAT_RGBA8,
                        PackedByteArray([255, 255, 255, 255]))
            else:
                if not fetch.is_valid():
                    return _fail("texture_fetch")
                var data: Variant = fetch.call(id)
                if not data is PackedByteArray or data.size() > remaining:
                    return _fail("texture_data")
                remaining -= data.size()
                tile.image = _decode(data)
                if tile.image != null:
                    tile.edge_clamp = data.decode_u32(8) == 1
                    tile.solid_black = _opaque_black(data)
            if tile.image == null or tile.image.is_empty():
                return _fail("texture_image")
            tile.size = tile.image.get_size()
            widest = maxi(widest, tile.size.x)
            area += tile.size.x * tile.size.y
            tiles.append(tile)
            lookup[id] = tile

    tiles.sort_custom(_before)
    var width := nearest_po2(maxi(widest, ceili(sqrt(float(area)))))
    var extent := _layout(tiles, width)
    while extent == Vector2i.ZERO and width < MAX_SIDE:
        width *= 2
        extent = _layout(tiles, width)
    if extent == Vector2i.ZERO:
        return _fail("atlas_size")
    # Each mip-zero tap clamps or wraps within one tile.
    atlas = Image.create_empty(extent.x, extent.y, false, Image.FORMAT_RGBA8)
    if atlas == null or atlas.is_empty():
        return _fail("atlas_image")
    atlas.fill(Color.TRANSPARENT)
    for tile in tiles:
        atlas.blit_rect(tile.image, Rect2i(Vector2i.ZERO, tile.size), tile.origin)

    materials = PackedByteArray()
    if materials.resize(count * 48) != OK:
        return _fail("material_size")
    materials.fill(0) # No baked light contribution.
    for i in count:
        var src := i * 16
        var dst := i * 48
        var tile := lookup[table.decode_u32(src)]
        # Map compiler intensities are relative. This scale is provisional.
        var flags := table.decode_u32(src + 4)
        var emission := float(flags >> 16) / 128.0
        # Treat both separate glow classes as diffuse exitance. Convert it
        # to radiance for traced light only. The native draw owns the glow.
        if _light_only(flags) or _separate_emission(flags): emission /= PI
        for channel in 3:
            materials.encode_float(dst + 16 + channel * 4, emission)
            materials.encode_float(dst + channel * 4, 1.0)
        materials.encode_float(dst + 12, table.decode_float(src + 8))
        materials.encode_float(dst + 28, table.decode_float(src + 12))
        # MAX_SIDE fits each 14-bit component. The upper pair of bits
        # records overlay presence and addressing without growing the record.
        var x := tile.origin.x
        var y := tile.origin.y
        var w := tile.size.x | (0x80000000 if tile.edge_clamp else 0)
        var h := tile.size.y | (0x80000000 if flags == 3 else 0)
        if i >= base:
            # Pack visibility and primary lighting outside the 14-bit tile origin.
            x |= (flags & ACTOR_MASK) << 16
            if (flags & ~ACTOR_MASK) == ACTOR_UNLIT: x |= 0x4000
        elif flags == 0 and table.decode_float(src + 8) == 0.0 and tile.solid_black:
            # Only exact opaque static bases. Actors, cutouts, animation,
            # emitters and layered materials keep their original response.
            x |= 0x8000
        elif _light_only(flags):
            y |= 0x4000
        elif flags & BASE_UV:
            y |= 0x8000 if flags & OVERLAY_MASK else 0x40000000
        elif _separate_emission(flags):
            y |= 0x80000000
        var overlay := (flags & OVERLAY_MASK) >> 2 if i < base else 0
        if overlay:
            var top := lookup[overlay]
            x |= top.origin.x << 16
            y |= top.origin.y << 16
            w |= (top.size.x << 16) | 0x40000000
            h |= (top.size.y << 16) | (0x40000000 if top.edge_clamp else 0)
        materials.encode_u32(dst + 32, x)
        materials.encode_u32(dst + 36, y)
        materials.encode_u32(dst + 40, w)
        materials.encode_u32(dst + 44, h)
    return true
