# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# MD3 v15 menu contract v1. No scene or file access. Either call can run on
# any thread with immutable inputs. The caller owns the model and each sample.
# Keep the model (including packed arrays) unchanged between calls. Failure
# returns {} so the menu can fall back to a portrait.
const IDP3 := 0x33504449
const HEADER := 108
const FRAME := 56
const TAG := 112
const MAX_BYTES := 8 * 1024 * 1024
const MAX_VERTICES := 8192
const MAX_TRIANGLES := 16384

# Offsets are relative to the containing header. Some exporters put shaders
# before triangles. Check all nonempty ranges for overlap in either order.
static func _section(used: Array[Vector2i], start: int, length: int, limit: int) -> bool:
    if length == 0 and start == 0:
        return true
    if start < HEADER or start % 4 != 0 or start + length > limit:
        return false
    if length > 0:
        for span in used:
            if start < span.y and start + length > span.x:
                return false
        used.append(Vector2i(start, start + length))
    return true

static func _name(data: PackedByteArray, pos: int) -> String:
    for i in 64:
        var c := data[pos + i]
        if c == 0:
            return data.slice(pos, pos + i).get_string_from_ascii().to_lower()
        if c < 32 or c > 126:
            break
    return ""

static func _vector(data: PackedByteArray, pos: int) -> Vector3:
    return Vector3(data.decode_float(pos), data.decode_float(pos + 4), data.decode_float(pos + 8))

static func _tags(data: PackedByteArray, count: int, frame: int) -> Dictionary:
    var tags := {}
    for i in count:
        var pos := (frame * count + i) * TAG
        var key := _name(data, pos)
        if key.is_empty() or tags.has(key):
            return {}
        var origin := _vector(data, pos + 64)
        # Each successive vector is one local axis, not a row.
        var axes := Basis(_vector(data, pos + 76), _vector(data, pos + 88), _vector(data, pos + 100))
        # Leave room for transform composition. Reject degenerate axes and
        # extreme finite values that would overflow single-precision products.
        if not origin.is_finite() or origin.length_squared() > 65536.0 * 65536.0:
            return {}
        # A reflection or shear cannot be interpolated as a rigid joint.
        if not axes.is_finite() or absf(axes.determinant() - 1.0) > 0.02:
            return {}
        for axis in 3:
            if absf(axes[axis].length_squared() - 1.0) > 0.02:
                return {}
            if absf(axes[axis].dot(axes[(axis + 1) % 3])) > 0.02:
                return {}
        tags[key] = Transform3D(axes.orthonormalized(), origin)
    return tags

static func _surface(data: PackedByteArray, base: int, frames: int) -> Dictionary:
    var key := _name(data, base + 4)
    if key.right(2) in ["_0", "_1", "_2"]:
        key = key.left(-2)
    if key.is_empty() or data.decode_s32(base + 72) != frames:
        return {}
    var shaders := data.decode_s32(base + 76)
    var vertices := data.decode_s32(base + 80)
    var triangles := data.decode_s32(base + 84)
    if shaders < 0 or shaders > 256 or vertices < 3 or vertices > 4096 or triangles < 1 or triangles > 8192:
        return {}
    var faces := data.decode_s32(base + 88)
    var materials := data.decode_s32(base + 92)
    var coords := data.decode_s32(base + 96)
    var xyz := data.decode_s32(base + 100)
    var end := data.decode_s32(base + 104)
    var used: Array[Vector2i] = []
    if not _section(used, faces, triangles * 12, end) or not _section(used, materials, shaders * 68, end):
        return {}
    if not _section(used, coords, vertices * 8, end) or not _section(used, xyz, frames * vertices * 8, end):
        return {}
    var indices := PackedInt32Array()
    indices.resize(triangles * 3)
    for i in indices.size():
        var index := data.decode_s32(base + faces + i * 4)
        if index < 0 or index >= vertices:
            return {}
        indices[i] = index
    var uv := PackedVector2Array()
    uv.resize(vertices)
    for i in vertices:
        var pos := base + coords + i * 8
        var st := Vector2(data.decode_float(pos), data.decode_float(pos + 4))
        if not st.is_finite() or st.length_squared() > 65536.0 * 65536.0:
            return {}
        uv[i] = st
    return {"name": key, "indices": indices, "uv": uv,
            "_xyz": data.slice(base + xyz, base + xyz + frames * vertices * 8)}

static func parse(data: PackedByteArray) -> Dictionary:
    if data.size() < HEADER or data.size() > MAX_BYTES or data.decode_u32(0) != IDP3:
        return {}
    if data.decode_s32(4) != 15 or data.decode_s32(104) != data.size():
        return {}
    var frames := data.decode_s32(76)
    var sockets := data.decode_s32(80)
    var parts := data.decode_s32(84)
    if frames < 1 or frames > 1024 or sockets < 0 or sockets > 16 or parts < 1 or parts > 32:
        return {}
    var bounds := data.decode_s32(92)
    var attachments := data.decode_s32(96)
    var base := data.decode_s32(100)
    var used: Array[Vector2i] = []
    if base < HEADER or base > data.size() or base % 4 != 0:
        return {}
    if not _section(used, bounds, frames * FRAME, base) or not _section(used, attachments, frames * sockets * TAG, base):
        return {}
    var tags := data.slice(attachments, attachments + frames * sockets * TAG)
    for frame in frames:
        for i in 10:
            if not is_finite(data.decode_float(bounds + frame * FRAME + i * 4)):
                return {}
        if sockets > 0 and _tags(tags, sockets, frame).size() != sockets:
            return {}
    var surfaces: Array[Dictionary] = []
    var vertices := 0
    var triangles := 0
    for i in parts:
        if base + HEADER > data.size() or data.decode_u32(base) != IDP3:
            return {}
        var length := data.decode_s32(base + 104)
        if length < HEADER or length % 4 != 0 or base + length > data.size():
            return {}
        vertices += data.decode_s32(base + 80)
        triangles += data.decode_s32(base + 84)
        if vertices > MAX_VERTICES or triangles > MAX_TRIANGLES:
            return {}
        var surface := _surface(data, base, frames)
        if surface.is_empty():
            return {}
        surfaces.append(surface)
        base += length
    if base != data.size():
        return {}
    return {"frames": frames, "surfaces": surfaces, "_tags": tags, "_sockets": sockets}

# Vertices remain in game units (+X forward, +Y left, +Z up). Preserve the
# original normals, triangle order and texture coordinates for the presenter.
static func sample(model: Dictionary, frame: int) -> Dictionary:
    if not model.get("frames") is int or not model.get("surfaces") is Array:
        return {}
    if not model.get("_sockets") is int or not model.get("_tags") is PackedByteArray:
        return {}
    var frames: int = model.frames
    var sockets: int = model._sockets
    var parts: Array = model.surfaces
    if frames < 1 or frames > 1024 or frame < 0 or frame >= frames or parts.is_empty() or parts.size() > 32:
        return {}
    if sockets < 0 or sockets > 16 or model._tags.size() != frames * sockets * TAG:
        return {}
    var tags := _tags(model._tags, sockets, frame)
    if tags.size() != sockets:
        return {}
    var surfaces: Array[Dictionary] = []
    var total := 0
    for part in parts:
        if not part is Dictionary or not part.get("_xyz") is PackedByteArray or not part.get("uv") is PackedVector2Array:
            return {}
        var data: PackedByteArray = part._xyz
        var count: int = part.uv.size()
        total += count
        if count < 3 or count > 4096 or total > MAX_VERTICES or data.size() != frames * count * 8:
            return {}
        var vertices := PackedVector3Array()
        var normals := PackedVector3Array()
        vertices.resize(count)
        normals.resize(count)
        for i in count:
            var pos := (frame * count + i) * 8
            vertices[i] = Vector3(data.decode_s16(pos), data.decode_s16(pos + 2), data.decode_s16(pos + 4)) / 64.0
            var polar := data[pos + 6] * (TAU / 255.0)
            var azimuth := data[pos + 7] * (TAU / 255.0)
            var radial := sin(polar)
            normals[i] = Vector3(radial * cos(azimuth), radial * sin(azimuth), cos(polar))
        surfaces.append({"vertices": vertices, "normals": normals})
    return {"tags": tags, "surfaces": surfaces}
