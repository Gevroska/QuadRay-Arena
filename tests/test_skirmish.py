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
struct QRBotSpec { char character[65]; int skill, team; char name[49]="Same"; };
struct QRCampaignBus {
    struct { int epoch; int connected=1; } base;
    int count, rules, player_team;
    QRBotSpec bots[11];
    int player=0, result_ready=0, result_epoch=0, bot_count=0, rejected=0;
    char postgame[1024]{};
};
struct QRDesktopBus {
    QRCampaignBus campaign;
    unsigned char opponent_by_slot[8];
    unsigned char guard[4];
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
struct { client_t clients[12]; } svs{};
auto SV_GameClientNum(int n) { return &svs.clients[n]; }
const char *Info_ValueForKey(const char *const *values,const char *key) {
    assert(!std::strcmp(key,"skill") || !std::strcmp(key,"characterfile"));
    return values[std::strcmp(key,"skill")!=0];
}
#ifdef _WIN32
#define Q_stricmp _stricmp
#else
#include <strings.h>
#define Q_stricmp strcasecmp
#endif
struct { int serverId; } sv{1};
// VERIFY
// Single-thread fixture for the actual publication hook. No real mapping.
static QRDesktopBus shared{};
static auto &transport=shared.campaign;
static bool desktop_mode=true;
static QRCampaignBus *qr_connect() { return &transport; }
static void InterlockedExchange(int *dest,int value) { *dest=value; }
static void InterlockedCompareExchange(int *dest,int value,int expected) {
    if (*dest==expected) *dest=value;
}
#define getenv(key) (desktop_mode || std::strcmp(key,"QR_DESKTOP") ? "1" : nullptr)
// PUBLISH
#undef getenv
static void check_opponent_slots() {
    QRCampaignBus request{{1},3,2,0,{{"alpha",3,0,"Scout"},{"alpha",3,0,"Pilot"},{"bravo",3,0,"Drone"}}};
    request.player=2;
    svs={};
    sv_maxclients->integer=8;
    svs.clients[2]={CS_ACTIVE,{NA_LOOPBACK},{},{}};
    svs.clients[0]={CS_ACTIVE,{NA_BOT},{"3","bravo"},{}};
    svs.clients[4]={CS_ACTIVE,{NA_BOT},{"3","alpha"},{}};
    svs.clients[7]={CS_ACTIVE,{NA_BOT},{"3","alpha"},{}};
    qr_rosterServer=sv.serverId;
    transport=request;
    assert(QR_CampaignSample(&transport,3,2000)==1);
    // Two bots change slots in the tick that delivers postgame.
    svs.clients[0].userinfo[1]="alpha";
    svs.clients[7].userinfo[1]="bravo";
    auto &slots=shared.opponent_by_slot;
    const unsigned char expected[8]={0,0,0,0,0,0,0,3}; // Both aliases stay unknown.
    QR_Postgame("postgame fresh");
    assert(transport.result_ready==1 && !std::memcmp(slots,expected,sizeof(slots)));
    svs.clients[7].userinfo[1]="alpha";
    QR_Postgame("postgame late");
    assert(!std::memcmp(slots,expected,sizeof(slots))); // First result is immutable.
    transport=request;
    QR_Postgame("postgame replaced");
    assert(transport.result_ready==-1 && !std::memcmp(slots,expected,sizeof(slots)));
    svs.clients[7].userinfo[1]="bravo";
    transport=request;
    transport.bots[1]={"alpha",3,0,"SCOUT"};
    transport.bots[2]={"bravo",3,0,"bad name"};
    QR_Postgame("postgame repeated");
    assert(transport.result_ready==1 && slots[0]==1 && slots[4]==2 && !slots[7]);
    desktop_mode=false;
    std::memset(slots,0x55,sizeof(slots));
    transport=request;
    QR_Postgame("postgame developer");
    assert(transport.result_ready==1);
    for (auto slot:slots) assert(slot==0x55); // Developer mapping ends at the campaign.
    desktop_mode=true;
    // Skill or side can distinguish otherwise ambiguous entries.
    transport=request;
    transport.bots[0].skill=4;
    svs.clients[0].userinfo[0]="4";
    QR_Postgame("postgame distinct skill");
    assert(transport.result_ready==1 && slots[0]==1 && slots[4]==2);
    transport=request;
    transport.bots[0].team=1;
    svs.clients[0].userinfo[0]="3";
    svs.clients[0].persistant[3]=1;
    QR_Postgame("postgame distinct side");
    assert(transport.result_ready==1 && slots[0]==1 && slots[4]==2);
}
static void check_classic_campaign(int count,int skill) {
    const char *levels[]={"1.00","2.00","3.00","4.00","5.00"};
    QRCampaignBus request{{1},count,2,0,{}};
    svs={};
    sv_maxclients->integer=12;
    svs.clients[0]={CS_ACTIVE,{NA_LOOPBACK},{},{}};
    for (int i=0;i<count;++i) {
        request.bots[i]={"alpha",skill,0};
        svs.clients[i+1]={CS_ACTIVE,{NA_BOT},{levels[skill-1],"alpha"},{}};
    }
    // The last requested character joins first. All other slots repeat.
    request.bots[count-1]={"bravo",skill,0};
    auto &first=svs.clients[1];
    first.userinfo[1]="bravo";
    int local, opponent, ready=1, dead=1;
    auto observe=[&]() { return QR_ObserveBots(0,&local,&opponent,&ready,&dead); };
    assert(observe()==count && local==0 && opponent==1);
    qr_rosterServer=sv.serverId;
    assert(QR_CampaignSample(&request,count,30000)==1);
    assert(QR_FinalRoster(&request));
    ++sv.serverId;
    assert(!QR_FinalRoster(&request));
    qr_rosterServer=sv.serverId;
    request.player=1;
    assert(!QR_FinalRoster(&request));
    request.player=0;
    ready=dead=1;
    first.state=0;
    assert(observe()==count-1 && opponent==(count==1 ? -1 : 2) && !ready && !dead);
    assert(!QR_VerifyRoster(&request));
    assert(QR_CampaignSample(&request,count-1,29999)==0);
    assert(QR_CampaignSample(&request,count-1,30000)==-1);
    first.state=CS_ACTIVE;
    assert(observe()==count && opponent==1 && QR_VerifyRoster(&request));
    first.userinfo[1]="alpha";
    assert(!QR_FinalRoster(&request)); // Correct headcount, wrong multiplicity.
    transport=request;
    transport.bot_count=count;
    QR_Postgame("postgame stale");
    assert(transport.result_ready==-1);
    first.userinfo[1]="bravo";
    QR_Postgame("postgame late");
    assert(transport.result_ready==-1); // The next sample cannot repair a rejected result.
    transport=request;
    transport.rejected=1;
    QR_Postgame("postgame expired");
    assert(transport.result_ready==-1);
    transport=request;
    QR_Postgame("postgame fresh");
    assert(transport.result_ready==1 && transport.result_epoch==1 && transport.bot_count==count);
    auto &slots=shared.opponent_by_slot;
    assert(!slots[0] && slots[1]==count);
    for (int i=2;i<8;++i) assert(slots[i]==(i<=count ? i-1 : 0));
    for (auto byte:shared.guard) assert(byte==0x77); // Slots 8 through 11 never write past the array.
    first.userinfo[1]="alpha";
    QR_Postgame("postgame replacement");
    assert(transport.result_ready==1 && !std::strcmp(transport.postgame,"postgame fresh"));
    first.userinfo[1]="bravo";
    auto &last=svs.clients[count];
    last.userinfo[0]=levels[skill%5];
    assert(!QR_VerifyRoster(&request));
    last.userinfo[0]=levels[skill-1];
    last.persistant[3]=3;
    assert(!QR_VerifyRoster(&request)); // No duel queue in Classic.
    last.persistant[3]=1;
    assert(!QR_VerifyRoster(&request));
    last.persistant[3]=0;
    assert(QR_VerifyRoster(&request));
    if (count<11) {
        svs.clients[count+1]=last;
        assert(observe()==count+1 && !QR_VerifyRoster(&request));
    }
}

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
    second.state=0;
    request.count=1;
    assert(QR_VerifyRoster(&request)); // A spectator can leave a single bot waiting.
    request.count=2;
    second.state=CS_ACTIVE;
    first.state=0;
    assert(!QR_VerifyRoster(&request));
    std::memset(shared.guard,0x77,sizeof(shared.guard));
    check_opponent_slots();
    for (int skill=1;skill<=5;++skill)
        for (int count=1;count<=11;++count)
            check_classic_campaign(count,skill);
}
"""


SIDE = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include "native_bus.h"
#include <cassert>
#include <cstdio>
#include <cstring>
#include <string>

constexpr int CS_FREE=0, CS_CONNECTED=2, CS_ACTIVE=4, NA_LOOPBACK=0, NA_BOT=1, NA_IP=2;
constexpr int MAX_MODELS=256, MAX_SOUNDS=256, local=1;
constexpr int player_info=32+MAX_MODELS+MAX_SOUNDS+local;
struct client_t {
    int state;
    struct { struct { int type; } remoteAddress; } netchan;
    const char *userinfo[2]{};
    int persistant[4]{};
};
struct { client_t clients[4]; } svs{};
struct { int integer; } size_limit{3};
auto sv_maxclients=&size_limit;
struct { int restartTime; const char *configstrings[1024]; } sv{};
int network, gametype;
std::string commands;
int Cvar_VariableIntegerValue(const char *key) {
    if (!std::strcmp(key,"net_enabled")) return network;
    assert(!std::strcmp(key,"g_gametype"));
    return gametype;
}
const char *Info_ValueForKey(const char *info,const char *key) {
    assert(info && !std::strcmp(key,"t"));
    return info;
}
constexpr int qtrue=1;
const char *immediate;
static QRDesktopBus controls{};
bool spectator_join, permit_team;
int team_requests;
void SV_ExecuteClientCommand(client_t *client,const char *text,int allowed) {
    if (client==&svs.clients[3] && spectator_join) {
        assert(client->netchan.remoteAddress.type==NA_BOT && client->state==CS_ACTIVE);
        assert(client->persistant[3]==3 && allowed==qtrue && !std::strcmp(text,"team blue"));
        ++team_requests;
        if (permit_team) {
            client->persistant[3]=2;
            sv.configstrings[player_info+2]="2";
        }
        return;
    }
    assert(client==&svs.clients[local] && allowed==qtrue);
    assert(commands.empty() && !controls.side_request && !controls.order_dispatched);
    commands+=text;
    if (immediate) sv.configstrings[player_info]=immediate;
}
auto SV_GameClientNum(int n) { return &svs.clients[n]; }
const char *Info_ValueForKey(const char *const *values,const char *key) {
    if (!std::strcmp(key,"skill")) return values[0];
    assert(!std::strcmp(key,"characterfile"));
    return values[1];
}
#define Q_stricmp _stricmp
const char *va(const char *format,const char *name,int skill,const char *team) {
    static char buffer[128];
    const int n=std::snprintf(buffer,sizeof(buffer),format,name,skill,team);
    assert(n>0 && n<int(sizeof(buffer)));
    return buffer;
}
std::string pending;
int attempts, dropped=-1;
const char *spawn_character;
void Cmd_TokenizeString(const char *text) {
    assert(pending.empty());
    pending=text;
}
int SV_GameCommand() {
    assert(pending=="addbot Scout_2 4 blue 0");
    pending.clear();
    ++attempts;
    if (!spawn_character) return 1; // Handled, but no client joined.
    assert(svs.clients[3].state==CS_FREE);
    svs.clients[3]={CS_ACTIVE,{NA_BOT},{"4.00",spawn_character},{0,0,0,spectator_join?3:2}};
    sv.configstrings[player_info+2]=spectator_join?"3":"2";
    return 1;
}
void SV_DropClient(client_t *client,const char *) {
    assert(client!=&svs.clients[local] && client->netchan.remoteAddress.type==NA_BOT);
    assert(client->state==CS_ACTIVE && dropped<0);
    dropped=int(client-svs.clients);
    client->state=CS_FREE;
}
// LIVE EDITS
// SIDE FRAME

constexpr LONG64 epoch=17;
constexpr LONG64 packed(int side) { return (epoch<<32)|(side+1); }
constexpr LONG64 red_order=(epoch<<32)|0x13101;

void tick(LONG64 request,int slot=local) {
    controls.side_request=request;
    commands.clear();
    QR_SideFrame(&controls,slot);
    assert(!controls.side_request && pending.empty());
}

void check_edits() {
    auto &session=controls.campaign;
    session.rules=gametype=3;
    session.slots=size_limit.integer=4;
    session.count=session.bot_count=2;
    session.bots[0]={"Scout_2","scout",2,4};
    session.bots[1]={"Pilot","pilot",1,3};
    controls.lineup_revision=controls.edit_revision=1;
    controls.addition=session.bots[0];
    svs.clients[0]={CS_ACTIVE,{NA_BOT},{"4.00","SCOUT"},{0,0,0,2}};
    svs.clients[local]={CS_ACTIVE,{NA_LOOPBACK},{},{0,0,0,1}};
    svs.clients[2]={CS_ACTIVE,{NA_BOT},{"3.00","pilot"},{0,0,0,1}};
    sv.configstrings[player_info-local]="2";
    sv.configstrings[player_info]=sv.configstrings[player_info+1]="1";
    auto edit=[](int index) { return qr_bot_code(epoch,3,1,index); };
    const LONG64 add=edit(-1);
    assert(add==((epoch<<32)|0x23101) && edit(10)==add+11 && !edit(-2) && !edit(11));
    auto unchanged=[&](LONG64 request) {
        const auto revision=controls.lineup_revision;
        const auto count=session.count;
        const int before=attempts;
        tick(request);
        assert(commands.empty() && attempts==before && dropped<0 && !session.rejected);
        assert(controls.lineup_revision==revision && session.count==count && session.bot_count==count);
    };
    for (LONG64 bad : {add-(1LL<<32),add+(1LL<<32),add|0x80,add|(1LL<<31),
                       qr_bot_code(epoch,4,1,-1),qr_bot_code(epoch,3,2,-1),edit(2),edit(10)})
        unchanged(bad);
    network=1;
    unchanged(add);
    network=0;
    controls.edit_revision=0;
    unchanged(add);
    controls.lineup_revision=0;
    unchanged(add); // Live edits disabled even if the request revision matches.
    controls.lineup_revision=controls.edit_revision=1;
    session.slots=size_limit.integer=3;
    unchanged(add);
    session.slots=size_limit.integer=4;
    unchanged(edit(0)); // The only opponent cannot leave.
    svs.clients[2].userinfo[0]="5.00";
    unchanged(edit(1)); // The live slot no longer matches the requested teammate.
    svs.clients[2].userinfo[0]="3.00";
    auto &bot=controls.addition;
    for (const char *bad : {"","a b","a;quit","a\nquit","a\"b"}) {
        std::strcpy(bot.name,bad);
        unchanged(add);
    }
    std::memset(bot.name,'a',sizeof(bot.name));
    unchanged(add);
    bot=session.bots[0];
    bot.skill=6;
    unchanged(add);
    bot.skill=4;
    bot.team=0;
    unchanged(add);
    bot=session.bots[0];
    tick(add);
    assert(attempts==1 && !session.rejected && controls.lineup_revision==1);
    assert(session.count==2 && session.bot_count==2 && svs.clients[3].state==CS_FREE);
    spectator_join=true;
    spawn_character="pilot";
    tick(add);
    assert(attempts==2 && !team_requests && dropped==3 && svs.clients[3].state==CS_FREE);
    assert(controls.lineup_revision==1 && session.count==2 && session.bot_count==2);
    dropped=-1;
    spawn_character="scout";
    tick(add);
    assert(attempts==3 && team_requests==1 && dropped==3 && svs.clients[3].state==CS_FREE);
    assert(controls.lineup_revision==1 && session.count==2 && session.bot_count==2);
    dropped=-1;
    permit_team=true;
    tick(add);
    assert(attempts==4 && team_requests==2 && session.count==3 && session.bot_count==3);
    assert(controls.lineup_revision==2 && !controls.order_team && !session.rejected);
    assert(!std::strcmp(session.bots[2].name,"Scout_2") && session.bots[2].skill==4 && session.bots[2].team==2);
    unchanged(edit(1)); // Stale revision after a successful addition.
    controls.edit_revision=2;
    unchanged(add); // All client slots occupied.
    tick(edit(1)); // Index one is the local client slot but the teammate occupies slot two.
    assert(dropped==2 && session.count==2 && session.bot_count==2);
    assert(controls.lineup_revision==3 && !controls.order_team && !std::strcmp(session.bots[1].name,"Scout_2"));
    dropped=-1;
    controls.edit_revision=3;
    tick(edit(1)); // Resolve the second identical bot across the empty client slot.
    assert(dropped==3 && svs.clients[0].state==CS_ACTIVE && svs.clients[local].state==CS_ACTIVE);
    assert(controls.lineup_revision==4 && session.count==1 && session.bot_count==1 && !session.rejected);
    // A bot already on the right team needs no follow-up command.
    controls.edit_revision=4;
    spectator_join=false;
    dropped=-1;
    tick(add);
    assert(attempts==5 && team_requests==2 && session.count==2 && controls.lineup_revision==5);
}

int main() {
    controls.version=QR_DESKTOP_CONTROLS;
    auto &session=controls.campaign;
    session.base.epoch=epoch;
    session.base.connected=1;
    session.base.active=1;
    session.player=local;
    svs.clients[0]={CS_ACTIVE,{NA_BOT}};
    svs.clients[local]={CS_ACTIVE,{NA_LOOPBACK}};
    sv.configstrings[22]="";
    auto &team=sv.configstrings[player_info];
    auto &bot_team=sv.configstrings[player_info-local];
    const char *sides[]={"0","1","2","3"};
    const char *expected[]={"team free","team red","team blue","team spectator"};
    for (int rule : {0,1,3,4}) {
        session.rules=gametype=rule;
        const auto legal=[rule](int side) { return side==3 || (rule<3 ? side==0 : side==1 || side==2); };
        for (int from=0;from<4;++from) {
            if (!legal(from)) continue;
            for (int to=0;to<4;++to) {
                team=bot_team=sides[from];
                tick(packed(to));
                const bool change=legal(to) && from!=to;
                assert(commands==(change ? expected[to] : ""));
                assert(controls.side_observed==packed(from)); // VM has not accepted the command.
                assert(!controls.order_dispatched);
                tick(0);
                assert(commands.empty() && controls.side_observed==packed(from));
                assert(controls.order_team==(rule>=3 && from!=3 ? packed(from) : 0));
                if (change) {
                    team=sides[to];
                    tick(0);
                    assert(commands.empty() && controls.side_observed==packed(to) && !controls.order_team);
                }
            }
        }
    }

    const char *phrases[]={"i am the leader","everyone follow me","everyone camp here",
                           "everyone report","i stop being the leader","everyone roam",
                           "everyone defend the base","everyone get enemy flag"};
    for (int rule : {3,4}) {
        session.rules=gametype=rule;
        for (int side : {1,2}) {
            team=bot_team=sides[side];
            const LONG64 base=(epoch<<32)|(rule==3 ? 0x13000 : 0x14000)|(side==1 ? 0x100 : 0x200);
            for (int order=-1;order<=8;++order) {
                const bool valid=order>=0 && (order<=4 || (rule==3 ? order==5 : order==6 || order==7));
                const auto code=base+order+1;
                assert(qr_order_code(epoch,rule,side,order)==(valid ? code : 0));
                controls.order_dispatched=0;
                tick(code);
                assert(controls.side_observed==packed(side) && controls.order_team==packed(side));
                assert(controls.order_dispatched==(valid ? code : 0));
                if (valid) assert(commands==std::string("say_team \"")+phrases[order]+"\"");
                else assert(commands.empty());
                tick(0);
                assert(commands.empty()); // No replay on a later frame.
            }
        }
    }

    session.rules=gametype=3;
    team=bot_team="1";
    for (LONG64 bad : {red_order-(1LL<<32), red_order+(1LL<<32), red_order+0x1000,
                       red_order+0x100, red_order|0x10, red_order|(1LL<<31)}) {
        tick(bad);
        assert(commands.empty() && !controls.order_dispatched && controls.order_team==packed(1));
    }
    auto unavailable=[&](int side) {
        tick(red_order);
        assert(commands.empty() && !controls.order_dispatched && !controls.order_team);
        assert(controls.side_observed==packed(side));
    };
    for (const char *entry : {"2","3","0","","1x"}) {
        bot_team=entry;
        unavailable(1);
    }
    bot_team=nullptr;
    unavailable(1);
    bot_team="1";
    svs.clients[0].state=CS_CONNECTED;
    unavailable(1);
    svs.clients[0].state=CS_ACTIVE;
    team="3";
    unavailable(3);
    team="1";
    bot_team="2";
    svs.clients[2]={CS_ACTIVE,{NA_BOT}};
    sv.configstrings[player_info+1]="1";
    tick(red_order);
    assert(commands=="say_team \"i am the leader\"" && controls.order_dispatched==red_order);
    controls.order_dispatched=0;
    svs.clients[2].state=0;
    unavailable(1);
    bot_team="1";
    immediate="3";
    tick(packed(2));
    assert(commands=="team blue" && controls.side_observed==packed(3) && !controls.order_team);
    assert(QR_RosterSide(local)==3); // A following spectator still owns this slot.
    immediate=nullptr;
    team="1";
    for (LONG64 bad : {packed(2)-(1LL<<32), epoch<<32, packed(4), packed(2)|(1LL<<16)}) {
        tick(bad);
        assert(commands.empty() && controls.side_observed==packed(1));
    }
    auto reject=[&](auto &field,auto invalid,int slot=local) {
        const auto saved=field;
        field=invalid;
        tick(red_order,slot);
        assert(commands.empty() && !controls.side_observed && !controls.order_team && !controls.order_dispatched);
        tick(packed(2),slot);
        assert(commands.empty() && !controls.side_observed);
        field=saved;
        tick(0);
        assert(commands.empty() && controls.side_observed==packed(1) && controls.order_team==packed(1));
    };
    reject(controls.version,0);
    reject(session.base.epoch,0);
    reject(session.base.connected,0);
    reject(session.base.active,0);
    reject(session.base.shutdown,1);
    reject(session.rejected,1);
    reject(session.player,0);
    reject(session.player,-1,-1);
    reject(size_limit.integer,local);
    reject(svs.clients[local].state,CS_CONNECTED);
    reject(svs.clients[local].netchan.remoteAddress.type,NA_BOT);
    reject(network,1);
    reject(gametype,4);
    reject(sv.configstrings[22],"1");
    reject(sv.restartTime,1000);
    reject(team,nullptr);
    reject(team,"");
    reject(team,"0");
    reject(team,"1x");
    reject(team,"4");
    svs.clients[2].netchan.remoteAddress.type=NA_IP;
    reject(svs.clients[2].state,CS_CONNECTED);
    reject(svs.clients[2].state,CS_ACTIVE);
    session.rules=gametype=2; // The campaign cannot accept skirmish requests.
    team="0";
    tick(red_order);
    assert(commands.empty() && !controls.side_observed && !controls.order_team && !controls.order_dispatched);
    tick(packed(3));
    assert(commands.empty() && !controls.side_observed);
    check_edits();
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
        start = source.index("+static void QR_Postgame(")
        lines = source[start:source.index("\n@@", start)].splitlines()
        publish = "\n".join(line.removeprefix("+") for line in lines)
        code = ROSTER.replace("// VERIFY", body).replace("// PUBLISH", publish)
        (self.work / "verify.cpp").write_text(code, encoding="ascii", newline="\n")
        env = dict(os.environ, TEMP=str(self.work), TMP=str(self.work), TMPDIR=str(self.work))
        subprocess.run(["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror",
                        "verify.cpp", "-o", "verify.exe"], cwd=self.work, env=env, check=True, timeout=90)
        subprocess.run([self.work / "verify.exe"], cwd=self.work, check=True, timeout=10)

    @unittest.skipUnless(os.name == "nt", "Desktop controls need Windows")
    def test_side_requests_and_vm_observation(self):
        include = Path(__file__).resolve().parents[1] / "integration"
        source = (include / "campaign.edits").read_text(encoding="utf-8")
        start = source.index("+// Live bot edits")
        lines = source[start:source.index("+// Read the roster entry", start)].splitlines()
        edits = "\n".join(line.removeprefix("+") for line in lines)
        start = source.index("+static int QR_RosterSide(")
        lines = source[start:source.index("+static int QR_VerifyRoster(", start)].splitlines()
        body = "\n".join(line.removeprefix("+") for line in lines)
        code = SIDE.replace("// LIVE EDITS", edits).replace("// SIDE FRAME", body)
        (self.work / "side.cpp").write_text(code, encoding="ascii", newline="\n")
        env = dict(os.environ, TEMP=str(self.work), TMP=str(self.work), TMPDIR=str(self.work))
        subprocess.run(["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", "-I", include,
                        "side.cpp", "-o", "side.exe"], cwd=self.work, env=env, check=True, timeout=90)
        subprocess.run([self.work / "side.exe"], cwd=self.work, env=env, check=True, timeout=10)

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
