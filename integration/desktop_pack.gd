# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

func _initialize() -> void:
    var pack := PCKPacker.new()
    var args := OS.get_cmdline_user_args()
    if args.size() != 1 or pack.pck_start(args[0]) != OK:
        quit(1)
        return
    for name in [".godot/global_script_class_cache.cfg", "project.godot", "desktop.gd",
            "player.tscn", "front.gd", "campaign.gd", "skirmish.gd", "lan.gd", "players.gd", "appearance.gd", "pose_mesh.gd", "pose_config.gd", "pose_view.gd", "slots.gd", "preferences.gd", "setup.gd", "commands.gd", "console.gd", "bindings.gd", "controls.gd", "display.gd", "video.gd", "video_session.gd", "video_platform.gd", "sound.gd", "content.gd", "calibration.gd", "arena_menu.gd", "preview.gd", "profile.gd", "match.gd", "native.gdextension",
            "native_render.gd", "native_pipeline.gd", "hud_layout.gd", "scene.vert", "scene.frag",
            "native_trace.gd", "native_trace.glsl", "lighting.gdshader"]:
        var path: String = "res://" + name
        if pack.add_file(path, ProjectSettings.globalize_path(path)) != OK:
            quit(2)
            return
    if pack.flush() != OK:
        quit(3)
        return
    print("QR_PACK_OK")
    quit(0)
