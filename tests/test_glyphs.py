"""Read back the synthetic HUD as straight-alpha, bottom-origin TGA files."""
from pathlib import Path
from struct import unpack_from
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import glyphs


def _pixel(data: bytes, x: int, y: int) -> bytes:
    width, height = unpack_from("<HH", data, 12)
    start = 18 + ((height - 1 - y) * width + x) * 4
    return data[start:start + 4]


class GlyphTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.files = glyphs.resources()

    def test_inventory_and_encoding(self):
        other = glyphs.resources()
        self.assertIsNot(self.files, other)
        self.assertEqual(self.files, other)
        self.assertEqual(len(set(other.values())), len(other))
        weapons = "machinegun shotgun rocket plasma grenade railgun lightning bfg".split()
        expected = {"gfx/2d/bigchars.tga"}
        expected.update(f"gfx/2d/crosshair{i}.tga" for i in "abcdefghij")
        for name in "zero one two three four five six seven eight nine minus".split():
            expected.add(f"gfx/2d/numbers/{name}_32b.tga")
        for family, variants in (("w", weapons + ["gauntlet", "grapple"]), ("a", weapons),
                                 ("h", ["green", "yellow", "red", "mega"]),
                                 ("r", ["shard", "yellow", "red"])):
            expected.update(f"icons/icon{family}_{name}.tga" for name in variants)
        self.assertEqual(set(other), expected)
        for path, data in other.items():
            with self.subTest(path=path):
                size = 256 if path.endswith("bigchars.tga") else 64
                self.assertEqual(data[:12], b"\0\0\2" + bytes(9))
                self.assertEqual(unpack_from("<HHBB", data, 12), (size, size, 32, 8))
                self.assertEqual(len(data), 18 + size * size * 4)
                self.assertEqual(set(data[21::4]), {0, 255})
                for y in (0, size - 1):
                    self.assertFalse(any(_pixel(data, x, y)[3] for x in range(size)))
                    self.assertFalse(any(_pixel(data, y, x)[3] for x in range(size)))

    def test_alphabet(self):
        data = self.files["gfx/2d/bigchars.tga"]
        self.assertEqual(set(data[18::4]), {255})
        self.assertEqual(set(data[19::4]), {255})
        self.assertEqual(set(data[20::4]), {255})
        masks = []
        for code in range(256):
            x0, y0 = (code % 16) * 16, (code // 16) * 16
            mask = frozenset((x, y) for y in range(16) for x in range(16)
                             if _pixel(data, x0 + x, y0 + y)[3])
            self.assertTrue(all(0 < x < 15 and 0 < y < 15 for x, y in mask))
            self.assertEqual(bool(mask), (code & 127) in (10, 11) or 33 <= (code & 127) <= 126)
            masks.append(mask)
        self.assertEqual(len(set(masks[33:127])), 94)
        self.assertEqual(masks[:128], masks[128:])
        self.assertEqual(masks[10], {(x, y) for y in (13, 14) for x in range(3, 13)})
        self.assertEqual(masks[11], {(x, y) for y in range(1, 15) for x in range(3, 13)
                                     if y <= 2 or y >= 13 or x <= 4 or x >= 11})
        # The top bar of T and the left stem of F catch atlas and cell flips.
        self.assertEqual(masks[ord("T")], frozenset(
            (x, y) for y in range(1, 15) for x in range(3, 13) if y <= 2 or x in (7, 8)))
        self.assertIn((3, 13), masks[ord("F")])
        self.assertNotIn((12, 13), masks[ord("F")])

    def test_display_segments(self):
        names = "zero one two three four five six seven eight nine minus".split()
        for name, count in zip(names, (6, 2, 5, 5, 4, 5, 6, 3, 7, 6, 1), strict=True):
            data = self.files[f"gfx/2d/numbers/{name}_32b.tga"]
            probes = [(32, y) for y in (8, 32, 56)] + [(x, y) for x in (12, 52) for y in (20, 44)]
            self.assertEqual(sum(bool(_pixel(data, x, y)[3]) for x, y in probes), count, name)
            self.assertTrue(all(channel == 255 for i, channel in enumerate(data[18:]) if i % 4 != 3))
        minus = self.files["gfx/2d/numbers/minus_32b.tga"]
        self.assertEqual(_pixel(minus, 32, 32)[3], 255)
        one = self.files["gfx/2d/numbers/one_32b.tga"]
        self.assertEqual(_pixel(one, 52, 20)[3], 255)
        self.assertEqual(_pixel(one, 52, 44)[3], 255)

    def test_crosshair_alignment(self):
        for style in "abcdefghij":
            data = self.files[f"gfx/2d/crosshair{style}.tga"]
            visible = {(x, y) for y in range(64) for x in range(64) if _pixel(data, x, y)[3]}
            white = {(x, y) for x, y in visible if _pixel(data, x, y) == b"\xff" * 4}
            self.assertTrue(white and white < visible)
            self.assertEqual(visible, {(63-x, y) for x, y in visible})
            if style not in "hj":
                self.assertEqual(visible, {(x, 63-y) for x, y in visible})
            self.assertEqual((32, 32) in white, style in "acdgj")

    def test_badges(self):
        for path, data in self.files.items():
            if path.startswith("icons/"):
                colors = {data[i:i+4] for i in range(18, len(data), 4)}
                self.assertIn(b"\xff" * 4, colors)
                self.assertEqual(len(colors), 5, path)
        weapon = self.files["icons/iconw_rocket.tga"]
        ammo = self.files["icons/icona_rocket.tga"]
        self.assertEqual(_pixel(weapon, 5, 32), bytes((222, 226, 43, 255)))
        self.assertEqual(_pixel(ammo, 5, 32), bytes((45, 183, 255, 255)))
