# SPDX-License-Identifier: GPL-2.0-or-later
"""Synthetic Windows x64 event queue timing tests, independent of the game and GPU."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from tools import prep


HARNESS = r"""// SPDX-License-Identifier: GPL-2.0-or-later
#include "native_bus.h"
#include <stdio.h>
#include <assert.h>
#include <stddef.h>
#ifdef __cplusplus
#include "latency.hpp"
#endif

static void layout_and_clock(void) {
    assert(QR_LATENCY_INPUT_VERSION == 1 && sizeof(QRLatencyInput) == 88336);
    assert(offsetof(QRLatencyInput, published) == 0);
    assert(offsetof(QRLatencyInput, producer_invalid) == 8);
    assert(offsetof(QRLatencyInput, measured) == 64);
    assert(offsetof(QRLatencyInput, invalid) == 72);
    assert(offsetof(QRLatencyInput, max_us) == 80);
    assert(offsetof(QRLatencyInput, last_sequence) == 88);
    assert(offsetof(QRLatencyInput, last_consumed_us) == 96);
    assert(offsetof(QRLatencyInput, histogram) == 128);
    assert(offsetof(QRLatencyInput, slots) == 80144 && sizeof(QRInputTiming) == 16);
    const uint64_t before = qr_input_stamp_us();
#ifdef __cplusplus
    const uint64_t middle = qr::latency::qpc_us();
#else
    const uint64_t middle = qr_input_stamp_us();
#endif
    assert(before && before <= middle && middle <= qr_input_stamp_us());
    qr_input_publish(NULL, 0, before);
    qr_input_consume(NULL, 0, middle);
}

static void histogram(void) {
    static QRLatencyInput q;
    const uint64_t ages[] = {0, 1, 10, 11, 99999, 100000, 100001, UINT64_MAX - 1};
    for (unsigned i = 0; i < sizeof ages / sizeof ages[0]; ++i) {
        qr_input_publish(&q, i, 1);
        qr_input_consume(&q, i, 1 + ages[i]);
    }
    assert(q.published == 8 && q.measured == 8 && !q.invalid && !q.producer_invalid);
    assert(q.histogram[0] == 1 && q.histogram[1] == 2 && q.histogram[2] == 1);
    assert(q.histogram[10000] == 2 && q.histogram[10001] == 2);
    assert(q.max_us == UINT64_MAX - 1);
    uint64_t total = 0;
    for (unsigned i = 0; i <= QR_INPUT_OVERFLOW; ++i) total += q.histogram[i];
    assert(total == q.measured);
}

static void retirement(void) {
    static QRLatencyInput q;
    qr_input_publish(&q, 512, 10);
    qr_input_consume(&q, 512, 15);
    qr_input_consume(&q, 0, 15);
    assert(!q.published && q.producer_invalid == 1 && q.invalid == 2);

    qr_input_publish(&q, 511, 20);
    qr_input_publish(&q, 0, 20);
    qr_input_consume(&q, 0, 40);
    qr_input_consume(&q, 511, 40); // Out of order.
    qr_input_consume(&q, 0, 40);   // Duplicate.
    assert(q.last_sequence == 2 && q.measured == 1 && q.invalid == 4);

    qr_input_publish(&q, 1, 19);  // Regressing ingress.
    qr_input_consume(&q, 1, 41);
    qr_input_publish(&q, 2, 0);
    qr_input_consume(&q, 2, 42);
    qr_input_publish(&q, 3, 21);
    qr_input_consume(&q, 3, 39);  // Regressing consumption.
    qr_input_publish(&q, 4, 50);
    qr_input_consume(&q, 4, 49);  // Before ingress.
    qr_input_consume(&q, 4, 60);  // Failed sample cannot be retried.
    qr_input_publish(&q, 5, 50);
    qr_input_consume(&q, 5, 0);
    assert(q.published == 7 && q.last_sequence == 7 && q.last_consumed_us == 40);
    assert(q.producer_invalid == 3 && q.invalid == 10 && q.measured == 1);
    assert(q.max_us == 20 && q.histogram[2] == 1);
}

static void reuse(void) {
    static QRLatencyInput q;
    // Abandon 511 pending events, then wrap and reclaim those slots.
    for (unsigned i = 0; i < 511; ++i) qr_input_publish(&q, i, 5);
    for (unsigned i = 511; i < 1535; ++i) {
        qr_input_publish(&q, i % 512, i);
        qr_input_consume(&q, i % 512, i + 1);
    }
    assert(q.published == 1535 && q.last_sequence == 1535 && q.measured == 1024);
    assert(!q.invalid && !q.producer_invalid && q.max_us == 1 && q.histogram[1] == 1024);

    // Check counter width and exhaustion without a long-running loop.
    q.published = q.measured = q.histogram[1] = UINT64_MAX - 1;
    qr_input_publish(&q, 511, 1600);
    qr_input_consume(&q, 511, 1601);
    qr_input_publish(&q, 0, 1700);
    qr_input_consume(&q, 0, 1701);
    assert(q.published == UINT64_MAX && q.measured == UINT64_MAX && q.histogram[1] == UINT64_MAX);
    assert(!q.slots[0].sequence && q.producer_invalid == 1 && q.invalid == 1);
}

static uint64_t predicted(QRLatencyFrames *client, LONG epoch) {
    qr_cpu_begin(client);
    assert(!client->active_view);
    qr_cpu_sample(client, epoch, 0);
    client->active_view = 1;
    client->pending.end_us = qr_input_stamp_us();
    assert(qr_cpu_valid(&client->pending));
    return client->pending.id;
}

// With slot zero occupied, ordinary publication must still acquire slot one.
static void expect_fallback(QRLatencyFrames *renderer, QRBus *bus) {
    const LONG skipped = bus->skipped;
    assert(bus->slots[0].state == 2 && bus->slots[1].state == 0);
    assert(qr_cpu_acquire_slot(renderer, bus) == 1);
    assert(bus->slots[0].state == 2 && bus->slots[1].state == 1 && bus->skipped == skipped);
    InterlockedExchange(&bus->slots[1].state, 0);
}

static void producer_reservation(QRLatencyFrames *client, QRLatencyFrames *renderer, QRBus *bus) {
    QRSlot *first = &bus->slots[0], *second = &bus->slots[1];
    assert(!first->state && !second->state && bus->epoch == 5);
    bus->produced = 10;
    const LONG skipped = bus->skipped;
    first->state = 2;
    const uint64_t id = predicted(client, 5);
    assert(!qr_cpu_unpaced(NULL, id, 5));
    expect_fallback(NULL, bus);
    // No sparse callback, or a failed one, leaves the predicted view ordinary.
    expect_fallback(renderer, bus);
    assert(!qr_cpu_unpaced(client, id - 1, 5));
    assert(!qr_cpu_unpaced(client, id, 6));
    client->active_view = 0;
    assert(!qr_cpu_unpaced(client, id, 5));
    client->active_view = 1;
    const uint64_t end = client->pending.end_us;
    client->pending.end_us = 0;
    assert(!qr_cpu_unpaced(client, id, 5));
    client->pending.end_us = end;
    InterlockedIncrement64(&client->reserved_id);
    assert(!qr_cpu_unpaced(client, id, 5));
    InterlockedDecrement64(&client->reserved_id);
    const LONG owner = (LONG)GetCurrentThreadId();
    InterlockedExchange(&client->thread, owner ^ 1);
    assert(!qr_cpu_unpaced(client, id, 5));
    expect_fallback(renderer, bus);
    InterlockedExchange(&client->thread, owner);
    assert(client->active_view == 1);
    expect_fallback(renderer, bus);

    assert(qr_cpu_unpaced(client, id, 5));
    assert(!qr_cpu_unpaced(client, id, 5));
    QRFrameTiming before[2];
    memcpy(before, renderer->slots, sizeof(before));
    for (LONG state = 1; state <= 3; ++state) {
        first->state = state;
        assert(qr_cpu_acquire_slot(renderer, bus) == -1);
        assert(first->state == state && !second->state && bus->skipped == skipped + state);
        assert(bus->produced == 10 && !memcmp(before, renderer->slots, sizeof(before)));
    }
    InterlockedExchange(&first->state, 0);
    assert(qr_cpu_acquire_slot(renderer, bus) == 0 && first->state == 1);
    first->number = (uint32_t)InterlockedIncrement(&bus->produced);
    qr_cpu_publish(renderer, 0, first->number, 5);
    InterlockedExchange(&first->state, 2);
    assert(renderer->slots[0].id == id);
    // A second flush cannot fill the reserved slot or publish timing twice.
    assert(qr_cpu_acquire_slot(renderer, bus) == -1);
    assert(bus->skipped == skipped + 4 && bus->produced == 11 && !second->state);
    InterlockedExchange(&first->state, 0);
    assert(qr_cpu_acquire_slot(renderer, bus) == 0 && first->state == 1);
    first->number = (uint32_t)InterlockedIncrement(&bus->produced);
    qr_cpu_publish(renderer, 0, first->number, 5);
    InterlockedExchange(&first->state, 2);
    assert(!renderer->slots[0].version && qr_cpu_acquire_slot(renderer, bus) == -1);
    assert(bus->skipped == skipped + 5 && bus->produced == 12 && !second->state);

    // The next claimed prediction can use slot one immediately.
    const uint64_t claimed = predicted(client, 5);
    assert(claimed == id + 1 && qr_cpu_acquire_slot(renderer, bus) == 1);
    assert(first->state == 2 && second->state == 1);
    uint32_t header[16] = {QR_MAGIC};
    second->number = header[13] = (uint32_t)InterlockedIncrement(&bus->produced);
    header[14] = 5;
    header[15] = 0x51520404;
    second->length = sizeof(header);
    memcpy(second->data, header, sizeof(header));
    qr_cpu_publish(renderer, 1, second->number, 5);
    InterlockedExchange(&second->state, 2);
    assert(qr_cpu_acquire_slot(renderer, bus) == -1);
    assert(bus->skipped == skipped + 6 && bus->produced == 13 && first->state == 2);
    assert(InterlockedCompareExchange(&second->state, 3, 2) == 2);
    QRFrameReader reader;
    memset(&reader, 0, sizeof(reader));
    QRFrameTiming out;
    qr_cpu_read(&reader, renderer, bus, 1);
    assert(qr_cpu_take(&reader, bus, 13, 5, &out) && out.id == claimed && out.slot == 1);
    assert(!qr_cpu_take(&reader, bus, 13, 5, &out));
    InterlockedExchange(&second->state, 0);

    const uint64_t closed = predicted(client, 5);
    assert(qr_cpu_unpaced(client, closed, 5));
    client->active_view = 0;
    expect_fallback(renderer, bus);
    const uint64_t stale = predicted(client, 5);
    assert(qr_cpu_unpaced(client, stale, 5));
    InterlockedExchange(&bus->epoch, 6);
    expect_fallback(renderer, bus);
    InterlockedExchange(&first->state, 0);
}

static void desktop_receipts(void) {
    char name[64];
    snprintf(name, sizeof(name), "Local\\QRArena%032lx", (unsigned long)GetCurrentProcessId());
    HANDLE owner = NULL, duplicate = NULL;
    assert(!qr_cpu_section("Local\\QRArena", &owner, 0));
    QRLatencyFrames *f = qr_cpu_section(name, &owner, 40);
    assert(owner && f && f->bytes == sizeof(*f));
    assert(!qr_cpu_section(name, &duplicate, 0) && !duplicate);
    f->version = 0;
    assert(!qr_cpu_section(name, NULL, 0));
    f->version = QR_CPU_VERSION;
    QRLatencyFrames *client = qr_cpu_section(name, NULL, 0);
    QRLatencyFrames *renderer = qr_cpu_section(name, NULL, 0);
    assert(client && renderer && client != f && client != renderer);
    QRBus *bus = (QRBus *)VirtualAlloc(NULL, sizeof(QRBus), MEM_RESERVE, PAGE_READWRITE);
    assert(bus && VirtualAlloc(bus, offsetof(QRBus, events), MEM_COMMIT, PAGE_READWRITE));
    bus->epoch = 5;
    QRSlot *slot = &bus->slots[0];
    slot->state = 3;
    slot->length = 64;
    uint32_t header[16] = {QR_MAGIC};
    header[14] = 5;
    QRFrameReader reader;
    memset(&reader, 0, sizeof(reader));
    QRFrameTiming out;
    for (unsigned i = 1; i <= 3; ++i) {
        qr_input_publish(&f->desktop_input, i, qr_input_stamp_us());
        qr_cpu_begin(client);
        qr_cpu_sample(client, 5, 0);
        qr_cpu_dequeue(client, &client->desktop_input, i);
        client->pending.end_us = qr_input_stamp_us();
        client->active_view = 1;
        qr_cpu_publish(renderer, 0, i, 5);
        slot->number = header[13] = i;
        header[15] = 0x51520401u + i;
        memcpy(slot->data, header, sizeof(header));
        QRFrameTiming valid = f->slots[0];
        f->slots[0].end_us = UINT64_MAX;
        qr_cpu_read(&reader, f, bus, 0);
        assert(!reader.cached.version && reader.last_number == i - 1);
        f->slots[0] = valid;
        f->slots[0].input_id = INT64_MAX;
        qr_cpu_read(&reader, f, bus, 0);
        assert(!reader.cached.version && reader.last_input == i - 1);
        f->slots[0] = valid;
        qr_cpu_read(&reader, f, bus, 0);
        qr_cpu_publish(renderer, 0, i, 5);
        assert(!f->slots[0].version);
        assert(!qr_cpu_take(&reader, bus, i, 4, &out));
        assert(qr_cpu_take(&reader, bus, i, 5, &out));
        assert(out.id == 40 + i && out.input_id == i && out.number == i);
        assert(!qr_cpu_take(&reader, bus, i, 5, &out));
    }
    qr_cpu_begin(client);
    qr_cpu_sample(client, 5, 0);
    qr_cpu_sample(client, 0, 1);
    client->pending.end_us = qr_input_stamp_us();
    client->active_view = 1;
    qr_cpu_publish(renderer, 0, 4, 5);
    assert(!f->slots[0].version && f->desktop_input.measured == 3);
    // Both packets are ready, but the newer one occupies slot zero.
    for (unsigned i = 4; i <= 5; ++i) {
        unsigned j = 5 - i;
        qr_cpu_begin(client);
        qr_cpu_sample(client, 5, 0);
        client->pending.end_us = qr_input_stamp_us();
        client->active_view = 1;
        qr_cpu_publish(renderer, j, i, 5);
        bus->slots[j].length = 64;
        bus->slots[j].number = header[13] = i;
        memcpy(bus->slots[j].data, header, sizeof(header));
        bus->slots[j].state = 2;
    }
    const uint64_t target = f->slots[1].id;
    assert(target > reader.last_id && f->slots[0].id > target);
    assert(InterlockedCompareExchange(&slot->state, 3, 2) == 2);
    assert(qr_cpu_prefer_target(&reader, f, bus, 0, 3, 5, 0) == 0);
    assert(qr_cpu_prefer_target(&reader, f, bus, 0, 3, 6, target) == 0);
    assert(qr_cpu_prefer_target(&reader, f, bus, 0, 3, 5, target - 1) == 0);
    assert(qr_cpu_prefer_target(&reader, f, bus, 0, 4, 5, target) == 0);
    bus->slots[1].state = 1;
    assert(qr_cpu_prefer_target(&reader, f, bus, 0, 3, 5, target) == 0);
    assert(bus->slots[1].state == 1);
    bus->slots[1].state = 2;
    bus->slots[1].data[0] ^= 1;
    assert(qr_cpu_prefer_target(&reader, f, bus, 0, 3, 5, target) == 0);
    assert(slot->state == 3 && bus->slots[1].state == 2);
    bus->slots[1].data[0] ^= 1;
    assert(qr_cpu_prefer_target(&reader, f, bus, 0, 3, 5, target) == 1);
    assert(slot->state == 2 && bus->slots[1].state == 3);
    assert(reader.last_number == 3 && !reader.cached.version);
    qr_cpu_read(&reader, f, bus, 1);
    assert(qr_cpu_take(&reader, bus, 4, 5, &out) && out.id == target);
    assert(!qr_cpu_take(&reader, bus, 4, 5, &out));
    InterlockedExchange(&bus->slots[1].state, 0);
    assert(InterlockedCompareExchange(&slot->state, 3, 2) == 2);
    qr_cpu_read(&reader, f, bus, 0);
    assert(qr_cpu_take(&reader, bus, 5, 5, &out) && out.id > target);
    assert(!qr_cpu_take(&reader, bus, 5, 5, &out));
    InterlockedExchange(&slot->state, 0);

    // The active view publishes in slot one. Its second flush in slot
    // zero has a newer sequence, but no frame timing of its own.
    qr_cpu_begin(client);
    qr_cpu_sample(client, 5, 0);
    client->pending.end_us = qr_input_stamp_us();
    client->active_view = 1;
    for (unsigned i = 6; i <= 7; ++i) {
        unsigned j = 7 - i;
        assert(InterlockedCompareExchange(&bus->slots[j].state, 1, 0) == 0);
        bus->slots[j].number = header[13] = i;
        memcpy(bus->slots[j].data, header, sizeof(header));
        qr_cpu_publish(renderer, j, i, 5);
        InterlockedExchange(&bus->slots[j].state, 2);
    }
    const uint64_t wanted = f->slots[1].id;
    assert(wanted > reader.last_id && !f->slots[0].version);
    assert(InterlockedCompareExchange(&slot->state, 3, 2) == 2);
    const QRFrameReader before = reader;
    const unsigned offsets[] = {0, 52, 56, 60};
    for (unsigned i = 0; i < 4; ++i) {
        slot->data[offsets[i]] ^= 1;
        assert(qr_cpu_prefer_target(&reader, f, bus, 0, 5, 5, wanted) == 0);
        slot->data[offsets[i]] ^= 1;
    }
    slot->length = 63;
    assert(qr_cpu_prefer_target(&reader, f, bus, 0, 5, 5, wanted) == 0);
    slot->length = 64;
    slot->number = header[13] = 6;
    memcpy(slot->data, header, sizeof(header));
    assert(qr_cpu_prefer_target(&reader, f, bus, 0, 5, 5, wanted) == 0);
    slot->number = header[13] = 7;
    memcpy(slot->data, header, sizeof(header));
    f->slots[0].version = QR_CPU_VERSION;
    assert(qr_cpu_prefer_target(&reader, f, bus, 0, 5, 5, wanted) == 0);
    f->slots[0].version = QR_CPU_VERSION + 1;
    assert(qr_cpu_prefer_target(&reader, f, bus, 0, 5, 5, wanted) == 0);
    f->slots[0].version = 0;
    f->slots[0].id = wanted + 1;
    assert(qr_cpu_prefer_target(&reader, f, bus, 0, 5, 5, wanted) == 0);
    f->slots[0].id = 0;
    f->slots[1].version = 0;
    assert(qr_cpu_prefer_target(&reader, f, bus, 0, 5, 5, wanted) == 0);
    f->slots[1].version = QR_CPU_VERSION;
    assert(qr_cpu_prefer_target(&reader, f, bus, 0, 5, 5, wanted + 1) == 0);
    assert(qr_cpu_prefer_target(&reader, f, bus, 0, 6, 5, wanted) == 0);
    assert(slot->state == 3 && bus->slots[1].state == 2);
    assert(qr_cpu_prefer_target(&reader, f, bus, 0, 5, 5, wanted) == 1);
    assert(slot->state == 2 && bus->slots[1].state == 3);
    assert(!memcmp(&before, &reader, sizeof(reader)));
    qr_cpu_read(&reader, f, bus, 1);
    assert(qr_cpu_take(&reader, bus, 6, 5, &out) && out.id == wanted);
    assert(!qr_cpu_take(&reader, bus, 6, 5, &out));
    InterlockedExchange(&bus->slots[1].state, 0);
    assert(InterlockedCompareExchange(&slot->state, 3, 2) == 2);
    qr_cpu_read(&reader, f, bus, 0);
    assert(!qr_cpu_take(&reader, bus, 7, 5, &out));
    assert(reader.last_number == 6 && reader.last_id == wanted && !reader.cached.version);
    InterlockedExchange(&slot->state, 0);

    // Fill both slots, miss one simulation, then reuse slot zero while
    // scene 9 is still ready. Only published scenes advance the sequence.
    // Input 5 is abandoned. Input 6 is consumed by the missing simulation.
    const uint64_t missing = wanted + 3;
    for (unsigned i = 0; i < 4; ++i) {
        if (i == 2) qr_input_publish(&f->desktop_input, 5, qr_input_stamp_us());
        if (i != 1) qr_input_publish(&f->desktop_input, 4 + i, qr_input_stamp_us());
        qr_cpu_begin(client);
        qr_cpu_sample(client, 5, 0);
        if (i != 1) qr_cpu_dequeue(client, &client->desktop_input, 4 + i);
        client->pending.end_us = qr_input_stamp_us();
        client->active_view = 1;
        assert(client->pending.id == wanted + 1 + i && qr_cpu_valid(&client->pending));
        const int j = qr_cpu_acquire_slot(renderer, bus);
        if (i == 2) {
            assert(j == -1 && client->pending.id == missing && client->pending.input_id == 6);
            assert(InterlockedCompareExchange(&slot->state, 3, 2) == 2);
            assert(qr_cpu_prefer_target(&reader, f, bus, 0, 7, 5, missing) == 0);
            qr_cpu_read(&reader, f, bus, 0);
            assert(qr_cpu_take(&reader, bus, 8, 5, &out) && out.id == wanted + 1 && out.input_id == 4);
            assert(!qr_cpu_take(&reader, bus, 10, 5, &out));
            InterlockedExchange(&slot->state, 0);
            continue;
        }
        assert(j == (i == 1 ? 1 : 0));
        QRSlot *published = &bus->slots[j];
        published->number = header[13] = i == 3 ? 10 : 8 + i;
        memcpy(published->data, header, sizeof(header));
        qr_cpu_publish(renderer, j, published->number, 5);
        InterlockedExchange(&published->state, 2);
    }
    assert(InterlockedCompareExchange(&slot->state, 3, 2) == 2);
    assert(qr_cpu_prefer_target(&reader, f, bus, 0, 8, 5, missing) == 0);
    assert(slot->state == 3 && bus->slots[1].state == 2 && !reader.cached.version);
    qr_cpu_read(&reader, f, bus, 0);
    assert(qr_cpu_take(&reader, bus, 10, 5, &out) && out.id == missing + 1 && out.input_id == 7);
    assert(!qr_cpu_take(&reader, bus, 10, 5, &out));
    assert(f->desktop_input.measured == 6 && !f->desktop_input.invalid && !f->desktop_input.producer_invalid);
    InterlockedExchange(&slot->state, 0);
    assert(InterlockedCompareExchange(&bus->slots[1].state, 3, 2) == 2);
    assert(qr_cpu_valid(&f->slots[1]) && f->slots[1].number == 9 && f->slots[1].id == missing - 1);
    assert(!qr_cpu_stale_untimed(&reader, f, bus, 1, 10, 5));
    qr_cpu_read(&reader, f, bus, 1);
    assert(!qr_cpu_take(&reader, bus, 9, 5, &out) && !reader.cached.version);
    assert(reader.last_number == 10 && reader.last_id == missing + 1 && reader.last_input == 7);
    InterlockedExchange(&bus->slots[1].state, 0);

    // Replay scene 9 as an untimed startup packet stranded behind scene 10.
    // A fresh scene in slot zero leaves the next exact claim no room.
    QRSlot *second = &bus->slots[1];
    for (unsigned j = 0; j < 2; ++j) {
        QRSlot *s = &bus->slots[j];
        assert(InterlockedCompareExchange(&s->state, 1, 0) == 0);
        s->number = header[13] = j ? 9 : 11;
        memcpy(s->data, header, sizeof(header));
        qr_cpu_publish(renderer, j, s->number, 5);
        InterlockedExchange(&s->state, 2);
    }
    const uint64_t exact = predicted(client, 5);
    const QRFrameReader committed = reader;
    assert(qr_cpu_acquire_slot(renderer, bus) == -1);
    assert(!qr_cpu_stale_untimed(&reader, f, bus, 1, 10, 5));
    assert(InterlockedCompareExchange(&second->state, 3, 2) == 2);
    assert(!qr_cpu_stale_untimed(NULL, f, bus, 1, 10, 5));
    assert(!qr_cpu_stale_untimed(&reader, f, bus, 1, 11, 5));
    assert(!qr_cpu_stale_untimed(&reader, f, bus, 1, 10, 4));
    QRFrameReader invalid_reader = committed;
    invalid_reader.last_epoch = 4;
    assert(!qr_cpu_stale_untimed(&invalid_reader, f, bus, 1, 10, 5));
    invalid_reader.last_epoch = 5;
    invalid_reader.last_id = 0;
    assert(!qr_cpu_stale_untimed(&invalid_reader, f, bus, 1, 10, 5));
    const unsigned invalid[] = {0, 10, 11};
    for (unsigned i = 0; i < 3; ++i) {
        second->number = header[13] = invalid[i];
        memcpy(second->data, header, sizeof(header));
        assert(!qr_cpu_stale_untimed(&reader, f, bus, 1, 10, 5));
    }
    second->number = header[13] = 9;
    memcpy(second->data, header, sizeof(header));
    for (unsigned i = 0; i < 4; ++i) {
        second->data[offsets[i]] ^= 1;
        assert(!qr_cpu_stale_untimed(&reader, f, bus, 1, 10, 5));
        second->data[offsets[i]] ^= 1;
    }
    unsigned char *timing = (unsigned char *)&f->slots[1];
    for (unsigned i = 0; i < sizeof(QRFrameTiming); ++i) {
        timing[i] = 1;
        assert(!qr_cpu_stale_untimed(&reader, f, bus, 1, 10, 5));
        timing[i] = 0;
    }
    assert(qr_cpu_stale_untimed(&reader, f, bus, 1, 10, 5));
    assert(!memcmp(&reader, &committed, sizeof(reader)) && slot->state == 2 && second->state == 3);
    InterlockedExchange(&second->state, 0);
    assert(qr_cpu_acquire_slot(renderer, bus) == 1 && client->pending.id == exact);
    assert(slot->state == 2 && second->state == 1);
    InterlockedExchange(&second->state, 0);
    InterlockedExchange(&slot->state, 0);
    producer_reservation(client, renderer, bus);
    assert(VirtualFree(bus, 0, MEM_RELEASE));
    assert(UnmapViewOfFile(client) && UnmapViewOfFile(renderer));
    assert(UnmapViewOfFile(f) && CloseHandle(owner));
    assert(!qr_cpu_section(name, NULL, 0));
}

int main(void) {
    desktop_receipts();
    layout_and_clock();
    histogram();
    retirement();
    reuse();
    return 0;
}
"""


@unittest.skipUnless(os.name == "nt" and os.environ.get("QUADRAY_LAB"), "External Windows lab required")
class LatencyInputTests(unittest.TestCase):
    def build_and_run(self, compiler, standard, suffix):
        if not shutil.which(compiler):
            self.skipTest(f"{compiler} required")
        include = Path(__file__).resolve().parents[1] / "integration"
        with tempfile.TemporaryDirectory(dir=prep.external("QUADRAY_LAB"), prefix="input-age-") as temp:
            work = Path(temp)
            env = dict(os.environ, TEMP=temp, TMP=temp, TMPDIR=temp)
            source = work / ("fixture" + suffix)
            source.write_text(HARNESS, encoding="ascii", newline="\n")
            runner = work / "test.exe"
            subprocess.run([compiler, "-std=" + standard, "-Wall", "-Wextra", "-Werror", "-I", include,
                            source, "-o", runner], cwd=work, env=env, check=True, timeout=90)
            subprocess.run([runner], cwd=work, env=env, check=True, timeout=15)

    def test_c(self):
        self.build_and_run("gcc", "c11", ".c")

    def test_cpp(self):
        self.build_and_run("g++", "c++17", ".cpp")
