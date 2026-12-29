"""Synthetic checks only. Test fixtures never depend on an installation."""
from pathlib import Path
import subprocess as sp
import sys
import tempfile
import unittest
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import guard
import prep


class BoundaryTests(unittest.TestCase):
    def test_graphics_manifest(self):
        for name in ("integration/dlss.hpp",
                     "integration/latency.hpp",
                     "integration/desktop_latency.gd",
                     "tests/desktop_campaign_check.gd",
                     "integration/motion.glsl",
                     "integration/motion_pass.gd",
                     "integration/path_check.gd",
                     "integration/path_contrast_check.gd",
                     "integration/path_camera.gd",
                     "integration/path_camera_check.gd",
                     "integration/path_materials.gd",
                     "integration/path_materials_check.gd",
                     "integration/path_exposure.glsl",
                     "integration/path_present.frag",
                     "integration/path_present.gd",
                     "integration/path_present.vert",
                     "integration/path_view.gd",
                     "integration/path_view_check.gd",
                     "integration/path_scene.gd",
                     "integration/path_trace.glsl",
                     "integration/reconstruction.hpp",
                     "integration/world_atlas.gd",
                     "integration/world_atlas_check.gd",
                     "integration/world_bus.h",
                     "integration/world_extract.h",
                     "integration/world_frame.h",
                     "integration/world_lamps.h", "tests/test_world_lamps.py",
                     "integration/world_models.h",
                     "integration/world_trace.gd",
                     "tests/test_world_extract.py",
                     "tests/test_world_models.py",
                     "tests/test_world_transport.py",
                     "integration/latency_input.h",
                     "integration/reconstruction_device.hpp",
                     "integration/reconstruction_startup.hpp", "tests/test_reconstruction_startup.py",
                     "integration/path_targets.gd",
                     "integration/path_targets_check.gd",
                     "integration/provider_gpu_check.gd",
                     "tests/test_latency_input.py",
                     "tests/test_reconstruction_device.py",
                     "integration/latency_device.hpp",
                     "integration/reconstruction_images.gd",
                     "integration/reconstruction_images_check.gd",
                     "tests/test_latency_device.py",
                     "integration/path_resolve.gd",
                     "integration/path_temporal.glsl",
                     "integration/path_spatial.glsl",
                     "tests/test_path_resolve.py",
                     "integration/view_packet.hpp"):
            guard.check(name, b"source")
            self.assertRaises(ValueError, guard.check, name, b"text", "120000")
            self.assertRaises(ValueError, guard.check, name, b"MZ")
        for path in ("integration/SDK/latency.hpp", "integration/dlss.dll",
                     "integration/desktop_latency.gd.uid", "integration/desktop_latency.dll",
                     "tests/desktop_campaign_check.gd.uid",
                     "integration/world_atlas.png", "integration/world_models.h.bak",
                     "integration/world_lamps.h.bak", "tests/test_world_lamps.pyc",
                     "integration/world_frame.bin", "tests/test_world_transport.exe",
                     "integration/latency_input.dll", "integration/reconstruction_device.hpp.bak",
                     "integration/reconstruction_startup.hpp.bak", "tests/test_reconstruction_startup.dll",
                     "integration/provider_gpu_check.gd.uid", "integration/provider_gpu_check.spv",
                     "integration/provider_gpu_check.gd.bak", "integration/provider_gpu_check.png",
                     "integration/path_targets.gd.uid", "tests/test_latency_input.log",
                     "integration/latency_device.dll", "integration/reconstruction_images.bin",
                     "integration/path_contrast_check.gd.uid", "integration/path_contrast_check.gd.bak",
                     "integration/path_contrast_check.png", "integration/path_temporal.spv", "integration/path_resolve.gd.uid",
                     "integration/path_exposure.glsl.bak", "integration/path_exposure.spv",
                     "integration/path_view.gd.uid", "integration/path_present.frag.spv",
                     "integration/path_materials.gd.bak", "integration/path_camera.png",
                     "integration/motion.spv", "integration/path_scene.gd.uid",
                     "integration/quadray.nv-gpudmp", "tests/path_check.png"):
            self.assertRaises(ValueError, guard.check, path, b"text")

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()

    def test_external(self):
        self.assertEqual(prep.external("QR_TEST", {"QR_TEST": str(self.root)}), self.root)
        child = self.root / "sub"
        child.mkdir()
        for marker in (".git", ".stfolder"):
            with self.subTest(marker=marker):
                (self.root / marker).touch()
                self.assertRaises(ValueError, prep.external, "QR_TEST", {"QR_TEST": str(child)})
                (self.root / marker).unlink()

    def test_workspace_is_never_data(self):
        for path in (prep.ROOT, prep.ROOT / "tests", prep.ROOT.parent):
            self.assertRaises(ValueError, prep.external, "QR_TEST", {"QR_TEST": str(path)})

    def test_packages(self):
        base = self.root / "baseq3"
        base.mkdir()
        self.assertEqual(prep.data_status(self.root), (9, 0))
        for index in range(9):
            with zipfile.ZipFile(base / f"pak{index}.pk3", "w") as archive:
                archive.writestr("synthetic.txt", "fixture")
        self.assertEqual(prep.data_status(self.root), (0, 0))
        target = base / "pak0.pk3"
        target.write_bytes(target.read_bytes().replace(b"fixture", b"failure"))
        (base / "pak1.pk3").write_bytes(b"malformed")
        (base / "pak2.pk3").unlink()
        self.assertEqual(prep.data_status(self.root), (1, 2))

    def test_duplicate_member_does_not_hide_corruption(self):
        base = self.root / "baseq3"
        base.mkdir()
        target = base / "pak0.pk3"
        with zipfile.ZipFile(target, "w") as archive:
            archive.writestr("same", "payload")
            with self.assertWarns(UserWarning):
                archive.writestr("same", "second")
        target.write_bytes(target.read_bytes().replace(b"payload", b"invalid"))
        self.assertEqual(prep.data_status(self.root), (8, 1))

    def test_manifest(self):
        for name in ("notes.md", "docs/item.png", "tests/model.pk3", "README.md.exe",
                     "docs/../README.md", "TOOLS/PREP.PY", "keys.cfg"):
            self.assertRaises(ValueError, guard.check, name, b"example")
        for mode in ("120000", "160000", "100755"):
            self.assertRaises(ValueError, guard.check, "README.md", b"fixture", mode)
        guard.check("hooks/pre-push", b"fixture", "100755")
        self.assertRaises(ValueError, guard.check, "hooks/pre-push", b"fixture", "100644")

    def test_owner_identity(self):
        alias = b"Gevroska <Gevroska@users.noreply.github.com> 100 +0000"
        guard.identity(alias)
        self.assertRaises(ValueError, guard.identity, alias.replace(b"Gevroska", b"Person", 1))
        self.assertRaises(ValueError, guard.identity, alias.replace(b"users.noreply.github.com", b"example.org"))

    def test_native_policy(self):
        for name in ("native/host.cpp", "native/contracts.hpp", "tests/lifecycle.gd",
                     "tools/compare.py", "tests/test_compare.py", "tools/world.py", "tests/test_world.py",
                     "tests/ray.gd", "tests/shadow.glsl", "tests/lighting.gdshader", "tests/lighting.gd",
                     "tools/arena.py", "tests/test_arena.py", "tools/avatars.py", "tests/test_avatars.py",
                     "tools/glyphs.py", "tests/test_glyphs.py"):
            guard.check(name, b"// synthetic")
            for mode in ("100755", "120000", "160000"):
                self.assertRaises(ValueError, guard.check, name, b"text", mode)
            for data in (b"MZ", b"IDP3", b"PK\x03\x04", b"IBSP", b"D" + b":/private"):
                self.assertRaises(ValueError, guard.check, name, data)
        for name in ("native/tr_public.h", "native/gdextension_interface.h", "native/host.dll",
                     "native/host.cpp.cfg", "native/Host.cpp", "native/../native/host.cpp",
                     "tests/lifecycle.gd.uid", "tools/local.py", "docs/results.md",
                     "tools/compare.py.log", "tests/test_compare.py.txt", "tests/trace.csv",
                     "tools/world.bsp", "tests/world.bin", "tests/world.py", "tools/world.py.bak",
                     "tests/ray.gd.uid", "tests/shadow.glsl.import", "tests/shadow.spv", "tests/other.glsl",
                     "tests/lighting.gdshader.uid", "tests/other.gdshader", "tests/lighting.gd.uid",
                     "tools/arena.bsp", "tools/arena.aas", "tools/avatars.md3", "tests/arena.pk3",
                     "tools/glyphs.tga", "tests/glyphs.png"):
            self.assertRaises(ValueError, guard.check, name, b"text")

    def test_raster_input_policy(self):
        for name in ("integration/raster_inputs.gd", "integration/raster_guides.glsl",
                     "integration/raster_present.gd", "integration/raster_present.frag",
                     "tests/test_raster_inputs.py"):
            guard.check(name, b"source")
            for mode in ("100755", "120000", "160000"):
                self.assertRaises(ValueError, guard.check, name, b"text", mode)
            for raw in (b"MZ", b"PK\x03\x04", b"IBSP", b"IDP3", b"X" + b":/account"):
                self.assertRaises(ValueError, guard.check, name, raw)
            for suffix in (".uid", ".spv", ".bak", ".png"):
                self.assertRaises(ValueError, guard.check, name + suffix, b"text")

    def test_public_integration_policy(self):
        for name in ("integration/native.gd", "integration/common.edits",
                     "integration/COPYING", "integration/build.py", "integration/play.py"):
            guard.check(name, b"source")
            for mode in ("100755", "120000", "160000"):
                self.assertRaises(ValueError, guard.check, name, b"text", mode)
            for raw in (b"MZ", b"PK\x03\x04", b"IBSP", b"IDP3", b"X" + b":/account"):
                self.assertRaises(ValueError, guard.check, name, raw)
        for key in ("native.dll", "project.godot.uid", "engine/code/qcommon/q_shared.h",
                    "COPYING.txt", "play.py.bak", "../README.md", "data.pk3", "input.json",
                    "shader.spv", "engine.txt", "source.raw", "arena.zip", "timing.bin",
                    "gdextension_interface.h", "session.cfg", "session.png", "local.env"):
            self.assertRaises(ValueError, guard.check, "integration/" + key, b"text")

    def test_desktop_manifest(self):
        for name in ("integration/desktop.hpp", "integration/desktop.py", "integration/front.gd",
                     "integration/player.tscn", "integration/desktop_inputs.hpp",
                     "integration/desktop_boot.cpp"):
            guard.check(name, b"source")
            for mode in ("100755", "120000", "160000"):
                self.assertRaises(ValueError, guard.check, name, b"text", mode)
            for raw in (b"MZ", b"PK\x03\x04", b"IBSP", b"IDP3", b"X" + b":/account"):
                self.assertRaises(ValueError, guard.check, name, raw)
        for key in ("profile.json", "runtime.exe", "game.pck", "source.zip", "content.pk3",
                    "player_hashes.h", "runtime_hashes.h", "desktop_boot.exe", "desktop.sha256",
                    "settings.cfg", "desktop.hpp.bak", "desktop.gd.uid"):
            self.assertRaises(ValueError, guard.check, "integration/" + key, b"text")

    def test_campaign_manifest(self):
        for name in ("integration/catalog.hpp", "integration/standings.h", "integration/campaign.gd",
                     "integration/campaign.edits", "integration/campaign_check.gd", "tests/test_catalog.py", "tests/test_standings.py"):
            guard.check(name, b"source")
            self.assertRaises(ValueError, guard.check, name, b"text", "120000")
            self.assertRaises(ValueError, guard.check, name, b"IBSP")
        for path in ("arenas.txt", "real.arena", "campaign.gd.uid", "slot.json", "state.cfg",
                     "catalog.json", "preview.jpg", "capture.dm_68", "results.csv"):
            self.assertRaises(ValueError, guard.check, "integration/" + path, b"text")

    def test_skirmish_manifest(self):
        for name in ("integration/skirmish.hpp", "integration/skirmish.gd",
                     "integration/skirmish_check.gd", "tests/test_skirmish.py",
                     "integration/rotation_check.gd", "tests/test_rotation.py"):
            guard.check(name, b"source")
            self.assertRaises(ValueError, guard.check, name, b"text", "120000")
            self.assertRaises(ValueError, guard.check, name, b"IDP3")
        for path in ("bots.txt", "roster.bot", "roster.json", "skirmish.gd.uid",
                     "rotation_check.gd.uid", "rotation.json", "cycle.cfg",
                     "skirmish.hpp.bak", "bot.aas", "script.cfg", "portrait.tga"):
            self.assertRaises(ValueError, guard.check, "integration/" + path, b"text")

    def test_peer_manifest(self):
        for name in ("integration/peer.hpp", "tests/test_peer.py",
                     "integration/peer_content.hpp", "tests/test_peer_content.py",
                     "integration/lan.gd", "integration/lan_check.gd", "integration/lan_socket.hpp",
                     "integration/hud_layout.gd", "integration/hud_render_check.gd",
                     "integration/hud_layout_check.gd",
                     "integration/lan_exchange.hpp", "tests/test_lan_socket.py",
                     "integration/pair_packet.h", "integration/pair_bus.h",
                     "tests/test_pair_packet.py", "tests/test_pair_bus.py"):
            guard.check(name, b"source")
            self.assertRaises(ValueError, guard.check, name, b"text", "120000")
            self.assertRaises(ValueError, guard.check, name, b"PK\x03\x04")
        for path in ("integration/peer.hpp.bak", "integration/peers.txt", "tests/peer.bin",
                     "tests/test_peer.pyc", "integration/peer_content.hpp.bak",
                     "integration/hud_layout.gd.uid", "integration/hud_layout_check.gd.bak",
                     "integration/hud_render_check.gdc", "integration/hud.png",
                     "integration/lan.gd.import", "tests/test_lan_socket.pyc", "integration/lan_socket.hpp.bak",
                     "integration/pair_packet.h.old", "integration/pair_bus.h.bak",
                     "tests/test_pair_packet.pyc", "tests/test_pair_bus.pyc", "integration/pair_dump.bin",
                     "tests/test_peer_content.pyc", "tests/identity.txt", "integration/server.cfg", "integration/lan.json"):
            self.assertRaises(ValueError, guard.check, path, b"text")

    def test_demo_manifest(self):
        for name in ("integration/demo_store.hpp", "tests/test_demo_store.py"):
            guard.check(name, b"source")
            self.assertRaises(ValueError, guard.check, name, b"text", "120000")
            self.assertRaises(ValueError, guard.check, name, b"PK\x03\x04")
        for path in ("integration/demo_store.hpp.bak", "integration/demo_store.cpp",
                     "integration/replay.dm_71", "tests/recording.dm_68",
                     "integration/demos/clip.dm_71", "tests/demo.receipt"):
            self.assertRaises(ValueError, guard.check, path, b"text")

    def test_player_manifest(self):
        for name in ("players.gd", "players_check.gd", "slots.gd", "slots_check.gd"):
            guard.check("integration/" + name, b"source")
            self.assertRaises(ValueError, guard.check, "integration/" + name, b"text", "120000")
            self.assertRaises(ValueError, guard.check, "integration/" + name, b"MZfixture")
        for path in ("players.json", "profile-free-0.a.json", "slots.gd.uid", "name.cfg", "players.gd.bak"):
            self.assertRaises(ValueError, guard.check, "integration/" + path, b"text")

    def test_preview_manifest(self):
        for name in ("arena_menu.gd", "preview.gd", "preview_check.gd"):
            guard.check("integration/" + name, b"source")
            self.assertRaises(ValueError, guard.check, "integration/" + name, b"source", "120000")
            self.assertRaises(ValueError, guard.check, "integration/" + name, b"MZfixture")
        for name in ("preview.jpg", "levelshots/test.tga", "preview.gd.uid", "arena_menu.gd.bak"):
            self.assertRaises(ValueError, guard.check, "integration/" + name, b"text")

    def test_binding_manifest(self):
        for name in ("bindings.gd", "bindings_check.gd", "controls.gd", "controls_check.gd"):
            guard.check("integration/" + name, b"source")
            self.assertRaises(ValueError, guard.check, "integration/" + name, b"source", "120000")
            self.assertRaises(ValueError, guard.check, "integration/" + name, b"PK\x03\x04")
        for name in ("bindings-live-7.b.json", "controls.cfg", "controls.gd.uid", "bindings.gd.bak"):
            self.assertRaises(ValueError, guard.check, "integration/" + name, b"text")

    def test_calibration_manifest(self):
        for name in ("calibration.gd", "calibration_check.gd"):
            guard.check("integration/" + name, b"source")
            self.assertRaises(ValueError, guard.check, "integration/" + name, b"source", "120000")
            self.assertRaises(ValueError, guard.check, "integration/" + name, b"MZfixture")
        for path in ("calibration.json", "calibration.gd.uid", "calibration.png", "calibration_check.gd.bak"):
            self.assertRaises(ValueError, guard.check, "integration/" + path, b"text")

    def test_console_manifest(self):
        for name in ("commands.gd", "commands_check.gd", "console.gd", "console_check.gd"):
            guard.check("integration/" + name, b"source")
            self.assertRaises(ValueError, guard.check, "integration/" + name, b"source", "120000")
            self.assertRaises(ValueError, guard.check, "integration/" + name, b"PK\x03\x04fixture")
        for path in ("console.gd.uid", "commands.gd.bak", "console-history.txt", "console.log",
                     "autoexec.cfg", "commands.cfg", "console.json", "console_check.gd.old"):
            self.assertRaises(ValueError, guard.check, "integration/" + path, b"text")

    def test_content_manifest(self):
        for path in ("integration/content.gd", "integration/content_check.gd",
                     "integration/runtime_check.hpp", "tests/test_runtime_check.py"):
            guard.check(path, b"source")
            self.assertRaises(ValueError, guard.check, path, b"source", "120000")
            self.assertRaises(ValueError, guard.check, path, b"MZfixture")
        for path in ("content.cfg", "content.gd.uid", "runtime_hashes.h", "runtime_check.hpp.old",
                     "classic-inputs.v1", "live-inputs.v1", "build.txt", "support.pk3", "inventory.json"):
            self.assertRaises(ValueError, guard.check, "integration/" + path, b"text")

    def test_audio_manifest(self):
        for name in ("sound.gd", "sound_check.gd", "sound_output.hpp", "sound_session.hpp"):
            guard.check("integration/" + name, b"source")
            self.assertRaises(ValueError, guard.check, "integration/" + name, b"source", "120000")
            self.assertRaises(ValueError, guard.check, "integration/" + name, b"MZfixture")
        for path in ("audio.a.json", "audio.b.json.tmp-77", "output.cfg", "sound.gd.uid",
                     "sound.wav", "SDL2.dll", "SDL_audio.h", "sound_output.hpp.bak"):
            self.assertRaises(ValueError, guard.check, "integration/" + path, b"text")

    def test_video_manifest(self):
        for name in ("display.gd", "video.gd", "video_session.gd", "video_platform.gd",
                     "video_check.gd", "display_check.gd", "dlss_model.gd", "dlss_page.gd",
                     "dlss_model_check.gd", "dlss_page_check.gd"):
            guard.check("integration/" + name, b"source")
            self.assertRaises(ValueError, guard.check, "integration/" + name, b"source", "120000")
            self.assertRaises(ValueError, guard.check, "integration/" + name, b"MZfixture")
        for path in ("display.a.json", "display.b.json.tmp-77", "video.cfg", "video.gd.uid", "video.png",
                     "dlss.a.json", "dlss.b.json", "dlss_page.gd.uid", "dlss_model.bin", "nvngx_dlss.dll"):
            self.assertRaises(ValueError, guard.check, "integration/" + path, b"text")

    def test_appearance_manifest(self):
        for path in ("integration/appearance.hpp", "integration/appearance.gd",
                     "integration/appearance_check.gd", "tests/test_appearance.py",
                     "integration/pose_mesh.gd", "integration/pose_mesh_check.gd",
                     "integration/pose_config.gd", "integration/pose_config_check.gd",
                     "integration/pose_paint.hpp", "integration/pose_view.gd", "integration/pose_view_check.gd"):
            guard.check(path, b"source")
            self.assertRaises(ValueError, guard.check, path, b"source", "120000")
            self.assertRaises(ValueError, guard.check, path, b"MZfixture")
        for path in ("appearance-classic-0.a.json", "appearance.gd.uid", "appearance.gd.bak",
                     "integration/pose_view.gd.uid", "integration/pose_mesh.gd.bak",
                     "integration/pose_config.cfg", "integration/icon_default.tga", "models/players/probe/lower.md3", "upper_default.skin"):
            self.assertRaises(ValueError, guard.check, path, b"text")

    def test_setup_manifest(self):
        for name in ("integration/setup.gd", "integration/setup_check.gd", "integration/preferences.gd",
                     "integration/preferences.hpp", "tests/test_preferences.py"):
            guard.check(name, b"source")
            self.assertRaises(ValueError, guard.check, name, b"text", "120000")
            self.assertRaises(ValueError, guard.check, name, b"MZfixture")
        for path in ("setup-classic-0.a.json", "setup.gd.uid", "setup.cfg", "preferences.hpp.bak"):
            self.assertRaises(ValueError, guard.check, "integration/" + path, b"text")

    def test_disguised_content(self):
        guard.check("README.md", b"Asset-free instructions")
        for payload in (b"MZtext", b"PK\x03\x04", b"\x00", b"\xff", b"IDP3",
                        b"Z" + b":/private", b"version https://" + b"git-lfs.github.com/spec/v1",
                        b"-----BEGIN " + b"PRIVATE KEY-----", b"ghp_" + b"A" * 36,
                        b"cookie" + b": value", b"A" * 160, b" " * (guard.MAX_SIZE + 1)):
            self.assertRaises(ValueError, guard.check, "README.md", payload)

    def test_index_and_deleted_history(self):
        def git(*args):
            sp.run(["git", "-c", "user.name=Gevroska", "-c", "user.email=Gevroska@users.noreply.github.com",
                    "-c", "commit.gpgsign=false", "-c", "core.hooksPath=disabled-hooks",
                    *args], cwd=self.root, check=True, stdout=sp.PIPE, stderr=sp.PIPE)
        git("init", "-q")
        file = self.root / "README.md"
        file.write_text("clean\n")
        git("add", "README.md")
        self.assertEqual(guard.audit(self.root), (1, 0))
        file.write_bytes(b"IBSPfake")
        git("add", "README.md")
        file.write_text("clean again\n")
        self.assertRaises(ValueError, guard.audit, self.root)
        git("commit", "-m", "Synthetic negative test")
        git("add", "README.md")
        git("commit", "-m", "Replacement")
        with self.assertRaisesRegex(ValueError, "signature"):
            guard.audit(self.root)


if __name__ == "__main__":
    unittest.main()
