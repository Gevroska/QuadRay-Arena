// SPDX-License-Identifier: GPL-2.0-or-later
// QuadRay Arena shared-memory transport for Windows x64.
// Windows x64 only, exchange native vertex data, never pointers or engine structures.
#pragma once
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <string.h>
#include <windows.h>
#include <stdint.h>
#include <stdlib.h>
#define QR_W 960
#define QR_H 540
#define QR_BYTES (QR_W*QR_H*4)
#define QR_MAGIC 0x51520004
#include "fx.h"
#define QR_BLOCK (16*1024*1024)
#define QR_TEXTURES 8192
#define QR_POOL (256*1024*1024)
static inline DWORD qr_stamp(void) {
    LARGE_INTEGER hz,now;
    QueryPerformanceFrequency(&hz);
    QueryPerformanceCounter(&now);
    return (DWORD)((now.QuadPart/hz.QuadPart)*1000LL+(now.QuadPart%hz.QuadPart)*1000LL/hz.QuadPart);
}
typedef struct {
    volatile LONG state; // 0 empty, 1 producer, 2 ready, 3 reader
    uint32_t number;
    uint32_t length;
    unsigned char data[QR_BLOCK];
} QRSlot;
typedef struct {
    uint32_t magic;
    volatile LONG shutdown, produced, skipped, displayed, active, width, height;
    QRSlot slots[2];
    volatile LONG write,read,overflow,delivered,oldest_ms,wrong,epoch,end_count;
    volatile LONG human_score,bot_score,human_health,bot_health,clock_ms,connected,bot_moved,shots;
    volatile LONG jump_seen,weapon_bits,damage_to_bot,damage_to_player,respawn_player,respawn_bot,human_moved,bot_fired;
    struct QRInput { uint32_t stamp,kind; int32_t a,b; } events[512];
    struct QRTexture { unsigned start; volatile LONG size; } textures[QR_TEXTURES];
    unsigned char pool[QR_POOL];
} QRBus;
struct QRBotSpec { char name[49], character[65]; LONG team, skill; };
// Classic campaign and skirmish sessions allocate this suffix. The owner
// fills the request before launch. The child publishes the observed rules
// on connection and at most one immutable campaign result.
typedef struct {
    QRBus base;
    volatile LONG result_ready;
    LONG result_epoch, player, rules, skill, frags, minutes;
    char map[64];
    char postgame[1024];
    // Skirmish v1. The host fills these before starting a suspended child.
    LONG count, local_team;
    struct QRBotSpec bots[11];
    volatile LONG rejected;
    LONG captures, warmup, friendly, slots, player_team, bot_count;
} QRCampaignBus;
// Desktop v7 controls follow the existing campaign region in every desktop
// mapping. Developer sessions retain the unextended scene mapping.
#define QR_DESKTOP_CONTROLS 0x51524407
typedef struct {
    QRCampaignBus campaign;
    uint32_t version;
    volatile LONG pause_request, pause_applied;
    volatile LONG sound_ready; // Zero before open, 1 on success, -1 if unavailable.
    char output[1025]; // NUL-terminated UTF-8. Empty selects the system default.
    // Atomically pair each side with its map epoch. Zero means unavailable.
    volatile LONG64 side_request, side_observed;
    // The local server publishes a side with an active teammate and the
    // last dispatched order. Orders and side changes share one request.
    volatile LONG64 order_team, order_dispatched;
    // Only the server writes the active lineup after launch. The desktop
    // reads it during an acknowledged hold and publishes the edit payload
    // before exchanging side_request. Zero disables live edits.
    volatile LONG lineup_revision;
    LONG edit_revision;
    struct QRBotSpec addition;
    // Client demo v1. The host queues one epoch-tagged action, the client
    // writes recorder state (0 idle, 1 open, 2 closed, -1 error).
    volatile LONG64 record_request;
    volatile LONG record_state, playback; // Playback 1 loading, 2 active, 3 EOF, -1 error.
    // Demo transport. Host supplies a fixed seek target and quarter-speed
    // multiplier. Only the client publishes elapsed playback milliseconds.
    LONG demo_target;
    volatile LONG demo_rate, demo_ms;
} QRDesktopBus;
static inline LONG64 qr_record_code(LONG epoch, int start) {
    if (epoch <= 0 || (start != 0 && start != 1)) return 0;
    return ((LONG64)epoch << 32) | (start + 1);
}
static inline LONG64 qr_side_code(LONG epoch, int rule, int side) {
    const int teams = rule == 3 || rule == 4;
    if (epoch <= 0 || (!teams && rule != 0 && rule != 1)) return 0;
    if (side != 3 && (teams ? side != 1 && side != 2 : side != 0)) return 0;
    return ((LONG64)epoch << 32) | (side + 1);
}
// Team orders v1. The low word includes rule and side to reject even
// a valid order if the player changes teams before the server consumes it.
static inline LONG64 qr_order_code(LONG epoch, int rule, int side, int order) {
    if (epoch <= 0 || (rule != 3 && rule != 4) || (side != 1 && side != 2) ||
        order < 0 || order > 7 || (order == 5 && rule != 3) || (order >= 6 && rule != 4)) return 0;
    return ((LONG64)epoch << 32) | 0x10000 | (rule << 12) | (side << 8) | (order + 1);
}
// A held skirmish can queue one edit for the next live server tick.
// Tag it separately from team orders. Index -1 adds the prepared entry.
static inline LONG64 qr_bot_code(LONG epoch, int rule, int side, int index) {
    if (!qr_side_code(epoch, rule, side) || index < -1 || index > 10) return 0;
    return ((LONG64)epoch << 32) | 0x20000 | (rule << 12) | (side << 8) | (index + 2);
}
static inline QRBus *qr_connect(void) {
    const char *name = getenv("QR_SESSION");
    if (!name || strncmp(name, "Local\\QRArena", 13) || strlen(name)!=45) return NULL;
    HANDLE h = OpenFileMappingA(FILE_MAP_ALL_ACCESS, FALSE, name);
    if (!h) return NULL;
    SIZE_T size = (getenv("QR_CAMPAIGN") || getenv("QR_SKIRMISH")) ? sizeof(QRCampaignBus) : sizeof(QRBus);
    if (getenv("QR_DESKTOP")) size=sizeof(QRDesktopBus);
    QRBus *bus = (QRBus *)MapViewOfFile(h, FILE_MAP_ALL_ACCESS, 0, 0, size);
    CloseHandle(h);
    if (bus && bus->magic!=QR_MAGIC) { UnmapViewOfFile(bus); return NULL; }
    if (bus && size==sizeof(QRDesktopBus) && ((QRDesktopBus *)bus)->version!=QR_DESKTOP_CONTROLS) {
        UnmapViewOfFile(bus);
        return NULL;
    }
    return bus;
}
