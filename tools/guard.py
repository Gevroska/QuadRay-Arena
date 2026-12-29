"""Fail closed on unexpected staged or historical content in the reviewed tree."""
import argparse
from pathlib import Path
import re
import subprocess as sp
import sys

ROOT = Path(__file__).resolve().parents[1]
ALLOW = frozenset("""
.gitattributes .gitignore LICENSE README.md AGENTS.md
docs/feasibility.md docs/plan.md docs/rights.md docs/launch.md docs/setup.md
hooks/pre-commit hooks/pre-push
tools/pins.json tools/prep.py tools/guard.py
tests/probe.c tests/probe.gd tests/test_prep.py
docs/boundary.md tools/boundary.py tools/profiles.py tests/test_boundary.py
native/contracts.hpp native/host.cpp native/replay.cpp native/queries.cpp
native/extension.cpp tests/lifecycle.gd
tools/compare.py tests/test_compare.py
tools/world.py tests/test_world.py
tests/ray.gd tests/shadow.glsl tests/lighting.gdshader tests/lighting.gd
tools/arena.py tests/test_arena.py tools/avatars.py tests/test_avatars.py
tools/glyphs.py tests/test_glyphs.py
integration/COPYING integration/NOTICE.md integration/README.md
integration/arena47.gd integration/baseline.edits integration/beacon.py
integration/build.py integration/common.edits integration/compare_replay.py
integration/compare_pair.ps1 integration/dynamic.gd integration/dynamic.glsl
integration/free.edits integration/free.gd integration/freepack.py
integration/fx.cpp integration/fx.gd integration/fx.gdextension
integration/fx.h integration/fx_bus.h integration/inputs.py
integration/integrity.py integration/live.edits integration/livepack.py
integration/menu.py integration/native.cpp integration/native.edits
integration/native.gd integration/native.gdextension integration/native_bus.h
integration/raster_inputs.gd integration/raster_guides.glsl tests/test_raster_inputs.py
integration/raster_present.gd integration/raster_present.frag
integration/native_pipeline.gd integration/native_render.gd integration/native_trace.gd
integration/hud_layout.gd integration/hud_layout_check.gd integration/hud_render_check.gd
integration/native_trace.glsl integration/play.cpp integration/play.gd
docs/dlss.md docs/latency.md docs/scene.md
integration/dlss.hpp integration/latency.hpp integration/motion.glsl
integration/path_camera.gd integration/path_camera_check.gd integration/path_materials.gd
integration/path_materials_check.gd integration/path_present.frag integration/path_present.gd
integration/path_exposure.glsl integration/path_present.vert integration/path_view.gd integration/path_view_check.gd
integration/motion_pass.gd integration/path_check.gd integration/path_contrast_check.gd integration/path_scene.gd
integration/path_trace.glsl integration/reconstruction.hpp integration/view_packet.hpp
tests/test_dlss.py tests/test_latency.py tests/test_path_trace.py tests/test_path_resolve.py
integration/path_resolve.gd integration/path_spatial.glsl integration/path_temporal.glsl
integration/latency_input.h integration/reconstruction_device.hpp
integration/reconstruction_startup.hpp tests/test_reconstruction_startup.py
integration/path_targets.gd integration/path_targets_check.gd integration/provider_gpu_check.gd
tests/test_latency_input.py tests/test_reconstruction_device.py
integration/latency_device.hpp tests/test_latency_device.py
integration/reconstruction_images.gd integration/reconstruction_images_check.gd
integration/world_atlas.gd integration/world_atlas_check.gd integration/world_bus.h
integration/world_extract.h integration/world_frame.h
integration/world_lamps.h tests/test_world_lamps.py
integration/world_models.h integration/world_trace.gd
tests/test_world_extract.py tests/test_world_models.py tests/test_world_transport.py
tests/test_reconstruction.py tests/test_view_packet.py
integration/play.gdextension integration/play.py integration/play_bus.h
integration/project.godot integration/qr_bus.h integration/scene.frag
integration/scene.vert tests/test_integration.py
integration/desktop.py integration/desktop.gd integration/desktop.hpp
integration/front.gd integration/profile.gd integration/desktop_inputs.hpp
integration/player.tscn integration/ui_check.gd integration/desktop_pack.gd
integration/desktop_latency.gd tests/desktop_campaign_check.gd
integration/desktop_boot.cpp
tests/test_desktop.py
integration/catalog.hpp integration/standings.h integration/campaign.gd
integration/campaign_check.gd integration/campaign.edits tests/test_catalog.py tests/test_standings.py
integration/skirmish.hpp integration/skirmish.gd integration/skirmish_check.gd tests/test_skirmish.py
integration/rotation_check.gd tests/test_rotation.py
integration/peer.hpp tests/test_peer.py
integration/peer_content.hpp tests/test_peer_content.py
integration/lan.gd integration/lan_check.gd
integration/lan_socket.hpp integration/lan_exchange.hpp tests/test_lan_socket.py
integration/pair_packet.h integration/pair_bus.h tests/test_pair_packet.py tests/test_pair_bus.py
integration/appearance.hpp integration/appearance.gd integration/appearance_check.gd tests/test_appearance.py
integration/pose_mesh.gd integration/pose_mesh_check.gd
integration/pose_config.gd integration/pose_config_check.gd
integration/pose_paint.hpp integration/pose_view.gd integration/pose_view_check.gd
integration/players.gd integration/players_check.gd integration/slots.gd integration/slots_check.gd
integration/arena_menu.gd integration/preview.gd integration/preview_check.gd
integration/bindings.gd integration/bindings_check.gd integration/controls.gd integration/controls_check.gd
integration/preferences.gd integration/preferences.hpp integration/setup.gd integration/setup_check.gd tests/test_preferences.py
integration/calibration.gd integration/calibration_check.gd
integration/commands.gd integration/commands_check.gd integration/console.gd integration/console_check.gd
integration/display.gd integration/video.gd integration/video_session.gd integration/video_platform.gd
integration/video_check.gd integration/display_check.gd
integration/dlss_model.gd integration/dlss_model_check.gd integration/dlss_page.gd integration/dlss_page_check.gd
integration/sound.gd integration/sound_check.gd integration/sound_output.hpp integration/sound_session.hpp
integration/content.gd integration/content_check.gd integration/runtime_check.hpp tests/test_runtime_check.py
integration/demo_store.hpp tests/test_demo_store.py
""".split())
MAX_SIZE = 128 * 1024
OWNER = re.compile(rb"Gevroska <(?:[0-9]+\+)?Gevroska@users\.noreply\.github\.com> [0-9]+ [+-][0-9]{4}")
SUSPICIOUS = re.compile(
    r"(?i)(?:\b[a-z]:[\\/]|\\\\[\w.-]+\\|/(?:home|users|mnt)/[^/\s]+/|"
    r"-----BEGIN [\w ]*PRIVATE KEY|github_pat_[\w]+|gh[pousr]_[\w]{20,}|"
    r"https?://[^/\s]+:[^/\s]+@|[?&](?:token|signature|x-amz-signature|sig)=|"
    r"(?m:^\s*(?:authorization|cookie|set-cookie|rconpassword|password|cl_cdkey|"
    r"api[_-]?key|access[_-]?token|secret|seta\s+\w+)\s*[:= \t]\s*\S+)|"
    r"version https?://git-lfs\.github\.com/spec/|[A-Za-z0-9+/]{120,}={0,2})"
)


def check(name, data, mode="100644"):
    if name not in ALLOW or mode != ("100755" if name.startswith("hooks/") else "100644"):
        raise ValueError("Unapproved path or Git object type.")
    if len(data) > MAX_SIZE or data.startswith((b"MZ", b"PK\x03\x04", b"7z\xbc\xaf", b"IBSP", b"IDP3")):
        raise ValueError("Unexpected size or file signature.")
    try:
        body = data.decode("utf-8")
    except UnicodeError:
        raise ValueError("Expected UTF-8 text.") from None
    if any(ord(c) < 32 and c not in "\r\n\t" for c in body) or SUSPICIOUS.search(body):
        raise ValueError("Possible private content or binary data.")


def git(root, *args, data=None):
    return sp.run(["git", "--no-replace-objects", *args], cwd=root, input=data,
                  stdout=sp.PIPE, stderr=sp.PIPE, check=True).stdout


def identity(value):
    if not OWNER.fullmatch(value):
        raise ValueError("Unexpected preparation identity. Check the author and committer privately.")


def audit(root, push=None):
    if git(root, "rev-parse", "--is-shallow-repository").strip() != b"false":
        raise ValueError("Use full history.")
    if push and git(root, "rev-parse", "--verify", "HEAD").decode().strip() != push:
        raise ValueError("Unexpected push object.")
    blobs = set()

    def inspect(entries, staged=False):
        paths = set()
        for row in entries.split(b"\0"):
            if not row:
                continue
            info, raw = row.split(b"\t", 1)
            mode, kind, oid = info.decode("ascii").split()
            if staged:
                kind, oid = oid, kind
            name = raw.decode("utf-8")
            if kind != ("0" if staged else "blob") or name in paths:
                raise ValueError("Conflicting stages or non-file entry.")
            check(name, b"", mode)
            paths.add(name)
            blobs.add((name, oid, mode))
        return paths

    index = inspect(git(root, "ls-files", "-s", "-z"), staged=True)
    commits = git(root, "rev-list", "--all", *([push] if push else [])).splitlines()
    for commit in commits:
        oid = commit.decode("ascii")
        tree = inspect(git(root, "ls-tree", "-r", "-z", oid))
        headers, message = git(root, "cat-file", "commit", oid).split(b"\n\n", 1)
        for field in (b"author ", b"committer "):
            entries = [line[len(field):] for line in headers.splitlines() if line.startswith(field)]
            if len(entries) != 1:
                raise ValueError("Missing or repeated commit identity.")
            identity(entries[0])
        check("README.md", message)
        if push == oid and tree != ALLOW:
            raise ValueError("Incomplete preparation tree.")
    if push and (index != ALLOW or git(root, "status", "--porcelain", "--untracked-files=normal")):
        raise ValueError("Use a clean reviewed checkout.")
    items = sorted(blobs)
    if items:
        request = "".join(oid + "\n" for _, oid, _ in items).encode()
        stats = git(root, "cat-file", "--batch-check", data=request).splitlines()
        if len(stats) != len(items) or any(row.split()[1] != b"blob" or
                                          int(row.split()[2]) > MAX_SIZE for row in stats):
            raise ValueError("Unexpected blob type or size.")
        payload = git(root, "cat-file", "--batch", data=request)
        offset = 0
        for (name, oid, mode), header in zip(items, stats):
            if not payload.startswith(header + b"\n", offset):
                raise ValueError("Inconsistent object data.")
            start = offset + len(header) + 1
            offset = start + int(header.split()[2]) + 1
            try:
                check(name, payload[start:offset - 1], mode)
            except ValueError as exc:
                raise ValueError(f"{name} {oid[:10]} rejected. {exc}") from None
    return len(index), len(commits)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--push")
    parser.add_argument("--commit", action="store_true")
    args = parser.parse_args()
    try:
        if args.commit:
            for key in ("GIT_AUTHOR_IDENT", "GIT_COMMITTER_IDENT"):
                identity(git(ROOT, "var", key).strip())
        files, revisions = audit(ROOT, args.push)
        print(f"Guard passed for {files} indexed paths and {revisions} reachable commits.")
    except (ValueError, OSError, sp.CalledProcessError) as error:
        sys.exit(str(error) if type(error) is ValueError else "Git audit failed.")
