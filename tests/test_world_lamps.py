# SPDX-License-Identifier: GPL-2.0-or-later
"""Exercise point-light extraction using synthetic entity strings only."""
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
#include <string.h>

typedef struct { float xyz[3], radius, rgb[3]; uint32_t reserved; } QRPoint;
#include "world_lamps.h"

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

static void failures(void) {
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
}

int main(void) {
    entities();
    skipped_lights();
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
