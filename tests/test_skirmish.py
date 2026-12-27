# SPDX-License-Identifier: GPL-2.0-or-later
"""Synthetic Classic match requests. Compile only in the external lab."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from tools import prep


HARNESS = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include "skirmish.hpp"
#include <iostream>
#include <iterator>

int main() {
    const qr::Roster roster{
        {{"Court", "Court", 1}, {"Ring", "Ring", 2}, {"Field", "Field", 4},
         {"Flags", "Flags", 8}, {"Mix", "Mix", 15}},
        {"Scout", "Pilot", "Drone"}
    };
    const std::string input{std::istreambuf_iterator<char>(std::cin), std::istreambuf_iterator<char>()};
    try {
        const auto m = qr::skirmish(roster, input);
        std::cout << m.arena << ' ' << m.rule << ' ' << m.frags << ' ' << m.minutes
                  << ' ' << m.captures << ' ' << m.warmup << ' ' << m.friendly << ' '
                  << m.team << ' ' << m.open << ' ' << m.bots.size();
        for (const auto &bot : m.bots)
            std::cout << ' ' << bot.index << ' ' << bot.skill << ' ' << bot.team;
    } catch (const std::invalid_argument &error) {
        std::cout << error.what();
        return 2;
    }
}
"""

ROSTER = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include <cassert>
#include <cstdlib>
#include <cstring>
struct QRBotSpec { char character[65]; int skill, team; };
struct QRCampaignBus {
    struct { int epoch; } base;
    int count, rules, player_team;
    QRBotSpec bots[11];
};
struct client_t {
    int state;
    struct { struct { int type; } remoteAddress; } netchan;
    const char *userinfo[2];
    int persistant[4];
};
constexpr int CS_ACTIVE=1, NA_BOT=2, NA_LOOPBACK=0;
struct { int integer; } size_limit{3};
auto sv_maxclients=&size_limit;
struct { client_t clients[3]; } svs{};
auto SV_GameClientNum(int n) { return &svs.clients[n]; }
const char *Info_ValueForKey(const char *const *values,const char *key) {
    return values[std::strcmp(key,"skill")!=0];
}
#define Q_stricmp std::strcmp
// VERIFY
int main() {
    QRCampaignBus request{{1},2,3,1,{{"alpha",3,1},{"bravo",2,2}}};
    svs.clients[0]={CS_ACTIVE,{0},{},{}}; // Human.
    auto &first=svs.clients[1], &second=svs.clients[2];
    first={CS_ACTIVE,{NA_BOT},{"2.00","bravo"},{0,0,0,2}};
    second={CS_ACTIVE,{NA_BOT},{"3.00","alpha"},{0,0,0,1}};
    assert(QR_VerifyRoster(&request));
    second.userinfo[0]="4";
    assert(!QR_VerifyRoster(&request));
    second.userinfo[0]="3";
    second.userinfo[1]="bravo";
    assert(!QR_VerifyRoster(&request));
    second.userinfo[1]="alpha";
    second.persistant[3]=2;
    assert(!QR_VerifyRoster(&request));
    second=first;
    assert(!QR_VerifyRoster(&request)); // Cannot satisfy the same slot twice.
    request.rules=1;
    request.player_team=0;
    request.bots[0]=request.bots[1]={"bravo",2,0};
    first.persistant[3]=0;
    second.persistant[3]=3;
    assert(QR_VerifyRoster(&request));
    int local, opponent, ready=1, dead=1;
    auto observe=[&]() { return QR_ObserveBots(1,&local,&opponent,&ready,&dead); };
    assert(observe()==2 && local==0 && opponent==1 && !ready && !dead);
    ready=dead=1;
    assert(observe()==2 && opponent==1 && ready && dead);
    first.persistant[3]=3;
    second.persistant[3]=0;
    assert(QR_VerifyRoster(&request));
    assert(observe()==2 && opponent==2 && !ready && !dead);
    second.persistant[3]=3;
    assert(observe()==2 && opponent==-1 && !QR_VerifyRoster(&request));
    second.state=0;
    assert(observe()==1 && opponent==-1);
    second.state=CS_ACTIVE;
    first.persistant[3]=second.persistant[3]=0;
    assert(!QR_VerifyRoster(&request));
    request.player_team=3;
    assert(!QR_VerifyRoster(&request));
    request.base.epoch=2;
    assert(QR_VerifyRoster(&request)); // The human lost and is waiting in line.
    first.state=0;
    assert(!QR_VerifyRoster(&request));
}
"""


FFA = "0 0 10 0 0 0 0 0 0 1 0 1 0"
DUEL = "1 1 0 999 0 5 0 0 10 1 2 5 0"
TEAM = "2 3 999 8 0 120 1 1 2 2 1 3 1 2 4 2"
CTF = "3 4 0 0 99 0 0 2 0 1 1 2 1"


def replace_field(request, index, value):
    fields = request.split()
    fields[index] = str(value)
    return " ".join(fields)


@unittest.skipUnless(os.environ.get("QUADRAY_LAB") and shutil.which("g++"),
                     "Needs g++ and an external lab")
class SkirmishTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        lab = prep.external("QUADRAY_LAB")
        temp = tempfile.TemporaryDirectory(dir=lab, prefix="skirmish-")
        cls.addClassCleanup(temp.cleanup)
        cls.work = Path(temp.name)
        cls.runner = cls.work / "skirmish.exe"
        (cls.work / "fixture.cpp").write_text(HARNESS, encoding="ascii", newline="\n")
        include = Path(__file__).resolve().parents[1] / "integration"
        env = dict(os.environ, TEMP=temp.name, TMP=temp.name, TMPDIR=temp.name)
        subprocess.run(["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", "-I", include,
                        "fixture.cpp", "-o", cls.runner], cwd=cls.work, env=env, check=True, timeout=90)

    def test_effective_roster_and_duel_rotation(self):
        recipe = Path(__file__).resolve().parents[1] / "integration" / "campaign.edits"
        source = recipe.read_text(encoding="utf-8")
        start = source.index("+static int QR_VerifyRoster(")
        lines = source[start:source.index("\n@@", start)].splitlines()
        body = "\n".join(line.removeprefix("+") for line in lines)
        code = ROSTER.replace("// VERIFY", body)
        (self.work / "verify.cpp").write_text(code, encoding="ascii", newline="\n")
        env = dict(os.environ, TEMP=str(self.work), TMP=str(self.work), TMPDIR=str(self.work))
        subprocess.run(["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror",
                        "verify.cpp", "-o", "verify.exe"], cwd=self.work, env=env, check=True, timeout=90)
        subprocess.run([self.work / "verify.exe"], cwd=self.work, check=True, timeout=10)

    def parse(self, request):
        result = subprocess.run([self.runner], cwd=self.work, input=request.encode("utf-8"),
                                capture_output=True, timeout=10)
        self.assertEqual(result.stderr, b"")
        return result.returncode, result.stdout.decode("ascii")

    def invalid(self, request):
        with self.subTest(request=request[:80]):
            self.assertEqual(self.parse(request), (2, "SKIRMISH_INVALID"))

    def test_rules_and_limits(self):
        for request in [FFA, DUEL, TEAM, CTF, "4 4 0 15 0 5 1 1 0 1 0 5 2"]:
            with self.subTest(request=request):
                self.assertEqual(self.parse(request), (0, request))
        self.assertEqual(self.parse(replace_field(FFA, 2, "010")), (0, FFA))

    def test_tournament_queue_and_repeated_bots(self):
        queue = "1 1 5 0 0 0 0 0 0 11" + " 2 5 0" * 11
        self.assertEqual(self.parse(queue), (0, queue))
        self.invalid(replace_field(queue, 8, 1))
        self.invalid(replace_field(queue, 9, 12) + " 0 1 0")
        self.invalid("0 0 10 0 0 0 0 0 10 0")

    def test_membership_and_modes(self):
        for arena, request in enumerate([FFA, DUEL, TEAM, CTF]):
            self.invalid(replace_field(request, 0, (arena + 1) % 4))
        self.invalid(replace_field(FFA, 0, 5))
        self.invalid(replace_field(TEAM, 13, 3))
        self.invalid("4 2 10 0 0 0 0 0 0 1 0 1 0")

    def test_incompatible_fields(self):
        for request, changes in [
            (FFA, [(1, 5), (2, 0), (2, 1000), (3, 1000), (4, 1), (5, 1), (5, 4),
                   (5, 121), (6, 1), (7, 1), (8, 11), (11, 0), (11, 6), (12, 2)]),
            (DUEL, [(4, 1), (6, 1), (7, 2), (12, 1)]),
            (TEAM, [(4, 1), (6, 2), (7, 0), (7, 3), (12, 0), (15, 1), (15, 3)]),
            (CTF, [(2, 1), (4, 0), (4, 100), (7, 0), (12, 0), (12, 2)]),
        ]:
            for index, value in changes:
                self.invalid(replace_field(request, index, value))

    def test_strict_decimal_and_message_bounds(self):
        for bad in ["-0", "+0", "0.", "0x0", "0e1", "\u0660", "4294967296", "9" * 100]:
            self.invalid(replace_field(FFA, 0, bad))
        padded = FFA.rjust(4096 - len("MATCH "), "0")
        self.assertEqual(self.parse(padded), (0, FFA))
        self.invalid("0" + padded)

    def test_exact_framing(self):
        for bad in ["", "MATCH " + FFA, " " + FFA, FFA + " ", FFA + "\n", FFA + "\0",
                    FFA + ";quit", FFA + " 0", FFA + " 1 2 0", FFA[:-2], FFA[:-1],
                    replace_field(FFA, 9, 2), replace_field(TEAM, 9, 1)]:
            self.invalid(bad)
        for separator in ["  ", "\t", "\r", "\n", "\0", ","]:
            self.invalid(FFA.replace(" ", separator, 1))
