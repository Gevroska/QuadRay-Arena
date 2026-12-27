"""Original in-memory IBSP records for the structural inspection contract."""
from dataclasses import FrozenInstanceError
from pathlib import Path
from struct import pack, pack_into
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import world


def _surface(kind: int, vertex: int, vertices: int, first: int, indexes: int,
             lightmap: int = -1, width: int = 0, height: int = 0) -> bytes:
    return pack("<8i64x2i", 0, -1, kind, vertex, vertices, first, indexes,
                lightmap, width, height)


def _records() -> dict[int, bytes]:
    return {
        0: b"{}\0",
        1: bytes(72),
        4: pack("<12i", 1, *([0] * 7), 0, 3, 0, 0)
           + pack("<12i", -1, *([0] * 7), 2, 1, 0, 0),
        5: pack("<3i", 0, 1, 3),
        7: pack("<10i", *([0] * 6), 0, 3, 0, 0)
           + pack("<10i", *([0] * 6), 3, 1, 0, 0),
        10: bytes(22 * 44),
        11: pack("<9i", 0, 2, 1, 0, 1, 2, 2, 3, 0),
        13: (_surface(1, 0, 3, 0, 3, 0)
             + _surface(2, 3, 15, 3, 0, 0, 3, 5)
             + _surface(3, 18, 4, 3, 6)
             + _surface(4, 22, 0, 9, 0)),
        14: bytes(49152),
        16: pack("<ii", 2, 1) + b"\x03\x02",
    }


def _encode(records: dict[int, bytes], version: int = 46, padding: bytes = b"") -> bytes:
    directory = bytes(144 if version == 47 else 136)
    data = bytearray(b"IBSP" + pack("<i", version) + directory + padding)
    for slot, payload in records.items():
        data.extend(bytes(-len(data) % 4))
        pack_into("<ii", data, 8 + 8 * slot, len(data), len(payload))
        data.extend(payload)
    return bytes(data)


def _extended() -> dict[int, bytes]:
    records = _records()
    records[0] = b'{\n"key" "value { }"\n}\n{"other" "a\\"b"}\n\0'
    records[2] = pack("<4f", 0.0, 0.0, 1.0, 0.0)
    records[3] = pack("<iii24x", 0, 1, -1) + pack("<iii24x", 0, -1, -2)
    records[4] = records[4][:40] + pack("<ii", 0, 1) + records[4][48:]
    records[6] = pack("<i", 0)
    records[7] = records[7][:32] + pack("<ii", 0, 1) + records[7][40:]
    records[8] = pack("<iii", 0, 1, 0)
    records[9] = pack("<ii", 0, 0)
    records[12] = pack("<64sii", b"mist", 0, 0)
    records[13] = pack("<ii", 0, 0) + records[13][8:]
    records[15] = bytes(8)
    records[17] = b"\xff" * 256
    return records


class VertexLighting(unittest.TestCase):
    def test_only_unused_lightmap_uvs_may_be_nonfinite(self) -> None:
        for version, inspect in ((46, world.inspect_world), (47, world.inspect_47)):
            records = _records()
            records[13] = _surface(1, 0, 3, 0, 3, -3) + records[13][104:]
            self.assertEqual(inspect(_encode(records, version)).faces, 1)
            for component in range(10):
                with self.subTest(version=version, component=component):
                    vertices = bytearray(22 * 44)
                    pack_into("<f", vertices, 4 * component, float("nan"))
                    records[10] = bytes(vertices)
                    if component in (5, 6):
                        self.assertEqual(inspect(_encode(records, version)).faces, 1)
                    else:
                        with self.assertRaisesRegex(ValueError, "invalid vertex"):
                            inspect(_encode(records, version))

    def test_shared_ranges_in_both_orders(self) -> None:
        for version, inspect in ((46, world.inspect_world), (47, world.inspect_47)):
            records = _records()
            vertices = bytearray(records[10])
            pack_into("<ff", vertices, 2 * 44 + 20, float("inf"), float("-inf"))
            records[10] = bytes(vertices)
            rest = records[13][104:]
            face = _surface(1, 0, 3, 0, 3, -3)
            for lightmap in (-3, -1, 0):
                overlapping = _surface(1, 2, 3, 0, 3, lightmap)
                for pair in (face + overlapping, overlapping + face):
                    with self.subTest(version=version, lightmap=lightmap, pair=pair[:32]):
                        records[13] = pair + rest
                        if lightmap == -3:
                            self.assertEqual(inspect(_encode(records, version)).faces, 2)
                        else:
                            with self.assertRaisesRegex(ValueError, "invalid vertex"):
                                inspect(_encode(records, version))
            # An unused vertex is outside the exception.
            records[13] = face + rest
            records[10] = bytes(22 * 44) + bytes(vertices[2 * 44:3 * 44])
            with self.assertRaisesRegex(ValueError, "invalid vertex"):
                inspect(_encode(records, version))


class ExplicitInspection(unittest.TestCase):
    def test_separate_formats_with_padding_and_opaque_tail(self) -> None:
        records = _extended()
        data = _encode(records, 47, b"\xff" * 40) + b"reserved"
        with self.assertRaisesRegex(ValueError, "^Live disabled$"):
            world.inspect_world(data)
        expected = world.World(4, 1, 1, 1, 1, 2, 1, 2)
        self.assertEqual(world.inspect_47(data), expected)
        del records[17]
        self.assertEqual(world.inspect_47(_encode(records, 47)), expected)
        self.assertEqual(world.inspect_world(_encode(records)), expected)
        for invalid in (_encode(records), b"IBSP" + pack("<i", 47) + bytes(143),
                        b"XXXX" + data[4:], b"IBSP" + pack("<i", 48) + data[8:]):
            self.assertRaises(ValueError, world.inspect_47, invalid)

    def test_extra_lump_range_and_all_record_strides(self) -> None:
        data = _encode(_extended(), 47)
        for start, size in ((144, 128), (152, 128), (153, 128), (-4, 128),
                            (152, -128), (len(data), 128), (0, 128)):
            with self.subTest(start=start, size=size):
                changed = bytearray(data)
                pack_into("<ii", changed, 144, start, size)
                self.assertRaises(ValueError, world.inspect_47, bytes(changed))
        for slot in (*range(1, 16), 17):
            with self.subTest(slot=slot):
                records = _extended()
                records[slot] = records[slot][:-1]
                with self.assertRaisesRegex(ValueError, "incomplete lump record"):
                    world.inspect_47(_encode(records, 47))

    def test_collision_and_rendering_fields(self) -> None:
        nan = 0x7FC00000
        mutations = {
            2: [(3, nan)],
            3: [(0, 1), (1, 2), (1, -3), (1, 0), (1, -2), (2, 1), (10, 0)],
            4: [(10, -1), (11, 2)],
            6: [(0, -1), (0, 1)],
            7: [(0, nan), (8, -1), (9, 2)],
            8: [(0, -1), (1, 0), (1, 2), (2, -1), (2, 1)],
            9: [(0, -1), (0, 1), (1, -1), (1, 1)],
            10: [(9, nan)],
            11: [(0, -1), (1, 3)],
            12: [(16, -2), (16, 1), (17, -2), (17, 1)],
            13: [(1, -2), (1, 1), (8, -1), (9, 129), (10, 129), (11, -1), (12, nan)],
        }
        for slot, cases in mutations.items():
            for field, value in cases:
                with self.subTest(slot=slot, field=field, value=value):
                    records = _extended()
                    changed = bytearray(records[slot])
                    pack_into("<i", changed, 4 * field, value)
                    records[slot] = bytes(changed)
                    self.assertRaises(ValueError, world.inspect_47, _encode(records, 47))
        with patch.object(world, "_MAX_DEPTH", 1):
            with self.assertRaisesRegex(ValueError, "invalid node tree"):
                world.inspect_47(_encode(_extended(), 47))

    def test_entity_and_fixed_text_fields(self) -> None:
        for text in (b"{}", b"\0", b"{\0}\0", b"{{}}\0", b'{"a"}\0', b'{"a" "b}\0',
                     b"{\x01}\0", b"{} extra\0", b"{\0", b"}\0"):
            with self.subTest(text=text):
                records = _extended()
                records[0] = text
                with self.assertRaisesRegex(ValueError, "entity"):
                    world.inspect_47(_encode(records, 47))
        for slot in (1, 12):
            records = _extended()
            records[slot] = b"x" * 64 + records[slot][64:]
            self.assertRaises(ValueError, world.inspect_47, _encode(records, 47))


class WorldInspection(unittest.TestCase):
    def test_detached_counts_and_unordered_lumps(self) -> None:
        expected = world.World(4, 1, 1, 1, 1, 2, 1, 2)
        for records in (_records(), dict(reversed(_records().items()))):
            result = world.inspect_world(_encode(records))
            self.assertEqual(result, expected)
            with self.assertRaises(FrozenInstanceError):
                result.faces = 9

    def test_no_visibility_and_padded_rows(self) -> None:
        records = _records()
        del records[16]
        self.assertEqual(world.inspect_world(_encode(records)).clusters, 0)
        records[4] = pack("<i", 65536) + records[4][4:]
        self.assertRaises(ValueError, world.inspect_world, _encode(records))
        records[4] = _records()[4]
        records[16] = pack("<ii", 2, 8) + bytes(16)
        self.assertEqual(world.inspect_world(_encode(records)).clusters, 2)

    def test_patch_without_lightmaps_or_indexes(self) -> None:
        valid = ((3, 3), (31, 31), (31, 3))
        invalid = ((1, 5), (3, 4), (4, 3), (33, 3), (3, 33))
        for width, height in valid + invalid:
            with self.subTest(width=width, height=height):
                vertices = width * height
                data = _encode({
                    1: bytes(72),
                    4: pack("<i28xii8x", 0, 0, 1),
                    5: bytes(4),
                    7: pack("<24xii8x", 0, 1),
                    10: bytes(44 * vertices),
                    13: _surface(2, 0, vertices, 0, 0, -1, width, height),
                })
                if (width, height) in valid:
                    self.assertEqual(world.inspect_world(data), world.World(1, 0, 1, 0, 0, 0, 0, 1))
                else:
                    with self.assertRaisesRegex(ValueError, "invalid patch grid"):
                        world.inspect_world(data)

    def test_header_and_version(self) -> None:
        for data in (b"", b"IBSP", b"MASK" + bytes(140), b"IBSP" + pack("<i", 45),
                     b"IBSP" + pack(">i", 46), _encode({})[:-1], _encode({}),
                     bytearray(_encode(_records()))):
            self.assertRaises(ValueError, world.inspect_world, data)
        for suffix in (b"", bytes(136)):
            with self.assertRaisesRegex(ValueError, "^Live disabled$"):
                world.inspect_world(b"IBSP" + pack("<i", 47) + suffix)

    def test_directory_including_opaque_lumps(self) -> None:
        data = _encode(_records())
        for start, size in ((-4, 1), (144, -1), (0, 4), (140, 8), (145, 1),
                            (144, 1), (148, 72), (len(data) + 2, 0), (144, 2**31 - 1)):
            with self.subTest(start=start, size=size):
                changed = bytearray(data)
                pack_into("<ii", changed, 8 + 8 * 8, start, size)
                self.assertRaises(ValueError, world.inspect_world, bytes(changed))

    def test_required_records_and_strides(self) -> None:
        for slot in (1, 4, 5, 7, 10, 11, 13, 14):
            with self.subTest(slot=slot):
                records = _records()
                records[slot] = records[slot][:-1]
                with self.assertRaisesRegex(ValueError, "incomplete lump record"):
                    world.inspect_world(_encode(records))
                del records[slot]
                self.assertRaises(ValueError, world.inspect_world, _encode(records))

    def test_record_references(self) -> None:
        cases = {
            4: [(0, -2), (0, 2), (8, -1), (9, -1), (20, 3)],
            5: [(0, -1), (2, 4)],
            7: [(6, -1), (7, -1), (17, 2)],
            11: [(0, -1), (8, 4), (8, 18)],
            13: [(0, 1), (0, -1), (2, 0), (2, 5), (3, -1), (4, -1), (3, 20),
                 (5, -1), (6, -1), (6, 2), (6, 0), (5, 7), (7, -2), (7, 1),
                 (26 + 24, 1), (26 + 25, 4), (26 + 25, 3), (26 + 24, 2**31 - 1)],
        }
        for slot, mutations in cases.items():
            for field, value in mutations:
                with self.subTest(slot=slot, field=field, value=value):
                    records = _records()
                    changed = bytearray(records[slot])
                    pack_into("<i", changed, 4 * field, value)
                    records[slot] = bytes(changed)
                    self.assertRaises(ValueError, world.inspect_world, _encode(records))

    def test_visibility_shape(self) -> None:
        for payload in (b"x", pack("<ii", 0, 0), pack("<ii", -1, 0), pack("<ii", 2, -1),
                        pack("<ii", 9, 1) + bytes(9), pack("<ii", 2, 1) + bytes(3),
                        pack("<ii", 2, 1) + bytes(1), pack("<ii", 2**31 - 1, 2**31 - 1)):
            with self.subTest(payload=payload):
                records = _records()
                records[16] = payload
                self.assertRaises(ValueError, world.inspect_world, _encode(records))

    def test_budgets_and_shared_indexes(self) -> None:
        records = _records()
        data = _encode(records)
        with patch.object(world, "_MAX_BYTES", len(data) - 1):
            self.assertRaises(ValueError, world.inspect_world, data)
        with patch.object(world, "_MAX_REFERENCES", 8):
            self.assertRaises(ValueError, world.inspect_world, data)
        records[13] *= 4
        self.assertEqual(world.inspect_world(_encode(records)).surfaces, 16)
        records[13] += _surface(1, 0, 3, 0, 3)
        with self.assertRaisesRegex(ValueError, "index visit limit"):
            world.inspect_world(_encode(records))
