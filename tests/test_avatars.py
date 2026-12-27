"""Read back the synthetic player files without using the generator's geometry."""
from math import cos, hypot, sin, tau
from pathlib import Path
from struct import iter_unpack, unpack_from
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import avatars


_ROOT = "models/players/relay/"


def _name(raw: bytes) -> str:
    return raw.rstrip(b"\0").decode("ascii")


def _tags(data: bytes, frame: int) -> dict[str, tuple[float, ...]]:
    count, _, _, _, start = unpack_from("<5i", data, 80)
    result = {}
    for i in range(count):
        label, *pose = unpack_from("<64s12f", data, start + (frame * count + i) * 112)
        result[_name(label)] = tuple(pose)
    return result


def _vertices(data: bytes, frame: int, part: str) -> list[tuple[int, int, int]]:
    start, = unpack_from("<i", data, 100)
    while start < len(data):
        size, = unpack_from("<i", data, start + 104)
        if _name(data[start+4:start+68]) == part:
            count, = unpack_from("<i", data, start + 80)
            offset, = unpack_from("<i", data, start + 100)
            begin = start + offset + frame*count*8
            return list(iter_unpack("<3h2x", data[begin:begin + count*8]))
        start += size
    raise AssertionError("missing model surface")


class AvatarTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.files = avatars.resources()
        cls.lower, cls.upper, cls.head = (cls.files[_ROOT + part + ".md3"]
                                          for part in ("lower", "upper", "head"))
        cls.rows = [tuple(map(int, row.split()))
                    for row in cls.files[_ROOT + "animation.cfg"].splitlines() if row[:1].isdigit()]

    def test_self_contained_repeatable_files(self):
        self.assertEqual(self.files, avatars.resources())
        self.assertEqual(len(self.files), 9)
        for texture in ("icon_default", "panels"):
            data = self.files[_ROOT + texture + ".tga"]
            self.assertEqual(data[:3], b"\0\0\2")
            width, height, depth, flags = unpack_from("<HHBB", data, 12)
            self.assertEqual((depth, flags, len(data)), (24, 0, 18 + width * height * 3))
            self.assertIn(bytes((253, 240, 56)), data[18:])

    def check_model(self, data: bytes, sockets: set[str]) -> set[str]:
        self.assertEqual(data[:8], b"IDP3\x0f\0\0\0")
        n, tags, parts, _, frames, anchors, surfaces, end = unpack_from("<8i", data, 76)
        self.assertEqual((frames, anchors, surfaces, end),
                         (108, 108 + 56*n, 108 + n*(56 + 112*tags), len(data)))
        self.assertEqual(tags, len(sockets))
        bounds = []
        for i in range(n):
            low_x, low_y, low_z, hx, hy, hz, x, y, z, radius = unpack_from(
                "<10f", data, frames + 56*i)
            bounds.append(((low_x, low_y, low_z), (hx, hy, hz)))
            self.assertEqual((x, y, z), (0, 0, 0))
            self.assertGreaterEqual(radius + .001,
                                    hypot(*(max(abs(a), abs(b)) for a, b in zip(*bounds[-1]))))
            transforms = _tags(data, i)
            self.assertEqual(set(transforms), sockets)
            for pose in transforms.values():
                self.assertAlmostEqual(hypot(*pose[3:6]), 1, places=5)
                self.assertEqual(pose[6:9], (0, 1, 0))
                self.assertEqual(pose[9:], (-pose[5], 0, pose[3]))
        names = set()
        for _ in range(parts):
            mesh = memoryview(data)[surfaces:]
            self.assertEqual(mesh[:4], b"IDP3")
            names.add(_name(bytes(mesh[4:68])))
            count, shaders, verts, triangles, tri, shader, uv, xyz, size = unpack_from(
                "<9i", mesh, 72)
            self.assertEqual((count, shaders), (n, 1))
            self.assertTrue(0 < verts < 1000 and 0 < triangles < 2000)
            self.assertEqual((tri, shader, uv, xyz, size),
                             (108, tri + triangles*12, shader + 68, uv + verts*8, xyz + n*verts*8))
            self.assertIn(_name(bytes(mesh[shader:shader+64])), self.files)
            self.assertTrue(all(0 < u < 1 and 0 < v < 1 for u, v in iter_unpack("<ff", mesh[uv:xyz])))
            indices = list(iter_unpack("<3i", mesh[tri:shader]))
            self.assertEqual({i for face in indices for i in face}, set(range(verts)))
            for i, (low, high) in enumerate(bounds):
                offset = xyz + i*verts*8
                points = list(iter_unpack("<3hH", mesh[offset:offset+verts*8]))
                for axis in range(3):
                    coords = [p[axis] for p in points]
                    self.assertLessEqual(low[axis]*64, min(coords))
                    self.assertGreaterEqual(high[axis]*64, max(coords))
                for a, b, c in indices:
                    p, q, r = points[a], points[b], points[c]
                    u, v, w = (r[j] - p[j] for j in range(3))
                    x, y, z = (q[j] - p[j] for j in range(3))
                    nx, ny, nz = v*z - w*y, w*x - u*z, u*y - v*x
                    azimuth = (p[3] >> 8) * tau / 255
                    polar = (p[3] & 255) * tau / 255
                    dot = (nx*cos(azimuth) + ny*sin(azimuth))*sin(polar) + nz*cos(polar)
                    self.assertGreater(dot, .98 * hypot(nx, ny, nz))
            surfaces += size
        self.assertEqual((len(names), surfaces), (parts, end))
        return names

    def test_meshes_normals_winding_and_skins(self):
        for name, data, sockets in (("lower", self.lower, {"tag_torso"}),
                                    ("upper", self.upper, {"tag_head", "tag_weapon", "tag_flag"}),
                                    ("head", self.head, set())):
            parts = self.check_model(data, sockets)
            skin = self.files[_ROOT + name + "_default.skin"].decode().splitlines()
            self.assertEqual(set(skin), {part + "," + _ROOT + "panels.tga" for part in parts})

    def test_animation_ranges_and_motion(self):
        rows = self.rows
        self.assertEqual(len(rows), 31)
        offset = rows[13][0] - rows[6][0]
        for slot, (start, count, loop, fps) in enumerate(rows):
            self.assertTrue(fps > 0 and count > 0 and 0 <= loop <= count)
            models = [self.upper, self.lower] if slot < 6 else [self.upper]
            if 13 <= slot <= 24:
                start -= offset
                models = [self.lower]
            for model in models:
                self.assertGreaterEqual(start, 0)
                self.assertLessEqual(start + count, unpack_from("<i", model, 76)[0])
        self.assertEqual(rows[1][0], rows[0][0] + rows[0][1] - 1)
        self.assertLess(_tags(self.lower, rows[1][0])["tag_torso"][2], -10)
        fire = rows[7][0]
        self.assertLess(_tags(self.upper, fire+1)["tag_weapon"][0],
                        _tags(self.upper, fire)["tag_weapon"][0])
        self.assertNotEqual(_vertices(self.upper, fire, "arms"), _vertices(self.upper, fire+1, "arms"))
        idle = rows[11][0]
        self.assertNotEqual(_tags(self.upper, idle), _tags(self.upper, idle+2))
        run = rows[15][0] - offset
        self.assertNotEqual(_tags(self.lower, run), _tags(self.lower, run+2))
        # Half a cycle later the leading and trailing boots must exchange places.
        for side in (-1, 1):
            soles = [max(x for x, y, z in _vertices(self.lower, frame, "struts")
                         if side*y > 0 and z == -24*64) for frame in (run, run + rows[15][1]//2)]
            self.assertGreater((soles[0] - soles[1])*side, 10*64)

    def test_assembled_live_bounds(self):
        # Live torso mounts translate only. Check every possible live pairing.
        first = self.rows[6][0]
        offset = self.rows[13][0] - first
        torso_heights = []
        for i in range(first, unpack_from("<i", self.upper, 76)[0]):
            head = _tags(self.upper, i)["tag_head"]
            self.assertEqual(head[:2] + head[3:6], (0, 0, 1, 0, 0))
            for model, frame, z in ((self.head, 0, head[2]), (self.upper, i, 0)):
                a, b, c, x, y, h = unpack_from("<6f", model, 108 + frame*56)
                self.assertTrue(min(a, b) >= -15 and max(x, y) <= 15)
                torso_heights.extend((z + c, z + h))
        for slot in range(13, 25):
            start, count = self.rows[slot][:2]
            ceiling = 16 if slot in (13, 23) else 32
            for i in range(start - offset, start - offset + count):
                waist = _tags(self.lower, i)["tag_torso"]
                self.assertEqual(waist[:2] + waist[3:6], (0, 0, 1, 0, 0))
                a, b, c, x, y, h = unpack_from("<6f", self.lower, 108 + i*56)
                self.assertTrue(min(a, b) >= -15 and max(x, y) <= 15)
                self.assertGreaterEqual(min(c, waist[2] + min(torso_heights)), -24)
                self.assertLessEqual(max(h, waist[2] + max(torso_heights)), ceiling)

    def test_shutdown_and_corpse_bounds(self):
        def attach(p, tag):
            return tuple(tag[i] + p[0]*tag[3+i] + p[1]*tag[6+i] + p[2]*tag[9+i]
                         for i in range(3))

        # Both halves share the same shutdown timeline. Measure actual vertices
        # because rotated part boxes include empty space outside the mesh.
        final = self.rows[1][0]
        for i in range(self.rows[0][0], final + 1):
            waist = _tags(self.lower, i)["tag_torso"]
            head = _tags(self.upper, i)["tag_head"]
            points = []
            for model, frame, part, transforms in (
                (self.lower, i, "struts", ()), (self.upper, i, "arms", (waist,)),
                (self.upper, i, "harness", (waist,)), (self.head, 0, "scanner", (head, waist)),
            ):
                for v in _vertices(model, frame, part):
                    point = tuple(c/64 for c in v)
                    for tag in transforms:
                        point = attach(point, tag)
                    points.append(point)
            x, y, z = zip(*points)
            self.assertTrue(min(x+y) >= -15 and max(x+y) <= 15)
            self.assertGreaterEqual(min(z), -24)
            self.assertLessEqual(max(z), -8 if i == final else 32)
        self.assertAlmostEqual(waist[5], 1)

    def test_props(self):
        self.check_model(avatars.prop("hand"), {"tag_weapon"})
        self.check_model(avatars.prop("weapon"), {"tag_barrel", "tag_flash"})
        for kind in ("barrel", "flash", "pickup", "health", "armor", "ammo"):
            self.check_model(avatars.prop(kind), set())
        with self.assertRaises(ValueError):
            avatars.prop("unknown")
