# SPDX-License-Identifier: GPL-2.0-or-later
"""Synthetic checks of the offline build and launch contracts."""
from pathlib import Path
import json
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch


# The entry points use sibling imports. Keep their search path local to this import.
with patch.object(sys, "path", sys.path.copy()), patch.dict(sys.modules):
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "integration"))
    import build
    import inputs
    import integrity
    import play


class IntegrationTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()

    def apply_recipe(self, recipe):
        (self.root / "sample.edits").write_text(recipe, encoding="utf-8")
        with patch.object(build, "HERE", self.root):
            return build.apply_edits(self.root, "sample")

    def test_edit_coordinates_are_relative_to_each_layer(self):
        (self.root / "src").mkdir()
        source = self.root / "src/main.c"
        source.write_bytes(b"a\r\nb\r\nc\r\nd\r\n")
        changed = self.apply_recipe("// layer one\n@@ src/main.c 1 0\n+first\n"
                                    "@@ src/main.c 2 2\n+middle\n@@ src/main.c 5 0\n+last\n")
        self.assertEqual(changed, {"src/main.c"})
        self.assertEqual(source.read_bytes(), b"first\na\nmiddle\nd\nlast\n")
        self.apply_recipe("@@ src/main.c 3 1\n")
        self.assertEqual(source.read_bytes(), b"first\na\nd\nlast\n")

    def test_reject_bad_edits(self):
        (self.root / "src").mkdir()
        source = self.root / "src/main.c"
        source.write_bytes(b"a\nb\nc\n")
        for recipe in ("// empty", "+orphan", "@@ ../main.c 1 1", "@@ src/main.c 0 1",
                       "@@ src/main.c 3 2", "@@ src/main.c 2 2\n@@ src/main.c 3 1",
                       "@@ src/main.c 3 1\n@@ src/main.c 1 1"):
            with self.subTest(recipe=recipe):
                self.assertRaises(ValueError, self.apply_recipe, recipe)
                self.assertEqual(source.read_bytes(), b"a\nb\nc\n")

    def test_renderer_routes(self):
        for mode, script in (("classic", "fx.gd"), ("free", "free.gd"), ("live", "arena47.gd")):
            for preset in ("faithful", "enhanced", "rt"):
                with self.subTest(mode=mode, preset=preset):
                    self.assertEqual(play.route(mode, "native", preset), ("native", "native.gd"))
                    self.assertEqual(build.targets(mode, "native"), ("native",))
                    legacy = mode == "classic" and preset == "faithful"
                    expected = ("play", "play.gd") if legacy else ("fx", script)
                    self.assertEqual(play.route(mode, "comparison", preset), expected)
                    self.assertIn(expected[0], build.targets(mode, "comparison"))

    def test_windows_bus_layouts(self):
        # Protocol tag, byte offset of the input header and total mapping bytes.
        self.assertEqual(play.layout("play"), (0x51520002, 4_147_248, 4_155_536))
        self.assertEqual(play.layout("fx"), (0x51520003, 9_179_312, 9_187_600))
        self.assertEqual(play.layout("native"), (0x51520004, 33_554_488, 302_063_768))
        self.assertEqual(len(play.FIELDS), 24)

    def test_offline_commands_and_local_settings(self):
        for mode, game, arena in (("classic", "baseq3", "q3dm1"), ("free", "relay", "relay"),
                                  ("live", "local47", "campgrounds")):
            with self.subTest(mode=mode):
                run = self.root / mode
                data = run / "inputs"
                args = play.engine_args(mode, run, data, None)
                self.assertEqual(args[-4:], ["+exec", "local.cfg", "+map", arena])
                self.assertEqual(args[1:-4:3], ["+set"] * ((len(args)-5) // 3))
                config = dict(zip(args[2:-4:3], args[3:-4:3], strict=True))
                self.assertEqual(config["fs_basepath"], str(data))
                self.assertEqual(config["fs_homepath"], str(run / "home"))
                for key in ("net_enabled", "cl_motd", "cl_allowDownload", "sv_allowDownload", "sv_public"):
                    self.assertEqual(config[key], "0", key)
                for key in ("vm_game", "vm_cgame", "vm_ui"):
                    self.assertEqual(config[key], "2", key)
                self.assertEqual(config["s_initsound"], "1")
                lines = (run / "home" / game / "local.cfg").read_text(encoding="ascii").splitlines()
                for setting in ("set g_gravity 800", "set g_speed 320", "set pmove_fixed 0",
                                "set pmove_msec 8", 'bind MOUSE1 "+attack"'):
                    self.assertIn(setting, lines)

    def test_replay_disables_audio_and_interactive_config(self):
        args = play.engine_args("classic", self.root, self.root / "inputs", 100)
        self.assertNotIn("+exec", args)
        self.assertFalse((self.root / "home/baseq3/local.cfg").exists())
        self.assertEqual(args[args.index("s_initsound")+1], "0")

    def test_child_environments(self):
        state = self.root / "cache"
        opts = SimpleNamespace(mode="live", preset="rt", deny_rt=True, warm=False,
                               exercise=False, replay=None)
        parent = {"SystemRoot": "system", "PATH": "tools", "QUADRAY_DATA": "unrelated",
                  "QR_LIVE_ROOT": "input", "QR_MEDIA_1": "stale", "QR_EXACT": "stale"}
        with patch.object(play, "os", SimpleNamespace(environ=parent)):
            engine, view = play.environments("sample", state, self.root, {"QR_MEDIA_0": "media"}, opts)
            opts.mode, opts.replay = "classic", 100
            replay, display = play.environments("second", state, self.root, {}, opts)
        for env in (engine, view, replay, display):
            self.assertTrue({"QUADRAY_DATA", "QR_LIVE_ROOT", "QR_MEDIA_1"}.isdisjoint(env))
            self.assertEqual(env["PATH"], str(Path("system") / "System32"))
            self.assertEqual(env["APPDATA"], str(state))
            self.assertEqual(env["TEMP"], str(self.root))
        self.assertEqual(engine["QR_MEDIA_0"], "media")
        self.assertNotIn("QR_MEDIA_0", view)
        self.assertNotIn("QR_MEDIA_0", replay)
        self.assertNotIn("QR_PRESET", engine)
        self.assertNotIn("SDL_AUDIODRIVER", engine)
        self.assertNotIn("QR_EXACT", engine)
        self.assertEqual(view["QR_DENY"], "1")
        self.assertEqual(replay["QR_TIMELINE"], "100")
        self.assertEqual(replay["QR_EXACT"], "1")
        self.assertEqual(replay["SDL_AUDIODRIVER"], "dummy")
        self.assertNotIn("QR_TIMELINE", display)

    def test_reject_unrelated_inputs_and_overlapping_roots(self):
        roots = {"QUADRAY_LAB": Path("build"), "QUADRAY_RUNS": Path("runs"),
                 "QUADRAY_DATA": Path("data"), "QR_LIVE_ROOT": Path("media")}
        with patch.object(inputs, "external", side_effect=roots.__getitem__):
            for mode, key in (("free", "QUADRAY_DATA"), ("free", "QR_LIVE_ROOT"),
                              ("classic", "QR_LIVE_ROOT"), ("live", "QUADRAY_DATA")):
                with self.subTest(mode=mode, key=key), patch.object(inputs, "os", SimpleNamespace(environ={key: "x"})):
                    self.assertRaisesRegex(ValueError, "unrelated", inputs.roots, mode)
            with patch.object(inputs, "os", SimpleNamespace(environ={})):
                self.assertEqual(inputs.roots("free"), (Path("build"), Path("runs"), None))
                roots["QUADRAY_DATA"] = roots["QUADRAY_RUNS"]
                self.assertRaisesRegex(ValueError, "separate", inputs.roots, "classic")
                roots["QUADRAY_DATA"] = Path("runs/data")
                self.assertRaisesRegex(ValueError, "separate", inputs.roots, "classic")

    def test_reject_nested_input_boundary(self):
        base = self.root / "baseq3"
        base.mkdir()
        for marker in (".git", ".stfolder"):
            (base / marker).mkdir()
            self.assertRaisesRegex(ValueError, "boundary", inputs.packages, "live", self.root)
            (base / marker).rmdir()

    def test_input_record_rejects_changed_package(self):
        package = self.root / "sample.pk3"
        package.write_bytes(b"sample")
        record = self.root / "live-inputs.json"
        with patch.object(inputs, "packages", return_value=[package]):
            self.assertRaisesRegex(ValueError, "inputs.py", inputs.verified, "live", self.root, self.root)
            record.write_text(json.dumps(inputs.hashes([package])), encoding="utf-8")
            self.assertEqual(inputs.verified("live", self.root, self.root), [package])
            package.write_bytes(b"change")
            self.assertRaisesRegex(ValueError, "changed", inputs.verified, "live", self.root, self.root)

    def test_classic_campaign_requires_paired_engine(self):
        session = self.root / "quadray" / "build-sample"
        release = session / "classic-native/out/RelWithDebInfo"
        release.mkdir(parents=True)
        for path in [release / name for name in build.BINARIES] + [session / "native.dll"]:
            path.write_bytes(b"sample")
        args = (self.root, session, "classic", "native")
        self.assertRaisesRegex(ValueError, "during build", integrity.publish_selector, *args, recipe={})
        self.assertFalse((session / "classic-native.json").exists())
        integrity.publish_selector(*args, recipe=integrity.campaign_recipe())
        integrity.check_build(*args)
        manifest = session / "classic-native.json"
        current = json.loads(manifest.read_text(encoding="utf-8"))
        current["campaign"]["campaign.edits"] = "0" * 64
        manifest.write_text(json.dumps(current), encoding="utf-8")
        self.assertRaisesRegex(ValueError, "Rebuild", integrity.check_build, *args)
        del current["campaign"]
        manifest.write_text(json.dumps(current), encoding="utf-8")
        self.assertRaisesRegex(ValueError, "Rebuild", integrity.check_build, *args)

    def test_build_selector_and_changed_files(self):
        base = self.root / "quadray"
        session = base / "build-sample"
        session.mkdir(parents=True)
        profile = ("free", "native")
        release = session / "free-native/out/RelWithDebInfo"
        code = session / "free-native/engine/code"
        vm = self.root / "io-build/Debug/baseq3/vm"
        files = [release / name for name in build.BINARIES] + [vm / name for name in build.MODULES]
        files.extend([session / "native.dll", code / "game/bg_misc.c", code / "cgame/cg_sample.c",
                      session / "relay/maps/relay.bsp", session / "relay/maps/relay.aas"])
        for path in files:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"sample")
        integrity.publish_selector(self.root, session, *profile)
        self.assertEqual(play.select_build(self.root, *profile), session)
        integrity.check_build(self.root, session, *profile)
        for path in files:
            with self.subTest(file=path.name):
                path.write_bytes(b"change")
                self.assertRaisesRegex(ValueError, "changed", integrity.check_build, self.root, session, *profile)
                path.write_bytes(b"sample")
        (base / "free-native.txt").write_text("../build-other", encoding="ascii")
        self.assertRaisesRegex(ValueError, "selector", play.select_build, self.root, *profile)
