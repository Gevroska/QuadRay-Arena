# SPDX-License-Identifier: GPL-2.0-or-later
"""Exercise the Windows world mapping and producer with synthetic CPU data."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
import uuid

from tools import prep


SOURCE = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include <assert.h>
#include <process.h>
#include "native_bus.h"
#define QR_WORLD_TRANSPORT
#include "world_bus.h"

// Stub only the renderer inputs and extraction. Keep the actual submission
// logic, interlocked operations and named section in both processes.
typedef struct { int value; } msurface_t;
typedef struct { msurface_t *firstSurface; int numSurfaces; } bmodel_t;
typedef struct { bmodel_t *bmodels; msurface_t *surfaces; int numsurfaces; } world_t;
static msurface_t surface;
static bmodel_t model = {&surface, 1};
static world_t scene = {&model, &surface, 1};
static struct { world_t *world; } tr = {&scene};
static struct { LONG connected, epoch; } session = {1, 7}, *shared = &session;
static unsigned ids[] = {42}, extractions;
int qr_ready = 1;

static int qr_extract_world(QRWorld *out, const bmodel_t *source, const unsigned *textures) {
    assert(out->state == 1 && out->generation == (unsigned)shared->epoch);
    assert(!out->triangles && !out->materials && !out->table[0].texture);
    ++extractions;
    out->triangles = out->materials = 1;
    out->surfaces = source->numSurfaces;
    out->table[0].texture = textures[0];
    out->vertices[2].xyz[0] = -12.5f;
    out->vertices[2].tint = 0xff123456u;
    return 1;
}

// SUBMIT

static HANDLE section;
static QRWorld *create_world(void) {
    HANDLE handle = NULL;
    QRWorld *result = qr_world_map(&handle);
    if (result) section = handle;
    else assert(!handle);
    return result;
}

static void check_opt_in(void) {
    // Run before creation and again with a live section to test both paths.
    const char *invalid[] = {"", "0", "true", "01", "1 "};
    for (size_t i = 0; i < sizeof invalid / sizeof *invalid; ++i) {
        assert(!_putenv_s("QR_TRACE_WORLD", invalid[i]));
        assert(!qr_world_enabled() && !create_world() && !qr_world_map(0));
    }
    assert(!_putenv_s("QR_TRACE_WORLD", "1"));
    assert(!_putenv_s("QR_DESKTOP", "1"));
    assert(!qr_world_enabled() && !create_world() && !qr_world_map(0));
    assert(!_putenv_s("QR_PATH_VIEW", "1"));
    assert(!_putenv_s("QR_DESKTOP_WORLD", "1"));
    assert(!qr_world_enabled() && !create_world() && !qr_world_map(0));
    assert(!_putenv_s("QR_TRACE_WORLD", ""));
    assert(qr_world_enabled() && !create_world());
    const char *flags[] = {"QR_DESKTOP", "QR_PATH_VIEW", "QR_DESKTOP_WORLD"};
    for (size_t j = 0; j < sizeof flags / sizeof *flags; ++j) {
        for (size_t i = 0; i < sizeof invalid / sizeof *invalid; ++i) {
            assert(!_putenv_s(flags[j], invalid[i]));
            assert(!qr_world_enabled() && !create_world() && !qr_world_map(0));
        }
        assert(!_putenv_s(flags[j], "1"));
    }
    assert(!_putenv_s("QR_PATH_VIEW", ""));
    assert(!_putenv_s("QR_DESKTOP_WORLD", ""));
    assert(!_putenv_s("QR_TRACE_WORLD", "1"));
    assert(!_putenv_s("QR_DESKTOP", "0"));
    assert(!qr_world_enabled() && !create_world() && !qr_world_map(0));
    assert(!_putenv_s("QR_DESKTOP", ""));
    assert(qr_world_enabled());
}

int main(int argc, char **argv) {
    assert(qr_world_enabled());
    if (argc == 2 && !strcmp(argv[1], "invalid")) {
        assert(!qr_world_map(0) && !create_world());
        return 0;
    }
    if (argc == 2 && !strcmp(argv[1], "submit")) {
        assert(!create_world());
        assert(QR_SubmitWorld() && QR_SubmitWorld() && extractions == 1);
        return 0;
    }

    check_opt_in();
    assert(!qr_world_map(0) && !QR_SubmitWorld());
    QRWorld *host = create_world();
    assert(host && !host->state && !host->generation);
    check_opt_in();
    if (argc == 2 && !strcmp(argv[1], "desktop")) {
        assert(!_putenv_s("QR_DESKTOP", "1"));
        assert(!_putenv_s("QR_PATH_VIEW", "1"));
        assert(!_putenv_s("QR_DESKTOP_WORLD", "1"));
        assert(!_putenv_s("QR_TRACE_WORLD", ""));
    }
    assert(_spawnl(_P_WAIT, ".\\check.exe", "check.exe", "submit", (char *)NULL) == 0);
    assert(!_putenv_s("QR_DESKTOP", ""));
    assert(!_putenv_s("QR_PATH_VIEW", ""));
    assert(!_putenv_s("QR_DESKTOP_WORLD", ""));
    assert(!_putenv_s("QR_TRACE_WORLD", "1"));

    volatile LONG *state = qr_world_state(host);
    assert(InterlockedCompareExchange(state, 3, 2) == 2);
    assert(host->state == 3 && host->version == QR_WORLD_VERSION && host->generation == 7);
    assert(host->triangles == 1 && host->materials == 1 && host->surfaces == 1);
    assert(host->table[0].texture == 42 && host->vertices[2].xyz[0] == -12.5f);
    assert(host->vertices[2].tint == 0xff123456u);

    // Hold each busy state across a real submission. Neither attempt may
    // touch the old packet or suppress the next retry for this generation.
    shared->epoch = 8;
    assert(!QR_SubmitWorld() && host->state == 3 && host->generation == 7);
    assert(InterlockedExchange(state, 2) == 3);
    assert(InterlockedCompareExchange(state, 1, 2) == 2);
    assert(!QR_SubmitWorld() && host->state == 1 && host->generation == 7);
    assert(!extractions && host->table[0].texture == 42);
    assert(InterlockedExchange(state, 2) == 1);
    assert(QR_SubmitWorld() && host->state == 2 && host->generation == 8 && extractions == 1);

    assert(InterlockedCompareExchange(state, 3, 2) == 2);
    assert(InterlockedExchange(state, 4) == 3);
    tr.world = NULL;
    shared->epoch = 9;
    assert(QR_SubmitWorld() && host->state == -1 && host->generation == 9);
    assert(!host->triangles && !host->materials && !host->table[0].texture);
    tr.world = &scene;
    shared->epoch = 10;
    assert(QR_SubmitWorld() && host->state == 2 && host->generation == 10 && extractions == 2);

    QRWorld *peer = qr_world_map(0);
    assert(peer && UnmapViewOfFile(host));
    assert(peer->generation == 10 && !create_world());
    QRWorld *late = qr_world_map(0);
    assert(late && late->generation == 10 && UnmapViewOfFile(late));
    assert(CloseHandle(section));
    assert(peer->generation == 10 && UnmapViewOfFile(peer) && !qr_world_map(0));
    QRWorld *fresh = create_world();
    assert(fresh && !fresh->state && !fresh->generation && !fresh->vertices[2].tint);
    assert(UnmapViewOfFile(fresh) && CloseHandle(section));
    return 0;
}
"""


DESKTOP = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include <algorithm>
#include <cassert>
#include "native_bus.h"
#define QR_WORLD_TRANSPORT
#include "world_bus.h"

// Keep real mappings and simulate a failure only for the larger main bus.
static bool fail_stamp;
static DWORD requested;
static HANDLE create_bus(HANDLE file, LPSECURITY_ATTRIBUTES sa, DWORD protect, DWORD high,
                         DWORD size, LPCWSTR name) {
    requested = size;
    if (fail_stamp && size > sizeof(QRDesktopBus)) {
        fail_stamp = false;
        return nullptr;
    }
    return CreateFileMappingW(file, sa, protect, high, size, name);
}
#define CreateFileMappingW create_bus
#include "desktop.hpp"
#undef CreateFileMappingW

static void check_launch(int mode, const desktop::StageRequest &stage, int protocol,
                         const std::wstring &last) {
    const auto cmd = desktop::launch_command(L"fixture inputs", mode, stage, protocol);
    // The engine reserves the first of its 32 startup lines before the first plus.
    assert(std::count(cmd.begin(), cmd.end(), L'+') <= 31);
    const auto config = cmd.find(L" +exec local.cfg ");
    assert(config != std::wstring::npos);
    const auto picmip = cmd.find(L" +set r_picmip 0 ");
    assert(picmip < config && cmd.rfind(L" +set r_picmip ") == picmip);
    const auto final = cmd.rfind(L" +");
    assert(final != std::wstring::npos && final > config && cmd.substr(final) == last);
    const auto skill = cmd.rfind(L" +set g_spSkill ");
    if (stage.index >= 0) {
        assert(skill < final && skill == cmd.find(L" +set g_spSkill " + std::to_wstring(stage.skill) + L" "));
    } else {
        assert(skill == std::wstring::npos);
    }
}

static void check_launches() {
    desktop::StageRequest campaign;
    campaign.index = 0;
    campaign.map = "fixture_stage";
    for (int skill = 1; skill <= 5; ++skill) {
        campaign.skill = skill;
        check_launch(1, campaign, 0, L" +spmap fixture_stage");
    }
    // Simulate one more startup token without launching an engine.
    try {
        campaign.map += " +extra";
        desktop::launch_command(L"fixture inputs", 1, campaign, 0);
        assert(false);
    } catch (const qr::Fault &e) {
        assert(!strcmp(e.what(), "STAGE_INVALID"));
    }
    check_launch(1, {}, 0, L" +map q3dm1");
    check_launch(2, {}, 0, L" +map relay");
    check_launch(3, {}, 0, L" +map campgrounds");
    desktop::StageRequest custom;
    custom.map = "fixture_custom";
    custom.rules.bots.push_back({0, 3, 0});
    check_launch(1, custom, 0, L" +map fixture_custom");
    desktop::StageRequest replay;
    replay.demo_id = "fixture";
    check_launch(1, replay, 68, L" +demo qrplay.dm_68");
    check_launch(1, replay, 71, L" +demo qrplay.dm_71");
}

int main() {
    check_launches();
    const auto name = L"Local\\QRArena" + desktop::random_id();
    const std::string id(name.begin(), name.end());
    assert(!desktop::StageRequest{}.path_view);
    for (bool enabled : {false, true, true, false}) {
        desktop::Match match;
        match.map_transport(name, enabled);
        assert(match.data && !!match.world == enabled && !!match.world_handle == enabled);
        assert(requested == sizeof(QRDesktopBus) + (enabled ? 8 : 0));
        assert(!_putenv_s("QR_SESSION", id.c_str()));
        assert(!_putenv_s("QR_DESKTOP", "1"));
        assert(!_putenv_s("QR_DESKTOP_WORLD", enabled ? "1" : ""));
        assert(!_putenv_s("QR_PATH_VIEW", enabled ? "1" : ""));
        QRBus *peer = qr_connect();
        assert(peer && !qr_timing && !!qr_view_stamp == enabled);
        if (enabled) {
            assert(!match.world->state && !match.world->generation);
            assert(QR_WORLD_VERSION == 0x51525702u && QR_ACTOR_VERSION == 0x51525703u);
            assert(!OpenFileMappingA(FILE_MAP_READ, FALSE, (id + "-world-v1").c_str()));
            HANDLE current = OpenFileMappingA(FILE_MAP_READ, FALSE, (id + "-world-v2").c_str());
            assert(current);
            CloseHandle(current);
            assert((unsigned char *)peer + sizeof(QRDesktopBus) == (volatile unsigned char *)qr_view_stamp);
            assert(InterlockedExchange64(qr_view_stamp, 17) == 0);
            QRWorld *writer = qr_world_map(nullptr);
            assert(writer);
            writer->generation = 42;
            assert(match.world->generation == 42 && UnmapViewOfFile(writer));
        } else assert(!qr_world_section(id.c_str(), nullptr));
        assert(UnmapViewOfFile(peer));
        assert(match.close() && !match.data && !match.mapping && !match.world && !match.world_handle);
        assert(!qr_connect() && !qr_world_section(id.c_str(), nullptr));
    }
    fail_stamp = true;
    {
        desktop::Match fallback;
        fallback.map_transport(name, true);
        assert(!fail_stamp && fallback.data && !fallback.world && !fallback.world_handle);
        assert(requested == sizeof(QRDesktopBus) && !qr_world_section(id.c_str(), nullptr));
    }
    HANDLE occupied = nullptr;
    QRWorld *other = qr_world_section(id.c_str(), &occupied);
    assert(other);
    other->generation = 7;
    {
        desktop::Match fallback;
        fallback.map_transport(name, true);
        assert(fallback.data && !fallback.world && !fallback.world_handle);
        assert(requested == sizeof(QRDesktopBus) && other->generation == 7);
    }
    assert(UnmapViewOfFile(other) && CloseHandle(occupied));
    assert(!qr_connect() && !qr_world_section(id.c_str(), nullptr));

    // Setup can still fail after creating the world. The partial match
    // must release it without invalidating the existing main bus.
    desktop::Match original;
    original.map_transport(name, false);
    try {
        desktop::Match duplicate;
        duplicate.map_transport(name, true);
        assert(false);
    } catch (const qr::Fault &e) {
        assert(!strcmp(e.what(), "SESSION_ID"));
    }
    assert(!qr_world_section(id.c_str(), nullptr));
    QRBus *peer = qr_connect();
    assert(peer && !qr_view_stamp && UnmapViewOfFile(peer));
}
"""


@unittest.skipUnless(os.name == "nt" and os.environ.get("QUADRAY_LAB") and shutil.which("gcc"),
                     "Windows, external lab and gcc required")
class WorldTransportTests(unittest.TestCase):
    @unittest.skipUnless(shutil.which("g++"), "C++ compiler required")
    def test_desktop_match_transport(self):
        include = Path(__file__).resolve().parents[1] / "integration"
        with tempfile.TemporaryDirectory(dir=prep.external("QUADRAY_LAB"), prefix="world-match-") as tmp:
            work = Path(tmp)
            env = {k: v for k, v in os.environ.items() if not k.upper().startswith("QR_")}
            env.update(TEMP=tmp, TMP=tmp, TMPDIR=tmp)
            (work / "match.cpp").write_text(DESKTOP, encoding="utf-8", newline="\n")
            (work / "runtime_hashes.h").write_text('constexpr const char *runtime_hashes[4] = {};\n',
                                                   encoding="ascii")
            subprocess.run(["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", "-I.", "-I", include,
                            "match.cpp", "-o", "match.exe", "-lbcrypt", "-lcrypt32", "-lz"],
                           cwd=work, env=env, check=True, timeout=90)
            subprocess.run([work / "match.exe"], cwd=work, env=env, check=True, timeout=20)

    def test_synthetic_transport(self):
        include = Path(__file__).resolve().parents[1] / "integration"
        edits = (include / "native.edits").read_text(encoding="utf-8")
        start = edits.index("+static int QR_SubmitWorld(")
        lines = edits[start:edits.index("\n+}", start) + 3].splitlines()
        submit = "\n".join(line.removeprefix("+") for line in lines)
        with tempfile.TemporaryDirectory(dir=prep.external("QUADRAY_LAB"), prefix="world-bus-") as tmp:
            work = Path(tmp)
            env = {k: v for k, v in os.environ.items() if not k.upper().startswith("QR_")}
            env.update(TEMP=tmp, TMP=tmp, TMPDIR=tmp, QR_TRACE_WORLD="1")
            (work / "check.c").write_text(SOURCE.replace("// SUBMIT", submit), encoding="utf-8", newline="\n")
            subprocess.run(["gcc", "-std=c11", "-Wall", "-Wextra", "-Werror", "-I", include,
                            "check.c", "-o", "check.exe"], cwd=work, env=env, check=True, timeout=90)

            session = "Local\\QRArena" + uuid.uuid4().hex.upper()
            invalid = (None, session[:-1], session + "0", session[:-1] + "g",
                       session.replace("QRArena", "QROther"))
            for index, name in enumerate(invalid):
                with self.subTest(invalid_session=index):
                    denied = env if name is None else dict(env, QR_SESSION=name)
                    subprocess.run([work / "check.exe", "invalid"], cwd=work, env=denied, check=True, timeout=10)
            for mode in ("developer", "desktop"):
                with self.subTest(mode=mode):
                    subprocess.run([work / "check.exe", mode], cwd=work, env=dict(env, QR_SESSION=session),
                                   check=True, timeout=10)
