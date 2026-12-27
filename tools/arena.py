"""Relay, an original in-memory training court. All distances are engine units."""
from struct import pack, pack_into


Point = tuple[int, int, int]
Box = tuple[Point, Point]
RGB = tuple[int, int, int]
_LOW, _HIGH = (-800, -608, -32), (800, 608, 416)
_SHELL = (
    (_LOW, (800, 608, 0)),
    ((-800, -608, 384), _HIGH),
    ((-800, -608, 0), (-768, 608, 384)),
    ((768, -608, 0), (800, 608, 384)),
    ((-768, -608, 0), (768, -576, 384)),
    ((-768, 576, 0), (768, 608, 384)),
)
_STAIRS = (
    ((-768, -576, 0), (768, -448, 32)),
    ((-768, -448, 0), (768, -384, 16)),
    ((-768, 384, 0), (768, 448, 16)),
    ((-768, 448, 0), (768, 576, 32)),
)
_PAD = ((-112, -112, 0), (112, 112, 16))
_RELAYS = tuple(((x - 48, y - 48, 0), (x + 48, y + 48, 128))
                for x in (-272, 272) for y in (-240, 240))


def solids() -> tuple[Box, ...]:
    """Return immutable (minimum, maximum) bounds for all collision brushes."""
    return (*_SHELL, *_STAIRS, _PAD, *_RELAYS)


def _entities() -> bytes:
    entries = [dict(classname="worldspawn", message="Relay", gridsize="64 64 128")]
    for x, y, angle in ((-608, -320, 28), (608, 320, 208),
                        (-608, 320, 332), (608, -320, 152)):
        entries.append(dict(classname="info_player_deathmatch",
                            origin=f"{x} {y} 32", angle=str(angle)))
    entries.append(dict(classname="info_player_intermission",
                        origin="-676 0 230", angles="16 0 0"))
    for name, x, y, z in (
        ("weapon_rocketlauncher", 0, 0, 48),
        ("weapon_shotgun", -432, 512, 64),
        ("weapon_plasmagun", 432, -512, 64),
        ("item_armor_combat", 0, 512, 64),
        ("item_health_large", 0, -512, 64),
        ("item_health", -544, 0, 32), ("item_health", 544, 0, 32),
        ("ammo_rockets", -432, -512, 64), ("ammo_rockets", 432, 512, 64),
        ("ammo_shells", 160, -240, 32), ("ammo_cells", -160, 240, 32),
        ("item_armor_shard", -160, -240, 32), ("item_armor_shard", 160, 240, 32),
    ):
        entries.append(dict(classname=name, origin=f"{x} {y} {z}"))
    text = "".join("{\n" + "".join(f'"{k}" "{v}"\n' for k, v in entry.items())
                   + "}\n" for entry in entries)
    return text.encode("ascii") + b"\0"


_MATERIALS = ("deck", "hull", "vent", "ceiling", "teal", "amber", "hub",
              "teal_core", "amber_core")
_TEAL, _AMBER = (24, 234, 224), (255, 145, 24)


def _pixel(material: str, x: int, y: int) -> RGB:
    """Tile in top-left image coordinates. Use integer grain for repeatability."""
    u, v = min(x, 127 - x), min(y, 127 - y)
    edge = min(u, v)
    grain = ((x * 37 + y * 61 + x * y * 23) % 9) - 4
    paint = (115, 131, 147)
    if material == "hub":
        r2 = (2 * x - 127) ** 2 + (2 * y - 127) ** 2
        if (101 ** 2 < r2 < 110 ** 2 or 55 ** 2 < r2 < 58 ** 2) and max(u, v) < 60:
            return _TEAL if x < 64 else _AMBER
        if u < 9 and (x + y) % 20 < 10:
            return (248, 177, 52)
        paint = (42, 55, 70) if r2 < 118 ** 2 else (85, 100, 115)
    elif material in ("teal", "amber"):
        tint = _TEAL if material == "teal" else _AMBER
        if u > 3 and v >= 30:
            return (255, 250, 220) if v > 56 else tint
        paint = (26, 42, 54)
    elif material.endswith("_core"):
        tint = _TEAL if material == "teal_core" else _AMBER
        if 9 <= u < 15 or (u > 23 and 0 <= y - (64 - u) - 32 < 9):
            return tint
        if u > 22 and 86 < y < 111 and y % 6 < 3:
            return (15, 23, 35)
        paint = (68, 87, 100) if u > 20 else (34, 43, 55)
    elif material == "hull":
        paint = (158, 171, 183)
        if v < 16 or u + v < 34:
            paint = (65, 77, 89)
        if 8 < u < 12 and 37 < y < 91:
            return (38, 48, 55)
    elif material == "vent":
        paint = (47, 60, 76)
        if u > 12 and v > 14 and y % 12 < 7:
            return (20, 32, 45)
    elif material == "ceiling":
        if 12 < u < 22 and v > 18:
            return (207, 240, 255)
        paint = (48, 67, 87) if edge > 7 else (25, 38, 49)
    elif material == "deck":
        if 7 < u < 12 and 12 < v < 31 and (x + y) % 6 < 3:
            return (48, 65, 75)
        if edge == 5 or u + v == 26:
            return (72, 86, 99)
    if edge < 2 or (u - 7) ** 2 + (v - 7) ** 2 <= 4:
        return (21, 32, 43)
    shade = grain + (22 if edge == 2 else 0)
    return paint[0] + shade, paint[1] + shade, paint[2] + shade


def _tga(material: str) -> bytes:
    data = bytearray(pack("<2xB9xHHBB", 2, 128, 128, 24, 0))
    for y in reversed(range(128)):
        for x in range(128):
            red, green, blue = _pixel(material, x, y)
            data.extend((blue, green, red))
    return bytes(data)


def _axis(axis: int, value: int) -> Point:
    return (value if axis == 0 else 0, value if axis == 1 else 0, value if axis == 2 else 0)


def _lighting(x: int, y: int, z: int, material: str) -> RGB:
    # Baked falloff from the four relays and the two banks of wall lights.
    if material in ("teal", "amber", "hub"):
        return (120, 120, 120)
    distance = abs(abs(x) - 272) + abs(abs(y) - 240)
    spill = max(0, 256 - distance - abs(z - 96)) // 6
    rim = max(0, abs(x) - 576) // 8
    base = 76 - max(0, abs(y) - 384) // 10 - abs(z - 112) // 14
    if z == 0:
        # Contact shadows follow the square footprints. A narrow halo rings the hub.
        edge = max(abs(abs(x) - 272), abs(abs(y) - 240))
        base -= max(0, 104 - edge) // 3
        spill += max(0, 48 - abs(max(abs(x), abs(y)) - 112)) // 2
    warm = spill + rim if x > 0 else 0
    cool = spill + rim if x < 0 else 0
    return base + warm, base + (warm + cool) // 2, base + cool


class _Bsp:
    """One local writer per call. Offsets and spans are in records until encoding."""

    def __init__(self) -> None:
        self.lumps = [bytearray() for _ in range(17)]
        self.planes: dict[tuple[int, int], int] = {}
        self.faces = 0
        self.lumps[0].extend(_entities())
        for name in _MATERIALS:
            self.lumps[1].extend(pack("<64sii", f"textures/relay/{name}".encode("ascii"), 0, 1))

    def plane(self, axis: int, coord: int, sign: int) -> int:
        key = (axis, coord)
        if key not in self.planes:
            self.planes[key] = len(self.lumps[2]) // 16
            for direction in (1, -1):
                self.lumps[2].extend(pack("<4f", *_axis(axis, direction), coord * direction))
        return self.planes[key] + int(sign < 0)

    def collision(self) -> None:
        for index, (lo, hi) in enumerate(solids()):
            self.lumps[8].extend(pack("<3i", index * 6, 6, 0))
            # The collision reader derives bounds from -X,+X,-Y,+Y,-Z,+Z in order.
            for axis in range(3):
                for coord, sign in ((lo[axis], -1), (hi[axis], 1)):
                    self.lumps[9].extend(pack("<ii", self.plane(axis, coord, sign), 0))

    def face(self, box: Box, axis: int, sign: int, material: str,
             tile: tuple[int, int] = (128, 128)) -> None:
        """Draw one outward rectangle with clockwise triangles and a 16x16 lightmap."""
        lo, hi = box
        s, t = (1 if axis == 0 else 0), (1 if axis == 2 else 2)
        width, height = hi[s] - lo[s], hi[t] - lo[t]
        start = list(lo)
        start[axis] = hi[axis] if sign > 0 else lo[axis]
        start[t] = hi[t]
        if (axis == 1) != (sign < 0):
            start[s] = hi[s]
            width = -width
        normal = _axis(axis, sign)
        page, cell = divmod(self.faces, 64)
        left, top = 16 * (cell % 8), 16 * (cell // 8)
        if not cell:
            self.lumps[14].extend(bytes(128 * 128 * 3))
        for j in range(16):
            for i in range(16):
                point = start.copy()
                point[s] += round(width * i / 15)
                point[t] -= round(height * j / 15)
                light = _lighting(*point, material)
                offset = 3 * ((page * 128 + top + j) * 128 + left + i)
                self.lumps[14][offset:offset + 3] = bytes(light)
        for u, v in ((0, 0), (1, 0), (1, 1), (0, 1)):
            point = start.copy()
            point[s] += width * u
            point[t] -= height * v
            self.lumps[10].extend(pack(
                "<10f4B", *point, abs(width) * u / tile[0], height * v / tile[1],
                (left + 0.5 + 15 * u) / 128, (top + 0.5 + 15 * v) / 128,
                *normal, *_lighting(*point, material), 255))
        self.lumps[11].extend(pack("<6i", 0, 1, 2, 0, 2, 3))
        self.lumps[13].extend(pack(
            "<12i12f2i", _MATERIALS.index(material), -1, 1, self.faces * 4, 4,
            self.faces * 6, 6, page, left, top, 16, 16, *start,
            *(d / 15 for d in _axis(s, width)), *(d / 15 for d in _axis(t, -height)),
            *normal, 0, 0))
        self.faces += 1

    def court(self) -> None:
        # Keep a sample roughly every 17 units across the main floor. Adjacent
        # edges share the same world coordinates, tile phase and light samples.
        for x in range(-768, 768, 256):
            for y in range(-384, 384, 256):
                self.face(((x, y, -32), (x + 256, y + 256, 0)), 2, 1, "deck")
        self.face(_SHELL[1], 2, -1, "ceiling", (256, 192))
        for i, (lo, hi) in enumerate(_SHELL[2:]):
            axis = i // 2
            sign = 1 if i % 2 == 0 else -1
            tint = "teal" if sign == 1 else "amber"
            bottom = 0
            for top, style, span in ((64, "vent", 128), (80, tint, 128),
                                     (208, "hull", 192), (304, "vent", 128),
                                     (336, tint, 192), (384, "vent", 128)):
                a, b = list(lo), list(hi)
                a[2], b[2] = bottom, top
                if axis == 0:
                    a[1], b[1] = -576, 576
                self.face((tuple(a), tuple(b)), axis, sign, style, (span, top - bottom))
                bottom = top
        for lo, hi in _STAIRS:
            self.face((lo, hi), 2, 1, "deck", (128, hi[1] - lo[1]))
            foot = (lo[0], lo[1], hi[2] - 16)
            self.face((foot, hi), 1, 1 if hi[1] < 0 else -1,
                      "teal" if hi[1] < 0 else "amber", (128, 16))
        self.face(_PAD, 2, 1, "hub", (224, 224))
        for axis in (0, 1):
            for sign in (-1, 1):
                self.face(_PAD, axis, sign, "teal" if sign < 0 else "amber", (112, 16))
        for box in _RELAYS:
            tint = "teal" if box[0][0] < 0 else "amber"
            self.face(box, 2, 1, "hub", (96, 96))
            for axis in (0, 1):
                for sign in (-1, 1):
                    self.face(box, axis, sign, tint + "_core", (96, 128))

    def tree(self) -> None:
        # A single open cluster. Both halves conservatively share the full table
        # of brush and face references, including objects spanning the split.
        n = len(solids())
        self.lumps[3].extend(pack("<9i", self.plane(0, 0, 1), -1, -2, *_LOW, *_HIGH))
        for x0, x1 in ((0, _HIGH[0]), (_LOW[0], 0)):
            self.lumps[4].extend(pack("<12i", 0, 0, x0, *_LOW[1:], x1, *_HIGH[1:],
                                      0, self.faces, 0, n))
        self.lumps[5].extend(pack(f"<{self.faces}i", *range(self.faces)))
        self.lumps[6].extend(pack(f"<{n}i", *range(n)))
        self.lumps[7].extend(pack("<6f4i", *_LOW, *_HIGH, 0, self.faces, 0, n))
        self.lumps[16].extend(pack("<iiB7x", 1, 8, 1))
        # Grid samples inside model bounds on multiples of (64, 64, 128), X first.
        for z in range(0, 385, 128):
            for y in range(-576, 577, 64):
                for x in range(-768, 769, 64):
                    self.lumps[15].extend((*_lighting(x, y, z, "deck"), 36, 38, 40, 0, 24))

    def encode(self, version: int) -> bytes:
        # Version 47 adds an empty advertisement slot after the shared directory.
        data = bytearray(pack("<4si", b"IBSP", version))
        data.extend(bytes(8 * (18 if version == 47 else 17)))
        for index, lump in enumerate(self.lumps):
            pack_into("<ii", data, 8 + 8 * index, len(data), len(lump))
            data.extend(lump)
            data.extend(bytes(-len(data) % 4))
        return bytes(data)


def resources(version: int = 46) -> dict[str, bytes]:
    """Build fresh in-memory files on any thread. Only integer versions 46 and 47 are valid."""
    if type(version) is not int or version not in (46, 47):
        raise ValueError("unsupported arena version")
    bsp = _Bsp()
    bsp.collision()
    bsp.court()
    bsp.tree()
    files = {"maps/relay.bsp": bsp.encode(version)}
    for name in _MATERIALS:
        files[f"textures/relay/{name}.tga"] = _tga(name)
    return files
