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
#include "latency_input.h"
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
// Desktop v9 controls follow the existing campaign region in every desktop
// mapping. Developer sessions retain the unextended scene mapping.
#define QR_DESKTOP_CONTROLS 0x51524409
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
    // First completed skirmish intermission in this child. Zero until exit.
    volatile LONG round_exit_epoch;
    // Campaign v9. One-based catalog opponent indices by server slot.
    // Zero for unknown identities. Publish together with result_ready.
    unsigned char opponent_by_slot[8];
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
// Input timing v1 is an optional developer suffix to the unextended bus.
// Each input owner maps it once. No timing samples enter gameplay events.
typedef char QRTimingLayout[sizeof(QRLatencyInput) == 88336 &&
    sizeof(QRBus) == 32 + 2 * (QR_BLOCK + 12) + 96 + 8192 + 65536 + QR_POOL ? 1 : -1];
static QRLatencyInput *qr_timing;
// Optional view suffix after developer timing or desktop controls v9.
// The desktop host appends it only with an attached world. A client publishes
// one atomic pair before submitting the view. Low 32 bits are refdef time
// in milliseconds. High 32 bits are a continuity ID, zero when unknown.
static volatile LONG64 *qr_view_stamp;
typedef char QRViewStampLayout[sizeof(QRBus)%8==0 && sizeof(QRLatencyInput)%8==0 &&
    sizeof(QRDesktopBus)%8==0 ? 1 : -1];
static inline int qr_desktop_world_enabled(void) {
    const char *desktop = getenv("QR_DESKTOP");
    const char *world = getenv("QR_DESKTOP_WORLD");
    const char *path = getenv("QR_PATH_VIEW");
    return desktop && !strcmp(desktop, "1") && world && !strcmp(world, "1") &&
        path && !strcmp(path, "1") && !getenv("QR_TRACE_WORLD");
}
static inline QRBus *qr_connect(void) {
    const char *name = getenv("QR_SESSION");
    if (!name || strncmp(name, "Local\\QRArena", 13) || strlen(name)!=45) return NULL;
    HANDLE h = OpenFileMappingA(FILE_MAP_ALL_ACCESS, FALSE, name);
    if (!h) return NULL;
    SIZE_T size = (getenv("QR_CAMPAIGN") || getenv("QR_SKIRMISH")) ? sizeof(QRCampaignBus) : sizeof(QRBus);
    const int desktop = getenv("QR_DESKTOP") != NULL;
    if (desktop) size=sizeof(QRDesktopBus);
    const char *opt = getenv("QR_INPUT_TIMING");
    int timed = size == sizeof(QRBus) && opt && !strcmp(opt, "1");
    const char *path = getenv("QR_PATH_VIEW");
    int tracing = desktop ? qr_desktop_world_enabled() :
        (size == sizeof(QRBus) && path && !strcmp(path, "1"));
    if (timed) size += sizeof(QRLatencyInput);
    if (tracing) size += sizeof(LONG64);
    QRBus *bus = (QRBus *)MapViewOfFile(h, FILE_MAP_ALL_ACCESS, 0, 0, size);
    CloseHandle(h);
    if (bus && bus->magic!=QR_MAGIC) { UnmapViewOfFile(bus); return NULL; }
    if (bus && desktop && ((QRDesktopBus *)bus)->version!=QR_DESKTOP_CONTROLS) {
        UnmapViewOfFile(bus);
        return NULL;
    }
    qr_timing = bus && timed ? (QRLatencyInput *)(bus + 1) : NULL;
    qr_view_stamp = bus && tracing ? (volatile LONG64 *)((unsigned char *)bus + size - 8) : NULL;
    return bus;
}

// The ordinary desktop child receives this grant only when its match owns
// a separate timing section. No process-local pointer crosses the bus.
static inline QRLatencyFrames *qr_cpu_child(void) {
    const char *opt = getenv("QR_FRAME_TIMING");
    const char *desktop = getenv("QR_DESKTOP");
    return desktop && !strcmp(desktop, "1") && opt && !strcmp(opt, "1")
        ? qr_cpu_section(getenv("QR_SESSION"), NULL, 0) : NULL;
}

// Renderer thread. A successful claim transfers an empty slot to the
// producer. The caller assigns a sequence only after this succeeds.
static inline int qr_cpu_acquire_slot(QRLatencyFrames *f, QRBus *bus) {
    if (!bus) return -1;
    if (InterlockedCompareExchange(&bus->slots[0].state, 1, 0) == 0) return 0;
    // Preserve the second slot for the next exact claim. A stale prediction
    // or an ordinary untimed view keeps the original two-slot behavior.
    const int unpaced = f && f->version == QR_CPU_VERSION && f->bytes == sizeof(*f) &&
        (DWORD)InterlockedCompareExchange(&f->thread, 0, 0) == GetCurrentThreadId() &&
        (f->active_view == QR_VIEW_UNPACED || f->active_view == QR_VIEW_UNPACED_SENT) &&
        qr_cpu_valid(&f->pending) &&
        f->pending.epoch == (uint32_t)InterlockedCompareExchange(&bus->epoch, 0, 0) &&
        (LONG64)f->pending.id == InterlockedCompareExchange64(&f->reserved_id, 0, 0);
    if (!unpaced && InterlockedCompareExchange(&bus->slots[1].state, 1, 0) == 0) return 1;
    InterlockedIncrement(&bus->skipped);
    return -1;
}

typedef struct {
    QRFrameTiming cached;
    uint64_t last_id, last_input, last_end_us;
    uint32_t last_epoch, last_number;
} QRFrameReader;

// Validate the claimed scene header (seq at 52, epoch at 56) independently
// of the slot envelope. An untimed scene still has a sequence and epoch.
static inline uint32_t qr_cpu_scene_epoch(QRLatencyFrames *f, QRBus *bus, unsigned index) {
    if (!f || !bus || index >= 2 || f->version != QR_CPU_VERSION || f->bytes != sizeof(*f)) return 0;
    QRSlot *slot = &bus->slots[index];
    if (slot->state != 3 || !slot->number || slot->length < 64 || slot->length > QR_BLOCK) return 0;
    uint32_t header[16];
    memcpy(header, slot->data, sizeof(header));
    if (header[0] != QR_MAGIC || header[13] != slot->number ||
        (header[15] != 0x51520402 && header[15] != 0x51520403 && header[15] != 0x51520404) ||
        header[14] != (uint32_t)InterlockedCompareExchange(&bus->epoch, 0, 0)) return 0;
    return header[14];
}

// Sole reader on the Godot owner thread. Copy before releasing the slot.
// A new scene always retires the previous receipt.
static inline void qr_cpu_read(QRFrameReader *reader, QRLatencyFrames *f, QRBus *bus, unsigned index) {
    reader->cached.version = 0;
    const uint32_t epoch = qr_cpu_scene_epoch(f, bus, index);
    if (!epoch) return;
    const QRFrameTiming t = f->slots[index];
    if (t.version != QR_CPU_VERSION || t.slot != index || t.number != bus->slots[index].number ||
        t.epoch != epoch ||
        t.epoch < reader->last_epoch || t.id <= reader->last_id || t.number <= reader->last_number ||
        t.start_us < reader->last_end_us || !qr_cpu_valid(&t) || t.end_us > qr_input_stamp_us() ||
        (int64_t)t.id > InterlockedCompareExchange64(&f->reserved_id, 0, 0) ||
        (t.input_id && (t.input_id <= reader->last_input || t.input_id > f->desktop_input.published))) return;
    reader->cached = t;
    reader->last_id = t.id;
    reader->last_epoch = t.epoch;
    reader->last_number = t.number;
    reader->last_end_us = t.end_us;
    if (t.input_id) reader->last_input = t.input_id;
}

// The sole reader owns index (state 3). A loading scene can remain ready
// in the second slot after newer timed scenes were consumed from the first.
// Only a committed reader in the same epoch can retire that untimed packet.
// The caller retains ownership and must release the slot itself.
static inline int qr_cpu_stale_untimed(const QRFrameReader *reader, QRLatencyFrames *f, QRBus *bus,
                                       unsigned index, uint32_t last, uint32_t epoch) {
    static const unsigned char untimed[sizeof(QRFrameTiming)] = {0};
    return reader && reader->last_id && epoch && reader->last_epoch == epoch &&
        reader->last_number == last && qr_cpu_scene_epoch(f, bus, index) == epoch &&
        bus->slots[index].number < last && !memcmp(&f->slots[index], untimed, sizeof(untimed));
}

// The sole reader owns index (state 3). If a newer scene arrived first
// in slot order, leave it ready and take the requested scene instead.
// Only the subsequent read after copying may advance the real reader.
static inline unsigned qr_cpu_prefer_target(const QRFrameReader *reader, QRLatencyFrames *f, QRBus *bus,
                                            unsigned index, uint32_t last, uint64_t epoch, uint64_t id) {
    if (!reader || !f || !bus || index >= 2 || !epoch || !id) return index;
    QRFrameReader probe = *reader;
    qr_cpu_read(&probe, f, bus, index);
    if (probe.cached.version) {
        if (probe.cached.epoch != epoch || probe.cached.id <= id) return index;
    } else {
        // A second flush can publish a later scene without timing. Use its
        // sequence only for ordering. Never excuse a malformed timed record.
        static const unsigned char untimed[sizeof(QRFrameTiming)] = {0};
        if (qr_cpu_scene_epoch(f, bus, index) != epoch ||
            memcmp(&f->slots[index], untimed, sizeof(untimed))) return index;
    }
    const uint32_t newer = bus->slots[index].number;
    const unsigned other = index ^ 1u;
    if (InterlockedCompareExchange(&bus->slots[other].state, 3, 2) != 2) return index;
    probe = *reader;
    qr_cpu_read(&probe, f, bus, other);
    const int exact = probe.cached.version && probe.cached.epoch == epoch && probe.cached.id == id &&
        probe.cached.number > last && probe.cached.number < newer;
    InterlockedExchange(&bus->slots[exact ? index : other].state, 2);
    return exact ? other : index;
}

// Return the detached copy once for the exact scene, never a borrowed
// pointer into the mapping. The caller must reset the reader on detach.
static inline int qr_cpu_take(QRFrameReader *reader, QRBus *bus, int64_t number, int64_t epoch,
                              QRFrameTiming *out) {
    const QRFrameTiming *t = &reader->cached;
    if (!bus || !out || t->version != QR_CPU_VERSION || number != t->number || epoch != t->epoch ||
        epoch != InterlockedCompareExchange(&bus->epoch, 0, 0)) return 0;
    *out = *t;
    reader->cached.version = 0;
    return 1;
}
