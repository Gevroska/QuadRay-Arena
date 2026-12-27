# SPDX-License-Identifier: GPL-2.0-or-later
"""Exercise the Classic VM exit observer without loading a game or opening a mapping."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from tools import prep


INCLUDE = Path(__file__).resolve().parents[1] / "integration"
RECIPE = INCLUDE / "campaign.edits"

FIXTURE = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include "native_bus.h"
#include <stdio.h>

#define CHECK(test) do { if (!(test)) { fprintf(stderr, "check failed at %d: %s\n", __LINE__, #test); exit(1); } } while (0)
enum { EXEC_APPEND=2, CS_CONNECTED=2, CS_ACTIVE=4, NA_LOOPBACK=0, NA_BOT=1, NA_IP=2 };
typedef struct {
    int state;
    struct { struct { int type; } remoteAddress; } netchan;
} client_t;
static client_t players[3];
static struct { client_t *clients; } svs={players};
static struct { int integer; } limit={3}, *sv_maxclients=&limit;
static struct { const char *configstrings[23]; } sv;
static QRDesktopBus shared;
static int desktop=1, skirmish=1, campaign, network, gametype, mapped;

static const char *environment(const char *key) {
    if (!strcmp(key,"QR_DESKTOP")) return desktop ? "1" : NULL;
    if (!strcmp(key,"QR_SKIRMISH")) return skirmish ? "1" : NULL;
    CHECK(!strcmp(key,"QR_CAMPAIGN"));
    return campaign ? "2" : NULL;
}
static int setting(const char *key) {
    if (!strcmp(key,"net_enabled")) return network;
    CHECK(!strcmp(key,"g_gametype"));
    return gametype;
}
#define qr_connect() (mapped ? &shared.campaign.base : NULL)
#define getenv environment
#define Cvar_VariableIntegerValue setting
// OBSERVER
#undef Cvar_VariableIntegerValue
#undef getenv
#undef qr_connect

static const char *next="vstr nextmap\n", *first="vstr d1\n", *duel="map_restart 0\n";
static void check_exit(const char *text, LONG expected) {
    QR_RoundExit(EXEC_APPEND,text);
    CHECK(shared.round_exit_epoch==expected);
}
static void rule(int value) {
    gametype=shared.campaign.rules=value;
}

int main(int argc,char **argv) {
    (void)argv;
    QRCampaignBus *s=&shared.campaign;
    shared.version=QR_DESKTOP_CONTROLS;
    s->base.epoch=7;
    s->base.active=s->base.connected=1;
    s->player=1;
    s->slots=limit.integer;
    s->count=s->bot_count=1;
    players[0].state=players[1].state=CS_ACTIVE;
    players[0].netchan.remoteAddress.type=NA_BOT;
    players[1].netchan.remoteAddress.type=NA_LOOPBACK;
    sv.configstrings[22]="1";
    rule(0);
    check_exit(next,0); // No mapping yet. The observer may retry.
    mapped=1;

    // Each rejection changes one property of a valid free-for-all exit.
#define REJECT(field,bad,good) do { field=(bad); check_exit(next,0); field=(good); } while (0)
    REJECT(desktop,0,1);
    REJECT(skirmish,0,1);
    REJECT(campaign,1,0);
    REJECT(network,1,0);
    REJECT(svs.clients,NULL,players);
    REJECT(sv_maxclients,NULL,&limit);
    REJECT(shared.version,0x51524407,QR_DESKTOP_CONTROLS);
    REJECT(s->base.epoch,0,7);
    REJECT(s->base.epoch,-1,7);
    REJECT(s->base.active,0,1);
    REJECT(s->base.connected,0,1);
    REJECT(s->base.shutdown,1,0);
    REJECT(s->rejected,1,0);
    REJECT(s->player,-1,1);
    REJECT(s->player,limit.integer,1);
    REJECT(s->player,0,1);
    REJECT(players[1].state,CS_CONNECTED,CS_ACTIVE);
    REJECT(players[1].netchan.remoteAddress.type,NA_IP,NA_LOOPBACK);
    REJECT(players[0].netchan.remoteAddress.type,NA_LOOPBACK,NA_BOT);
    players[2].netchan.remoteAddress.type=NA_IP;
    REJECT(players[2].state,CS_CONNECTED,0);
    REJECT(gametype,1,0);
#undef REJECT

    const char *bad[] = {NULL,"","vstr next","vstr nextmap","vstr nextmap\r\n","vstr d1",
        "vstr d2\n","vstr nextmap\nquit\n","map_restart","map_restart 0","map_restart 1\n",
        "map_restart 0\n ","postgame 1\n"};
    const char *early[] = {NULL,"","0","01","1x"};
    for (int mode=0;mode<=5;++mode) {
        rule(mode);
        const char *command=mode==1 ? duel : next;
        QR_RoundExit(0,command);
        QR_RoundExit(1,command);
        CHECK(!shared.round_exit_epoch);
        for (size_t i=0;i<sizeof(bad)/sizeof(*bad);++i) check_exit(bad[i],0);
        for (size_t i=0;i<sizeof(early)/sizeof(*early);++i) {
            sv.configstrings[22]=early[i];
            check_exit(command,0); // Includes a warmup restart in duel.
        }
        sv.configstrings[22]="1";
        if (mode!=1) check_exit(duel,0);
        if (mode==1 || mode==2 || mode==5) {
            check_exit(first,0);
            check_exit(next,0);
        }
        if (mode==2 || mode==5) continue;

        if (mode==1 && argc>1) {
            s->count=3;
            s->base.epoch=5;
            check_exit(duel,0);
            check_exit(duel,0);
            s->base.epoch=6;
            check_exit(duel,0);
            s->base.epoch=7;
        }
        // Simulate fresh children by resetting only the publication slot.
        // The player can watch a duel or finish a team game on either side.
        for (int i=0;i<(mode==1 ? 1 : 2);++i) {
            s->player_team=mode==1 ? 3 : (mode>=3 ? i+1 : 0);
            const char *valid=i ? first : command;
            check_exit(valid,7);
            check_exit(valid,7);
            s->base.epoch=8;
            check_exit(valid,7); // No overwrite after an automatic round change.
            s->base.epoch=7;
            shared.round_exit_epoch=0;
        }
    }
    return 0;
}
"""


class RotationTests(unittest.TestCase):
    def test_observer_preserves_command_dispatch(self):
        source = RECIPE.read_text(encoding="utf-8")
        # A zero-length insertion leaves the pinned dispatch in place.
        hook = source.split("@@ server/sv_game.c 322 0\n", 1)[1].split("\n@@", 1)[0]
        self.assertEqual([line.removeprefix("+").strip() for line in hook.splitlines()], [
            "QR_RoundExit((int)args[1],(const char *)VMA(2));",
            "QR_Postgame((const char *)VMA(2));",
        ])
        self.assertEqual(source.count("QR_RoundExit("), 2)

    @unittest.skipUnless(os.name == "nt" and os.environ.get("QUADRAY_LAB") and shutil.which("gcc"),
                         "Needs Windows, gcc and an external lab")
    def test_classic_intermission_exit(self):
        source = RECIPE.read_text(encoding="utf-8")
        start = source.index("+static void QR_RoundExit(")
        end = source.index("\n+}", start) + 3
        observer = "\n".join(line.removeprefix("+") for line in source[start:end].splitlines())
        with tempfile.TemporaryDirectory(dir=prep.external("QUADRAY_LAB"), prefix="rotation-") as temp:
            work = Path(temp)
            env = dict(os.environ, TEMP=temp, TMP=temp, TMPDIR=temp)
            (work / "fixture.c").write_text(FIXTURE.replace("// OBSERVER", observer),
                                            encoding="ascii", newline="\n")
            subprocess.run(["gcc", "-std=c11", "-Wall", "-Wextra", "-Werror", "-I", INCLUDE,
                            "fixture.c", "-o", "fixture.exe"], cwd=work, env=env, check=True, timeout=90)
            for flags in ([], ["queued"]):
                subprocess.run([work / "fixture.exe", *flags], cwd=work, env=env, check=True, timeout=10)
