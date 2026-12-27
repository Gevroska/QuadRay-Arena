# SPDX-License-Identifier: GPL-2.0-or-later
"""Build the offline Windows integration in a fresh external directory."""
from pathlib import Path
import argparse
import os
import re
import shutil
import subprocess as sp
import sys
import tarfile
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
sys.path.insert(0, str(ROOT / "tools"))
from prep import PINS, child, external, require, run, source

MODES = ("free", "classic", "live")
RENDERERS = ("native", "comparison")
BINARIES = ("ioquake3.exe", "renderer_opengl1.dll", "SDL2.dll")
MODULES = ("cgame.qvm", "qagame.qvm", "ui.qvm")


def targets(mode, renderer):
    if renderer == "native":
        return ("native",)
    return ("fx", "play") if mode == "classic" else ("fx",)


def export(src, dest, revision, entries):
    dest.mkdir()
    with tempfile.TemporaryFile(dir=dest.parent) as data:
        sp.run(["git", "archive", "--format=tar", revision, *entries],
               cwd=src, stdout=data, check=True)
        data.seek(0)
        with tarfile.open(fileobj=data) as archive:
            archive.extractall(dest, filter="data")


def apply_edits(code, recipe):
    """Apply one layer against original one-based line numbers in that layer."""
    changes = {}
    current = None
    for line in (HERE / (recipe + ".edits")).read_text(encoding="utf-8").splitlines():
        if line.startswith("//"):
            continue
        if line.startswith("+") and current is not None:
            current.append(line[1:])
            continue
        match = re.fullmatch(r"@@ ([a-z0-9_]+/[a-z0-9_]+\.[ch]) ([1-9]\d*) (\d+)", line)
        require(match, "Unknown source edit.")
        key, start, count = match.groups()
        current = []
        changes.setdefault(key, []).append((int(start)-1, int(count), current))
    require(changes, "Empty source edit.")
    for key, edits in changes.items():
        path = code / key
        require(path.resolve() == path, "Unexpected source link.")
        lines = path.read_text(encoding="utf-8").splitlines()
        limit = len(lines)
        for start, count, replacement in reversed(edits):
            require(start + count <= limit, "Unordered or overlapping edits.")
            lines[start:start+count] = replacement
            limit = start
        path.write_text("\n".join(lines)+"\n", encoding="utf-8", newline="\n")
    return set(changes)


def prepare(src, dest, mode, target):
    export(src, dest, PINS["ioq3"][1],
           ["COPYING.txt", "README.md", "CMakeLists.txt", "cmake", "code", "docs", "misc"])
    code = dest / "code"
    changed = apply_edits(code, "common")
    if mode != "classic":
        changed |= apply_edits(code, mode)
    if target != "fx":
        changed |= apply_edits(code, "baseline" if target == "play" else "native")
    if mode == "classic" and target == "native":
        changed |= apply_edits(code, "campaign")
    if target == "native":
        for name in ("world_bus.h", "world_extract.h", "world_models.h", "world_lamps.h", "world_frame.h"):
            shutil.copyfile(HERE / name, code / "renderergl1" / name)
    for key in changed:
        path = code / key
        notice = "// Modified for QuadRay Arena, 2026-12-27. See COPYING.txt.\n"
        path.write_bytes(notice.encode() + path.read_bytes())
    for sub in ("client", "sdl", "server", "renderergl1"):
        if target != "play":
            shutil.copyfile(HERE / "fx.h", code / sub / "fx.h")
        if sub in ("client", "sdl"):
            shutil.copyfile(HERE / "qr_bus.h", code / sub / "qr_bus.h")
        if sub != "renderergl1" or target != "play":
            shutil.copyfile(HERE / (target + "_bus.h"), code / sub / "play_bus.h")
            if target == "native":
                shutil.copyfile(HERE / "latency_input.h", code / sub / "latency_input.h")


def logged(folder, name, args, cwd):
    with (folder / (name + ".log")).open("wb") as stream:
        result = sp.run(args, cwd=cwd, stdout=stream, stderr=sp.STDOUT, timeout=1800)
    require(result.returncode == 0, "Build failed. Inspect the external " + name + ".log.")


def navigation(lab, output):
    tool = source(lab, "id", fetch=True)
    tree = output / "bspc-source"
    export(tool, tree, PINS["id"][1], ["COPYING.txt", "README.txt", "code", "common", "libs"])
    cwd = tree / "code" / "bspc"
    objects = (cwd / "Makefile").read_text().split("GAME_OBJS =")[1].split("#tetrahedron")[0]
    files = [v + ".c" for v in re.findall(r"^\s*([./a-zA-Z0-9_]+)\.o\\?$", objects, re.M)]
    require(len(files) > 45 and all((cwd/f).resolve().is_relative_to(tree) and
                                    (cwd/f).is_file() for f in files), "Unexpected BSPC source list.")
    # GCC rejects an increment of a cast pointer in the old checksum helper.
    path = cwd / "l_bsp_hl.c"
    body = path.read_text()
    require("*((char *)buffer)++" in body and "int\tchecksum = 0;" in body, "Unexpected BSPC revision.")
    body = body.replace("int\tchecksum = 0;", "char *cursor=buffer; int checksum = 0;", 1)
    body = body.replace("*((char *)buffer)++", "*cursor++")
    path.write_text("// QuadRay GCC adjustment, 2026-12-27. See COPYING.txt.\n"+body, newline="\n")
    logged(output, "bspc", ["gcc", "-O1", "-std=gnu99", "-fcommon", "-Wno-error=implicit-int",
           "-Wno-error=incompatible-pointer-types", "-Wno-error=int-conversion",
           "-Wno-error=implicit-function-declaration", "-DWIN32", "-DNDEBUG", "-D_CONSOLE",
           "-DBSPC", "-o", "bspc.exe", *files, "-lwinmm", "-lws2_32", "-lz", "-lm",
           "-lgdi32", "-luser32"], cwd)
    import arena
    maps = output / "relay" / "maps"
    maps.mkdir(parents=True)
    (maps / "relay.bsp").write_bytes(arena.resources()["maps/relay.bsp"])
    logged(output, "navigation", [cwd / "bspc.exe", "-threads", "1", "-bsp2aas", "maps/relay.bsp"],
           maps.parent)
    nav = (maps / "relay.aas").read_bytes()
    require(len(nav) > 1000 and nav.startswith(b"EAAS"), "Missing navigation mesh.")


def build(lab, editor, modes, renderers, jobs):
    require(sys.version_info >= (3, 12), "Use Python 3.12 or newer for the integration build.")
    src = source(lab, "ioq3")
    output = child(lab, "quadray")
    output.mkdir(exist_ok=True)
    external("OUTPUT", {"OUTPUT": str(output)})
    if set(modes) - {"classic"}:
        vm = lab / "io-build" / "Debug" / "baseq3" / "vm"
        require(all((vm / k).is_file() for k in MODULES), "Build the reference QVMs first.")
    session = Path(tempfile.mkdtemp(dir=output, prefix="build-"))
    print("External build", session.name, flush=True)
    version = run(editor, "--version", cwd=session, quiet=True)
    require("4.8.stable.official." + PINS["godot"][1][:9] in version, "Unexpected editor version.")
    run(editor, "--headless", "--dump-gdextension-interface", cwd=session, quiet=True)
    if "free" in modes:
        navigation(lab, session)
    from integrity import native_recipe, publish_selector
    recipes = {mode: native_recipe(mode) for mode in modes} if "native" in renderers else {}
    built = set()
    for mode in modes:
        for renderer in renderers:
            for target in targets(mode, renderer):
                print("Building", mode, target, flush=True)
                if target not in built:
                    logged(session, target, ["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror",
                           "-O2", "-static", "-I.", "-shared", HERE / (target + ".cpp"),
                           "-o", target + ".dll", "-lwinmm"], session)
                    built.add(target)
                work = session / (mode + "-" + target)
                work.mkdir()
                prepare(src, work / "engine", mode, target)
                options = ["-DBUILD_STANDALONE:BOOL=" + ("OFF" if mode == "classic" else "ON"),
                           "-DUSE_CODEC_VORBIS:BOOL=" + ("ON" if mode == "live" else "OFF")]
                disabled = ["BUILD_SERVER", "BUILD_RENDERER_GL2", "BUILD_GAME_LIBRARIES",
                            "BUILD_GAME_QVMS", "USE_OPENAL", "USE_HTTP", "USE_VOIP",
                            "USE_MUMBLE", "USE_CODEC_OPUS"]
                logged(work, "configure", ["cmake", "-S", "engine", "-B", "out", "-G", "Ninja",
                       "-DCMAKE_BUILD_TYPE=RelWithDebInfo", *options,
                       *["-D"+key+"=OFF" for key in disabled]], work)
                cache = (work / "out" / "CMakeCache.txt").read_text().splitlines()
                require(all(s[2:] in cache for s in options), "Wrong engine profile.")
                logged(work, "compile", ["cmake", "--build", "out", "--parallel", str(jobs)], work)
                folder = work / "out" / "RelWithDebInfo"
                require(all((folder/k).is_file() for k in BINARIES), "Incomplete build.")
                print("Linked", mode, target, flush=True)
    # Update selectors only after every requested build succeeded.
    for mode in modes:
        for renderer in renderers:
            publish_selector(lab, session, mode, renderer, recipe=recipes.get(mode))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", choices=MODES)
    parser.add_argument("--renderer", choices=RENDERERS)
    parser.add_argument("--jobs", type=int, default=4, choices=range(1, 33))
    options = parser.parse_args()
    require(not os.getenv("QUADRAY_DATA") and not os.getenv("QR_LIVE_ROOT"), "Unset game inputs.")
    lab = external("QUADRAY_LAB")
    editor = Path(os.environ["QUADRAY_GODOT"]).resolve(strict=True)
    require(editor.is_relative_to(lab) and editor.is_file(), "Expected editor in external lab.")
    build(lab, editor, [options.mode] if options.mode else MODES,
          [options.renderer] if options.renderer else RENDERERS, options.jobs)


if __name__ == "__main__":
    main()
