# SPDX-License-Identifier: GPL-2.0-or-later
"""Synthetic checks of the standalone packaging boundary. No installed game required."""
import hashlib
import os
import shutil
import subprocess
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile


with patch.object(sys, "path", sys.path.copy()), patch.dict(sys.modules):
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "integration"))
    import desktop
    import build
    import beacon
    import glyphs
    import avatars


class DesktopTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.work = Path(temp.name).resolve()

    def test_release_project(self):
        desktop.project(self.work)
        files = {f.relative_to(self.work).as_posix() for f in self.work.rglob("*") if f.is_file()}
        pack = (desktop.HERE/"desktop_pack.gd").read_text(encoding="utf-8")
        for name in files:
            self.assertIn('"' + name + '"', pack)
        self.assertEqual(len(files), 42 + len(desktop.PATH_FILES))
        self.assertIn("hud_layout.gd", files)
        self.assertIn("lan.gd", files)
        self.assertTrue({"players.gd", "appearance.gd", "pose_mesh.gd", "pose_config.gd", "pose_view.gd", "slots.gd", "setup.gd", "commands.gd", "console.gd", "preferences.gd", "bindings.gd", "controls.gd", "display.gd", "video_session.gd", "video_platform.gd", "sound.gd", "content.gd", "video.gd", "dlss_model.gd", "dlss_page.gd", "calibration.gd", "arena_menu.gd", "preview.gd"}.issubset(files))
        self.assertFalse(any(name.endswith("_check.gd") for name in files))
        self.assertIn("player.tscn", files)
        self.assertIn("match.gd", files)
        self.assertNotIn("play.gd", files)
        self.assertNotIn("native.gd", files)
        self.assertTrue(set(desktop.PATH_FILES).issubset(files))
        self.assertTrue({"path_view.gd", "path_trace.glsl", "motion.glsl", "path_present.frag",
                         "path_temporal.glsl", "path_exposure.glsl", "world_atlas.gd"}.issubset(files))
        match = (self.work / "match.gd").read_text(encoding="utf-8")
        self.assertNotIn("QR_TRACE_WORLD", match)
        self.assertNotIn("world_probe", match)
        self.assertNotIn("QR_PATH_VIEW", match)
        self.assertIn('if selected == "path" and world_attached:', match)
        self.assertIn("candidate.desktop = true", match)
        self.assertIn("renderer.path_view.prepare(b, end)", match)
        self.assertIn("world_attached and tag == 0x51520403", match)
        project = (self.work/"project.godot").read_text(encoding="utf-8")
        # Only the normal launcher opts into fullscreen. Safe launch must
        # also work when initial fullscreen creation itself would fail.
        self.assertIn("window/size/mode=0", project)
        boot = (desktop.HERE/"desktop_boot.cpp").read_text(encoding="utf-8")
        self.assertIn('if (test == L"--safe-video") command += L"--windowed --resolution 960x540 ";', boot)
        self.assertIn('else command += L"--fullscreen ";', boot)
        prepare = boot.index("qr::prepare_local_cache(root);")
        self.assertLess(boot.index("for (int attempt ="), prepare)
        self.assertLess(prepare, boot.index("CreateProcessW("))
        self.assertIn('run/main_scene="res://player.tscn"', project)

    @unittest.skipUnless(os.name == "nt" and os.environ.get("QUADRAY_LAB") and shutil.which("g++"),
                         "Needs Windows, the pinned external SDL source tree and g++")
    def test_synthetic_stereo_output(self):
        lab = desktop.external("QUADRAY_LAB")
        sdk = lab/"ioq3"/"code"/"thirdparty"
        if not sdk.is_dir():
            self.skipTest("Missing external SDL source tree")
        library = sdk/"libs"/"win64"/"SDL2.dll"
        self.assertEqual(desktop.digest(library), desktop.SDL_HASH)
        with tempfile.TemporaryDirectory(dir=lab, prefix="audio-") as tmp:
            root = Path(tmp)
            runtime = root/"runtime"/"free"
            runtime.mkdir(parents=True)
            shutil.copyfile(library, runtime/"SDL2.dll")
            (root/"check.cpp").write_text(
                f'constexpr const char sound_hash[] = "{desktop.SDL_HASH}";\n' + r"""
#include "sound_session.hpp"
#include <cassert>
#include <thread>

int main() {
    auto pcm = qr::SoundOutput::samples(100);
    assert(pcm.size() == 67200);
    int peak = 0;
    for (int i = 0; i < 33600; ++i) {
        const int left = pcm[2*i], right = pcm[2*i+1];
        peak = std::max(peak, std::abs(left));
        if (i >= 12000) assert(!left);
        if (i < 16800 || i >= 28800) assert(!right);
        else assert(right == pcm[2*(i-16800)]);
    }
    assert(peak >= 2040 && peak <= 2048);
    auto &session = desktop::sound;
    const auto root = std::filesystem::current_path();
    const auto call = [&](const std::string &text) { return session.command(root, text); };
    auto devices = call("SOUND_LIST");
    assert(devices.find("DEVICES\n") == 0 && devices.size() > 73);
    auto id = devices.substr(8, 64);
    assert(call("SOUND_OUTPUT " + id) == "READY" && !session.selected.empty());
    assert(call("SOUND_OUTPUT bad") == "SOUND_DEVICE" && session.selected.empty());
    assert(call("SOUND_TEST 101 -") == "SOUND_INVALID");
    assert(call("SOUND_TEST 0 -") == "SOUND_INVALID");
    assert(call("SOUND_TEST 7 " + std::string(64, '0')) == "SOUND_DEVICE");
    assert(call("SOUND_TEST 50 " + id) == "PLAYING");
    assert(call("SOUND_POLL") == "PLAYING");
    assert(call("SOUND_STOP") == "IDLE" && call("SOUND_POLL") == "IDLE");
    assert(call("SOUND_TEST 18 -") == "PLAYING");
    std::string state;
    do {
        std::this_thread::sleep_for(std::chrono::milliseconds(15));
        state = call("SOUND_POLL");
    } while (state == "PLAYING");
    assert(state == "IDLE");
    session.finish();
    std::filesystem::rename(root/"runtime/free/SDL2.dll", root/"runtime/free/old.dll");
    assert(call("SOUND_LIST") == "SOUND_DEVICE");
    assert(call("SOUND_OUTPUT -") == "READY");
    session.finish();
}
""", encoding="ascii", newline="\n")
            subprocess.run(["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", "-static", "-O1",
                            "-DSDL_MAIN_HANDLED", "-DNOMINMAX", "-I", desktop.HERE,
                            "-I", sdk/"SDL2-2.32.8"/"include", "check.cpp", "-o", "check.exe",
                            "-lbcrypt", "-lz"], check=True, cwd=root, timeout=120)
            env = dict(os.environ, SDL_AUDIODRIVER="dummy", APPDATA=tmp, USERPROFILE=tmp,
                       LOCALAPPDATA=tmp, TMP=tmp, TEMP=tmp)
            env.pop("SDL_AUDIO_DEVICE_NAME", None)
            subprocess.run([root/"check.exe"], check=True, cwd=root, env=env, timeout=15)

    def test_free_only(self):
        desktop.project(self.work, free_only=True)
        project = (self.work/"project.godot").read_text(encoding="utf-8")
        self.assertIn("free_only=true", project)

    @unittest.skipUnless(os.environ.get("QUADRAY_GODOT") and os.environ.get("QUADRAY_LAB"),
                         "Needs the external Godot editor and lab")
    def test_desktop_menus_and_saves(self):
        lab = desktop.external("QUADRAY_LAB")
        with tempfile.TemporaryDirectory(dir=lab, prefix="slots-") as tmp:
            work = Path(tmp)
            desktop.project(work)
            (work / "saves").mkdir()
            env = dict(os.environ, APPDATA=tmp, LOCALAPPDATA=tmp, USERPROFILE=tmp, HOME=tmp,
                       TEMP=tmp, TMP=tmp, TMPDIR=tmp, XDG_DATA_HOME=tmp, XDG_CACHE_HOME=tmp,
                       QR_SLOT_TEST=str(work / "saves"))
            for name, data in avatars.resources().items():
                (work / Path(name).name).write_bytes(data)
            for check in ("hud_layout", "lan", "players", "appearance", "pose_mesh", "pose_config", "pose_view", "slots", "campaign", "ui", "skirmish", "rotation", "setup", "commands", "console", "bindings", "controls", "calibration", "preview", "display", "video", "dlss_model", "dlss_page", "sound", "content"):
                script = check + "_check.gd"
                shutil.copyfile(desktop.HERE / script, work / script)
                result = subprocess.run([env["QUADRAY_GODOT"], "--headless", "--disable-crash-handler",
                                         "--path", ".", "--script", script, "--log-file", check + ".log"],
                                        cwd=work, env=env, capture_output=True, timeout=30)
                log = (work / (check + ".log")).read_text(encoding="utf-8")
                self.assertEqual(result.returncode, 0, check)
                self.assertTrue("ERROR:" not in log and "QR_" + check.upper() + "_OK" in log, check)

    @unittest.skipUnless(os.environ.get("QUADRAY_GODOT") and os.environ.get("QUADRAY_LAB"),
                         "Needs the external Godot editor and lab")
    def test_campaign_final_replay(self):
        lab = desktop.external("QUADRAY_LAB")
        with tempfile.TemporaryDirectory(dir=lab, prefix="final-") as tmp:
            work = Path(tmp)
            desktop.project(work)
            (work / "saves").mkdir()
            (work / "final.gd").write_text("""# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# The normal desktop owns all menu wiring and persistence. Replace only the
# native boundary. No game, renderer or real player bank participates.
class Career extends "res://profile.gd":
    var fail_next := false

    func _write_new(file_name: String, text: String) -> Error:
        if fail_next:
            fail_next = false
            return ERR_FILE_CANT_WRITE
        return super._write_new(file_name, text)

class Host extends "res://desktop.gd":
    var bank := Career.new()
    var launches: Array[String] = []
    var outcome := ""
    var catalog := []

    func initialize_storage() -> String:
        set_process(false)
        loaded = true
        profile = bank
        for index in 26:
            catalog.append({"index": index, "title": "Arena %d" % index, "map": "fixture%d" % index,
                    "opponents": ["Opponent"], "fraglimit": 2, "timelimit": 0})
        return "READY"

    func arena_texture(_index: int, _roster: bool) -> Texture2D:
        return null

    func control(request: String) -> String:
        if request in ["WINDOW", "CLEAR_CATALOG", "PLAYER Pilot"] or request.begins_with("SETUP "):
            return "READY"
        if request == "CATALOG ": return "CHECKING"
        if request == "CATALOG_STATUS": return "CATALOG " + JSON.stringify(catalog)
        if request == "CATALOG_KEY": return "a".repeat(64)
        if request == "PATH 0" or request.begins_with("STAGE "):
            launches.append(request)
            return "READY" if request == "PATH 0" else "CHECKING"
        if request == "RESULT":
            var reply := outcome
            outcome = ""
            return reply
        if request == "STOP": return "IDLE"
        push_error("Unexpected host request")
        return "UNEXPECTED"

    func finish(arena: int, level: int, rank: int) -> bool:
        if (not connecting or active or campaign.visible
                or launches != ["PATH 0", "STAGE %d %d" % [arena, level]]):
            return false
        launches.clear()
        var score := 3 - rank
        var board := [{"slot": 0, "place": rank, "score": score, "player": true},
                      {"slot": 1, "place": 3 - rank, "score": rank, "player": false}]
        if rank == 2: board.reverse()
        outcome = "RESULT " + JSON.stringify({"index": arena, "skill": level, "rank": rank,
                "score": score, "awards": [0,0,0,0,score,0], "board": board})
        ready_for_play = true
        return result_pending() and campaign.visible and not connecting and outcome.is_empty()

func _initialize() -> void:
    _run.call_deferred()

func _key(code: Key) -> void:
    for down in [true, false]:
        var event := InputEventKey.new()
        event.keycode = code
        event.pressed = down
        root.push_input(event, true)

func _run() -> void:
    var folder := OS.get_environment("QUADRAY_STATE")
    var seed := preload("res://profile.gd").new()
    if (preload("res://slots.gd").choose(folder, "classic", 3, "Pilot", "faithful") != OK
            or seed.open_profile(folder, "classic", 3, "a".repeat(64)) != OK):
        quit(2)
        return
    for arena in 24:
        if seed.record(arena, 4, 1, seed.EMPTY) != OK:
            quit(3)
            return
    # Recreate the desktop at each launch to require disk-backed selection.
    for visit in 4:
        var host := Host.new()
        root.add_child(host)
        await process_frame
        if host.testing or host.menu._focus != "play" or host.player_slots.classic != 3:
            quit(4)
            return
        _key(KEY_TAB)
        _key(KEY_ENTER)
        if not host.reading_catalog:
            quit(5)
            return
        host.poll_catalog()
        var panel := host.campaign
        if (not panel.visible or panel._focus != "play" or not host.launches.is_empty()
                or panel._stage != (24 if visit == 0 else 25) or panel._skill != (5 if visit >= 2 else 4)
                or host.profile.is_complete() != (visit > 0) or host.profile.recovered):
            quit(6)
            return
        if visit == 0:
            _key(KEY_ENTER)
            if (not host.finish(24, 4, 1) or panel._focus != "next" or panel._unlock_notice() != "Final unlocked"):
                quit(7)
                return
            _key(KEY_ENTER)
            if panel._stage != 25 or not host.launches.is_empty():
                quit(8)
                return
            _key(KEY_ENTER)
            if not host.finish(25, 4, 2) or panel._focus != "play" or host.profile.is_complete():
                quit(9)
                return
            _key(KEY_ENTER)
            host.bank.fail_next = true
            if (not host.finish(25, 4, 1) or panel._actions != ["retry"] or not host.saving
                    or not panel._save_notice().is_empty()
                    or host.profile.is_complete() or host.profile.medal_totals()[4] != 3):
                quit(10)
                return
            _key(KEY_ENTER)
            if (host.saving or panel._save_notice() != "Campaign complete"
                    or not host.profile.is_complete() or host.profile.medal_totals()[4] != 5
                    or panel._focus != "back" or "next" in panel._actions or not panel._unlock_notice().is_empty()):
                quit(11)
                return
            _key(KEY_ENTER)
            if not panel._result.is_empty() or panel._stage != 25 or panel._skill != 4:
                quit(12)
                return
        elif visit == 1:
            # From Play, move up to difficulty four, then right to five.
            _key(KEY_UP)
            _key(KEY_RIGHT)
            _key(KEY_ENTER)
            if panel._skill != 5 or host.profile.best_rank(25, 5) != 0 or not host.launches.is_empty():
                quit(13)
                return
            _key(KEY_TAB)
            _key(KEY_ENTER)
            if (not host.finish(25, 5, 2) or panel._focus != "play" or "next" in panel._actions
                    or panel._save_notice() != "Progress saved"):
                quit(14)
                return
            _key(KEY_ESCAPE)
        elif visit == 2:
            if (host.profile.best_rank(25, 4) != 1 or host.profile.best_rank(25, 5) != 2
                    or host.profile.medal_totals()[4] != 6):
                quit(15)
                return
            # A win on another skill improves its own rank without completing the career again.
            _key(KEY_ENTER)
            if (not host.finish(25, 5, 1) or panel._focus != "back" or "next" in panel._actions
                    or panel._save_notice() != "Progress saved" or not panel._unlock_notice().is_empty()):
                quit(17)
                return
            _key(KEY_ENTER)
        elif (host.profile.best_rank(25, 4) != 1 or host.profile.best_rank(25, 5) != 1
                or host.profile.best_awards(25, 4)[4] != 2 or host.profile.best_awards(25, 5)[4] != 2
                or host.profile.medal_totals()[4] != 8):
            quit(18)
            return
        _key(KEY_ESCAPE)
        if panel.visible or not host.menu.visible or host.connecting or not host.launches.is_empty():
            quit(16)
            return
        host.free()
    print("QR_FINAL_OK")
    quit(0)
""", encoding="ascii", newline="\n")
            env = dict(os.environ, APPDATA=tmp, LOCALAPPDATA=tmp, USERPROFILE=tmp, HOME=tmp,
                       TEMP=tmp, TMP=tmp, TMPDIR=tmp, XDG_DATA_HOME=tmp, XDG_CACHE_HOME=tmp,
                       QUADRAY_STATE=str(work / "saves"))
            # A user argument skips hardware setup and installation discovery.
            result = subprocess.run([env["QUADRAY_GODOT"], "--headless", "--disable-crash-handler",
                                     "--path", ".", "--script", "final.gd", "--log-file", "test.log",
                                     "--", "--synthetic-final"], cwd=work, env=env, capture_output=True, timeout=60)
            log = (work / "test.log").read_text(encoding="utf-8")
            self.assertEqual(result.returncode, 0, "campaign final replay")
            self.assertTrue("ERROR:" not in log and "QR_FINAL_OK" in log, "campaign final replay")

    @unittest.skipUnless(os.environ.get("QUADRAY_GODOT") and os.environ.get("QUADRAY_LAB"),
                         "Needs the external Godot editor and lab")
    def test_completed_campaign_transitions(self):
        lab = desktop.external("QUADRAY_LAB")
        with tempfile.TemporaryDirectory(dir=lab, prefix="transitions-") as tmp:
            work = Path(tmp)
            desktop.project(work)
            (work / "transitions.gd").write_text("""# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

class TrainingPlayer:
    extends "res://match.gd"
    var packets := []
    var captured := false
    func capture() -> void:
        captured = true
    func emit_packet(kind: int, a: int, b: int) -> void:
        packets.append([kind, a, b])

class TestWindow:
    extends RefCounted
    var actual := preload("res://display.gd").DEFAULTS.duplicate()

    func screens() -> Array:
        return [{"size": Vector2i(1920,1080), "usable": Vector2i(1920,1040), "primary": true, "hz": 120}]

    func apply(values: Dictionary) -> bool:
        actual = values.duplicate()
        return true

    func matches(values: Dictionary) -> bool:
        return actual == values

class Host:
    extends "res://desktop.gd"
    var cleared := 0
    var last_setup := ""
    var look_request := ""
    var output_key := ""
    var available := true
    var stop_count := 0
    var life := "ALIVE"
    var finalized := 0
    var simulated_close := false
    var checks := 0
    var adopting := 0
    var stop_busy := false
    var stop_status := "IDLE"
    var restart_log: Array[String] = []
    var checked_mode := 0
    var catalog_key := "b".repeat(64)
    var retry_records: Array = []
    var retry_requests: Array[String] = []

    func prepare_player() -> bool:
        if not retry_records.is_empty(): return true
        return super.prepare_player()
    var reply := ""
    var hold := false
    var safe_storage := true
    var side_state := "SIDE 7 3 1"
    var side_command := ""
    var allow_side := false
    var order_state := ""
    var order_command := ""
    var lineup_report := ""
    var bot_command := ""

    func _ready() -> void:
        set_process(false)
        add_child(menu)
        attach_content()
        add_child(setup)
        setup.hide()
        add_child(controls)
        controls.hide()
        setup.back.connect(home)
        setup.apply.connect(apply_setup)
        attach_calibration()
        attach_console()
        attach_video()
        attach_sound()
        setup.controls_requested.connect(show_controls)
        controls.apply.connect(apply_controls)
        controls.back.connect(return_to_setup)
        menu.match_controls_requested.connect(show_match_controls)
        menu.side_requested.connect(request_side)
        menu.order_requested.connect(request_order)
        menu.bot_add_requested.connect(request_bot_add)
        menu.bot_drop_requested.connect(request_bot_drop)
        add_child(players)
        players.hide()
        attach_appearance()
        add_child(skirmish)
        skirmish.hide()
        attach_peer()
        add_child(campaign)
        campaign.reset_requested.connect(reset_campaign)
        stage = 0
        ready_for_play = true
        connecting = true

    func initialize_storage() -> String:
        return "READY"

    func control(request: String) -> String:
        if request.begins_with("CONTENT "):
            checks += 1
            checked_mode = int(request.substr(8, 1))
            return "CHECKING"
        if request == "PAUSE_STATUS": return "PAUSED 100" if hold else "RUNNING 100"
        if request == "LINEUP_STATUS 7": return lineup_report
        if request.begins_with("BOT_"):
            bot_command = request
            return "QUEUED" if allow_side else "BUSY"
        if request == "ORDER_STATUS 7": return order_state
        if request.begins_with("ORDER "):
            order_command = request
            return "QUEUED" if allow_side else "BUSY"
        if request == "SIDE_STATUS 7": return side_state
        if request.begins_with("SIDE "):
            side_command = request
            return "QUEUED" if allow_side else "BUSY"
        if request == "MATCH_STORAGE 7 " + state:
            if not hold: return "BUSY"
            return "READY" if safe_storage else "ROOT_UNSAFE"
        if request == "SERVER_INFO": return reply
        if request == "APPEARANCES": return "CHECKING"
        if request == "APPEARANCE_STATUS": return reply
        if request == "CLEAR_APPEARANCES": return "READY"
        if request == "LOOK ranger/green" and selected == "classic":
            look_request = request
            return "READY"
        if request == "CONTENT_STATUS":
            return reply if reply != "" else "VERIFIED %d" % checked_mode
        if request == "CONTENT_DISCARD": return "READY"
        if request == "CONTENT_USE %d" % checked_mode:
            adopting += 1
            return "READY"
        if request == "STOP" and stop_busy: return "STOPPING"
        if request == "SOUND_LIST":
            return "DEVICES" + (String.chr(10) + "b".repeat(64) + " Test speaker" if available else "")
        if request == "SOUND_STOP":
            stop_count += 1
            return "IDLE"
        if request.begins_with("SOUND_OUTPUT "):
            output_key = request.substr(13)
            return "READY" if output_key == "-" or (available and output_key == "b".repeat(64)) else "SOUND_DEVICE"
        if request.begins_with("SETUP "): last_setup = request
        if request == "SETUP 30 0 90 225 1 1 0 1 24 0 1 0 9": return "READY"
        if request == "PLAYER Test Pilot" and selected == "classic": return "READY"
        if request == "PLAYER Pilot Two" and selected == "live": return "READY"
        if request == "SETUP 30 0 90 225 1 1 0 1 24 0 1 0 18": return "READY"
        if request == "SETUP 31 1 90 225 1 1 0 1 24 0 1 0 18": return "READY"
        if request == "SETUP 16 1 103 225 1 1 0 1 24 0 1 0 45" and selected == "classic": return "READY"
        if request == "CATALOG_KEY": return catalog_key
        if not retry_records.is_empty():
            if request == "CATALOG_STATUS": return "CATALOG " + JSON.stringify(retry_records)
            if request.begins_with("CATALOG ") or request.begins_with("START "):
                retry_requests.append(request)
                return "CHECKING"
        if request == "SETUP 16 1 103 225 1 1 0 1 24 0 1 0 45 2 10 0 1 1 1 1 1 3 1 0 1 1 7 3": return "READY"
        if request == "SETUP 16 1 103 225 1 1 0 1 24 0 1 0 45 3 10 0 1 1 1 1 1 3 1 0 1 1 7 3 75" and selected == "classic": return "READY"
        if request == "TRAINING_LIFE": return life
        if request == "STOP":
            var status := stop_status
            stop_status = "IDLE"
            return status
        if request.begins_with("PATH ") or request.begins_with("STAGE "):
            restart_log.append(request)
            return "READY" if request.begins_with("PATH ") else "CHECKING"
        if request == "CLEAR_CATALOG":
            cleared += 1
            return "READY"
        if request == "STATUS": return "ENGINE_EXIT"
        if request == "FINALIZE":
            finalized += 1
            return 'RESULT {"index":0,"skill":1,"rank":2,"score":1,"awards":[0,0,0,0,1,0],"board":[{"slot":0,"place":1,"score":3,"player":false},{"slot":1,"place":2,"score":1,"player":true}]}'
        return "UNEXPECTED"

    func shutdown() -> void:
        if not ready_for_play:
            simulated_close = true
        else:
            super.shutdown()

class PeerHost:
    extends Host
    var starts := 0
    var polls := 0
    var stops := 0

    func control(request: String) -> String:
        if request == "CLEAR_CATALOG": return "READY"
        if request == "LAN_PEER 2 0 0 host 127.0.0.1 127.0.0.2 27980":
            starts += 1
            polls = 0
            return "CHECKING"
        if request == "LAN_STATUS_TIMED":
            polls += 1
            return "LAN_WAIT" if polls == 1 else reply
        if request == "STOP":
            stops += 1
            return "STOPPING" if stops == 1 else "IDLE"
        push_error("Unexpected direct LAN request")
        return "UNEXPECTED"

    func check_direct() -> int:
        loaded = true
        connecting = false
        ready_for_play = false
        selected = "free"
        home()
        for attempt in [1, 2, 3]:
            # Retry in place after success, then reopen after cancellation.
            if attempt != 2:
                menu._activate("direct")
                if (not lan.visible or menu.visible or not lan._lines.is_empty()
                        or lan._values != {"local": "", "peer": "", "port": "27980"}): return 181
                lan._values.local = "127.0.0.1"
                lan._values.peer = "127.0.0.2"
            reply = "LAN_MATCH 42" if attempt != 3 else "LAN_MATCH"
            lan._activate("check")
            if (starts != attempt or polls != 0 or not peer_busy or peer_waiting or not lan._busy
                    or "42 ms" in " ".join(lan._lines)): return 182
            _process(0.0)
            if polls != 1 or not peer_busy or not peer_waiting or not lan._busy: return 183
            if attempt == 2:
                lan._activate("back")
                if (not retiring or stops != 1 or peer_busy or peer_waiting or not peer_query.is_empty()
                        or lan.visible or not lan._values.is_empty() or not lan._lines.is_empty()): return 184
                _process(0.0)
                if peer_available() or polls != 1: return 185
                # Allow release_match to resume its STOP loop in either signal handler order.
                for frame in 2:
                    if not retiring: break
                    await get_tree().process_frame
                if retiring or stops != 2 or not peer_available() or not menu.visible: return 186
                continue
            _process(0.0)
            var ping := "42 ms" if attempt == 1 else "unavailable"
            if (polls != 2 or peer_busy or peer_waiting or lan._busy or not lan.visible
                    or active or connecting or ready_for_play or lan._lines != [
                    "Build, gameplay modules, arena and game type match.",
                    "Compatibility check ping was %s. No match has started." % ping]): return 187
        lan._activate("back")
        if stops != 2 or not menu.visible or not lan._values.is_empty() or not lan._lines.is_empty(): return 188
        return 0

class DemoHost:
    extends Host
    const ID := "20260101123456-0123456789abcdef"
    var calls: Array[String] = []
    var answers := {
        "PAUSE 1": "READY", "PAUSE 0": "READY", "PAUSE_STATUS": "PAUSED 100",
        "SERVER_INFO": "SERVER_UNAVAILABLE", "RECORD_STATUS 7": "READY",
        "RECORD_START 7": "QUEUED", "RECORD_STOP 7": "QUEUED", "STOP": "DEMO_WRITE",
        "CLEAR_CATALOG": "READY", "DEMO_LIST_STATUS": "DEMOS " + ID,
        "PLAYER Player": "READY", "PATH 0": "READY", "PLAY_DEMO 1 " + ID: "CHECKING", "ACCEPT": "READY",
        "DEMO_TIME": "TIME 2300", "DEMO_RATE 0": "READY", "DEMO_RATE 4": "READY", "DEMO_RATE 8": "READY",
    }

    func _ready() -> void:
        super._ready()
        menu.demos_requested.connect(browse_demos)
        menu.demo_requested.connect(play_demo)
        menu.demo_back.connect(home)
        menu.record_requested.connect(request_record)
        menu.cancel_loading.connect(cancel_loading)
        answers[Preferences.request(Preferences.DEFAULTS)] = "READY"
        loaded = true
        home()

    # Reject any campaign, content adoption or other unexpected host command.
    func control(request: String) -> String:
        calls.append(request)
        if not answers.has(request): push_error("Unexpected demo request")
        return answers.get(request, "UNEXPECTED")

    func check_demos(folder: String, sample: TrainingPlayer) -> int:
        state = folder
        save_folder = folder
        if DirAccess.make_dir_absolute(folder) != OK: return 160
        active = sample
        epoch = 7
        sample.camera_epoch = epoch
        sample.suspended = true
        open_menu()
        sample.camera_epoch = 8
        menu._activate("record")
        if "RECORD_START 7" in calls or not sample.suspended: return 161
        sample.camera_epoch = epoch
        menu._activate("record")
        if calls.count("RECORD_START 7") != 1 or sample.suspended or not sample.captured or menu.visible:
            return 162
        answers["RECORD_STATUS 7"] = "RECORDING"
        sample.suspended = true
        open_menu()
        menu._activate("record")
        if calls.count("RECORD_STOP 7") != 1 or menu._record_status != "SAVING" or not sample.suspended:
            return 163
        answers["RECORD_STATUS 7"] = "FAILED"
        update_sides(true)
        if menu._record_status != "FAILED" or "record" in menu._actions: return 164
        # The stand-in owns no renderer callbacks. Detach it before teardown.
        active = null
        leave()
        if menu._code != "DEMO_WRITE" or menu._actions != ["back"] or calls.count("STOP") != 1:
            return 202
        menu._activate("back")
        answers["STOP"] = "IDLE"
        var lists := {"free": "DEMO_LIST 2", "live": "DEMO_LIST 3", "classic": "DEMO_LIST 1"}
        for mode in ["free", "live", "classic"]:
            menu._activate(mode)
            answers[lists[mode]] = "CHECKING"
            menu._activate("demos")
            if not listing_demos or selected != mode or calls.back() != lists[mode]: return 165
            if mode == "live":
                menu._activate("cancel")
                if listing_demos or "demos" not in menu._actions or calls.count("STOP") != 2: return 174
                continue
            _process(0.0)
            if not menu.is_browsing_demos() or ("could not be saved" in " ".join(menu._lines)) != (mode == "classic"):
                return 166
            if mode == "free": menu._activate("back")
        menu.demo_requested.emit("20260101123456-fedcba9876543210")
        if playing_demo or connecting: return 167
        menu._activate("play_demo")
        if not playing_demo or not connecting: return 168
        menu._activate("cancel")
        if playing_demo or connecting or not menu.is_browsing_demos() or calls.back() != "STOP": return 169
        menu._activate("play_demo")
        answers["STATUS"] = "DEMO_VERSION"
        _process(0.0)
        if not menu.is_browsing_demos() or "compatible" not in " ".join(menu._lines): return 170
        menu._activate("play_demo")
        active = sample
        sample.frames = 1
        sample.camera_epoch = 0
        demo_target = 2300
        answers["STATUS"] = "CONNECTING"
        _process(0.0)
        if demo_progress != 2300 or ready_for_play: return 179
        answers["STATUS"] = "ACTIVE 7 0 0 0 0 0 0 0 0 0"
        sample.frames += 1
        _process(0.0)
        if ready_for_play or "ACCEPT" in calls: return 180
        sample.camera_epoch = 7
        sample.frames += 1
        _process(0.0)
        if not ready_for_play or sample.suspended or menu.visible or calls.count("ACCEPT") != 1: return 171
        var first_control := calls.size()
        var key := InputEventKey.new()
        key.pressed = true
        for code in [KEY_SPACE, KEY_SPACE, KEY_UP, KEY_DOWN]:
            key.keycode = code
            key.physical_keycode = code
            key.echo = false
            if not demo_input(key): return 175
            key.echo = true
            demo_input(key)
        key.keycode = KEY_TAB
        key.physical_keycode = KEY_TAB
        key.echo = false
        if demo_pinned or not demo_input(key) or not demo_pinned: return 176
        if not demo_input(key) or demo_pinned: return 177
        _process(0.0)
        var rates: Array[String] = []
        for request in calls.slice(first_control):
            if request.begins_with("DEMO_RATE "): rates.append(request)
        if "DEMO_TIME" not in calls or rates != ["DEMO_RATE 0", "DEMO_RATE 4", "DEMO_RATE 8", "DEMO_RATE 4"]:
            return 178
        active = null
        answers["STATUS"] = "DEMO_END"
        _process(0.0)
        if (playing_demo or connecting or ready_for_play or not menu.is_browsing_demos()
                or menu._lines != ["Playback complete."] or calls.count("STOP") != 5
                or not DirAccess.get_files_at(folder).is_empty()): return 172
        menu._activate("back")
        if not demo_ids.is_empty() or "demos" not in menu._actions: return 173
        return 0

func _initialize() -> void:
    run.call_deferred()

# Send both clicks through the viewport. The frontmost page changes on
# the first release, with another action under the same screen position.
func double_click(page: Control, at: Vector2) -> void:
    var point: Vector2 = page._origin() + at * page._zoom()
    for double in [false, true]:
        for down in [true, false]:
            var click := InputEventMouseButton.new()
            click.position = point
            click.global_position = point
            click.button_index = MOUSE_BUTTON_LEFT
            click.button_mask = MOUSE_BUTTON_MASK_LEFT if down else 0
            click.pressed = down
            click.double_click = double and down
            root.push_input(click, true)

func command_line(input: String) -> void:
    for position in range(input.length() + 1):
        var key := InputEventKey.new()
        if position == input.length():
            key.keycode = KEY_ENTER
        else:
            key.unicode = input.unicode_at(position)
            key.keycode = input.to_upper().unicode_at(position) as Key
        key.pressed = true
        root.push_input(key, true)
        key.pressed = false
        root.push_input(key, true)

func run() -> void:
    var folder := ProjectSettings.globalize_path("res://").trim_suffix("/")
    var peer := PeerHost.new()
    root.add_child(peer)
    var peer_failure := await peer.check_direct()
    peer.free()
    if peer_failure:
        quit(peer_failure)
        return
    var demos := DemoHost.new()
    root.add_child(demos)
    var sample := TrainingPlayer.new()
    sample.traced_frames = 100
    sample.peak_fallback = 100
    if sample.trace_verified():
        quit(223)
        return
    sample.peak_fallback = 1
    sample.fallback_frames = 99
    if sample.trace_verified():
        quit(225)
        return
    sample.fallback_frames = 1
    if not sample.trace_verified():
        quit(224)
        return
    var failure := demos.check_demos(folder.path_join("demo-state"), sample)
    sample.free()
    demos.free()
    if failure:
        quit(failure)
        return
    for mode in ["classic", "free"]:
        var clean := folder.path_join("clean-" + mode)
        if DirAccess.make_dir_absolute(clean) != OK:
            quit(31)
            return
        var first := Host.new()
        root.add_child(first)
        first.connecting = false
        first.ready_for_play = false
        first.stage = -1
        first.campaign.hide()
        first.state = clean
        first.save_folder = clean
        if mode == "free":
            first.supported = ["free"]
            first.selected = "free"
            first.menu.free_only = true
        first.epoch = 3
        var quick := "SERVER 1 3 quick deck 0 3 0 0 4 0 0 0"
        if first.server_rows(quick) != ["Launch rules\\tFree for all", "Arena\\tdeck",
                "Frag limit\\t3", "Time limit\\tNone", "Slots\\t4"]:
            quit(75)
            return
        first.stage = 1
        first.skill = 4
        var single := "SERVER 1 3 campaign deck 2 20 15 0 8 5 4 0"
        if first.server_rows(single) != ["Game type\\tCampaign", "Arena\\tdeck", "Frag limit\\t20",
                "Time limit\\t15 min", "Opponents\\t5", "Skill\\tHardcore"]:
            quit(76)
            return
        for bad in [quick, "SERVER_UNAVAILABLE", single + " ", single.replace("1 3", "1 4"),
                single.replace("deck", "../deck"), single.replace("deck", "a".repeat(49)),
                single.replace("20", "-1"), single.replace("20", "0002"), single.replace("20", "10000"),
                single.replace("5 4 0", "5 2 0"), single.replace("8 5", "5 5")]:
            if not first.server_rows(bad).is_empty():
                quit(77)
                return
        first.stage = -1
        first.selecting_roster = true
        var teams := "SERVER 1 3 skirmish yard-b 4 0 5 3 8 5 0 1"
        if first.server_rows(teams) != ["Game type\\tCapture the flag", "Arena\\tyard-b",
                "Capture limit\\t3", "Time limit\\t5 min", "Bots\\t5", "Slots\\t8", "Friendly fire\\tOn"]:
            quit(78)
            return
        for bad in [teams.replace("8 5", "64 5"), teams.replace("5 3 8", "5 100 8"),
                teams.replace("5 3 8", "0 0 8"), teams.replace("5 3 8", "1000 3 8"),
                teams.replace("yard-b", "yard--b")]:
            if not first.server_rows(bad).is_empty():
                quit(79)
                return
        for confirmation in [false, true]:
            if confirmation: first.menu.show_confirmation("leave")
            else: first.menu.show_pause()
            first.panel_epoch = 0
            first.epoch = 3
            first.reply = teams
            first.update_server_panel(3)
            if not first.panel_valid or first.menu._match_rows.size() != 7:
                quit(80)
                return
            first.update_server_panel(0)
            if first.panel_valid or not first.menu._match_rows.is_empty():
                quit(81)
                return
            first.epoch = 4
            first.reply = teams.replace("1 3", "1 4").replace("yard-b", "yard-c")
            first.update_server_panel(4)
            if not first.panel_valid or first.menu._match_rows[1][1] != "yard-c":
                quit(82)
                return
            first.epoch = 5
            first.update_server_panel(5)
            if first.panel_valid or not first.menu._match_rows.is_empty():
                quit(83)
                return
            first.clear_pause()
        first.reply = ""
        first.selecting_roster = false
        first.epoch = 0
        first.skill = 1
        first.open_startup(PackedStringArray(["--menu-test"]))
        if first.calibration.visible or not first.menu.visible:
            quit(32)
            return
        first.open_startup(PackedStringArray())
        if not first.content.visible or first.menu.visible or first.calibration.visible or first.checks != 0:
            quit(57)
            return
        first.content._activate("check")
        first.content._activate("cancel")
        first.stop_busy = true
        first.poll_content()
        if not first.stopping_content or first.content._phase != "stopping":
            quit(58)
            return
        first.stop_busy = false
        first.poll_content()
        if first.checking_content or first.content._phase != "choose" or first.adopting != 0:
            quit(59)
            return
        first.content._activate("check")
        first.deadline = 0
        first.poll_content()
        if first.content._phase != "error" or first.adopting != 0:
            quit(60)
            return
        first.reply = "VERIFIED 3"
        first.content._activate("check")
        first.poll_content()
        if first.content._phase != "error" or first.adopting != 0:
            quit(61)
            return
        first.reply = ""
        first.content._activate("check")
        first.poll_content()
        if first.content._phase != "verified" or first.adopting != 0:
            quit(62)
            return
        first.content._activate("proceed")
        if first.adopting != 1 or first.content.visible or not first.welcoming or not first.calibration.visible or first.menu.visible or first.setup.visible or first.selected != mode:
            quit(33)
            return
        first.calibration.back.emit()
        if first.calibration.visible or first.welcoming or not first.menu.visible or not DirAccess.get_files_at(clean).is_empty():
            quit(34)
            return
        first.open_startup(PackedStringArray())
        first.content._activate("check")
        first.poll_content()
        first.content._activate("proceed")
        await process_frame
        first.calibration._activate("faster")
        first.calibration._activate("invert")
        double_click(first.calibration, Vector2(820, 443))
        if first.setup.visible or not first.sound.visible or first.sound.draft() != {"master": 100, "device": ""}:
            quit(47)
            return
        var first_screen := TestWindow.new()
        first.display_session.platform = first_screen
        first.display_session.open(clean, false, Time.get_ticks_msec())
        var pending := first.setup.calibration_draft().duplicate()
        if pending.sensitivity != 31 or pending.invert != 1:
            quit(119)
            return
        double_click(first.sound, Vector2(660, 443))
        if (first.audio_welcome or first.sound.visible or not first.video.visible
                or not first.video_welcome or first.setup.visible or first.video.is_confirming()):
            quit(111)
            return
        first.video._activate("mode")
        first.video._activate("preview")
        if not first.video.is_confirming() or first_screen.actual.mode != 1:
            quit(112)
            return
        root.focus_exited.emit()
        first.video._activate("keep")
        if first.video.is_confirming() or not first.video_welcome or first_screen.actual.mode != 0:
            quit(113)
            return
        first.video._activate("cancel")
        if first.video_welcome or first.video.visible or first.setup.calibration_draft() != pending:
            quit(114)
            return
        if first.calibration.visible or first.welcoming or not first.setup.visible or not first.last_setup.is_empty() or not first.Slots.is_fresh(clean, first.supported):
            quit(35)
            return
        if mode == "classic":
            first.show_sound(true)
            first.save_folder = ""
            first.sound._activate("apply")
            if first.video.visible or not first.sound.visible or not first.audio_welcome:
                quit(115)
                return
            first.save_folder = clean
            first.sound._adjust("master", -7)
            var audio_dir: DirAccess = first.audio_bank._dir
            first.audio_bank._dir = null
            first.sound._activate("apply")
            first.audio_bank._dir = audio_dir
            if (not first.sound.visible or first.video.visible or first.sound.draft().master != 93
                    or not first.sound._status().begins_with("Could not save audio.")):
                quit(120)
                return
            double_click(first.sound, Vector2(820, 443))
            if first.sound.visible or not first.video.visible or not first.video_welcome or first.video.is_confirming():
                quit(116)
                return
            first.video._activate("mode")
            first.video._activate("preview")
            first.video._activate("keep")
            if not first.video_welcome or first_screen.actual.mode != 1 or first.display_session.current.mode != 1:
                quit(117)
                return
            first.video._activate("cancel")
            if first.video.visible or not first.setup.visible or first.setup.calibration_draft() != pending:
                quit(118)
                return
        double_click(first.setup, Vector2(490, 443))
        if not first.calibration.visible or first.calibration._running or first.setup.visible:
            quit(41)
            return
        first.calibration._activate("cancel")
        first.setup._activate("apply")
        if not first.menu.visible or first.setup.visible or first.Slots.is_fresh(clean, first.supported) or first.last_setup != first.Preferences.request(pending):
            quit(36)
            return
        first.open_startup(PackedStringArray())
        if first.calibration.visible or not first.menu.visible:
            quit(37)
            return
        first.menu._activate("content")
        first.content._activate("free")
        first.content._activate("check")
        first.poll_content()
        first.content._activate("proceed")
        if first.selected != "free" or not first.menu.visible or first.content.visible or first.calibration.visible:
            quit(63)
            return
        if first.Slots.choose(clean, "free", 2, "Pilot", "enhanced", first.supported) != OK:
            quit(64)
            return
        first.open_startup(PackedStringArray())
        if not first.checking_content or not first.content_auto or first.checked_mode != 2:
            quit(65)
            return
        first.poll_content()
        if first.selected != "free" or first.preset != "enhanced" or not first.menu.visible or first.content.visible:
            quit(66)
            return
        first.reply = "INPUT_CHANGED"
        first.open_startup(PackedStringArray())
        first.poll_content()
        if first.content._phase != "error" or first.content_auto or first.menu.visible:
            quit(67)
            return
        first.content._activate("back")
        if not first.menu.visible or first.selected != "free" or first.player_slots.free != 2:
            quit(68)
            return
        first.free()
    var slot := 0
    for action in ["leave", "restart", "shutdown", "exit"]:
        var host := Host.new()
        root.add_child(host)
        if host.profile.open_profile(folder, "classic", slot, "a".repeat(64)) != OK:
            quit(2)
            return
        if action == "exit":
            host._process(0.0)
        else:
            host.call(action)
        await process_frame
        var check := preload("res://profile.gd").new()
        if host.finalized != 1 or host.simulated_close != (action == "shutdown") or host.saving or host.ready_for_play or check.open_profile(folder, "classic", slot, "a".repeat(64)) != OK or check.medal_totals()[4] != 1 or check.best_rank(0, 1) != 2 or check.is_unlocked(1):
            push_error(action)
            quit(3)
            return
        host.free()
        slot += 1
    # A result won the FINALIZE race. A delayed or failed STOP cannot lose
    # that result, apply it twice or trigger the original restart request.
    for retirement in ["IDLE", "DEMO_WRITE", "STOP_FAILED", "UNEXPECTED"]:
        var pending := Host.new()
        root.add_child(pending)
        pending.loaded = true
        pending.stop_busy = true
        pending.stop_status = retirement
        var location := folder.path_join("finish-" + retirement.to_lower())
        if (DirAccess.make_dir_absolute(location) != OK
                or pending.profile.open_profile(location, "classic", 0, pending.catalog_key) != OK):
            quit(198)
            return
        pending.restart()
        await process_frame
        pending.leave()
        pending.restart()
        if (not pending.retiring or not pending.saving or pending.finalized != 1
                or pending.profile.medal_totals()[4] != 0 or not pending.restart_log.is_empty()):
            quit(199)
            return
        pending.stop_busy = false
        await process_frame
        await process_frame
        var reopened := preload("res://profile.gd").new()
        var uncertain: bool = retirement in ["STOP_FAILED", "UNEXPECTED"]
        if (pending.saving or pending.retiring or pending.connecting or pending.finalized != 1
                or not pending.restart_log.is_empty() or not pending.campaign.visible
                or pending.campaign._result.retirement != ("STOP_FAILED" if uncertain else retirement)
                or ("exit_game" in pending.campaign._actions) != uncertain
                or ("play" in pending.campaign._actions) == uncertain
                or pending.demo_save_failed.has("classic") != (retirement == "DEMO_WRITE")
                or reopened.open_profile(location, "classic", 0, pending.catalog_key) != OK
                or reopened.best_rank(0, 1) != 2 or reopened.medal_totals()[4] != 1):
            quit(200)
            return
        pending.free()
    # Drive real result processing and reopen the same slot after every save.
    # This synthetic fixture never launches or awards an engine match.
    # Close tier one out of order. Lose, win and replay each boundary.
    var boundaries := {0: 1, 2: 2, 8: 3, 12: 4, 16: 5, 20: 6, 24: 7, 25: 0}
    var order := [0, 3, 1, 4, 2] + range(5, 26)
    var outcomes := []
    for index in order:
        if index in boundaries: outcomes.append([index, 2, 0])
        outcomes.append([index, 1, boundaries.get(index, 0)])
        if index in boundaries: outcomes.append([index, 1, 0])
    for entry in outcomes:
        var index: int = entry[0]
        var rank: int = entry[1]
        var career := Host.new()
        root.add_child(career)
        if career.profile.open_profile(folder, "classic", 6, "b".repeat(64)) != OK:
            quit(11)
            return
        career.stage = index
        career.skill = 2
        var expected_tier: int = entry[2]
        var record := {"index": index, "skill": 2, "rank": rank, "score": 1, "awards": [0,0,0,0,1,0],
                "board": [{"slot": 0, "place": rank, "score": 1, "player": true}]}
        if rank == 2:
            record.board.push_front({"slot": 1, "place": 1, "score": 2, "player": false})
        career.consume_result("RESULT " + JSON.stringify(record))
        await process_frame
        if (career.saving or career.result.new_tier != expected_tier or career.profile.best_rank(index, 2) != rank
                or career.profile.is_complete() != (index == 25 and rank == 1)):
            quit(12)
            return
        career.free()
    # Only an orderly child exit can lead directly to another campaign map.
    for retirement in ["IDLE", "DEMO_WRITE", "STOP_FAILED", "UNEXPECTED"]:
        for action in ["restart", "leave"]:
            var transition := Host.new()
            root.add_child(transition)
            transition.selected = "classic"
            transition.menu.path_supported = true
            transition.preset = "path"
            transition.loaded = true
            transition.ready_for_play = false
            transition.connecting = false
            transition.stage = 3
            transition.skill = 4
            transition.save_folder = folder
            transition.player_slots.classic = 6
            transition.version_key = transition.catalog_key
            if transition.profile.open_profile(folder, "classic", 6, transition.version_key) != OK:
                quit(193)
                return
            for index in 26:
                transition.records.append({"index": index, "title": "Arena", "map": "arena%d" % index,
                        "opponents": ["Bot"], "fraglimit": 1, "timelimit": 0})
            transition.stop_status = retirement
            if action == "restart":
                await transition.restart_stage()
            else:
                await transition.leave()
            if retirement == "IDLE" and action == "restart":
                if not transition.connecting or transition.restart_log != ["PATH 1", "STAGE 3 4"]:
                    quit(194)
                    return
            elif transition.connecting or not transition.restart_log.is_empty():
                quit(195)
                return
            elif retirement == "IDLE":
                if (not transition.campaign.visible or transition.campaign._stage != 3
                        or transition.campaign._skill != 4):
                    quit(196)
                    return
            elif (not transition.menu.retry_catalog or transition.retry_stage != 3
                    or transition.retry_skill != 4 or transition.campaign.visible
                    or transition.menu._code != ("DEMO_WRITE" if retirement == "DEMO_WRITE" else "STOP_FAILED")
                    or transition.demo_save_failed.has("classic") != (retirement == "DEMO_WRITE")):
                quit(197)
                return
            transition.free()
    for retirement in ["IDLE", "DEMO_WRITE", "STOP_FAILED", "UNEXPECTED"]:
        var quick := Host.new()
        root.add_child(quick)
        quick.loaded = true
        quick.stage = -1
        quick.stop_status = retirement
        await quick.leave()
        if (quick.connecting or quick.retiring or not quick.menu.visible
                or not quick.restart_log.is_empty() or quick.menu.retry_catalog or quick.menu.retry_roster
                or (retirement == "IDLE" and quick.menu._page != quick.menu.Page.HOME)
                or (retirement == "DEMO_WRITE" and quick.menu._actions != ["back"])
                or (retirement in ["STOP_FAILED", "UNEXPECTED"] and quick.menu._actions != ["quit"])):
            quit(201)
            return
        quick.free()
    # A missing headset at Play must not send Retry into an unrelated match.
    for scenario in ["retry", "different slot", "different catalog", "back"]:
        var audio_retry := Host.new()
        root.add_child(audio_retry)
        audio_retry.menu.single_player.connect(audio_retry.request_catalog)
        audio_retry.menu.launch.connect(audio_retry.start)
        audio_retry.selected = "classic"
        audio_retry.menu.show_home("classic", "faithful")
        audio_retry.save_folder = folder
        audio_retry.player_slots.classic = 6
        audio_retry.version_key = audio_retry.catalog_key
        audio_retry.loaded = true
        audio_retry.ready_for_play = false
        audio_retry.connecting = false
        audio_retry.stage = -1
        if audio_retry.profile.open_profile(folder, "classic", 6, audio_retry.version_key) != OK:
            quit(189)
            return
        for index in 26:
            audio_retry.retry_records.append({"index": index, "title": "Arena", "map": "arena%d" % index,
                    "opponents": ["Bot"], "fraglimit": 1, "timelimit": 0})
        audio_retry.records = audio_retry.retry_records.duplicate(true)
        audio_retry.match_output = "b".repeat(64)
        audio_retry.available = false
        audio_retry.play_stage(3, 4)
        if not audio_retry.menu.retry_catalog or audio_retry.menu._code != "SOUND_DEVICE":
            quit(190)
            return
        audio_retry.available = true
        if scenario == "different slot": audio_retry.player_slots.classic = 7
        if scenario == "different catalog": audio_retry.catalog_key = "d".repeat(64)
        if scenario == "back":
            audio_retry.menu._activate("back")
            audio_retry.menu._activate("campaign")
        else:
            audio_retry.menu._activate("retry")
        if audio_retry.retry_requests != ["CATALOG "] or not audio_retry.reading_catalog:
            quit(191)
            return
        audio_retry.poll_catalog()
        var panel := audio_retry.campaign
        var restored: bool = panel._stage == 3 and panel._skill == 4
        if (not panel.visible or audio_retry.connecting or audio_retry.retry_stage != -1
                or restored != (scenario == "retry")):
            quit(192)
            return
        audio_retry.free()
    # Only the confirmed, current Classic slot and content version can reset.
    for scenario in ["busy", "other slot", "other version", "other catalog", "stale", "confirmed"]:
        var current := Host.new()
        root.add_child(current)
        current.save_folder = folder
        current.version_key = "b".repeat(64)
        current.player_slots.classic = 6
        current.loaded = true
        current.ready_for_play = false
        current.connecting = scenario == "busy"
        current.stage = 25
        current.skill = 2
        if current.profile.open_profile(folder, "classic", 6, current.version_key) != OK or not current.profile.is_complete():
            quit(69)
            return
        for index in 26:
            current.records.append({"index": index, "title": "Arena", "map": "arena%d" % index,
                    "opponents": ["Bot"], "fraglimit": 1, "timelimit": 0})
        current.campaign.resume_catalog(current.records, current.profile)
        current.campaign._activate("reset")
        if scenario == "other slot": current.player_slots.classic = 7
        if scenario == "other version": current.version_key = "c".repeat(64)
        if scenario == "other catalog": current.catalog_key = "c".repeat(64)
        if scenario == "stale":
            var newer := preload("res://profile.gd").new()
            if (newer.open_profile(folder, "classic", 6, current.version_key) != OK
                    or newer.record(25, 5, 1, [1,0,0,0,2,0]) != OK):
                quit(72)
                return
        current.campaign._activate("confirm_reset")
        var reset: bool = scenario == "confirmed"
        var disk := preload("res://profile.gd").new()
        if (disk.open_profile(folder, "classic", 6, "b".repeat(64)) != OK
                or disk.is_complete() == reset or disk.has_career_results() == reset
                or current.profile.is_complete() == reset):
            quit(70)
            return
        if not reset and (current.campaign._actions != ["back"] or not current.campaign._reset_failed
                or (scenario == "stale" and disk.best_rank(25, 5) != 1)):
            quit(73)
            return
        if reset and (current.stage != -1 or current.skill != 1 or current.campaign._stage != 0
                or current.campaign._skill != 1 or current.campaign._focus != "play"
                or current.profile.is_unlocked(1) or "reset" in current.campaign._actions):
            quit(71)
            return
        current.free()
    var probe := Host.new()
    root.add_child(probe)
    probe.connecting = false
    probe.state = folder
    probe.players.show()
    probe.choose_player(4, "No storage")
    if probe.player_slots.classic != 0 or probe.Slots.latest(folder, ["classic"]) != {}:
        quit(9)
        return
    probe.save_folder = folder
    probe.show_players("classic", "enhanced")
    probe.players._select(4)
    probe.players._activate(probe.players.APPEARANCE)
    if not probe.loading_looks or probe.players.visible or not probe.menu.visible:
        quit(84)
        return
    probe.reply = "APPEARANCES bad/../name"
    probe.poll_appearance()
    if probe.loading_looks or probe.appearance.visible or not probe.players.visible:
        quit(85)
        return
    probe.request_appearance(4)
    probe.reply = "APPEARANCES pilot/red ranger/green"
    probe.poll_appearance()
    if not probe.appearance.visible or probe.look_slot != 4 or probe.choices.size() != 2:
        quit(86)
        return
    probe.apply_appearance(2)
    if not probe.appearance.visible:
        quit(87)
        return
    probe.apply_appearance(1)
    if (probe.appearance.visible or not probe.players.visible or not probe.choices.is_empty()
            or not probe.players._entries[4].used or probe.Slots.is_fresh(folder, ["classic"])
            or not probe.Slots.entries(folder, "classic")[4].used):
        quit(88)
        return
    probe.request_appearance(4)
    probe.poll_appearance()
    if probe.look_bank.settings.choice != "ranger/green":
        quit(89)
        return
    probe.appearance.back.emit()
    probe.request_appearance(4)
    probe.reply = "APPEARANCES"
    probe.poll_appearance()
    if not probe.appearance.visible or not probe.choices.is_empty() or probe.appearance._selected != probe.appearance.NONE:
        quit(90)
        return
    probe.appearance._activate(probe.appearance.DEFAULT)
    probe.appearance._activate(probe.appearance.APPLY)
    probe.request_appearance(4)
    probe.reply = "APPEARANCES pilot/red ranger/green"
    probe.poll_appearance()
    if not probe.appearance.visible or probe.look_bank.settings.choice != "":
        quit(91)
        return
    probe.apply_appearance(1)
    probe.reply = ""
    probe.choose_player(4, "Test Pilot")
    if probe.Slots.choose(probe.state, "classic", 4, "Test Pilot", "path") != OK:
        quit(218)
        return
    probe.restore_selection()
    if probe.preset != "faithful" or not probe.preserve_path:
        quit(219)
        return
    probe.show_players("classic", "faithful")
    probe.choose_player(4, "Test Pilot")
    if probe.Slots.latest(probe.state, ["classic"]).preset != "path":
        quit(220)
        return
    probe.show_players("live", "faithful")
    probe.choose_player(5, "Pilot Two")
    probe.player_slots = {"classic": 0, "live": 0, "free": 0}
    probe.restore_selection()
    if probe.selected != "live" or probe.player_slots.classic != 4 or probe.player_slots.live != 5:
        quit(7)
        return
    if not probe.prepare_player() or probe.menu.player_labels.get("classic") != "Test Pilot":
        quit(8)
        return
    probe.selected = "classic"
    if not probe.look_request.is_empty() or not probe.prepare_player() or probe.look_request != "LOOK ranger/green":
        quit(10)
        return
    if probe.stored_graphics != "path":
        quit(221)
        return
    probe.preserve_path = false
    if not probe.prepare_player() or probe.stored_graphics != "faithful":
        quit(222)
        return
    probe.show_setup("classic", "faithful")
    probe.setup._activate("console")
    if probe.setup.visible or not probe.command_panel.visible:
        quit(128)
        return
    command_line("bind Mouse1")
    if probe.command_panel._lines.back() != "Mouse1 = Attack":
        quit(133)
        return
    command_line("configs")
    if probe.console_bank == null:
        quit(135)
        return
    command_line("bind J +attack")
    probe.player_slots.classic = 3
    command_line("savebinds")
    if (not probe.command_panel._commands.has_binding_edits() or not probe.console_keys._current.is_empty()
            or not probe.command_panel._lines.back().begins_with("Error:")):
        quit(142)
        return
    command_line("writeconfig blocked")
    if not probe.command_panel._lines.back().begins_with("Error:") or not probe.console_bank.settings.is_empty():
        quit(136)
        return
    probe.command_panel.accept.emit(probe.Preferences.DEFAULTS.duplicate())
    if not probe.menu.visible or probe.setup.visible or probe.command_panel.visible:
        quit(129)
        return
    probe.player_slots.classic = 4
    probe.show_setup("classic", "faithful")
    var draft := probe.Preferences.DEFAULTS.duplicate()
    draft.sensitivity = 16
    draft.invert = 1
    draft.fov = 103
    draft.volume = 45
    probe.setup._draft = draft.duplicate()
    probe.setup._activate("audio")
    if probe.setup.visible or not probe.sound.visible or probe.audio_effects != 45:
        quit(48)
        return
    probe.sound._activate("device")
    probe.sound._adjust("master", -50)
    probe.available = false
    probe.sound._activate("refresh")
    if probe.sound.draft() != {"master": 50, "device": "b".repeat(64)} or "apply" in probe.sound._actions:
        quit(49)
        return
    probe.available = true
    probe.sound._activate("refresh")
    probe.audio_trial = probe.sound.draft()
    root.focus_exited.emit()
    if probe.stop_count != 1 or not probe.audio_trial.is_empty():
        quit(50)
        return
    probe.available = false
    probe.sound._activate("apply")
    if not probe.sound.visible or probe.sound._message.is_empty():
        quit(51)
        return
    probe.available = true
    probe.save_folder = ""
    probe.sound._activate("apply")
    if not probe.sound.visible or probe.sound.draft().master != 50 or probe.audio_bank._current != "":
        quit(55)
        return
    probe.save_folder = folder
    probe.sound._activate("apply")
    if probe.sound.visible or not probe.setup.visible or probe.setup._draft != draft:
        quit(52)
        return
    probe.output_key = ""
    if not probe.prepare_player() or not probe.last_setup.ends_with(" 9") or not probe.route_sound() or probe.output_key != "b".repeat(64):
        quit(53)
        return
    probe.setup._activate("audio")
    probe.sound._adjust("master", 50)
    probe.sound._activate("device")
    probe.sound._activate("apply")
    if not probe.prepare_player() or probe.match_output != "-" or not probe.last_setup.ends_with(" 18"):
        quit(54)
        return
    var output := TestWindow.new()
    probe.display_session.platform = output
    probe.display_session.open(folder, false, Time.get_ticks_msec())
    probe.setup._activate("video")
    if probe.setup.visible or not probe.video.visible or "preview" not in probe.video._actions:
        quit(42)
        return
    probe.video._activate("mode")
    probe.video._activate("dlss")
    if not probe.dlss_page.visible or probe.video.visible or not probe.dlss_writable:
        quit(150)
        return
    probe.dlss_page._activate("mode")
    probe.dlss_page._activate("target")
    if (probe.dlss_page._available() or not probe.dlss_page._choices.is_empty()
            or probe.dlss_page._result.effective != "unconfirmed"
            or not probe.dlss_page._result.requested.is_empty()):
        quit(154)
        return
    probe.dlss_page._activate("apply")
    if not probe.video.visible or probe.video._draft.mode != 1 or probe.dlss_page.visible:
        quit(151)
        return
    probe.video._activate("dlss")
    if probe.dlss_page._draft.mode != "sr" or probe.dlss_page._draft.target != "4k":
        quit(152)
        return
    probe.dlss_page._activate("back")
    probe.video._draft.fps = 137
    probe.video._activate("dlss")
    probe.display_session._checking = true
    probe.display_session._settle = 0
    output.actual.fps = 111
    probe.update_video()
    probe.dlss_page._activate("back")
    if probe.video._draft != probe.display_session.current or probe.video._message.is_empty():
        quit(153)
        return
    probe.display_session = preload("res://video_session.gd").new(output)
    probe.display_session.open(folder, false, Time.get_ticks_msec())
    probe.display_session.current = preload("res://display.gd").DEFAULTS.duplicate()
    output.actual = probe.display_session.current.duplicate()
    probe.refresh_video()
    probe.video._activate("mode")
    probe.video._activate("preview")
    if output.actual.mode != 1 or not probe.video.is_confirming() or probe.video._focus != "revert":
        quit(43)
        return
    root.focus_exited.emit()
    probe.video._activate("keep")
    if output.actual.mode != 0 or probe.video.is_confirming() or probe.display_session.bank._current != "":
        quit(44)
        return
    probe.video._activate("mode")
    probe.video._activate("preview")
    probe.display_session._deadline = Time.get_ticks_msec()
    probe.update_video()
    if probe.video.is_confirming() or output.actual.mode != 0:
        quit(45)
        return
    probe.video._activate("mode")
    probe.video._activate("mode")
    probe.video._activate("preview")
    probe.video._activate("keep")
    probe.video._activate("cancel")
    var stored := preload("res://profile.gd").new()
    if probe.video.visible or not probe.setup.visible or probe.setup._draft != draft or stored.open_display(folder) != OK or stored.settings.mode != 2:
        quit(46)
        return
    probe.setup._activate("controls")
    if probe.setup.visible or not probe.controls.visible:
        quit(19)
        return
    var custom := probe.Bindings.defaults()
    custom[1] = -MOUSE_BUTTON_XBUTTON1
    custom[14] = KEY_J
    probe.controls._draft = custom.duplicate()
    for double in [false, true]:
        var page = probe.setup if double else probe.controls
        for down in [true, false]:
            var click := InputEventMouseButton.new()
            click.position = page._origin() + Vector2(820, 442) * page._zoom()
            click.button_index = MOUSE_BUTTON_LEFT
            click.double_click = double and down
            click.pressed = down
            page._gui_input(click)
    if not probe.setup.visible or probe.controls.visible or probe.setup._pending or probe.setup._draft != draft:
        quit(20)
        return
    probe.setup._activate("controls")
    if probe.controls._draft != custom:
        quit(21)
        return
    probe.controls._activate("defaults")
    for double in [false, true]:
        var page = probe.setup if double else probe.controls
        for down in [true, false]:
            var click := InputEventMouseButton.new()
            click.position = page._origin() + Vector2(640, 442) * page._zoom()
            click.button_index = MOUSE_BUTTON_LEFT
            click.double_click = double and down
            click.pressed = down
            page._gui_input(click)
    if not probe.setup.visible or probe.controls.visible or probe.setup._draft != draft:
        quit(26)
        return
    probe.setup._activate("calibrate")
    if probe.setup.visible or not probe.calibration.visible or probe.welcoming or probe.bindings.settings["keys"] != custom:
        quit(38)
        return
    probe.calibration.back.emit()
    if probe.calibration.visible or not probe.setup.visible or probe.setup._draft != draft:
        quit(39)
        return
    probe.setup._draft.sensitivity = 60
    probe.setup._draft.invert = 0
    probe.setup._activate("calibrate")
    var trial := draft.duplicate()
    trial.volume = 1
    trial.fov = 90
    probe.calibration.accept.emit(trial)
    if probe.calibration.visible or not probe.setup.visible or probe.setup._draft != draft:
        quit(40)
        return
    probe.setup._draft.fov = 90
    probe.last_setup = ""
    await process_frame
    double_click(probe.setup, Vector2(837, 41))
    if not probe.command_panel.visible or probe.setup.visible:
        quit(130)
        return
    command_line("bind J")
    if probe.command_panel._lines.back() != "J = Attack":
        quit(134)
        return
    command_line("bind K +attack")
    if stored.open_bindings(folder, "classic", 4) != OK or stored.save() != OK:
        quit(143)
        return
    command_line("savebinds")
    if (not probe.command_panel._commands.has_binding_edits() or probe.console_keys.settings["keys"] != custom
            or not probe.command_panel._lines.back().begins_with("Error:")):
        quit(144)
        return
    command_line("cg_fov 112")
    command_line("writeconfig duel")
    command_line("cg_fov 103")
    command_line("writeconfig duel")
    if not probe.command_panel._lines.back().begins_with("Error:"):
        quit(137)
        return
    command_line("cancel")
    if not probe.setup.visible or probe.setup._draft.fov != 90 or probe.command_panel.visible:
        quit(131)
        return
    if (probe.console_bank != null or probe.console_configs() != null or probe.console_keys != null
            or probe.save_console_keys(custom)):
        quit(138)
        return
    probe.setup._activate("console")
    command_line("bind K +attack")
    command_line("savebinds")
    custom[15] = KEY_K
    if (probe.command_panel._commands.has_binding_edits() or stored.open_bindings(folder, "classic", 4) != OK
            or stored.settings["keys"] != custom or probe.match_keys == custom):
        quit(145)
        return
    command_line("exec DUEL")
    if probe.command_panel._commands.draft().fov != 112 or probe.setup._draft.fov != 90:
        quit(139)
        return
    probe.save_folder = ""
    command_line("deleteconfig duel confirm")
    if not probe.command_panel._lines.back().begins_with("Error:"):
        quit(140)
        return
    probe.save_folder = folder
    command_line("cg_fov 103")
    command_line("writeconfig duel replace")
    command_line("reset cg_fov")
    command_line("exec duel")
    command_line("deleteconfig duel confirm")
    if stored.open_configs(folder, "classic", 4) != OK or not stored.settings.is_empty() or stored._current.is_empty():
        quit(141)
        return
    command_line("done")
    if (probe.command_panel.visible or not probe.setup.visible or probe.setup._draft != draft
            or not probe.last_setup.is_empty() or probe.setup._pending):
        quit(132)
        return
    probe.setup._activate("apply")
    probe.last_setup = ""
    if probe.setup.visible or not probe.prepare_player() or probe.options.settings != draft or probe.last_setup != "SETUP 16 1 103 225 1 1 0 1 24 0 1 0 45":
        quit(13)
        return
    if probe.match_keys != custom:
        quit(22)
        return
    probe.show_setup("classic", "enhanced")
    var hud := draft.duplicate()
    hud.merge({"hud_scale": 81, "crosshair_style": 10, "health_color": 0, "timer": 1, "team_overlay": 3,
            "lagometer": 0, "reduce_gore": 1, "hide_brass": 1, "rail_core": 7, "rail_rings": 3}, true)
    probe.apply_setup(hud)
    probe.last_setup = ""
    if (probe.setup.visible or not probe.prepare_player() or probe.options.settings != hud
            or not is_equal_approx(probe.match_hud_scale, 0.81)
            or probe.last_setup != "SETUP 16 1 103 225 1 1 0 1 24 0 1 0 45 2 10 0 1 1 1 1 1 3 1 0 1 1 7 3"):
        quit(74)
        return
    var zoom := hud.duplicate()
    zoom.zoom_sensitivity = 75
    probe.show_setup("classic", "enhanced")
    probe.apply_setup(zoom)
    probe.show_setup("classic", "enhanced")
    if probe.setup._draft != zoom:
        quit(78)
        return
    probe.setup.back.emit()
    probe.last_setup = ""
    if (probe.setup.visible or not probe.prepare_player() or probe.options.settings != zoom
            or probe.last_setup != "SETUP 16 1 103 225 1 1 0 1 24 0 1 0 45 3 10 0 1 1 1 1 1 3 1 0 1 1 7 3 75"):
        quit(75)
        return
    var session := TrainingPlayer.new()
    session.root = root
    session.released = false
    if not session.router.configure(probe.match_keys):
        quit(23)
        return
    var key := InputEventKey.new()
    key.physical_keycode = KEY_J
    key.keycode = KEY_A
    key.pressed = true
    var side := InputEventMouseButton.new()
    side.button_index = MOUSE_BUTTON_XBUTTON1
    side.pressed = true
    session.handle(key)
    session.handle(side)
    session.release_cursor()
    session.handle(key)
    session.released = false
    session.handle(key)
    key.pressed = false
    session.handle(key)
    side.pressed = false
    session.handle(side)
    session.suspended = true
    key.pressed = true
    session.handle(key)
    if session.packets != [[1, 8, 1], [1, 1, 1], [3, 0, 0], [1, 8, 1], [1, 8, 0]]:
        quit(24)
        return
    session.packets.clear()
    session.router.reset()
    session.binding_test = true
    session.exercise()
    session.exercise()
    if session.packets != [[1, 8, 1], [1, 1, 1]]:
        quit(27)
        return
    session.packets.clear()
    # A slow frame must still leave a real gap before either action is pressed.
    session.origin = Time.get_ticks_usec() - 3500000
    session.exercise()
    session.exercise()
    if session.packets != [[2, 1153, 0], [1, 8, 0], [1, 1, 0]]:
        quit(28)
        return
    session.packets.clear()
    session.origin = Time.get_ticks_usec() - 250000
    session.exercise()
    session.exercise()
    if session.packets != [[1, 8, 1], [1, 1, 1]]:
        quit(30)
        return
    session.packets.clear()
    session.router.reset()
    probe.active = session
    probe.stage = -1
    probe.ready_for_play = true
    probe.connecting = true
    probe.pause_requested = true
    probe.epoch = 7
    session.camera_epoch = 7
    probe.menu.show_pause()
    probe.menu.show()
    probe.show_match_controls()
    if probe.controls.visible:
        quit(101)
        return
    probe.hold = true
    probe.menu.set_paused(true)
    probe.menu._activate("match_controls")
    if (probe.menu.visible or not probe.controls.visible or not probe.controls._in_match
            or probe.controls._draft != custom or probe.editing_epoch != 7):
        quit(102)
        return
    probe.controls._activate("defaults")
    probe.controls._activate("cancel")
    if probe.match_keys != custom or not probe.menu.visible or not session.suspended or probe.setup.visible:
        quit(103)
        return
    probe.menu._activate("match_controls")
    probe.controls._activate("defaults")
    probe.safe_storage = false
    probe.controls._activate("apply")
    if probe.match_keys != custom or not probe.controls.visible or probe.controls._error.is_empty():
        quit(104)
        return
    probe.safe_storage = true
    session.camera_epoch = 8
    probe.controls._activate("apply")
    if probe.match_keys != custom or probe.controls.visible or probe.editing_epoch != -1:
        quit(105)
        return
    session.camera_epoch = 7
    probe.menu._activate("match_controls")
    if probe.controls._draft != custom:
        quit(109)
        return
    probe.controls._activate("defaults")
    probe.hold = false
    probe.controls._activate("apply")
    if probe.controls.visible or probe.match_keys != custom:
        quit(110)
        return
    probe.hold = true
    probe.menu._activate("match_controls")
    probe.controls._activate("defaults")
    probe.controls._activate("apply")
    if (probe.match_keys != probe.Bindings.defaults() or probe.controls.visible or not session.suspended
            or not probe.menu.visible or not session.packets.is_empty() or probe.editing_epoch != -1
            or stored.open_bindings(folder, "classic", probe.player_slots.classic) != OK
            or stored.settings["keys"] != probe.match_keys):
        quit(106)
        return
    var attack := InputEventMouseButton.new()
    attack.button_index = MOUSE_BUTTON_LEFT
    attack.pressed = true
    if not session.router.route(key).is_empty() or session.router.route(attack) != [Vector2i(8, 1)]:
        quit(107)
        return
    probe.menu._activate("match_controls")
    probe.clear_pause()
    if probe.controls.visible or probe.editing_epoch != -1:
        quit(108)
        return
    probe.menu.show_home("classic", "faithful")
    probe.menu.show_pause()
    probe.menu.show()
    probe.menu.set_paused(true)
    probe.pause_requested = true
    probe.panel_epoch = 7
    probe.panel_valid = true
    probe.selecting_roster = true
    for bad in ["SIDE 8 3 1", "SIDE 7 3 0", "SIDE 7 4 01", "SIDE 7 2 0", "SIDE 7 0 2", "SIDE 7 0 3 "]:
        probe.side_state = bad
        if probe.side_snapshot() != Vector2i(-1, -1):
            quit(121)
            return
    probe.side_state = "SIDE 7 3 1"
    # Opening the panel before the hold can race the previous bot edit.
    probe.reply = "SERVER_UNAVAILABLE"
    probe.update_sides(true)
    if probe.panel_valid or "join_blue" in probe.menu._actions:
        quit(151)
        return
    probe.reply = "SERVER 1 7 skirmish yard-b 3 10 5 0 4 2 0 1"
    probe.update_sides(true)
    if not probe.panel_valid or probe.menu._match_rows[4][1] != "2":
        quit(152)
        return
    probe.skirmish._bots = ["Scout", "Pilot"]
    var lineup := "LINEUP 7 3 1 1 3 2 0 3 2 1 4 1"
    for bad in [lineup + " ", lineup.left(-2), lineup.replace(" 4 ", " 04 "),
            lineup.replace(" 7 ", " 8 "), lineup.left(-1) + "0", lineup.replace(" 0 ", " 2 ")]:
        probe.lineup_report = bad
        probe.update_sides(true)
        if "bots" in probe.menu._actions:
            quit(153)
            return
    probe.lineup_report = lineup
    probe.update_sides(true)
    probe.menu._activate("bots")
    probe.menu._activate("bot_add")
    if probe.bot_command != "BOT_ADD 7 3 1 1 0 3 2" or not probe.menu.is_managing_bots():
        quit(154)
        return
    probe.bot_command = ""
    probe.menu._activate("slot1")
    probe.lineup_report = "LINEUP 7 3 1 2 3 1 0 3 2"
    probe.menu._activate("bot_drop")
    if not probe.bot_command.is_empty() or probe.menu.is_managing_bots() or not session.suspended:
        quit(155)
        return
    probe.lineup_report = lineup
    probe.update_sides(true)
    probe.menu._activate("bots")
    probe.menu._activate("slot1")
    probe.menu._activate("bot_drop")
    if probe.bot_command != "BOT_DROP 7 3 1 1 1" or not probe.menu.is_managing_bots():
        quit(156)
        return
    probe.menu._activate("back")
    if "join_blue" not in probe.menu._actions or "join_red" in probe.menu._actions:
        quit(122)
        return
    for invalid in ["", "ORDERS 8 3 1", "ORDERS 7 3 2", "ORDERS 7 4 1", "ORDERS 7 3 1 "]:
        probe.order_state = invalid
        probe.update_sides(true)
        if "orders" in probe.menu._actions:
            quit(146)
            return
    probe.order_state = "ORDERS 7 3 1"
    probe.update_sides(true)
    probe.request_order(1)
    probe.menu._activate("orders")
    probe.request_side(2)
    probe.request_order(7)
    probe.request_order(-1)
    session.camera_epoch = 8
    probe.request_order(1)
    session.camera_epoch = 7
    probe.hold = false
    probe.request_order(1)
    probe.hold = true
    if not probe.order_command.is_empty() or not probe.menu.is_ordering():
        quit(147)
        return
    probe.menu._activate("order3")
    if probe.order_command != "ORDER 7 3 1 3" or not session.suspended or not probe.menu.is_ordering():
        quit(148)
        return
    probe.update_sides(false)
    if probe.menu.is_ordering() or not probe.order_context.is_empty():
        quit(149)
        return
    probe.update_sides(true)
    probe.menu._activate("orders")
    probe.allow_side = true
    probe.menu._activate("order5")
    if (probe.order_command != "ORDER 7 3 1 5" or probe.menu.visible or session.suspended
            or probe.pause_requested or not session.discard_menu_double or not probe.order_context.is_empty()):
        quit(150)
        return
    session.suspended = true
    session.captured = false
    session.discard_menu_double = false
    probe.menu.show_pause()
    probe.menu.show()
    probe.menu.set_paused(true)
    probe.pause_requested = true
    probe.panel_epoch = 7
    probe.panel_valid = true
    probe.allow_side = false
    probe.update_sides(true)
    probe.request_side(1)
    probe.request_side(0)
    session.camera_epoch = 8
    probe.request_side(2)
    session.camera_epoch = 7
    probe.stage = 1
    probe.request_side(3)
    probe.stage = -1
    probe.hold = false
    probe.request_side(3)
    probe.hold = true
    if not probe.side_command.is_empty():
        quit(123)
        return
    probe.menu._activate("spectate")
    if probe.side_command != "SIDE 7 3" or not session.suspended or not probe.menu.visible:
        quit(124)
        return
    probe.allow_side = true
    probe.menu._activate("join_blue")
    if (probe.side_command != "SIDE 7 2" or session.suspended or probe.menu.visible
            or not session.captured or probe.pause_requested or "spectate" in probe.menu._actions):
        quit(125)
        return
    session.router.reset()
    session.packets.clear()
    attack.double_click = true
    session.handle(attack)
    attack.double_click = false
    attack.pressed = false
    session.handle(attack)
    if not session.packets.is_empty() or session.discard_menu_double:
        quit(126)
        return
    attack.pressed = true
    session.handle(attack)
    attack.pressed = false
    session.handle(attack)
    if session.packets != [[1, 8, 1], [1, 8, 0]]:
        quit(127)
        return
    probe.selecting_roster = false
    probe.active = null
    probe.connecting = false
    probe.ready_for_play = false
    probe.home()
    session.free()
    probe.selected = "live"
    if not probe.prepare_player() or probe.match_keys != probe.Bindings.defaults() or probe.options.settings != probe.Preferences.DEFAULTS or probe.last_setup != "SETUP 30 0 90 225 1 1 0 1 24 0 1 0 18":
        quit(14)
        return
    if probe.options._write_new("setup-live-5.a.json", "{") != OK:
        quit(15)
        return
    probe.show_setup("live", "faithful")
    if probe.menu.visible or not probe.setup.visible or probe.setup._actions != ["cancel", "controls", "audio", "video"]:
        quit(16)
        return
    probe.setup._activate("audio")
    if not probe.sound.visible or probe.audio_effects != probe.Preferences.DEFAULTS.volume:
        quit(56)
        return
    probe.sound._activate("back")
    probe.setup._activate("controls")
    if not probe.controls.visible or probe.controls._draft != probe.Bindings.defaults():
        quit(25)
        return
    probe.controls._activate("cancel")
    probe.home()
    if not probe.prepare_player() or FileAccess.get_file_as_string(folder.path_join("setup-live-5.a.json")) != "{":
        quit(17)
        return
    probe.save_folder = ""
    probe.show_setup("classic", "faithful")
    if probe.menu.visible or not probe.setup.visible or probe.setup._actions != ["cancel"]:
        quit(18)
        return
    probe.home()
    probe.loaded = true
    probe.reading_catalog = true
    var image := Image.create_empty(8, 8, false, Image.FORMAT_RGB8)
    probe.campaign._preview = ImageTexture.create_from_image(image)
    probe.skirmish._preview = ImageTexture.create_from_image(image)
    await probe.fault("PROFILE_READ")
    if probe.cleared != 1 or probe.campaign._preview or probe.skirmish._preview or not probe.menu.retry_catalog:
        quit(29)
        return
    probe.menu._activate("back")
    probe.menu._activate("free")
    if probe.menu.retry_catalog or probe.menu.retry_roster or probe.stage != -1:
        quit(30)
        return
    probe.loaded = false
    var player := TrainingPlayer.new()
    probe.active = player
    player.entered = true
    player.tick = 55
    probe.life = "DEAD"
    probe.training_input()
    probe.training_input()
    if not player.suspended or player.packets != [[3, 0, 0]]:
        quit(4)
        return
    probe.respawn_at = 0
    probe.training_input()
    probe.life = "ALIVE"
    probe.training_input()
    probe.training_input()
    if player.suspended or player.entered or player.tick != 0 or player.packets != [[3, 0, 0], [1, 8, 0], [1, 8, 1], [3, 0, 0]]:
        quit(5)
        return
    player.training_test = true
    player.packets.clear()
    player.exercise()
    player.origin = Time.get_ticks_usec() - 1500000
    for i in 9:
        player.exercise()
    if not player.entered or player.tick != 10 or player.packets != [[1, 1, 1], [1, 8, 1], [1, 5, 1], [1, 5, 0]]:
        quit(6)
        return
    player.free()
    probe.free()
    print("QR_TRANSITIONS_OK")
    quit(0)
""", encoding="ascii", newline="\n")
            env = dict(os.environ, APPDATA=tmp, LOCALAPPDATA=tmp, USERPROFILE=tmp, HOME=tmp,
                       TEMP=tmp, TMP=tmp, TMPDIR=tmp, XDG_DATA_HOME=tmp, XDG_CACHE_HOME=tmp)
            result = subprocess.run([env["QUADRAY_GODOT"], "--headless", "--disable-crash-handler",
                                     "--path", ".", "--script", "transitions.gd", "--log-file", "test.log"],
                                    cwd=work, env=env, capture_output=True, timeout=30)
            log = (work / "test.log").read_text(encoding="utf-8")
            self.assertEqual(result.returncode, 0, "transition check")
            self.assertTrue("ERROR:" not in log and "QR_TRANSITIONS_OK" in log, "transition check")

    @unittest.skipUnless(os.environ.get("QUADRAY_GODOT") and os.environ.get("QUADRAY_LAB"),
                         "Needs the external Godot editor and lab")
    def test_native_scene_extents(self):
        lab = desktop.external("QUADRAY_LAB")
        with tempfile.TemporaryDirectory(dir=lab, prefix="extents-") as tmp:
            work = Path(tmp)
            desktop.project(work)
            (work / "extents.gd").write_text("""# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

const Renderer = preload("res://native_render.gd")

func _initialize() -> void:
    # Each list gives the exact ordered allocation attempts in 16 x 9 pixel units.
    # Include every fallback boundary so a repeated preferred size fails the check.
    var cases := [
        [Vector2i.ZERO, [60]],
        [Vector2i(-1, 1080), [60]],
        [Vector2i(1920, -1), [60]],
        [Vector2i(320, 180), [60]],
        [Vector2i(960, 540), [60]],
        [Vector2i(1080, 1920), [67, 60]],
        [Vector2i(1280, 720), [80, 60]],
        [Vector2i(1600, 1200), [100, 80, 60]],
        [Vector2i(1919, 1081), [119, 80, 60]],
        [Vector2i(1921, 1079), [119, 80, 60]],
        [Vector2i(1920, 1080), [120, 80, 60]],
        [Vector2i(2560, 1440), [160, 120, 80, 60]],
        [Vector2i(3440, 1440), [160, 120, 80, 60]],
        [Vector2i(3840, 2160), [240, 160, 120, 80, 60]],
        [Vector2i(7680, 4320), [240, 160, 120, 80, 60]],
    ]
    for i in cases.size():
        var pixels: Vector2i = cases[i][0]
        var expected: Array[Vector2i] = []
        for units: int in cases[i][1]:
            expected.append(Vector2i(16, 9) * units)
        if Renderer.scene_extent(pixels) != expected[0] or Renderer.allocation_sizes(pixels) != expected:
            quit(i + 1)
            return
    print("QR_EXTENTS_OK")
    quit(0)
""", encoding="ascii", newline="\n")
            env = dict(os.environ, APPDATA=tmp, LOCALAPPDATA=tmp, USERPROFILE=tmp, HOME=tmp,
                       TEMP=tmp, TMP=tmp, TMPDIR=tmp, XDG_DATA_HOME=tmp, XDG_CACHE_HOME=tmp)
            result = subprocess.run([env["QUADRAY_GODOT"], "--headless", "--disable-crash-handler",
                                     "--path", ".", "--script", "extents.gd", "--log-file", "test.log"],
                                    cwd=work, env=env, capture_output=True, timeout=30)
            log = (work / "test.log").read_text(encoding="utf-8")
            self.assertEqual(result.returncode, 0, "scene extent case (one-based)")
            self.assertTrue("ERROR:" not in log and "QR_EXTENTS_OK" in log, "scene extents")

    def test_child_window_contract(self):
        text = (desktop.HERE/"native.gd").read_text(encoding="utf-8")
        adapted = desktop.match_adapter(text)
        self.assertIn("renderer.init.bind(completed)", text)
        self.assertIn("renderer.init.bind(completed, root.size)", adapted)
        for marker in ("extends Node", "menu_requested", "restart_requested",
                       "func retire()", "live_test", "step()", "router.route(event)", "router.reset()"):
            self.assertIn(marker, adapted)
        for marker in ("extends SceneTree", "QR_START", "QR_WARM", "root.add_child(screen)"):
            self.assertNotIn(marker, adapted)
        with self.assertRaises(ValueError):
            desktop.match_adapter(text + "\nextends SceneTree\n")
        with self.assertRaises(ValueError):
            desktop.match_adapter(text.replace("extends SceneTree", ""))

    @unittest.skipUnless(sys.platform == "win32" and os.environ.get("QUADRAY_LAB") and shutil.which("g++"),
                         "Needs the external Windows integration toolchain")
    def test_native_selection_and_corruption(self):
        lab = desktop.external("QUADRAY_LAB")
        with tempfile.TemporaryDirectory(dir=lab, prefix="selection-") as tmp:
            work = Path(tmp)
            (work/"state").mkdir()
            base = work/"source"/"baseq3"
            base.mkdir(parents=True)
            test = work/"select.cpp"
            test.write_text(r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include "desktop_inputs.hpp"
#include <iostream>
int main(int argc, char **) {
    auto root = std::filesystem::current_path();
    if (argc == 2) {
        try {
            qr::prepare_local_cache(root/"private state");
            return 0;
        } catch (const qr::Fault &issue) {
            std::cout << issue.what();
            return 1;
        }
    }
    auto state = root/"state";
    std::string pin;
    try {
        std::atomic_bool cancel{true};
        qr::cancel_flag = &cancel;
        try {
            qr::inputs(state, 1, root/"source", &pin);
            return 10;
        } catch (const qr::Fault &issue) {
            if (std::string(issue.what()) != "CANCELLED") return 11;
        }
        cancel = false;
        auto files = qr::inputs(state, 1, root/"source", &pin);
        if (pin.empty() || files.size() != 9) return 12;
        namespace pk3 = qr::input_detail::pk3;
        pk3::Previews previews;
        pk3::Scripts scripts;
        pk3::Selection selection{false};
        for (auto it = files.rbegin(); it != files.rend(); ++it) {
            qr::input_detail::Reader reader(*it);
            pk3::validate(reader, selection, &scripts, false, &previews);
        }
        const auto *first = previews.find("First");
        const auto *second = previews.find("SECOND-ARENA");
        if (!first || !second || *first != std::string("highest\0", 8) || *second != "stored" ||
            previews.entries.size() != 6 || previews.find("large") || previews.find("other") ||
            previews.find("ambiguous") ||
            !previews.find("both") || *previews.find("both") != "tga" || !scripts.empty()) return 20;
        pk3::Previews limits;
        for (int i = 0; i < 16; ++i)
            if (limits.include("levelshots/x" + std::to_string(i) + ".jpg", 512 * 1024) != i) return 21;
        if (limits.include("levelshots/overflow.jpg", 1) != -1) return 22;
        pk3::Previews count;
        for (int i = 0; i < 128; ++i)
            if (count.include("levelshots/x" + std::to_string(i) + ".tga", 1) != i) return 23;
        if (count.include("levelshots/overflow.jpg", 1) != -1) return 24;
        auto key = qr::input_detail::campaign_key(pin);
        auto moved = pin;
        moved.insert(moved.find('\n') + 1, "other-");
        if (key.size() != 64 || key != qr::input_detail::campaign_key(moved)) return 16;
        moved[moved.rfind(' ') - 1] ^= 1;
        if (key == qr::input_detail::campaign_key(moved)) return 17;
        cancel = true;
        try {
            qr::commit_pin(state, 1, pin);
            return 13;
        } catch (const qr::Fault &issue) {
            if (std::string(issue.what()) != "CANCELLED") return 14;
        }
        cancel = false;
        qr::commit_pin(state, 1, pin);
        if (qr::inputs(state, 1) != files) return 15;
        return 0;
    } catch (const qr::Fault &issue) {
        std::cout << issue.what();
        return 1;
    }
}
""", encoding="ascii")
            desktop.run("g++", "-std=c++17", "-static", "-O2", "-I", desktop.HERE,
                        "select.cpp", "-lbcrypt", "-lz", "-o", "select.exe", cwd=work)

            def run(*args):
                return subprocess.run([work/"select.exe", *args], cwd=work, capture_output=True, timeout=15)

            private = work/"private state"
            private.mkdir()
            parent = private/"AppData"
            child = parent/"Local"
            parent.write_bytes(b"fixture")
            self.assertEqual(run("cache").stdout, b"ROOT_UNSAFE")
            self.assertEqual(parent.read_bytes(), b"fixture")
            parent.unlink()
            parent.mkdir()
            marker = parent/".stfolder"
            marker.mkdir()
            self.assertEqual(run("cache").stdout, b"ROOT_UNSAFE")
            self.assertFalse(child.exists())
            marker.rmdir()
            child.write_bytes(b"fixture")
            self.assertEqual(run("cache").stdout, b"ROOT_UNSAFE")
            self.assertEqual(child.read_bytes(), b"fixture")
            child.unlink()
            self.assertEqual(run("cache").returncode, 0)
            self.assertTrue(child.is_dir())
            child.rmdir()
            parent.rmdir()
            self.assertEqual(run("cache").returncode, 0)
            self.assertTrue(child.is_dir())
            existing = child/"keep"
            existing.write_bytes(b"unchanged")
            self.assertEqual(run("cache").returncode, 0)
            self.assertEqual(existing.read_bytes(), b"unchanged")
            (child/".git").mkdir()
            self.assertEqual(run("cache").stdout, b"ROOT_UNSAFE")

            for i in range(9):
                with zipfile.ZipFile(base/f"pak{i}.pk3", "x", compression=8 if i % 2 else 0) as archive:
                    archive.writestr("asset", b"fixture " * 200)
                    if i == 0:
                        archive.writestr("levelshots/first.jpg", b"lower")
                        archive.writestr("levelshots/second-arena.tga", b"stored")
                        archive.writestr("levelshots/double--dash.jpg", b"ignore")
                        archive.writestr("levelshots/large.jpg", b"shadowed")
                        archive.writestr("levelshots/both.tga", b"tga")
                        archive.writestr("levelshots/ambiguous.jpg", b"fallback")
                        archive.writestr("levelshots/sub/other.jpg", b"ignore")
                        archive.writestr("levelshots/../other.jpg", b"ignore")
                        archive.writestr("levelshots/other.png", b"ignore")
                    elif i == 7:
                        archive.writestr("LevelShots\\FIRST.JPG", b"highest\0")
                        archive.writestr("levelshots/large.jpg", b"x" * (512 * 1024 + 1))
                        archive.writestr("levelshots/both.jpg", b"jpg")
                        archive.writestr("levelshots/ambiguous.jpg", b"duplicate")
                        archive.writestr("LEVELSHOTS\\AMBIGUOUS.JPG", b"alias")
            self.assertEqual(run().returncode, 0)
            pin = work/"state"/"classic-inputs.v1"
            saved = pin.read_bytes()
            for i in range(2):
                path = base/f"pak{i}.pk3"
                original = path.read_bytes()
                for case in range(6):
                    data = bytearray(original)
                    if case == 0:
                        data[35] ^= 16
                    elif case == 1:
                        del data[-4:]
                    elif case == 2:
                        data[30] ^= 1
                    elif case == 3:
                        data[14] ^= 1
                    elif case == 4:
                        data.clear()
                    else:
                        data[:] = b"invalid"
                    path.write_bytes(data)
                    result = run()
                    self.assertEqual((result.returncode, result.stdout), (1, b"INPUT_LAYOUT"))
                    self.assertEqual(pin.read_bytes(), saved)
                path.write_bytes(original)

    def test_classic_manifest(self):
        binaries = self.work/"build"/"classic-native"/"out"/"RelWithDebInfo"
        binaries.mkdir(parents=True)
        for name in desktop.BINARIES:
            (binaries/name).write_bytes(name.encode("ascii"))
        target = self.work/"test player"/"classic"
        desktop.bundle(target, "classic", self.work, self.work/"build")
        expected = ["QR_DESKTOP_1_1"] + [hashlib.sha256(n.encode("ascii")).hexdigest()
                                         for n in desktop.BINARIES]
        self.assertEqual((target/"build.txt").read_bytes(), ("\n".join(expected)+"\n").encode())
        self.assertEqual({f.name for f in target.iterdir()}, {"build.txt", *desktop.BINARIES})
        with self.assertRaises(FileExistsError):
            desktop.bundle(target, "classic", self.work, self.work/"build")

    def test_live_support_has_no_player_assets(self):
        vm = self.work/"io-build"/"Debug"/"baseq3"/"vm"
        vm.mkdir(parents=True)
        for name in build.MODULES:
            (vm/name).write_bytes(("fixture-" + name).encode("ascii"))
        target = self.work/"support"
        target.mkdir()
        with patch.dict(sys.modules, {"beacon": beacon, "glyphs": glyphs, "build": build}):
            desktop.live_support(target, self.work)
        sights = {f"gfx/2d/crosshair{style}.tga" for style in "abcdefghij"}
        allowed = {*sights, "default.cfg", *beacon.files(),
                   *("vm/" + name for name in build.MODULES)}
        with zipfile.ZipFile(target/"support.pk3") as archive:
            self.assertIsNone(archive.testzip())
            self.assertEqual(set(archive.namelist()), allowed)
            self.assertEqual(len(archive.infolist()), len(allowed))
            generated = glyphs.resources()
            self.assertIn(b"seta cg_drawCrosshair 1\n", archive.read("default.cfg"))
            for key in sights:
                self.assertEqual(archive.read(key), generated[key])
            self.assertEqual(len({archive.read(key) for key in sights}), 10)
            for name in build.MODULES:
                self.assertEqual(archive.read("vm/"+name), (vm/name).read_bytes())
