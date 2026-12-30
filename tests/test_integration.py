# SPDX-License-Identifier: GPL-2.0-or-later
"""Synthetic checks of the offline build and launch contracts."""
from pathlib import Path
import json
import mmap
import re
import os
import shutil
import struct
import subprocess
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

    @unittest.skipUnless(os.environ.get("QUADRAY_LAB") and shutil.which("gcc"),
                         "Needs gcc and an external lab")
    def test_brush_witness(self):
        recipe = (build.HERE / "native.edits").read_text(encoding="utf-8").splitlines()

        def extract(first, last):
            start = next(i for i, line in enumerate(recipe) if line.startswith(first))
            end = next(i for i in range(start + 1, len(recipe)) if recipe[i].startswith(last))
            self.assertTrue(all(line.startswith("+") for line in recipe[start:end]))
            return "\n".join(line[1:] for line in recipe[start:end])

        code = r"""
#include <assert.h>
#include <string.h>
enum { MAX_PARSE_ENTITIES=16, MAX_ENTITIES_IN_SNAPSHOT=8, SOLID_BMODEL=0xffffff, RDF_NOWORLDMODEL=1 };
typedef struct { int parseEntitiesNum, numEntities, messageNum, serverTime; } clSnapshot_t;
typedef struct { int modelindex, solid, eType; } entityState_t;
typedef struct { unsigned qr_serial, qr_snapshot, qr_brush[8]; } trRefdef_t;
typedef struct { int time, rdflags; } refdef_t;
static struct { int parseEntitiesNum; entityState_t parseEntities[16]; } cl;
static struct { void (*StageBrushView)(int, unsigned, unsigned, const unsigned *); } re;
""" + extract("+static void QR_BrushIdentity(", "+// Client-thread observer") + "\n" + extract(
            "+// The synchronous scene submission", "@@ ") + r"""
static void empty(const trRefdef_t *view) {
    assert(!view->qr_snapshot);
    for (int i=0;i<8;i++) assert(!view->qr_brush[i]);
}
int main(void) {
    re.StageBrushView = RE_StageBrushView;
    refdef_t fd = { 300, 0 };
    clSnapshot_t s = { 14, 5, 23, 280 };
    cl.parseEntitiesNum = 19;
    cl.parseEntities[14] = (entityState_t){31, SOLID_BMODEL, 4};
    cl.parseEntities[15] = (entityState_t){255, SOLID_BMODEL, 4};
    cl.parseEntities[0] = (entityState_t){4, SOLID_BMODEL, 4};
    cl.parseEntities[1] = (entityState_t){4, SOLID_BMODEL, 0};
    cl.parseEntities[2] = (entityState_t){1, 0, 4};
    trRefdef_t view;
    QR_BrushIdentity(&s, 300);
    QR_BindBrushView(&view, &fd);
    assert(view.qr_serial==1 && view.qr_snapshot==23);
    assert(view.qr_brush[0]==0x80000000u && view.qr_brush[7]==0x80000000u);
    QR_BindBrushView(&view, &fd);
    empty(&view);
    assert(!view.qr_serial);
    cl.parseEntities[2] = cl.parseEntities[0];
    QR_BrushIdentity(&s, 300);
    QR_BindBrushView(&view, &fd);
    assert(view.qr_serial==2 && view.qr_brush[0]==0x80000000u);
    QR_BrushIdentity(&s, 299);
    QR_BindBrushView(&view, &fd);
    empty(&view);
    QR_BrushIdentity(&s, 300);
    fd.rdflags=RDF_NOWORLDMODEL;
    QR_BindBrushView(&view, &fd);
    empty(&view);
    fd.rdflags=0;
    for (int i=0;i<7;i++) {
        clSnapshot_t t = s;
        if (i==0) t.parseEntitiesNum=3;
        if (i==1) t.parseEntitiesNum=16;
        if (i==2) t.serverTime=301;
        if (i==3) t.messageNum=0;
        if (i==4) t.numEntities=9;
        if (i==5) t.parseEntitiesNum=-1;
        QR_BrushIdentity(i==6 ? NULL : &t, 300);
        QR_BindBrushView(&view,&fd);
        empty(&view);
    }
    return 0;
}
"""
        with tempfile.TemporaryDirectory(dir=build.external("QUADRAY_LAB"), prefix="brush-") as temp:
            work = Path(temp)
            env = dict(os.environ, TEMP=temp, TMP=temp, TMPDIR=temp)
            (work / "brush.c").write_text(code, encoding="ascii", newline="\n")
            subprocess.run(["gcc", "-std=c11", "-Wall", "-Wextra", "-Werror", "brush.c", "-o", "brush.exe"],
                           cwd=work, env=env, check=True, timeout=90)
            subprocess.run([work / "brush.exe"], cwd=work, env=env, check=True, timeout=10)

    def test_native_layers_replace_the_comparison_transfer(self):
        # Apply the real layers to blank translation units. This isolates
        # integration changes from upstream stencil diagnostics. No engine
        # sources, game data, drivers or graphics hardware are required.
        def blanks(src, dest, revision, entries):
            code = dest / "code"
            for layer in ("common", "free", "live", "campaign", "native", "baseline"):
                recipe = build.HERE / (layer + ".edits")
                for line in recipe.read_text(encoding="utf-8").splitlines():
                    if not line.startswith("@@ "):
                        continue
                    _, name, start, count = line.split()
                    self.assertRegex(name, r"^[a-z0-9_]+/[a-z0-9_]+\.[ch]$")
                    path = code / name
                    path.parent.mkdir(parents=True, exist_ok=True)
                    length = int(start) + int(count)
                    self.assertTrue(0 < length < 100000)
                    if not path.exists() or path.stat().st_size < length:
                        path.write_bytes(b"\n" * length)

        with patch.object(build, "export", blanks):
            for mode in build.MODES:
                for renderer in build.RENDERERS:
                    for target in build.targets(mode, renderer):
                        with self.subTest(mode=mode, target=target):
                            tree = self.root / (mode + "-" + target)
                            build.prepare(None, tree, mode, target)
                            code = tree / "code"
                            changes = "\n".join(p.read_text(encoding="utf-8") for p in code.rglob("*.c"))
                            changes = "".join(changes.split())
                            client = (code / "client" / "cl_cgame.c").read_text(encoding="utf-8")
                            call = ("#ifdef QR_OBSERVE_VIEW\n        QR_SubmitViewIdentity(VMA(1));\n"
                                    "#endif\n        re.RenderScene( VMA(1) );")
                            self.assertEqual(client.count(call), 1)
                            self.assertEqual(client.count("QR_SubmitViewIdentity(VMA(1))"), 1)
                            self.assertEqual(client.count("#define QR_OBSERVE_VIEW 1"), int(target == "native"))
                            if target == "native":
                                self.assertLess(client.index("static unsigned QR_ViewIdentity"), client.index(call))
                                self.assertIn("QR_Draw(numIndexes,indexes);return;", changes)
                                self.assertIn("staticvoidQR_Submit(void){QR_Geometry();}", changes)
                                self.assertIn("memcpy(out,geometry,h.geometry)", changes)
                                self.assertIn("sizeof(calls)+sizeof(QRScene)>QR_BLOCK", changes)
                                for token in ("glReadPixels", "slot->rgba", "slot->distance", "qr_pre", "qr_depth"):
                                    self.assertNotIn(token, changes)
                            else:
                                self.assertIn("qglReadPixels", changes)
                                self.assertIn("slot->rgba", changes)
                                self.assertNotIn("QR_Geometry", changes)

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
        self.assertEqual(play.VIEW_STAMP_BYTES, 8)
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
                self.assertEqual(config["r_picmip"], "0")
                self.assertLessEqual(sum(a.startswith("+") for a in args), 31)
                lines = (run / "home" / game / "local.cfg").read_text(encoding="ascii").splitlines()
                for setting in ("set g_gravity 800", "set g_speed 320", "set pmove_fixed 0",
                                "set pmove_msec 8", 'bind MOUSE1 "+attack"'):
                    self.assertIn(setting, lines)

    def test_replay_disables_audio_and_interactive_config(self):
        args = play.engine_args("classic", self.root, self.root / "inputs", 100)
        self.assertNotIn("+exec", args)
        self.assertFalse((self.root / "home/baseq3/local.cfg").exists())
        self.assertEqual(args[args.index("s_initsound")+1], "0")
        self.assertEqual(args[args.index("r_picmip")+1], "0")
        self.assertLessEqual(sum(a.startswith("+") for a in args), 31)

    def test_world_trace_verification(self):
        opts = SimpleNamespace(mode="classic", preset="faithful", deny_rt=False, warm=False,
                               exercise=True, replay=None, trace_world=True, series=False)
        # A global environment clear can discard empty Git settings on Windows.
        with patch.object(play, "os", SimpleNamespace(environ={"SystemRoot": "system"})):
            children = play.environments("sample", self.root, self.root, {}, opts)
        self.assertTrue(all(child["QR_TRACE_WORLD"] == "1" for child in children))
        self.assertNotIn("world_trace.gd", play.project_files("native", "native.gd"))
        row = ("QR_WORLD_CAST generation=1 triangles=4 surfaces=7 omitted=3 approximate=1 "
               "moving=7 lights=1 skipped=1 actor_omitted=0 actor_approximate=2 hits=240 lit=220\n")
        with patch("builtins.print"):
            play.verify_world(row, opts, 1)
            self.assertRaises(ValueError, play.verify_world, row, opts, 2)
            self.assertRaises(ValueError, play.verify_world, row + 'QR_WORLD_CAST bad', opts, 1)
            for report in ("", row + row, row + "QR_WORLD_FAIL", row.replace("lit=220", "lit=241"),
                           row.replace("lights=1", "lights=33"), row.replace("generation=1", "generation=2")):
                self.assertRaises(ValueError, play.verify_world, report, opts, 1)
            opts.series = True
            self.assertRaises(ValueError, play.verify_world, row, opts, 1)
            play.verify_world("".join(row.replace("generation=1", f"generation={i}") for i in (1, 2, 3)), opts, 3)

    def test_interactive_lighting_reports(self):
        opts = SimpleNamespace(mode="classic", path_view=True, exercise=False, replay=None)
        (self.root / "engine.txt").write_text("QR_ACTIVE local net=0\n", encoding="ascii")
        sample = "QR_PATH_VIEW generation=1 triangles=4 moving=2 lights=3 map_lights=2 skipped=0"
        fallback = "QR_PATH_FALLBACK packet"
        spotted = sample + " sun=0 spots=2"
        lines = [sample, spotted, fallback, sample + " unexpected", fallback + " unexpected",
                 spotted + " unexpected", sample + " spots=1", "QR_PATH_FALLBACK /file"]
        (self.root / "presentation.txt").write_text("\n".join(lines), encoding="ascii")
        for enabled in (True, False):
            opts.path_view = enabled
            with patch("builtins.print") as output:
                play.verify(self.root, opts, "native", 0)
                self.assertEqual([call.args[0] for call in output.call_args_list],
                                 [sample, spotted, fallback] if enabled else [])

    def test_path_submissions(self):
        opts = SimpleNamespace(mode="classic", preset="faithful", deny_rt=False, warm=False,
                               exercise=True, replay=None, path_view=True, series=False)
        with patch.object(play, "os", SimpleNamespace(environ={"SystemRoot": "system"})):
            children = play.environments("sample", self.root, self.root, {}, opts)
        self.assertTrue(all(c["QR_TRACE_WORLD"] == c["QR_PATH_VIEW"] == "1" for c in children))
        row = ("QR_PATH_SAMPLE generation=1 frame=4 hits=180 lit=170\n"
               "QR_PATH_VIEW generation=1 triangles=4 moving=2 lights=1 map_lights=0 skipped=0\n"
               "QR_PATH_COVERAGE generation=1 eligible=8 submitted=8 reused=7\n")
        end = "QR_PATH_SUMMARY frames=8 resets=1 fallbacks=0\n"
        with patch("builtins.print"):
            play.verify_path(row + end, opts, 1, 8)
            play.verify_path(row.replace("lights=1 map_lights=0", "lights=4096 map_lights=4064") + end, opts, 1, 8)
            solar = row.replace("skipped=0", "skipped=0 sun=1")
            play.verify_path(solar.replace("lights=1 map_lights=0", "lights=4097 map_lights=4065") + end, opts, 1, 8)
            play.verify_path(solar.replace("map_lights=0", "map_lights=1") + end, opts, 1, 8)
            spotted = solar.replace("sun=1", "sun=1 spots=2")
            play.verify_path(spotted.replace("lights=1 map_lights=0", "lights=3 map_lights=3") + end, opts, 1, 8)
            play.verify_path(spotted.replace("sun=1 spots=2", "sun=0 spots=0") + end, opts, 1, 8)
            for invalid in [spotted.replace("lights=1 map_lights=0", "lights=3 map_lights=2"),
                            spotted.replace("sun=1 spots=2", "sun=0 spots=-1"),
                            spotted.replace("sun=1 spots=2", "spots=0")]:
                self.assertRaises(ValueError, play.verify_path, invalid + end, opts, 1, 8)
            self.assertRaises(ValueError, play.verify_path, solar + end, opts, 1, 8)
            self.assertRaises(ValueError, play.verify_path, solar.replace("sun=1", "sun=2") + end, opts, 1, 8)
            for report in (row, end, row + end * 2, row + end + "QR_PATH_FALLBACK motion",
                           row + end + "QR_PATH_REASON packet_axis count=1\n",
                           row + end.replace("fallbacks=0", "fallbacks=1"),
                           row.replace("generation=1", "generation=2") + end,
                           row.replace("lights=1", "lights=33") + end,
                           row.replace(" map_lights=0", "") + end,
                           row.replace("map_lights=0", "map_lights=2") + end,
                           row.replace("lights=1 map_lights=0", "lights=4065 map_lights=4065") + end,
                           row.replace("eligible=8", "eligible=998") + end,
                           row.replace("lit=170", "lit=90") + end,
                           row.replace("=8", "=6") + end, row.split("\n", 1)[1] + end):
                self.assertRaises(ValueError, play.verify_path, report, opts, 1, 8)
            self.assertRaises(ValueError, play.verify_path, row + end, opts, 1, 7)
            self.assertRaises(ValueError, play.verify_path, row + end, opts, 2, 8)
            lost = row.replace("reused=7", "reused=0") + end.replace("resets=1", "resets=8")
            self.assertRaises(ValueError, play.verify_path, lost, opts, 1, 8)
            observation = "QR_PATH_TIME generation=1 frame=6 cpu_us=1,2,3,4 gpu_ns=5,6,7,8\n"
            self.assertRaises(ValueError, play.verify_path, row + observation + end, opts, 1, 8)
            opts.path_timing = True
            self.assertRaises(ValueError, play.verify_path, row + end, opts, 1, 8)
            play.verify_path(row + observation + end, opts, 1, 8)
            opts.path_timing = False
            opts.check_targets = opts.input_timing = True
            with patch.object(play, "os", SimpleNamespace(environ={"SystemRoot": "system"})):
                both = play.environments("timed", self.root, self.root, {}, opts)
            self.assertTrue(all(c["QR_INPUT_TIMING"] == c["QR_CHECK_TARGETS"] == "1" for c in both))
            sets = "".join(f"QR_PATH_INPUTS generation=1 frame={frame} mode={mode} input=1280x720 "
                           f"output={size} images={count}\n"
                           for frame, size in ((4, "2560x1440"), (6, "3840x2160"))
                           for mode, count in ((1, 6), (2, 10)))
            self.assertRaises(ValueError, play.verify_path, sets + row + end, opts, 1, 8)
            row = row.replace("reused=7", "reused=6")
            end = end.replace("resets=1", "resets=2")
            short = row.replace("=8", "=2").replace("reused=6", "reused=0")
            play.verify_path(sets + short + end.replace("frames=8", "frames=2"), opts, 1, 2)
            self.assertRaises(ValueError, play.verify_path, sets + lost, opts, 1, 8)
            play.verify_path(sets + row + end, opts, 1, 8)
            for bad in ("", sets * 2, sets.replace("frame=4", "frame=8"),
                        sets.replace("frame=6", "frame=4"), sets.replace("frame=6", "frame=4294967296"),
                        sets.replace("1280x720", "1920x1080"), sets.replace("images=10", "images=6")):
                self.assertRaises(ValueError, play.verify_path, bad + row + end, opts, 1, 8)

    def test_path_timing_view_only(self):
        opts = SimpleNamespace(mode="classic", preset="faithful", deny_rt=False, warm=False,
                               exercise=True, replay=None, path_view=True, path_timing=False)
        parent = {"SystemRoot": "system", "QR_PATH_TIMING": "1"}
        with patch.object(play, "os", SimpleNamespace(environ=parent)):
            for child in play.environments("sample", self.root, self.root, {}, opts):
                self.assertNotIn("QR_PATH_TIMING", child)
            opts.path_timing = True
            engine, view = play.environments("sample", self.root, self.root, {}, opts)
        self.assertNotIn("QR_PATH_TIMING", engine)
        self.assertEqual(view["QR_PATH_TIMING"], "1")

    def test_path_timing_percentiles_by_generation(self):
        # Opposing stage trends make the percentile of totals different from the sum of percentiles.
        rows = [f"QR_PATH_TIME generation=1 frame={21 + i} cpu_us={i},{101 - i},3,4 "
                f"gpu_ns={10 * i},{20 * (101 - i)},0,1" for i in range(100, 0, -1)]
        rows.insert(1, "QR_PATH_TIME generation=2 frame=4294967295 "
                       "cpu_us=0,0,10000000,1 gpu_ns=0,0,1,10000000000")
        rows.insert(2, "QR_PATH_SUMMARY frames=104 resets=2 fallbacks=0")
        self.assertEqual(play.path_timings("\n".join(rows), [(21, 101), (122, 3)]), [
            dict(samples=100, missing=0,
                 cpu_us=[(50, 95, 99), (50, 95, 99), (3,) * 3, (4,) * 3, (108,) * 3],
                 gpu_ns=[(500, 950, 990), (1000, 1900, 1980), (0,) * 3, (1,) * 3,
                         (1511, 1961, 2001)]),
            dict(samples=1, missing=1,
                 cpu_us=[(0,) * 3, (0,) * 3, (10000000,) * 3, (1,) * 3, (10000001,) * 3],
                 gpu_ns=[(0,) * 3, (0,) * 3, (1,) * 3, (10000000000,) * 3, (10000000001,) * 3]),
        ])

    def test_path_timing_generation_boundaries(self):
        first = "QR_PATH_TIME generation=1 frame=23 cpu_us=1,2,3,4 gpu_ns=5,6,7,8\n"
        second = "QR_PATH_TIME generation=2 frame=31 cpu_us=5,6,7,8 gpu_ns=1,2,3,4\n"
        spans = [(22, 3), (30, 3)]
        for report in ("", first, second, first + second + first,
                       first + first.replace("23", "24") + first.replace("23", "25") + second):
            with self.subTest(report=report):
                self.assertRaises(ValueError, play.path_timings, report, spans)
        for frame in (0, 21, 22, 30, 32):
            with self.subTest(frame=frame):
                self.assertRaises(ValueError, play.path_timings, first.replace("23", str(frame)) + second, spans)
        self.assertRaises(ValueError, play.path_timings, first + second.replace("31", "4294967296"), spans)

    def test_path_timing_rejects_bad_rows_among_valid_samples(self):
        good = "QR_PATH_TIME generation=1 frame=23 cpu_us=1,2,3,4 gpu_ns=5,6,7,8\n"
        row = good.replace("23", "24")
        for bad in ("QR_PATH_TIME", row.rstrip() + " extra", row.replace("generation=1", "generation=0"),
                    row.replace("generation=1", "generation=2"), row.replace("24", "+24"),
                    row.replace("1,2,3,4", "0,0,0,0"), row.replace("5,6,7,8", "0,0,0,0"),
                    row.replace("1,2", "-1,2"), row.replace("7,8", "7,+8"),
                    row.replace("1,2", "1.5,2"), row.replace("7,8", "7,x"),
                    row.replace("3,4", "3"), row.replace("7,8", "7,8,9"),
                    row.replace("3,4", "3,10000001"), row.replace("5,6", "10000000001,6")):
            with self.subTest(bad=bad):
                self.assertRaises(ValueError, play.path_timings, good + bad, [(22, 3)])

    @unittest.skipUnless(os.name == "nt" and os.environ.get("QUADRAY_LAB") and shutil.which("gcc"),
                         "External Windows compiler required")
    def test_event_clock_mapping(self):
        # Use the actual named mapping with separate producer and consumer processes.
        source = r"""
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
// Observe the requested length as well as opening the real mapping.
static SIZE_T requested;
#define MapViewOfFile(h,a,hi,lo,n) MapViewOfFile(h,a,hi,lo,(requested=(n)))
#include "native_bus.h"
#undef MapViewOfFile
#include <assert.h>
#include <stdio.h>
#include <stddef.h>
int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "layouts")) {
        printf("%zu %zu %zu %u\n", sizeof(QRCampaignBus), sizeof(QRDesktopBus),
               offsetof(QRDesktopBus, version), (unsigned)QR_DESKTOP_CONTROLS);
        return 0;
    }
    assert(argc == 5);
    int timed = atoi(argv[2]), view = atoi(argv[3]);
    QRBus *bus = qr_connect();
    if (!strcmp(argv[1], "old")) {
        assert(!bus && !qr_timing && !qr_view_stamp);
        return 0;
    }
    assert(bus && requested == strtoull(argv[4], NULL, 10));
    if (!strcmp(argv[1], "names")) {
        QRDesktopBus *controls = (QRDesktopBus *)bus;
        assert(sizeof(controls->opponent_by_slot) == 8);
        assert((unsigned char *)qr_view_stamp == (unsigned char *)(controls + 1));
        for (int i = 0; i < 8; ++i) assert(!controls->opponent_by_slot[i]);
        controls->opponent_by_slot[7] = 3;
        assert(*qr_view_stamp == 123);
        return 0;
    }
    assert(qr_timing == (timed ? (QRLatencyInput *)(bus+1) : NULL));
    if (view) {
        size_t offset = sizeof(QRBus) + (timed ? sizeof(QRLatencyInput) : 0);
        assert(qr_view_stamp == (volatile LONG64 *)((unsigned char *)bus + offset));
        assert((uintptr_t)qr_view_stamp % 8 == 0);
        if (argv[1][0] == 'p') {
            LONG64 stamp = ((LONG64)INT32_MAX << 32) | 0xfedcba98u;
            assert(InterlockedExchange64(qr_view_stamp, UINT32_MAX) == 0);
            assert(InterlockedExchange64(qr_view_stamp, stamp) == UINT32_MAX);
        }
    } else assert(!qr_view_stamp);
    if (argv[1][0] != 'o') {
        for (int n=0; n<1600; ++n) {
            ULONGLONG start=GetTickCount64();
            if (argv[1][0]=='p') {
                LONG index=bus->write;
                while ((index+1)%512==InterlockedCompareExchange(&bus->read,0,0)) {
                    assert(GetTickCount64()-start<15000);
                    Sleep(1);
                }
                bus->events[index].a=n;
                qr_input_publish(qr_timing,index,qr_input_stamp_us());
                InterlockedExchange(&bus->write,(index+1)%512);
            } else {
                LONG index=bus->read;
                while (index==InterlockedCompareExchange(&bus->write,0,0)) {
                    assert(GetTickCount64()-start<15000);
                    Sleep(1);
                }
                assert(bus->events[index].a==n);
                qr_input_consume(qr_timing,index,qr_input_stamp_us());
                InterlockedExchange(&bus->read,(index+1)%512);
            }
        }
    }
    // The consumer checks only after the producer has published all events.
    if (view && argv[1][0] == 'c') {
        LONG64 stamp = InterlockedCompareExchange64(qr_view_stamp, 0, 0);
        assert((uint32_t)stamp == 0xfedcba98u && (stamp >> 32) == INT32_MAX);
    }
    assert(UnmapViewOfFile(bus));
    return 0;
}
"""
        with tempfile.TemporaryDirectory(dir=play.external("QUADRAY_LAB"), prefix="ring-") as tmp:
            work = Path(tmp)
            env = {k: v for k, v in os.environ.items() if not k.upper().startswith("QR_")}
            env.update(TEMP=tmp, TMP=tmp, TMPDIR=tmp)
            (work / "clock.c").write_text(source, encoding="utf-8")
            exe = work / "clock.exe"
            subprocess.run(["gcc", "-std=c11", "-Wall", "-Wextra", "-Werror", "-I", play.HERE,
                            "clock.c", "-o", exe], cwd=work, env=env, check=True, timeout=90)
            version, _, size = play.layout("native")
            for timed in (0, 1):
                for view in (0, 1):
                    name = "Local\\QRArena" + os.urandom(16).hex()
                    child = dict(env, QR_SESSION=name, QR_PATH_VIEW=str(view))
                    offset = size + timed * play.INPUT_TIMING_BYTES
                    length = offset + view * play.VIEW_STAMP_BYTES
                    args = [str(timed), str(view), str(length)]
                    with self.subTest(timed=timed, view=view), mmap.mmap(-1, length, tagname=name) as buf:
                        struct.pack_into("<I", buf, 0, version)
                        subprocess.run([exe, "off", "0", "0", str(size)], cwd=work,
                                       env=dict(env, QR_SESSION=name), check=True, timeout=30)
                        if timed:
                            child["QR_INPUT_TIMING"] = "1"
                        with subprocess.Popen([exe, "consumer", *args], cwd=work, env=child) as consumer:
                            subprocess.run([exe, "producer", *args], cwd=work, env=child, check=True, timeout=30)
                            self.assertEqual(consumer.wait(timeout=30), 0)
                        if timed:
                            summary = play.input_timing(buf[size:offset])
                            self.assertEqual((summary["published"], summary["measured"]), (1600, 1600))
                        if view:
                            self.assertEqual(struct.unpack_from("<II", buf, offset), (0xfedcba98, 0x7fffffff))

            layouts = subprocess.check_output([exe, "layouts"], cwd=work, env=env, timeout=30)
            campaign, desktop, controls, tag = map(int, layouts.split())
            self.assertEqual(tag, 0x51524409)
            name = "Local\\QRArena" + os.urandom(16).hex()
            length = desktop + play.VIEW_STAMP_BYTES
            child = dict(env, QR_SESSION=name, QR_DESKTOP="1", QR_CAMPAIGN="2",
                         QR_DESKTOP_WORLD="1", QR_PATH_VIEW="1")
            with mmap.mmap(-1, length, tagname=name) as buf:
                struct.pack_into("<I", buf, 0, version)
                struct.pack_into("<Q", buf, desktop, 123)
                for mode, value in (("old", 0x51524408), ("names", tag)):
                    struct.pack_into("<I", buf, controls, value)
                    subprocess.run([exe, mode, "0", "1", str(length)], cwd=work, env=child,
                                   check=True, timeout=30)
                self.assertEqual(struct.unpack_from("<Q", buf, desktop), (123,))
            for flag, length in (("QR_CAMPAIGN", campaign), ("QR_SKIRMISH", campaign), ("QR_DESKTOP", desktop)):
                name = "Local\\QRArena" + os.urandom(16).hex()
                child = dict(env, QR_SESSION=name, QR_PATH_VIEW="1", QR_INPUT_TIMING="1")
                child[flag] = "1"
                with self.subTest(flag=flag), mmap.mmap(-1, length, tagname=name) as buf:
                    struct.pack_into("<I", buf, 0, version)
                    if flag == "QR_DESKTOP":
                        struct.pack_into("<I", buf, controls, tag)
                    subprocess.run([exe, "off", "0", "0", str(length)], cwd=work, env=child, check=True, timeout=30)

    def test_event_timing_summary(self):
        data = bytearray(play.INPUT_TIMING_BYTES)
        self.assertRaises(ValueError, play.input_timing, data)
        struct.pack_into("<3Q", data, 0, 105, 0, 250000)
        struct.pack_into("<5Q", data, 64, 100, 0, 140000, 101, 260000)
        for i, count in ((0, 1), (12, 49), (51, 45), (10001, 5)):
            struct.pack_into("<Q", data, 128 + i * 8, count)
        self.assertEqual(play.input_timing(data),
                         dict(published=105, measured=100, unmeasured=5, p50=120, p95=510,
                              p99=">100000", max=140000))
        for offset, value in [(0, 100), (8, 1), (64, 1), (72, 1), (80, 510), (88, 106), (128, 8)]:
            bad = data.copy()
            struct.pack_into("<Q", bad, offset, value)
            self.assertRaises(ValueError, play.input_timing, bad)
        self.assertRaises(ValueError, play.input_timing, data[:-1])
        single = bytearray(play.INPUT_TIMING_BYTES)
        struct.pack_into("<3Q", single, 0, 1, 0, 100)
        struct.pack_into("<5Q", single, 64, 1, 0, 0, 1, 100)
        struct.pack_into("<Q", single, 128, 1)
        self.assertEqual(play.input_timing(single)["measured"], 1)
        for ingress in (99, 101):
            struct.pack_into("<Q", single, 16, ingress)
            self.assertRaises(ValueError, play.input_timing, single)

    def test_child_environments(self):
        state = self.root / "cache"
        opts = SimpleNamespace(mode="live", preset="rt", deny_rt=True, warm=False,
                               exercise=False, replay=None)
        parent = {"SystemRoot": "system", "PATH": "tools", "QUADRAY_DATA": "unrelated",
                  "QR_TRACE_WORLD": "1", "QR_PATH_VIEW": "1", "QR_INPUT_TIMING": "1",
                  "QR_CHECK_TARGETS": "1", "QR_LIVE_ROOT": "input", "QR_MEDIA_1": "stale", "QR_EXACT": "stale"}
        with patch.object(play, "os", SimpleNamespace(environ=parent)):
            engine, view = play.environments("sample", state, self.root, {"QR_MEDIA_0": "media"}, opts)
            opts.mode, opts.replay = "classic", 100
            replay, display = play.environments("second", state, self.root, {}, opts)
        for env in (engine, view, replay, display):
            self.assertNotIn("QR_TRACE_WORLD", env)
            self.assertNotIn("QR_PATH_VIEW", env)
            self.assertNotIn("QR_INPUT_TIMING", env)
            self.assertNotIn("QR_CHECK_TARGETS", env)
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

    def test_native_recipe_covers_local_includes(self):
        for mode in build.MODES:
            recipe = integrity.native_recipe(mode)
            layer = "campaign.edits" if mode == "classic" else mode + ".edits"
            self.assertTrue({"build.py", "native.cpp", "native_bus.h", "native.edits", "qr_bus.h",
                             "common.edits", layer, "lan_exchange.hpp", "lan_socket.hpp"} <= recipe.keys())
            for name in recipe:
                source = (build.HERE / name).read_text(encoding="utf-8")
                for header in re.findall(r'^\+?\s*#\s*include\s*"([^"]+)"', source, re.MULTILINE):
                    if header == "gdextension_interface.h":
                        continue  # Generated from the pinned external editor.
                    if header == "play_bus.h":
                        header = "native_bus.h"
                    self.assertIn(header, recipe, (mode, name))

    def test_classic_campaign_requires_paired_engine(self):
        session = self.root / "quadray" / "build-sample"
        release = session / "classic-native/out/RelWithDebInfo"
        release.mkdir(parents=True)
        for path in [release / name for name in build.BINARIES] + [session / "native.dll"]:
            path.write_bytes(b"sample")
        args = (self.root, session, "classic", "native")
        self.assertRaisesRegex(ValueError, "during build", integrity.publish_selector, *args, recipe={})
        self.assertFalse((session / "classic-native.json").exists())
        integrity.publish_selector(*args, recipe=integrity.native_recipe("classic"))
        integrity.check_build(*args)
        manifest = session / "classic-native.json"
        current = json.loads(manifest.read_text(encoding="utf-8"))
        for changed in ("campaign.edits", "lan_exchange.hpp", "peer.hpp", "preferences.hpp"):
            original = current["native"][changed]
            current["native"][changed] = "0" * 64
            manifest.write_text(json.dumps(current), encoding="utf-8")
            self.assertRaisesRegex(ValueError, "Rebuild", integrity.check_build, *args)
            current["native"][changed] = original
        del current["native"]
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
        self.assertRaisesRegex(ValueError, "during build", integrity.publish_selector, self.root, session,
                               *profile, recipe=integrity.native_recipe("live"))
        integrity.publish_selector(self.root, session, *profile, recipe=integrity.native_recipe("free"))
        self.assertEqual(play.select_build(self.root, *profile), session)
        integrity.check_build(self.root, session, *profile)
        for path in files:
            with self.subTest(file=path.name):
                path.write_bytes(b"change")
                self.assertRaisesRegex(ValueError, "changed", integrity.check_build, self.root, session, *profile)
                path.write_bytes(b"sample")
        (base / "free-native.txt").write_text("../build-other", encoding="ascii")
        self.assertRaisesRegex(ValueError, "selector", play.select_build, self.root, *profile)


PAUSE = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include <assert.h>
#include <string.h>

typedef int qboolean;
typedef struct { int pause_request, pause_applied; } QRDesktopBus;
typedef struct {
    int state;
    struct { struct { int type; } remoteAddress; } netchan;
} client_t;
enum { CS_CONNECTED = 1, CS_ACTIVE, NA_LOOPBACK, NA_BOT, NA_REMOTE };
struct { client_t clients[3]; } svs;
struct { int integer, modificationCount; } limit = {3, 0}, pause_var, *sv_maxclients = &limit, *cl_paused = &pause_var;
QRDesktopBus bus;
int desktop, network, engine_allows;

#define getenv(key) (desktop && !strcmp(key, "QR_DESKTOP") ? "1" : NULL)
static void *qr_connect(void) {
    assert(desktop);
    return &bus;
}
static int InterlockedCompareExchange(int *field, int value, int expected) {
    int old = *field;
    if (old == expected) *field = value;
    return old;
}
static void InterlockedExchange(int *field, int value) { *field = value; }
static int Cvar_VariableIntegerValue(const char *key) {
    assert(!strcmp(key, "net_enabled"));
    return network;
}
static void Cvar_Set(const char *key, const char *value) {
    assert(!strcmp(key, "cl_paused"));
    assert(!strcmp(value, "0") || !strcmp(value, "1"));
    pause_var.integer = value[0] - '0';
    pause_var.modificationCount++;
}
static qboolean SV_CheckPaused(void) { return engine_allows && pause_var.integer; }
static qboolean frame(void) {
// DECISION
    return paused;
}

int main(void) {
    const client_t local = {CS_ACTIVE, {{NA_LOOPBACK}}}, bot = {CS_ACTIVE, {{NA_BOT}}};
    svs.clients[0] = svs.clients[1] = bot;
    svs.clients[2] = local;
    bus.pause_request = engine_allows = 1;
    assert(!frame() && !pause_var.integer); // Developer session without desktop controls.
    pause_var.integer = 1;
    assert(frame() && !bus.pause_applied);
    pause_var.integer = 0;

    desktop = 1;
    engine_allows = 0;
    assert(!frame() && pause_var.integer && !bus.pause_applied);
    engine_allows = 1;
    assert(frame() && bus.pause_applied == 1);
    bus.pause_request = 0;
    assert(!frame() && !pause_var.integer && !bus.pause_applied);
    pause_var.integer = 1;
    assert(frame() && !bus.pause_applied); // An independent engine pause.
    bus.pause_request = 1;
    assert(frame() && bus.pause_applied);
    bus.pause_request = 0;
    assert(frame() && !bus.pause_applied && pause_var.integer);
    pause_var.integer = 0;
    bus.pause_request = 1;
    assert(frame() && bus.pause_applied);
    Cvar_Set("cl_paused", "0");
    Cvar_Set("cl_paused", "1");
    bus.pause_request = 0;
    assert(frame() && !bus.pause_applied && pause_var.integer);
    pause_var.integer = 0;

    bus.pause_request = 1;
    assert(frame() && bus.pause_applied);
    network = 1;
    assert(!frame() && !pause_var.integer && !bus.pause_applied);
    network = 0;
    svs.clients[0] = (client_t){CS_CONNECTED, {{NA_REMOTE}}};
    assert(!frame() && !pause_var.integer && !bus.pause_applied);
    svs.clients[0].state = CS_ACTIVE;
    assert(!frame() && !pause_var.integer && !bus.pause_applied);
    svs.clients[0] = local;
    assert(!frame() && !pause_var.integer && !bus.pause_applied);
    svs.clients[0] = bot;
    svs.clients[2].state = CS_CONNECTED;
    assert(!frame() && !pause_var.integer && !bus.pause_applied);
    svs.clients[2] = bot;
    assert(!frame() && !pause_var.integer && !bus.pause_applied);
    svs.clients[2] = local;
    assert(frame() && bus.pause_applied);
}
"""


DEMO_FRAME = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include "native_bus.h"
#include <assert.h>

enum { CA_ACTIVE = 1, LOCAL, REMOTE };
static struct { int state, serverAddress, demorecording, demoplaying; } clc;
static struct { struct { int valid; } snap; } cl;
// Keep the full production mapping off the stack. Only touch control fields.
static QRDesktopBus controls;
static QRBus *const bus = &controls.campaign.base;
static int network, commands, starts, stops, fail_start;
static int desktop_mode, close_on_start, continued, wait_frames, queued_quits, quits;

static int NET_IsLocalAddress(int address) { return address == LOCAL; }
static int Cvar_VariableIntegerValue(const char *key) {
    assert(!strcmp(key, "net_enabled"));
    return network;
}
static void Cmd_TokenizeString(const char *command) {
    assert(!strcmp(command, "record qrcapture"));
    ++commands;
}
static void CL_Record_f(void) {
    assert(!clc.demorecording && commands == starts + 1);
    ++starts;
    clc.demorecording = !fail_start;
    if (close_on_start) bus->shutdown = 1; // Arrives after the frame sampled shutdown.
}
static void CL_StopRecord_f(void) {
    assert(clc.demorecording);
    ++stops;
    clc.demorecording = 0;
}

// CLIENT FRAME

enum { EXEC_NOW };
static void Cbuf_AddText(const char *text) {
    assert(!strcmp(text, "quit\n"));
    ++queued_quits;
}
static void run_queue(void) {
    if (wait_frames) {
        --wait_frames;
        return;
    }
    quits += queued_quits;
    queued_quits = 0;
}
static void Cbuf_ExecuteText(int mode, const char *text) {
    assert(mode == EXEC_NOW && !strcmp(text, "quit"));
    assert(!clc.demorecording && (!starts || (stops == 1 && controls.record_state == 2)));
    ++quits;
}
static void client_frame(void) {
#define getenv(key) (desktop_mode && !strcmp(key, "QR_DESKTOP") ? "1" : NULL)
    // SHUTDOWN HOOK
#undef getenv
    ++continued;
}

static void reset(void) {
    qr_player = NULL;
    desktop_mode = wait_frames = 1;
    close_on_start = continued = queued_quits = quits = 0;
    controls.version = QR_DESKTOP_CONTROLS;
    controls.record_request = controls.record_state = controls.playback = 0;
    bus->epoch = 7;
    bus->connected = cl.snap.valid = 1;
    bus->shutdown = clc.demorecording = clc.demoplaying = 0;
    clc.state = CA_ACTIVE;
    clc.serverAddress = LOCAL;
    network = commands = starts = stops = fail_start = 0;
}
static void request(LONG epoch, int start, LONG expected) {
    controls.record_request = qr_record_code(epoch, start);
    assert(controls.record_request);
    QR_DemoFrame(&controls);
    assert(!controls.record_request && controls.record_state == expected);
}
static void rejected(void) {
    const int recording = clc.demorecording;
    request(7, 1, -1);
    assert(!commands && !starts && !stops && clc.demorecording == recording);
}

int main(void) {
    reset();
    request(6, 1, 0); // Stale epoch.
    request(7, 0, 0);
    assert(!commands && !starts && !stops);
    request(7, 1, 1);
    request(7, 1, 1); // Duplicate start.
    request(6, 0, 1);
    assert(clc.demorecording && commands == 1 && starts == 1 && !stops);
    request(7, 0, 2);
    request(7, 0, 2);
    request(7, 1, 2); // One recording per session.
    assert(!clc.demorecording && commands == 1 && starts == 1 && stops == 1);

    reset(); clc.serverAddress = REMOTE; rejected();
    reset(); network = 1; rejected();
    reset(); bus->connected = 0; rejected();
    reset(); bus->shutdown = 1; rejected();
    reset(); cl.snap.valid = 0; rejected();
    reset(); clc.state = 0; rejected();
    reset(); clc.demoplaying = 1; rejected();
    reset(); clc.demorecording = 1; rejected(); // Already busy outside this request.
    reset();
    fail_start = 1;
    request(7, 1, -1);
    assert(starts == 1 && !clc.demorecording && !stops);

    reset();
    request(7, 1, 1);
    bus->shutdown = 1;
    QR_DemoFrame(&controls);
    QR_DemoFrame(&controls);
    assert(controls.record_state == 2 && stops == 1 && !clc.demorecording);
    reset();
    request(7, 1, 1);
    clc.demorecording = 0; // Client disconnected and closed its own file.
    QR_DemoFrame(&controls);
    assert(controls.record_state == 2 && !stops);

    reset();
    controls.record_request = qr_record_code(7, 1);
    client_frame();
    assert(continued == 1 && clc.demorecording && !quits && !queued_quits);
    bus->shutdown = 1;
    client_frame();
    assert(continued == 1 && quits == 1 && !queued_quits && wait_frames == 1);
    assert(stops == 1 && controls.record_state == 2);

    reset();
    close_on_start = 1;
    controls.record_request = qr_record_code(7, 1);
    client_frame();
    assert(bus->shutdown && continued == 1 && !quits && !queued_quits);
    assert(stops == 1 && controls.record_state == 2 && !clc.demorecording);
    client_frame();
    assert(continued == 1 && quits == 1 && !queued_quits && stops == 1);

    reset();
    desktop_mode = 0;
    controls.playback = clc.demoplaying = 1;
    client_frame();
    assert(continued == 1 && !qr_player && controls.playback == 1 && !quits && !queued_quits);
    bus->shutdown = 1;
    client_frame();
    assert(continued == 1 && !quits && queued_quits == 1);
    run_queue(); // A pending wait defers the non-desktop command.
    assert(!quits && queued_quits == 1);
    run_queue();
    assert(quits == 1 && !queued_quits);

    reset();
    assert(QR_DemoMsec(15) == 15);
    controls.playback = 1;
    client_frame();
    assert(qr_player == &controls && continued == 1 && !quits && !queued_quits);
    assert(QR_DemoMsec(15) == 15);
    bus->epoch = bus->connected = cl.snap.valid = 0;
    clc.demoplaying = 1;
    QR_DemoFrame(&controls);
    assert(controls.playback == 1 && !bus->connected && !bus->epoch);
    cl.snap.valid = 1;
    QR_DemoFrame(&controls);
    assert(controls.playback == 2 && bus->connected && !bus->epoch);
    controls.demo_rate = 0;
    controls.demo_target = 437;
    assert(QR_DemoMsec(15) == 200 && controls.demo_ms == 0 && qr_demo_muted);
    assert(QR_DemoMsec(15) == 200 && controls.demo_ms == 200);
    assert(QR_DemoMsec(15) == 37 && controls.demo_ms == 400 && !bus->epoch);
    assert(QR_DemoMsec(15) == 0 && controls.demo_ms == 437 && qr_demo_muted && bus->epoch == 1);
    assert(QR_DemoMsec(90) == 0 && controls.demo_ms == 437);
    controls.demo_rate = 1;
    assert(QR_DemoMsec(15) == 3 && !qr_demo_muted);
    assert(QR_DemoMsec(13) == 4 && controls.demo_ms == 440);
    controls.demo_rate = 8;
    assert(QR_DemoMsec(15) == 30 && controls.demo_ms == 444);
    controls.demo_rate = 16;
    assert(QR_DemoMsec(250) == 800 && controls.demo_ms == 474);
    clc.demoplaying = 0; // Playback vanished without a normal EOF notification.
    QR_DemoFrame(&controls);
    assert(controls.playback == -1 && !commands && !starts && !stops);

    reset();
    controls.playback = 2;
    clc.demoplaying = bus->shutdown = 1;
    client_frame();
    assert(!continued && quits == 1 && !queued_quits && controls.playback == 2);
    assert(qr_player == &controls && !commands && !starts && !stops);
}
"""


class DesktopControlTests(unittest.TestCase):
    @unittest.skipUnless(os.environ.get("QUADRAY_LAB") and shutil.which("gcc"),
                         "Needs gcc and an external lab")
    def test_zoom_input(self):
        recipe = (build.HERE / "native.edits").read_text(encoding="utf-8")
        hunk = recipe.split("@@ client/cl_input.c 507 0\n")[1].split("\n@@", 1)[0]
        code = "\n".join(line.removeprefix("+") for line in hunk.splitlines())
        harness = r"""
#include <assert.h>
#include <string.h>
static int percent, desktop;
static struct { float cgameSensitivity; } cl;
static int Cvar_VariableIntegerValue(const char *key) {
    assert(!strcmp(key, "qr_zoomSensitivity"));
    return percent;
}
static const char *getenv(const char *key) {
    assert(!strcmp(key, "QR_DESKTOP"));
    return desktop ? "1" : NULL;
}
static void check(float vm, int value, float expected) {
    cl.cgameSensitivity = vm;
    percent = value;
    float mx = -15.0f * vm, my = 7.0f * vm;
    // SCALE
    assert(mx == -15.0f * vm * expected && my == 7.0f * vm * expected);
}
int main(void) {
    check(0.5f, 200, 1.0f);
    desktop = 1;
    check(1.0f, 200, 1.0f);
    check(0.5f, 0, 1.0f);
    check(0.5f, 9, 1.0f);
    check(0.5f, 301, 1.0f);
    check(0.5f, 100, 1.0f);
    check(0.5f, 10, 0.1f);
    check(0.25f, 75, 0.75f);
    check(0.375f, 300, 3.0f);
    check(1.0f, 75, 1.0f);
}
"""
        with tempfile.TemporaryDirectory(dir=build.external("QUADRAY_LAB"), prefix="zoom-") as temp:
            work = Path(temp)
            env = dict(os.environ, TEMP=temp, TMP=temp, TMPDIR=temp)
            (work / "zoom.c").write_text(harness.replace("// SCALE", code), encoding="ascii", newline="\n")
            subprocess.run(["gcc", "-std=c11", "-Wall", "-Wextra", "-Werror",
                            "zoom.c", "-o", "zoom.exe"], cwd=work, env=env, check=True, timeout=90)
            subprocess.run([work / "zoom.exe"], cwd=work, env=env, check=True, timeout=10)

    @unittest.skipUnless(os.name == "nt" and os.environ.get("QUADRAY_LAB") and shutil.which("gcc"),
                         "Needs Windows, gcc and an external lab")
    def test_client_demo_frame(self):
        source = (build.HERE / "native.edits").read_text(encoding="utf-8")
        start = source.index("+static void QR_DemoFrame(")
        lines = source[start:source.index("\n+}", start) + 3].splitlines()
        clock = source[source.index("+volatile LONG qr_demo_muted;"):source.index("+void QR_DemoEnd(")]
        frame = "\n".join(line.removeprefix("+") for line in clock.splitlines() + lines)
        hunk = source.split("@@ client/cl_main.c 3016 1\n", 1)[1].split("\n@@", 1)[0]
        hook = "\n".join(line.removeprefix("+") for line in hunk.splitlines())
        harness = DEMO_FRAME.replace("// CLIENT FRAME", frame).replace("// SHUTDOWN HOOK", hook)
        with tempfile.TemporaryDirectory(dir=build.external("QUADRAY_LAB"), prefix="demo-frame-") as temp:
            work = Path(temp)
            env = dict(os.environ, TEMP=temp, TMP=temp, TMPDIR=temp)
            (work / "frame.c").write_text(harness, encoding="ascii", newline="\n")
            subprocess.run(["gcc", "-std=c11", "-Wall", "-Wextra", "-Werror", "-I", build.HERE,
                            "frame.c", "-o", "frame.exe"], cwd=work, env=env, check=True, timeout=90)
            subprocess.run([work / "frame.exe"], cwd=work, env=env, check=True, timeout=10)

    @unittest.skipUnless(os.environ.get("QUADRAY_LAB") and shutil.which("gcc"),
                         "Needs gcc and an external lab")
    def test_engine_playback_selection(self):
        recipe = (build.HERE/"native.edits").read_text(encoding="utf-8")
        hunk = recipe.split("@@ sdl/sdl_snd.c 246 1\n")[1].split("\n@@", 1)[0]
        code = "\n".join(line.removeprefix("+") for line in hunk.splitlines())
        harness = r"""
#include <assert.h>
#include <string.h>
typedef struct { int sound_ready; char output[1025]; } QRDesktopBus;
static QRDesktopBus bus;
static int available = 1, desktop = 1, opened, unmapped, stopped, expect_default, result = 5;
#define SDL_INIT_AUDIO 8
#define SDL_AUDIO_ALLOW_ANY_CHANGE 15
#define qfalse 0
#define getenv(k) (desktop ? "1" : NULL)
#define qr_connect() (available ? &bus : NULL)
#define InterlockedExchange(p, v) (*(p) = (v))
#define UnmapViewOfFile(p) (unmapped++)
#define SDL_QuitSubSystem(k) (stopped++)
static int SDL_OpenAudioDevice(const char *target, int capture, int *spec, int *out, int flags) {
    assert(!capture && spec != out && flags == SDL_AUDIO_ALLOW_ANY_CHANGE);
    if (expect_default) assert(!target);
    else assert(target && !strcmp(target, "Test \xc3\xa9"));
    opened++;
    return result;
}

static int init(void) {
    int sdlPlaybackDevice, desired, obtained;
    // ROUTE
    return sdlPlaybackDevice;
}

int main(void) {
    strcpy(bus.output, "Test \xc3\xa9");
    assert(init() == 5 && opened == 1 && unmapped == 1 && bus.sound_ready == 1);
    result = 0;
    assert(init() == 0 && opened == 2 && unmapped == 2 && bus.sound_ready == -1);
    result = 5;
    expect_default = 1;
    bus.output[0] = 0;
    assert(init() == 5 && bus.sound_ready == 1 && unmapped == 3);
    memset(bus.output, 'x', sizeof(bus.output));
    assert(!init() && unmapped == 4 && stopped == 1);
    available = 0;
    assert(!init() && unmapped == 4 && stopped == 2 && opened == 3);
    desktop = 0;
    assert(init() == 5 && unmapped == 4 && opened == 4);
}
"""
        with tempfile.TemporaryDirectory(dir=build.external("QUADRAY_LAB"), prefix="output-") as tmp:
            work = Path(tmp)
            env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp)
            (work/"route.c").write_text(harness.replace("// ROUTE", code), encoding="ascii", newline="\n")
            subprocess.run(["gcc", "-std=c11", "-Wall", "-Wextra", "-Werror", "route.c", "-o", "route.exe"],
                           cwd=work, env=env, check=True, timeout=90)
            subprocess.run([work/"route.exe"], check=True, cwd=work, env=env, timeout=10)

    @unittest.skipUnless(os.environ.get("QUADRAY_LAB") and shutil.which("gcc"),
                         "Needs gcc and an external lab")
    def test_offline_server_pause(self):
        source = (build.HERE / "native.edits").read_text(encoding="utf-8")
        hunk = source.split("@@ server/sv_main.c 1140 1\n", 1)[1].split("\n@@", 1)[0]
        start = hunk.index("+    // Desktop v1.")
        lines = hunk[start:hunk.index("+    if (paused) {", start)].splitlines()
        decision = "\n".join(line.removeprefix("+") for line in lines)
        with tempfile.TemporaryDirectory(dir=build.external("QUADRAY_LAB"), prefix="pause-") as temp:
            work = Path(temp)
            env = dict(os.environ, TEMP=temp, TMP=temp, TMPDIR=temp)
            (work / "pause.c").write_text(PAUSE.replace("// DECISION", decision), encoding="ascii", newline="\n")
            subprocess.run(["gcc", "-std=c11", "-Wall", "-Wextra", "-Werror", "pause.c", "-o", "pause.exe"],
                           cwd=work, env=env, check=True, timeout=90)
            subprocess.run([work / "pause.exe"], cwd=work, env=env, check=True, timeout=10)
