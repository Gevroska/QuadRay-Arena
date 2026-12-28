# SPDX-License-Identifier: GPL-2.0-or-later
"""Exercise point and spot extraction using synthetic entity strings only."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from tools import prep


SOURCE = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include <assert.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

// Exercise allocation failures and check cleanup even on interrupted passes.
static int live, fail_at = -1;
static void *allocate(void *ptr, size_t size) {
    if (fail_at == 0) return NULL;
    if (fail_at > 0) --fail_at;
    int fresh = ptr == NULL;
    void *result = realloc(ptr, size);
    if (result && fresh) ++live;
    return result;
}

static void release(void *ptr) {
    if (ptr) --live;
    free(ptr);
}

typedef struct { float xyz[3], radius, rgb[3]; uint32_t reserved; } QRPoint;
#define malloc(size) allocate(NULL, size)
#define realloc(ptr, size) allocate(ptr, size)
#define free(ptr) release(ptr)
#include "world_lamps.h"
#undef free
#undef realloc
#undef malloc

#define WHITE "{ classname light origin \"1 2 3\" }"
#define RED "{ origin \"4 5 6\" _color \"1 0 0\" light 8 classname light }"

// Poison the output before each call and check both ends even on rejection.
static QRPoint slots[5];
static QRPoint *const out = slots + 1;

static int parse(const char *text, unsigned capacity) {
    unsigned char before[sizeof slots];
    assert(capacity <= 3);
    memset(slots, 0x55, sizeof slots);
    memcpy(before, slots, sizeof slots);
    int count = qr_map_lamps(text, out, capacity);
    assert(!live);
    size_t tail = (capacity + 1) * sizeof(QRPoint);
    assert(!memcmp(slots, before, sizeof(QRPoint)));
    assert(!memcmp(out + capacity, before + tail, sizeof slots - tail));
    return count;
}

static void check_point(unsigned i, float x, float y, float z, float r, float g, float b) {
    const QRPoint *p = out + i;
    assert(p->xyz[0] == x && p->xyz[1] == y && p->xyz[2] == z);
    assert(p->rgb[0] == r && p->rgb[1] == g && p->rgb[2] == b);
    assert(p->radius == 0 && p->reserved == 0);
}

static void entities(void) {
    assert(parse(NULL, 0) == 0);
    assert(parse("", 0) == 0);
    assert(parse("\t\r\n // no entities", 0) == 0);
    assert(parse("{} { classname light_extra origin \"1 2 3\" } { origin \"4 5 6\" }", 0) == 0);
    assert(parse("// { classname light }\r\n"
                 "{ classname worldspawn message \"// { }\" }"
                 "{ \"OrIgIn\" \"-1.5\t+2.25 0\" // ignored }\n"
                 "  \"_COLOR\" \"0.25 0.5 1\" LIGHT +2.5 \"CLASSNAME\" \"LiGhT\" "
                 "  style 0 spawnflags 0 targetname marker note a note b }"
                 WHITE RED " // end", 3) == 3);
    check_point(0, -1.5f, 2.25f, 0, 0.390625f, 0.78125f, 1.5625f);
    check_point(1, 1, 2, 3, 22500, 22500, 22500);
    check_point(2, 4, 5, 6, 16, 0, 0);
    assert(parse("{ classname light origin \"-131072 0 131072\" light 131072 }", 1) == 1);
    check_point(0, -131072, 0, 131072, 4294967296.0f, 4294967296.0f, 4294967296.0f);
}

// A bad light must neither consume a slot nor affect the next entity's defaults.
#define SKIP(body) do { \
    assert(parse(RED "{ classname light " body " }" WHITE, 2) == 2); \
    check_point(0, 4, 5, 6, 16, 0, 0); \
    check_point(1, 1, 2, 3, 22500, 22500, 22500); \
} while (0)
#define SKIP_WITH(pair) SKIP("origin \"7 8 9\" " pair)

static void skipped_lights(void) {
    SKIP("light 200");
    SKIP("origin \"\"");
    SKIP("origin \"1 2\"");
    SKIP("origin \"1 2 3 4\"");
    SKIP("origin \"1 2 3x\"");
    SKIP("origin \"1-2 3\"");
    SKIP("origin \"NaN 2 3\"");
    SKIP("origin \"1 -inf 3\"");
    SKIP("origin \"-131073 0 0\"");
    SKIP("origin \"0 0 131073\"");
    // Out-of-range decimals that round to the boundary as floats.
    SKIP("origin \"-131072.00001 0 0\"");
    SKIP_WITH("light 131072.00001");
    SKIP_WITH("_color \"1.000000001 0 0\"");
    SKIP_WITH("light 0");
    SKIP_WITH("light 0.000000000000000000000000000001");
    SKIP_WITH("light -1");
    SKIP_WITH("light 131073");
    SKIP_WITH("light 20xyz");
    SKIP_WITH("light \"+\"");
    SKIP_WITH("light 1.2.3");
    SKIP_WITH("light NaN");
    SKIP_WITH("_color \"0 0 0\"");
    SKIP_WITH("_color \"1 1\"");
    SKIP_WITH("_color \"1 1 1 1\"");
    SKIP_WITH("_color \"1 -0.5 1\"");
    SKIP_WITH("_color \"1 0 1.25\"");
    SKIP_WITH("_color \"1 0 0x\"");
    SKIP_WITH("target marker");
    SKIP_WITH("style 1");
    SKIP_WITH("spawnflags 2");
    SKIP_WITH("style bad");
    SKIP_WITH("spawnflags 0x");
    SKIP_WITH("Classname light");
    SKIP_WITH("ORIGIN \"7 8 9\"");
    SKIP_WITH("light 5 Light 5");
    SKIP_WITH("_color \"1 1 1\" _COLOR \"1 1 1\"");
    SKIP_WITH("style 0 STYLE 0");
    SKIP_WITH("spawnflags 0 spawnflags 0");
}

#define SPOT "{ classname light origin \"0 0 0\" target Aim }"
#define DEST(xyz) "{ targetname Aim origin \"" xyz "\" }"
#define AXIS(xyz, tag) do { \
    assert(parse(SPOT DEST(xyz), 1) == 1); \
    assert(out->reserved == tag && out->radius == 1); \
} while (0)

static void spots(void) {
    AXIS("64 0 0", 0x47fffffeu);
    AXIS("-64 0 0", 0x47ffc000u);
    AXIS("0 64 0", 0x4fff9fffu);
    AXIS("0 -64 0", 0x40001fffu);
    AXIS("0 0 64", 0x47ffdfffu);
    AXIS("0 0 -64", 0x4fffbffeu);
    assert(parse(DEST("1 -1 -1") SPOT, 1) == 1);
    assert(out->reserved == 0x42aab554u && out->radius == (float)(64 / sqrt(3.0)));
    assert(parse(DEST("-1 0 -1") SPOT, 1) == 1);
    assert(out->reserved == 0x4bffc000u);

    // Both reference orders, a shared destination, exact case and a prefix.
    assert(parse("{ targetname aim origin \"1 0 0\" }" SPOT RED
                 "{ classname target_position TARGETNAME Aim origin \"1 1 1\" }"
                 "{ classname light origin \"-2 -3 1\" TARGET Aim _color \"1 0 .25\""
                 "  light 8 RADIUS 2.5 style 0 spawnflags 0 }"
                 "{ targetname Ai origin \"0 0 1\" }", 3) == 3);
    assert(out[0].reserved == 0x4aaa6aa9u && out[0].rgb[1] == 22500);
    check_point(1, 4, 5, 6, 16, 0, 0);
    assert(out[2].radius == 0.5f && out[2].reserved == 0x4c922db5u);
    assert(out[2].xyz[0] == -2 && out[2].xyz[1] == -3 && out[2].xyz[2] == 1);
    assert(out[2].rgb[0] == 16 && out[2].rgb[1] == 0 && out[2].rgb[2] == 4);
    assert(parse(SPOT DEST("64000 0 0"), 1) == 1 && out->radius == 0.001f);
    assert(parse(SPOT DEST(".0625 0 0"), 1) == 1 && out->radius == 1024);
    assert(parse(SPOT DEST("64001 0 0"), 0) == 0);
    assert(parse(SPOT DEST(".0624 0 0"), 0) == 0);
    assert(parse("{ classname light origin \"1 2 3\" radius x radius y targetname a targetname b }", 1) == 1);
    check_point(0, 1, 2, 3, 22500, 22500, 22500);
}

#define BAD_SPOT(extra) assert(parse(DEST("0 0 256") \
    "{ classname light origin \"0 0 0\" target Aim " extra " }", 0) == 0)
#define BAD_DEST(body) assert(parse(SPOT body, 0) == 0)

static void rejected_spots(void) {
    BAD_SPOT("style 1");
    BAD_SPOT("spawnflags 2");
    BAD_SPOT("radius 0");
    BAD_SPOT("radius -1");
    BAD_SPOT("radius inf");
    BAD_SPOT("radius 131073");
    BAD_SPOT("radius \"4 4\"");
    BAD_SPOT("radius 4 RADIUS 4");
    BAD_SPOT("Target Aim");
    BAD_DEST("{ targetname aim origin \"0 0 64\" }");
    BAD_DEST("{ targetname Aim }");
    BAD_DEST(DEST("0 0 0"));
    BAD_DEST(DEST("1 2"));
    BAD_DEST(DEST("1 2 inf"));
    BAD_DEST(DEST("1 NaN 3"));
    BAD_DEST(DEST("1 2 -131073"));
    BAD_DEST("{ targetname Aim origin \"1 2 3\" ORIGIN \"1 2 3\" }");
    BAD_DEST(DEST("0 0 64") DEST("0 0 64"));
    BAD_DEST(DEST("0 0 64") "{ targetname Aim }");
    BAD_DEST("{ targetname Aim targetname other origin \"1 2 3\" }" DEST("0 0 64"));
    BAD_DEST("{ targetname other targetname Aim origin \"1 2 3\" }");
    BAD_DEST("{ targetname Aim TARGETNAME Aim origin \"1 2 3\" }");
    assert(parse("{ classname light origin \"0 0 0\" target \"\" }"
                 "{ targetname \"\" origin \"1 2 3\" }", 0) == 0);
    assert(parse(WHITE SPOT RED DEST("0 0 0"), 2) == 2);
    check_point(0, 1, 2, 3, 22500, 22500, 22500);
    check_point(1, 4, 5, 6, 16, 0, 0);
}

static void failures(void) {
    assert(parse(SPOT DEST("1 2 3"), 0) == -1);
    assert(parse(DEST("1 2 3") "{ broken", 0) == -1);
    fail_at = 0;
    assert(parse(DEST("1 2 3"), 0) == -1);
    fail_at = 1;
    assert(parse(DEST("1 2 3") DEST("4 5 6"), 0) == -1);
    fail_at = -1;
    assert(parse(WHITE, 0) == -1);
    assert(parse(WHITE RED, 1) == -1);
    assert(parse("classname light", 1) == -1);
    assert(parse("}", 1) == -1);
    assert(parse("{ { } }", 1) == -1);
    assert(parse("{ key }", 1) == -1);
    assert(parse("{ key { } }", 1) == -1);
    assert(parse("{ key \"unterminated }", 1) == -1);
    assert(parse(WHITE "{ key value // }", 1) == -1);
    assert(parse(WHITE " stray", 1) == -1);
}

static void length_limit(void) {
    enum { limit = 4 * 1024 * 1024 };
    static char text[limit + 1];
    const char prefix[] = "{ classname light message \"";
    const char suffix[] = "\" origin \"1 2 3\" }";
    memset(text, 'a', sizeof text);
    memcpy(text, prefix, sizeof prefix - 1);
    memcpy(text + limit - sizeof suffix, suffix, sizeof suffix);
    assert(parse(text, 1) == 1);
    check_point(0, 1, 2, 3, 22500, 22500, 22500);
    // One trailing space pushes the terminator outside the allowed span.
    text[limit - 1] = ' ';
    text[limit] = '\0';
    assert(parse(text, 1) == -1);

    // Tens of thousands of references to a missing name. A scan per
    // light would revisit many gigabytes before rejecting this input.
    const char block[] = SPOT "{ targetname Alt origin \"0 0 64\" }";
    size_t n = 0;
    while (n + sizeof block < limit) {
        memcpy(text + n, block, sizeof block);
        n += sizeof block - 1;
    }
    fail_at = 1;
    assert(parse(text, 0) == -1);
    fail_at = -1;
    assert(parse(text, 0) == 0);
}

int main(void) {
    entities();
    skipped_lights();
    spots();
    rejected_spots();
    failures();
    length_limit();
    return 0;
}
"""


@unittest.skipUnless(os.environ.get("QUADRAY_LAB") and shutil.which("gcc"), "External lab and gcc required")
class WorldLampTests(unittest.TestCase):
    def test_synthetic_map_lamps(self):
        include = Path(__file__).resolve().parents[1] / "integration"
        with tempfile.TemporaryDirectory(dir=prep.external("QUADRAY_LAB"), prefix="world-lamps-") as tmp:
            work = Path(tmp)
            env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp)
            (work / "check.c").write_text(SOURCE, encoding="utf-8", newline="\n")
            subprocess.run(["gcc", "-std=c99", "-Wall", "-Wextra", "-Werror", "-I", include,
                            "check.c", "-o", "check.exe", "-lm"], cwd=work, env=env, check=True, timeout=90)
            subprocess.run([work / "check.exe"], cwd=work, env=env, check=True, timeout=10)
