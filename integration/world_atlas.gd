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
const USE_TAG := 0xa000 # Static v2 only. Bits 16..31 hold a nonzero use ID.
const IMAGE_MASK := TEXTURE_SLOTS - 1
const OVERLAY_MASK := 0x7ffc # Static material bits 2..14 hold a second texture ID.
const BASE_UV := 0x8000 # With a cover, select paired rotation v1.
const PLANAR_MIRROR := 2 # Static v2, no base texture or emission.
const LIGHT_ONLY := 0x8003 # Static v2 additive area source with no visible surface.
const POOL_BYTES := 256 * 1024 * 1024
const MAX_SIDE := 8192
const ROUGHNESS_TILE := 0x8000 # GPU width bit 15, never a transport flag.
const NORMAL_TILE := 0x8000 # Height bit 15, interleaved tangent XY in BA.
const METALLIC_TILE := 0x4000 # GPU height bit 14, opt in to green on a roughness tile.
const MAX_WALL_TRIANGLES := 32768
const FULL_REPEAT := 1.0 - 0.00001
const MIN_PHASE_JUMP := 1.0 / 16.0
const UV_EPSILON := 0.000002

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
    var has_metallic := false
    var has_normal := false
    var size: Vector2i
    var origin: Vector2i

# One immutable image and its rectangles. No decoded tile images or links
# to earlier generations survive publication.
class PackedTiles:
    var generation: int
    var image: Image
    var lookup: Dictionary[int, Tile] = {}
    var has_roughness := false

var packed_tiles: PackedTiles

func _fail(reason: String) -> bool:
    world = PackedByteArray()
    actors = PackedByteArray()
    materials = PackedByteArray()
    uv = PackedByteArray()
    atlas = null
    packed_tiles = null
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
    if not (roughness >= 0.0 and roughness <= 1.0):
        return false
    if id >= TEXTURE_SLOTS:
        # Only the producer can establish opaque coverage across all stages.
        # _valid_uv checks that the tagged slot has no transform.
        return (not moving and packet.decode_u32(4) == STATIC_VERSION
                and (id & 0xe000) == USE_TAG and (id >> 16) != 0 and (id & IMAGE_MASK) != 0
                and flags == 0 and cutoff == 0.0)
    if moving and packet.decode_u32(4) == ACTOR_VERSION:
        flags &= ~ACTOR_MASK
        if flags == ACTOR_UNLIT: return id > 0 and cutoff == 0.0
    # Inverse cutout v1 keeps the original texture alpha. Actor visibility
    # is independent. Legacy packets and all special materials reject it.
    if cutoff == -0.5:
        return (packet.decode_u32(4) == (ACTOR_VERSION if moving else STATIC_VERSION)
                and id > 0 and flags == 0)
    if flags == PLANAR_MIRROR:
        return (not moving and packet.decode_u32(4) == STATIC_VERSION
                and id == 0 and cutoff == 0.0 and roughness == 0.0)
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
    if moving and ClassDB.class_exists(&"QRActorPacketV1"):
        var valid: Variant = ClassDB.class_call_static(&"QRActorPacketV1", &"indices", packet, start, count)
        if not valid is bool or not valid:
            return _fail("world_index")
        return true
    for p in range(start + 20, packet.size(), 120):
        var index := packet.decode_u32(p)
        if index >= count or packet.decode_u32(p + 40) != index or packet.decode_u32(p + 80) != index:
            return _fail("world_index")
    return true

func build(packet: PackedByteArray, generation: int, fetch: Callable) -> bool:
    return build_pair(packet, PackedByteArray(), generation, fetch)

# Both packets address the same texture slots but have independent material
# tables. Only actor material indices change. Empty moving bytes mean no actors.
# Only pass previous for an extension of the same map with its already
# aligned vertices. Texture IDs are immutable until the transport resets.
func build_pair(packet: PackedByteArray, moving: PackedByteArray, generation: int,
        fetch: Callable, previous: PackedTiles = null, roughness_source := Callable(),
        material_use_source := Callable()) -> bool:
    if previous != null and (previous == packed_tiles or previous.generation != generation
            or previous.image == null or previous.image.is_empty()):
        return _fail("texture_source")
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
    if not _build_atlas(table, count, base, fetch, previous, packet,
            roughness_source, material_use_source):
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
    if previous == null and start == STATIC_PREFIX and world.size() >= 4 * 120:
        _align_walls(table, base)
    actors = PackedByteArray()
    if not moving.is_empty():
        actors = moving.slice(PREFIX)
        if actors.size() != moving.size() - PREFIX:
            return _fail("actor_size")
        for p in range(20, actors.size(), 40):
            actors.encode_u32(p, base + actors.decode_u32(p))
    packed_tiles.generation = generation
    last_error = ""
    return true

# A rectangular wall can have extra vertices on either horizontal boundary.
# Each triangle links two bottom-to-top edges. Diagonals stay inside a panel.
class Wall:
    var pos: int
    var material: int
    var normal: Vector2
    var direction: Vector2
    var slope: float
    var v: Vector2
    var first: PackedVector3Array
    var last: PackedVector3Array
    var first_u: Vector2
    var last_u: Vector2
    var previous := -1
    var following := -1
    var stacked := false
    var shift := Vector2.ZERO

func _point(p: int) -> Vector3:
    return Vector3(world.decode_float(p), world.decode_float(p + 4), world.decode_float(p + 8))

# Each triplet starts at the odd-height corner, followed by the opposite
# edge in winding order. Only expand strips near a possible phase jump.
func _wall(odd: int, a: int, b: int) -> Wall:
    var p := mini(odd, mini(a, b))
    var v := world.decode_float(a + 16)
    var other := world.decode_float(odd + 16)
    if (not (absf(v - world.decode_float(b + 16)) <= UV_EPSILON) or not is_finite(other)
            or absf(v) > 4096.0 or absf(other) > 4096.0): return null
    var corner := _point(odd)
    var low := corner.z < world.decode_float(a + 8)
    if not low:
        var swap := a
        a = b
        b = swap
    var left := _point(a)
    var right := _point(b)
    var n := _point(p + 28)
    if (not n.is_normalized() or n != _point(p + 68) or n != _point(p + 108)
            or not left.is_finite() or not right.is_finite() or not corner.is_finite()):
        return null
    var width := left.distance_to(right)
    if width == 0.0: return null
    var axis := (right - left) / width
    var across := corner - left
    var u := world.decode_float(a + 12)
    var end := world.decode_float(b + 12)
    var tip := world.decode_float(odd + 12)
    var slope := (end - u) / width
    if (absf(axis.dot(n)) > 0.00001 or absf(across.dot(n)) > 0.001
            or slope == 0.0 or not is_finite(slope) or not is_finite(tip)
            or absf(u) > 4096.0 or absf(end) > 4096.0 or absf(tip) > 4096.0
            or absf(tip - u - across.dot(axis) * slope) > 0.00001): return null
    var wall := Wall.new()
    wall.pos = p
    wall.material = world.decode_u32(p + 20)
    wall.normal = Vector2(n.x, n.y)
    wall.direction = Vector2(axis.x, axis.y)
    wall.slope = slope
    wall.v = Vector2(other, v) if low else Vector2(v, other)
    wall.first = PackedVector3Array([corner, left] if low else [left, corner])
    wall.last = PackedVector3Array([corner, right] if low else [right, corner])
    wall.first_u = Vector2(tip, u) if low else Vector2(u, tip)
    wall.last_u = Vector2(tip, end) if low else Vector2(end, tip)
    return wall

static func _vertical(edge: PackedVector3Array) -> bool:
    return edge[0].x == edge[1].x and edge[0].y == edge[1].y

static func _phase(delta: float) -> float:
    return delta - roundf(delta)

# An intact run needs a single full-width anchor. Equally tiled panels may
# be intentionally offset. Carry both offsets through already aligned strips.
func _align_run(walls: Array[Wall], start: int, size: Vector2i) -> void:
    var index := start
    var first_u := 0.0
    var anchored := false
    var anchor := Vector2.ZERO
    var shift := Vector2.ZERO
    var changed := false
    while index >= 0:
        var wall := walls[index]
        if _vertical(wall.first):
            first_u = wall.first_u.x
        elif index == start: return
        wall.shift = shift
        index = wall.following
        if not _vertical(wall.last):
            if index < 0: return
            continue
        var width := absf(wall.last_u.x - first_u)
        if width >= FULL_REPEAT:
            if anchored: return
            anchored = true
            anchor = shift
        if index < 0: break
        var delta := _phase(wall.last_u.x - walls[index].first_u.x)
        if absf(delta) * size.x <= 1.0: continue
        if absf(delta) < MIN_PHASE_JUMP: return
        shift.x = _phase(shift.x + delta)
        shift.y = _phase(shift.y + wall.v.x - walls[index].v.x)
        changed = true
    if not changed or not anchored: return
    # A shift would open an unexamined seam with the next row. Leave
    # this whole run alone rather than attempting to realign other rows.
    index = start
    while index >= 0:
        if walls[index].stacked and walls[index].shift != anchor: return
        index = walls[index].following
    index = start
    while index >= 0:
        var wall := walls[index]
        var offset := wall.shift - anchor
        if offset != Vector2.ZERO:
            for p in range(wall.pos + 12, wall.pos + 120, 40):
                world.encode_float(p, world.decode_float(p) + _phase(offset.x))
                if offset.y != 0.0:
                    world.encode_float(p + 4, world.decode_float(p + 4) + _phase(offset.y))
        index = wall.following

func _align_walls(table: PackedByteArray, base: int) -> void:
    var sizes: Dictionary[int, Vector2i] = {}
    for i in base:
        var w := materials.decode_u32(i * 48 + 40) & ~ROUGHNESS_TILE
        if (table.decode_u32(i * 16 + 4) == 0 and table.decode_float(i * 16 + 8) == 0.0
                and w > 2 and w <= MAX_SIDE and not (materials.decode_u32(i * 48 + 32) & 0x8000)):
            sizes[i] = Vector2i(w, materials.decode_u32(i * 48 + 44) & ~(METALLIC_TILE | NORMAL_TILE))
    if sizes.is_empty(): return
    # Construct strips only for materials and height bands with a phase jump.
    var edges: Dictionary[Vector4, int] = {}
    var dirty: Dictionary[Vector3, bool] = {}
    var borders: Dictionary[int, Dictionary] = {}
    var candidates := PackedInt32Array()
    for p in range(0, world.size(), 120):
        if world.decode_float(p + 36) != 0.0: continue
        var material := world.decode_u32(p + 20)
        if not sizes.has(material): continue
        var z0 := world.decode_float(p + 8)
        var z1 := world.decode_float(p + 48)
        var z2 := world.decode_float(p + 88)
        var odd := p
        var a := p + 40
        var b := p + 80
        if z0 == z1:
            if z0 == z2: continue
            odd = p + 80
            a = p
            b = p + 40
        elif z0 == z2:
            odd = p + 40
            a = p + 80
            b = p
        elif z1 != z2: continue
        if candidates.size() >= MAX_WALL_TRIANGLES * 3: return
        candidates.append(odd)
        candidates.append(a)
        candidates.append(b)
        if absf(world.decode_float(odd + 16) - world.decode_float(a + 16)) < FULL_REPEAT:
            continue
        var x := world.decode_float(odd)
        var y := world.decode_float(odd + 4)
        var paired := a if world.decode_float(a) == x and world.decode_float(a + 4) == y else b
        if paired == b and (world.decode_float(b) != x or world.decode_float(b + 4) != y): continue
        var edge := Vector4(x, y, minf(z0, minf(z1, z2)), maxf(z0, maxf(z1, z2)))
        var bottom := odd if world.decode_float(odd + 8) == edge.z else paired
        var match_pos: int = edges.get(edge, -1)
        if match_pos < 0:
            edges[edge] = bottom
        elif (world.decode_u32(match_pos + 20) == material
                and absf(_phase(world.decode_float(bottom + 12)
                    - world.decode_float(match_pos + 12))) >= MIN_PHASE_JUMP
                and absf(_phase(world.decode_float(bottom + 16)
                    - world.decode_float(match_pos + 16))) <= 1.0 / sizes[material].y + UV_EPSILON
                and _point(bottom + 28) == _point(match_pos + 28)):
            dirty[Vector3(material, edge.z, edge.w)] = true
            if not borders.has(material): borders[material] = {}
    if dirty.is_empty(): return
    var walls: Array[Wall] = []
    var starts: Dictionary[PackedVector3Array, int] = {}
    var ends: Dictionary[PackedVector3Array, int] = {}
    for i in range(0, candidates.size(), 3):
        var odd := candidates[i]
        var a := candidates[i + 1]
        var b := candidates[i + 2]
        var material := world.decode_u32(odd + 20)
        if not borders.has(material): continue
        # A neighboring row can subdivide the same horizontal edge differently.
        # Match either endpoint with the same plane normal and extension direction.
        # Opposite extensions merely touch at a point.
        var left := _point(a)
        var right := _point(b)
        var z0 := world.decode_float(odd + 8)
        var wall: Wall
        if (dirty.has(Vector3(material, minf(z0, left.z), maxf(z0, left.z)))
                and absf(world.decode_float(odd + 16) - world.decode_float(a + 16)) >= FULL_REPEAT):
            wall = _wall(odd, a, b)
        var row := borders[material]
        var normal := _point(odd + 28)
        for side in 2:
            normal.z = 1.0 if side == 0 else -1.0
            var endpoint := left if (left < right) == (side == 0) else right
            var key := PackedVector3Array([endpoint, normal])
            if row.has(key):
                if row[key] >= 0: walls[row[key]].stacked = true
                if wall != null: wall.stacked = true
            row[key] = walls.size() if wall != null else -1
        if wall == null: continue
        # Leave ambiguous edges disconnected.
        starts[wall.first] = -1 if starts.has(wall.first) else walls.size()
        ends[wall.last] = -1 if ends.has(wall.last) else walls.size()
        walls.append(wall)
    for i in walls.size():
        var a := walls[i]
        var j: int = starts.get(a.last, -1)
        if j < 0 or ends[a.last] != i: continue
        var b := walls[j]
        if (a.material != b.material or a.normal != b.normal
                or not a.direction.is_equal_approx(b.direction)
                or absf(a.slope - b.slope) > 0.00001 * absf(a.slope)
                or not is_equal_approx(a.v.y - a.v.x, b.v.y - b.v.x)): continue
        if _vertical(a.last):
            var tolerance := 1.0 / sizes[a.material].y + UV_EPSILON
            if (absf(_phase(a.v.x - b.v.x)) > tolerance
                    or absf(_phase(a.v.y - b.v.y)) > tolerance): continue
        elif (a.last_u != b.first_u or absf(a.v.x - b.v.x) > UV_EPSILON
                or absf(a.v.y - b.v.y) > UV_EPSILON): continue
        a.following = j
        b.previous = i
    for i in walls.size():
        if walls[i].previous < 0 and walls[i].following >= 0:
            _align_run(walls, i, sizes[walls[i].material])

func _build_atlas(table: PackedByteArray, count: int, base: int, fetch: Callable,
        previous: PackedTiles, packet: PackedByteArray, roughness_source: Callable,
        material_use_source: Callable) -> bool:
    var tiles: Array[Tile] = []
    var lookup: Dictionary[int, Tile] = {}
    var reused := 0
    var remaining := POOL_BYTES
    var area := 0
    var widest := 1
    for i in count:
        var overlay := (table.decode_u32(i * 16 + 4) & OVERLAY_MASK) >> 2 if i < base else 0
        for layer in (2 if overlay else 1):
            var id := overlay if layer else table.decode_u32(i * 16)
            if id >= TEXTURE_SLOTS:
                # Normalize the copied table before color deduplication. The
                # original static packet retains the selector across retries.
                id &= IMAGE_MASK
                table.encode_u32(i * 16, id)
            if lookup.has(id):
                continue
            var tile := Tile.new()
            tile.id = id
            if previous != null and previous.lookup.has(id):
                # _layout mutates origins, so keep the old tile untouched.
                var old := previous.lookup[id]
                tile.size = old.size
                tile.edge_clamp = old.edge_clamp
                tile.solid_black = old.solid_black
                if id != 0:
                    remaining -= 16 + tile.size.x * tile.size.y * 4
                    if remaining < 0: return _fail("texture_data")
                reused += 1
            elif id == 0:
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
            if tile.size == Vector2i.ZERO:
                if tile.image == null or tile.image.is_empty():
                    return _fail("texture_image")
                tile.size = tile.image.get_size()
            widest = maxi(widest, tile.size.x)
            area += tile.size.x * tile.size.y
            tiles.append(tile)
            lookup[id] = tile

    # A response belongs to a material use, even when two uses share color.
    # Negative IDs are atlas-local and can never alias a transport texture.
    var mapped := false
    var by_use := material_use_source.is_valid()
    if (previous.has_roughness if previous != null else (by_use or roughness_source.is_valid())):
        var generation := packet.decode_u32(8)
        for i in base:
            var id := -1 - i
            var image_id := table.decode_u32(i * 16)
            var color := lookup[image_id]
            var flags := table.decode_u32(i * 16 + 4)
            if (not image_id or flags != 0
                    or (color.solid_black and table.decode_float(i * 16 + 8) == 0.0)):
                continue
            var use_id := packet.decode_u32(32 + i * 16) >> 16 if previous == null else 0
            if previous == null and by_use != (use_id != 0): continue
            var tile := Tile.new()
            tile.id = id
            tile.size = color.size
            var cost := tile.size.x * tile.size.y
            if previous != null:
                if not previous.lookup.has(id): continue
                if previous.lookup[id].size != tile.size: return _fail("roughness_size")
                tile.has_metallic = previous.lookup[id].has_metallic
                tile.has_normal = previous.lookup[id].has_normal
                if tile.has_metallic and table.decode_float(i * 16 + 8) != 0.0:
                    return _fail("roughness_material")
                reused += 1
            else:
                var response: Variant = (material_use_source.call(generation, i, image_id, tile.size, use_id)
                        if by_use else roughness_source.call(generation, i, image_id, tile.size))
                if response == null: continue
                var paired := response is Dictionary
                tile.has_normal = paired and response.has("normal_xy")
                if paired and (response.size() != (3 if tile.has_normal else 2)
                        or not response.has_all(["roughness", "metallic"])):
                    return _fail("roughness_size")
                var red: Variant = response["roughness"] if paired else response
                if not red is PackedByteArray or red.size() != cost:
                    return _fail("roughness_size")
                var green: Variant = response["metallic"] if paired else null
                if paired and (not green is PackedByteArray or green.size() != cost):
                    return _fail("metallic_size")
                # Legacy cutouts can supply roughness alone. A paired map
                # is reserved for ordinary opaque bases without emission.
                if paired and table.decode_float(i * 16 + 8) != 0.0:
                    return _fail("roughness_material")
                var xy: Variant = response["normal_xy"] if tile.has_normal else null
                if tile.has_normal and (not xy is PackedByteArray or xy.size() != 2 * cost):
                    return _fail("normal_size")
                tile.has_metallic = paired
                if 4 * cost > remaining: return _fail("roughness_capacity")
                var bytes: PackedByteArray = red
                var format := Image.FORMAT_R8
                if paired:
                    var stride := 4 if tile.has_normal else 2
                    format = Image.FORMAT_RGBA8 if tile.has_normal else Image.FORMAT_RG8
                    bytes = PackedByteArray()
                    if bytes.resize(stride * cost) != OK: return _fail("roughness_capacity")
                    for pixel in cost:
                        var dst := stride * pixel
                        bytes[dst] = red[pixel]
                        bytes[dst + 1] = green[pixel]
                        if tile.has_normal:
                            bytes[dst + 2] = xy[2 * pixel]
                            bytes[dst + 3] = xy[2 * pixel + 1]
                tile.image = Image.create_from_data(tile.size.x, tile.size.y, false, format, bytes)
                if tile.image == null or tile.image.is_empty(): return _fail("roughness_image")
                tile.image.convert(Image.FORMAT_RGBA8)
            remaining -= 4 * cost
            if remaining < 0: return _fail("roughness_capacity")
            mapped = true
            area += cost
            tiles.append(tile)
            lookup[id] = tile

    if previous != null and reused == tiles.size() and reused == previous.lookup.size():
        # A new material may only change flags, cutoff or roughness.
        atlas = previous.image
        lookup = previous.lookup
    else:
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
            if tile.image != null:
                atlas.blit_rect(tile.image, Rect2i(Vector2i.ZERO, tile.size), tile.origin)
                tile.image = null
            else:
                var source := previous.lookup[tile.id]
                atlas.blit_rect(previous.image, Rect2i(source.origin, tile.size), tile.origin)
    packed_tiles = PackedTiles.new()
    packed_tiles.image = atlas
    packed_tiles.has_roughness = mapped
    packed_tiles.lookup = lookup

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
        elif flags == PLANAR_MIRROR:
            w |= 0x4000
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
        elif mapped and i < base and lookup.has(-1 - i):
            var response := lookup[-1 - i]
            x |= response.origin.x << 16
            y |= response.origin.y << 16
            w |= ROUGHNESS_TILE
            if response.has_metallic: h |= METALLIC_TILE
            if response.has_normal: h |= NORMAL_TILE
        materials.encode_u32(dst + 32, x)
        materials.encode_u32(dst + 36, y)
        materials.encode_u32(dst + 40, w)
        materials.encode_u32(dst + 44, h)
    return true
