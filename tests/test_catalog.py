# SPDX-License-Identifier: GPL-2.0-or-later
"""Synthetic in-memory campaign and roster descriptors. Compile only in the external lab."""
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

int main(int argc, char **argv) {
    std::vector<std::string> files;
    std::string text;
    while (std::getline(std::cin, text, '\f')) files.push_back(text);
    try {
        if (argc == 2) {
            const auto count = std::stoul(argv[1]);
            if (count > files.size()) return 3;
            std::vector<std::string> bots(files.begin() + count, files.end());
            files.resize(count);
            const auto roster = qr::roster(files, bots);
            files.clear();
            bots.clear();
            for (const auto &arena : roster.arenas)
                std::cout << arena.map << '\t' << arena.title << '\t' << arena.modes << '\n';
            for (const auto &name : roster.bots) std::cout << name << '\n';
            return 0;
        }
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
EXTRA = [f'{{ map yard_{i} type team }}' for i in range(9)]
ARENAS = [*COMPLETE, *EXTRA]
NAMES = ["dRone", "Two", "Scout", "One", *(f"Unit_{i}" for i in range(28))]
BOTS = [f'{{ name {name} }}' for name in NAMES]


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

    def parse(self, files, bots=None):
        command = [self.runner]
        if bots is not None:
            command.append(str(len(files)))
            files = [*files, *bots]
        result = subprocess.run(command, cwd=self.work, input="\f".join(files),
                                capture_output=True, text=True, encoding="ascii", timeout=10)
        self.assertEqual(result.stderr, "")
        return result.returncode, result.stdout

    def invalid(self, files, bots=None):
        self.assertEqual(self.parse(files, bots), (2, "CATALOG_INVALID"))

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

    def test_roster_order_modes_and_owned_fields(self):
        first = '''{ MAP Bridge type "CTF tourney ffa team" longname "Blue Bridge" }
                   { map Hidden type "singles teams" }
                   { map Duel type tourney template "ignored" }'''
        last = '''{ map Flag type CTF }
                  { map Pool type "extra FFA ffa" longname "" }'''
        arenas = [first + FINAL + REGULAR[0], EXTRA[0] + TRAINING, *REGULAR[1:],
                  last, *EXTRA[1:5]]
        bots = ['/* ignored */ { NAME "dRone" aifile "ai/ignored.c" model "unused" }'
                + BOTS[1] + "// next file", *BOTS[2:]]
        code, output = self.parse(arenas, bots)
        self.assertEqual(code, 0)
        expected = [f"room_{i}\troom_{i}\t1" for i in range(24)]
        expected += ["End\tEnd\t1", "Intro\tIntro\t1", "Bridge\tBlue Bridge\t15",
                     "Duel\tDuel\t2", "yard_0\tyard_0\t4", "Flag\tFlag\t8", "Pool\tPool\t1"]
        expected += [f"yard_{i}\tyard_{i}\t4" for i in range(1, 5)]
        self.assertEqual(output.splitlines(), expected + NAMES)

    def test_hyphens_only_inside_skirmish_map_names(self):
        extra = "{ map Bay-2_West-A type ctf }"
        code, output = self.parse([*ARENAS, extra], BOTS)
        self.assertEqual(code, 0)
        self.assertIn("Bay-2_West-A\tBay-2_West-A\t8", output.splitlines())
        self.invalid([*ARENAS, extra, "{ map bay-2_west-a type team }"], BOTS)
        for token in ["-Bay", "Bay-", "Bay--A", "Bay-.A", "Bay-/A", "Bay-\\A",
                      "Bay-;quit", "Bay-+quit", "Bay- A", "Bay-" + "X" * 45]:
            with self.subTest(token=token):
                self.invalid([*ARENAS, f'{{ map "{token}" type ctf }}'], BOTS)
        campaign = [TRAINING.replace("Intro", "Bay-A"), *ARENAS[1:]]
        self.invalid(campaign)
        self.invalid(campaign, BOTS)
        self.invalid(ARENAS, [*BOTS, "{ name Bay-A }"])
        self.invalid(ARENAS, [*BOTS, "{ name Extra bot-key value }"])

    def test_roster_completeness_and_identity(self):
        self.invalid([], BOTS)
        self.invalid(ARENAS, [])
        self.invalid(ARENAS, BOTS[:-1])
        self.invalid([*ARENAS[:-1], "{ map Skip type unknown }"], BOTS)
        self.invalid([*ARENAS[1:], "{ map Fill type team }"], BOTS)
        self.invalid(ARENAS, [*BOTS[1:], "{ name Replacement }"])
        self.invalid(ARENAS, [*BOTS, "{ name DRONE }"])
        self.invalid([*ARENAS, "{ map ROOM_0 type ctf }"], BOTS)
        self.invalid([*ARENAS, "{ map Yard_0 type ffa }"], BOTS)

    def test_roster_invalid_fields_and_structure(self):
        for fields in ["type team", "map Extra", 'map Extra type " "', "map ../X type team",
                       'map "X;quit" type team', 'map X type team longname "bad;title"',
                       "map X type team longname " + "x" * 129]:
            with self.subTest(arena=fields):
                self.invalid([*ARENAS, "{ " + fields + " }"], BOTS)
        for fields in ["model example", 'name ""', 'name "A B"', "name A NAME B",
                       "name +quit", "name A;quit", "name ../X", "name " + "x" * 49]:
            with self.subTest(bot=fields):
                self.invalid(ARENAS, [*BOTS, "{ " + fields + " }"])
        for bad in ["{ name Extra", "/* unclosed", "// embedded\0", '{ name "broken }', "junk"]:
            with self.subTest(bad=bad):
                self.invalid(ARENAS, [*BOTS, bad])
        self.invalid(ARENAS, [*BOTS, "{ name", "Extra }"])

    def test_roster_bounds(self):
        self.invalid(ARENAS, [*BOTS, " " * (1024 * 1024 + 1)])
        self.invalid(ARENAS, [*BOTS, *([" " * (1024 * 1024)] * 4)])
        self.invalid(ARENAS, [*BOTS, *(["// comment"] * 225)])
        self.invalid(ARENAS, ["".join(f"{{ name Agent_{i} }}" for i in range(993)), *BOTS])
        self.invalid(ARENAS, [*BOTS, "{ name Extra note " + "x" * 1025 + " }"])
        self.invalid(ARENAS, [*BOTS, "{ name Extra " + "".join(f"k{i} v " for i in range(64)) + "}"])
