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
    assert(_spawnl(_P_WAIT, ".\\check.exe", "check.exe", "submit", (char *)NULL) == 0);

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


@unittest.skipUnless(os.name == "nt" and os.environ.get("QUADRAY_LAB") and shutil.which("gcc"),
                     "Windows, external lab and gcc required")
class WorldTransportTests(unittest.TestCase):
    def test_synthetic_transport(self):
        include = Path(__file__).resolve().parents[1] / "integration"
        edits = (include / "native.edits").read_text(encoding="utf-8")
        start = edits.index("+static int QR_SubmitWorld(")
        lines = edits[start:edits.index("\n+}", start) + 3].splitlines()
        submit = "\n".join(line.removeprefix("+") for line in lines)
        with tempfile.TemporaryDirectory(dir=prep.external("QUADRAY_LAB"), prefix="world-bus-") as tmp:
            work = Path(tmp)
            env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp, QR_TRACE_WORLD="1")
            env.pop("QR_DESKTOP", None)
            env.pop("QR_SESSION", None)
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
            subprocess.run([work / "check.exe"], cwd=work, env=dict(env, QR_SESSION=session),
                           check=True, timeout=10)
