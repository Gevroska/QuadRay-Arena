"""Independent checks of the emitted Relay files. No engine simulation or disk I/O."""
from collections import deque
from hashlib import sha256
from pathlib import Path
import re
from struct import iter_unpack, unpack_from
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import arena
import world


def _boxes(lumps: list[bytes]) -> list[arena.Box]:
    """Reconstruct the extents read by the collision loader from axial side pairs."""
    planes = list(iter_unpack("<4f", lumps[2]))
    sides = list(iter_unpack("<ii", lumps[9]))
    result = []
    for first, count, _ in iter_unpack("<3i", lumps[8]):
        distances = [int(planes[i][3]) for i, _ in sides[first:first + count]]
        result.append(((-distances[0], -distances[2], -distances[4]),
                       (distances[1], distances[3], distances[5])))
    return result


def _walkable(boxes: list[arena.Box]) -> dict[tuple[int, int], int]:
    """Sample player footprint clearance and step connectivity, excluding tall cover."""
    heights = {}
    for x in range(-768, 769, 16):
        for y in range(-576, 577, 16):
            spans = [(lo[2], hi[2]) for lo, hi in boxes
                     if lo[0] < x + 15 and hi[0] > x - 15
                     and lo[1] < y + 15 and hi[1] > y - 15]
            floor = max(hi for _, hi in spans if hi <= 32)
            if not any(lo < floor + 56 and hi > floor for lo, hi in spans):
                heights[x, y] = floor
    reachable = {(0, 0): heights[0, 0]}
    queue = deque(reachable)
    while queue:
        x, y = queue.popleft()
        for dest in ((x - 16, y), (x + 16, y), (x, y - 16), (x, y + 16)):
            if dest not in reachable and dest in heights:
                if abs(heights[dest] - heights[x, y]) <= 18:
                    reachable[dest] = heights[dest]
                    queue.append(dest)
    return reachable


class RelayTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.files = arena.resources()
        cls.bsp = cls.files["maps/relay.bsp"]
        cls.lumps = [cls.bsp[start:start + size]
                     for start, size in iter_unpack("<ii", cls.bsp[8:144])]

    def test_self_contained_repeatable_files(self) -> None:
        again = arena.resources(version=46)
        self.assertIsNot(again, self.files)
        self.assertEqual(self.files, again)
        self.assertEqual(sha256(self.bsp).hexdigest(),
                         "51b60617929148c220168d60f18b69b0b794995d5466541a0acc851a07f174f4")
        names = set()
        shaders = list(iter_unpack("<64sii", self.lumps[1]))
        for raw, _, contents in shaders:
            self.assertEqual(contents, 1)
            name = raw.rstrip(b"\0").decode("ascii") + ".tga"
            self.assertRegex(name, r"^textures/relay/[a-z_]+\.tga$")
            data = self.files[name]
            self.assertEqual(unpack_from("<BBB9xHHBB", data), (0, 0, 2, 128, 128, 24, 0))
            self.assertEqual(len(data), 18 + 128 * 128 * 3)
            names.add(name)
        self.assertEqual(names | {"maps/relay.bsp"}, self.files.keys())
        self.assertEqual(len(set(self.files.values())), len(shaders) + 1)
        self.assertEqual({r[0] for r in iter_unpack("<i100x", self.lumps[13])},
                         set(range(len(shaders))))

    def test_version_47_preserves_lumps_and_textures(self) -> None:
        files = arena.resources(version=47)
        bsp = files["maps/relay.bsp"]
        self.assertEqual(files, self.files | {"maps/relay.bsp": bsp})
        self.assertEqual(unpack_from("<4si", bsp), (b"IBSP", 47))
        directory = list(iter_unpack("<ii", bsp[8:152]))
        self.assertEqual(directory[0][0], 152)
        self.assertEqual(directory[17], (0, 0))
        self.assertEqual([bsp[start:start + size] for start, size in directory[:17]],
                         self.lumps)
        self.assertEqual(world.inspect_47(bsp), world.inspect_world(self.bsp))

    def test_reject_invalid_versions(self) -> None:
        for version in (True, False, 45, 48, 46.0, 47.0, "47", None):
            with self.subTest(version=version):
                self.assertRaises(ValueError, arena.resources, version)

    def test_tree_and_cluster(self) -> None:
        summary = world.inspect_world(self.bsp)
        self.assertEqual(summary, world.World(76, 76, 0, 0, 0, 1, 2, 1))
        plane, front, back, *bounds = unpack_from("<9i", self.lumps[3])
        self.assertEqual((front, back), (-1, -2))
        self.assertEqual(unpack_from("<4f", self.lumps[2], 16 * plane), (1, 0, 0, 0))
        self.assertEqual(unpack_from("<iiB", self.lumps[16]), (1, 8, 1))
        model = unpack_from("<6f4i", self.lumps[7])
        self.assertEqual(list(model[:6]), bounds)
        self.assertEqual(model[6:], (0, summary.faces, 0, len(arena.solids())))
        leaves = list(iter_unpack("<12i", self.lumps[4]))
        self.assertEqual(len(leaves), 2)
        self.assertEqual(leaves[0][2], 0)
        self.assertEqual(leaves[1][5], 0)
        for leaf in leaves:
            self.assertEqual(leaf[:2], (0, 0))
            self.assertEqual(leaf[8:], model[6:])
            for slot, length in ((5, summary.faces), (6, len(arena.solids()))):
                self.assertEqual([v for v, in iter_unpack("<i", self.lumps[slot])],
                                 list(range(length)))
        self.assertEqual(len(self.lumps[15]), 25 * 19 * 4 * 8)

    def test_outward_brush_planes(self) -> None:
        planes = list(iter_unpack("<4f", self.lumps[2]))
        sides = list(iter_unpack("<ii", self.lumps[9]))
        self.assertEqual(len(planes) % 2, 0)
        for a, b in zip(planes[::2], planes[1::2]):
            self.assertEqual(a, tuple(-value for value in b))
        expected = [(-1, 0, 0), (1, 0, 0), (0, -1, 0),
                    (0, 1, 0), (0, 0, -1), (0, 0, 1)]
        for first, count, shader in iter_unpack("<3i", self.lumps[8]):
            self.assertEqual((count, shader), (6, 0))
            self.assertEqual([planes[i][:3] for i, _ in sides[first:first + count]], expected)
        self.assertEqual(tuple(_boxes(self.lumps)), arena.solids())

    def test_faces_and_lightmaps(self) -> None:
        vertices = list(iter_unpack("<10f4B", self.lumps[10]))
        indexes = [i for i, in iter_unpack("<i", self.lumps[11])]
        boxes = _boxes(self.lumps)
        cells = set()
        floor = {}
        for face in iter_unpack("<12i12f2i", self.lumps[13]):
            first, count, start, size, page, x, y, w, h = face[3:12]
            self.assertEqual((count, size, w, h), (4, 6, 16, 16))
            self.assertTrue(0 <= x <= 112 and 0 <= y <= 112 and not x % 16 and not y % 16)
            self.assertNotIn((page, x, y), cells)
            cells.add((page, x, y))
            quad = vertices[first:first + 4]
            normal = face[21:24]
            axis = next(i for i, value in enumerate(normal) if value)
            self.assertTrue(any(
                all(p[axis] == box[int(normal[axis] > 0)][axis]
                    and all(box[0][i] <= p[i] <= box[1][i] for i in range(3)) for p in quad)
                for box in boxes))
            for p in quad:
                self.assertEqual(p[7:10], normal)
                self.assertIn(128 * p[5], (x + 0.5, x + 15.5))
                self.assertIn(128 * p[6], (y + 0.5, y + 15.5))
            if normal == (0, 0, 1) and quad[0][2] == 0:
                light = self.lumps[14]
                start_pixel = 128 * (page * 128 + y) + x
                floor[quad[0][:2]] = [
                    light[3 * (start_pixel + 128 * j):3 * (start_pixel + 128 * j + w)]
                    for j in range(h)]
            for i in range(start, start + size, 3):
                a, b, c = (quad[j] for j in indexes[i:i + 3])
                ab = [b[k] - a[k] for k in range(3)]
                ac = [c[k] - a[k] for k in range(3)]
                u, v = (axis + 1) % 3, (axis + 2) % 3
                self.assertLess((ab[u] * ac[v] - ab[v] * ac[u]) * normal[axis], 0)
        self.assertEqual(len(floor), 18)
        for (x, y), tile in floor.items():
            if x < 512:
                right = floor[x + 256, y]
                self.assertEqual([row[-3:] for row in tile], [row[:3] for row in right])
            if y > -128:
                self.assertEqual(tile[-1], floor[x, y - 256][0])

    def test_spawn_and_pickup_access(self) -> None:
        boxes = _boxes(self.lumps)
        reachable = _walkable(boxes)
        records = [dict(re.findall(r'"([^"]+)" "([^"]+)"', block))
                   for block in re.findall(r"\{([^}]+)\}", self.lumps[0].decode("ascii"))]
        self.assertEqual(records[0]["classname"], "worldspawn")
        classes = [entry["classname"] for entry in records]
        self.assertTrue({"weapon_rocketlauncher", "item_health", "item_armor_combat",
                         "ammo_rockets", "weapon_shotgun"} <= set(classes))
        spawns = set()
        for entry in records[1:]:
            x, y, z = map(int, entry["origin"].split())
            if entry["classname"] == "info_player_intermission":
                continue
            self.assertEqual(reachable[x, y], z - 32)
            if entry["classname"] == "info_player_deathmatch":
                spawns.add((x, y))
                # Direct view across the court at standing eye height.
                for frame in range(101):
                    self.assertFalse(any(
                        lo[0] <= x * frame / 100 <= hi[0] and lo[1] <= y * frame / 100 <= hi[1]
                        and lo[2] <= 50 <= hi[2] for lo, hi in boxes))
        self.assertGreaterEqual(len(spawns), 4)
        self.assertEqual({reachable[0, y] for y in (320, 400, 512)}, {0, 16, 32})
        self.assertNotIn((272, 240), reachable)
        self.assertNotIn((768, 0), reachable)
