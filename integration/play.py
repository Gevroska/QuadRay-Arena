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
        files += ["native_render.gd", "native_pipeline.gd", "hud_layout.gd", "scene.vert", "scene.frag",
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
              "r_ignorehwgamma": 1, "r_swapInterval": 0, "r_picmip": 0, "cl_renderer": "opengl1",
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


# Quiescent developer mapping only. No raw event values or timestamps leave it.
INPUT_TIMING_BYTES = 88336
VIEW_STAMP_BYTES = 8


def input_timing(data):
    require(len(data) == INPUT_TIMING_BYTES, "Invalid timing layout.")
    published, producer_bad, ingress = struct.unpack_from("<3Q", data)
    measured, invalid, maximum, sequence, consumed = struct.unpack_from("<5Q", data, 64)
    buckets = struct.unpack_from("<10002Q", data, 128)
    require(not producer_bad and not invalid and 0 < measured <= sequence <= published
            and ingress and consumed > maximum and sum(buckets) == measured
            and (sequence != published or 0 <= consumed - ingress <= maximum),
            "Missing or inconsistent input timings.")
    high = min((maximum + 9) // 10, 10001)
    require(buckets[high] and not any(buckets[high + 1:]), "Invalid timing maximum.")

    def percentile(p):
        remaining = (measured * p + 99) // 100
        for index, count in enumerate(buckets):
            remaining -= count
            if remaining <= 0:
                return index * 10 if index < 10001 else ">100000"

    return {"published": published, "measured": measured, "unmeasured": published - measured,
            "p50": percentile(50), "p95": percentile(95), "p99": percentile(99), "max": maximum}


def environments(session, state, run, media, opts):
    allowed = ("SystemRoot", "WINDIR", "SystemDrive", "ComSpec", "PROCESSOR_ARCHITECTURE",
               "NUMBER_OF_PROCESSORS")
    base = {k: os.environ[k] for k in allowed if k in os.environ}
    base.update(QR_SESSION=session, APPDATA=str(state), LOCALAPPDATA=str(state), USERPROFILE=str(run),
                TEMP=str(run), TMP=str(run), __GL_SHADER_DISK_CACHE_PATH=str(state),
                DOTNET_CLI_TELEMETRY_OPTOUT="1", PATH=str(Path(os.environ["SystemRoot"]) / "System32"))
    if getattr(opts, "trace_world", False) or getattr(opts, "path_view", False):
        base["QR_TRACE_WORLD"] = "1"
    if getattr(opts, "path_view", False):
        base["QR_PATH_VIEW"] = "1"
    if getattr(opts, "input_timing", False):
        base["QR_INPUT_TIMING"] = "1"
    if getattr(opts, "check_targets", False):
        base["QR_CHECK_TARGETS"] = "1"
    engine = dict(base, **media, QR_LOG=str(run / "engine.txt"))
    if opts.exercise or opts.replay:
        engine["SDL_AUDIODRIVER"] = "dummy"
    if opts.replay:
        engine.update(QR_TIMELINE=str(opts.replay), QR_EXACT="1")
    view = dict(base, QR_MODE=opts.mode, QR_PRESET=opts.preset, QR_DENY=str(int(opts.deny_rt)),
                QR_CAP=str(run), QR_FINISH=str(run/"finish"), QR_START=str(run/"start"),
                QR_WARM=str(int(opts.warm)))
    if getattr(opts, "path_timing", False):
        view["QR_PATH_TIMING"] = "1"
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
    last_epoch = 0
    matches = (3 if opts.mode == "classic" else 2) if opts.series else 1
    while engine.poll() is None and view.poll() is None:
        elapsed = time.monotonic() - start
        if getattr(opts, "trace_world", False) or getattr(opts, "path_view", False):
            observed = struct.unpack_from("<24i", buf, offset)
            if observed[FIELDS.index("connected")]:
                last_epoch = max(last_epoch, observed[FIELDS.index("epoch")])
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
    return last_epoch


def verify_world(report, opts, last_epoch):
    samples = re.findall(r"^QR_WORLD_CAST generation=([1-9]\d*) triangles=([1-9]\d*) "
                         r"surfaces=([1-9]\d*) omitted=(\d+) approximate=(\d+) "
                         r"moving=(\d+) lights=(\d+) skipped=(\d+) actor_omitted=(\d+) "
                         r"actor_approximate=(\d+) hits=(\d+) lit=(\d+)$", report, re.MULTILINE)
    require(samples and len(samples) == report.count("QR_WORLD_CAST") and "QR_WORLD_FAIL" not in report, "Missing full world diagnostic.")
    generations = []
    for sample in samples:
        (epoch, triangles, surfaces, omitted, approximate, moving, lights, skipped,
         actor_omitted, actor_approximate, hits, lit) = map(int, sample)
        require(100 <= lit <= hits <= 160 * 90 and omitted + approximate <= surfaces
                and omitted < surfaces and triangles <= 1048576 and moving <= 1048576
                and lights <= 32 and skipped <= 1023, "Invalid world sample.")
        generations.append(epoch)
        print("World sample", epoch, "triangles", triangles, "omitted", omitted,
              "approximate", approximate, "moving", moving, "lights", lights, "skipped", skipped,
              "actor omissions", actor_omitted, "actor approximations", actor_approximate,
              "hits", hits, "lit", lit)
    expected = 6 if opts.warm else ((3 if opts.mode == "classic" else 2) if opts.series else 1)
    require(generations == list(range(1, len(samples) + 1)) and len(samples) == last_epoch >= expected,
            "Missing world generation.")


def path_timings(report, spans):
    """Group complete timestamp pairs by map. Exclude its initial readback."""
    require(spans, "Missing path timing coverage.")
    samples = [[] for _ in spans]
    seen = set()
    prior = 0
    for first, submitted in spans:
        require(prior < first <= 0xffffffff and submitted >= 2, "Invalid map interval.")
        prior = first
    pattern = re.compile(r"QR_PATH_TIME generation=([1-9][0-9]{0,9}) frame=([1-9][0-9]{0,9}) "
                         r"cpu_us=([0-9]{1,8}(?:,[0-9]{1,8}){3}) "
                         r"gpu_ns=([0-9]{1,11}(?:,[0-9]{1,11}){3})")
    for line in report.splitlines():
        if "QR_PATH_TIME" not in line:
            continue
        match = pattern.fullmatch(line)
        require(match, "Malformed path timing.")
        generation, sequence = int(match[1]), int(match[2])
        require(1 <= generation <= len(spans), "Unexpected timing generation.")
        first, submitted = spans[generation - 1]
        end = spans[generation][0] if generation < len(spans) else 1 << 32
        bucket = samples[generation - 1]
        require(first < sequence < end and sequence not in seen and len(bucket) < submitted - 1,
                "Invalid path timing frame.")
        seen.add(sequence)
        cpu, gpu = ([int(x) for x in field.split(",")] for field in (match[3], match[4]))
        require(sum(cpu) and max(cpu) <= 10_000_000 and sum(gpu) and max(gpu) <= 10_000_000_000,
                "Unavailable or implausible path interval.")
        bucket.append((cpu + [sum(cpu)], gpu + [sum(gpu)]))

    def ranks(column):
        ordered = sorted(column)
        return tuple(ordered[(len(ordered) * percent - 1) // 100] for percent in (50, 95, 99))

    result = []
    for bucket, (_, submitted) in zip(samples, spans):
        require(bucket, "No complete CPU and GPU timestamp pair for this generation.")
        row = {"samples": len(bucket), "missing": submitted - 1 - len(bucket)}
        for part, key in enumerate(("cpu_us", "gpu_ns")):
            row[key] = [ranks(column) for column in zip(*(sample[part] for sample in bucket))]
        result.append(row)
    return result


def verify_path(report, opts, last_epoch, delivered):
    samples = re.findall(r"^QR_PATH_VIEW generation=([1-9]\d*) triangles=([1-9]\d*) "
                         r"moving=(\d+) lights=(\d+) map_lights=(\d+) skipped=(\d+)(?: sun=([01])(?: spots=([0-9]{1,4}))?)?$",
                         report, re.MULTILINE)
    totals = re.findall(r"^QR_PATH_SUMMARY frames=(\d+) resets=(\d+) fallbacks=(\d+)$",
                        report, re.MULTILINE)
    counts = re.findall(r"^QR_PATH_COVERAGE generation=([1-9]\d*) eligible=(\d+) submitted=(\d+) reused=(\d+)$",
                        report, re.MULTILINE)
    readbacks = re.findall(r"^QR_PATH_SAMPLE generation=([1-9]\d*) frame=([1-9]\d*) "
                           r"hits=(\d+) lit=(\d+)$", report, re.MULTILINE)
    require(len(counts) == report.count("QR_PATH_COVERAGE") == last_epoch
            and len(readbacks) == report.count("QR_PATH_SAMPLE") == last_epoch
            and len(totals) == report.count("QR_PATH_SUMMARY") == 1
            and len(samples) == report.count("QR_PATH_VIEW") == last_epoch
            and "QR_PATH_FALLBACK" not in report and "QR_PATH_REASON" not in report,
            "Incomplete path view or raster fallback.")
    frames, resets, fallbacks = map(int, totals[0])
    expected = 6 if opts.warm else ((3 if opts.mode == "classic" else 2) if opts.series else 1)
    require(last_epoch >= expected and last_epoch <= resets <= frames <= delivered
            and frames >= 2 * last_epoch and not fallbacks, "Incomplete path submissions.")
    for number, sample in enumerate(samples, 1):
        epoch, triangles, moving, lights, lamps, skipped = map(int, sample[:6])
        sun = int(sample[6] or 0)
        spots = int(sample[7] or 0)
        require(epoch == number and triangles <= 1048576 and moving <= 1048576
                and spots <= lamps - sun <= 4064 and 0 <= lights - lamps <= 32
                and skipped <= 1023 + 1048576, "Invalid path sample.")
        print("Path view generation", epoch, "map points", lamps - sun - spots, "spots", spots,
              "sun", sun, "eye light", lamps == 0)
    check = getattr(opts, "check_targets", False)
    pixels_total = 1280 * 720 if check else 960 * 540
    required_sets = []
    target_frames = re.findall(r"^QR_PATH_INPUTS generation=[1-9]\d* frame=([1-9]\d*) mode=1 "
                               r"input=1280x720 output=3840x2160 images=6$", report, re.MULTILINE)
    if check:
        require(len(target_frames) == last_epoch and resets >= 2 * last_epoch,
                "Missing reconstruction target transition.")
    spans = []
    total = prior = reused_total = 0
    for number, (coverage, pixels) in enumerate(zip(counts, readbacks), 1):
        epoch, eligible, submitted, reused = map(int, coverage)
        required_resets = 2 if check else 1
        require(int(submitted > required_resets) <= reused <= submitted - required_resets,
                "Missing stable camera history or impossible reuse count.")
        reused_total += reused
        observed, frame, hits, lit = map(int, pixels)
        require(epoch == observed == number and eligible == submitted >= 2
                and prior < frame and 100 <= lit <= hits <= (pixels_total + 30) // 31,
                "Missing traced camera or pre-overlay sample.")
        spans.append((frame, submitted))
        prior = frame
        total += submitted
        if check:
            prior = int(target_frames[number - 1])
            require(frame < prior <= 0xffffffff, "Reused or invalid reconstruction frame.")
            for output, sequence in (("2560x1440", frame), ("3840x2160", prior)):
                for mode, count in ((1, 6), (2, 10)):
                    required_sets.append(f"QR_PATH_INPUTS generation={epoch} frame={sequence} mode={mode} "
                                         f"input=1280x720 output={output} images={count}")
    actual = [line for line in report.splitlines() if "QR_PATH_INPUTS" in line]
    require(actual == required_sets, "Unexpected or missing reconstruction inputs.")
    require(total == frames and reused_total + resets == frames, "Path totals disagree.")
    if getattr(opts, "path_timing", False):
        for generation, row in enumerate(path_timings(report, spans), 1):
            print("Path stages cast/motion/resolve/overlay/total p50/p95/p99 generation", generation, row)
    else:
        require("QR_PATH_TIME" not in report, "Unexpected path timing.")
    print("Path view submissions", frames, "generations", last_epoch, "resets", resets)


def verify(run, opts, target, delivered, last_epoch=0):
    log = (run / "engine.txt").read_text(errors="replace")
    report = (run / "presentation.txt").read_text(errors="replace")
    for line in report.splitlines():
        if line.startswith(("QR_PRESET ", "QR_FALLBACK ", "QR_VIEW_OK ")):
            print(line)
        elif getattr(opts, "path_view", False) and not opts.exercise:
            # Interactive runs may continue with raster. Surface only bounded
            # renderer diagnostics, never the rest of the private log.
            if re.fullmatch(r"QR_PATH_FALLBACK [a-z0-9_]{1,64}", line):
                print(line)
            elif re.fullmatch(r"QR_PATH_VIEW generation=[1-9][0-9]{0,9} triangles=[1-9][0-9]{0,6} "
                              r"moving=[0-9]{1,7} lights=[0-9]{1,4} map_lights=[0-9]{1,4} skipped=[0-9]{1,7}"
                              r"(?: sun=[01](?: spots=[0-9]{1,4})?)?", line):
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
    if getattr(opts, "trace_world", False):
        verify_world(report, opts, last_epoch)
    if getattr(opts, "path_view", False) and opts.exercise:
        verify_path(report, opts, last_epoch, delivered)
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
    (run / "AppData" / "Local").mkdir(parents=True, exist_ok=True)
    if getattr(opts, "path_view", False):
        for name in ("path_targets.gd", "reconstruction_images.gd", "path_view.gd", "path_camera.gd", "path_materials.gd", "path_present.gd",
                     "path_present.vert", "path_present.frag", "path_exposure.glsl", "motion_pass.gd", "motion.glsl",
                     "path_resolve.gd", "path_temporal.glsl", "path_spatial.glsl"):
            shutil.copyfile(HERE / name, project / name)
    if getattr(opts, "trace_world", False) or getattr(opts, "path_view", False):
        for name in ("world_atlas.gd", "world_trace.gd", "path_scene.gd", "path_trace.glsl"):
            shutil.copyfile(HERE / name, project / name)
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
    extra = INPUT_TIMING_BYTES if getattr(opts, "input_timing", False) else 0
    view_stamp = VIEW_STAMP_BYTES if getattr(opts, "path_view", False) else 0
    with mmap.mmap(-1, size + extra + view_stamp, tagname=session) as buf, output.open("wb") as console, \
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
            if getattr(opts, "path_view", False) and b"QR_PATH_FALLBACK unsupported" in output.read_bytes():
                engine_env.pop("QR_PATH_VIEW", None)
                engine_env.pop("QR_TRACE_WORLD", None)
            engine = sp.Popen(args, cwd=run, env=engine_env, stdout=stream, stderr=sp.STDOUT)
            last_epoch = monitor(engine, view, buf, offset, run, opts)
        finally:
            (run / "finish").touch()
            if opts.exercise:
                time.sleep(.8)
            struct.pack_into("<I", buf, 4, 1)
            stop(engine)
            stop(view)
        require(engine.returncode == view.returncode == 0, "Check the local engine and presentation logs.")
        delivered = struct.unpack_from("<8I", buf)[4]
        if extra:
            print("Native event queue in microseconds, rounded-up percentiles", input_timing(buf[size:size + extra]))
    verify(run, opts, target, delivered, last_epoch)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=MODES)
    parser.add_argument("--renderer", choices=RENDERERS, default="native")
    parser.add_argument("--preset", choices=PRESETS, default="faithful")
    parser.add_argument("--deny-rt", action="store_true")
    parser.add_argument("--input-timing", action="store_true",
                        help="Measure the developer event queue from ingress to engine dequeue.")
    parser.add_argument("--path-timing", action="store_true",
                        help="Measure the path stages using paired device timestamps.")
    parser.add_argument("--check-targets", action="store_true",
                        help="Check SR and RR resource sets for both output targets without evaluation.")
    parser.add_argument("--path-view", action="store_true",
                        help="Experimental scene tracing with native overlays and raster fallback.")
    parser.add_argument("--trace-world", action="store_true",
                        help="Sample scene ray queries offscreen once per generation.")
    tests = parser.add_mutually_exclusive_group()
    for flag in ("exercise", "quick", "series", "warm"):
        tests.add_argument("--"+flag, action="store_true")
    tests.add_argument("--replay", type=int, metavar="COMMANDS")
    parser.add_argument("--rate", type=int, choices=(0, 60, 85, 125), default=85)
    opts = parser.parse_args()
    if opts.input_timing and (opts.renderer != "native" or opts.replay is not None):
        parser.error("Input timing requires native rendering and live events.")
    if opts.path_timing and (not opts.path_view or opts.check_targets
                             or not (opts.quick or opts.exercise or opts.series or opts.warm)):
        parser.error("Use --path-timing with --path-view and an exercise without --check-targets.")
    if opts.check_targets and (not opts.path_view or not (opts.quick or opts.exercise or opts.series)):
        parser.error("Use --check-targets with --path-view and --quick, --exercise or --series.")
    if opts.path_view and (opts.renderer != "native" or opts.deny_rt or opts.trace_world
                           or opts.replay is not None or opts.preset != "faithful"):
        parser.error("Use --path-view alone with native faithful rendering and live frames.")
    if opts.trace_world and (opts.renderer != "native" or opts.deny_rt or opts.replay is not None):
        parser.error("World diagnostics require native rendering, enabled ray queries and live frames.")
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
