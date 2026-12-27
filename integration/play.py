# SPDX-License-Identifier: GPL-2.0-or-later
"""Launch one isolated local game and its Godot window."""
import argparse
import ctypes
import hashlib
import json
import mmap
import os
from pathlib import Path
import re
import secrets
import shutil
import struct
import subprocess as sp
import tempfile
import time

from build import BINARIES, HERE, MODES, RENDERERS, ROOT
from integrity import check_build
from prep import external
from inputs import GAME, MAP, child, require, roots, verified

FIELDS = ("write read overflow delivered oldest_ms wrong epoch ends score bot_score health "
          "bot_health clock connected bot_moved shots jump weapons hit hurt respawn "
          "bot_respawn moved bot_fired").split()
PRESETS = ("faithful", "enhanced", "rt")


def route(mode, renderer, preset):
    if renderer == "native":
        return "native", "native.gd"
    if mode == "classic" and preset == "faithful":
        return "play", "play.gd"
    return "fx", {"classic": "fx.gd", "free": "free.gd", "live": "arena47.gd"}[mode]


def layout(target):
    """Return protocol tag, input header offset and total mapping length in bytes."""
    size = 960*540*4
    slot = {"play": size, "fx": 2*size + 64 + 36*12288, "native": 16*1024*1024 + 4}[target]
    offset = 32 + 2*(slot + 8)
    extra = 8192*8 + 256*1024*1024 if target == "native" else 0
    return {"play": 0x51520002, "fx": 0x51520003, "native": 0x51520004}[target], offset, offset+96+8192+extra


def select_build(lab, mode, renderer):
    base = child(lab, "quadray")
    record = child(base, mode+"-"+renderer+".txt")
    require(record.is_file(), "Build this mode and renderer first.")
    name = record.read_text(encoding="ascii")
    require(re.fullmatch(r"build-[a-z0-9_]+", name), "Invalid build selector.")
    return child(base, name)


def project_files(target, script):
    files = ["project.godot", script, target+".gdextension"]
    if target == "native":
        files += ["native_render.gd", "native_pipeline.gd", "scene.vert", "scene.frag",
                  "native_trace.gd", "native_trace.glsl"]
    if target == "fx":
        files += ["dynamic.gd", "dynamic.glsl"]
    return files


def prepare(run, build, mode, target, script):
    """Create a fresh, writable Godot project. Never launch Godot in the source tree."""
    project = run / "window"
    project.mkdir()
    for name in project_files(target, script):
        shutil.copyfile(HERE / name, project / name)
    if target != "play":
        shutil.copyfile(ROOT / "tests" / "lighting.gdshader", project / "lighting.gdshader")
    release = build / (mode+"-"+target) / "out" / "RelWithDebInfo"
    for src, dest in [(release / k, run / k) for k in BINARIES] + [
            (build / (target+".dll"), project / (target+".dll"))]:
        require(src.resolve(strict=True) == src and src.stat().st_nlink == 1, "Unexpected binary link.")
        binary = src.read_bytes()
        require(len(binary) > 65536 and binary[:2] == b"MZ", "Missing Windows binary.")
        offset = struct.unpack_from("<I", binary, 60)[0]
        require(binary[offset:offset+6] == b"PE\0\0d\x86", "Expected a Windows x64 build.")
        dest.write_bytes(binary)
        require(dest.read_bytes() == binary == src.read_bytes(), "Build changed during launch.")
    return project


def mount(mode, data, lab, runs, run, build, target):
    if mode == "classic":
        verified(mode, data, runs)
        return data, {}
    folder = run / "inputs" / GAME[mode]
    media = {}
    if mode == "free":
        import freepack
        digest = freepack.pack(folder, lab, build, target)
    else:
        import livepack
        items = verified(mode, data, runs)
        digest, paths = livepack.assemble(folder, lab, items)
        media = {"QR_MEDIA_"+str(i): str(path) for i, path in enumerate(paths)}
    (run / "fixture.sha256").write_text(digest, encoding="ascii")
    return folder.parent, media


def engine_args(mode, run, data, replay):
    home = run / "home"
    folder = home / GAME[mode]
    folder.mkdir(parents=True)
    config = {"fs_basepath": data, "fs_homepath": home, "net_enabled": 0, "cl_motd": 0,
              "cl_allowDownload": 0, "sv_allowDownload": 0, "sv_public": 0, "com_introplayed": 1,
              "r_fullscreen": 0, "r_mode": -1, "r_customWidth": 960, "r_customHeight": 540,
              "r_ignorehwgamma": 1, "r_swapInterval": 0, "cl_renderer": "opengl1",
              "s_initsound": int(not replay), "vm_game": 2, "vm_cgame": 2, "vm_ui": 2,
              "com_maxfps": 85, "com_maxfpsUnfocused": 85, "com_maxfpsMinimized": 85,
              "cl_maxpackets": 30, "sv_fps": 20, "g_gametype": 0, "fraglimit": 5 if replay else 3,
              "sv_maxclients": 4, "bot_enable": 1}
    args = [str(run / "ioquake3.exe")]
    for key, value in config.items():
        args.extend(["+set", key, str(value)])
    if not replay:
        binds = dict(w="+forward", a="+moveleft", s="+back", d="+moveright", SPACE="+moveup",
                     CTRL="+movedown", SHIFT="+speed", MOUSE1="+attack", MOUSE2="+zoom",
                     MWHEELUP="weapnext", MWHEELDOWN="weapprev", TAB="+scores", e="+button2")
        binds.update({str(i): f"weapon {i}" for i in range(1, 10)})
        lines = ["set s_musicvolume 0", "set s_volume 0.18", "set cg_autoswitch 1",
                 "set sensitivity 3", "set s_muteWhenUnfocused 0", "set s_muteWhenMinimized 0",
                 "set timelimit 0", "set fraglimit 3", "set g_doWarmup 0", "set g_gravity 800",
                 "set g_speed 320", "set pmove_fixed 0", "set pmove_msec 8", "set name Player"]
        if mode != "classic":
            model = "relay/default" if mode == "free" else "sarge/default"
            lines += ["set model "+model, "set headmodel "+model, "set bot_nochat 1"]
        if mode == "live":
            lines.append("set com_blood 0")
        lines += [f'bind {k} "{v}"' for k, v in binds.items()]
        (folder / "local.cfg").write_text("\n".join(lines)+"\n", encoding="ascii")
        args.extend(["+exec", "local.cfg"])
    return args + ["+map", MAP[mode]]


def environments(session, state, run, media, opts):
    allowed = ("SystemRoot", "WINDIR", "SystemDrive", "ComSpec", "PROCESSOR_ARCHITECTURE",
               "NUMBER_OF_PROCESSORS")
    base = {k: os.environ[k] for k in allowed if k in os.environ}
    base.update(QR_SESSION=session, APPDATA=str(state), LOCALAPPDATA=str(state), USERPROFILE=str(run),
                TEMP=str(run), TMP=str(run), __GL_SHADER_DISK_CACHE_PATH=str(state),
                DOTNET_CLI_TELEMETRY_OPTOUT="1", PATH=str(Path(os.environ["SystemRoot"]) / "System32"))
    engine = dict(base, **media, QR_LOG=str(run / "engine.txt"))
    if opts.exercise or opts.replay:
        engine["SDL_AUDIODRIVER"] = "dummy"
    if opts.replay:
        engine.update(QR_TIMELINE=str(opts.replay), QR_EXACT="1")
    view = dict(base, QR_MODE=opts.mode, QR_PRESET=opts.preset, QR_DENY=str(int(opts.deny_rt)),
                QR_CAP=str(run), QR_FINISH=str(run/"finish"), QR_START=str(run/"start"),
                QR_WARM=str(int(opts.warm)))
    return engine, view


def stop(proc):
    if proc is not None and proc.poll() is None:
        try:
            proc.wait(timeout=8)
        except sp.TimeoutExpired:
            tool = Path(os.environ["SystemRoot"]) / "System32" / "taskkill.exe"
            sp.run([tool, "/PID", str(proc.pid), "/T", "/F"], stdout=sp.DEVNULL, stderr=sp.DEVNULL)
            proc.wait(timeout=15)


def monitor(engine, view, buf, offset, run, opts):
    start = time.monotonic()
    samples, warm = [], []
    connected = None
    restarts = 0
    matches = (3 if opts.mode == "classic" else 2) if opts.series else 1
    while engine.poll() is None and view.poll() is None:
        elapsed = time.monotonic() - start
        if opts.replay:
            require(elapsed < 420, "Replay deadline.")
        elif opts.exercise:
            require(elapsed < 420*matches, "Scripted match deadline.")
            v = dict(zip(FIELDS, struct.unpack_from("<24i", buf, offset)))
            if opts.warm and len(warm) < 6:
                require(elapsed < 120, "Reload deadline.")
                if v["connected"] and v["epoch"] == len(warm)+1:
                    if connected is None:
                        connected = elapsed
                    if elapsed - connected >= 1.3:
                        table = offset + 96 + 8192
                        sizes = [n for _, n in struct.iter_unpack("<II", buf[table:table+65536]) if n]
                        warm.append([len(sizes), sum(sizes)])
                        connected = None
                        if len(warm) < 6:
                            (run / ("start-reload-"+str(len(warm)))).touch()
            elif v["connected"]:
                if not (run / "start").exists():
                    (run / "start").touch()
                if not samples or samples[-1]["clock"] != v["clock"] or v["ends"] != samples[-1]["ends"]:
                    samples.append(v)
                if v["ends"] >= matches or (opts.quick and v["clock"] > 14000):
                    break
                if v["ends"] > restarts:
                    restarts += 1
                    (run / ("start"+str(restarts))).touch()
            elif elapsed > 45 and not samples:
                raise RuntimeError("Client connection deadline.")
        time.sleep(.05)
    if opts.exercise:
        (run / "observations.json").write_text(json.dumps(samples))
        require(samples, "No connected samples.")
        v = samples[-1]
        print("Score", v["score"], "to", v["bot_score"], "input age ms", v["oldest_ms"])
        require(not v["overflow"] and not v["wrong"] and v["bot_moved"] and v["moved"] and v["shots"],
                "Missing activity or rejected input.")
        require(opts.quick or v["ends"] == matches, "Incomplete match.")
        if opts.warm:
            (run / "warm.json").write_text(json.dumps(warm))
            require(len(warm) == 6 and v["epoch"] == 6 and warm[0][1] > 0 and
                    warm[-1][1] <= 1.3*warm[0][1], "Unexpected reload growth.")
        if opts.series:
            require(v["epoch"] == matches, "Unexpected restart count.")


def verify(run, opts, target, delivered):
    log = (run / "engine.txt").read_text(errors="replace")
    report = (run / "presentation.txt").read_text(errors="replace")
    for line in report.splitlines():
        if line.startswith(("QR_PRESET ", "QR_FALLBACK ", "QR_VIEW_OK ")):
            print(line)
    require(re.search(r"QR_ACTIVE [^\n]+ net=0", log), "Engine did not enter offline play.")
    require(not any(error in report for error in ("ERROR:", "QR_NATIVE_FAIL", "QR_RAY_ERROR")),
            "Godot reported an error. Inspect the local presentation log.")
    if opts.mode != "classic":
        game = GAME[opts.mode]
        pack = "relay.pk3" if opts.mode == "free" else "rules.pk3"
        package = run / "inputs" / game / pack
        sources = re.findall(r'File "vm/([a-z]+\.qvm)" found in "([^"]+)"', log)
        require({k for k, _ in sources} == {"ui.qvm", "cgame.qvm", "qagame.qvm"}
                and all(Path(path) == package for _, path in sources)
                and hashlib.sha256(package.read_bytes()).hexdigest() == (run / "fixture.sha256").read_text(),
                "Unexpected gameplay module source.")
        if opts.mode == "live":
            require("QR_MEDIA_FILTERED" in log and "AAS initialized." in log,
                    "Live filter or navigation unavailable.")
    if not (opts.exercise or opts.replay):
        return
    require(delivered > 0 and "QR_VIEW_OK" in report, "Presentation did not finish.")
    if target != "play":
        expected = "faithful" if opts.deny_rt and opts.preset == "rt" else opts.preset
        require("QR_PRESET "+expected+"\n" in report, "Requested preset unavailable.")
        if expected == "rt":
            require(re.search(r"QR_CAST [1-9]\d+ positive=[1-9]", report), "No ray hits recorded.")
        if opts.deny_rt and opts.preset == "rt":
            require("QR_FALLBACK faithful" in report and "QR_CAST " not in report, "Fallback failed.")
        if opts.exercise and not opts.quick and expected != "faithful":
            require((run / "off.png").is_file(), "No paired graphics sample.")
    if target == "native":
        counts = re.findall(r"QR_NATIVE frames=\d+ triangles=\d+ textures=\d+ pipelines=\d+ counts=\[([^]]+)\]", report)
        require(counts, "Missing native draw counters.")
        values = list(map(int, counts[-1].split(",")))
        require(values[:2] == [0, 0] and all(values[2:5]), "Missing geometry or overflow.")
        if opts.exercise:
            images = re.findall(r"QR_NATIVE_IMAGE colors=(\d+) bright=(\d+) checksum=([a-f0-9]+)", report)
            require(len({h for c, b, h in images if int(c) > 100 and int(b) > 50}) >= 2,
                    "Missing changing scene samples.")
    if opts.replay:
        for key in ("cmd", "state", "trace", "scene", "predict"):
            require((run / (key+".bin")).stat().st_size > 0, "Missing trace.")
        require((run/"cmd.bin").stat().st_size == 44*opts.replay and
                (run/"state.bin").stat().st_size == 116*opts.replay, "Incomplete replay.")
        (run / "trial.json").write_text(json.dumps({"count": opts.replay, "rate": opts.rate,
                                                  "preset": opts.preset, "denied": opts.deny_rt}))
    (run / "complete").touch()


def launch(opts):
    require(__debug__, "Launch without Python optimization.")
    lab, runs, data = roots(opts.mode)
    editor = Path(os.environ["QUADRAY_GODOT"]).resolve(strict=True)
    require(editor.is_relative_to(lab) and editor.is_file(), "Expected editor in external lab.")
    target, script = route(opts.mode, opts.renderer, opts.preset)
    build = select_build(lab, opts.mode, opts.renderer)
    check_build(lab, build, opts.mode, opts.renderer)
    profile = child(runs, opts.mode+"-"+opts.renderer)
    profile.mkdir(exist_ok=True)
    external("PROFILE", {"PROFILE": str(profile)})
    state = child(profile, "cache")
    state.mkdir(exist_ok=True)
    external("CACHE", {"CACHE": str(state)})
    run = Path(tempfile.mkdtemp(dir=profile, prefix="arena-"))
    print("Local session", run.name, flush=True)
    require(len(str(run)) < 175, "Shorten the external run directory.")
    project = prepare(run, build, opts.mode, target, script)
    data, media = mount(opts.mode, data, lab, runs, run, build, target)
    args = engine_args(opts.mode, run, data, opts.replay)
    session = "Local\\QRArena"+secrets.token_hex(16)
    engine_env, view_env = environments(session, state, run, media, opts)
    flags = ["--disable-vsync", "--max-fps", str(opts.rate)] if opts.replay else []
    command = [str(editor), *flags, "--verbose", "--rendering-method", "forward_plus",
               "--rendering-driver", "vulkan", "--resolution", "960x540", "--audio-driver", "Dummy",
               "--disable-crash-handler", "--log-file", str(project/"view.log"), "--script", script,
               "--", "--exercise" if opts.exercise else "--play"]
    version, offset, size = layout(target)
    output = run / "presentation.txt"
    engine = view = None
    with mmap.mmap(-1, size, tagname=session) as buf, output.open("wb") as console, \
            (run / "client.txt").open("wb") as stream:
        struct.pack_into("<I", buf, 0, version)
        try:
            # A cold Vulkan startup can stall before the project loads.
            # Retry only during startup, before creating the simulation process.
            for attempt, seconds in enumerate((30, 135)):
                view = sp.Popen(command, cwd=project, env=view_env, stdout=console, stderr=sp.STDOUT)
                deadline = time.monotonic() + seconds
                while view.poll() is None and time.monotonic() < deadline:
                    if b"QR_VIEW_READY" in output.read_bytes():
                        break
                    time.sleep(.1)
                if view.poll() is None and b"QR_VIEW_READY" in output.read_bytes():
                    break
                require(attempt == 0 and view.poll() is None,
                        "Godot startup failed. Check the local presentation log.")
                stop(view)
                (run / "cold-start.txt").write_bytes(output.read_bytes())
                console.seek(0)
                console.truncate()
                struct.pack_into("<I", buf, 4, 0)
                print("Retrying cold viewer startup once.", flush=True)
            ctypes.windll.kernel32.SetErrorMode(0x8003)
            engine = sp.Popen(args, cwd=run, env=engine_env, stdout=stream, stderr=sp.STDOUT)
            monitor(engine, view, buf, offset, run, opts)
        finally:
            (run / "finish").touch()
            if opts.exercise:
                time.sleep(.8)
            struct.pack_into("<I", buf, 4, 1)
            stop(engine)
            stop(view)
        require(engine.returncode == view.returncode == 0, "Check the local engine and presentation logs.")
        delivered = struct.unpack_from("<8I", buf)[4]
    verify(run, opts, target, delivered)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=MODES)
    parser.add_argument("--renderer", choices=RENDERERS, default="native")
    parser.add_argument("--preset", choices=PRESETS, default="faithful")
    parser.add_argument("--deny-rt", action="store_true")
    tests = parser.add_mutually_exclusive_group()
    for flag in ("exercise", "quick", "series", "warm"):
        tests.add_argument("--"+flag, action="store_true")
    tests.add_argument("--replay", type=int, metavar="COMMANDS")
    parser.add_argument("--rate", type=int, choices=(0, 60, 85, 125), default=85)
    opts = parser.parse_args()
    opts.exercise = opts.exercise or opts.quick or opts.series or opts.warm
    if opts.renderer != "native" and (opts.warm or opts.series or opts.replay is not None):
        parser.error("Use native for reload, series and replay tests.")
    if opts.replay is not None and (opts.mode != "classic" or not 100 <= opts.replay <= 10000):
        parser.error("Use Classic and 100 to 10000 commands for replay.")
    try:
        launch(opts)
    except (ValueError, KeyError, OSError, RuntimeError, AssertionError, sp.SubprocessError) as error:
        print(str(error) if type(error) in (ValueError, RuntimeError) else
              "Check the external build, variables, local inputs and session logs.")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
