# SPDX-License-Identifier: GPL-2.0-or-later
"""Synthetic in-memory campaign descriptors. Compile only in the external lab."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from tools import prep


HARNESS = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include "catalog.hpp"
#include <iostream>

int main() {
    std::vector<std::string> files;
    std::string text;
    while (std::getline(std::cin, text, '\f')) files.push_back(text);
    try {
        const auto stages = qr::catalog(files);
        files.clear();
        for (const auto &stage : stages) {
            std::cout << stage.map << '\t' << stage.title << '\t' << stage.fraglimit
                      << '\t' << stage.timelimit;
            for (const auto &bot : stage.opponents) std::cout << '\t' << bot;
            std::cout << '\n';
        }
    } catch (const std::invalid_argument &error) {
        std::cout << error.what();
        return 2;
    }
}
"""

TRAINING = '{ map Intro type single special training bots Scout }'
FINAL = '{ map End type single special final bots "One Two" timelimit 8 }'
REGULAR = [f'{{ map room_{i} bots Drone type "ffa single" }}' for i in range(24)]
COMPLETE = [TRAINING, *REGULAR, FINAL]


@unittest.skipUnless(os.environ.get("QUADRAY_LAB") and shutil.which("g++"),
                     "Needs g++ and an external lab")
class CatalogTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        lab = prep.external("QUADRAY_LAB")
        temp = tempfile.TemporaryDirectory(dir=lab, prefix="catalog-")
        cls.addClassCleanup(temp.cleanup)
        cls.work = Path(temp.name)
        cls.runner = cls.work / "catalog.exe"
        (cls.work / "fixture.cpp").write_text(HARNESS, encoding="ascii", newline="\n")
        include = Path(__file__).resolve().parents[1] / "integration"
        env = dict(os.environ, TEMP=temp.name, TMP=temp.name, TMPDIR=temp.name)
        subprocess.run(["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", "-I", include,
                        "fixture.cpp", "-o", cls.runner], cwd=cls.work, env=env, check=True, timeout=90)

    def parse(self, files):
        result = subprocess.run([self.runner], cwd=self.work, input="\f".join(files),
                                capture_output=True, text=True, encoding="ascii", timeout=10)
        self.assertEqual(result.stderr, "")
        return result.returncode, result.stdout

    def invalid(self, files):
        self.assertEqual(self.parse(files), (2, "CATALOG_INVALID"))

    def test_order_and_limits(self):
        first = '''// Braces in comments } {
            { "MAP" A9_ /* ignored */ "type" "team SINGLE ffa"
              longname "Bright // Room" bots "  A  B_1\tA C D E F  "
              fraglimit 19 timelimit 4 extra "ignored" }'''
        other = '{ map Other type "ffa singles" } { map More type team }'
        zero = '{ map Zero type single bots Agent fraglimit 0 timelimit 0 longname "" }'
        code, output = self.parse([FINAL + other + first + "// end", "".join(REGULAR[2:]),
                                   TRAINING + zero])
        self.assertEqual(code, 0)
        rows = [line.split("\t") for line in output.splitlines()]
        self.assertEqual(len(rows), 26)
        self.assertEqual(rows[0], ["Intro", "Intro", "10", "0", "Scout"])
        self.assertEqual(rows[1], ["A9_", "Bright // Room", "19", "4", "A", "B_1", "A", "C", "D", "E", "F"])
        for i in range(2, 24):
            self.assertEqual(rows[i], [f"room_{i}", f"room_{i}", "10", "0", "Drone"])
        self.assertEqual(rows[24], ["Zero", "Zero", "10", "0", "Agent"])
        self.assertEqual(rows[25], ["End", "End", "0", "8", "One", "Two"])

    def test_cardinality_and_duplicates(self):
        for index in (0, 1, 25):
            with self.subTest(index=index):
                self.invalid(COMPLETE[:index] + COMPLETE[index + 1:])
                self.invalid([*COMPLETE, COMPLETE[index].replace("map ", "map X")])
        self.invalid([TRAINING, REGULAR[0].replace("room_0", "iNtRo"), *COMPLETE[2:]])
        self.invalid([*COMPLETE, '{ map M MAP N type team }'])

    def test_bad_structure(self):
        for bad in ["}", "{", "{}", "trailing", "{ map }", "{ { } }", ' { map "unterminated }',
                    "/* unclosed", "// embedded\0", "{ map bad type team", '{ map "bad\nline" }']:
            with self.subTest(bad=bad):
                self.invalid([*COMPLETE, bad])
        self.invalid([*COMPLETE, "{ map", "ignored type team }"])

    def test_invalid_stage(self):
        for fields in ["map A", "bots B", "map A bots B special other", "map A bots B MAP Z",
                       "map ../A bots B", 'map "A;quit" bots B', "map A bots +quit",
                       'map A bots "B;quit"', 'map A bots "B\\C"', 'map A bots " "',
                       'map A bots "A B C D E F G H"', "map A bots B fraglimit -1",
                       "map A bots B timelimit 1.5", "map A bots B timelimit 10000",
                       'map A bots B fraglimit ""', "map A bots B fraglimit 1;quit",
                       'map A bots B longname "title;quit"', "map " + "x" * 49 + " bots B",
                       "map A bots " + "x" * 49, "map A bots B longname " + "x" * 129]:
            with self.subTest(fields=fields):
                self.invalid([TRAINING, "{ type single " + fields + " }", *COMPLETE[2:]])

    def test_bounds(self):
        self.invalid([*COMPLETE, " " * (1024 * 1024 + 1)])
        self.invalid([*COMPLETE, *([" " * (1024 * 1024)] * 4)])
        self.invalid([*COMPLETE, *(["// comment"] * 231)])
        self.invalid([*COMPLETE, "{ type team }" * 999])
        self.invalid([*COMPLETE, "{ note " + "x" * 1025 + " }"])
        self.invalid([*COMPLETE, "{ " + "".join(f"k{i} v " for i in range(65)) + "}"])
