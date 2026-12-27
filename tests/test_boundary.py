"""Synthetic version 1 profile and graphics policy checks."""
from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace
from itertools import product
from pathlib import Path
import struct
import sys
import tempfile
import unittest
from unittest.mock import patch
from subprocess import CalledProcessError

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
from profiles import Layer, Mode, Mount, preset
import boundary
from arena import resources


class NativeScene(unittest.TestCase):
    @staticmethod
    def packet():
        # One unlit triangle and one independent triangle for the optional ray pass.
        coords = ((-1, -1, 0), (1, -1, 0), (0, 1, 0))
        v = b"".join(boundary.VERTEX.pack(*p, 0, 0, 0, 0, 0xffffffff) for p in coords)
        eye = boundary.CAMERA.pack(0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 1, 1, 3, 0)
        eye += b"".join(struct.pack("<3f", *p) for p in coords)
        head = boundary.HEADER.pack(boundary.SCENE_V4, 1, len(v), 0, 0, 1, 0, 0,
                                    0, 0, 0, 42, len(eye), 7, 0, 0)
        matrix = tuple(float(i % 5 == 0) for i in range(16))
        draw = boundary.DRAW.pack(*matrix, 0, 1, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 3,
                                  0, 0, 960, 540, 0, 0, 0)
        return head + v + draw + eye

    def test_exact_layout_and_generation(self):
        blob = self.packet()
        self.assertEqual(len(blob), 64 + 96 + 144 + 64 + 36)
        self.assertEqual(boundary.inspect_scene(blob, 6), (7, 1, 1))
        self.assertRaises(ValueError, boundary.inspect_scene, blob, 7)
        self.assertRaises(ValueError, boundary.inspect_scene, bytearray(blob))
        self.assertRaises(ValueError, boundary.inspect_scene, blob + bytes(4))
        for i in (0, 63, 64, 159, 303, 304, len(blob) - 1):
            self.assertRaises(ValueError, boundary.inspect_scene, blob[:i])

    def test_presentation_epoch(self):
        blob = bytearray(self.packet())
        for epoch in (0, 1, 200):
            struct.pack_into("<II", blob, 56, epoch, 0x51520402)
            self.assertEqual(boundary.inspect_scene(bytes(blob)), (7, 1, 1))
        for epoch, tag in ((1, 0), (0, 0x51520403), (0x80000000, 0x51520402)):
            struct.pack_into("<II", blob, 56, epoch, tag)
            self.assertRaises(ValueError, boundary.inspect_scene, bytes(blob))

    def test_multiple_draws_without_camera(self):
        blob = self.packet()
        header = bytearray(blob[:64])
        struct.pack_into("<II", header, 4, 2, 192)
        struct.pack_into("<I", header, 24, 1)
        struct.pack_into("<I", header, 36, 1)
        struct.pack_into("<I", header, 48, 0)
        second = bytearray(blob[160:304])
        struct.pack_into("<f", second, 72, 3.0)
        struct.pack_into("<I", second, 84, 1)
        struct.pack_into("<I", second, 92, 1)
        struct.pack_into("<I", second, 100, 2)
        prefix = bytes(header) + blob[64:160] * 2 + blob[160:304]
        self.assertEqual(boundary.inspect_scene(prefix + bytes(second)), (7, 2, 2))
        for first in (0.0, 2.5, 6.0):
            struct.pack_into("<f", second, 72, first)
            self.assertRaises(ValueError, boundary.inspect_scene, prefix + bytes(second))

    def test_hud_roles_and_status_views(self):
        blob = bytearray(self.packet())
        start = 64 + 96
        for offset, value in ((132, 1), (136, 1), (136, 2)):
            row = blob.copy()
            struct.pack_into("<I", row, start + offset, value)
            self.assertEqual(boundary.inspect_scene(bytes(row)), (7, 1, 1))
        for offset, value in ((132, 2), (136, 3), (140, 1)):
            row = blob.copy()
            struct.pack_into("<I", row, start + offset, value)
            self.assertRaises(ValueError, boundary.inspect_scene, bytes(row))
        struct.pack_into("<I", blob, 20, 0)
        struct.pack_into("<I", blob, 28, 1)
        struct.pack_into("<I", blob, start + 92, 2)
        for tag in range(6):
            struct.pack_into("<I", blob, start + 140, tag)
            self.assertEqual(boundary.inspect_scene(bytes(blob)), (7, 1, 1))
        for offset, value in ((132, 1), (136, 2), (140, 6)):
            row = blob.copy()
            struct.pack_into("<I", row, start + offset, value)
            self.assertRaises(ValueError, boundary.inspect_scene, bytes(row))

    def test_corrupt_draw_camera_and_attachment(self):
        cases = ((0, 0x51520003), (4, 4097), (8, 97), (12, 1), (16, 1), (20, 2),
                 (36, 1), (48, 1), (64, 0x7f800000), (160, 0x7fc00000),
                 (232, 0x3f800000), (244, 1), (252, 4), (256, 8192),
                 (260, 2), (272, 6), (284, 0), (360, 6), (364, 1), (368, 0xff800000))
        for offset, word in cases:
            with self.subTest(offset=offset):
                blob = bytearray(self.packet())
                struct.pack_into("<I", blob, offset, word)
                self.assertRaises(ValueError, boundary.inspect_scene, bytes(blob))


class Diagnostics(unittest.TestCase):
    def test_native_report(self):
        report = "QR_HOST queue_age_us=4 dispatch_ns=0\nQR_QUERIES samples=1024 total_ns=200"
        with patch.object(boundary, "run", return_value=report):
            self.assertEqual(boundary.fixture_result(Path(".")), report)
        for bad in (report + " suffix", "extra\n" + report, report.replace("1024", "0"),
                    report.replace("us=4", "us=4x"), report.splitlines()[1]):
            with patch.object(boundary, "run", return_value=bad):
                with self.assertRaisesRegex(ValueError, "^Unexpected native fixture report[.]$"):
                    boundary.fixture_result(Path("."))

    def test_exact_lifecycle_report(self):
        lines = (["QR_PIPE samples=64 p50_us=1 p95_us=5 p99_us=10"] +
                 ["QR_OPEN", "QR_CLOSE max_age_us=3"] * 3 + ["QR_LIFECYCLE_OK"])
        for gpu in (False, True):
            output = "\n".join((["QR_FORWARD_VULKAN"] if gpu else []) + lines)
            with patch("builtins.print") as emit:
                boundary.lifecycle_report(output, gpu)
                emit.assert_called_once()
            for bad in (output + " details", output.replace("samples=64", "samples=0"),
                        output.replace("age_us=3", "age_us=-1"), output + "\nERROR: failed",
                        output + "\nQR_OTHER", output.replace("QR_OPEN", "QR_OPEN details")):
                with patch("builtins.print") as emit:
                    self.assertRaises(ValueError, boundary.lifecycle_report, bad, gpu)
                    emit.assert_not_called()

    def test_ray_markers(self):
        deny, hit = "QR_RAY_FALLBACK", "QR_RAY_OK trials=3 pixels_per_trial=32 hits=8,8,0"
        version = "4.8.stable.official." + boundary.PINS["godot"][1][:9]
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory).resolve()
            exe = tmp / "synthetic"
            exe.touch()
            with patch.object(boundary, "os", environ={"QUADRAY_GODOT": str(exe)}), \
                    patch.object(boundary.shutil, "copyfile"):
                for forced, actual in ((deny, hit), (deny, deny)):
                    with patch.object(boundary, "run", side_effect=[version, forced, actual]) as run, \
                            patch("builtins.print"):
                        boundary.rays(tmp, tmp)
                        self.assertIn("--deny-rt", run.call_args_list[1].args)
                        self.assertNotIn("--deny-rt", run.call_args_list[2].args)
                for forced, actual in ((hit, hit), (deny, hit + "\n" + deny), (deny, "QR_RAY_OK"),
                                       (deny, hit.replace("8,8,0", "0,0,0")), (deny, hit + " suffix"),
                                       (deny + " suffix", hit), (deny, hit.replace("trials=3", "trials=0")),
                                       (deny, ""), (deny, hit + "\nERROR: failed")):
                    with patch.object(boundary, "run", side_effect=[version, forced, actual]), \
                            patch("builtins.print"):
                        self.assertRaises(ValueError, boundary.rays, tmp, tmp)

    def test_only_first_synthetic_difference(self):
        diff = "Replay mode=2 hz=85 run=12 index=78 field=angles[1] expected=-9 actual=5"
        err = CalledProcessError(2, "fixture", output="hidden\n" + diff + "\nmore")
        with patch.object(boundary, "run", side_effect=err):
            with self.assertRaises(ValueError) as raised:
                boundary.fixture_result(Path("."))
            self.assertEqual(str(raised.exception), diff)
            err.output = diff + " extra"
            self.assertRaises(CalledProcessError, boundary.fixture_result, Path("."))


def fixture(mode):
    count = 9 if mode is Mode.CLASSIC else 1
    return tuple(Layer(mode, "v1", i, 47 if mode is Mode.LIVE else 46, True,
                       (("maps/a.bsp", bytes([mode, i])),)) for i in range(count))


class Profiles(unittest.TestCase):
    def test_live_fixture_switch_and_revocation(self):
        m = Mount()
        key = "maps/relay.bsp"
        good = resources(47)[key]
        live = Layer(Mode.LIVE, "v1", 0, 47, True, ((key, good),), approved_live_version="v1")
        available = {Mode.LIVE: (live,), Mode.CLASSIC: fixture(Mode.CLASSIC)}
        m.select(Mode.CLASSIC, "v1", available)
        original = m.open("maps/a.bsp")
        for sources in (available, {Mode.LIVE: (live,)}):
            m.select(Mode.LIVE, "v1", sources)
            self.assertRaises(ValueError, m.read, original)
            h = m.open(key)
            self.assertEqual(m.read(h), good)
            self.assertRaises(KeyError, m.open, "maps/a.bsp")
            m.select(Mode.CLASSIC, "v1", available)
            self.assertRaises(ValueError, m.read, h)
            self.assertRaises(KeyError, m.open, key)
        self.assertRaises(ValueError, m.select, Mode.LIVE, "v2",
                          {Mode.LIVE: (replace(live, version="v2"),)})
        for bad in (replace(live, approved_live_version=None),
                    replace(live, approved_live_version=True),
                    replace(live, verified=False), replace(live, bsp=46),
                    replace(live, entries=((key, resources(46)[key]),)),
                    replace(live, entries=((key, good), ("maps/b.bsp", good[:64]))),
                    replace(live, entries=(("textures/a.tga", b"x"),)),
                    replace(live, entries=((key, good), ("Other/B.BSP", good[:64]))),
                    replace(live, entries=((key, good), ("vm/ui.qvm", b"x")))):
            m.select(Mode.LIVE, "v1", available)
            h = m.open(key)
            self.assertRaises(ValueError, m.select, Mode.LIVE, "v1", {Mode.LIVE: (bad,)})
            self.assertIsNone(m.namespace)
            self.assertRaises(ValueError, m.read, h)

    def test_isolation(self):
        class SelectedOnly(dict):
            def get(self, key):
                self.assert_mode(key)
                return super().get(key)
        for enabled in product((False, True), repeat=3):
            available = SelectedOnly({m: fixture(m) for m, present in zip(Mode, enabled) if present})
            mount = Mount()
            for mode in (*Mode, Mode.CLASSIC):
                with self.subTest(enabled=enabled, mode=mode):
                    available.assert_mode = lambda k: self.assertIs(k, mode)
                    if mode not in available or mode is Mode.LIVE:
                        self.assertRaises(ValueError, mount.select, mode, "v1", available)
                        self.assertIsNone(mount.namespace)
                        self.assertRaises(KeyError, mount.open, "maps/a.bsp")
                    else:
                        mount.select(mode, "v1", available)
                        self.assertEqual(mount.namespace, (mode, "v1"))
                        self.assertEqual(mount.read(mount.open("Maps/A.bsp")),
                                         bytes([mode, len(available[mode]) - 1]))

    def test_warm_switch(self):
        m = Mount()
        available = {mode: fixture(mode) for mode in Mode}
        available[Mode.FREE] = (replace(available[Mode.FREE][0],
                                        entries=(("maps/free.bsp", b"free"),)),)
        handles = []
        for mode in (Mode.CLASSIC, Mode.FREE, Mode.CLASSIC):
            m.select(mode, "v1", available)
            for h in handles:
                self.assertRaises(ValueError, m.read, h)
            h = m.open("maps/free.bsp" if mode is Mode.FREE else "maps/a.bsp")
            handles.append(h)
            self.assertEqual(m.read(h), m.read(h))
            self.assertRaises(KeyError, m.open, "maps/a.bsp" if mode is Mode.FREE else "maps/free.bsp")
        self.assertRaises(ValueError, m.select, None, "v1", available)
        self.assertRaises(ValueError, m.read, h)

    def test_reject(self):
        mode = Mode.CLASSIC
        layers = fixture(mode)
        base = layers[0]
        bad = [replace(base, verified=False), replace(base, mode=Mode.FREE),
               replace(base, version="v2"), replace(base, bsp=47), replace(base, priority=1),
               replace(base, entries=()), replace(base, entries=(("a.wav", b""),)),
               replace(base, entries=base.entries + (("MAPS/A.BSP", b"other"),))]
        for path in ("../a.wav", "./a.wav", "maps//a.bsp", "/a.wav", "mods/a.dll", "test.qvm",
                     "maps/../a.bsp", "maps/a.bsp.", "a.cfg", "a.exe"):
            bad.append(replace(base, entries=((path, b"x"),)))
        m = Mount()
        for candidate in [layers[:-1], *((x, *layers[1:]) for x in bad)]:
            m.select(mode, "v1", {mode: layers})
            h = m.open("maps/a.bsp")
            m.read(h)
            self.assertRaises(ValueError, m.select, mode, "v1", {mode: candidate})
            self.assertRaises(ValueError, m.read, h)
            self.assertIsNone(m.namespace)

    def test_owner_and_version(self):
        m = Mount()
        m.select(Mode.FREE, "v1", {Mode.FREE: fixture(Mode.FREE)})
        h = m.open("maps/a.bsp")
        with ThreadPoolExecutor(1) as pool:
            self.assertRaises(RuntimeError, pool.submit(m.read, h).result)
        self.assertRaises(ValueError, Mount().read, h)
        m.select(Mode.FREE, "v2", {Mode.FREE: (replace(fixture(Mode.FREE)[0], version="v2"),)})
        self.assertEqual(m.namespace, (Mode.FREE, "v2"))
        self.assertRaises(ValueError, m.read, h)

    def test_fallback(self):
        for enhanced, rt in product((False, True), repeat=2):
            self.assertEqual(preset("rt", enhanced, rt), "rt" if enhanced and rt else "faithful")
            self.assertEqual(preset("enhanced", enhanced, rt), "enhanced" if enhanced else "faithful")
            self.assertEqual(preset("unknown", enhanced, rt), "faithful")
