# SPDX-License-Identifier: GPL-2.0-or-later
"""Exercise the local postgame command using synthetic rows only."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
HARNESS = r"""
#include "standings.h"
#include <stdio.h>

#define CHECK(test) do { if (!(test)) { \
    fprintf(stderr, "Line %d: %s\n", __LINE__, #test); return 1; \
} } while (0)

static int rejected(const char *text) {
    QRStandings value, original;
    memset(&value, 0x55, sizeof value);
    memcpy(&original, &value, sizeof value);
    return qr_standings_parse(text, &value) == 0 &&
           memcmp(&original, &value, sizeof value) == 0;
}

#define START "postgame 2 0 "
#define ZERO START "0 0 0 0 0 0 "
#define ROWS "0 0 3 7 1 1"
#define NORMAL ZERO ROWS

int main(void) {
    QRStandings value;
    CHECK(qr_standings_parse(START "49 2 3 4 -5 1 7 0 6 0 1 -8\n", &value) == 1);
    CHECK(value.count == 2 && value.player == 0 && value.rank == 2 && value.score == -8);
    const int awards[] = {0, 2, 3, 4, -5, 1};
    CHECK(memcmp(value.awards, awards, sizeof awards) == 0);
    CHECK(value.slots[0] == 7 && value.places[0] == 1 && value.scores[0] == 6);
    CHECK(value.slots[1] == 0 && value.places[1] == 2 && value.scores[1] == -8);

    CHECK(qr_standings_parse(START "50 0 0 0 0 0 " ROWS, &value) == 1);
    CHECK(value.rank == 1 && value.score == 3 && value.awards[0] == 1);
    CHECK(qr_standings_parse(START "125 0 0 0 -2147483648 0  "
                             "0 0 2147483647 1 1 -2147483648", &value) == 1);
    CHECK(value.score == INT_MAX && value.scores[1] == INT_MIN);
    CHECK(value.awards[0] == 1 && value.awards[4] == INT_MIN);

    CHECK(qr_standings_parse("postgame 8 0 0 0 0 0 0 0 "
                             "6 16384 9 2 16384 9 1 2 6 3 16387 2 "
                             "0 16387 2 7 16387 2 5 16390 -3 4 16390 -3", &value) == 1);
    const int slots[] = {6, 2, 1, 3, 0, 7, 5, 4};
    const int places[] = {1, 1, 3, 4, 4, 4, 7, 7};
    const int scores[] = {9, 9, 6, 2, 2, 2, -3, -3};
    CHECK(value.count == 8 && value.rank == 4 && value.score == 2);
    CHECK(memcmp(value.slots, slots, sizeof slots) == 0);
    CHECK(memcmp(value.places, places, sizeof places) == 0);
    CHECK(memcmp(value.scores, scores, sizeof scores) == 0);

    CHECK(qr_standings_parse("postgame 3 7 0 0 0 0 0 0 "
                             "0 0 9 2 16385 5 7 16385 5", &value) == 1);
    CHECK(value.player == 7 && value.rank == 2 && value.score == 5);
    CHECK(qr_standings_parse("postgame 2 4 0 0 0 0 0 0 4 0 3 1 1 1", &value) == 1);
    CHECK(value.player == 4 && value.rank == 1 && value.score == 3);

    CHECK(!qr_standings_match(&value, 4, 1));  // Frag award and local score differ.
    CHECK(qr_standings_parse("postgame 2 4 0 0 0 0 3 1 4 0 3 1 1 1", &value) == 1);
    CHECK(qr_standings_match(&value, 4, 1));
    CHECK(!qr_standings_match(&value, 4, 2));  // Missing an expected opponent.
    CHECK(!qr_standings_match(&value, 0, 1));  // Wrong player.
    CHECK(qr_standings_parse("postgame 2 4 0 0 0 0 1 1 1 0 3 4 1 1", &value) == 1);
    CHECK(!qr_standings_match(&value, 4, 1));  // Perfect on defeat.
    CHECK(qr_standings_parse("postgame 3 4 0 0 0 0 9 0 7 0 10 4 1 9 1 2 5", &value));
    unsigned char names[8] = {0, 1, 0, 0, 0, 0, 0, 2};
    CHECK(qr_standings_opponent(&value, names, 0) == 1);
    CHECK(qr_standings_opponent(&value, names, 1) == -1);
    CHECK(qr_standings_opponent(&value, names, 2) == 0);
    CHECK(qr_standings_opponent(&value, names, -1) == -1);
    CHECK(qr_standings_opponent(&value, names, 3) == -1);
    CHECK(qr_standings_opponent(&value, NULL, 0) == -1);
    names[7] = 1;
    CHECK(qr_standings_opponent(&value, names, 0) == -1);
    CHECK(qr_standings_opponent(&value, names, 2) == -1);
    names[7] = 3;
    CHECK(qr_standings_opponent(&value, names, 0) == -1);
    names[7] = 0;
    CHECK(qr_standings_opponent(&value, names, 0) == -1);
    CHECK(qr_standings_match(&value, 4, 2) && value.rank == 2 && value.score == 9);
    CHECK(qr_standings_parse(NORMAL, NULL) == 0);
    CHECK(rejected(NULL));
    const char *invalid[] = {
        "", "postgame", "postgame2 0 0 0 0 0 0 0 " ROWS,
        " postgame 2 0 0 0 0 0 0 0 " ROWS, "Postgame 2 0 0 0 0 0 0 0 " ROWS,
        "postgame 1 0 0 0 0 0 0 0 0 0 8", "postgame 9 0 0 0 0 0 0 0 " ROWS,
        "postgame 2 -1 0 0 0 0 0 0 " ROWS, "postgame 2 8 0 0 0 0 0 0 " ROWS,
        "postgame 2 3 0 0 0 0 0 0 " ROWS, START "-1 0 0 0 0 0 " ROWS,
        START "0 -1 0 0 0 0 " ROWS, START "0 0 -1 0 0 0 " ROWS,
        START "0 0 0 -1 0 0 " ROWS, START "0 0 0 0 0 -1 " ROWS,
        START "0 0 0 0 0 2 " ROWS, START "0 0 0 0 - 0 " ROWS,
        START "2147483648 0 0 0 0 0 " ROWS, START "0 0 0 0 -2147483649 0 " ROWS,
        ZERO "0 0 3 1 1 2147483648", ZERO "0 0 3 1 1 -2147483649",
        ZERO "0 0 3 0 1 1", ZERO "1 0 3 2 1 1", ZERO "0 0 3 8 1 1",
        ZERO "0 0 3 -1 1 1", ZERO "0 0 3 1 -1 1", ZERO "0 0 3 1 2 1",
        ZERO "0 0 1 1 1 3", ZERO "0 0 3 1 0 1", ZERO "0 0 3 1 32769 1",
        ZERO "0 0 3 1 1 3", ZERO "0 16384 3 1 0 3", ZERO "0 16384 3 1 1 1",
        ZERO "0 16384 3 1 16385 3", ZERO "0 0 3 1 1", ZERO "0\t0 3 1 1 1",
        ZERO "+0 0 3 1 1 1", NORMAL " 2 2 0", NORMAL ";", NORMAL " ",
        NORMAL "\r\n", NORMAL "\n\n", NORMAL "\nnext", NORMAL "\xff"
    };
    for (size_t i = 0; i < sizeof invalid / sizeof invalid[0]; ++i) {
        if (!rejected(invalid[i])) {
            fprintf(stderr, "Failed rejection case %u\n", (unsigned)i);
            return 1;
        }
    }

    // Pad the final score with leading zeroes, keeping the grammar valid.
    char boundary[1025];
    memcpy(boundary, NORMAL, sizeof NORMAL - 2);
    memset(boundary + sizeof NORMAL - 2, '0', sizeof boundary - (sizeof NORMAL - 2));
    boundary[1023] = '\0';
    CHECK(qr_standings_parse(boundary, &value) == 1);
    CHECK(value.scores[1] == 0 && value.slots[7] == 0 && value.places[7] == 0);
    boundary[1023] = '0';
    boundary[1024] = '\0';
    CHECK(rejected(boundary));
    char unterminated[1024];
    memcpy(unterminated, boundary, sizeof unterminated);
    CHECK(rejected(unterminated));
    return 0;
}
"""


class StandingsTests(unittest.TestCase):
    def run_harness(self, standard, suffix, compilers):
        compiler = next((path for name in compilers if (path := shutil.which(name))), None)
        if not compiler:
            self.skipTest(f"No {standard} compiler on PATH")
        base = Path(os.environ.get("QUADRAY_LAB") or tempfile.gettempdir()).resolve()
        self.assertFalse(base.is_relative_to(ROOT), "Use an external temporary directory")
        with tempfile.TemporaryDirectory(prefix="standings-", dir=base) as directory:
            work = Path(directory)
            source = work / ("check" + suffix)
            source.write_text(HARNESS, encoding="ascii")
            executable = work / "check.exe"
            subprocess.run([compiler, "-std=" + standard, "-Wall", "-Wextra", "-Werror",
                            "-pedantic", "-I", ROOT / "integration", source, "-o", executable],
                           cwd=work, check=True, timeout=60)
            subprocess.run([executable], cwd=work, check=True, timeout=10)

    def test_c(self):
        self.run_harness("c99", ".c", ("gcc", "cc", "clang"))

    def test_cpp(self):
        self.run_harness("c++17", ".cpp", ("g++", "c++", "clang++"))
