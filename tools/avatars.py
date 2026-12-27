"""Original Relay maintenance robot and station tools, generated entirely in memory.

Coordinates are in game units (+X forward, +Y left, +Z up). All calls are
independent and thread agnostic. The caller owns the returned virtual files.
"""
from collections.abc import Callable
from math import atan2, cos, dist, hypot, pi, sin, tau
from struct import pack


_ROOT = "models/players/relay/"
_PAINT = _ROOT + "panels.tga"
_Vec = tuple[float, float, float]
_Color = tuple[int, int, int]
_Tag = tuple[_Vec, float]  # position, forward tilt in radians

_ORANGE, _IVORY, _RUBBER, _STEEL, _LENS, _STRIPE, _RED, _GREEN = range(8)
_COLORS = ((244, 98, 22), (245, 231, 193), (28, 36, 44), (84, 105, 117),
           (56, 240, 253), (255, 192, 34), (242, 55, 62), (72, 231, 140))


def _tga(width: int, height: int, pixel: Callable[[int, int], _Color]) -> bytes:
    header = pack("<BBB9xHHBB", 0, 0, 2, width, height, 24, 0)
    return header + b"".join(bytes(pixel(x, y)[::-1])
                             for y in reversed(range(height)) for x in range(width))


def _paint(x: int, y: int) -> _Color:
    tile = x // 32 + 4 * (y // 32)
    x, y = x % 32, y % 32
    edge = min(x, y, 31 - x, 31 - y)
    if tile == _STRIPE and (x + y) % 16 < 8:
        tile = _RUBBER
    if tile == _LENS:
        return (200, 255, 255) if 9 <= y <= 13 else _COLORS[_LENS]
    light = (12 - y) + (x * 13 + y * 17) % 7 - (36 if edge < 5 else 0)
    return tuple(max(0, min(255, c + light)) for c in _COLORS[tile])


def _portrait(x: int, y: int) -> _Color:
    # Front elevation with safety earmuffs and an offset inspection lamp.
    u, v = abs(x - 32), abs(y - 30)
    if u <= 18 and v <= 17 and u + v <= 29:
        if (x - 27) ** 2 + (y - 30) ** 2 < 49:
            return (210, 255, 255) if y < 28 else _COLORS[_LENS]
        if v <= 9 and u + v <= 22:
            if x in (39, 40, 43, 44) and v < 3:
                return _COLORS[_LENS]
            return _COLORS[_RUBBER]
        return _COLORS[_ORANGE if y <= 20 else _IVORY]
    if u <= 25 and v <= 10:
        return _COLORS[_STEEL if u < 21 else _ORANGE]
    if y > 48 and u < y - 28:
        return _COLORS[_RUBBER if u < 9 else _ORANGE]
    return (14, 33 + y // 3, 43 + y // 3)


def _axes(angle: float) -> tuple[_Vec, _Vec, _Vec]:
    return (cos(angle), 0, -sin(angle)), (0, 1, 0), (sin(angle), 0, cos(angle))


class _Mesh:
    """Flat-shaded octagonal extrusions with one constant topology per clip."""

    def __init__(self) -> None:
        self.xyz: list[tuple[int, int, int]] = []
        self.normals: list[int] = []
        self.uv = bytearray()
        self.indices = bytearray()

    def _face(self, points: list[_Vec], uv: list[tuple[float, float]], tile: int) -> None:
        first = len(self.xyz)
        a, b, c = points[0], points[1], points[-1]
        X, Y, Z = (v - u for u, v in zip(a, b))
        x, y, z = (v - u for u, v in zip(a, c))
        nx, ny, nz = Y*z - Z*y, Z*x - X*z, X*y - Y*x
        azimuth = round(atan2(ny, nx) * 255 / tau) % 255
        polar = round(atan2(hypot(nx, ny), nz) * 255 / tau)
        self.normals.extend([azimuth * 256 + polar] * len(points))
        for (x, y, z), (s, t) in zip(points, uv, strict=True):
            self.xyz.append((round(x * 64), round(y * 64), round(z * 64)))
            self.uv.extend(pack("<2f", (tile % 4 + .5 + .38 * s) / 4,
                                (tile // 4 + .5 + .38 * t) / 2))
        # Design faces have outward cross products. MD3 fronts wind clockwise.
        for i in range(1, len(points) - 1):
            self.indices.extend(pack("<3i", first, first + i + 1, first + i))

    def panel(self, tile: int, center: _Vec, size: _Vec, pitch: float = 0,
              yaw: float = 0) -> None:
        x, y, z = center
        w, d, h = size
        ring = [(1, -.6), (1, .6), (.6, 1), (-.6, 1),
                (-1, .6), (-1, -.6), (-.6, -1), (.6, -1)]

        def corner(s: float, t: float, end: int) -> _Vec:
            i = (w*s*cos(pitch) + h*end*sin(pitch)) / 2
            j = d*t / 2
            k = (h*end*cos(pitch) - w*s*sin(pitch)) / 2
            return x + i*cos(yaw) - j*sin(yaw), y + i*sin(yaw) + j*cos(yaw), z + k

        top = [corner(s, t, 1) for s, t in ring]
        bottom = [corner(s, t, -1) for s, t in ring]
        self._face(top, ring, tile)
        self._face(bottom[::-1], ring[::-1], tile)
        for i in range(8):
            self._face([bottom[i-1], bottom[i], top[i], top[i-1]],
                       [(-1, 1), (1, 1), (1, -1), (-1, -1)], tile)

    def link(self, tile: int, a: _Vec, b: _Vec, width: float) -> None:
        x, y, z = (v - u for u, v in zip(a, b))
        center = tuple((u + v) / 2 for u, v in zip(a, b))
        # A knee crossing vertical must not spin the shin halfway around.
        pitch, yaw = (atan2(hypot(x, y), z), atan2(y, x)) if y else (atan2(x, z), 0)
        self.panel(tile, center, (width, width, dist(a, b)), pitch, yaw)


_Pose = tuple[dict[str, _Mesh], dict[str, _Tag]]


def _surface(name: str, meshes: list[_Mesh]) -> bytes:
    first = meshes[0]
    if any(m.indices != first.indices or m.uv != first.uv for m in meshes):
        raise ValueError("changing animation topology")
    vertices = b"".join(pack("<3hH", *point, normal)
                        for mesh in meshes
                        for point, normal in zip(mesh.xyz, mesh.normals, strict=True))
    shaders = 108 + len(first.indices)
    uv = shaders + 68
    xyz = uv + len(first.uv)
    header = pack("<4s64s10i", b"IDP3", name.encode(), 0, len(meshes), 1,
                  len(first.xyz), len(first.indices) // 12, 108, shaders, uv,
                  xyz, xyz + len(vertices))
    return header + first.indices + pack("<64si", _PAINT.encode(), 0) + first.uv + vertices


def _model(name: str, poses: list[_Pose]) -> bytes:
    frames, tags = bytearray(), bytearray()
    parts, sockets = poses[0]
    for meshes, anchors in poses:
        points = [p for mesh in meshes.values() for p in mesh.xyz]
        low = [min(axis) / 64 for axis in zip(*points)]
        high = [max(axis) / 64 for axis in zip(*points)]
        radius = hypot(*(max(abs(a), abs(b)) for a, b in zip(low, high)))
        frames.extend(pack("<10f16x", *low, *high, 0, 0, 0, radius))
        for socket in sockets:
            origin, pitch = anchors[socket]
            forward, left, up = _axes(pitch)
            tags.extend(pack("<64s12f", socket.encode(), *origin, *forward, *left, *up))
    surfaces = b"".join(_surface(part, [p[0][part] for p in poses]) for part in parts)
    start = 108 + len(frames) + len(tags)
    header = pack("<4si64s9i", b"IDP3", 15, name.encode(), 0, len(poses), len(sockets),
                  len(parts), 0, 108, 108 + len(frames), start, start + len(surfaces))
    return header + frames + tags + surfaces


def _head() -> _Pose:
    shell = _Mesh()
    shell.panel(_RUBBER, (0, 0, 5), (11, 12, 9))
    shell.panel(_IVORY, (0, 0, 1.75), (12, 12.5, 3))
    shell.panel(_ORANGE, (.4, 0, 9), (13, 13, 3))
    shell.panel(_IVORY, (-.5, 0, 10.8), (9, 3, 1))
    for side in (-1, 1):
        shell.panel(_STEEL, (-1, side*6, 5), (6, 2, 6))
        shell.panel(_ORANGE, (-1, side*7, 5), (5, 1, 5))
    shell.panel(_RUBBER, (5.6, 0, 5.5), (1.4, 10, 5.8))
    shell.panel(_STEEL, (6.2, -1.5, 5.5), (5, 5, 1.4), pi/2)
    shell.panel(_LENS, (7, -1.5, 5.5), (4.1, 4.1, .6), pi/2)
    for y in (2, 3.5):
        shell.panel(_LENS, (6.4, y, 5.5), (.6, .7, 1.6))
    return {"scanner": shell}, {}


def _lower(clip: str, i: int) -> _Pose:
    phase = tau * i / 8
    fall = (1 - cos(pi * i / 7)) / 2 if clip == "death" else 0
    crouch = int(clip in ("creep", "crouch"))
    step = {"walk": 5, "creep": 4, "run": 8, "reverse": -7}.get(clip, 0)
    lift = (0, 2, 5, 6)[i] if clip == "jump" else 0
    landing = (4, 2, 0)[i] if clip == "land" else 0
    bounce = abs(sin(phase)) * abs(step) / 5 if step else .25 * sin(phase)
    # Retract the struts to crouch. On shutdown fold the legs forward and
    # rotate the harness onto its back around the moving hip socket.
    pelvis = 8.7 * sin(fall * pi/2)
    waist = -16 * fall - 15.25 * crouch - landing - (0 if clip == "death" else bounce)
    legs = _Mesh()
    legs.panel(_RUBBER, (pelvis, 0, waist - 1), (10, 15, 5))
    legs.panel(_STEEL, (pelvis, 0, waist), (11, 16, 2.5))
    legs.panel(_STRIPE, (pelvis + 5.6, 0, waist), (1, 6, 2))
    for side in (-1, 1):
        y = side * 5
        x = side * step * cos(phase) + 8 * fall + side * lift / 2
        z = -20 + max(0, -side * sin(phase)) * abs(step) * .68 + lift
        hip = (pelvis, y, waist - 2)
        knee = (2 - 2*fall + 4*crouch + x/2 + lift/2, y, (hip[2] + z)/2)
        ankle = (x, y, z)
        legs.link(_ORANGE, hip, knee, 5.6)
        legs.link(_STEEL, knee, ankle, 4)
        legs.panel(_RUBBER, knee, (6, 6, 4))
        legs.panel(_IVORY, (knee[0] + 2.3, y, knee[2]), (3, 5.6, 5))
        legs.panel(_ORANGE, ankle, (6, 6, 4))
        legs.panel(_RUBBER, (x + 1, y, z - 2.5), (10, 7, 3))
        legs.panel(_IVORY, (x + 4.25, y, z - 1), (4, 6.5, 2.4))
    return {"struts": legs}, {"tag_torso": ((pelvis, 0, waist), -pi/2 * fall**2)}


def _upper(clip: str, i: int) -> _Pose:
    fall = (1 - cos(pi * i / 7)) / 2 if clip == "death" else 0
    signal = sin(pi * i / 7) if clip == "signal" else 0
    kick = (0, 1, .45, .1)[i] if clip == "fire" else 0
    lower = {"drop": i / 3, "raise": 1 - i / 3}.get(clip, 0)
    retract = sin(fall * pi/2)
    z = -7 * retract + (.35 * sin(tau * i / 8) if clip == "idle" else 0)
    chest, arms = _Mesh(), _Mesh()
    chest.panel(_RUBBER, (0, 0, 3 + z/2), (9, 12, 8 + z))
    chest.panel(_IVORY, (0, 0, 11 + z), (12, 15, 11))
    chest.panel(_ORANGE, (0, 0, 13 + z), (13, 16, 6))
    chest.panel(_STEEL, (0, 0, 17 + z), (8, 8, 4))
    chest.panel(_RUBBER, (6.5, 0, 12 + z), (1.6, 8, 5))
    for y in (-2, 0, 2):
        chest.panel(_LENS, (7.4, y, 12 + z), (.6, 1, 3))
    # The scrubbers slide into the harness as the robot shuts down.
    tank = -7 + 2.5*retract
    for side in (-1, 1):
        y = side * 3.6
        chest.panel(_STEEL, (tank, y, 11 + z), (5, 5.5, 13))
        chest.panel(_ORANGE, (tank, y, 11 + z), (5.5, 6, 8))
        chest.panel(_STRIPE, (tank, y, 13 + z), (5.8, 6.2, 2))
    grip = (10 - 2*kick - 7*retract, -6.5, 8 + z + kick - 5*lower + fall)
    for side in (-1, 1):
        wave = signal if side > 0 else 0
        shoulder = (0, side * 11, 14 + z)
        elbow = (2 - kick, side * 11, 5 + z + 6*wave + 3*fall)
        hand = grip if side < 0 else (grip[0] + 1.8 - 7*wave, -2 + 13*wave, grip[2] + 14*wave)
        arms.link(_STEEL, shoulder, elbow, 4.4)
        arms.panel(_ORANGE, shoulder, (8, 7, 6))
        arms.panel(_IVORY, (0, side * 11, 15 + z), (8.5, 7.5, 2))
        arms.panel(_RUBBER, elbow, (5.5, 5.5, 5.5))
        arms.link(_IVORY, elbow, hand, 4.5)
        arms.panel(_RUBBER, hand, (5, 5, 5))
    return {"harness": chest, "arms": arms}, {
        "tag_head": ((0, 0, 18.5 + z), 0),
        "tag_weapon": (grip, .85*lower - .13*kick + .6*fall),
        "tag_flag": ((tank - 3, 0, 14 + z), 0),
    }


def resources() -> dict[str, bytes]:
    """Return the complete default skin, icon, animation table and multipart model."""
    assets = {_PAINT: _tga(128, 64, _paint), _ROOT + "icon_default.tga": _tga(64, 64, _portrait)}
    lower, upper = [], []
    records: dict[str, str] = {}
    # The table has a combined timeline. Only death is present in both parts.
    start = 0
    for clip, count, loop, fps in (
        ("death", 8, 0, 15), ("signal", 8, 0, 10), ("fire", 4, 0, 30),
        ("drop", 4, 0, 20), ("raise", 4, 0, 20), ("idle", 8, 8, 8),
        ("creep", 8, 8, 12), ("walk", 8, 8, 14), ("run", 8, 8, 20),
        ("reverse", 8, 8, 18), ("jump", 4, 0, 15), ("land", 3, 0, 18),
        ("rest", 8, 8, 8), ("crouch", 8, 8, 8),
    ):
        records[clip] = f"{start} {count} {loop} {fps}\n"
        if clip == "death" or "creep" in records:
            lower.extend(_lower(clip, i) for i in range(count))
        if "creep" not in records:
            upper.extend(_upper(clip, i) for i in range(count))
        start += count
    records["dead"] = "7 1 0 15\n"
    order = (["death", "dead"] * 3 + ["signal", "fire", "fire", "drop", "raise", "idle", "idle"]
             + ["creep", "walk", "run", "reverse", "walk", "jump", "land", "jump", "land",
                "rest", "crouch", "walk"] + ["signal"] * 6)
    table = "footsteps boot\nsex n\n" + "".join(records[key] for key in order)
    assets[_ROOT + "animation.cfg"] = table.encode()
    for name, poses in (("lower", lower), ("upper", upper), ("head", [_head()])):
        assets[_ROOT + name + ".md3"] = _model(name, poses)
        skin = "".join(f"{part},{_PAINT}\n" for part in poses[0][0])
        assets[_ROOT + name + "_default.skin"] = skin.encode()
    return assets


def prop(kind: str) -> bytes:
    """Return one static MD3 using the panels texture in resources().

    The hand is the invisible view anchor. The weapon mounts on either hand
    or upper body. Unknown kinds raise ValueError before any model is returned.
    """
    mesh = _Mesh()
    tags: dict[str, _Tag] = {}
    if kind == "hand":
        # A tiny rivet behind the eye keeps the orientation model loadable.
        mesh.panel(_RUBBER, (-3, 0, 0), (.5, .5, .5))
        tags["tag_weapon"] = ((12, -6, -6), 0)
    elif kind == "weapon":
        mesh.panel(_RUBBER, (0, 0, 0), (3, 3.5, 6), -.25)
        mesh.panel(_STEEL, (5, 0, 2), (16, 5, 5))
        mesh.panel(_ORANGE, (4, 0, 2), (10, 5.6, 5.6))
        mesh.panel(_IVORY, (3, 0, 5), (8, 3, 1))
        mesh.panel(_LENS, (-3, 0, 2), (1, 3, 1))
        mesh.panel(_RUBBER, (14, 0, 2), (3, 3, 6), pi/2)
        tags["tag_barrel"] = ((13, 0, 2), 0)
        tags["tag_flash"] = ((18, 0, 2), 0)
    elif kind == "barrel":
        mesh.panel(_STEEL, (2, 0, 0), (3.6, 3.6, 5), pi/2)
        mesh.panel(_STRIPE, (3, 0, 0), (4, 4, 1), pi/2)
    elif kind == "flash":
        mesh.panel(_LENS, (3, 0, 0), (2, 3, 8), pi/2)
        mesh.panel(_IVORY, (1, 0, 0), (6, 1, 3), pi/2)
    elif kind in ("pickup", "health", "armor", "ammo"):
        color = {"health": _RED, "armor": _GREEN, "ammo": _STRIPE}.get(kind, _ORANGE)
        mesh.panel(_STEEL, (0, 0, 0), (12, 12, 14))
        mesh.panel(color, (0, 0, 0), (13, 13, 9))
        mesh.panel(_LENS, (0, 0, 7), (8, 8, 1))
        for side in (-1, 1):
            if kind == "health":
                mesh.panel(_IVORY, (side*6.6, 0, 0), (1, 6, 2))
                mesh.panel(_IVORY, (side*6.7, 0, 0), (1, 2, 6))
            else:
                mesh.panel(_RUBBER, (side*6.6, 0, 0), (1, 6, 3))
                mesh.panel(_LENS, (side*6.9, 0, 0), (1, 4, 1))
    else:
        raise ValueError("unknown station prop")
    return _model(kind, [({"panel": mesh}, tags)])
