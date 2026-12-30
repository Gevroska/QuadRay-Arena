// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <stdint.h>
#include <string.h>
#include <windows.h>

// Windows x64, little-endian v1. One externally owned, zeroed mapping per
// input ring lifetime. Pass NULL when disabled. Inspect or reset only after
// both owners stop. These are queue timings only, independent of gameplay time.
enum {
    QR_LATENCY_INPUT_VERSION = 1,
    QR_INPUT_SLOTS = 512,
    QR_INPUT_BUCKET_US = 10,
    QR_INPUT_OVERFLOW = 10001
};

typedef struct {
    uint64_t sequence, ingress_us;
} QRInputTiming;

typedef struct {
    // Producer only. Published counts every in-range enqueue, even if its
    // stamp failed. Producer and consumer diagnostics can overlap.
    uint64_t published, producer_invalid, last_ingress_us, producer_reserved[5];

    // Consumer only. Bucket i is the inclusive upper bound i * 10 us,
    // with zero exact and the final bucket covering everything over 100 ms.
    uint64_t measured, invalid, max_us, last_sequence, last_consumed_us, consumer_reserved[3];
    uint64_t histogram[QR_INPUT_OVERFLOW + 1];

    // Slot ownership follows the existing single-producer, single-consumer
    // ring. No independent polling. On overflow, abandoned slots are simply
    // overwritten when the producer regains ownership.
    QRInputTiming slots[QR_INPUT_SLOTS];
} QRLatencyInput;

// Same cross-process QPC origin and truncation as qr::latency::qpc_us().
// Zero means unavailable. Divide before scaling to retain long uptimes.
static inline uint64_t qr_input_stamp_us(void) {
    LARGE_INTEGER hz, ticks;
    if (!QueryPerformanceFrequency(&hz) || !QueryPerformanceCounter(&ticks) ||
        hz.QuadPart <= 0 || ticks.QuadPart <= 0) return 0;
    const uint64_t t = (uint64_t)ticks.QuadPart, h = (uint64_t)hz.QuadPart;
    if (h > UINT64_MAX / 1000000 || t / h >= UINT64_MAX / 1000000) return 0;
    return t / h * 1000000 + (t % h) * 1000000 / h;
}

static inline void qr_input_reject(uint64_t *counter) {
    if (*counter != UINT64_MAX) ++*counter;
}

// After acquiring the ring's read index, immediately before releasing write.
// Timestamps can tie at microsecond resolution. Sequence defines identity.
static inline void qr_input_publish(QRLatencyInput *q, unsigned slot, uint64_t ingress_us) {
    if (!q) return;
    if (slot >= QR_INPUT_SLOTS) {
        qr_input_reject(&q->producer_invalid);
        return;
    }
    QRInputTiming *event = &q->slots[slot];
    if (q->published == UINT64_MAX) {
        event->sequence = event->ingress_us = 0;
        qr_input_reject(&q->producer_invalid);
        return;
    }
    event->sequence = ++q->published;
    if (!ingress_us || ingress_us < q->last_ingress_us) {
        event->ingress_us = 0;
        qr_input_reject(&q->producer_invalid);
        return;
    }
    event->ingress_us = q->last_ingress_us = ingress_us;
}

// After acquiring write, immediately before releasing read. Retire each
// sequence once, even on a bad timestamp. Gaps can follow an overflow.
static inline void qr_input_consume(QRLatencyInput *q, unsigned slot, uint64_t consumed_us) {
    if (!q) return;
    if (slot >= QR_INPUT_SLOTS) {
        qr_input_reject(&q->invalid);
        return;
    }
    const QRInputTiming event = q->slots[slot];
    if (event.sequence <= q->last_sequence) {
        qr_input_reject(&q->invalid);
        return;
    }
    q->last_sequence = event.sequence;
    if (!event.ingress_us || consumed_us < event.ingress_us || consumed_us < q->last_consumed_us) {
        qr_input_reject(&q->invalid);
        return;
    }
    q->last_consumed_us = consumed_us;
    const uint64_t age = consumed_us - event.ingress_us;
    const unsigned bucket = age > (QR_INPUT_OVERFLOW - 1) * QR_INPUT_BUCKET_US
        ? (unsigned)QR_INPUT_OVERFLOW : (unsigned)((age + QR_INPUT_BUCKET_US - 1) / QR_INPUT_BUCKET_US);
    ++q->histogram[bucket];
    ++q->measured;
    if (age > q->max_us) q->max_us = age;
}

// CPU correlation only. All QPC stamps are in microseconds. The child
// reserves IDs before input, including frames that never acquire a scene
// slot. A missing or invalid record never affects scene delivery.
enum { QR_CPU_VERSION = 0x51524601 };
// Producer-local states. Only the simulation thread and its synchronous
// renderer view inspect them. No timing record or bus layout changes.
enum { QR_VIEW_ACTIVE = 1, QR_VIEW_UNPACED = 2, QR_VIEW_UNPACED_SENT = 3 };
typedef struct {
    uint32_t version, slot, number, epoch;
    uint64_t id, start_us, sample_us, end_us;
    uint64_t input_id, ingress_us, consumed_us;
} QRFrameTiming;

typedef struct {
    uint32_t version, bytes;
    volatile LONG64 reserved_id;
    volatile LONG thread;
    int32_t active_view;
    QRFrameTiming pending, slots[2];
    QRLatencyInput desktop_input; // Developer runs use their existing input suffix.
} QRLatencyFrames;
typedef char QRFrameLayout[sizeof(QRFrameTiming) == 72 && sizeof(QRLatencyFrames) == 88576 ? 1 : -1];

// Creator retains the handle until shutdown. Neither stale sections nor
// differently versioned mappings may participate in a new session.
static inline QRLatencyFrames *qr_cpu_section(const char *session, HANDLE *owner, LONG64 prior) {
    char name[64];
    if (owner) *owner = NULL;
    if (!session || strlen(session) != 45 || strncmp(session, "Local\\QRArena", 13) ||
        strspn(session + 13, "0123456789abcdefABCDEF") != 32 || prior < 0 || prior == INT64_MAX)
        return NULL;
    memcpy(name, session, 45);
    memcpy(name + 45, "-frames-v1", sizeof("-frames-v1"));
    HANDLE mapping = owner ? CreateFileMappingA(INVALID_HANDLE_VALUE, NULL, PAGE_READWRITE,
                                                0, sizeof(QRLatencyFrames), name)
                           : OpenFileMappingA(FILE_MAP_ALL_ACCESS, FALSE, name);
    if (!mapping) return NULL;
    QRLatencyFrames *f = NULL;
    if (!owner || GetLastError() != ERROR_ALREADY_EXISTS)
        f = (QRLatencyFrames *)MapViewOfFile(mapping, FILE_MAP_ALL_ACCESS, 0, 0, sizeof(QRLatencyFrames));
    if (owner && f) {
        f->version = QR_CPU_VERSION;
        f->bytes = sizeof(*f);
        f->reserved_id = prior;
        *owner = mapping;
    } else {
        CloseHandle(mapping);
        if (f && (f->version != QR_CPU_VERSION || f->bytes != sizeof(*f))) {
            UnmapViewOfFile(f);
            return NULL;
        }
    }
    return f;
}

// Only the synchronous client thread owns pending, across the client and
// renderer DLL. Never wait for another thread or for a free scene slot.
static inline void qr_cpu_begin(QRLatencyFrames *f) {
    if (!f) return;
    LONG tid = (LONG)GetCurrentThreadId();
    LONG owner = InterlockedCompareExchange(&f->thread, tid, 0);
    if (owner && owner != tid) return;
    memset(&f->pending, 0, sizeof(f->pending));
    f->active_view = 0;
    LONG64 prior = InterlockedCompareExchange64(&f->reserved_id, 0, 0);
    if (prior < 0 || prior == INT64_MAX) return;
    f->pending.id = (uint64_t)InterlockedIncrement64(&f->reserved_id);
    f->pending.start_us = qr_input_stamp_us();
}

static inline void qr_cpu_sample(QRLatencyFrames *f, LONG epoch, int lost) {
    if (!f || (DWORD)InterlockedCompareExchange(&f->thread, 0, 0) != GetCurrentThreadId()) return;
    f->pending.epoch = !lost && epoch > 0 ? (uint32_t)epoch : 0;
    f->pending.sample_us = qr_input_stamp_us();
}

// Keep the last dequeued event. Capture before the input producer can
// reclaim the slot. An invalid dequeue invalidates this entire sample.
static inline void qr_cpu_dequeue(QRLatencyFrames *f, QRLatencyInput *q, unsigned slot) {
    const uint64_t now = qr_input_stamp_us(), measured = q->measured;
    qr_input_consume(q, slot, now);
    if (!f || (DWORD)InterlockedCompareExchange(&f->thread, 0, 0) != GetCurrentThreadId()) return;
    if (q->measured == measured) {
        f->pending.epoch = 0;
        return;
    }
    f->pending.input_id = q->last_sequence;
    f->pending.ingress_us = q->slots[slot].ingress_us;
    f->pending.consumed_us = now;
}

static inline int qr_cpu_valid(const QRFrameTiming *t) {
    return t->id && t->id <= INT64_MAX && t->epoch && t->epoch <= INT32_MAX &&
        t->start_us && t->start_us <= t->sample_us && t->sample_us <= t->end_us &&
        ((!t->input_id && !t->ingress_us && !t->consumed_us) ||
         (t->input_id && t->input_id <= INT64_MAX && t->ingress_us &&
          t->ingress_us <= t->consumed_us && t->sample_us <= t->consumed_us &&
          t->consumed_us <= t->end_us));
}

// Call only after a successful sparse end callback explicitly reports that
// this prediction had no render request. Never infer that from missing data.
static inline int qr_cpu_unpaced(QRLatencyFrames *f, uint64_t id, uint32_t epoch) {
    if (!f || f->version != QR_CPU_VERSION || f->bytes != sizeof(*f) ||
        (DWORD)InterlockedCompareExchange(&f->thread, 0, 0) != GetCurrentThreadId() ||
        f->active_view != QR_VIEW_ACTIVE || !qr_cpu_valid(&f->pending) ||
        f->pending.id != id || f->pending.epoch != epoch ||
        InterlockedCompareExchange64(&f->reserved_id, 0, 0) != (LONG64)id) return 0;
    f->active_view = QR_VIEW_UNPACED;
    return 1;
}

// Called only under producer state 1. Invalidate the previous occupant
// even on a loading screen, a map transition or a second scene flush.
static inline void qr_cpu_publish(QRLatencyFrames *f, unsigned slot, uint32_t number, uint32_t epoch) {
    if (!f || slot >= 2) return;
    QRFrameTiming *out = &f->slots[slot];
    memset(out, 0, sizeof(*out));
    if ((DWORD)InterlockedCompareExchange(&f->thread, 0, 0) != GetCurrentThreadId() ||
        (f->active_view != QR_VIEW_ACTIVE && f->active_view != QR_VIEW_UNPACED)) return;
    // A second flush still shares this view's slot policy, but cannot
    // publish a second timing record. View exit and qr_cpu_begin reset it.
    f->active_view = f->active_view == QR_VIEW_UNPACED ? QR_VIEW_UNPACED_SENT : 0;
    if (!number || epoch != f->pending.epoch || !qr_cpu_valid(&f->pending)) return;
    *out = f->pending;
    out->version = QR_CPU_VERSION;
    out->slot = slot;
    out->number = number;
}
