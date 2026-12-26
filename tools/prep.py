"""Windows preparation probes. No automatic uploads or game execution."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile
import zipfile
import zlib

ROOT = Path(__file__).resolve().parents[1]
PINS = json.loads((ROOT / "tools/pins.json").read_text())
NV_UNITS = (
    "drivers/streamline/streamline_context", "drivers/streamline/streamline",
    "core/extension/gdextension", "modules/mono/csharp_script",
    "servers/rendering/renderer_rd/effects/dlss",
    "servers/rendering/renderer_rd/forward_clustered/render_raytracing",
)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def external(name, env=os.environ):
    value = env.get(name)
    require(value and Path(value).is_absolute(), f"Set {name} to an absolute directory.")
    path = Path(value).resolve(strict=True)
    require(path.is_dir() and not path.is_relative_to(ROOT) and not ROOT.is_relative_to(path),
            "Use a separate external directory.")
    for parent in (path, *path.parents):
        require(not any((parent / marker).exists() for marker in (".git", ".stfolder")),
                "Repository or Syncthing boundary detected.")
    return path


def child(root, name):
    path = root / name
    require(path.resolve() == path, "Unexpected link in external layout.")
    return path


def run(*args, cwd, quiet=False, timeout=180):
    opts = {}
    if os.name == "nt":
        info = sp.STARTUPINFO()
        info.dwFlags |= sp.STARTF_USESHOWWINDOW
        info.wShowWindow = 0
        opts["startupinfo"] = info
    result = sp.run(args, cwd=cwd, timeout=timeout, check=True,
                    stdout=sp.PIPE if quiet else None, stderr=sp.STDOUT if quiet else None,
                    text=True, errors="replace", **opts)
    return (result.stdout or "").strip()


def doctor():
    print("Python", sys.version.split()[0])
    for tool, option in (("git", "--version"), ("cmake", "--version"), ("ninja", "--version"),
                         ("gcc", "--version"), ("scons", "--version"), ("dotnet", "--list-sdks")):
        if not shutil.which(tool):
            print(tool, "unavailable")
            continue
        version = run(tool, option, cwd=ROOT, quiet=True).splitlines()
        line = next((v.strip() for v in version if "SCons: v" in v), version[0] if version else "no SDK")
        print(tool, line.split(" [")[0])
    for key in ("QUADRAY_LAB", "QUADRAY_DATA", "QUADRAY_GODOT"):
        print(key, "set" if os.environ.get(key) else "unset")


def source(lab, key, fetch=False):
    repo, revision = PINS[key]
    path = child(lab, key)
    if fetch and not path.exists():
        path.mkdir()
        run("git", "init", "-q", cwd=path)
        url = f"https://github.com/{repo}.git"
        run("git", "fetch", "--no-tags", "--depth=1", url, revision, cwd=path, timeout=600)
        run("git", "checkout", "--detach", revision, cwd=path)
    require((path / ".git").is_dir(), "Missing external source. See the setup instructions.")
    require(run("git", "rev-parse", "HEAD", cwd=path, quiet=True) == revision,
            "Unexpected revision. Keep the checkout and use a fresh lab.")
    require(not run("git", "status", "--porcelain", "--untracked-files=no", cwd=path, quiet=True),
            "Tracked upstream changes detected.")
    print(key, revision, flush=True)
    return path


def reference(lab):
    src = source(lab, "ioq3", fetch=True)
    out = child(lab, "io-build")
    run("cmake", "-S", src, "-B", out, "-G", "Ninja", "-DCMAKE_BUILD_TYPE=Debug",
        "-DUSE_HTTP=OFF", "-DUSE_VOIP=OFF", "-DUSE_MUMBLE=OFF", cwd=lab)
    run("cmake", "--build", out, "--parallel", "4", cwd=lab, timeout=1800)
    folder = out / "Debug"
    for target in ("ioq3ded.exe", "ioquake3.exe", "renderer_opengl1.dll", "renderer_opengl2.dll",
                   "baseq3/vm/qagame.qvm", "baseq3/vm/cgame.qvm", "baseq3/vm/ui.qvm"):
        require((folder / target).stat().st_size > 0, "Missing reference output.")
    for exe in ("ioq3ded.exe", "ioquake3.exe"):
        run(folder / exe, "--version", cwd=folder, quiet=True, timeout=15)
    print("Reference outputs and version exits OK")


def fork(lab):
    src = source(lab, "nv", fetch=True)
    targets = [f"bin/obj/{unit}.windows.editor.x86_64.o" for unit in NV_UNITS]
    run("scons", "platform=windows", "arch=x86_64", "target=editor", "use_mingw=yes",
        "d3d12=no", "vulkan=yes", "module_mono_enabled=yes", "use_streamline=yes",
        "winrt=no", "accesskit=no", "angle=no", "-j2", *targets, cwd=src, timeout=1200)
    require(all((src / t).stat().st_size for t in targets), "Missing fork object.")
    print("Six native objects only. Editor, managed assemblies and runtime remain untested.")


def smoke(lab, gpu):
    exe = Path(os.environ["QUADRAY_GODOT"]).resolve(strict=True)
    require(exe.is_relative_to(lab) and exe.is_file(), "Use a verified editor in the lab.")
    with tempfile.TemporaryDirectory(dir=lab, prefix="probe-") as directory:
        tmp = Path(directory)
        version = run(exe, "--version", cwd=tmp, quiet=True)
        require("4.8.stable.official." + PINS["godot"][1][:9] in version,
                "Unexpected editor version.")
        run(exe, "--headless", "--dump-gdextension-interface", cwd=tmp, quiet=True)
        run("gcc", "-std=c11", "-Wall", "-Wextra", "-Werror", "-shared", "-I.",
            ROOT / "tests/probe.c", "-o", "probe.dll", cwd=tmp)
        (tmp / "project.godot").write_text('config_version=5\n[application]\nconfig/name="QuadRayProbe"\n')
        (tmp / "probe.gdextension").write_text(
            '[configuration]\nentry_symbol="qr_probe"\ncompatibility_minimum="4.8"\n'
            '[libraries]\nwindows.x86_64="res://probe.dll"\n')
        shutil.copyfile(ROOT / "tests/probe.gd", tmp / "probe.gd")
        flags = ["--rendering-method", "forward_plus", "--rendering-driver", "vulkan",
                 "--resolution", "64x64"] if gpu else ["--headless"]
        output = run(exe, *flags, "--audio-driver", "Dummy", "--log-file", str(tmp / "probe.log"),
                     "--script", "probe.gd", "--", *(["--gpu"] if gpu else []),
                     cwd=tmp, quiet=True, timeout=60)
        require(all(token in output for token in ("QR_EXTENSION_READY", "QR_SMOKE_OK"))
                and (not gpu or "QR_VULKAN" in output) and "ERROR:" not in output,
                "Probe did not complete cleanly.")
        print(version)
        print("\n".join(line for line in output.splitlines() if line.startswith("QR_")))


def data_status(folder):
    base = child(folder, "baseq3")
    require(base.is_dir(), "Expected an external installation with baseq3.")
    missing = damaged = 0
    for index in range(9):
        pak = child(base, f"pak{index}.pk3")
        if not pak.is_file():
            missing += 1
            continue
        try:
            with zipfile.ZipFile(pak) as archive:
                entries = archive.infolist()
                if not entries:
                    damaged += 1
                # Read by entry, since multiple central directory records can share a name.
                for entry in entries:
                    with archive.open(entry) as stream:
                        while stream.read(1024 * 1024):
                            pass
        except (OSError, EOFError, RuntimeError, zipfile.BadZipFile, zlib.error):
            damaged += 1
    return missing, damaged


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["doctor", "reference", "fork", "smoke", "gpu", "data"])
    action = parser.parse_args().action
    if action == "doctor":
        return doctor()
    if action == "data":
        missing, damaged = data_status(external("QUADRAY_DATA"))
        require(not missing and not damaged,
                "Local package validation failed. Keep the original and check a clean installation.")
        print("Numbered package set passes ZIP checks. Authenticity and load order unverified.")
        return
    lab = external("QUADRAY_LAB")
    if os.environ.get("QUADRAY_DATA"):
        data = external("QUADRAY_DATA")
        require(not data.is_relative_to(lab) and not lab.is_relative_to(data),
                "Separate private data and lab directories.")
    if action in ("reference", "fork"):
        return (reference if action == "reference" else fork)(lab)
    smoke(lab, action == "gpu")


if __name__ == "__main__":
    try:
        main()
    except ValueError as exc:
        sys.exit(str(exc))
    except sp.CalledProcessError as exc:
        if exc.stdout:
            print(exc.stdout[-1600:], file=sys.stderr)
        sys.exit(f"External command failed ({exc.returncode}).")
    except (OSError, KeyError, sp.TimeoutExpired):
        sys.exit("Check local setup, permissions and command availability.")
