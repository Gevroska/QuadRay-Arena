# SPDX-License-Identifier: GPL-2.0-or-later
"""Synthetic checks of the offline build and launch contracts."""
from pathlib import Path
import json
import os
import shutil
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
                            if target == "native":
                                self.assertIn("QR_Draw(numIndexes,indexes);return;", changes)
                                self.assertIn("staticvoidQR_Submit(void){QR_Geometry();}", changes)
                                self.assertIn("memcpy(out,geometry,h.geometry)", changes)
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
        integrity.publish_selector(*args, recipe=integrity.native_recipe("classic"))
        integrity.check_build(*args)
        manifest = session / "classic-native.json"
        current = json.loads(manifest.read_text(encoding="utf-8"))
        current["native"]["campaign.edits"] = "0" * 64
        manifest.write_text(json.dumps(current), encoding="utf-8")
        self.assertRaisesRegex(ValueError, "Rebuild", integrity.check_build, *args)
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
}
static void CL_StopRecord_f(void) {
    assert(clc.demorecording);
    ++stops;
    clc.demorecording = 0;
}

// CLIENT FRAME

static void reset(void) {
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
    assert(QR_DemoMsec(15) == 15);
    controls.playback = 1;
    qr_player = &controls;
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
}
"""


class DesktopControlTests(unittest.TestCase):
    @unittest.skipUnless(os.name == "nt" and os.environ.get("QUADRAY_LAB") and shutil.which("gcc"),
                         "Needs Windows, gcc and an external lab")
    def test_client_demo_frame(self):
        source = (build.HERE / "native.edits").read_text(encoding="utf-8")
        start = source.index("+static void QR_DemoFrame(")
        lines = source[start:source.index("\n+}", start) + 3].splitlines()
        clock = source[source.index("+volatile LONG qr_demo_muted;"):source.index("+void QR_DemoEnd(")]
        frame = "\n".join(line.removeprefix("+") for line in clock.splitlines() + lines)
        with tempfile.TemporaryDirectory(dir=build.external("QUADRAY_LAB"), prefix="demo-frame-") as temp:
            work = Path(temp)
            env = dict(os.environ, TEMP=temp, TMP=temp, TMPDIR=temp)
            (work / "frame.c").write_text(DEMO_FRAME.replace("// CLIENT FRAME", frame),
                                          encoding="ascii", newline="\n")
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
