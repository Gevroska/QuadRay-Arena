"""Run P1 probes against the existing external lab. No game data or downloads."""
from pathlib import Path
import argparse
import math
import struct
import os
import re
import shutil
import subprocess as sp
import sys
import tempfile

from prep import ROOT, PINS, child, external, require, run, source

NATIVE = ROOT / "native"
FLAGS = ("-std=c++17", "-Wall", "-Wextra", "-Werror", "-O2", "-static", "-I", NATIVE)


# Synthetic checker for the native scene contract. This is separate from the
# runtime reader. It accepts an immutable, complete packet, never shared memory.
SCENE_V4 = 0x51520004
HEADER = struct.Struct("<16I")
DRAW = struct.Struct("<20f9I4i3I")
VERTEX = struct.Struct("<7fI")
CAMERA = struct.Struct("<14f2I")


def inspect_scene(packet: bytes, previous: int = 0) -> tuple[int, int, int]:
    """Return sequence, draw count and triangle count for a complete v4 packet.

    The caller owns a single generation and supplies its last accepted sequence.
    Rejection leaves caller state untouched. This diagnostic can run off-thread.
    """
    if type(packet) is not bytes or not HEADER.size <= len(packet) <= 16 * 1024**2:
        raise ValueError("invalid packet")
    if type(previous) is not int or previous < 0:
        raise ValueError("invalid generation cursor")
    h = HEADER.unpack_from(packet)
    draws, size, trailing, sequence = h[1], h[2], h[12], h[13]
    start = HEADER.size + size
    end = start + draws * DRAW.size
    if (h[0] != SCENE_V4 or not 1 <= draws <= 4096 or not size
            or size % (3 * VERTEX.size) or len(packet) != end + trailing
            or sequence <= previous or any(h[3:5])
            or (any(h[14:]) and (h[15] != 0x51520402 or h[14] > 0x7fffffff))):
        raise ValueError("invalid scene header")
    counts = [0] * 4
    vertices = 0
    dual = 0
    for pos in range(start, end, DRAW.size):
        record = DRAW.unpack_from(packet, pos)
        combine, reserved, kind, primary, secondary, cull, bias, n = record[21:29]
        if (not all(math.isfinite(x) for x in record[:20])
                or not all(0 <= z <= 1 for z in record[16:18])
                or record[18] != vertices or record[19] or reserved
                or record[33] > 1 or record[34] > 2 or record[35] > 5
                or (kind == 2 and (record[33] or record[34])) or (kind != 2 and record[35])
                or kind >= 4 or combine >= 4 or cull >= 3 or bias >= 2
                or not 1 <= primary < 8192 or secondary >= 8192
                or bool(secondary) != bool(combine) or not n or n % 3
                or min(record[31:33]) <= 0):
            raise ValueError("invalid draw")
        vertices += n
        counts[kind] += 1
        dual += bool(combine)
    if (vertices * VERTEX.size != size or tuple(counts) != h[5:9]
            or h[9] != dual or h[10] > draws):
        raise ValueError("inconsistent scene totals")
    for pos in range(HEADER.size, start, VERTEX.size):
        if not all(math.isfinite(x) for x in VERTEX.unpack_from(packet, pos)[:7]):
            raise ValueError("nonfinite vertex")
    if trailing:
        if trailing < CAMERA.size:
            raise ValueError("short camera")
        camera = CAMERA.unpack_from(packet, end)
        points = camera[14]
        if (points > 36864 or points % 3 or camera[15] or min(camera[12:14]) <= 0
                or not all(map(math.isfinite, camera[:14]))
                or trailing != CAMERA.size + 12 * points):
            raise ValueError("invalid ray geometry")
        for (x,) in struct.iter_unpack("<f", memoryview(packet)[end + CAMERA.size:]):
            if not math.isfinite(x):
                raise ValueError("nonfinite caster")
    return sequence, draws, vertices // 3


def fixture_result(tmp: Path) -> str:
    try:
        out = run(tmp / "fixture.exe", cwd=tmp, quiet=True, timeout=30)
        require(re.fullmatch(r"QR_HOST queue_age_us=[0-9]{1,20} dispatch_ns=[0-9]{1,20}\n"
                             r"QR_QUERIES samples=1024 total_ns=[0-9]{1,20}", out),
                "Unexpected native fixture report.")
        return out
    except sp.CalledProcessError as exc:
        for line in (exc.stdout or "").splitlines():
            if re.fullmatch(r"Replay mode=[12] hz=(?:0|60|85|125) run=[0-9]{1,2} index=[0-9]{1,5} "
                            r"field=(?:number|server_ms|angles\[[012]\]|buttons|weapon|forward|right|up|"
                            r"order|time_us|kind|enqueue|pump|delivered_pairs|pump_count|oldest_age_us) "
                            r"expected=-?[0-9]{1,20} actual=-?[0-9]{1,20}", line):
                raise ValueError(line) from None
        raise


def native(tmp: Path) -> None:
    main = tmp / "main.cpp"
    main.write_text(r'''#include "contracts.hpp"
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <io.h>
using namespace qr::v1;

// Windows x64 only, two little-endian uint64 values per message.
int child() {
    _setmode(_fileno(stdin), _O_BINARY);
    _setmode(_fileno(stdout), _O_BINARY);
    Host *h = create();
    if (!h || start(h, Mode::free, 1) != Status::ok) return 4;
    for (std::uint64_t n = 1; n <= 65; ++n) {
        std::uint64_t msg[2]{};
        if (std::fread(msg, sizeof(msg), 1, stdin) != 1) return 5;
        if (n == 65 && msg[0] == 0 && msg[1] == version)
            return stop(h) == Status::ok && destroy(h) == Status::ok ? 0 : 6;
        if (msg[0] != n || n == 65) return 7;
        if (enqueue(h, {msg[1], n, Kind::focus, 1, 0}) != Status::ok) return 8;
        auto echo = [](void *p, const Input &in) noexcept {
            auto *out = static_cast<std::uint64_t *>(p);
            out[0] = in.order;
            out[1] = in.time_us;
        };
        std::uint64_t reply[2]{};
        if (pump(h, msg[1], 1, echo, reply).count != 1 ||
            std::fwrite(reply, sizeof(reply), 1, stdout) != 1 || std::fflush(stdout)) return 9;
    }
    return 10;
}

int main(int argc, char **argv) {
    if (argc == 2 && !std::strcmp(argv[1], "--pipe-v1")) return child();
    if (argc != 1) return 11;
    if (!host_test()) return 1;
    if (!replay_test()) return 2;
    if (!queries_test()) return 3;
    return 0;
}
''')
    run("g++", *FLAGS, main, *(NATIVE / f"{n}.cpp" for n in ("host", "replay", "queries")),
        "-o", "fixture.exe", cwd=tmp)
    print(fixture_result(tmp))
    try:
        run(tmp / "fixture.exe", "--pipe-v2", cwd=tmp, quiet=True, timeout=10)
    except sp.CalledProcessError as exc:
        require(exc.returncode == 11, "Version mismatch failed unexpectedly.")
    else:
        raise ValueError("Unsupported pipe version accepted.")
    print("QR_TRANSPORT_OK")


def lifecycle(lab: Path, tmp: Path, gpu: bool) -> None:
    exe = Path(os.environ["QUADRAY_GODOT"]).resolve(strict=True)
    require(exe.is_relative_to(lab) and exe.is_file(), "Expected editor in external lab.")
    version = run(exe, "--version", cwd=tmp, quiet=True)
    require("4.8.stable.official." + PINS["godot"][1][:9] in version, "Unexpected editor.")
    run(exe, "--headless", "--dump-gdextension-interface", cwd=tmp, quiet=True)
    run("g++", *FLAGS, "-I.", "-shared", NATIVE / "extension.cpp", NATIVE / "host.cpp",
        "-o", "boundary.dll", cwd=tmp)
    (tmp / "project.godot").write_text('config_version=5\n[application]\nconfig/name="QuadRayBoundary"\n')
    (tmp / "boundary.gdextension").write_text(
        '[configuration]\nentry_symbol="qr_entry"\ncompatibility_minimum="4.8"\n'
        '[libraries]\nwindows.x86_64="res://boundary.dll"\n')
    shutil.copyfile(ROOT / "tests/lifecycle.gd", tmp / "lifecycle.gd")
    flags = ["--rendering-method", "forward_plus", "--rendering-driver", "vulkan",
             "--resolution", "128x128"] if gpu else ["--headless"]
    out = run(exe, *flags, "--audio-driver", "Dummy", "--log-file", tmp / "session.log",
              "--disable-crash-handler", "--script", "lifecycle.gd", "--", *(["--gpu"] if gpu else []),
              cwd=tmp, quiet=True, timeout=45)
    lifecycle_report(out, gpu)


def lifecycle_report(out: str, gpu: bool) -> None:
    markers = [line for line in out.splitlines() if line.startswith("QR_")]
    expected = ["QR_FORWARD_VULKAN"] if gpu else []
    number = r"[0-9]{1,20}"
    expected += [f"QR_PIPE samples=64 p50_us={number} p95_us={number} p99_us={number}"]
    expected += ["QR_OPEN", f"QR_CLOSE max_age_us={number}"] * 3 + ["QR_LIFECYCLE_OK"]
    require("ERROR:" not in out and len(markers) == len(expected) and
            all(re.fullmatch(fmt, line) for fmt, line in zip(expected, markers)), "Lifecycle failed.")
    print(*markers, sep="\n")


def lighting(lab: Path, tmp: Path) -> None:
    exe = Path(os.environ["QUADRAY_GODOT"]).resolve(strict=True)
    require(exe.is_relative_to(lab) and exe.is_file(), "Expected editor in external lab.")
    version = run(exe, "--version", cwd=tmp, quiet=True)
    require("4.8.stable.official." + PINS["godot"][1][:9] in version, "Unexpected editor.")
    (tmp / "project.godot").write_text('config_version=5\n[application]\nconfig/name="QuadRayLight"\n')
    for name in ("lighting.gd", "lighting.gdshader"):
        shutil.copyfile(ROOT / "tests" / name, tmp / name)
    out = run(exe, "--rendering-method", "forward_plus", "--rendering-driver", "vulkan",
              "--resolution", "128x128", "--audio-driver", "Dummy", "--disable-crash-handler",
              "--log-file", tmp / "light.log", "--script", "lighting.gd", cwd=tmp, quiet=True, timeout=100)
    markers = [line for line in out.splitlines() if line.startswith("QR_")]
    require("ERROR:" not in out and markers == ["QR_LIGHTING_OK"], "Lighting check failed.")
    print(markers[0])


def renderer(lab: Path, tmp: Path) -> None:
    # Compile a caller only in the lab. Resolve types from the pinned external headers.
    src = source(lab, "ioq3")
    directory = child(child(lab, "io-build"), "Debug")
    caller = tmp / "caller.c"
    caller.write_text('''#define USE_RENDERER_DLOPEN 1
#include "qcommon/q_shared.h"
#include "renderercommon/tr_public.h"
#include <windows.h>
static int warnings;
static void QDECL message(int level, const char *fmt, ...) {
    (void)level; (void)fmt;
    ++warnings;
}
int main(int argc, char **argv) {
    if (argc != 2 || REF_API_VERSION != 8) return 1;
    HMODULE dll = LoadLibraryExA(argv[1], NULL, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR |
                               LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!dll) return 2;
    GetRefAPI_t query = (GetRefAPI_t)GetProcAddress(dll, "GetRefAPI");
    if (!query) return 3;
    refimport_t imports = {0};
    imports.Printf = message;
    if (query(7, &imports) || warnings != 1) return 4;
    refexport_t *r = query(8, &imports);
    if (!r || warnings != 1 || !r->BeginRegistration || !r->EndRegistration ||
        !r->LoadWorld || !r->SetWorldVisData || !r->BeginFrame || !r->EndFrame ||
        !r->RenderScene || !r->ModelBounds || !r->LerpTag || !r->MarkFragments ||
        !r->LightForPoint || !r->GetEntityToken || !r->inPVS || !r->Shutdown) return 5;
    return FreeLibrary(dll) ? 0 : 6;
}
''')
    run("gcc", "-std=c11", "-I", src / "code", caller, "-o", "caller.exe", cwd=tmp)
    for dll in ("renderer_opengl1.dll", "renderer_opengl2.dll"):
        run(tmp / "caller.exe", child(directory, dll), cwd=tmp, quiet=True, timeout=15)
        print("QR_API", dll, "7 rejected, 8 accepted")


def rays(lab: Path, tmp: Path) -> None:
    """Request a synthetic dispatch and separately force the raster decision."""
    exe = Path(os.environ["QUADRAY_GODOT"]).resolve(strict=True)
    require(exe.is_relative_to(lab) and exe.is_file(), "Expected editor in external lab.")
    version = run(exe, "--version", cwd=tmp, quiet=True)
    require("4.8.stable.official." + PINS["godot"][1][:9] in version, "Unexpected editor.")
    (tmp / "project.godot").write_text('config_version=5\n[application]\nconfig/name="QuadRayRays"\n')
    for name in ("ray.gd", "shadow.glsl"):
        shutil.copyfile(ROOT / "tests" / name, tmp / name)
    for deny in (True, False):
        output = run(exe, "--rendering-method", "forward_plus", "--rendering-driver", "vulkan",
                     "--resolution", "128x128", "--audio-driver", "Dummy", "--disable-crash-handler",
                     "--log-file", tmp / "ray.log", "--script", "ray.gd", "--",
                     *(["--deny-rt"] if deny else []), cwd=tmp, quiet=True, timeout=100)
        markers = [line for line in output.splitlines() if line.startswith("QR_RAY_")]
        success = "QR_RAY_OK trials=3 pixels_per_trial=32 hits=8,8,0"
        require("ERROR:" not in output and markers in ([success], ["QR_RAY_FALLBACK"]),
                "Ray probe failed.")
        if deny:
            require(markers == ["QR_RAY_FALLBACK"], "Capability denial did not select fallback.")
        print("Forced denial" if deny else "Device result", markers[0])


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--gpu", action="store_true")
    group.add_argument("--lighting", action="store_true", help="Run the independent shader draw check.")
    group.add_argument("--ray", action="store_true", help="Run the independent hardware probe only.")
    args = parser.parse_args()
    require(not os.environ.get("QUADRAY_DATA"), "Unset game data for synthetic checks.")
    lab = external("QUADRAY_LAB")
    with tempfile.TemporaryDirectory(dir=lab, prefix="boundary-") as directory:
        tmp = Path(directory)
        if args.ray:
            return rays(lab, tmp)
        if args.lighting:
            return lighting(lab, tmp)
        native(tmp)
        renderer(lab, tmp)
        lifecycle(lab, tmp, args.gpu)


if __name__ == "__main__":
    try:
        main()
    except sp.CalledProcessError as exc:
        sys.exit(f"Probe failed with exit {exc.returncode}.")
    except (ValueError, KeyError, OSError, sp.TimeoutExpired) as exc:
        sys.exit(str(exc) if type(exc) is ValueError else "Check external setup and timeouts.")
