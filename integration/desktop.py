# SPDX-License-Identifier: GPL-2.0-or-later
"""Build a private standalone Windows player candidate in an empty external folder."""
import argparse
import hashlib
from pathlib import Path
import shutil
import tempfile
import zipfile

from build import HERE, ROOT, BINARIES, PINS, run, source
from inputs import child, external, require
from integrity import check_build
from play import select_build, project_files

TEMPLATES = "Godot_v4.8-stable_export_templates.tpz"
TEMPLATE_HASH = "b8469c093e25fab3b78c8e3e12474cd962550116ba363eac7bb83adc9c730c78"
NAMES = ("classic", "free", "live")
SDL_HASH = "490fd069834f308c7ec168f0c29de8d20e1b4914e14de690414874a8697296fb"


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def live_support(folder, lab):
    """Build the support archive from our own UI and bot code plus the external QVMs."""
    import beacon
    import glyphs
    from build import MODULES
    files = beacon.files()
    files["scripts/bots.txt"] = files["scripts/bots.txt"].replace(b"relay/default", b"visor/default")
    files["default.cfg"] = (b"seta model sarge/default\nseta headmodel sarge/default\n"
                            b"seta bot_nochat 1\nseta s_musicvolume 0\nseta com_blood 0\n"
                            b"seta cg_draw3dIcons 0\nseta cg_drawCrosshair 1\n")
    # The module indexes ten shaders modulo ten. Style 1 requests b.
    generated = glyphs.resources()
    for style in "abcdefghij":
        key = f"gfx/2d/crosshair{style}.tga"
        files[key] = generated[key]
    for name in MODULES:
        files["vm/"+name] = (lab/"io-build"/"Debug"/"baseq3"/"vm"/name).read_bytes()
    with zipfile.ZipFile(folder / "support.pk3", "x", compression=zipfile.ZIP_DEFLATED) as z:
        for key, value in sorted(files.items()):
            z.writestr(zipfile.ZipInfo(key), value, compress_type=zipfile.ZIP_DEFLATED)


def bundle(folder, mode, lab, build):
    folder.mkdir(parents=True)
    release = build / (mode+"-native") / "out" / "RelWithDebInfo"
    for name in BINARIES:
        shutil.copyfile(release/name, folder/name)
    if mode == "free":
        import freepack
        freepack.pack(folder/"generated", lab, build, "native")
        (folder/"generated"/"relay.pk3").rename(folder/"support.pk3")
        (folder/"generated").rmdir()
    elif mode == "live":
        live_support(folder, lab)
    names = list(BINARIES) + (["support.pk3"] if mode != "classic" else [])
    hashes = [digest(folder/name) for name in names]
    version = "QR_DESKTOP_1_"+str(NAMES.index(mode)+1)
    (folder/"build.txt").write_text("\n".join([version]+hashes)+"\n", encoding="ascii", newline="\n")


# Static closure of the path renderer. No editor tests or external plugins.
PATH_FILES = ("raster_inputs.gd", "raster_guides.glsl", "raster_present.gd", "raster_present.frag", "path_targets.gd", "reconstruction_images.gd", "path_view.gd", "path_camera.gd",
              "path_materials.gd", "path_present.gd", "path_present.vert", "path_present.frag",
              "motion_pass.gd", "motion.glsl", "path_resolve.gd", "path_temporal.glsl",
              "path_spatial.glsl", "world_atlas.gd", "world_trace.gd", "path_scene.gd",
              "path_trace.glsl", "path_exposure.glsl")


def match_adapter(text):
    """Reuse the tested scene transport as a child Node of the desktop shell."""
    def edit(old, new):
        nonlocal text
        require(text.count(old) == 1, "Match adapter anchor changed.")
        text = text.replace(old, new)
    # The desktop has no diagnostic transport or external probe script.
    edit('var world_probe: Variant = null\n', '')
    edit("    if OS.get_environment(\"QR_PATH_VIEW\") == \"1\":\n        var candidate: Variant = load(\"res://path_view.gd\").new()\n        if candidate.available(RenderingServer.get_rendering_device()):\n            renderer.path_view = candidate\n        else:\n            print(\"QR_PATH_FALLBACK unsupported\")\n    elif OS.get_environment(\"QR_TRACE_WORLD\") == \"1\":\n        world_probe = load(\"res://world_trace.gd\").new()\n", """    if selected == "path" and world_attached:
        var candidate := preload("res://path_view.gd").new()
        if candidate.available(RenderingServer.get_rendering_device()):
            candidate.raw_path = raw_path
            candidate.path_vertices = 1 + bounces
            candidate.path_samples = path_samples
            candidate.reflection_depth = reflection_depth
            candidate.shadow_samples = shadow_samples
            candidate.gi_depth = gi_depth
            candidate.dynamic_samples = dynamic_samples
            candidate.emissive_samples = emissive_samples
            candidate.direct_samples = direct_samples
            candidate.trace_limit = trace_limit
            candidate.desktop = true
            candidate.bind_launch(reconstruction_plan, path_provider_factory)
            renderer.path_view = candidate
    elif selected in ["faithful", "enhanced", "rt"] and not world_attached:
        renderer.raster_sr = preload("res://path_view.gd").new().bind_raster(
                reconstruction_plan, selected, raster_provider_factory,
                preload("res://raster_inputs.gd").new(), preload("res://raster_present.gd").new())
""")
    edit("    if world_probe != null and has_camera:\n        world_probe.submit(b, end)\n", '')
    edit("extends SceneTree", """extends Node
var root: Window
const Latency := preload("res://desktop_latency.gd")
var latency: Latency
var frame_cap := Callable()
var suspended := false
var automated := false
var selected := "faithful"
var reconstruction_plan: Dictionary = {}
var path_provider_factory: Callable
var raster_provider_factory: Callable
var raw_path := false
var bounces := 3
var path_samples := 1
var reflection_depth := 4
var shadow_samples := 1
var gi_depth := 3
var dynamic_samples := 1
var emissive_samples := 1
var direct_samples := 1
var trace_limit := Vector2i(1280, 720)
var output_size := Vector2i.ZERO
var world_attached := false
var path_status := "WAITING"
var traced_frames := 0
var fallback_frames := 0
var fallback_run := 0
var peak_fallback := 0

func trace_verified() -> bool:
    # The short check permits at most one raster fallback per 100 cameras.
    return (traced_frames >= 100 and peak_fallback < 100 and fallback_run < 8
            and fallback_frames * 99 <= traced_frames)
var path_note: Label

func show_path_status() -> void:
    # A rejected camera uses the native raster draw. Avoid flashing the
    # warning on transient gaps and remove it when tracing recovers.
    if fallback_run < 8:
        if path_note: path_note.hide()
        return
    if not path_note:
        path_note = Label.new()
        path_note.mouse_filter = Control.MOUSE_FILTER_IGNORE
        path_note.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
        path_note.add_theme_color_override("font_outline_color", Color.BLACK)
        path_note.add_theme_constant_override("outline_size", 5)
        path_note.text = "Path tracing unavailable. Using Faithful."
        add_child(path_note)
        path_note.set_anchors_and_offsets_preset(Control.PRESET_CENTER_TOP)
    path_note.show()

signal close_requested(code: int)
signal menu_requested()
signal restart_requested()
signal quit_requested()
var training_test := false
var training_match := false
var training_eye := Vector2.ZERO
var training_started_ms := 0
var training_sample_ms := 0
var training_turn_ms := 0
var training_reported := false
var training_cue_seen := false
var training_stalls := 0
var training_fire := false
var training_jump := false

# Full offline training checks only. Classic briefly draws a name at logical
# y=170 when the crosshair passes over an opponent. Use this fading cue to
# fire a burst. Never read the name, inspect entities or infer a hit.
func training_cue(b: PackedByteArray, end: int) -> bool:
    var start := 64 + b.decode_u32(8)
    # Native draws append vertices in order. Never scan a vertex twice,
    # even if a malformed draw repeats an earlier range. A busy scoreboard
    # or chat window can precede the cue with hundreds of unrelated glyphs.
    var next_vertex := 0
    for p in range(start, end, 144):
        if b.decode_u32(p + 92) != 2 or b.decode_u32(p + 140) != HudLayout.TEXT: continue
        var offset := b.decode_float(p + 72)
        var count := b.decode_u32(p + 112)
        if (not is_finite(offset) or offset < next_vertex or offset != floorf(offset)
                or not count or count % 6 or offset + count > (start - 64) / 32): continue
        next_vertex = int(offset) + count
        for first in range(int(offset), next_vertex, 6):
            var alpha := b[64 + first * 32 + 31]
            if alpha < 120 or alpha > 128: continue
            var box := HudLayout._quad(b, first)
            if (box.size.is_equal_approx(Vector2(24, 18))
                    and absf(box.position.y - 191.25) < 0.1
                    and absf(box.get_center().x - 480.0) <= 24.0):
                return true
    return false

# One input decision per fresh camera. Use elapsed milliseconds, with no
# catch-up turns after a slow frame. The host releases keys on death and
# clears entered on respawn. The short verification route stays scripted.
func training_frame(b: PackedByteArray, end: int, now: int) -> void:
    if (not automated or not training_match or suspended or camera_epoch <= 0
            or submitted_epoch != camera_epoch): return
    var eye := Vector2(b.decode_float(end), b.decode_float(end + 4))
    if not eye.is_finite(): return
    if not entered:
        entered = true
        training_started_ms = now
        training_sample_ms = now
        training_turn_ms = now + 2500
        training_stalls = 0
        training_eye = eye
        training_fire = false
        training_jump = false
        emit_packet(1, 1, 1)
    var age := now - training_started_ms
    var cue := training_cue(b, end)
    if cue and not training_cue_seen:
        training_cue_seen = true
        print("QR_TRAINING_CUE_SEEN")
    var fire := age < 350 or cue
    if fire != training_fire:
        training_fire = fire
        emit_packet(1, 8, int(fire))
        if fire and age >= 350 and not training_reported:
            training_reported = true
            print("QR_TRAINING_CUE_BURST")
    var jump := not cue and age % 1400 >= 600 and age % 1400 < 820
    if jump != training_jump:
        training_jump = jump
        emit_packet(1, 5, int(jump))
    if now - training_sample_ms >= 450:
        # Running covers about 144 units per interval. Ignore eye bob,
        # vertical jumps and small lateral slides into a wall.
        var blocked := now - training_sample_ms <= 900 and eye.distance_to(training_eye) < 32.0
        training_eye = eye
        training_sample_ms = now
        training_stalls = training_stalls + 1 if blocked and not cue else 0
        if training_stalls:
            # At the disposable profile's default sensitivity, about 95
            # degrees for a wall and 145 for a second obstruction.
            emit_packet(2, 1440 if training_stalls == 1 else 2200, 0)
            training_turn_ms = now + 900
    if cue:
        training_turn_ms = now + 200
    elif now >= training_turn_ms:
        emit_packet(2, 45, 0)
        training_turn_ms = now + 100
var binding_test := false
var live_test := false
var demo_input: Callable
var camera_epoch := 0
var paused_epoch := 0:
    set(value):
        if value != paused_epoch: _paused_view.clear()
        paused_epoch = value
var _paused_view := []

# A confirmed campaign pause freezes the world behind the live menu. Draw
# once on entry and after a view change. Keep receiving packets and running
# preparation checks. Normal history rules handle the real gap on resume.
func retain_paused_view(snapshot: Dictionary, uploading: bool) -> bool:
    if (paused_epoch <= 0 or paused_epoch != camera_epoch or not suspended
            or selected != "path" or raw_path or path_status != "TRACED" or uploading
            or snapshot.has("error") or snapshot.get("epoch", 0) != paused_epoch
            or snapshot.get("time_ms", 0) <= 0 or snapshot.get("continuity", 0) <= 0):
        _paused_view.clear()
        return false
    var view := [snapshot.time_ms, snapshot.continuity, snapshot.camera, snapshot.planes, snapshot.revision]
    if view == _paused_view: return true
    _paused_view = view
    return false

var submitted_epoch := 0
var scaling_route := ""
var scaling_sizes := Vector4i.ZERO
func quit(code: int) -> void:
    set_process(false)
    call_deferred("emit_signal", "close_requested", code)
""")
    edit("func _initialize() -> void:", "func _ready() -> void:\n    root = get_window()")
    edit("func _finalize() -> void:", "func retire() -> void:\n    if latency: latency.close()\n    set_process(false)")
    edit("root.add_child(screen)", "add_child(screen)")
    edit("renderer.init.bind(completed)", "renderer.init.bind(completed, root.size if output_size == Vector2i.ZERO else output_size)")
    edit('if GDExtensionManager.load_extension("res://native.gdextension") != GDExtensionManager.LOAD_STATUS_OK or not ClassDB.class_exists("ArenaTransport"):',
         'if not ClassDB.class_exists("ArenaTransport"):')
    # A path match owns its view for the entire session. These diagnostic
    # hotkeys must not silently switch off the selected renderer mid-match.
    edit("and event.keycode in [KEY_F6, KEY_F7, KEY_F8]:",
         'and renderer.raster_sr == null and selected != "path" and event.keycode in [KEY_F6, KEY_F7, KEY_F8]:')
    edit('set_mode(OS.get_environment("QR_PRESET"))', 'set_mode("faithful" if selected == "path" else selected)')
    edit('print("QR_PRESET ",mode)', 'print("QR_PRESET ", selected if selected == "path" else mode)')
    edit('validating = "--exercise" in OS.get_cmdline_user_args()', 'validating = false')
    edit('func handle(event: InputEvent) -> void:', '''func handle(event: InputEvent) -> void:
    if suspended: return
    if demo_input.is_valid() and demo_input.call(event): return
    if event is InputEventKey and event.pressed and not event.echo and event.keycode == KEY_ESCAPE:
        release_cursor()
        suspended = true
        call_deferred("emit_signal", "menu_requested")
        return''')
    edit("        quit(0)\n        return\n    if validating:",
         '        call_deferred("emit_signal", "quit_requested")\n        return\n    if validating:')
    edit("    if validating:\n        exercise()", "    if automated and not suspended:\n        exercise()")
    edit('if FileAccess.file_exists(OS.get_environment("QR_FINISH")):', 'if validating and FileAccess.file_exists(OS.get_environment("QR_FINISH")):')
    edit('func _process(_delta: float) -> bool:', '''func _process(_delta: float) -> void:
    if latency: latency.poll(frames, suspended, Time.get_ticks_msec())
    step()

func step() -> bool:''')
    edit("    if not initialized or pending or hold: return false",
         """    if not initialized or pending or hold: return false
    if latency and not latency.draw_due(now): return false""")
    edit("    if packet == null: return false",
         """    if packet == null: return false
    if latency: latency.acquired(Time.get_ticks_usec())""")
    prepare = "        snapshot = renderer.path_view.prepare(b, end)"
    edit(prepare, prepare + """
        if (suspended or (latency and frames < 100)) and not snapshot.is_empty(): snapshot.adaptive_paused = true
        if latency and not snapshot.is_empty():
            var previous := latency.previous_scene()
            if previous > 0: snapshot.previous_presented = previous
    elif renderer.raster_sr != null and has_camera:
        snapshot.adaptive_paused = suspended or (latency != null and frames < 100)
        if latency: snapshot.previous_presented = latency.previous_scene()
    if not snapshot.is_empty() and frame_cap.is_valid():
        snapshot.frame_cap = frame_cap.call()""")
    draw = "    RenderingServer.call_on_render_thread(renderer.draw.bind(b,new_images,mode,snapshot))"
    edit(draw, """    if latency: latency.before_draw()
    var before: int = renderer.rendered if latency else 0
""" + draw + """
    if latency:
        latency.submitted(frames, has_camera, b, renderer.rendered == before + 1 and not renderer.failed)""")
    edit('Escape releases mouse', 'Escape opens menu')
    edit('    if validating:\n        return', '    if automated:\n        return')
    edit("            emit_packet(3, 0, 0)\n            emit_packet(4, 0, 0)\n            return",
         '            call_deferred("emit_signal", "restart_requested")\n            return')
    # Preserve the probe's raw mapping. The desktop routes only recognized
    # physical controls to the same action numbers, with a fresh router per match.
    first = text.index("const KEYS :=")
    last = text.index("func emit_packet(", first)
    text = text[:first] + 'var router := preload("res://bindings.gd").new()\n\n' + text[last:]
    # The binding exercise can hold actions without capturing the pointer.
    edit("""func release_cursor() -> void:
    if not released:
        emit_packet(3, 0, 0)""", """func release_cursor() -> void:
    if not released or router.has_holds():
        emit_packet(3, 0, 0)
    router.reset()""")
    first = text.index("        var key := KEYS.find(event.physical_keycode)")
    last = text.index("    if event is InputEventMouseMotion", first)
    text = text[:first] + """    if released:
        if event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT and event.pressed:
            capture()
        return
    if discard_menu_double and event is InputEventMouseButton and event.pressed and event.button_index == MOUSE_BUTTON_LEFT:
        discard_menu_double = false
        if event.double_click: return
    route_control(event)
""" + text[last:]
    edit("func handle(event: InputEvent) -> void:", """# The second click of a menu selection must not fire a weapon.
var discard_menu_double := false

func route_control(event: InputEvent) -> void:
    for edge in router.route(event):
        emit_packet(1, edge.x, edge.y)

# The disposable skirmish slot binds attack to J and alternate forward to Mouse 4.
# Keep the raw exercise disabled so neither action can come from another source.
func check_controls() -> void:
    var now := Time.get_ticks_usec()
    if not entered:
        entered = true
        origin = now
        tick = 0
    # Let the engine sample released inputs across a spawn or round reset.
    # Measure each hold from its actual edge, even after a stalled frame.
    var press := tick % 2 == 0
    if tick > 0 and now - origin < (250000 if press else 1250000): return
    origin = now
    tick += 1
    if not press: emit_packet(2, 1153, 0)
    var key := InputEventKey.new()
    key.physical_keycode = KEY_J
    key.pressed = press
    route_control(key)
    var button := InputEventMouseButton.new()
    button.button_index = MOUSE_BUTTON_XBUTTON1
    button.pressed = press
    route_control(button)

func handle(event: InputEvent) -> void:""")
    # Read the completed result before clearing pending for the next draw.
    edit("    frames = number", """    frames = number
    camera_epoch = submitted_epoch
    scaling_route = renderer.frame_route if camera_epoch > 0 else ""
    scaling_sizes = renderer.frame_sizes if not scaling_route.is_empty() else Vector4i.ZERO
    if selected == "path" and camera_epoch > 0:
        path_status = renderer.path_view.desktop_status() if renderer.path_view != null else "FALLBACK"
        if path_status == "TRACED":
            traced_frames += 1
            fallback_run = 0
        else:
            fallback_frames += 1
            fallback_run += 1
            peak_fallback = maxi(peak_fallback, fallback_run)""")
    edit("    pending = true", """    var tag := b.decode_u32(60)
    var raster_camera := tag == 0x51520404 and not world_attached and selected != "path" and has_camera
    if not raster_camera and tag != 0x51520402 and not (world_attached and tag == 0x51520403):
        quit(10)
        return false
    if retain_paused_view(snapshot, not new_images.is_empty()): return false
    submitted_epoch = b.decode_u32(56) if has_camera else 0
    if training_match and has_camera:
        training_frame(b, end, Time.get_ticks_msec())
    pending = true""")
    # Desktop verification stays in memory. Never open a marker from an inherited environment.
    for entry, end, body in [
            ("func exercise() -> void:", "    var due :=",
             "    if training_match: return\n"
             "    if binding_test:\n        check_controls()\n        return\n"
             "    if live_test:\n        live_input()\n        return\n"),
            ("func live_input() -> void:", "    var due :=", "")]:
        first = text.index(entry)
        last = text.index(end, first)
        text = (text[:first] + entry + "\n" + body + "    if not entered:\n"
                "        entered = true\n        origin = Time.get_ticks_usec()\n" + text[last:])
    edit("    if tick <= due:\n        var phase := tick % 60\n        if phase == 0:\n            emit_packet(1, 1, 1)",
         """    # Give a training run a straight approach before the turning exercise.
    if training_test and tick < 80:
        if tick > due: return
        if tick == 0:
            emit_packet(1, 1, 1)
            emit_packet(1, 8, 1)
        # Stop the initial burst before the Gauntlet binding check. Holding
        # fire across both phases can exhaust the Machinegun and auto-switch.
        if tick == 16: emit_packet(1, 8, 0)
        if tick in [6, 18, 30]: emit_packet(1, 5, 1)
        if tick in [9, 21, 33]: emit_packet(1, 5, 0)
        if tick == 79: emit_packet(3, 0, 0)
        tick += 1
        return
    if tick <= due:
        var phase := (tick - (80 if training_test else 0)) % 60
        if phase == 0:
            emit_packet(1, 1, 1)""")
    return text


def project(work, free_only=False, *, latency_session=False):
    require(not (free_only and latency_session), "Embedded sessions currently require Classic.")
    shutil.copyfile(HERE / "desktop_latency.gd", work / "desktop_latency.gd")
    for name in project_files("native", "native.gd") + list(PATH_FILES):
        if name not in ("project.godot", "native.gd"):
            shutil.copyfile(HERE / name, work / name)
    for name in ("front.gd", "desktop.gd", "campaign.gd", "skirmish.gd", "lan.gd", "players.gd", "appearance.gd", "pose_mesh.gd", "pose_config.gd", "pose_view.gd", "slots.gd", "preferences.gd", "setup.gd", "commands.gd", "console.gd", "bindings.gd", "controls.gd", "display.gd", "video.gd", "dlss_model.gd", "dlss_page.gd", "video_session.gd", "video_platform.gd", "sound.gd", "content.gd", "calibration.gd", "arena_menu.gd", "preview.gd", "profile.gd", "player.tscn"):
        shutil.copyfile(HERE / name, work / name)
    shutil.copyfile(ROOT/"tests"/"lighting.gdshader", work/"lighting.gdshader")
    match_source = match_adapter((HERE/"native.gd").read_text(encoding="utf-8"))
    (work/"match.gd").write_text(match_source, encoding="utf-8", newline="\n")
    (work/"project.godot").write_text(f"""config_version=5
[quadray]
free_only={str(free_only).lower()}
latency_session={str(latency_session).lower()}
[application]
config/name="QuadRay Arena"
run/main_scene="res://player.tscn"
[display]
window/size/viewport_width=960
window/size/viewport_height=540
window/size/mode=0
window/stretch/mode="canvas_items"
window/stretch/aspect="expand"
[debug]
file_logging/enable_file_logging=false
""", encoding="ascii")
    (work/".godot").mkdir()
    (work/".godot"/"global_script_class_cache.cfg").write_text("list=Array[Dictionary]([])\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--free-only", action="store_true")
    args = parser.parse_args()
    import os
    require(not os.environ.get("QUADRAY_DATA") and not os.environ.get("QR_LIVE_ROOT"), "Unset game inputs.")
    lab = external("QUADRAY_LAB")
    out = external("QUADRAY_DESKTOP")
    require(not lab.is_relative_to(out) and not out.is_relative_to(lab) and not any(out.iterdir()),
            "Use an empty external desktop target separate from the lab.")
    headers = source(lab, "ioq3")/"code"/"thirdparty"/"SDL2-2.32.8"/"include"
    builds = {}
    for mode in (("free",) if args.free_only else NAMES):
        builds[mode] = select_build(lab, mode, "native")
        check_build(lab, builds[mode], mode, "native")
    archive = child(lab, TEMPLATES)
    require(digest(archive) == TEMPLATE_HASH, "Unexpected export templates.")
    with zipfile.ZipFile(archive) as templates:
        with templates.open("templates/windows_release_x86_64.exe") as src, (out/"window.exe").open("xb") as dst:
            shutil.copyfileobj(src, dst)
    editor = Path(os.environ["QUADRAY_GODOT"]).resolve(strict=True)
    require(editor.is_relative_to(lab) and editor.is_file(), "Expected editor in external lab.")
    manifest_hashes = [""] * (len(NAMES) + 1)
    for mode, build in builds.items():
        folder = out/"runtime"/mode
        bundle(folder, mode, lab, build)
        manifest_hashes[NAMES.index(mode) + 1] = digest(folder/"build.txt")
    with tempfile.TemporaryDirectory(dir=lab, prefix="pack-") as tmp:
        work = Path(tmp)
        literals = ", ".join('"' + value + '"' for value in manifest_hashes)
        sound_hash = digest(out/"runtime"/"free"/"SDL2.dll")
        require(sound_hash == SDL_HASH and
                all(digest(out/"runtime"/name/"SDL2.dll") == sound_hash for name in builds),
                "Menu and match audio require the same SDL runtime.")
        (work/"runtime_hashes.h").write_text(
            "constexpr const char *runtime_hashes[] = {" + literals + "};\n" +
            f'constexpr const char sound_hash[] = "{sound_hash}";\n', encoding="ascii")
        require("4.8.stable.official."+PINS["godot"][1][:9] in run(editor, "--version", cwd=work, quiet=True),
                "Unexpected editor.")
        run(editor, "--headless", "--dump-gdextension-interface", cwd=work, quiet=True)
        run("g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", "-static", "-O2",
            "-DQR_DESKTOP", "-DSDL_MAIN_HANDLED", "-I.", "-I", headers, "-shared", HERE/"native.cpp", "-o", "native.dll",
            "-lwinmm", "-lbcrypt", "-lcrypt32", "-lws2_32", "-lz", cwd=work)
        shutil.copyfile(work/"native.dll", out/"native.dll")
        scene = work/"project"
        scene.mkdir()
        project(scene, args.free_only)
        log = run(editor, "--headless", "--disable-crash-handler", "--path", scene,
                  "--script", HERE/"desktop_pack.gd", "--", out/"window.pck", cwd=scene, quiet=True)
        require("QR_PACK_OK" in log and "ERROR:" not in log, "Project pack failed.")
    for name in ("NOTICE.md", "COPYING"):
        shutil.copyfile(HERE/name, out/name)
    # Install the entry point last. Embed the paired player hashes in the launcher.
    with tempfile.TemporaryDirectory(dir=lab, prefix="boot-") as tmp:
        work = Path(tmp)
        hashes = ""
        for key, name in (("exe", "window.exe"), ("pck", "window.pck"), ("dll", "native.dll")):
            hashes += f'constexpr char player_{key}[] = "{digest(out/name)}";\n'
        (work/"player_hashes.h").write_text(hashes, encoding="ascii", newline="\n")
        run("g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", "-static", "-O2",
            "-municode", "-mwindows", "-I.", HERE/"desktop_boot.cpp", "-o", "launch.exe",
            "-lole32", "-lshell32", "-lbcrypt", "-lz", cwd=work)
        shutil.copyfile(work/"launch.exe", out/"QuadRay Arena.exe")
    print("Local desktop candidate built. Release and dependency review remain separate.")


if __name__ == "__main__":
    main()
