"""In-memory IBSP structural checks. Version 47 requires its own entry point.

Renderers must zero unused lightmap UVs on vertex-lit surfaces during decode,
before interpolation. Inspection never modifies the caller's bytes.
"""
from array import array
from dataclasses import dataclass
from math import isfinite
from struct import iter_unpack, unpack_from


@dataclass(frozen=True)
class World:
    """Counts by surface kind. The cluster count is zero without a PVS."""

    surfaces: int
    faces: int
    patches: int
    triangles: int
    flares: int
    clusters: int
    lightmaps: int
    models: int


_ENTITIES, _PLANES, _NODES, _LEAF_BRUSHES = 0, 2, 3, 6
_SHADERS, _LEAVES, _LEAF_SURFACES, _MODELS = 1, 4, 5, 7
_BRUSHES, _SIDES, _FOGS, _GRID, _ADS = 8, 9, 12, 15, 17
_VERTICES, _INDEXES, _SURFACES, _LIGHTMAPS, _VIS = 10, 11, 13, 14, 16
_STRIDES = {
    _SHADERS: 72, _PLANES: 16, _NODES: 36, _LEAVES: 48, _LEAF_SURFACES: 4,
    _LEAF_BRUSHES: 4, _MODELS: 40, _BRUSHES: 12, _SIDES: 8, _VERTICES: 44,
    _INDEXES: 4, _FOGS: 72, _SURFACES: 104, _LIGHTMAPS: 128 * 128 * 3,
    _GRID: 8, _ADS: 128,
}
# Inspection budgets, independent of any engine's allocation rules.
_MAX_BYTES = 128 * 1024 * 1024
_MAX_CLUSTERS = 65536
_MAX_REFERENCES = 4 * 1024 * 1024
_MAX_ENTITY_BYTES = 1024 * 1024
_MAX_DEPTH = 1024
_LIGHTMAP_BY_VERTEX = -3


def _directory(data: bytes, expected: int) -> list[memoryview]:
    if type(data) is not bytes or len(data) < 8 or data[:4] != b"IBSP":
        raise ValueError("invalid world header")
    version, = unpack_from("<i", data, 4)
    if expected == 46 and version == 47:
        raise ValueError("Live disabled")
    if version != expected:
        raise ValueError("unsupported world version")
    header_bytes = 8 + (18 if version == 47 else 17) * 8
    if not header_bytes <= len(data) <= _MAX_BYTES:
        raise ValueError("invalid world size")
    view = memoryview(data)
    lumps = []
    ranges = []
    for slot, (offset, size) in enumerate(iter_unpack("<ii", view[8:header_bytes])):
        if offset < 0 or offset % 4 or size < 0 or offset + size > len(data):
            raise ValueError("invalid lump range")
        if offset < header_bytes and (offset or size):
            raise ValueError("lump inside header")
        if size % _STRIDES.get(slot, 1):
            raise ValueError("incomplete lump record")
        if size:
            ranges.append((offset, offset + size))
        lumps.append(view[offset:offset + size])
    ranges.sort()
    for previous, current in zip(ranges, ranges[1:]):
        if previous[1] > current[0]:
            raise ValueError("overlapping lumps")
    return lumps


def _visibility(vis: memoryview) -> int:
    if not vis:
        return 0
    if len(vis) < 8:
        raise ValueError("incomplete visibility header")
    clusters, row_bytes = unpack_from("<ii", vis)
    if not 1 <= clusters <= _MAX_CLUSTERS or row_bytes * 8 < clusters:
        raise ValueError("invalid visibility dimensions")
    if len(vis) != 8 + clusters * row_bytes:
        raise ValueError("invalid visibility payload")
    return clusters


def _span(start: int, count: int, limit: int) -> None:
    if start < 0 or count < 0 or start + count > limit:
        raise ValueError("invalid record span")


def _entities(data: memoryview) -> None:
    """Check a bounded sequence of braced, quoted key/value pairs without decoding it."""
    if not data:
        return
    if len(data) > _MAX_ENTITY_BYTES or data[-1] != 0:
        raise ValueError("invalid entity string")
    inside = quoted = escaped = needs_value = seen = False
    for byte in data[:-1]:
        if (byte < 32 and byte not in b"\t\r\n") or byte == 127:
            raise ValueError("invalid entity character")
        if quoted:
            if escaped:
                escaped = False
            elif byte == ord("\\"):
                escaped = True
            elif byte == ord('"'):
                quoted = False
                needs_value = not needs_value
        elif byte in b" \t\r\n":
            continue
        elif byte == ord("{") and not inside:
            inside = True
        elif byte == ord("}") and inside and not needs_value:
            inside = False
            seen = True
        elif byte == ord('"') and inside:
            quoted = True
        else:
            raise ValueError("invalid entity syntax")
    if inside or not seen:
        raise ValueError("incomplete entity string")


def _nodes(data: memoryview, planes: int, leaves: int) -> None:
    """Walk the tree iteratively. Negative child IDs encode -(leaf + 1)."""
    if not data:
        return
    count = len(data) // _STRIDES[_NODES]
    visited = bytearray(count)
    stack = [(0, 1)]
    while stack:
        node, depth = stack.pop()
        if visited[node] or depth > _MAX_DEPTH:
            raise ValueError("invalid node tree")
        visited[node] = 1
        plane, front, back = unpack_from("<iii", data, node * _STRIDES[_NODES])
        if not 0 <= plane < planes:
            raise ValueError("invalid node plane")
        for child in (front, back):
            if not -leaves <= child < count:
                raise ValueError("invalid node child")
            if child >= 0:
                stack.append((child, depth + 1))
    if 0 in visited:
        raise ValueError("unreachable node")


def _collision(lumps: list[memoryview], counts: dict[int, int]) -> None:
    for plane in iter_unpack("<4f", lumps[_PLANES]):
        if not all(map(isfinite, plane)):
            raise ValueError("invalid plane")
    _nodes(lumps[_NODES], counts[_PLANES], counts[_LEAVES])
    for brush, in iter_unpack("<i", lumps[_LEAF_BRUSHES]):
        if not 0 <= brush < counts[_BRUSHES]:
            raise ValueError("invalid leaf brush")
    for first, count, shader in iter_unpack("<iii", lumps[_BRUSHES]):
        _span(first, count, counts[_SIDES])
        if not count or not 0 <= shader < counts[_SHADERS]:
            raise ValueError("invalid brush")
    for plane, shader in iter_unpack("<ii", lumps[_SIDES]):
        if not 0 <= plane < counts[_PLANES] or not 0 <= shader < counts[_SHADERS]:
            raise ValueError("invalid brush side")
    for name, brush, side in iter_unpack("<64sii", lumps[_FOGS]):
        if b"\0" not in name or not -1 <= brush < counts[_BRUSHES]:
            raise ValueError("invalid fog")
        sides = 0 if brush < 0 else unpack_from("<i", lumps[_BRUSHES], 12 * brush + 4)[0]
        if not -1 <= side < sides:
            raise ValueError("invalid fog side")


def inspect_world(data: bytes) -> World:
    """Inspect version 46 on any thread, borrowing bytes and returning detached counts.

    Raise ValueError with input-independent messages on malformed or unsupported
    records. No geometry, shader text, collision or visibility semantics are inferred.
    """
    return _inspect(_directory(data, 46))


def inspect_47(data: bytes) -> World:
    """Explicit version 47 probe with the same lifetime and errors as inspect_world.

    Check the extra record stride only. No unlisted bytes or ad payloads are read.
    """
    return _inspect(_directory(data, 47))


def _inspect(lumps: list[memoryview]) -> World:
    counts = {i: len(lump) // _STRIDES.get(i, 1) for i, lump in enumerate(lumps)}
    if not counts[_LEAVES] or not counts[_MODELS] or not counts[_SURFACES]:
        raise ValueError("missing world records")
    if max(counts[_LEAF_SURFACES], counts[_INDEXES], counts[_LEAF_BRUSHES]) > _MAX_REFERENCES:
        raise ValueError("too many references")
    _entities(lumps[_ENTITIES])
    _collision(lumps, counts)
    clusters = _visibility(lumps[_VIS])
    for cluster, first, count, brush, brushes in iter_unpack("<i28x4i", lumps[_LEAVES]):
        if not -1 <= cluster < (clusters or _MAX_CLUSTERS):
            raise ValueError("invalid leaf cluster")
        _span(first, count, counts[_LEAF_SURFACES])
        _span(brush, brushes, counts[_LEAF_BRUSHES])
    # Validate the table once, even when many leaves share a span.
    for surface, in iter_unpack("<i", lumps[_LEAF_SURFACES]):
        if not 0 <= surface < counts[_SURFACES]:
            raise ValueError("invalid leaf surface")
    for model in iter_unpack("<6f4i", lumps[_MODELS]):
        if not all(map(isfinite, model[:6])):
            raise ValueError("invalid model bounds")
        first, count, brush, brushes = model[6:]
        _span(first, count, counts[_SURFACES])
        _span(brush, brushes, counts[_BRUSHES])
    for name, in iter_unpack("<64s8x", lumps[_SHADERS]):
        if b"\0" not in name:
            raise ValueError("unterminated shader name")
    # Each span contributes two endpoints. Prefix sums give the number of users
    # of each kind per vertex, independent of surface order and overlap.
    by_vertex = array("i", [0]) * (counts[_VERTICES] + 1)
    other = array("i", [0]) * (counts[_VERTICES] + 1)
    kinds = [0] * 5
    # Shared index ranges must not turn a small input into a quadratic scan.
    remaining = min(4 * counts[_INDEXES], _MAX_REFERENCES)
    for record in iter_unpack("<12i12f2i", lumps[_SURFACES]):
        shader, fog, kind, vertex, vertices, first, indexes, lightmap = record[:8]
        if not 0 <= shader < counts[_SHADERS]:
            raise ValueError("invalid surface shader")
        if not -1 <= fog < counts[_FOGS]:
            raise ValueError("invalid surface fog")
        if not all(map(isfinite, record[12:24])):
            raise ValueError("invalid surface vectors")
        if not 1 <= kind <= 4:
            raise ValueError("unsupported surface kind")
        if lightmap != _LIGHTMAP_BY_VERTEX and not -1 <= lightmap < counts[_LIGHTMAPS]:
            raise ValueError("invalid lightmap")
        if lightmap >= 0:
            x, y, width, height = record[8:12]
            _span(x, width, 128)
            _span(y, height, 128)
        _span(vertex, vertices, counts[_VERTICES])
        _span(first, indexes, counts[_INDEXES])
        users = by_vertex if lightmap == _LIGHTMAP_BY_VERTEX else other
        users[vertex] += 1
        users[vertex + vertices] -= 1
        if indexes % 3 or (kind in (1, 3) and (vertices < 3 or indexes < 3)):
            raise ValueError("invalid triangle list")
        if kind == 2:
            width, height = record[24:26]
            if (not 3 <= width <= 31 or not 3 <= height <= 31
                    or width % 2 == 0 or height % 2 == 0 or width * height != vertices):
                raise ValueError("invalid patch grid")
        remaining -= indexes
        if remaining < 0:
            raise ValueError("index visit limit exceeded")
        for index, in iter_unpack("<i", lumps[_INDEXES][4 * first:4 * (first + indexes)]):
            if not 0 <= index < vertices:
                raise ValueError("invalid relative index")
        kinds[kind] += 1
    vertex_lit = other_users = 0
    for i, fields in enumerate(iter_unpack("<10f4x", lumps[_VERTICES])):
        vertex_lit += by_vertex[i]
        other_users += other[i]
        if not all(map(isfinite, fields)):
            if not vertex_lit or other_users or not all(map(isfinite, fields[:5] + fields[7:])):
                raise ValueError("invalid vertex")
    return World(counts[_SURFACES], *kinds[1:], clusters, counts[_LIGHTMAPS], counts[_MODELS])
