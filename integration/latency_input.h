// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <stdint.h>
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
